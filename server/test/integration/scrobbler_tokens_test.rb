require "test_helper"
require "tmpdir"

class ScrobblerTokensTest < ActionDispatch::IntegrationTest
  include NavidromeHelpers

  MANAGEMENT = "/api/scrobbler-tokens".freeze
  INGESTION = "/api/listenbrainz/1".freeze
  AT = Time.utc(2025, 2, 3, 12)

  setup do
    @config = Rails.configuration.x
    @flags = %i[scrobbler_ingestion_enabled spotify_history_import_enabled listenbrainz_api_internal_only file_imports_root]
                .index_with { |key| @config.public_send(key) }
    @config.scrobbler_ingestion_enabled = "true"
    @user = User.create!(display_name: "First listener")
  end

  teardown { @flags.each { |key, value| @config.public_send("#{key}=", value) } }

  test "create reveals a token once and revocation preserves its source and plays" do
    sign_in(@user)
    create_token("Music player")
    assert_response :created
    raw_token = json.fetch("token")
    assert_match(/\Arst_[a-zA-Z0-9_-]{43}\z/, raw_token)
    token = @user.scrobbler_tokens.sole
    assert_equal OpenSSL::Digest::SHA256.hexdigest(raw_token), token.token_digest
    refute_includes token.attributes.values, raw_token
    assert_equal [ token.id, "Music player", 0, nil, nil ], json.fetch("item").values_at("id", "name", "plays", "lastUsedAt", "revokedAt")
    source = token.listening_source
    assert_equal [ @user.id, "scrobbler", "Music player" ], source.values_at(:user_id, :provider, :display_name)
    assert_match(/\Ascrobbler:/, source.external_account_id)

    validate(raw_token)
    assert_response :ok
    assert_equal [ true, "Music player" ], json.values_at("valid", "user_name")
    assert_nil token.reload.last_used_at

    body = " #{scrobble_body(AT, duration_ms: nil, duration: 45)}\n"
    submit(raw_token, body)
    assert_response :ok
    assert_equal body, source.submissions.sole.body
    assert_empty source.observations
    perform_enqueued_jobs(only: NavidromeSubmissionJob)
    observation = source.observations.sole
    assert_equal [ "listen_started_at", AT, 45_000, "scrobbler" ],
                 [ observation.timestamp_kind, observation.reported_at, observation.duration_ms, observation.scrobble.source ]

    get MANAGEMENT
    assert_response :ok
    assert_equal "#{@config.app_origin}#{INGESTION}/", json.fetch("apiRoot")
    assert_equal %w[createdAt id lastUsedAt name plays revokedAt], json.fetch("tokens").sole.keys.sort
    assert_equal 1, json.dig("tokens", 0, "plays")
    assert_not_nil json.dig("tokens", 0, "lastUsedAt")
    refute_includes response.body, raw_token
    refute_includes response.body, token.token_digest

    2.times do
      delete "#{MANAGEMENT}/#{token.id}", headers: same_origin_headers
      assert_response :no_content
    end
    assert_equal "disconnected", source.reload.state
    assert_not_nil token.reload.revoked_at
    assert_equal observation.scrobble_id, @user.scrobbles.sole.id
    assert_no_difference "ListenSubmission.count" do
      submit(raw_token, body)
      assert_response :unauthorized
      assert_equal "Invalid authorization token.", json.fetch("error")
    end
    validate(raw_token)
    assert_equal false, json.fetch("valid")
    get MANAGEMENT
    assert_equal 1, json.dig("tokens", 0, "plays")
    assert_not_nil json.dig("tokens", 0, "revokedAt")
  end

  test "names must be strings of one to sixty characters and the cap applies to active tokens" do
    sign_in(@user)
    assert_no_difference [ "ScrobblerToken.count", "ListeningSource.count" ] do
      [ nil, "", "  ", "a" * 61, "a\u0000b", 42, [ "Player" ] ].each do |name|
        create_token(name)
        assert_equal [ 422, "invalid_name" ], [ response.status, json["error"] ]
      end
    end
    10.times do |index|
      create_token(index.even? ? "é" * 60 : "a")
      assert_response :created
    end
    assert_no_difference [ "ScrobblerToken.count", "ListeningSource.count" ] do
      create_token("One more")
      assert_equal [ 409, "too_many_tokens" ], [ response.status, json["error"] ]
    end

    delete "#{MANAGEMENT}/#{@user.scrobbler_tokens.active.first.id}", headers: same_origin_headers
    assert_response :no_content
    create_token("Replacement")
    assert_response :created
    assert_equal 10, @user.scrobbler_tokens.active.count
    assert_equal 11, @user.listening_sources.count
  end

  test "management is session authenticated and same origin, and operators can only list" do
    get MANAGEMENT
    assert_response :unauthorized

    token, = ScrobblerToken.issue!(@user, "Player")
    sign_in(@user)
    create_token("Cross-origin", headers: same_origin_headers.merge("Origin" => "null"))
    assert_response :forbidden
    get MANAGEMENT, headers: { "Origin" => "null" }
    assert_response :forbidden

    sign_in(@user, operator: true)
    get MANAGEMENT
    assert_response :ok
    assert_equal [ token.id ], json.fetch("tokens").pluck("id")
    create_token("Another player")
    assert_response :forbidden
    delete "#{MANAGEMENT}/#{token.id}", headers: same_origin_headers
    assert_response :forbidden
    assert_nil token.reload.revoked_at
  end

  test "creation rate limiting is per account" do
    sign_in(@user)
    20.times do
      create_token("")
      assert_response :unprocessable_content
    end
    create_token("Player")
    assert_equal [ 429, "rate_limited" ], [ response.status, json["error"] ]

    sign_in(User.create!(display_name: "Other listener"))
    create_token("Player")
    assert_response :created
  end

  test "two scrobbler sources can record separate plays with the same event id" do
    first, first_token = ScrobblerToken.issue!(@user, "First player")
    second, second_token = ScrobblerToken.issue!(@user, "Second player")

    [ first_token, second_token ].each do |token|
      submit(token)
      assert_response :ok
      perform_enqueued_jobs(only: NavidromeSubmissionJob)
    end

    observations = [ first, second ].map { |token| token.listening_source.observations.sole }
    assert_equal observations.first.source_event_id, observations.last.source_event_id
    assert_equal %w[created created], observations.map(&:link_state)
    assert_equal 2, observations.map(&:scrobble_id).uniq.size
  end

  test "tokens and plays are private to their owner even when another account has the same play" do
    token, raw_token = ScrobblerToken.issue!(@user, "Player")
    other = User.create!(display_name: "Other listener")
    _, navidrome = navidrome_source(other, token: true)
    submit(navidrome)
    assert_response :ok
    perform_enqueued_jobs(only: NavidromeSubmissionJob)
    other_play = other.scrobbles.sole

    sign_in(other)
    get MANAGEMENT
    assert_response :ok
    assert_empty json.fetch("tokens")
    delete "#{MANAGEMENT}/#{token.id}", headers: same_origin_headers
    assert_response :not_found

    submit(raw_token)
    assert_response :ok
    perform_enqueued_jobs(only: NavidromeSubmissionJob)
    observation = token.listening_source.observations.sole
    assert_equal @user.id, observation.user_id
    assert_equal @user.scrobbles.sole.id, observation.scrobble_id
    assert_not_equal other_play.id, observation.scrobble_id
    assert_equal 1, other.scrobbles.count
  end

  test "both token prefixes work internally, and only the personal prefix works on the app host" do
    @config.listenbrainz_api_internal_only = true
    _, personal = ScrobblerToken.issue!(@user, "Player")
    _, navidrome = navidrome_source(@user, token: true)
    [ [ personal, 200 ], [ navidrome, 404 ], [ "unknown", 404 ] ].each do |token, status|
      validate(token)
      assert_equal status, response.status
      assert json["valid"] if status == 200
      submit(token)
      assert_equal status, response.status
    end

    host! "internal"
    [ personal, navidrome ].each do |token|
      validate(token)
      assert_response :ok
      assert json["valid"]
      submit(token)
      assert_response :ok
    end
  end

  test "switching off personal ingestion gates management and submissions without recording anything" do
    token, raw_token = ScrobblerToken.issue!(@user, "Player")
    sign_in(@user)
    @config.scrobbler_ingestion_enabled = "false"
    get MANAGEMENT
    assert_equal [ 409, "ingestion_disabled" ], [ response.status, json["error"] ]
    create_token("Another player")
    assert_equal [ 409, "ingestion_disabled" ], [ response.status, json["error"] ]
    delete "#{MANAGEMENT}/#{token.id}", headers: same_origin_headers
    assert_equal [ 409, "ingestion_disabled" ], [ response.status, json["error"] ]

    validate(raw_token)
    assert_response :ok
    assert_equal false, json.fetch("valid")
    assert_no_difference [ "ListenSubmission.count", "ListeningObservation.count", "Scrobble.count" ] do
      submit(raw_token)
      assert_equal [ 503, 503 ], [ response.status, json["code"] ]
      submit(raw_token, now_playing_body)
      assert_response :service_unavailable
    end
    assert_nil token.reload.last_used_at
    assert_nil token.listening_source.reload.now_playing
    assert_nil token.revoked_at
  end

  test "a Navidrome stamp in the same second leaves a matching personal report for review" do
    _, navidrome = navidrome_source(@user, token: true)
    token, personal = ScrobblerToken.issue!(@user, "Player")
    submit(navidrome)
    assert_response :ok
    perform_enqueued_jobs(only: NavidromeSubmissionJob)

    submit(personal)
    assert_response :ok
    perform_enqueued_jobs(only: NavidromeSubmissionJob)
    observation = token.listening_source.observations.sole
    assert_equal "pending_review", observation.link_state
    assert_equal "navidrome", @user.scrobbles.sole.source
    assert_equal @user.scrobbles.sole.id, observation.match_evidence.fetch("candidates").sole.fetch("scrobble_id")
  end

  test "a Spotify history file and a matching personal report link to one play" do
    token, personal = ScrobblerToken.issue!(@user, "Player")
    @config.spotify_history_import_enabled = "true"
    sign_in(@user)
    path = Rails.root.join("test/fixtures/files/spotify_history/Streaming_History_Audio_0.json")

    Dir.mktmpdir("scrobbler-test") do |directory|
      @config.file_imports_root = directory
      post "/api/imports/spotify-history", params: { files: [ Rack::Test::UploadedFile.new(path.to_s, "application/json") ] },
                                          headers: same_origin_headers
      assert_response :accepted
      perform_enqueued_jobs(only: SpotifyHistoryImportJob)
    end
    file_observation = @user.file_imports.sole.observations.sole
    submit(personal, scrobble_body(AT, artist: "The Imaginary Sextant", track: "Paper Observatory", album: "Blueprints for the Moon"))
    assert_response :ok
    perform_enqueued_jobs(only: NavidromeSubmissionJob)
    assert_equal [ "linked", file_observation.scrobble_id ], token.listening_source.observations.sole.values_at(:link_state, :scrobble_id)
    assert_equal 1, @user.scrobbles.count
  end

  test "playing now updates the source and token activity without storing a play" do
    token, personal = ScrobblerToken.issue!(@user, "Player")
    source = token.listening_source
    travel_to(Time.current.change(usec: 0)) do
      assert_no_difference [ "ListenSubmission.count", "ListeningObservation.count", "Scrobble.count" ] do
        submit(personal, now_playing_body(duration_ms: 90_000))
        assert_response :ok
        assert_equal "Track Title", source.reload.now_playing_report.fetch("track_name")
        assert_equal Time.current + 2.minutes, source.now_playing_until
        first_used = token.reload.last_used_at
        assert_equal Time.current, first_used
        travel 30.seconds
        submit(personal, now_playing_body)
        assert_equal first_used, token.reload.last_used_at
        travel 30.seconds
        submit(personal, now_playing_body)
        assert_equal Time.current, token.reload.last_used_at
      end
    end
  end

  test "the 61st request in a minute is limited and another token has its own allowance" do
    _, first = ScrobblerToken.issue!(@user, "One")
    _, second = ScrobblerToken.issue!(@user, "Two")
    body = now_playing_body
    60.times do
      submit(first, body)
      assert_response :ok
    end
    submit(first, body)
    assert_equal [ 429, 429, "Rate limit exceeded." ], [ response.status, json["code"], json["error"] ]
    submit(second, body)
    assert_response :ok
  end

  test "the hourly limit applies even with room in the minute window" do
    token, personal = ScrobblerToken.issue!(@user, "Player")
    Runout::RateLimitStore::STORE.increment("scrobbler-submit:hour:#{token.id}", 299, expires_in: 1.hour)
    submit(personal, now_playing_body)
    assert_response :ok
    submit(personal, now_playing_body)
    assert_equal [ 429, 429 ], [ response.status, json["code"] ]
  end

  test "malformed personal submissions are retained as rejected without making plays" do
    token, personal = ScrobblerToken.issue!(@user, "Player")
    body = scrobble_body(AT).sub('"listened_at"', '"unexpected_field"')
    assert_no_enqueued_jobs(only: NavidromeSubmissionJob) { submit(personal, body) }
    assert_equal [ 400, 400 ], [ response.status, json["code"] ]
    assert_equal [ "rejected", body ], token.listening_source.submissions.sole.values_at(:state, :body)
    assert_empty @user.scrobbles
  end

  test "the sweep processes stored personal submissions with Navidrome off" do
    @config.navidrome_ingestion_enabled = "false"
    token, personal = ScrobblerToken.issue!(@user, "Player")
    submit(personal)
    assert_response :ok
    clear_enqueued_jobs
    travel 2.minutes do
      perform_enqueued_jobs(only: NavidromeSubmissionJob) { NavidromeSweepJob.perform_now }
    end
    assert_equal "processed", token.listening_source.submissions.sole.state
    assert_equal "scrobbler", @user.scrobbles.sole.source
  end

  private

  def sign_in(user, operator: false)
    _, session = Session.start!(user: user, ip_address: "192.0.2.1", user_agent: "test", operator: operator)
    cookies[Authentication::COOKIE_NAME] = session
  end

  def create_token(name, headers: same_origin_headers)
    post MANAGEMENT, params: { name: name }, headers: headers, as: :json
  end

  def validate(token)
    get "#{INGESTION}/validate-token", headers: { "Authorization" => "Token #{token}" }
  end

  def submit(token, body = scrobble_body(AT))
    post "#{INGESTION}/submit-listens", params: body, headers: { "Authorization" => "Token #{token}", "Content-Type" => "application/json" }
  end

  def json = response.parsed_body
end
