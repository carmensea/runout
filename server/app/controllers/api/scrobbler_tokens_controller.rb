module Api
  class ScrobblerTokensController < ApplicationController
    require_authentication
    before_action :require_ingestion_enabled
    before_action :require_app_origin

    rate_limit store: Runout::RateLimitStore::STORE, to: 20, within: 1.hour, only: :create, by: -> { Current.user.id },
               with: -> { render json: { error: "rate_limited" }, status: :too_many_requests }

    def index
      tokens = Current.user.scrobbler_tokens.order(created_at: :desc, id: :desc).to_a
      counts = Current.user.listening_observations.where(listening_source_id: tokens.map(&:listening_source_id))
                           .group(:listening_source_id).count
      render json: {
        tokens: tokens.map { |token| token.status_json(plays: counts.fetch(token.listening_source_id, 0)) },
        apiRoot: "#{request.base_url}/api/listenbrainz/1/"
      }
    end

    def create
      name = params[:name]
      return render(json: { error: "invalid_name" }, status: :unprocessable_content) unless name.is_a?(String)

      token, raw_token = ScrobblerToken.issue!(Current.user, name)
      render json: { token: raw_token, item: token.status_json(plays: 0) }, status: :created
    rescue ActiveRecord::RecordInvalid => e
      if e.record.errors[:name].any?
        render json: { error: "invalid_name" }, status: :unprocessable_content
      elsif e.record.errors.added?(:base, :too_many_tokens)
        render json: { error: "too_many_tokens" }, status: :conflict
      else
        raise
      end
    end

    def destroy
      token = Current.user.scrobbler_tokens.find(params[:id])
      token.revoke!
      head :no_content
    rescue ActiveRecord::RecordNotFound
      render json: { error: "not_found" }, status: :not_found
    end

    private

    def require_app_origin
      origin = request.headers["Origin"]
      allowed = Rails.configuration.x.app_origins.include?(request.base_url)
      head :forbidden unless allowed && (origin.nil? || origin == request.base_url)
    end

    def require_ingestion_enabled
      render(json: { error: "ingestion_disabled" }, status: :conflict) unless ListeningStorage.enabled?(ScrobblerToken::PROVIDER)
    end
  end
end
