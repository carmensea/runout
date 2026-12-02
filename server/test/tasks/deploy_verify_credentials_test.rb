require "test_helper"
require "rake"

# deploy:verify_credentials (docs/voyager-migration.md §4): after a restore, proves the copied
# encryption keys decrypt every stored credential, printing counts only.
class DeployVerifyCredentialsTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks if Rake::Task.tasks.none? { |t| t.name == "deploy:verify_credentials" }
    @task = Rake::Task["deploy:verify_credentials"]
    @task.reenable
    user = User.create!(display_name: "Owner")
    @secret = "refresh-#{SecureRandom.hex(8)}"
    @source = ListeningSource.create!(user: user, provider: "spotify", external_account_id: "sp", connected_at: Time.current,
                                      credentials: { "refresh_token" => @secret })
    ListeningSource.create!(user: user, provider: "navidrome", external_account_id: "nd", connected_at: Time.current)
  end

  test "counts what decrypts and never prints a value" do
    out, = capture_io { @task.invoke }
    assert_equal({ "stored" => 1, "decrypted" => 1, "failed" => 0 }, JSON.parse(out)["listening_sources"])
    refute_includes out, @secret
  end

  test "fails loudly when a credential was encrypted with other keys" do
    # Raw SQL: update_all would encrypt the value with this server's keys.
    foreign = { p: "bm90IGEgcmVhbCBjaXBoZXJ0ZXh0", h: { iv: "AAAAAAAAAAAAAAAA", at: "AAAAAAAAAAAAAAAAAAAAAA==" } }.to_json
    ListeningSource.connection.exec_update("UPDATE listening_sources SET credentials = $1 WHERE id = $2", "test", [ foreign, @source.id ])
    out, = capture_io { assert_raises(SystemExit) { @task.invoke } }
    assert_equal({ "stored" => 1, "decrypted" => 0, "failed" => 1 }, JSON.parse(out)["listening_sources"])
  end
end
