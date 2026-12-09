# Runout's ListenBrainz-compatible API for personal scrobblers and Navidrome (docs/navidrome-plan.md §1). Navidrome's
# ListenBrainz client (adapters/listenbrainz/client.go) is pointed here with
# ND_LISTENBRAINZ_BASEURL=<runout>/api/listenbrainz/1/ and calls two endpoints:
#
# - GET  validate-token: when a token is entered in Navidrome. 200 with `valid` true or false.
# - POST submit-listens: "playing_now" when a track starts, "single" once it counts as played.
#
# Navidrome reads the JSON body's `code`: 500 or 503 (or a body that isn't JSON) makes it keep the
# scrobble and retry later; any other error code makes it drop the scrobble. So a listen Runout
# could not store safely answers 503, and only a listen that can never be stored answers 4xx.
#
# Authenticated by "Authorization: Token <token>" only. While NAVIDROME_INGESTION_ENABLED is off both
# answer 503 and store nothing: Navidrome keeps its scrobbles and retries, so a deployment that
# forgot the switch loses no play (a 404 would make Navidrome drop them).
#
# Internal only where configured (production: config.x.listenbrainz_api_internal_only). Navidrome
# reaches Runout over the private network under an internal name, never under a browser origin, so a
# request under one of the APP_ORIGIN/APP_ORIGINS hosts answers 404 unless it presents a personal
# scrobbler token.
class ListenbrainzApiController < ActionController::API
  class RevokedToken < StandardError; end

  before_action :refuse_browser_hosts
  before_action :require_navidrome_enabled, unless: :scrobbler_request?
  before_action { response.headers["Cache-Control"] = "no-store" }

  def validate_token
    token = presented_token
    return error(400, "You need to provide an Authorization token.") if token.blank?

    if scrobbler_request?
      scrobbler = ScrobblerToken.authenticate(token) if ListeningStorage.enabled?(ScrobblerToken::PROVIDER)
      return invalid_validation unless scrobbler

      name = scrobbler.name
    else
      source = Navidrome::Token.source_for(token)
      return invalid_validation unless source

      name = source.display_name
    end

    render json: { code: 200, message: "Token valid.", valid: true, user_name: name }
  end

  def submit_listens
    token = presented_token
    return error(401, "You need to provide an Authorization header.") if token.blank?

    if scrobbler_request?
      return ingestion_unavailable unless ListeningStorage.enabled?(ScrobblerToken::PROVIDER)

      scrobbler = ScrobblerToken.authenticate(token)
      return invalid_token unless scrobbler
      return error(429, "Rate limit exceeded.") if scrobbler_rate_limited?(scrobbler)

      source = scrobbler.listening_source
    else
      source = Navidrome::Token.source_for(token)
    end
    return invalid_token unless source
    return error(503, "Listens from this source are paused; they will be accepted when it resumes.") if source.paused?
    return error(413, "Payload too large.") if request.content_length.to_i > Navidrome::Payload::MAX_BODY_BYTES

    body = request.raw_post.to_s
    return error(413, "Payload too large.") if body.bytesize > Navidrome::Payload::MAX_BODY_BYTES

    submission = scrobbler ? accept_scrobbler!(scrobbler, source, body) : Navidrome::Ingest.new.accept!(source, body)
    enqueue(submission) if submission
    render json: { status: "ok" }
  rescue Navidrome::Malformed => e
    error(400, e.message)
  rescue RevokedToken
    invalid_token
  rescue ActiveRecord::ActiveRecordError, ListeningStorage::DisabledError => e
    Rails.logger.error("ListenbrainzApiController: could not store a submission: #{e.class}")
    error(503, "The listen could not be stored; try again later.")
  end

  private

  def refuse_browser_hosts
    return unless Rails.configuration.x.listenbrainz_api_internal_only == true
    return if scrobbler_request?
    return unless Runout::Origins.hosts.include?(request.host)

    error(404, "Not found.")
  end

  def require_navidrome_enabled
    ingestion_unavailable unless ListeningStorage.enabled?("navidrome")
  end

  def ingestion_unavailable
    error(503, "Runout is not accepting listens right now; try again later.")
  end

  def invalid_token
    error(401, "Invalid authorization token.")
  end

  def invalid_validation
    render json: { code: 200, message: "Token invalid.", valid: false }
  end

  def scrobbler_request?
    presented_token&.start_with?(ScrobblerToken::PREFIX)
  end

  # "Authorization: Token <token>", as ListenBrainz and Navidrome send it.
  def presented_token
    @presented_token ||= request.authorization.to_s[/\AToken\s+(\S+)\z/i, 1]
  end

  def scrobbler_rate_limited?(token)
    store = Runout::RateLimitStore::STORE
    minute = store.increment("scrobbler-submit:minute:#{token.id}", expires_in: 1.minute)
    hour = store.increment("scrobbler-submit:hour:#{token.id}", expires_in: 1.hour)
    minute > 60 || hour > 300
  end

  def accept_scrobbler!(token, source, body)
    result = token.with_lock do
      raise RevokedToken if token.revoked_at

      ListeningStorage.writing_for(ScrobblerToken::PROVIDER) do
        token.mark_used!
        Navidrome::Ingest.new.accept!(source, body)
      end
    rescue Navidrome::Malformed => e
      # Keep the rejected submission before returning the payload error.
      e
    end
    raise result if result.is_a?(Navidrome::Malformed)

    result
  end

  # ListenBrainz's error shape. `code` matters: Navidrome classifies errors by it.
  def error(status, message)
    render json: { code: status, error: message }, status: status
  end

  # The submission is stored; the job processes it. If the queue can't take it now, the sweep will.
  def enqueue(submission)
    NavidromeSubmissionJob.perform_later(submission.id)
  rescue StandardError => e
    Rails.logger.warn("ListenbrainzApiController: submission #{submission.id} stored but not queued (#{e.class}); the sweep will queue it")
  end
end
