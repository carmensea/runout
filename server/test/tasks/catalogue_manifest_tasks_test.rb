require "test_helper"
require "rake"

# catalogue:manifest and catalogue:manifest_revert (docs/navidrome-plan.md §1.10): dry runs by
# default, a JSON line per outcome and a summary, refusals while catalogue decisions are off.
class CatalogueManifestTasksTest < ActiveSupport::TestCase
  include HistoryHelpers
  include NavidromeHelpers
  include CatalogueHelpers

  STUDIO = "aaaaaaaa-1111-4111-8111-000000000001".freeze

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.none? { |t| t.name == "catalogue:manifest" }
    Rails.configuration.x.history_import_enabled = "false"
    @user = history_user
    source = navidrome_source(@user)
    ingest = Navidrome::Ingest.new
    ingest.process!(ingest.accept!(source, scrobble_body(2.days.ago, track: "Song", recording_mbid: nil)).id)
    @path = Rails.root.join("tmp/manifest-task-#{SecureRandom.hex(4)}.jsonl")
    row = { batch: "b1", file_uid: "a" * 32, audio_sha256: "a1", old: { artist: "Track Artist", title: "Song", album: "Track Album" },
            new: { title: "Song", album: "Track Album" }, old_release_mbid: RELEASE_MBID, release_mbid: RELEASE_MBID,
            old_artist_mbids: [ ARTIST_MBID ], artist_mbids: [ ARTIST_MBID ], new_recording_mbid: STUDIO,
            recording_confidence: "high", release_confidence: "high" }
    File.write(@path, "#{row.to_json}\n")
  end

  teardown do
    FileUtils.rm_f(@path)
    %w[FILE APPLY ID BATCH].each { |k| ENV.delete(k) }
  end

  def run_task(name, **env)
    env.each { |k, v| ENV[k.to_s] = v }
    Rake::Task[name].reenable
    capture_io { Rake::Task[name].invoke }
  end

  test "a dry run prints each outcome and a summary, and changes nothing" do
    out, err = run_task("catalogue:manifest", FILE: @path.to_s)
    lines = out.lines.map { |l| JSON.parse(l) }
    assert_equal %w[already already would_apply], lines.first(3).map { |l| l["status"] }
    assert_equal({ "summary" => { "would_apply" => 1, "already" => 2 }, "applied" => false }, lines.last)
    assert_includes err, "Dry run"
    assert_equal 0, CatalogueManifestEntry.count
  end

  test "APPLY=1 refuses while catalogue decisions are off, then applies and reverts with it on" do
    assert_raises(SystemExit) { run_task("catalogue:manifest", FILE: @path.to_s, APPLY: "1") }
    assert_equal 0, CatalogueManifestEntry.count

    catalogue_decisions do
      run_task("catalogue:manifest", FILE: @path.to_s, APPLY: "1")
      assert_equal "applied", CatalogueManifestEntry.sole.state
      out, = run_task("catalogue:manifest_revert", BATCH: "b1", APPLY: "1")
      assert_equal "reverted", JSON.parse(out.lines.first)["status"]
    end
    assert_equal "reverted", CatalogueManifestEntry.sole.state
  end
end
