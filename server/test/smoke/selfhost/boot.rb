# Run with bundle exec ruby test/smoke/selfhost/boot.rb from server/.
require "securerandom"
require "minitest/autorun"

ENV.update(
  "RAILS_ENV" => "production",
  "RAILS_LOG_LEVEL" => "fatal",
  "RUNOUT_MODE" => "personal",
  "RUNOUT_LOCAL_HTTP" => "true",
  "RUNOUT_SELF_HOSTED" => "true",
  "RUNOUT_PASSKEYS_ENABLED" => "true",
  "APP_ORIGIN" => "http://localhost:80",
  "APP_ORIGINS" => "",
  "SECRET_KEY_BASE" => SecureRandom.hex(64),
  "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY" => SecureRandom.hex(32),
  "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY" => SecureRandom.hex(32),
  "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT" => SecureRandom.hex(32),
  "DATABASE_URL" => "postgresql:///unused?host=/nonexistent",
  "QUEUE_DATABASE_URL" => "postgresql:///unused_queue?host=/nonexistent"
)
%w[LASTFM_API_KEY LASTFM_SHARED_SECRET LASTFM_ALLOWED_USERNAME SPOTIFY_CLIENT_ID SPOTIFY_CLIENT_SECRET].each { |key| ENV.delete(key) }
require_relative "../../../config/environment"
require "action_dispatch/testing/integration"

# The production rate limiter uses PostgreSQL. Bypass its counter for this smoke test.
Runout::RateLimitStore::STORE.define_singleton_method(:increment) { |*| 1 }

class SelfhostBootTest < Minitest::Test
  def setup
    @browser = ActionDispatch::Integration::Session.new(Rails.application)
    @browser.host! "localhost"
  end

  def test_production_boots_without_provider_credentials
    @browser.get "/up"
    assert_equal 200, @browser.response.status
    refute Lastfm::Config.configured?
    refute Spotify::Config.configured?
    refute Rails.configuration.assume_ssl
    refute Rails.configuration.force_ssl
    assert Runout.self_hosted?
    assert_equal "http://localhost", Rails.configuration.x.app_origin
    assert_equal [ "http://localhost" ], WebAuthn.configuration.allowed_origins
    assert_equal "runout_session", Authentication::COOKIE_NAME
  end

  def test_lastfm_connection_is_unavailable_without_provider_configuration
    headers = { "Origin" => "http://localhost", "X-Requested-With" => "XMLHttpRequest" }
    @browser.post "/api/auth/lastfm/connect", as: :json, headers: headers
    assert_equal 404, @browser.response.status
  end

  def test_passkey_challenge_cookie_round_trips_over_plain_http
    headers = { "Origin" => "http://localhost", "X-Requested-With" => "XMLHttpRequest" }
    @browser.post "/api/auth/passkey/options", as: :json, headers: headers
    assert_equal 200, @browser.response.status
    assert_equal "localhost", @browser.response.parsed_body.fetch("rpId")
    cookie = @browser.response.headers.fetch("Set-Cookie")
    assert_match(/runout_webauthn_get=/, cookie)
    assert_match(/httponly/i, cookie)
    refute_match(/; secure/i, cookie)

    # An empty credential should reach parameter validation after the challenge is recovered.
    @browser.post "/api/auth/passkey", as: :json, headers: headers
    assert_equal 400, @browser.response.status
  end
end
