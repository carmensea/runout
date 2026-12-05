require "test_helper"

# The reverse rule (docs/spotify-plan.md §5): a Last.fm sync that finds a play Spotify or Navidrome
# already stored links it as a Last.fm observation instead of inserting it, in either order; genuine
# repeats still count; a re-run changes nothing; ambiguity is held. Through the real job chain, with a
# synthetic Last.fm and synthetic Spotify/Navidrome reports. Synthetic data only.
class HistoryImport::LastfmReverseRuleTest < ActiveSupport::TestCase
  include HistoryHelpers
  include ImportHelpers

  CUTOFF = Time.utc(2026, 11, 4, 12)
  T = CUTOFF + 2.hours # listening after the last import

  setup do
    @flags = %i[spotify_ingestion_enabled navidrome_ingestion_enabled].to_h { |f| [ f, Rails.configuration.x.public_send(f) ] }
    @flags.each_key { |f| Rails.configuration.x.public_send("#{f}=", "true") }
    travel_to CUTOFF
    @user = linked_user
    serve_history
    orchestrator.start!(@user)
    drain
    assert_equal "completed", run_for(@user).state
    @spotify = ListeningSource.create!(user: @user, provider: "spotify", external_account_id: "sp", display_name: "Sp", connected_at: CUTOFF)
    @navidrome = ListeningSource.create!(user: @user, provider: "navidrome", external_account_id: "nd", display_name: "Nd", connected_at: CUTOFF)
  end

  teardown { @flags.each { |f, v| Rails.configuration.x.public_send("#{f}=", v) } }

  # Spotify's report: `ended` is played_at, the end of playback.
  def spotify!(ended, track: "Song", artist: "Band", duration: 200_000)
    ms = (ended.to_f * 1000).round
    at = Time.at(Rational(ms, 1000)).utc
    event = Listening::Event.new(provider: "spotify", source_event_id: ms.to_s, reported_at: at, reported_at_raw: at.iso8601(3),
                                 timestamp_kind: "spotify_played_at", duration_ms: duration, artist_name: artist, track_name: track,
                                 album_name: "Album", provider_track_id: "sp-#{track}", provider_album_id: nil, provider_artist_ids: [],
                                 isrc: nil, context: nil)
    Listening::Recorder.new(@spotify).record!(event)
  end

  # Navidrome's report: the stamp it also sends to Last.fm.
  def navidrome!(at, track: "Song", artist: "Band")
    event = Listening::Event.new(provider: "navidrome", source_event_id: "#{at.to_i}:#{track}", reported_at: at, reported_at_raw: at.to_i.to_s,
                                 timestamp_kind: "navidrome_scrobble_time", duration_ms: 200_000, artist_name: artist, track_name: track,
                                 album_name: "Album", provider_track_id: nil, provider_album_id: nil, provider_artist_ids: [], isrc: nil,
                                 context: { "submission_client" => "Navidrome" })
    Listening::Recorder.new(@navidrome).record!(event)
  end

  def lastfm!(at, track: "Song", artist: "Band") = @fake.add(play(at, track, artist: artist).tap { |p| p.album = "Album" })

  def sync_at!(now)
    travel_to now
    run = HistoryImport::Sync.start!(@user, kind: "sync")
    drain
    assert_equal "completed", run.reload.state, run.last_error
    run
  end

  def plays(track) = Scrobble.joins(:name_variant).where(user: @user, name_variants: { track_name: track }).order(:played_at)
  def lastfm_reports(state = nil) = ListeningObservation.where(user: @user, provider: "lastfm").then { |s| state ? s.where(link_state: state) : s }
  def snapshot = [ Scrobble.where(user: @user).order(:id).pluck(:id, :played_at, :seq, :name_variant_id, :source, :removed_at),
                   ListeningObservation.where(user: @user).order(:id).pluck(:id, :scrobble_id, :link_state, :times_seen, :updated_at) ]

  test "Last.fm after Spotify: linked, not inserted; the Spotify play keeps its time and source; counts agree with Last.fm" do
    spotify = spotify!(T + 200.4).observation.scrobble
    lastfm!(T)
    run = sync_at!(T + 1.hour)

    assert_equal [ spotify.id ], plays("Song").pluck(:id), "one play"
    report = lastfm_reports("linked").sole
    assert_equal [ spotify.id, "rule", "one_same_play", "lastfm_start", T ],
                 [ report.scrobble_id, report.linked_by, report.match_evidence["reason"], report.timestamp_kind, report.reported_at ]
    assert_equal [ "spotify", Time.at((T + 200.4).to_i).utc ], [ spotify.reload.source, spotify.played_at ]
    assert_equal 0, run.committed_scrobbles
    assert_equal({ "spotify" => 1 }, HistoryImport::ManualSync.linked_for(run))
    window = ImportWindow.live.where(user: @user).order(:window_to).last
    assert_equal HistoryImport::LastfmEntries.present_count(@user.id, window.window_from, window.window_to), window.committed_count
    HistoryImport::CountCheck.run!(@user.id)
    assert_nil window.reload.count_mismatch_at, "the linked report counts on Last.fm's side"
  end

  test "Spotify after Last.fm is already handled: the Spotify report links to the Last.fm play" do
    lastfm!(T)
    sync_at!(T + 1.hour)
    lastfm_play = plays("Song").sole
    assert_equal "lastfm", lastfm_play.source

    result = spotify!(T + 200.4)
    assert_equal [ :linked, lastfm_play.id ], [ result.outcome, result.observation.scrobble_id ]
    assert_equal 1, plays("Song").count
  end

  test "Last.fm after Navidrome, and Navidrome after Last.fm: the same second and names link" do
    navidrome = navidrome!(T).observation.scrobble
    lastfm!(T)
    lastfm!(T + 10.minutes, track: "Second")
    sync_at!(T + 1.hour)
    assert_equal [ navidrome.id ], plays("Song").pluck(:id)
    assert_equal [ navidrome.id, "same_scrobble_stamp" ], lastfm_reports("linked").sole.then { |o| [ o.scrobble_id, o.match_evidence["reason"] ] }

    other = plays("Second").sole
    assert_equal "lastfm", other.source
    result = navidrome!(T + 10.minutes, track: "Second")
    assert_equal [ :linked, other.id, "same_scrobble_stamp" ], [ result.outcome, result.observation.scrobble_id, result.observation.match_evidence["reason"] ]
    assert_equal 2, Scrobble.where(user: @user).where("played_at >= ?", T).count
  end

  test "a Navidrome play a few seconds from the Last.fm one is not linked by time alone: held, never duplicated" do
    navidrome!(T + 5)
    lastfm!(T)
    sync_at!(T + 1.hour)
    assert_equal 1, plays("Song").count
    assert_equal "same_track_unexpected_time", lastfm_reports("pending_review").sole.match_evidence["reason"]
  end

  test "genuine repeats a few minutes apart each count; a repeat Spotify didn't report is a new play" do
    first = spotify!(T + 200).observation.scrobble
    second = spotify!(T + 400).observation.scrobble
    lastfm!(T)
    lastfm!(T + 200)
    lastfm!(T + 400)
    sync_at!(T + 1.hour)

    assert_equal 3, plays("Song").count
    assert_equal [ first.id, second.id ], lastfm_reports("linked").order(:reported_at).pluck(:scrobble_id)
    assert_equal [ "spotify", "spotify", "lastfm" ], plays("Song").pluck(:source)
  end

  test "re-running the sync over the same window changes nothing" do
    spotify!(T + 200.4)
    spotify!(T + 1000, track: "Close", duration: 200_000)
    lastfm!(T)
    lastfm!(T + 600, track: "Plain")
    lastfm!(T + 800, track: "Close (Live)")
    sync_at!(T + 1.hour)
    before = snapshot

    run = sync_at!(T + 2.hours) # the lookback covers the whole first sync
    assert_equal before, snapshot, "no play, report or review changed"
    assert_equal 0, run.committed_scrobbles
    summary = ImportWindow.live.where(user: @user).order(:window_to).last.last_check_summary
    assert_equal 2, summary["matched_observed"], "the linked and the held report are recognised"
  end

  test "an ambiguous match is held for review: counted as no play, never merged or duplicated" do
    spotify!(T + 200.4, track: "Song")
    lastfm!(T, track: "Song (Live)")
    sync_at!(T + 1.hour)

    held = lastfm_reports("pending_review").sole
    assert_equal [ "similar_play", nil ], [ held.match_evidence["reason"], held.scrobble_id ]
    assert_equal 1, Scrobble.where(user: @user).where("played_at >= ?", T).count
    assert_equal :kept_separate, Listening::Review.separate!(held, by: @user)
    assert_equal 2, Scrobble.where(user: @user).where("played_at >= ?", T).count

    before = snapshot
    sync_at!(T + 2.hours)
    assert_equal before, snapshot, "the decided report is the Last.fm play now; nothing is added again"
  end

  test "a Last.fm report edited after it was linked is held, never added again" do
    spotify!(T + 200.4)
    lastfm!(T)
    sync_at!(T + 1.hour)
    @fake.replace_at(@fake.plays.index { |p| p.played_at == T }, track: "Song (Edited)", artist: "Band")

    sync_at!(T + 2.hours)
    held = lastfm_reports("pending_review").sole
    assert_equal "changed_lastfm_report", held.match_evidence["reason"]
    assert_equal 1, plays("Song").count + plays("Song (Edited)").count
    assert_equal :duplicate, Listening::Review.link!(held, held.match_evidence.dig("earlier", "scrobble_id"), by: @user)
    assert_equal 1, HistoryImport::LastfmEntries.present_count(@user.id, T, T + 1),
                 "one Last.fm report, as Last.fm counts it: the edit counts in place of the report it replaced"
  end

  test "two edited reports in one second offer both earlier reports; the chosen one is the one confirmed" do
    a = spotify!(T + 200.4, track: "Alpha").observation.scrobble
    b = spotify!(T + 200.4 + 0.5, track: "Beta").observation.scrobble
    lastfm!(T, track: "Alpha")
    lastfm!(T, track: "Beta")
    sync_at!(T + 1.hour)
    assert_equal [ a.id, b.id ].sort, lastfm_reports("linked").pluck(:scrobble_id).sort
    earlier_b = lastfm_reports("linked").find_by(scrobble_id: b.id)
    @fake.plays.each_index { |i| @fake.replace_at(i, track: "#{@fake.plays[i].track} (Edit)") if @fake.plays[i].played_at == T }

    sync_at!(T + 2.hours)
    held = lastfm_reports("pending_review").order(:id).to_a
    assert_equal 2, held.size
    assert held.all? { |h| h.match_evidence["candidates"].map { |c| c["scrobble_id"] }.sort == [ a.id, b.id ].sort }, "all plausible, none guessed"
    assert held.none? { |h| h.match_evidence.key?("earlier") }
    beta = held.find { |h| h.name_variant.track_name == "Beta (Edit)" }
    assert_equal :duplicate, Listening::Review.link!(beta, b.id, by: @user)
    assert_equal earlier_b.times_seen + 1, earlier_b.reload.times_seen, "the chosen candidate's report"
    assert_equal 2, Scrobble.where(user: @user).where("played_at >= ?", T).count
  end

  test "a linked report deleted on Last.fm stops counting on Last.fm's side; the other source's play stays" do
    spotify = spotify!(T + 200.4).observation.scrobble
    lastfm!(T)
    sync_at!(T + 1.hour)
    removed = @fake.plays.select { |p| p.played_at == T }
    @fake.remove_if { |p| p.played_at == T }

    sync_at!(T + 2.hours)
    report = lastfm_reports("linked").sole
    assert report.later_values["missing_from_lastfm"]
    assert_nil spotify.reload.removed_at
    HistoryImport::CountCheck.run!(@user.id)
    assert ImportWindow.live.where(user: @user).all? { |w| w.count_mismatch_at.nil? }, "no lasting count difference"

    @fake.add(removed.first)
    sync_at!(T + 3.hours)
    assert_nil report.reload.later_values, "reported again: counted again"
    HistoryImport::CountCheck.run!(@user.id)
    assert ImportWindow.live.where(user: @user).all? { |w| w.count_mismatch_at.nil? }
  end

  test "a held report Last.fm no longer lists can't be kept as a play of its own until Last.fm lists it again" do
    spotify!(T + 200.4, track: "Song")
    lastfm!(T, track: "Song (Live)")
    sync_at!(T + 1.hour)
    held = lastfm_reports("pending_review").sole
    removed = @fake.plays.select { |p| p.played_at == T }
    @fake.remove_if { |p| p.played_at == T }
    sync_at!(T + 2.hours)

    assert held.reload.later_values["missing_from_lastfm"]
    assert_raises(Listening::Review::Invalid) { Listening::Review.separate!(held, by: @user) }
    assert_equal [ "pending_review", 0 ], [ held.reload.link_state, HistoryImport::LastfmEntries.present_count(@user.id, T, T + 1) ]

    @fake.add(removed.first)
    sync_at!(T + 3.hours)
    assert_equal :kept_separate, Listening::Review.separate!(held.reload, by: @user)
    assert_equal 1, HistoryImport::LastfmEntries.present_count(@user.id, T, T + 1)
  end

  test "Last.fm commits take the same per-user lock as Spotify and Navidrome reports" do
    seen = []
    callback = ->(*, payload) { seen << payload[:sql] if payload[:sql].include?("pg_advisory_xact_lock") }
    spotify!(T + 200.4)
    lastfm!(T)
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { sync_at!(T + 1.hour) }
    assert seen.any? { |sql| sql.include?("history:#{@user.id}") }, "the commit took the history lock"
    assert_equal "history:#{@user.id}", format(Listening::Recorder::LOCK, @user.id)
    assert_raises(HistoryImport::Sync::Busy) do
      HistoryImport::Sync.start!(@user, kind: "sync")
      HistoryImport::Sync.start!(@user, kind: "sync")
    end
  end

  test "the dry run reports what the sync then does, and writes nothing" do
    spotify!(T + 200.4)
    navidrome!(T + 900, track: "Nd")
    spotify!(T + 1600, track: "Close")
    lastfm!(T)
    lastfm!(T + 900, track: "Nd")
    lastfm!(T + 1400, track: "Close (Live)")
    lastfm!(T + 2000, track: "New one")
    travel_to T + 1.hour
    before = snapshot
    preview = HistoryImport::CatchUpPreview.new(user: @user, client: stub_client).call
    assert_equal before, snapshot
    assert_equal({ held: 1, linked_navidrome: 1, linked_spotify: 1, new: 1 }, preview.counts)
    assert_nil preview.ineligible

    sync_at!(T + 1.hour)
    assert_equal 1, lastfm_reports("pending_review").count
    assert_equal 2, lastfm_reports("linked").count
    assert_equal "lastfm", plays("New one").sole.source
    again = HistoryImport::CatchUpPreview.new(user: @user, client: stub_client).call
    assert_equal({ already_present: 4 }, again.counts)
  end

  test "the dry run's own client paces in memory: not even the shared pacing slot is written" do
    lastfm!(T)
    travel_to T + 1.hour
    slots = -> { ActiveRecord::Base.connection.select_value("SELECT count(*) FROM api_request_slots").to_i }
    before = [ slots.call, ActiveRecord::Base.connection.select_value("SELECT max(updated_at) FROM api_request_slots") ]
    with_env("LASTFM_MIN_REQUEST_INTERVAL" => "0") { assert_equal({ new: 1 }, HistoryImport::CatchUpPreview.new(user: @user).call.counts) }
    assert_equal before, [ slots.call, ActiveRecord::Base.connection.select_value("SELECT max(updated_at) FROM api_request_slots") ]
  end

  def with_env(vars)
    old = vars.keys.to_h { |k| [ k, ENV[k] ] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    old.each { |k, v| ENV[k] = v }
  end

  test "history before any other source's plays is committed exactly as before" do
    assert_equal 0, ListeningObservation.where(provider: "lastfm").count
    assert_equal Scrobble.where(user: @user).count, ImportWindow.live.where(user: @user).sum(:committed_count)
  end
end
