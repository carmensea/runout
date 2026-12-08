require "test_helper"
require "rake"

class InvitationCodesTest < ActiveSupport::TestCase
  test "normalization accepts case, separators and Crockford aliases" do
    raw = "0111ABCDEFGHJKMN"
    row = Invitation.create!(code_digest: Session.digest(raw), expires_at: 1.day.from_now)
    assert_equal row, Invitations.find_active(" oIl1-abcd efgh-Jkmn ")
    assert_nil Invitations.find_active("oIl1!abcd-efgh-Jkmn")
  end

  test "the operator task prints a one-time code with no creator" do
    old_flag = Rails.configuration.x.passkeys_enabled
    Rails.configuration.x.passkeys_enabled = "true"
    Rails.application.load_tasks unless Rake::Task.task_defined?("auth:invite_code")
    task = Rake::Task["auth:invite_code"]
    task.reenable
    output, = capture_io { task.invoke("2", "Pilot") }
    code = output.strip
    assert_match(/\A[0-9A-HJKMNP-TV-Z]{4}(?:-[0-9A-HJKMNP-TV-Z]{4}){3}\z/, code)
    invitation = Invitations.find_active(code)
    assert_in_delta 2.days.from_now, invitation.expires_at, 5
    assert_equal [ nil, "Pilot" ], [ invitation.created_by_id, invitation.note ]
    assert_equal Session.digest(Invitations.normalize(code)), invitation.code_digest
  ensure
    task&.reenable
    Rails.configuration.x.passkeys_enabled = old_flag
  end

  test "account removal keeps its invitation spent and removes its credit as creator" do
    user = User.create!(display_name: "Dana")
    old_code = Invitations.issue!
    redeemed = Invitations.find_active(old_code)
    redeemed.update!(redeemed_by: user, redeemed_at: Time.current)
    issued = Invitations.find_active(Invitations.issue!(admin: user))

    user.destroy!

    assert_equal "redeemed", redeemed.reload.status
    assert_nil redeemed.redeemed_by_id
    assert_nil Invitations.find_active(old_code)
    assert_nil issued.reload.created_by_id
  end

  test "a raw delete of the redeemer keeps the invitation spent; a redeemer without a time is refused" do
    user = User.create!(display_name: "Erin")
    invitation = Invitations.find_active(Invitations.issue!)
    invitation.update!(redeemed_by: user, redeemed_at: Time.current)

    User.where(id: user.id).delete_all

    assert_equal "redeemed", invitation.reload.status
    assert_raises(ActiveRecord::StatementInvalid) { invitation.update_columns(redeemed_at: nil, redeemed_by_id: User.create!(display_name: "F").id) }
  end
end
