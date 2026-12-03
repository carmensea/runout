require "test_helper"

# Navidrome submissions from receipt to plays (docs/navidrome-plan.md §1): stored verbatim before
# acknowledging, processed through Listening::Recorder, retried after failures, idempotent, and
# never more than what was played. Synthetic data only.
class Navidrome::IngestTest < ActiveSupport::TestCase
  include HistoryHelpers
  include NavidromeHelpers
  include ActiveJob::TestHelper

  NOW = Time.utc(2026, 12, 2, 12, 0, 0)
  AT = Time.utc(2026, 12, 2, 11, 30, 5)

  setup do
    # Last.fm storage stays off here, so only Navidrome's own switch can let anything in.
    Rails.configuration.x.history_import_enabled = "false"
    @clock = NOW
    @ingest = Navidrome::Ingest.new(now: -> { @clock })
    @user = history_user
    @source = navidrome_source(@user)
  end

  def accept(body) = @ingest.accept!(@source, body)

  def deliver(body)
    submission = accept(body)
    [ submission, @ingest.process!(submission.id) ]
  end

  test "a scrobble is stored exactly as sent before anything else, then becomes one play" do
    body = scrobble_body(AT)
    submission = accept(body)
    assert_equal [ "pending", "single", 1, body, NOW ], [ submission.state, submission.listen_type, submission.listens_count, submission.body, submission.received_at ]
    assert_equal 0, Scrobble.count, "nothing is a play until processed"
    assert_equal NOW, @source.reload.last_success_at

    assert_equal :processed, @ingest.process!(submission.id)
    play = Scrobble.sole
    assert_equal [ "navidrome", AT, 0 ], [ play.source, play.played_at, play.seq ]
    o = ListeningObservation.sole
    assert_equal [ "created", "navidrome_scrobble_time", 142_200, submission.id ],
                 [ o.link_state, o.timestamp_kind, o.duration_ms, o.context["listen_submission_id"] ]
    assert_equal({ "created" => 1 }, submission.reload.recorded)
    assert_equal [ "processed", 1, nil ], [ submission.state, submission.attempts, submission.last_error ]
    @source.reload
    assert_equal [ 1, NOW, AT, 0 ], [ @source.plays_added, @source.last_new_play_at, @source.high_water_at, @source.consecutive_failures ]
  end

  test "the file's MBIDs reach the name variant and link the catalogue by MBID" do
    deliver(scrobble_body(AT))
    v = Scrobble.sole.name_variant
    assert_equal [ ARTIST_MBID, RECORDING_MBID, RELEASE_MBID ], [ v.artist_mbid, v.track_mbid, v.album_mbid ]
    assert_equal [ "mbid", "mbid", "mbid" ], [ v.artist_match, v.track_match, v.album_match ]
    assert_equal ARTIST_MBID, v.artist.mbid
  end

  test "a retried submission of the same play is seen again, never stored twice" do
    deliver(scrobble_body(AT))
    _, outcome = deliver(scrobble_body(AT))
    assert_equal :processed, outcome
    assert_equal 1, Scrobble.count
    assert_equal 2, ListeningObservation.sole.times_seen
    assert_equal({ "seen" => 1 }, ListenSubmission.order(:id).last.recorded)
  end

  test "repeated listens stay separate plays: the same track later, and two tracks in one second" do
    deliver(scrobble_body(AT))
    deliver(scrobble_body(AT + 143))
    deliver(scrobble_body(AT + 143, track: "Another", duration_ms: 201_000)) # two players, each its own track
    assert_equal [ [ AT, 0 ], [ AT + 143, 0 ], [ AT + 143, 1 ] ], Scrobble.order(:played_at, :seq).pluck(:played_at, :seq)
  end

  test "an import of several listens is one submission, recorded oldest first" do
    body = navidrome_body("import", navidrome_listen(at: AT + 300, track: "B"), navidrome_listen(at: AT, track: "A"))
    submission, outcome = deliver(body)
    assert_equal [ :processed, 2 ], [ outcome, submission.listens_count ]
    assert_equal %w[A B], Scrobble.order(:played_at).map { |s| s.name_variant.track_name }
    assert_equal AT + 300, @source.reload.high_water_at
  end

  test "playing now is shown for the track's length and is never a submission, observation or play" do
    assert_nil accept(now_playing_body)
    assert_equal [ 0, 0, 0 ], [ ListenSubmission.count, ListeningObservation.count, Scrobble.count ]
    @source.reload
    assert_equal "Track Title", @source.now_playing_report(NOW)["track_name"]
    assert_in_delta NOW + 142.2 + 30, @source.now_playing_until, 0.001
    assert_nil @source.now_playing_report(NOW + 3.minutes), "gone once the track would have ended"

    accept(now_playing_body(duration_ms: nil))
    assert_equal NOW + 10.minutes, @source.reload.now_playing_until, "no length: shown for a while, not forever"
  end

  test "a malformed submission is kept as rejected, as sent, and the caller hears why" do
    body = navidrome_body("single", navidrome_listen)
    assert_raises(Navidrome::Malformed) { accept(body) }
    s = ListenSubmission.sole
    assert_equal [ "rejected", "single", body ], [ s.state, s.listen_type, s.body ]
    assert_match(/listened_at/, s.last_error)
    assert_equal 0, Scrobble.count

    assert_raises(Navidrome::Malformed) { accept("{not json\u0000".b) }
    assert_equal [ "rejected", nil, "{not json" ], ListenSubmission.order(:id).last.slice(:state, :listen_type, :body).values
  end

  test "processing that fails keeps the submission, backs off, and succeeds on a later attempt" do
    submission = accept(scrobble_body(AT))
    Rails.configuration.x.navidrome_ingestion_enabled = "false"
    assert_equal :failed, @ingest.process!(submission.id)
    submission.reload
    assert_equal [ "failed", 1, NOW + 2.minutes ], [ submission.state, submission.attempts, submission.next_attempt_at ]
    assert_match(/ListeningStorage::DisabledError/, submission.last_error)
    assert_equal [ 1, NOW ], @source.reload.slice(:consecutive_failures, :last_error_at).values
    assert_equal 0, Scrobble.count

    assert_equal :skipped, @ingest.process!(submission.id), "not before its retry is due"
    Rails.configuration.x.navidrome_ingestion_enabled = "true"
    @clock = NOW + 2.minutes
    assert_equal :processed, @ingest.process!(submission.id)
    assert_equal [ "processed", 2, nil ], submission.reload.slice(:state, :attempts, :next_attempt_at).values
    assert_equal [ 1, 0 ], [ Scrobble.count, @source.reload.consecutive_failures ]
  end

  test "backoff doubles from two minutes up to six hours" do
    assert_equal [ 2, 4, 8, 16, 360, 360 ].map(&:minutes), [ 1, 2, 3, 4, 9, 30 ].map { |n| @ingest.send(:backoff, n) }
  end

  test "an error inside the recorder leaves no partial play behind and is retried" do
    submission = accept(scrobble_body(AT))
    Listening::Recorder.define_singleton_method(:new) { |*| raise ActiveRecord::ConnectionNotEstablished, "db went away" }
    begin
      assert_equal :failed, @ingest.process!(submission.id)
    ensure
      Listening::Recorder.singleton_class.send(:remove_method, :new)
    end
    assert_equal [ "failed", 0 ], [ submission.reload.state, Scrobble.count ]
    assert_match(/ConnectionNotEstablished/, submission.last_error)
    assert_equal :processed, @ingest.process!(submission.id, force: true)
    assert_equal 1, Scrobble.count
  end

  test "the sweep queues what was missed, what is due again, and what a stopped worker left" do
    missed = accept(scrobble_body(AT))
    @clock = NOW + 2.minutes
    fresh = accept(scrobble_body(AT + 200))
    failed = accept(scrobble_body(AT + 400)).tap { |s| s.update!(state: "failed", next_attempt_at: NOW + 1.minute) }
    later = accept(scrobble_body(AT + 600)).tap { |s| s.update!(state: "failed", next_attempt_at: NOW + 1.hour) }
    stuck = accept(scrobble_body(AT + 800)).tap { |s| s.update_columns(state: "processing", updated_at: NOW - 20.minutes) }
    busy = accept(scrobble_body(AT + 900)).tap { |s| s.update_columns(state: "processing", updated_at: NOW + 1.minute) }
    accept(scrobble_body(AT + 1000)).tap { |s| s.update!(state: "processed") }

    queued = @ingest.sweep!
    assert_equal [ missed.id, failed.id, stuck.id ].sort, queued.sort
    refute_includes queued, fresh.id
    refute_includes queued, later.id
    assert_equal "processing", busy.reload.state, "a worker still on it is left alone"
    assert_equal "failed", stuck.reload.state
    assert_enqueued_jobs 3, only: NavidromeSubmissionJob
  end

  test "the sweep job does nothing while Navidrome is switched off" do
    accept(scrobble_body(AT))
    Rails.configuration.x.navidrome_ingestion_enabled = "false"
    travel_to(NOW + 1.hour) { NavidromeSweepJob.perform_now }
    assert_no_enqueued_jobs only: NavidromeSubmissionJob
  end

  test "rejected and failed submissions can be processed again on request" do
    rejected = ListeningStorage.writing_for("navidrome") do
      ListenSubmission.create!(listening_source: @source, user: @user, body: scrobble_body(AT), state: "rejected", last_error: "an old bug", received_at: NOW)
    end
    assert_equal :skipped, @ingest.process!(rejected.id), "never retried by itself"
    assert_equal :processed, @ingest.process!(rejected.id, force: true)
    assert_equal 1, Scrobble.count
  end

  test "nothing is stored while Navidrome is switched off, and Last.fm's switch never lets it in" do
    Rails.configuration.x.navidrome_ingestion_enabled = "false"
    assert_raises(ListeningStorage::DisabledError) { accept(scrobble_body(AT)) }
    assert_equal 0, ListenSubmission.count
  end

  test "a Navidrome play is never linked to another source's play by time alone; the same track nearby goes to review" do
    Rails.configuration.x.history_import_enabled = "true"
    lastfm = scrobble(@user, at: AT - 100, variant: variant(artist: "Track Artist", track: "Track Title", album: "Track Album"))
    Rails.configuration.x.history_import_enabled = "false"
    deliver(scrobble_body(AT))
    o = ListeningObservation.sole
    assert_equal [ "pending_review", nil ], [ o.link_state, o.scrobble_id ]
    assert_equal "unknown_timestamp_kind", o.match_evidence["reason"]
    assert_equal [ lastfm.id ], Scrobble.pluck(:id), "the Last.fm play is untouched and nothing was added"

    deliver(scrobble_body(AT + 3600, track: "Elsewhere"))
    assert_equal "created", ListeningObservation.order(:id).last.link_state, "no play nearby: a new play"
  end

  test "two reports of one track seconds apart stay two plays: Runout can't tell a double report from two clients' repeats" do
    # Navidrome stamps end of playback for players that report playback and the client's time (often
    # the start) otherwise, so a genuine repeat can arrive seconds after the previous one. Nothing is
    # discarded; docs/navidrome-plan.md §1.8 has the query that lists such pairs for a person.
    deliver(scrobble_body(AT))
    deliver(scrobble_body(AT + 4))
    assert_equal [ AT, AT + 4 ], Scrobble.order(:played_at).pluck(:played_at)
  end

  test "a Spotify report of the same track near a Navidrome play is held for review, never merged or duplicated" do
    Rails.configuration.x.spotify_ingestion_enabled.tap do |flag|
      Rails.configuration.x.spotify_ingestion_enabled = "true"
      deliver(scrobble_body(AT))
      spotify = ListeningSource.create!(user: @user, provider: "spotify", external_account_id: "spotify-1", display_name: "L", connected_at: NOW)
      end_of_play = AT + 140.5
      event = Listening::Event.new(provider: "spotify", source_event_id: (end_of_play.to_f * 1000).round.to_s, reported_at: end_of_play,
                                   reported_at_raw: end_of_play.iso8601(3), timestamp_kind: "spotify_played_at", duration_ms: 142_200,
                                   artist_name: "Track Artist", track_name: "Track Title", album_name: "Track Album",
                                   provider_track_id: "sp1", provider_album_id: "al1", provider_artist_ids: [ "ar1" ], isrc: nil, context: nil)
      result = Listening::Recorder.new(spotify, now: -> { NOW }).record!(event)
      assert_equal :pending_review, result.outcome
      assert_equal 1, Scrobble.count, "still the one Navidrome play"
    ensure
      Rails.configuration.x.spotify_ingestion_enabled = flag
    end
  end

  test "a source's submissions are deleted with it, and with the account" do
    deliver(scrobble_body(AT))
    assert_difference -> { ListenSubmission.count }, -1 do
      assert_difference -> { User.count }, -1 do
        @user.destroy!
      end
    end
  end
end
