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

    other_admin = User.create!(display_name: "Other admin", role: "admin")
    out, = run_role_task("auth:revoke_admin", @user.id, "Owner")
    assert_includes out, "Set role to member for Owner (#{@user.id})"
    refute @user.reload.admin?
    assert other_admin.reload.admin?
  end

  test "refuses a role change when the UUID or the display name is wrong" do
    assert_raises(SystemExit) { run_role_task("auth:grant_admin", @user.id, "Someone else") }
    assert_raises(SystemExit) { run_role_task("auth:grant_admin", SecureRandom.uuid, "Owner") }
    refute @user.reload.admin?
  end

  test "refuses to revoke the last admin's role" do
    @user.update!(role: "admin")

    assert_last_admin_refusal("auth:revoke_admin", @user.id, "Owner")
    assert @user.reload.admin?
  end

  test "refuses to remove the last admin and preserves its rows" do
    @user.update!(role: "admin")
    session, = Session.start!(user: @user, ip_address: "127.0.0.1", user_agent: "Test")
    SignInLink.issue!(@user, kind: "invitation")
    link = @user.sign_in_links.sole

    assert_last_admin_refusal("auth:remove_account", @user.id, "Owner", "DELETE #{@user.id}")
    assert @user.reload.admin?
    assert Session.exists?(session.id)
    assert SignInLink.exists?(link.id)
  end

  test "granting admin again leaves the existing role untouched" do
    @user.update!(role: "admin")

    travel 1.minute do
      assert_no_changes -> { @user.reload.updated_at } do
        out, = run_role_task("auth:grant_admin", @user.id, "Owner")
        assert_includes out, "already admin"
      end
    end
    assert @user.reload.admin?
  end

  private

  def assert_last_admin_refusal(name, *args)
    out, err = capture_io do
      task = Rake::Task[name]
      task.reenable
      exit_error = assert_raises(SystemExit) { task.invoke(*args) }
      refute exit_error.success?
    end
    assert_empty out
    assert_equal "auth: Owner is the last admin; grant admin to another account first\n", err
  end

  def run_role_task(name, *args)
    task = Rake::Task[name]
    task.reenable
    capture_io { task.invoke(*args) }
  end
end

class AuthAdminsTest < ActiveSupport::TestCase
  # PostgreSQL needs a fresh transaction to set read-only mode.
  self.use_transactional_tests = false

  test "lists only admins and reports an empty list" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("auth:admins")
    users = [ User.create!(display_name: "Member") ]
    task = Rake::Task["auth:admins"]

    task.reenable
    out, = capture_io { task.invoke }
    assert_equal "No admin accounts.\n", out

    admins = %w[Owner Backup].map do |name|
      User.create!(display_name: name, role: "admin").tap { |user| users << user }
    end
    task.reenable
    out, = capture_io { task.invoke }
    assert_equal admins.sort_by(&:id).map { |user| "#{user.id} #{user.display_name}\n" }, out.lines
  ensure
    users&.each(&:destroy!)
  end
end
