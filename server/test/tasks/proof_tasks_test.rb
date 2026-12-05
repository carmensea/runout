require "test_helper"
require "rake"

# proof:synthetic_events and proof:counts (docs/voyager-migration.md §4b): synthetic post-freeze events
# only on a proof instance, then carried by the rollback tool; counts by anonymous user index.
class ProofTasksTest < ActiveSupport::TestCase
  include HistoryHelpers

  FREEZE = Time.utc(2026, 12, 1, 9, 40)

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.none? { |t| t.name == "proof:synthetic_events" }
    @flags = %i[spotify_ingestion_enabled history_import_enabled navidrome_ingestion_enabled].index_with { Rails.configuration.x.public_send(_1) }
    @env = ENV.to_h.slice("RUNOUT_PROOF", "APP_ORIGIN", "APP_ORIGINS", "SPOTIFY_CLIENT_ID", "SPOTIFY_CLIENT_SECRET", "SINCE", "USERS")
    travel_to FREEZE - 1.day
    @users = 2.times.map { |i| history_user("U#{i}").tap { scrobble(_1, at: FREEZE - (2 + i).days, variant: variant(track: "Old #{i}")) } }
    travel_back
    ENV.update("RUNOUT_PROOF" => "1", "APP_ORIGIN" => "https://runout-proof.invalid", "APP_ORIGINS" => "", "SINCE" => FREEZE.iso8601)
    ENV.delete("SPOTIFY_CLIENT_ID")
    ENV.delete("SPOTIFY_CLIENT_SECRET")
  end

  teardown do
    %w[RUNOUT_PROOF APP_ORIGIN APP_ORIGINS SPOTIFY_CLIENT_ID SPOTIFY_CLIENT_SECRET SINCE USERS].each { ENV.delete(_1) }
    ENV.update(@env)
    @flags.each { |key, value| Rails.configuration.x.public_send(:"#{key}=", value) }
    Runout::ProofNoNetwork.on = false
  end

  def run_task(name)
    task = Rake::Task[name]
    task.reenable
    out, err = capture_io { task.invoke }
    [ out, err ]
  end

  def refused(message)
    err = assert_raises(SystemExit) { run_task("proof:synthetic_events") }
    assert_equal 1, err.status
    assert_equal 0, ListeningObservation.count, message
  end

  test "refuses anywhere that is not a proof instance" do
    ENV.delete("RUNOUT_PROOF")
    refused("without RUNOUT_PROOF")
    ENV["RUNOUT_PROOF"] = "1"
    ENV["APP_ORIGIN"] = "https://runout.idlewinny.com"
    refused("with a real origin")
    ENV["APP_ORIGIN"] = "https://runout-proof.invalid"
    ENV["APP_ORIGINS"] = "https://voyager.example.ts.net"
    refused("with a real second origin")
    ENV["APP_ORIGINS"] = ""
    ENV["SPOTIFY_CLIENT_ID"] = "id"
    refused("with Spotify credentials")
  end

  test "creates every kind of post-freeze event for each user, prints only counts, and counts them by index" do
    out, = run_task("proof:synthetic_events")
    created = JSON.parse(out)["created"]
    assert_equal [ 0, 1 ], created.map { _1["user"] }
    assert(created.all? { _1.values_at("spotify", "lastfm", "decision", "removed_pre_freeze_play") == [ "created", "created", "kept_separate", 1 ] }, out)
    refute_match(/U0|U1|#{@users.first.id}/, out)

    counts = JSON.parse(run_task("proof:counts").first)
    assert_equal({ "lastfm" => 2, "spotify" => 4 }, counts["plays_since"])
    assert_equal({ "0" => 3, "1" => 3 }, counts["plays_since_by_user"])
    assert_equal({ "0" => 1, "1" => 1 }, counts["removed_since_by_user"])
    assert_equal 2, counts["decisions_since"]
    assert_equal [ 0, 0 ], counts.values_at("duplicate_observations", "duplicate_plays")
    refute_match(/#{@users.first.id}/, counts.to_json)
  end

  test "the tasks that switch storage on close this process's network first" do
    run_task("proof:synthetic_events")
    assert_raises(IOError) { Net::HTTP.new("example.invalid").start }
    assert_raises(IOError) { TCPSocket.new("127.0.0.1", 9) }
    assert_raises(IOError) { Socket.tcp("127.0.0.1", 9) }
  end

  test "seeds a synthetic archive only on an empty proof database" do
    out = capture_io { assert_raises(SystemExit) { Rake::Task["proof:seed_dataset"].tap(&:reenable).invoke } }
    assert_equal 2, User.count, out.inspect
    Scrobble.delete_all
    Identity.delete_all
    User.delete_all

    seeded = JSON.parse(run_task("proof:seed_dataset").first)
    assert_equal 3, seeded["users"]
    # 12 plays per provider per account; each decided review keeps its report as a separate Spotify play.
    assert_equal({ "lastfm" => 36, "navidrome" => 36, "spotify" => 39 }, seeded["plays"])
    assert_equal 3, seeded["decisions"]
    assert_equal 3, ListeningSource.spotify.where(state: "connected", paused_at: nil).count
    assert(ListeningSource.spotify.all? { _1.credentials["refresh_token"].present? })
    assert_equal 3, Scrobble.where.not(removed_at: nil).count
    assert_raises(IOError) { Net::HTTP.new("example.invalid").start }
  end

  test "effective_config prints booleans only" do
    ENV["SPOTIFY_CLIENT_ID"] = "id-value"
    out, = run_task("proof:effective_config")
    config = JSON.parse(out)
    assert_equal true, config["credentials_present"]["SPOTIFY_CLIENT_ID"]
    assert(config["switches"].values.all? { [ true, false ].include?(_1) })
    refute_match(/id-value/, out)
  end
end
