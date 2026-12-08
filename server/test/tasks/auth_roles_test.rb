require "test_helper"
require "rake"

class AuthRolesTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("auth:grant_admin")
    @user = User.create!(display_name: "Owner")
  end

  test "changes the role of the account identified by UUID and display name" do
    refute @user.admin?
    out, = run_role_task("auth:grant_admin", @user.id, "Owner")
    assert_includes out, "Set role to admin for Owner (#{@user.id})"
    assert @user.reload.admin?

    out, = run_role_task("auth:revoke_admin", @user.id, "Owner")
    assert_includes out, "Set role to member for Owner (#{@user.id})"
    refute @user.reload.admin?
  end

  test "refuses a role change when the UUID or the display name is wrong" do
    assert_raises(SystemExit) { run_role_task("auth:grant_admin", @user.id, "Someone else") }
    assert_raises(SystemExit) { run_role_task("auth:grant_admin", SecureRandom.uuid, "Owner") }
    refute @user.reload.admin?
  end

  def run_role_task(name, id, display_name)
    task = Rake::Task[name]
    task.reenable
    capture_io { task.invoke(id, display_name) }
  end
end
