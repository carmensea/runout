require "test_helper"

# Runout's ListenBrainz-compatible API as Navidrome's client uses it (docs/navidrome-plan.md §1.2;
# navidrome v0.65.0 adapters/listenbrainz/client.go). Navidrome joins the configured base URL with
# "validate-token" or "submit-listens", sends "Authorization: Token <token>", and reads the JSON
# body: `valid` and `user_name` when linking; `code` on errors, where 500 and 503 mean "keep the
# scrobble and retry later" and any other code means "drop it". Synthetic data only.
class ListenbrainzApiTest < ActionDispatch::IntegrationTest
  include HistoryHelpers
  include NavidromeHelpers
  include ActiveJob::TestHelper

  BASE = "/api/listenbrainz/1".freeze
  AT = Time.utc(2026, 12, 2, 11, 30, 5)

  setup do
    Rails.configuration.x.history_import_enabled = "false"
    @user = history_user("Owner")
    @source, @token = navidrome_source(@user, token: true)
  end

  def json = response.parsed_body

  def auth(token = @token) = { "Authorization" => "Token #{token}", "Content-Type" => "application/json; charset=UTF-8" }

  def validate(headers = auth) = get("#{BASE}/validate-token", headers: headers)

  def submit(body, headers = auth) = post("#{BASE}/submit-listens", params: body.dup, headers: headers)

  test "validate-token answers like ListenBrainz: valid with a user name, or invalid with 200" do
    validate
    assert_response :ok
    assert_equal({ "code" => 200, "message" => "Token valid.", "valid" => true, "user_name" => "Runout" }, json)
    assert_equal "no-store", response.headers["Cache-Control"]

    validate(auth("rnt_wrong"))
    assert_response :ok
    assert_equal({ "code" => 200, "message" => "Token invalid.", "valid" => false }, json)

    validate({})
    assert_response :bad_request
    assert_equal 400, json["code"]
  end

  test "Navidrome's whole journey: link, playing now, scrobble, processed into one play" do
    validate
    assert json["valid"]

    submit(now_playing_body)
    assert_response :ok
    assert_equal({ "status" => "ok" }, json)
    assert_equal "Track Title", @source.reload.now_playing_report["track_name"]

    assert_enqueued_with(job: NavidromeSubmissionJob) { submit(scrobble_body(AT)) }
    assert_response :ok
    assert_equal({ "status" => "ok" }, json)
    assert_equal [ "pending" ], ListenSubmission.pluck(:state), "stored before the answer"

    perform_enqueued_jobs
    assert_equal [ "processed" ], ListenSubmission.pluck(:state)
    play = Scrobble.sole
    assert_equal [ "navidrome", AT, @user.id ], [ play.source, play.played_at, play.user_id ]
  end

  test "a scrobble sent twice, and again after a retag, is one play: each body is kept, each answer is ok" do
    3.times do |i|
      submit(i < 2 ? scrobble_body(AT) : scrobble_body(AT, track: "Track Title (Remastered)"))
      assert_response :ok
    end
    perform_enqueued_jobs
    assert_equal [ "processed" ] * 3, ListenSubmission.pluck(:state)
    assert_equal 1, Scrobble.count
    assert_equal [ 3, "Track Title" ], [ ListeningObservation.sole.times_seen, Scrobble.sole.name_variant.track_name ]
  end

  test "submitting needs a valid token: 401, which Navidrome treats as final" do
    submit(scrobble_body(AT), { "Content-Type" => "application/json" })
    assert_response :unauthorized
    assert_equal 401, json["code"]

    submit(scrobble_body(AT), auth("rnt_#{SecureRandom.urlsafe_base64(32)}"))
    assert_response :unauthorized
    assert_equal({ "code" => 401, "error" => "Invalid authorization token." }, json)

    submit(scrobble_body(AT), auth.merge("Authorization" => "Bearer #{@token}"))
    assert_response :unauthorized
    assert_equal 0, ListenSubmission.count
  end

  test "a revoked token stops working at once; a reissued one replaces it" do
    Navidrome::Token.revoke!(@source)
    submit(scrobble_body(AT))
    assert_response :unauthorized
    validate
    assert_equal false, json["valid"]

    _, fresh = Navidrome::Token.issue!(@user)
    submit(scrobble_body(AT), auth(fresh))
    assert_response :ok
    Navidrome::Token.issue!(@user)
    submit(scrobble_body(AT + 1), auth(fresh))
    assert_response :unauthorized, "the previous token stops working when a new one is issued"
    assert_equal 1, ListeningSource.where(provider: "navidrome").count, "one source per account, reused"
  end

  test "the token is stored only as a digest and never appears in the status API" do
    assert_nil ListeningSource.where("ingest_token_digest = ? OR credentials = ?", @token, @token).first
    _, session = Session.start!(user: @user, ip_address: "127.0.0.1", user_agent: "test")
    cookies[Authentication::COOKIE_NAME] = session
    submit(now_playing_body)
    get "/api/listening-sources"
    assert_response :ok
    status = json["navidrome"]
    assert_equal [ true, "connected", "Runout", "Track Title" ], [ status["enabled"], status["state"], status["displayName"], status["nowPlaying"]["track_name"] ]
    assert_equal({ "waiting" => 0, "failed" => 0, "rejected" => 0 }, status["submissions"])
    refute_includes response.body, @token
    refute_includes response.body, @source.reload.ingest_token_digest
  end

  test "a malformed submission is refused with 400 and kept, so Navidrome doesn't retry it forever" do
    submit(navidrome_body("single", navidrome_listen))
    assert_response :bad_request
    assert_equal 400, json["code"]
    assert_match(/listened_at/, json["error"])
    assert_equal [ "rejected" ], ListenSubmission.pluck(:state)

    submit("{\"listen_type\": ")
    assert_response :bad_request
    assert_equal({ "code" => 400, "error" => "Invalid JSON document submitted." }, json)
    assert_equal 2, ListenSubmission.where(state: "rejected").count
    assert_no_enqueued_jobs only: NavidromeSubmissionJob
  end

  test "a body over the size limit is refused before it is read" do
    submit("x" * (Navidrome::Payload::MAX_BODY_BYTES + 1))
    assert_response :content_too_large
    assert_equal 413, json["code"]
    assert_equal 0, ListenSubmission.count
  end

  test "when the listen can't be stored, Navidrome is told 503 and keeps it to retry" do
    ListenSubmission.define_singleton_method(:create!) { |*, **| raise ActiveRecord::ConnectionNotEstablished, "down" }
    begin
      submit(scrobble_body(AT))
    ensure
      ListenSubmission.singleton_class.send(:remove_method, :create!)
    end
    assert_response :service_unavailable
    assert_equal 503, json["code"]
    assert_equal 0, ListenSubmission.count
  end

  test "a stored listen is acknowledged even if the queue can't take the job; the sweep will" do
    NavidromeSubmissionJob.define_singleton_method(:perform_later) { |*| raise ActiveRecord::ConnectionNotEstablished, "queue down" }
    begin
      submit(scrobble_body(AT))
    ensure
      NavidromeSubmissionJob.singleton_class.send(:remove_method, :perform_later)
    end
    assert_response :ok
    assert_equal [ "pending" ], ListenSubmission.pluck(:state)
  end

  test "a paused source answers 503, so Navidrome keeps its scrobbles until it resumes" do
    @source.update!(paused_at: Time.current)
    submit(scrobble_body(AT))
    assert_response :service_unavailable
    assert_equal 503, json["code"]
    assert_equal 0, ListenSubmission.count
    validate
    assert json["valid"], "the token is still valid"
  end

  test "while NAVIDROME_INGESTION_ENABLED is off both answer 503, so Navidrome keeps its plays, and nothing is stored" do
    Rails.configuration.x.navidrome_ingestion_enabled = "false"
    validate
    assert_response :service_unavailable
    assert_equal 503, json["code"]
    submit(scrobble_body(AT))
    assert_response :service_unavailable
    assert_equal 503, json["code"]
    submit(scrobble_body(AT), {})
    assert_response :service_unavailable, "the same answer without a token: the switch says nothing about tokens"
    assert_equal 0, ListenSubmission.count
  end

  test "no browser session or same-origin header is needed, and a browser session alone gets nothing" do
    _, session = Session.start!(user: @user, ip_address: "127.0.0.1", user_agent: "test")
    cookies[Authentication::COOKIE_NAME] = session
    submit(scrobble_body(AT), { "Content-Type" => "application/json" })
    assert_response :unauthorized, "the cookie is not a token"
    submit(scrobble_body(AT))
    assert_response :ok
  end

  test "submitted names are not written to the log" do
    log = StringIO.new
    previous = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)
    ActionController::Base.logger = Rails.logger
    begin
      submit(scrobble_body(AT, artist: "Secretive Artist"))
    ensure
      Rails.logger = previous
      ActionController::Base.logger = previous
    end
    assert_response :ok
    assert_includes log.string, "ListenbrainzApiController#submit_listens", "the request log was captured"
    assert_includes log.string, "[FILTERED]"
    refute_includes log.string, "Secretive Artist"
    refute_includes log.string, @token
  end

  test "where internal only, a browser origin's host gets 404 before the token is read; an internal name still works" do
    previous = Rails.configuration.x.listenbrainz_api_internal_only
    Rails.configuration.x.listenbrainz_api_internal_only = true
    host! URI(Rails.configuration.x.app_origin).host
    validate
    assert_response :not_found
    assert_equal 404, json["code"]
    submit("{}")
    assert_response :not_found

    host! "runout"
    validate
    assert_response :ok
    assert json["valid"]
  ensure
    Rails.configuration.x.listenbrainz_api_internal_only = previous
  end
end
