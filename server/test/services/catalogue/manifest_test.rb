require "test_helper"

# Identity manifests from the library pipeline (Catalogue::Manifest; docs/navidrome-plan.md §1.10),
# in the shape of its RUNOUT-IDENTITY-CONTRACT.md. Dry run by default, idempotent, conflicts reported,
# every change reversible, plays never touched. Synthetic data only; the MBIDs are made up.
class Catalogue::ManifestTest < ActiveSupport::TestCase
  include HistoryHelpers
  include NavidromeHelpers
  include CatalogueHelpers

  NOW = Time.utc(2026, 12, 3, 12, 0, 0)
  AT = NOW - 5.days
  STUDIO = "aaaaaaaa-1111-4111-8111-000000000001".freeze
  WRONG = "aaaaaaaa-1111-4111-8111-000000000003".freeze
  OTHER = "aaaaaaaa-1111-4111-8111-000000000004".freeze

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
  end

  def row(**overrides)
    { "batch" => "2026-12-02-a", "decision" => "accept", "reasons" => %w[mbid_added],
      "file_uid" => "f" * 32, "audio_sha256" => "audio-1", "duration_ms" => 142_200,
      "old" => { "artist" => "Track Artist", "title" => "Song", "album" => "Track Album" },
      "new" => { "artist" => "Track Artist", "title" => "Song", "album" => "Track Album" },
      "navidrome_display_before" => { "artist" => "Track Artist", "title" => "Song", "album" => "Track Album", "musicBrainzId" => "" },
      "old_recording_mbid" => nil, "new_recording_mbid" => STUDIO,
      "old_release_mbid" => RELEASE_MBID, "release_mbid" => RELEASE_MBID,
      "old_artist_mbids" => [ ARTIST_MBID ], "artist_mbids" => [ ARTIST_MBID ],
      "recording_confidence" => "high", "release_confidence" => "high",
      "navidrome_id_before" => "nd-1", "old_path" => "/music/a.flac", "new_path" => "/music/b.flac" }.merge(overrides)
  end

  def lines(*rows) = rows.map(&:to_json)
  def manifest(**options) = Catalogue::Manifest.new(user: @user, clock: -> { NOW }, **options)
  def statuses(report) = report.outcomes.map { |o| [ o.level, o.status, o.reason ] }

  test "a dry run reports what it would do and writes nothing" do
    tracks = Track.count
    report = manifest.plan(lines(row), name: "identity-map.jsonl")
    assert_equal [ [ "track", :would_apply, nil ], [ "album", :already, nil ] ], statuses(report)
    assert_equal({ mbid: STUDIO, title: "Song", new: true }, report.outcomes.first.to)
    assert_equal 1, report.outcomes.first.plays
    assert_equal [ tracks, 0 ], [ Track.count, CatalogueManifestEntry.count ]
    assert_equal [ @name_only_track.id, "name" ], [ @variant.reload.track_id, @variant.track_match ]
  end

  test "applying needs the catalogue switch, not Last.fm's" do
    assert_raises(ListeningStorage::DisabledError) { manifest.apply!(lines(row)) }
    assert_equal 0, CatalogueManifestEntry.count
  end

  test "applying moves only the catalogue link, records it, and is idempotent" do
    before = play_rows
    report = catalogue_decisions { manifest.apply!(lines(row), name: "identity-map.jsonl") }
    assert_equal [ [ "track", :applied, nil ], [ "album", :already, nil ] ], statuses(report)
    track = @variant.reload.track
    assert_equal [ STUDIO, "Song", "manual" ], [ track.mbid, track.title, @variant.track_match ]
    entry = CatalogueManifestEntry.sole
    assert_equal [ "track", @name_only_track.id, "name", track.id, true, "applied", "2026-12-02-a", 1 ],
                 [ entry.level, entry.previous_id, entry.previous_match, entry.target_id, entry.created_target, entry.state, entry.batch, entry.line_number ]
    assert_equal "nd-1", entry.row["navidrome_id_before"], "the row is kept as received, context included"
    assert_equal "manifest_applied", ReviewDecision.find_by!(subject_type: "CatalogueManifestEntry").action
    assert_equal before, play_rows

    again = catalogue_decisions { manifest.apply!(lines(row)) }
    assert_equal [ [ "track", :already, nil ], [ "album", :already, nil ] ], statuses(again)
    assert_equal 1, CatalogueManifestEntry.count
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
    other_variant = nil
    catalogue_decisions do
      # A person already decided this variant's track.
      other = ListeningStorage.writing_for("catalogue") { Track.create!(artist: @variant.artist, title: "Something else", mbid: OTHER) }
      Catalogue::Decisions.assign!(@variant, :track, other, by: @user)
    end
    report = manifest.plan(lines(row))
    assert_equal [ "track", :conflict, :decided_by_a_person ], statuses(report).first

    play(AT + 1.day, track: "Twin", recording_mbid: nil)
    report = manifest.plan(lines(row("file_uid" => "a" * 32, "navidrome_display_before" => nil, "old" => { "artist" => "Track Artist", "title" => "Twin", "album" => "Track Album" }),
                                 row("file_uid" => "b" * 32, "new_recording_mbid" => OTHER, "navidrome_display_before" => nil,
                                     "old" => { "artist" => "Track Artist", "title" => "Twin", "album" => "Track Album" })))
    assert_equal [ [ "track", :conflict, :conflicting_rows ] ] * 2, statuses(report).select { |l, _, _| l == "track" }

    with_history { other_variant = Scrobble.create!(user: @user, played_at: AT - 1.day, name_variant: Scrobble.order(:played_at).last.name_variant, source: "lastfm").name_variant }
    report = manifest.plan(lines(row("navidrome_display_before" => nil, "old" => { "artist" => "Track Artist", "title" => "Twin", "album" => "Track Album" })))
    assert_equal [ [ nil, :conflict, :shared_with_other_sources ] ], statuses(report)
    assert other_variant
  end

  test "rows that can't or shouldn't be applied say why" do
    report = manifest.plan([ "{not json", "[1]", row("recording_confidence" => "medium").to_json,
                             row("navidrome_display_before" => nil, "old" => { "artist" => "Nobody", "title" => "Nothing" }).to_json,
                             row("navidrome_display_before" => nil, "old" => {}).to_json ])
    assert_equal [ [ nil, :conflict, "invalid_json" ], [ nil, :conflict, "not_an_object" ],
                   [ "track", :skipped, :confidence_below_minimum ], [ "album", :already, nil ],
                   [ nil, :skipped, :not_in_runout_raw_tags ], [ nil, :skipped, :no_old_names ] ], statuses(report)
    assert_equal :would_apply, manifest(min_confidence: "medium").plan(lines(row("recording_confidence" => "medium"))).outcomes.first.status
  end

  test "a file whose audio hash changes without file_replaced is inconsistent and not applied" do
    first = row("new_recording_mbid" => WRONG)
    second = row("audio_sha256" => "audio-2", "old_recording_mbid" => WRONG, "new_recording_mbid" => STUDIO)
    assert_equal [ [ nil, :conflict, :audio_mismatch ] ] * 2, statuses(manifest.plan(lines(first, second)))
    replaced = second.merge("reasons" => %w[file_replaced], "old_audio_sha256" => "audio-1", "new_audio_sha256" => "audio-2")
    assert_equal :would_apply, manifest.plan(lines(first, replaced)).outcomes.first.status
  end

  test "files with identical audio but different file_uid don't chain into each other" do
    mine = row("new_recording_mbid" => STUDIO)
    twin = row("file_uid" => "e" * 32, "new_recording_mbid" => WRONG,
               "navidrome_display_before" => { "artist" => "Elsewhere", "title" => "Other tags", "album" => "X" })
    report = catalogue_decisions { manifest.apply!(lines(mine, twin)) }
    assert_equal STUDIO, @variant.reload.track.mbid, "same audio_sha256, different file: no chaining"
    assert_equal [ :applied, :already, :skipped ], report.outcomes.map(&:status)
  end

  test "rows for one file chain: plays reach the file's latest recording" do
    first = row("reasons" => %w[mbid_added], "new_recording_mbid" => WRONG)
    corrected = row("reasons" => %w[mbid_corrected], "old_recording_mbid" => WRONG, "new_recording_mbid" => STUDIO,
                    "navidrome_display_before" => { "artist" => "Track Artist", "title" => "Song", "album" => "Track Album", "musicBrainzId" => WRONG })
    report = catalogue_decisions { manifest.apply!(lines(first, corrected)) }
    assert_equal STUDIO, @variant.reload.track.mbid, "not the corrected-away recording"
    assert_equal [ :applied, :already, :skipped ], report.outcomes.map(&:status), "the second row's old tags were never played"
    assert_nil Track.find_by(mbid: WRONG)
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
