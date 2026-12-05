require "test_helper"

# The rollback from Voyager to Railway (docs/voyager-migration.md §7, R2), with synthetic users. Both
# "databases" live in the test database: everything Voyager recorded or changed after the freeze is
# exported, then undone (what is left is Railway, frozen at the cutover), then merged back.
class Listening::DeltaMergeTest < ActiveSupport::TestCase
  include HistoryHelpers

  CUTOVER = Time.utc(2026, 12, 1, 9, 40, 0)
  BEFORE = CUTOVER - 1.day
  AFTER = CUTOVER + 2.hours

  setup do
    @flags = %i[spotify_ingestion_enabled navidrome_ingestion_enabled].index_with { Rails.configuration.x.public_send(_1) }
    @flags.each_key { Rails.configuration.x.public_send(:"#{_1}=", "true") }
    @file = Tempfile.new("delta")
    travel_to BEFORE
    @alice = history_user("Alice")
    @alice.identities.create!(provider: "lastfm", uid: "alice")
    @bob = history_user("Bob")
    @bob.identities.create!(provider: "lastfm", uid: "bob")
    @alice_spotify = spotify_source(@alice, "alice-spotify")
    @bob_spotify = spotify_source(@bob, "bob-spotify")
    @navidrome = ListeningSource.create!(user: @alice, provider: "navidrome", external_account_id: "navidrome:#{@alice.id}", display_name: "Voyager",
                                         connected_at: BEFORE, ingest_token_digest: "digest-secret")
    @pending = @navidrome.submissions.create!(user: @alice, body: '{"listen_type":"single","n":1}', listens_count: 1, state: "pending", received_at: BEFORE)
    @bob_lastfm_play = scrobble(@bob, at: BEFORE - 1.hour, variant: variant(track: "Old", artist: "Band", album: "LP"))
    @to_remove = scrobble(@alice, at: BEFORE - 3.hours, variant: variant(track: "Gone", artist: "Band", album: "LP"))
    @old_report = record(@alice_spotify, spotify_event(BEFORE - 2.hours, "Before")).observation
  end

  teardown do
    travel_back
    @flags.each { |key, value| Rails.configuration.x.public_send(:"#{key}=", value) }
    @file.close!
  end

  def spotify_source(user, account)
    ListeningSource.create!(user: user, provider: "spotify", external_account_id: account, display_name: account, connected_at: Time.current,
                            credentials: { "refresh_token" => "SECRET-#{account}" })
  end

  def spotify_event(at, track, artist: "Band", album: "LP")
    ms = (at.to_f * 1000).round
    raw = Time.at(Rational(ms, 1000)).utc.iso8601(3)
    Listening::Event.new(provider: "spotify", source_event_id: ms.to_s, reported_at: Time.iso8601(raw), reported_at_raw: raw,
                         timestamp_kind: "spotify_played_at", duration_ms: 200_000, artist_name: artist, track_name: track, album_name: album,
                         provider_track_id: "id-#{track}", provider_album_id: "alb", provider_artist_ids: [ "art" ], isrc: nil, context: nil)
  end

  def navidrome_event(at, track)
    Listening::Event.new(provider: "navidrome", source_event_id: "#{at.to_i}:#{track}", reported_at: at, reported_at_raw: at.to_i.to_s,
                         timestamp_kind: "navidrome_scrobble_time", duration_ms: 180_000, artist_name: "Local", track_name: track, album_name: "Disc",
                         provider_track_id: nil, provider_album_id: nil, provider_artist_ids: [], isrc: nil, context: { "additional_info" => {} },
                         mbids: { artist_mbid: nil, track_mbid: "b5d1c1a2-0000-4000-8000-000000000001", album_mbid: nil })
  end

  def lastfm_event(at, track, artist: "Band", album: "LP")
    Listening::Event.new(provider: "lastfm", source_event_id: "#{at.to_i}:#{track}:0", reported_at: at, reported_at_raw: at.to_i.to_s,
                         timestamp_kind: "lastfm_start", duration_ms: nil, artist_name: artist, track_name: track, album_name: album,
                         provider_track_id: nil, provider_album_id: nil, provider_artist_ids: [], isrc: nil, context: nil)
  end

  def record(source, event) = Listening::Recorder.new(source, now: -> { Time.current }).record!(event)

  # What Voyager records or changes after the freeze, for every user and every source.
  def voyager_after_cutover!
    travel_to AFTER
    record(@alice_spotify, spotify_event(CUTOVER - 10.minutes, "Missed during the freeze"))
    record(@alice_spotify, spotify_event(CUTOVER + 30.minutes, "Voyager"))
    record(@alice_spotify, spotify_event(BEFORE - 2.hours, "Before")) # seen again
    record(@navidrome, navidrome_event(CUTOVER + 40.minutes, "Home"))
    record(@bob_spotify, spotify_event(CUTOVER + 50.minutes, "Bob's"))
    @linked = record(@bob_spotify, spotify_event(@bob_lastfm_play.played_at + 200, "Old")).observation # attests Bob's older Last.fm play
    @lastfm_new = scrobble(@bob, at: CUTOVER + 5.minutes, variant: variant(track: "Synced", artist: "Band", album: "LP"))
    # Last.fm synchronisation's reverse rule: Bob's Last.fm report of his Spotify play, kept as an observation.
    @lastfm_report = record(HistoryImport::LastfmEntries.source_for!(@bob.id), lastfm_event(CUTOVER + 50.minutes - 180, "Bob's")).observation
    @to_remove.update_columns(removed_at: AFTER)
    @pending.update!(state: "processed", attempts: 1, processed_at: AFTER, recorded: { "created" => 1 })
    poll = @bob_spotify.polls.create!(user_id: @bob.id, trigger: "schedule", started_at: AFTER, finished_at: AFTER + 1, outcome: "ok")
    @bob_spotify.gaps.create!(user_id: @bob.id, listening_poll: poll, gap_from: AFTER - 1.hour, gap_to: AFTER, detected_at: AFTER)
    @carol = history_user("Carol")
    @carol.identities.create!(provider: "lastfm", uid: "carol")
    record(spotify_source(@carol, "carol-spotify"), spotify_event(CUTOVER + 70.minutes, "Carol's"))
  end

  def export!(identity: "voyager")
    with_identity(identity) { File.open(@file.path, "w") { Listening::DeltaExport.new(since: CUTOVER).write(_1) } }
  end

  def with_identity(value)
    Listening::DeltaFingerprint.singleton_class.alias_method(:real_identity, :database_identity)
    Listening::DeltaFingerprint.define_singleton_method(:database_identity) { value }
    yield
  ensure
    Listening::DeltaFingerprint.singleton_class.alias_method(:database_identity, :real_identity)
  end

  # Railway: the cutover snapshot. Nothing written or changed after the freeze.
  def back_to_railway!
    ReviewDecision.where(created_at: CUTOVER..).delete_all
    ListeningObservation.where(received_at: CUTOVER..).delete_all
    @old_report.reload.update_columns(times_seen: 1, last_seen_at: BEFORE, updated_at: BEFORE)
    Scrobble.where(created_at: CUTOVER..).delete_all
    @to_remove.update_columns(removed_at: nil)
    ListenSubmission.where(received_at: CUTOVER..).delete_all
    @pending.update_columns(state: "pending", attempts: 0, processed_at: nil, recorded: {}, updated_at: BEFORE)
    ListeningGap.delete_all
    ListeningPoll.delete_all
    ListeningSource.where(created_at: CUTOVER..).delete_all
    Identity.where(created_at: CUTOVER..).delete_all
    User.where(created_at: CUTOVER..).delete_all
  end

  def merge!(**options) = with_identity("railway") { Listening::DeltaMerge.new(@file.path).run!(confirm_database: database, **options) }
  def verify!(**options) = with_identity("railway") { Listening::DeltaMerge.new(@file.path).verify!(confirm_database: database, **options) }
  def database = ApplicationRecord.connection.current_database
  def reports = ListeningObservation.where(received_at: CUTOVER..).order(:source_event_id).map { _1.attributes.slice(*REPORT_FIELDS) }

  REPORT_FIELDS = %w[user_id provider source_event_id reported_at_raw received_at link_state times_seen match_evidence context].freeze

  test "every user's events since the freeze arrive once, with their times, sources and reports, and verify" do
    voyager_after_cutover!
    exported = export!
    plays = Scrobble.where(created_at: CUTOVER..).order(:played_at).map { |p| [ p.user_id, p.source, p.played_at, p.seq, p.name_variant.variant_hash ] }
    before = reports
    back_to_railway!

    report = merge!

    assert report.committed, report.verification.problems.map(&:to_s).inspect
    assert_empty report.conflicts
    assert_equal exported[:sha256], report.verification.found[:fingerprint]
    assert_equal plays, Scrobble.where(created_at: CUTOVER..).order(:played_at).map { |p| [ p.user_id, p.source, p.played_at, p.seq, p.name_variant.variant_hash ] }
    assert_equal before, reports
    assert_equal 2, @old_report.reload.times_seen
    assert_equal({ "lastfm" => 1, "navidrome" => 1, "spotify" => 4 }, Scrobble.where(created_at: CUTOVER..).group(:source).count)
    assert_equal @bob_lastfm_play.id, ListeningObservation.find_by!(source_event_id: @linked.source_event_id).scrobble_id
    assert_equal [ 1, 1, 1 ], [ ListeningPoll.count, ListeningGap.count, ListenSubmission.count ]
    assert_equal ListeningPoll.sole, ListeningGap.sole.listening_poll

    navidrome = ListeningSource.find_by!(provider: "navidrome")
    assert_equal [ @alice.id, "digest-secret" ], [ navidrome.user_id, navidrome.ingest_token_digest ]
    carol = User.joins(:identities).find_by!(identities: { uid: "carol" })
    assert_nil carol.identities.sole.credentials
    assert_equal [ "disconnected", nil ], ListeningSource.find_by!(user: carol).then { [ _1.state, _1.credentials ] }
    assert_equal({ users_created: 1, sources_created: 2, plays_created: 6 }, report.tally.slice(:users_created, :sources_created, :plays_created))
  end

  test "a Last.fm report synchronised on Voyager after the freeze carries back, linked to the same play" do
    voyager_after_cutover!
    assert_equal "linked", @lastfm_report.link_state
    export!
    back_to_railway!

    assert merge!.committed

    source = ListeningSource.find_by!(provider: "lastfm", user: @bob)
    assert_equal [ @bob.id.to_s, "connected", nil ], [ source.external_account_id, source.state, source.credentials ]
    carried = ListeningObservation.find_by!(listening_source: source)
    assert_equal [ "linked", "lastfm_start" ], [ carried.link_state, carried.timestamp_kind ]
    assert_equal [ "spotify", CUTOVER + 50.minutes ], [ carried.scrobble.source, carried.scrobble.played_at ]
  end

  test "changes on Voyager to rows older than the freeze carry: a removal, a submission processed, a report seen again" do
    voyager_after_cutover!
    export!
    back_to_railway!

    report = merge!

    assert report.committed
    assert_equal AFTER, @to_remove.reload.removed_at
    assert_equal [ "processed", 1, { "created" => 1 } ], @pending.reload.then { [ _1.state, _1.attempts, _1.recorded ] }
    assert_equal 2, @old_report.reload.times_seen
    assert_equal 1, report.tally[:plays_removed_carried]
    assert_equal 1, report.tally[:submissions_state_carried]
  end

  test "repeating the merge adds nothing, and the check verifies" do
    voyager_after_cutover!
    export!
    back_to_railway!
    merge!

    report = assert_no_difference([ "Scrobble.count", "ListeningObservation.count", "ListeningPoll.count", "User.count", "ListenSubmission.count" ]) { merge! }

    assert report.committed
    assert report.unchanged?, report.tally.inspect
    ok, = verify!
    assert ok
  end

  test "a dry run reports and writes nothing, even inside an outer transaction" do
    voyager_after_cutover!
    export!
    back_to_railway!

    report = assert_no_difference([ "Scrobble.count", "ListeningObservation.count", "User.count", "ListeningSource.count" ]) do
      ApplicationRecord.transaction { merge!(dry_run: true) }
    end

    assert report.verification.ok
    assert_not report.committed
    assert_equal 6, report.tally[:plays_created]
    assert_nil @to_remove.reload.removed_at
    ok, = verify!
    assert_not ok
  end

  test "plays sharing a user, source, second and variant are matched by slot, never swapped" do
    travel_to AFTER
    at = CUTOVER + 20.minutes
    same = variant(track: "Twice", artist: "Band", album: "LP")
    first = scrobble(@alice, at: at, seq: 0, variant: same)
    second = scrobble(@alice, at: at, seq: 1, variant: same)
    export!
    first.delete # Railway has only the second

    report = merge!

    assert report.committed, report.verification.problems.map(&:to_s).inspect
    assert_equal [ 0, 1 ], Scrobble.where(user: @alice, played_at: at).order(:seq).pluck(:seq)
    assert Scrobble.exists?(second.id)
    assert_equal({ plays_created: 1, plays_present: 1 }, report.tally.slice(:plays_created, :plays_present))
  end

  test "a submission still pending but retried there carries its retry state, to the microsecond" do
    travel_to AFTER
    retry_at = AFTER + Rational(123_456, 1_000_000)
    @pending.update!(attempts: 2, last_error: "timeout", next_attempt_at: retry_at)
    export!
    @pending.update_columns(attempts: 0, last_error: nil, next_attempt_at: nil, updated_at: BEFORE)

    report = merge!

    assert report.committed, report.verification.problems.map(&:to_s).inspect
    assert_equal 1, report.tally[:submissions_state_carried]
    assert_equal [ "pending", 2, "timeout", retry_at ], @pending.reload.then { [ _1.state, _1.attempts, _1.last_error, _1.next_attempt_at ] }
  end

  test "a play whose slot is taken here by another play is not stored elsewhere: a conflict, which only its own digest accepts" do
    travel_to AFTER
    at = CUTOVER + 20.minutes
    voyager = scrobble(@bob, at: at, seq: 0, variant: variant(track: "Voyager's", artist: "Band", album: "LP"))
    export!
    voyager.delete
    scrobble(@bob, at: at, seq: 0, variant: variant(track: "Railway's", artist: "Band", album: "LP"))

    dry = merge!(dry_run: true)
    assert_match(/play user #{@bob.id} lastfm .* seq 0: slot taken/, dry.conflicts.sole.to_s)

    report = assert_no_difference("Scrobble.count") { merge!(accept_conflicts: dry.conflict_digest) }
    assert report.committed
    assert_equal 0, report.verification.found[:counts]["play"] # left out on both sides, not counted as found
    ok, = verify!(accept_conflicts: dry.conflict_digest)
    assert ok
  end

  test "Railway's own poller got there first: its plays count as present, nothing doubles" do
    voyager_after_cutover!
    export!
    back_to_railway!
    travel_to AFTER + 1.hour
    record(@bob_spotify, spotify_event(CUTOVER + 50.minutes, "Bob's"))

    report = merge!

    assert report.committed, report.verification.problems.map(&:to_s).inspect
    event_id = spotify_event(CUTOVER + 50.minutes, "Bob's").source_event_id
    assert_equal 1, Scrobble.joins(:observations).where(listening_observations: { source_event_id: event_id }).count
    assert_equal 5, report.tally[:plays_created]
  end

  test "a user is matched by sign-in identity when the UUIDs differ" do
    voyager_after_cutover!
    export!
    back_to_railway!
    other_bob = history_user("Bob elsewhere")
    Identity.where(uid: "bob").update_all(user_id: other_bob.id)
    [ ListeningSource, Scrobble, ListeningObservation ].each { _1.where(user: @bob).update_all(user_id: other_bob.id) }
    @bob.delete

    report = merge!

    assert report.committed, report.verification.problems.map(&:to_s).inspect
    assert_equal 1, report.tally[:users_matched_by_identity_present]
    assert_equal 2, Scrobble.where(user: other_bob, created_at: CUTOVER..).count
    assert_equal other_bob.id.to_s, ListeningSource.find_by!(provider: "lastfm").external_account_id
  end

  test "refuses a user whose identity belongs to someone else here, and a source of another user" do
    voyager_after_cutover!
    export!
    back_to_railway!
    dave = history_user("Dave")
    Identity.where(uid: "bob").update_all(user_id: dave.id)

    error = assert_raises(Listening::DeltaMerge::Refused) { merge! }
    assert_match(/another user/, error.message)

    Identity.where(uid: "bob").update_all(user_id: @bob.id)
    @bob_spotify.update_columns(user_id: @alice.id)
    assert_raises(Listening::DeltaMerge::Refused) { merge! }
  end

  test "a disagreement is a conflict: nothing is forced, and only the dry run's exact list can be accepted" do
    voyager_after_cutover!
    export!
    back_to_railway!
    travel_to AFTER + 1.hour
    # Here, Bob's report of his old Last.fm play was already recorded and decided differently.
    record(@bob_spotify, spotify_event(@bob_lastfm_play.played_at + 200, "Old"))
    ListeningObservation.find_by!(source_event_id: @linked.source_event_id).update_columns(link_state: "duplicate", scrobble_id: nil)

    dry = merge!(dry_run: true)
    assert_match(/linked there, duplicate here/, dry.conflicts.sole.to_s)
    assert dry.conflict_digest

    assert_no_difference("Scrobble.count") { assert_not merge!.committed }
    assert_not merge!(accept_conflicts: "0000000000000000").committed

    report = merge!(accept_conflicts: dry.conflict_digest)
    assert report.committed
    assert report.accepted
    assert_equal "duplicate", ListeningObservation.find_by!(source_event_id: @linked.source_event_id).link_state
    ok, = verify!(accept_conflicts: dry.conflict_digest)
    assert ok
  end

  test "accepting conflicts never waives a difference that isn't one of them" do
    voyager_after_cutover!
    export!
    back_to_railway!
    travel_to AFTER + 1.hour
    record(@bob_spotify, spotify_event(@bob_lastfm_play.played_at + 200, "Old"))
    ListeningObservation.find_by!(source_event_id: @linked.source_event_id).update_columns(link_state: "duplicate", scrobble_id: nil)
    # Unrelated: Railway holds Bob's poll with another outcome. The merge finds it present; verification doesn't.
    @bob_spotify.polls.create!(user_id: @bob.id, trigger: "schedule", started_at: AFTER, finished_at: AFTER + 1, outcome: "failed")
    dry = merge!(dry_run: true)

    report = merge!(accept_conflicts: dry.conflict_digest)

    assert_not report.committed
    assert(report.verification.problems.any? { _1.key.start_with?("poll") })
  end

  test "a report that differs here in its evidence or provider data is a conflict, not verified" do
    voyager_after_cutover!
    export!
    back_to_railway!
    @old_report.reload.update_columns(context: { "type" => "elsewhere" })

    report = merge!

    assert_not report.committed
    assert_match(/reported differently here/, report.conflicts.sole.to_s)
  end

  test "a report still waiting for review here takes the decision made there, with its actor" do
    travel_to BEFORE + 1.hour
    pending = record(@alice_spotify, spotify_event(BEFORE + 30.minutes, "Undecided")).observation
    pending.update_columns(link_state: "pending_review", scrobble_id: nil)
    reviewer = history_user("Reviewer")
    travel_to AFTER
    Listening::Review.separate!(pending.reload, by: reviewer)
    decided = pending.reload.attributes.slice("link_state", "linked_by")
    export!
    ReviewDecision.where(created_at: CUTOVER..).delete_all
    ListeningObservation.where(id: pending.id).update_all(scrobble_id: nil, link_state: "pending_review", linked_by: nil, updated_at: BEFORE + 1.hour)
    Scrobble.where(created_at: CUTOVER..).delete_all

    report = merge!

    assert report.committed, report.verification.problems.map(&:to_s).inspect
    assert_equal 1, report.tally[:reviews_carried]
    assert_equal decided, pending.reload.attributes.slice("link_state", "linked_by")
    assert_equal reviewer.id, ReviewDecision.find_by!(subject_id: pending.id).decided_by_id
    assert_includes File.read(@file.path), reviewer.id
  end

  test "the export holds no credentials or tokens" do
    voyager_after_cutover!
    export!
    text = File.read(@file.path)

    assert_not_includes text, "SECRET-"
    assert_not_includes text, "digest-secret"
    assert_equal 3, text.lines.count { _1.include?('"type":"user"') }
  end

  test "refuses a changed or truncated file, the wrong or protected database, the source database, and a missing switch" do
    voyager_after_cutover!
    export!
    good = File.read(@file.path)

    assert_raises(Listening::DeltaMerge::Refused) { with_identity("railway") { Listening::DeltaMerge.new(@file.path).run!(confirm_database: "other") } }
    error = assert_raises(Listening::DeltaMerge::Refused) { with_identity("voyager") { Listening::DeltaMerge.new(@file.path).run!(confirm_database: database) } }
    assert_match(/exported from/, error.message)

    File.write(@file.path, good.sub('"Home"', '"Hone"'))
    assert_raises(Listening::DeltaMerge::Refused) { merge! }
    File.write(@file.path, good.lines[0..-2].join)
    assert_raises(Listening::DeltaMerge::Refused) { merge! }

    File.write(@file.path, good)
    Rails.configuration.x.navidrome_ingestion_enabled = "false"
    error = assert_raises(Listening::DeltaMerge::Refused) { merge! }
    assert_match(/NAVIDROME_INGESTION_ENABLED=true/, error.message)
    Rails.configuration.x.navidrome_ingestion_enabled = "true"

    connection = ApplicationRecord.connection
    connection.define_singleton_method(:current_database) { "runout_development" }
    begin
      error = assert_raises(Listening::DeltaMerge::Refused) { Listening::DeltaMerge.new(@file.path).run!(confirm_database: "runout_development") }
      assert_match(/protected/, error.message)
    ensure
      connection.singleton_class.remove_method(:current_database)
    end
  end

  test "lists what it doesn't carry instead of dropping it silently" do
    voyager_after_cutover!
    travel_to AFTER
    MetadataOverride.create!(entity_kind: "artist", provider_id: "x", field: "genres", value: [])

    assert_equal 1, Listening::DeltaExport.new(since: CUTOVER).uncarried["metadata_overrides"]
  end
end
