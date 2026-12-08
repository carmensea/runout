require "test_helper"

class AdminAccountsTest < ActionDispatch::IntegrationTest
  setup do
    @admin = User.create!(display_name: "Owner", role: "admin")
    @member = User.create!(display_name: "Dana")
    @account_path = "/api/admin/accounts/#{@member.id}"
    @invite_path = "/api/admin/invitations"
    @invitation = Invitations.find_active(Invitations.issue!(admin: @admin))
  end

  def sign_in_as(user, operator: false)
    _, token = Session.start!(user: user, ip_address: "127.0.0.1", user_agent: "test", operator: operator)
    cookies[Authentication::COOKIE_NAME] = token
  end

  def json = response.parsed_body

  # A GET with `as: :json` and a params hash goes out as a POST in integration tests; send GETs bare.
  def send_admin(method, path, body)
    return get(path, headers: same_origin_headers) if method == :get

    public_send(method, path, params: body, as: :json, headers: same_origin_headers)
  end

  def requests
    [
      [ :get, "/api/admin/accounts", {} ],
      [ :patch, @account_path, { role: "admin" } ],
      [ :patch, "#{@account_path}/features", { feature: "lastfm_sync", enabled: true } ],
      [ :get, @invite_path, {} ],
      [ :post, @invite_path, {} ],
      [ :delete, "#{@invite_path}/#{@invitation.id}", {} ]
    ]
  end

  test "every admin route is absent for members and visitors" do
    [ nil, @member ].each do |user|
      sign_in_as(user) if user
      requests.each do |method, path, body|
        send_admin(method, path, body)
        assert_response :not_found, "#{method} #{path}"
      end
    end
  end

  test "an admin operator session can read but cannot write" do
    sign_in_as(@admin, operator: true)
    requests.each do |method, path, body|
      send_admin(method, path, body)
      assert_response(method == :get ? :ok : :forbidden, "#{method} #{path}")
    end
  end

  test "a role change cannot demote the last admin" do
    sign_in_as(@admin)
    patch "/api/admin/accounts/#{@admin.id}", params: { role: "member" }, as: :json, headers: same_origin_headers
    assert_response :conflict
    assert_equal({ "error" => "last_admin" }, json)

    patch @account_path, params: { role: "admin" }, as: :json, headers: same_origin_headers
    assert_response :ok
    assert_equal "admin", json["role"]
    patch "/api/admin/accounts/#{@admin.id}", params: { role: "member" }, as: :json, headers: same_origin_headers
    assert_response :ok
    assert_equal "member", @admin.reload.role
  end

  test "the account list includes account metadata and feature grants can be toggled" do
    @invitation.update!(redeemed_at: Time.current, redeemed_by: @member)
    sign_in_as(@admin)
    get "/api/admin/accounts"
    assert_response :ok
    row = json.find { |account| account["id"] == @member.id }
    assert_equal %w[createdAt displayName features id invitedBy lastActiveAt passkeys recoveryCodesLeft role], row.keys.sort
    assert_equal [ nil, 0, 0, "Owner" ], row.values_at("lastActiveAt", "passkeys", "recoveryCodesLeft", "invitedBy")

    [ true, false ].each do |enabled|
      patch "#{@account_path}/features", params: { feature: "lastfm_sync", enabled: enabled }, as: :json, headers: same_origin_headers
      assert_response :ok
      assert_equal enabled, @member.reload.feature?("lastfm_sync")
    end
  end

  test "an invitation code is returned at issue time only, and active invitations can be revoked" do
    sign_in_as(@admin)
    assert_difference "Invitation.count" do
      post @invite_path, params: { note: "Pilot", days: 14 }, as: :json, headers: same_origin_headers
      assert_response :created
    end
    code = json.fetch("code")
    created = json.fetch("invitation")
    assert_equal [ "Pilot", "active", "Owner" ], created.values_at("note", "status", "createdBy")
    assert_in_delta 14.days.from_now, Time.iso8601(created.fetch("expiresAt")), 5
    active = Invitations.find_active(code)
    assert_equal created.fetch("id"), active.id

    @invitation.update!(redeemed_at: Time.current, redeemed_by: @member)
    delete "#{@invite_path}/#{@invitation.id}", headers: same_origin_headers
    assert_response :conflict
    delete "#{@invite_path}/#{active.id}", headers: same_origin_headers
    assert_response :no_content

    get @invite_path
    assert_response :ok
    refute_includes response.body, code
    assert_equal %w[redeemed revoked], json.pluck("status").sort
    assert_equal "Dana", json.find { |row| row["status"] == "redeemed" }["redeemedBy"]
  end
end
