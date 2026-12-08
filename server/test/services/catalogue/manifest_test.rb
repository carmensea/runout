require "test_helper"

# Identity manifests from the library pipeline (Catalogue::Manifest; docs/navidrome-plan.md §1.10),
# in the shape of its RUNOUT-IDENTITY-CONTRACT.md. The rule: a file's earlier plays go where its new
# plays will go. Dry run by default, idempotent, conflicts reported, every change reversible, plays
# never touched. Synthetic data only; names and MBIDs are made up.
class Catalogue::ManifestTest < ActiveSupport::TestCase
  include HistoryHelpers
  include NavidromeHelpers
  include CatalogueHelpers

  NOW = Time.utc(2026, 12, 3, 12, 0, 0)
  AT = NOW - 5.days
  STUDIO = "aaaaaaaa-1111-4111-8111-000000000001".freeze
  WRONG = "aaaaaaaa-1111-4111-8111-000000000003".freeze
  OTHER = "aaaaaaaa-1111-4111-8111-000000000004".freeze
  SINGER = "bbbbbbbb-2222-4222-8222-000000000001".freeze
  GUEST = "bbbbbbbb-2222-4222-8222-000000000002".freeze

  SHOWN = { "artist" => "Track Artist", "title" => "Song", "album" => "Track Album" }.freeze

  setup do
    Rails.configuration.x.history_import_enabled = "false"
    @user = history_user
    @source = navidrome_source(@user)
    @ingest = Navidrome::Ingest.new(now: -> { NOW })
    play(AT, track: "Song", recording_mbid: nil) # tagged before enrichment: no recording MBID
    @variant = Scrobble.sole.name_variant
    @name_only_track = @variant.track
  end

  def play(at, **options)
    submission = @ingest.accept!(@source, scrobble_body(at, **options))
    @ingest.process!(submission.id)
    Scrobble.order(:id).last
  end

  def row(**overrides)
    { "batch" => "2026-12-02-a", "decision" => "accept", "reasons" => %w[mbid_added],
      "file_uid" => "f" * 32, "same_audio" => true, "audio_sha256" => "audio-1", "duration_ms" => 142_200,
      "old" => SHOWN, "new" => SHOWN,
      "navidrome_display_before" => SHOWN.merge("musicBrainzId" => ""),
      "navidrome_display_after" => SHOWN.merge("musicBrainzId" => STUDIO),
      "display_before_file_count" => 1,
      "old_recording_mbid" => nil, "new_recording_mbid" => STUDIO,
      "old_release_mbid" => RELEASE_MBID, "release_mbid" => RELEASE_MBID,
      "old_artist_mbids" => [ ARTIST_MBID ], "artist_mbids" => [ ARTIST_MBID ],
      "recording_confidence" => "high", "release_confidence" => "high", "artist_confidence" => "high",
      "navidrome_id_before" => "nd-1", "old_path" => "/music/a.flac", "new_path" => "/music/b.flac" }.merge(overrides)
  end

  # A file whose old names nobody else used, retagged with no MBIDs at all.
  def bare_row(before, after, **overrides)
    row("reasons" => %w[retag], "old" => before, "new" => after, "navidrome_display_before" => before, "navidrome_display_after" => after,
        "new_recording_mbid" => nil, "old_release_mbid" => nil, "release_mbid" => nil, "old_artist_mbids" => [], "artist_mbids" => [],
        "recording_confidence" => "none", "release_confidence" => "none", "artist_confidence" => "none", **overrides)
  end

  def lines(*rows) = rows.map(&:to_json)
  def manifest(**options) = Catalogue::Manifest.new(user: @user, clock: -> { NOW }, **options)
  def statuses(report) = report.outcomes.map { |o| [ o.level, o.status, o.reason ] }
  def at_level(report, level) = report.outcomes.find { |o| o.level == level }

  test "a dry run reports what it would do and writes nothing" do
    counts = [ Artist.count, Album.count, Track.count ]
    report = manifest.plan(lines(row), name: "identity-map.jsonl")
    assert_equal [ [ "artist", :already, nil ], [ "album", :already, nil ], [ "track", :would_apply, nil ] ], statuses(report)
    assert_equal({ mbid: STUDIO, title: "Song", new: true }, at_level(report, "track").to)
    assert_equal 1, at_level(report, "track").plays
    assert_equal [ *counts, 0 ], [ Artist.count, Album.count, Track.count, CatalogueManifestEntry.count ]
    assert_equal [ @name_only_track.id, "name" ], [ @variant.reload.track_id, @variant.track_match ]
  end

  test "applying needs the catalogue switch, not Last.fm's" do
    assert_raises(ListeningStorage::DisabledError) { manifest.apply!(lines(row)) }
    assert_equal 0, CatalogueManifestEntry.count
  end

  test "applying moves only the catalogue link, records it, and is idempotent" do
    before = play_rows
    report = catalogue_decisions { manifest.apply!(lines(row), name: "identity-map.jsonl") }
    assert_equal [ [ "artist", :already, nil ], [ "album", :already, nil ], [ "track", :applied, nil ] ], statuses(report)
    track = @variant.reload.track
    assert_equal [ STUDIO, "Song", "manual" ], [ track.mbid, track.title, @variant.track_match ]
    entry = CatalogueManifestEntry.sole
    assert_equal [ "track", @name_only_track.id, "name", track.id, true, "applied", "2026-12-02-a", 1 ],
                 [ entry.level, entry.previous_id, entry.previous_match, entry.target_id, entry.created_target, entry.state, entry.batch, entry.line_number ]
    assert_equal "nd-1", entry.row["navidrome_id_before"], "the row is kept as received, context included"
    decision = ReviewDecision.find_by!(subject_type: "CatalogueManifestEntry")
    assert_equal [ "manifest_applied", "mbid" ], [ decision.action, decision.details["rule"] ]
    assert_equal before, play_rows

    again = catalogue_decisions { manifest.apply!(lines(row)) }
    assert_equal [ :already ] * 3, again.outcomes.map(&:status)
    assert_equal 1, CatalogueManifestEntry.count
  end

  test "the file's next play, with the new tags, lands on the same recording as its earlier plays" do
    catalogue_decisions { manifest.apply!(lines(row)) }
    later = play(AT + 1.day, track: "Song", recording_mbid: STUDIO)
    assert_equal @variant.reload.track, later.name_variant.reload.track
    assert_equal 2, Scrobble.count
  end

  test "a reversal puts the link back exactly, is audited, and can't run twice" do
    catalogue_decisions { manifest.apply!(lines(row)) }
    before = play_rows
    entries = CatalogueManifestEntry.where(batch: "2026-12-02-a")
    assert_equal [ :would_revert ], manifest.revert(entries).map(&:status)
    assert_equal "applied", entries.sole.state

    assert_equal [ :reverted ], catalogue_decisions { manifest.revert(entries, apply: true) }.map(&:status)
    assert_equal [ @name_only_track.id, "name" ], [ @variant.reload.track_id, @variant.track_match ]
    assert_equal [ "reverted", @user.id ], [ entries.sole.state, entries.sole.reverted_by_id ]
    assert_equal "manifest_reverted", ReviewDecision.order(:id).last.action
    assert_equal before, play_rows
    assert_equal [ :already ], catalogue_decisions { manifest.revert(entries, apply: true) }.map(&:status)
  end

  test "a link changed by a person after the manifest is not reverted over" do
    catalogue_decisions do
      manifest.apply!(lines(row))
      Catalogue::Decisions.assign!(@variant, :track, @name_only_track, by: @user)
      assert_equal [ [ :conflict, :changed_since ] ], manifest.revert(CatalogueManifestEntry.all, apply: true).map { |o| [ o.status, o.reason ] }
    end
    assert_equal "applied", CatalogueManifestEntry.sole.state
  end

  test "conflicts are reported and nothing is forced" do
    catalogue_decisions do
      other = ListeningStorage.writing_for("catalogue") { Track.create!(artist: @variant.artist, title: "Something else", mbid: OTHER) }
      Catalogue::Decisions.assign!(@variant, :track, other, by: @user)
    end
    assert_equal [ "track", :conflict, :decided_by_a_person ], statuses(manifest.plan(lines(row))).last

    twin = SHOWN.merge("title" => "Twin")
    play(AT + 1.day, track: "Twin", recording_mbid: nil)
    report = manifest.plan(lines(row("file_uid" => "a" * 32, "navidrome_display_before" => twin, "navidrome_display_after" => twin),
                                 row("file_uid" => "b" * 32, "new_recording_mbid" => OTHER, "navidrome_display_before" => twin, "navidrome_display_after" => twin)))
    assert_equal [ [ "track", :conflict, :conflicting_rows ] ] * 2, statuses(report).select { |l, _, _| l == "track" }

    shared = manifest.plan(lines(row("navidrome_display_before" => twin, "display_before_file_count" => 2)))
    assert_equal [ [ nil, :conflict, :old_names_shared_by_files ] ], statuses(shared)

    with_history { Scrobble.create!(user: @user, played_at: AT - 1.day, name_variant: Scrobble.order(:played_at).last.name_variant, source: "lastfm") }
    report = manifest.plan(lines(row("navidrome_display_before" => twin)))
    assert_equal [ [ nil, :conflict, :shared_with_other_sources ] ], statuses(report)
  end

  test "another user's Navidrome play prevents applying a shared variant" do
    other = history_user("other")
    other_source = navidrome_source(other)
    submission = @ingest.accept!(other_source, scrobble_body(AT, track: "Song", recording_mbid: nil))
    @ingest.process!(submission.id)
    assert_equal @variant.id, other.scrobbles.sole.name_variant_id

    expected = [ [ nil, :conflict, :shared_with_other_users ] ]
    assert_equal expected, statuses(manifest.plan(lines(row)))
    assert_equal expected, statuses(catalogue_decisions { manifest.apply!(lines(row)) })
    assert_equal @name_only_track.id, @variant.reload.track_id
    assert_equal 0, CatalogueManifestEntry.count
  end

  test "a manifest entry with the same identity belongs to the account that applied it" do
    other = history_user("other")
    change = row
    row_key = manifest.send(:row_key, change)
    catalogue_decisions do
      Catalogue::Decisions.writing do
        CatalogueManifestEntry.create!(user: other, row_key: row_key, level: "track", name_variant: @variant,
                                       row: change, target_id: @name_only_track.id, applied_at: NOW)
      end

      assert_equal :would_apply, at_level(manifest.plan(lines(change)), "track").status
      assert_equal :applied, at_level(manifest.apply!(lines(change)), "track").status
      assert_equal [ @user.id, other.id ].sort, CatalogueManifestEntry.where(row_key: row_key).pluck(:user_id).sort
      result = at_level(manifest.plan(lines(change)), "track")
      assert_equal [ :already, CatalogueManifestEntry.find_by!(user: @user).id ], [ result.status, result.entry_id ]
    end
  end

  test "rows that can't or shouldn't be applied say why" do
    report = manifest.plan([ "{not json", "[1]", row("recording_confidence" => "medium").to_json,
                             row("file_uid" => "1" * 32, "navidrome_display_before" => nil, "old" => { "artist" => "Nobody", "title" => "Nothing" }).to_json,
                             row("file_uid" => "2" * 32, "navidrome_display_before" => nil, "old" => {}).to_json ])
    assert_equal [ [ nil, :conflict, "invalid_json" ], [ nil, :conflict, "not_an_object" ],
                   [ "artist", :already, nil ], [ "album", :already, nil ], [ "track", :skipped, :confidence_below_minimum ],
                   [ nil, :skipped, :not_in_runout_raw_tags ], [ nil, :skipped, :no_old_names ] ], statuses(report)
    assert_equal :would_apply, at_level(manifest(min_confidence: "medium").plan(lines(row("recording_confidence" => "medium"))), "track").status
  end

  test "a file whose audio hash changes without file_replaced is inconsistent and not applied" do
    first = row("new_recording_mbid" => WRONG)
    second = row("audio_sha256" => "audio-2", "old_recording_mbid" => WRONG, "new_recording_mbid" => STUDIO)
    assert_equal [ [ nil, :conflict, :audio_mismatch ] ] * 2, statuses(manifest.plan(lines(first, second)))
    replaced = second.merge("reasons" => %w[file_replaced], "same_audio" => false, "old_audio_sha256" => "audio-1", "new_audio_sha256" => "audio-2")
    assert_equal :would_apply, at_level(manifest.plan(lines(first, replaced)), "track").status, "an MBID still identifies the recording"
  end

  test "files with identical audio but different file_uid don't chain into each other" do
    mine = row("new_recording_mbid" => STUDIO)
    twin = row("file_uid" => "e" * 32, "new_recording_mbid" => WRONG,
               "navidrome_display_before" => { "artist" => "Elsewhere", "title" => "Other tags", "album" => "X" })
    report = catalogue_decisions { manifest.apply!(lines(mine, twin)) }
    assert_equal STUDIO, @variant.reload.track.mbid, "same audio_sha256, different file: no chaining"
    assert_equal [ :already, :already, :applied, :skipped ], report.outcomes.map(&:status)
  end

  test "rows for one file chain: plays reach the file's latest recording" do
    first = row("reasons" => %w[mbid_added], "new_recording_mbid" => WRONG, "navidrome_display_after" => SHOWN.merge("musicBrainzId" => WRONG))
    corrected = row("reasons" => %w[mbid_corrected], "old_recording_mbid" => WRONG, "new_recording_mbid" => STUDIO,
                    "navidrome_display_before" => SHOWN.merge("musicBrainzId" => WRONG))
    report = catalogue_decisions { manifest.apply!(lines(first, corrected)) }
    assert_equal STUDIO, @variant.reload.track.mbid, "not the corrected-away recording"
    assert_equal [ :already, :already, :applied, :skipped ], report.outcomes.map(&:status), "the second row's old tags were never played"
    assert_nil Track.find_by(mbid: WRONG)
  end

  test "an MBID the pipeline removed doesn't move plays off the identified recording" do
    identified = play(AT + 2.days, track: "Known", recording_mbid: STUDIO).name_variant
    known = SHOWN.merge("title" => "Known")
    report = manifest.plan(lines(row("navidrome_display_before" => known.merge("musicBrainzId" => STUDIO), "navidrome_display_after" => known,
                                     "old_recording_mbid" => STUDIO, "new_recording_mbid" => nil)))
    assert_equal [ "track", :skipped, :mbid_removed ], statuses(report).last
    assert_equal STUDIO, identified.reload.track.mbid
  end

  # ---- Retagged without MusicBrainz IDs: follow the file ----

  test "a retag without MBIDs follows the file: earlier plays join the names it plays under now" do
    before = { "artist" => "[Unknown Artist]", "title" => "Jon Foreman - 03 - The Cure For Pain", "album" => "[Unknown Album]" }
    after = { "artist" => "Jon Foreman", "title" => "The Cure For Pain", "album" => "Limbs & Branches" }
    old = play(AT + 1.day, artist: before["artist"], track: before["title"], album: before["album"], artist_mbids: [], recording_mbid: nil,
                           release_mbid: nil, release_group_mbid: nil).name_variant
    retag = bare_row(before, after)

    report = manifest.plan(lines(retag))
    assert_equal [ :would_apply ] * 3, report.outcomes.map(&:status)
    assert_equal({ title: "Jon Foreman", new: true }, at_level(report, "artist").to)

    before_plays = play_rows
    applied = catalogue_decisions { manifest.apply!(lines(retag)) }
    assert_equal [ :applied ] * 3, applied.outcomes.map(&:status)
    assert_equal [ "Jon Foreman", "Limbs & Branches", "The Cure For Pain" ], [ old.reload.artist.name, old.album.title, old.track.title ]
    assert_equal "names", ReviewDecision.where(subject_type: "CatalogueManifestEntry").pick(:details)["rule"]
    assert_equal before_plays, play_rows

    later = play(AT + 2.days, artist: after["artist"], track: after["title"], album: after["album"], artist_mbids: [], recording_mbid: nil,
                              release_mbid: nil, release_group_mbid: nil).name_variant.reload
    assert_equal [ old.artist, old.album, old.track ], [ later.artist, later.album, later.track ], "one artist, album and recording"
    assert_equal [ :already ] * 3, catalogue_decisions { manifest.apply!(lines(retag)) }.outcomes.map(&:status)
  end

  test "following the file needs the same audio, the displayed names, and old names no other file used" do
    before = { "artist" => "[Unknown Artist]", "title" => "Track 01", "album" => "" }
    after = { "artist" => "Someone", "title" => "Real Title", "album" => "" }
    play(AT + 1.day, artist: before["artist"], track: before["title"], album: "", artist_mbids: [], recording_mbid: nil, release_mbid: nil, release_group_mbid: nil)

    assert_equal [ [ "artist", :skipped, :file_count_unknown ], [ "album", :skipped, :no_album ], [ "track", :skipped, :file_count_unknown ] ],
                 statuses(manifest.plan(lines(bare_row(before, after, "display_before_file_count" => nil))))
    assert_equal [ :audio_replaced ] * 3, manifest.plan(lines(bare_row(before, after, "same_audio" => false))).outcomes.map(&:reason)
    assert_equal [ :no_new_mbid ] * 3, manifest.plan(lines(bare_row(before, after, "navidrome_display_after" => nil))).outcomes.map(&:reason)
  end

  # ---- Artist identity ----

  test "a sole artist MBID added moves the artist link to the identified artist, where the new plays go" do
    shown = { "artist" => "Singer", "title" => "Ballad", "album" => "Hits" }
    old = play(AT + 1.day, artist: "Singer", track: "Ballad", album: "Hits", artist_mbids: [], recording_mbid: nil, release_mbid: nil, release_group_mbid: nil).name_variant
    name_only_artist = old.artist
    change = row("navidrome_display_before" => shown, "navidrome_display_after" => shown, "old" => shown, "new" => shown,
                 "old_artist_mbids" => [], "artist_mbids" => [ SINGER ], "old_release_mbid" => nil, "release_mbid" => nil, "release_confidence" => "none")
    report = catalogue_decisions { manifest.apply!(lines(change)) }
    # The artist decision re-matches the album under the identified artist: already where the new plays go.
    assert_equal [ [ "artist", :applied, nil ], [ "album", :already, nil ], [ "track", :applied, nil ] ], statuses(report)
    assert_equal [ SINGER, "Singer", "manual" ], [ old.reload.artist.mbid, old.artist.name, old.artist_match ]
    refute_equal name_only_artist, old.artist

    later = play(AT + 2.days, artist: "Singer", track: "Ballad", album: "Hits", artist_mbids: [ SINGER ], recording_mbid: STUDIO,
                              release_mbid: nil, release_group_mbid: nil).name_variant.reload
    assert_equal [ old.artist, old.album, old.track ], [ later.artist, later.album, later.track ]
  end

  test "an artist MBID needs its own confidence, or the recording's when the row gives none" do
    shown = { "artist" => "Singer", "title" => "Ballad", "album" => "Hits" }
    play(AT + 1.day, artist: "Singer", track: "Ballad", album: "Hits", artist_mbids: [], recording_mbid: nil, release_mbid: nil, release_group_mbid: nil)
    change = row("navidrome_display_before" => shown, "navidrome_display_after" => shown, "old_artist_mbids" => [], "artist_mbids" => [ SINGER ],
                 "old_release_mbid" => nil, "release_mbid" => nil)
    assert_equal [ "artist", :skipped, :confidence_below_minimum ], statuses(manifest.plan(lines(change.merge("artist_confidence" => "low")))).first
    assert_equal [ "artist", :skipped, :confidence_below_minimum ],
                 statuses(manifest.plan(lines(change.except("artist_confidence").merge("recording_confidence" => "medium")))).first
  end

  test "a credit of several artists has no artist MBID in Runout's key: the artist follows the names, unchanged" do
    shown = { "artist" => "Singer vs Guest ", "title" => "Duet ", "album" => "Split" }
    old = play(AT + 1.day, artist: shown["artist"], track: shown["title"], album: "Split", artist_mbids: [ SINGER, GUEST ], recording_mbid: nil,
                           release_mbid: nil, release_group_mbid: nil).name_variant
    change = row("navidrome_display_before" => shown, "navidrome_display_after" => shown, "old_artist_mbids" => [ SINGER, GUEST ],
                 "artist_mbids" => [ SINGER, GUEST ], "old_release_mbid" => nil, "release_mbid" => nil, "release_confidence" => "none")
    report = catalogue_decisions { manifest.apply!(lines(change)) }
    assert_equal [ [ "artist", :already, nil ], [ "album", :already, nil ], [ "track", :applied, nil ] ], statuses(report)
    assert_equal [ "Singer vs Guest ", nil ], [ old.reload.artist.name, old.artist.mbid ], "exact strings, trailing space included"
  end

  # ---- Retries Navidrome sent after the retag ----

  test "a retry held after the retag is confirmed as the earlier play when the row proves it is the same file" do
    retagged = SHOWN.merge("title" => "Song (Remastered)")
    play(AT, track: "Song (Remastered)", recording_mbid: STUDIO) # Navidrome's retry of the AT play, read with the new tags
    held = ListeningObservation.find_by!(link_state: "pending_review")
    assert_equal "possible_retagged_retry", held.match_evidence["reason"]
    change = row("navidrome_display_after" => retagged.merge("musicBrainzId" => STUDIO), "new" => retagged, "phase1_completed_at" => (AT + 1.hour).iso8601)

    assert_equal [ [ "play", :would_confirm_retry, nil ] ], statuses(manifest.plan(lines(change))).select { |l, _, _| l == "play" }
    before = play_rows
    report = catalogue_decisions { manifest.apply!(lines(change)) }
    assert_equal [ [ "play", :confirmed_retry, nil ] ], statuses(report).select { |l, _, _| l == "play" }
    assert_equal [ "duplicate", nil ], [ held.reload.link_state, held.scrobble_id ]
    assert_equal 2, ListeningObservation.where(provider: "navidrome").count, "the retried report is kept"
    assert_equal before, play_rows, "one play, unchanged"
    decision = ReviewDecision.find_by!(subject_type: "ListeningObservation", subject_id: held.id)
    assert_equal [ "manifest", "2026-12-02-a" ], [ decision.source, decision.details["batch"] ]
  end

  test "a held retry is left for a person when the row doesn't account for it" do
    play(AT, track: "Song (Remastered)", recording_mbid: STUDIO)
    other_names = row("navidrome_display_after" => SHOWN.merge("title" => "Song (Live)"))
    too_late = row("navidrome_display_after" => SHOWN.merge("title" => "Song (Remastered)"), "phase1_completed_at" => (AT - 1.hour).iso8601)
    replaced = row("navidrome_display_after" => SHOWN.merge("title" => "Song (Remastered)"), "same_audio" => false)
    [ other_names, too_late, replaced ].each do |r|
      assert_empty manifest.plan(lines(r)).outcomes.select { |o| o.level == "play" }
    end

    Rails.configuration.x.navidrome_ingestion_enabled = "false"
    retagged = row("navidrome_display_after" => SHOWN.merge("title" => "Song (Remastered)"))
    report = catalogue_decisions { manifest.apply!(lines(retagged)) }
    assert_equal [ [ "play", :skipped, :navidrome_storage_off ] ], statuses(report).select { |l, _, _| l == "play" }
    assert_equal "pending_review", ListeningObservation.find_by!(link_state: "pending_review").link_state
  end

  # ---- Batches the pipeline rolled back ----

  def reversal(line, **overrides)
    { "row_type" => "reversal", "file_uid" => "f" * 32, "batch" => "2026-12-02-a", "reverses_sha256" => Digest::SHA256.hexdigest(line),
      "reverted_at" => "2026-12-04T21:30:00Z", "restored_path" => "/music/a.flac" }.merge(overrides).to_json
  end

  test "a reversal row undoes what was applied for the row it names, once, and the row isn't applied again" do
    forward = row.to_json
    catalogue_decisions { manifest.apply!([ forward ]) }
    assert_equal STUDIO, @variant.reload.track.mbid
    before = play_rows

    map = [ forward, reversal(forward) ]
    assert_equal [ [ "track", :would_revert, nil ] ], statuses(manifest.plan(map))
    assert_equal [ [ "track", :reverted, nil ] ], statuses(catalogue_decisions { manifest.apply!(map) })
    assert_equal [ @name_only_track.id, "name" ], [ @variant.reload.track_id, @variant.track_match ]
    assert_equal [ [ "track", :already, nil ] ], statuses(catalogue_decisions { manifest.apply!(map) })
    assert_equal before, play_rows
  end

  test "a reversed row is neither applied nor chained; a later attempt for the file applies" do
    first = row("new_recording_mbid" => WRONG, "navidrome_display_after" => SHOWN.merge("musicBrainzId" => WRONG)).to_json
    retry_row = row("batch" => "2026-12-05-b").to_json
    report = catalogue_decisions { manifest.apply!([ first, reversal(first), retry_row ]) }
    assert_equal [ [ nil, :skipped, :reversed_in_map ], [ "artist", :already, nil ], [ "album", :already, nil ], [ "track", :applied, nil ] ], statuses(report)
    assert_equal STUDIO, @variant.reload.track.mbid
    assert_nil Track.find_by(mbid: WRONG)
  end

  test "a reversal naming no line here, or a row type Runout doesn't know, is reported" do
    report = manifest.plan([ reversal("{}"), row("row_type" => "something_new").to_json ])
    assert_equal [ [ nil, :skipped, :reverses_row_not_in_manifest ], [ nil, :conflict, "unknown_row_type" ] ], statuses(report)
  end

  test "the manifest is only read: the file is never written" do
    path = Rails.root.join("tmp/manifest-test-#{SecureRandom.hex(4)}.jsonl")
    File.write(path, lines(row).join("\n"))
    before = [ File.mtime(path), File.read(path) ]
    catalogue_decisions { manifest.apply!(File.readlines(path, chomp: true)) }
    assert_equal before, [ File.mtime(path), File.read(path) ]
  ensure
    FileUtils.rm_f(path)
  end
end
