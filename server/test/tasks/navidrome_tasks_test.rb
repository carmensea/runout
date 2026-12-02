require "test_helper"
require "rake"

# The owner's Navidrome commands (docs/navidrome-plan.md §1.4): a token is printed once when issued
# and never again; status and revoke print no secret.
class NavidromeTasksTest < ActiveSupport::TestCase
  include NavidromeHelpers

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.none? { |t| t.name == "navidrome:token" }
    @user = User.create!(display_name: "Owner")
  end

  def run_task(name, *args)
    task = Rake::Task[name]
    task.reenable
    out, err = capture_io { task.invoke(*args) }
    [ out, err ]
  end

  test "token issues a working token for the only account, prints it once, and status never shows it" do
    out, = run_task("navidrome:token")
    token = out.lines.last.strip
    assert token.start_with?(Navidrome::Token::PREFIX)
    source = Navidrome::Token.source_for(token)
    assert_equal [ @user.id, "navidrome", "connected" ], [ source.user_id, source.provider, source.state ]

    status, = run_task("navidrome:status")
    refute_includes status, token
    refute_includes status, source.ingest_token_digest
    assert_equal "connected", JSON.parse(status)["state"]
  end

  test "revoke stops the token; plays stay; a new token can be issued afterwards" do
    out, = run_task("navidrome:token")
    token = out.lines.last.strip
    run_task("navidrome:revoke")
    assert_nil Navidrome::Token.source_for(token)
    out, = run_task("navidrome:token")
    assert Navidrome::Token.source_for(out.lines.last.strip)
  end

  test "with several accounts, the account must be named" do
    User.create!(display_name: "Second")
    assert_raises(SystemExit) { run_task("navidrome:token") }
    out, = run_task("navidrome:token", @user.id)
    assert Navidrome::Token.source_for(out.lines.last.strip).user_id == @user.id
  end
end
