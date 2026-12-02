require "test_helper"

# Production answers only its own hostnames (config.hosts); the exception is the exact list in
# Runout::Origins::HOST_CHECK_EXEMPT_PATHS (docs/navidrome-plan.md §1.6). This runs Rails' own
# HostAuthorization middleware with production's hosts and exclusion, since the test environment
# checks no hosts. test/smoke/production checks the same against the built image.
class HostAuthorizationTest < ActiveSupport::TestCase
  APP = ->(_env) { [ 200, { "content-type" => "text/plain" }, [ "reached the app" ] ] }

  def status(path, host:, method: "GET")
    middleware = ActionDispatch::HostAuthorization.new(APP, [ "runout.idlewinny.com" ], exclude: ->(r) { Runout::Origins.host_check_exempt?(r) })
    Rack::MockRequest.new(middleware).request(method, path, "HTTP_HOST" => host, "HTTPS" => "on").status
  end

  test "an internal host reaches the health check and exactly the two ListenBrainz endpoints" do
    assert_equal 200, status("/up", host: "runout:3000")
    assert_equal 200, status("/api/listenbrainz/1/validate-token", host: "runout:3000")
    assert_equal 200, status("/api/listenbrainz/1/submit-listens", host: "runout:3000", method: "POST")
  end

  test "every other path is still refused for a foreign host, however it is spelled" do
    [ "/", "/api/session", "/api/overview", "/api/listening-sources", "/api/auth/lastfm",
      "/api/listenbrainz/1/", "/api/listenbrainz/1/other", "/api/listenbrainz/1/submit-listens/",
      "/api/listenbrainz/1/submit-listens.json", "/api/listenbrainz/1/submit-listens/../../session",
      "/api/listenbrainz/1/validate-token%2F..%2F..%2Fsession", "//api/listenbrainz/1/submit-listens",
      "/API/listenbrainz/1/submit-listens", "/api/listenbrainz/1/submit-listensx", "/upx", "/up/" ].each do |path|
      assert_equal 403, status(path, host: "runout:3000"), path
    end
  end

  test "the canonical host is unaffected" do
    assert_equal 200, status("/api/session", host: "runout.idlewinny.com")
  end

  test "production uses this exclusion" do
    source = Rails.root.join("config/environments/production.rb").read
    assert_includes source, "config.host_authorization = { exclude: ->(request) { Runout::Origins.host_check_exempt?(request) } }"
  end
end
