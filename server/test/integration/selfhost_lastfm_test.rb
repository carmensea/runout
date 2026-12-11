require "test_helper"

class SelfhostLastfmTest < ActionDispatch::IntegrationTest
  include HistoryHelpers
  include ImportHelpers

  setup do
    travel_to Time.utc(2026, 1, 15, 12)
    keys = %i[self_hosted lastfm_sync_enabled lastfm_sync_allowed_usernames]
    @config = keys.index_with { |key| Rails.configuration.x.public_send(key) }
    Rails.configuration.x.self_hosted = true
    Rails.configuration.x.lastfm_sync_enabled = "true"
    Rails.configuration.x.lastfm_sync_allowed_usernames = [ "listener" ]
    @user = User.create!(display_name: "Test listener", reporting_timezone: "UTC")
    set_session
  end

  teardown { @config.each { |key, value| Rails.configuration.x.public_send("#{key}=", value) } }

  test "connects the allowed identity to the existing account and imports and syncs its history" do
    get "/api/listening-sources"
    assert_equal true, response.parsed_body.dig("lastfm", "connectEnabled")

    token = session_cookie
    stub_get_session(username: "Listener", key: "sk-listener")
    stub_user_info(username: "Listener", registered: Time.current.beginning_of_month.to_i)
    assert_no_difference [ "User.count", "Session.count" ] do
      callback(connect_state)
      assert_redirected_to "/settings?lastfm=connected#sources"
    end
    assert_equal token, session_cookie
    assert_equal @user.id, Identity.sole.user_id
    assert_equal Identity.sole.id, LastfmConnection.sole.identity_id
    assert_equal "Test listener", @user.reload.display_name

    get "/api/connection"
    assert_equal [ "connected", "Listener" ], response.parsed_body.values_at("status", "username")
    get "/api/import"
    assert_equal true, response.parsed_body["canStart"]
    first_play = play(1.day.ago, "First track")
    serve_history([ first_play ])
    post "/api/import", as: :json, headers: same_origin_headers
    assert_response :accepted
    drain
    assert_equal "completed", ImportRun.sole.state
    assert_equal 1, committed_plays(@user)

    travel 1.day
    serve_history([ first_play, play(1.hour.ago, "Second track") ])
    post "/api/listening-sources/lastfm/sync", as: :json, headers: same_origin_headers
    assert_response :accepted
    drain
    assert_equal "completed", @user.import_runs.find_by!(kind: "sync").state
    assert_equal 2, committed_plays(@user)
  end

  test "connection requires a same-origin request, a signed-in account and a non-operator session" do
    post "/api/auth/lastfm/connect", as: :json
    assert_response :forbidden
    set_session(operator: true)
    post "/api/auth/lastfm/connect", as: :json, headers: same_origin_headers
    assert_response :forbidden
    reset!
    post "/api/auth/lastfm/connect", as: :json, headers: same_origin_headers
    assert_response :unauthorized
  end

  test "callback refuses bad state or a different session even for the same account" do
    connect_state
    callback("wrong-state")
    assert_redirected_to "/settings?lastfm_error=state#sources"

    state = connect_state
    set_session
    callback(state)
    assert_redirected_to "/settings?lastfm_error=state#sources"

    state = connect_state
    set_session(operator: true)
    callback(state)
    assert_response :forbidden
    assert_equal 0, Identity.count
  end

  test "refuses an unconfigured Last.fm username" do
    stub_get_session(username: "other")
    stub_user_info(username: "other")
    callback(connect_state)
    assert_redirected_to "/settings?lastfm_error=account_not_allowed#sources"
    assert_equal 0, Identity.count
  end

  test "never switches accounts or updates an identity owned by another account" do
    owner = linked_user
    stub_get_session(username: "listener", key: "different-session")
    stub_user_info(username: "listener", registered: owner.lastfm_identity.registered_at.to_i)
    token = session_cookie
    callback(connect_state)
    assert_redirected_to "/settings?lastfm_error=account_taken#sources"
    assert_equal owner.id, Identity.sole.user_id
    assert_equal "sk-listener", Identity.sole.session_key
    assert_equal token, session_cookie
  end

  test "the connection is hidden and cannot start or finish with self-hosting off" do
    state = connect_state
    Rails.configuration.x.self_hosted = false
    callback(state)
    assert_redirected_to "/settings?lastfm_error=unavailable#sources"
    get "/api/listening-sources"
    assert_not response.parsed_body.fetch("lastfm").key?("connectEnabled")
    post "/api/auth/lastfm/connect", as: :json, headers: same_origin_headers
    assert_response :not_found
    assert_equal 0, Identity.count

    sign_in_via_lastfm(username: "listener")
    assert_redirected_to "/overview"
    assert_not_equal @user.id, Identity.sole.user_id
  end

  private

  def set_session(operator: false)
    _, token = Session.start!(user: @user, ip_address: "192.0.2.1", user_agent: "test", operator: operator)
    cookies[Authentication::COOKIE_NAME] = token
  end

  def connect_state
    post "/api/auth/lastfm/connect", as: :json, headers: same_origin_headers
    assert_response :ok
    url = URI(response.parsed_body.fetch("url"))
    callback_url = URI(Rack::Utils.parse_query(url.query).fetch("cb"))
    Rack::Utils.parse_query(callback_url.query).fetch("state")
  end

  def callback(state)
    get "/api/auth/lastfm/callback", params: { state: state, token: "test-token" }
  end
end
