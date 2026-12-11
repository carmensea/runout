require "test_helper"
require "rake"

class SelfhostSetupTaskTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("selfhost:setup_link")
    @task = Rake::Task["selfhost:setup_link"]
    @task.reenable
    @self_hosted = Rails.configuration.x.self_hosted
    @passkeys = Rails.configuration.x.passkeys_enabled
    Rails.configuration.x.self_hosted = true
    Rails.configuration.x.passkeys_enabled = "true"
  end

  teardown do
    Rails.configuration.x.self_hosted = @self_hosted
    Rails.configuration.x.passkeys_enabled = @passkeys
  end

  test "prints only a link with the code in the fragment and stores its digest" do
    travel_to Time.utc(2026, 1, 1)
    out, err = capture_io do
      assert_no_difference("User.count") { @task.invoke }
    end
    assert_empty err
    assert_equal 1, out.lines.size

    link = URI(out.strip)
    assert_equal "/join", link.path
    assert_nil link.query
    code = URI.decode_www_form(link.fragment).to_h.fetch("setup")
    invitation = Invitations.find_active(code)
    assert invitation.setup?
    assert_equal Session.digest(Invitations.normalize(code)), invitation.code_digest
    assert_equal 15.minutes.from_now, invitation.expires_at
    travel 15.minutes
    assert_nil Invitations.find_active(code)
  end

  test "refuses when an account exists and points to the recovery task" do
    User.create!(display_name: "Test listener")
    out, err = capture_io { assert_raises(SystemExit) { @task.invoke } }
    assert_empty out
    assert_includes err, "auth:recovery_link"
    assert_equal 0, Invitation.count
  end

  test "refuses when self-host setup or passkeys are off" do
    [ [ false, "true" ], [ true, "false" ] ].each do |self_hosted, passkeys|
      Rails.configuration.x.self_hosted = self_hosted
      Rails.configuration.x.passkeys_enabled = passkeys
      @task.reenable
      out, = capture_io { assert_raises(SystemExit) { @task.invoke } }
      assert_empty out
    end
    assert_equal 0, Invitation.count
  end
end
