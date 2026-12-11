require "test_helper"
require "webauthn/fake_client"

module JoinTestHelpers
  def prepare_join(browser, code, name: "Dana", timezone: "America/Los_Angeles")
    browser.host! "localhost:5173"
    browser.post "/api/auth/join/options", params: { code: code, displayName: name, timezone: timezone },
                 as: :json, headers: same_origin_headers
    assert_equal 200, browser.response.status
    options = browser.response.parsed_body
    assert_equal "required", options.dig("authenticatorSelection", "residentKey")
    client = WebAuthn::FakeClient.new("http://localhost:5173")
    client.create(challenge: options.fetch("challenge"), user_verified: true)
  end

  def complete_join(browser, credential)
    browser.post "/api/auth/join", params: { credential: credential, nickname: "Phone" }, as: :json, headers: same_origin_headers
  end

  def assert_invalid_invite(browser = self)
    assert_equal 422, browser.response.status
    assert_equal({ "error" => "invite_invalid" }, browser.response.parsed_body)
  end
end

class JoinTest < ActionDispatch::IntegrationTest
  include JoinTestHelpers

  setup do
    @passkeys = Rails.configuration.x.passkeys_enabled
    @self_hosted = Rails.configuration.x.self_hosted
    Rails.configuration.x.passkeys_enabled = "true"
  end

  teardown do
    Rails.configuration.x.passkeys_enabled = @passkeys
    Rails.configuration.x.self_hosted = @self_hosted
  end

  test "a new setup link replaces a pending setup and registers one account with recovery codes" do
    Rails.configuration.x.self_hosted = true
    old_code = Invitations.issue_setup!
    old_browser = open_session
    old_credential = prepare_join(old_browser, old_code)
    new_code = Invitations.issue_setup!
    assert_nil Invitations.find_active(old_code)
    complete_join(old_browser, old_credential)
    assert_invalid_invite(old_browser)

    credential = prepare_join(self, new_code)
    complete_join(self, credential)
    assert_response :created
    assert_equal 10, response.parsed_body.fetch("recoveryCodes").size
    assert_equal 1, User.sole.webauthn_credentials.count
    assert_equal 10, User.sole.recovery_codes.unused.count
    assert_nil Invitations.find_active(new_code)
    assert_raises(Invitations::FirstAccountExists) { Invitations.issue_setup! }
  end

  test "a pending setup cannot be redeemed after another account is created" do
    Rails.configuration.x.self_hosted = true
    code = Invitations.issue_setup!
    credential = prepare_join(self, code)
    User.create!(display_name: "Existing account")

    assert_no_difference "User.count" do
      complete_join(self, credential)
      assert_invalid_invite
    end
  end

  test "the setup code is inactive with self-hosting off but ordinary invitations work" do
    Rails.configuration.x.self_hosted = true
    setup_code = Invitations.issue_setup!
    credential = prepare_join(self, setup_code)
    Rails.configuration.x.self_hosted = false
    assert_nil Invitations.find_active(setup_code)
    complete_join(self, credential)
    assert_invalid_invite
    complete_join(self, prepare_join(self, Invitations.issue!))
    assert_response :created
  end

  test "joins with a passkey and recovery codes, and another pending join cannot redeem the same code" do
    code = Invitations.issue!
    other = open_session
    losing_credential = prepare_join(other, code)
    credential = nil
    assert_no_difference [ "User.count", "Session.count", "WebauthnCredential.count" ] do
      credential = prepare_join(self, code)
    end

    complete_join(self, credential)
    assert_response :created
    assert_equal 10, response.parsed_body.fetch("recoveryCodes").size
    assert_equal({ "passkeys" => 1, "recoveryCodes" => 10, "lastfm" => false }, response.parsed_body.dig("session", "methods"))
    user = User.sole
    assert_equal [ "Dana", "America/Los_Angeles", "member" ], [ user.display_name, user.reporting_timezone, user.role ]
    assert_equal user.id, Invitation.sole.redeemed_by_id
    assert_equal "Phone", user.webauthn_credentials.sole.nickname
    assert_equal user.id, Session.find_by_token(session_cookie).user_id

    assert_no_difference [ "User.count", "Session.count", "WebauthnCredential.count", "RecoveryCode.count" ] do
      complete_join(other, losing_credential)
      assert_invalid_invite(other)
    end
  end

  test "unknown, malformed, revoked, expired and redeemed codes give the same response" do
    revoked, expired, redeemed = Array.new(3) { Invitations.issue! }
    find = ->(code) { Invitations.find_active(code) }
    find.call(revoked).update!(revoked_at: Time.current)
    find.call(expired).update!(expires_at: 1.minute.ago)
    find.call(redeemed).update!(redeemed_at: Time.current, redeemed_by: User.create!(display_name: "Already joined"))

    assert_no_difference "User.count" do
      [ "ZZZZ-ZZZZ-ZZZZ-ZZZZ", "", revoked, expired, redeemed ].each do |code|
        post "/api/auth/join/options", params: { code: code, displayName: "Dana", timezone: "UTC" },
             as: :json, headers: same_origin_headers
        assert_invalid_invite
      end
    end
  end

  test "an unverified credential leaves the code and account data untouched" do
    code = Invitations.issue!
    prepare_join(self, code)
    client = WebAuthn::FakeClient.new("http://localhost:5173")
    credential = client.create(challenge: response.parsed_body.fetch("challenge"), user_verified: false)

    assert_no_difference [ "User.count", "Session.count", "WebauthnCredential.count", "RecoveryCode.count" ] do
      complete_join(self, credential)
      assert_response :unprocessable_content
      assert_equal "passkey_rejected", response.parsed_body["error"]
    end
    assert Invitations.find_active(code)
  end

  test "invalid profiles leave the invitation active" do
    code = Invitations.issue!
    [ [ "", "UTC" ], [ "a" * 81, "UTC" ], [ "Dana", "Mars/Olympus" ] ].each do |name, timezone|
      post "/api/auth/join/options", params: { code: code, displayName: name, timezone: timezone },
           as: :json, headers: same_origin_headers
      assert_response :unprocessable_content
      assert_equal "invalid_profile", response.parsed_body["error"]
    end
    assert Invitation.sole.active?
    assert_equal 0, User.count
  end

  test "both routes refuse signed in people and answer 404 with passkeys off" do
    sign_in_via_lastfm(username: "listener")
    %w[/api/auth/join/options /api/auth/join].each do |path|
      post path, as: :json, headers: same_origin_headers
      assert_response :conflict
      assert_equal "already_signed_in", response.parsed_body["error"]
    end

    Rails.configuration.x.passkeys_enabled = "false"
    %w[/api/auth/join/options /api/auth/join].each do |path|
      post path, as: :json, headers: same_origin_headers
      assert_response :not_found
    end
  end
end

class ConcurrentJoinTest < ActionDispatch::IntegrationTest
  include JoinTestHelpers

  self.use_transactional_tests = false

  test "two concurrent join requests create one account, credential, session and set of recovery codes" do
    passkeys = Rails.configuration.x.passkeys_enabled
    Rails.configuration.x.passkeys_enabled = "true"
    code = Invitations.issue!
    invitation = Invitations.find_active(code)
    browsers = Array.new(2) { open_session }
    credentials = browsers.map { |browser| prepare_join(browser, code) }
    ready = Queue.new
    start = Queue.new

    threads = browsers.zip(credentials).map do |browser, credential|
      Thread.new do
        ready << true
        start.pop
        complete_join(browser, credential)
        browser.response.status
      end
    end
    threads.size.times { ready.pop }
    threads.size.times { start << true }

    assert_equal [ 201, 422 ], threads.map(&:value).sort
    assert_invalid_invite(browsers.find { |browser| browser.response.status == 422 })
    user = invitation.reload.redeemed_by
    assert_equal 1, User.count
    assert_equal 1, user.webauthn_credentials.count
    assert_equal 1, user.sessions.count
    assert_equal 10, user.recovery_codes.unused.count
  ensure
    threads&.each(&:join)
    if invitation
      user = invitation.reload.redeemed_by
      invitation.destroy!
      user&.destroy!
    end
    Rails.configuration.x.passkeys_enabled = passkeys
  end
end
