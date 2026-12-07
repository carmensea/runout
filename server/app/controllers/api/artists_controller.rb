module Api
  class ArtistsController < ApplicationController
    require_authentication

    def index
      user = Current.user
      period = Analytics::Period.parse(params[:period].presence || "all", time_zone: user.reporting_timezone)
      query = params[:q].to_s.strip.downcase
      limit = Integer(params[:limit].presence || 100).clamp(1, 500)
      offset = Analytics::ArtistList.offset(params[:cursor])
      key = [ "artist-list", user.id, user.reporting_timezone, period.serialized, period.from, period.to,
              query, limit, params[:cursor], Analytics::HistoryVersion.for(user) ]
      render json: Rails.cache.fetch(key, expires_in: 1.day) {
        Analytics::ArtistList.new(user: user, period: period, query: query, limit: limit, offset: offset).call
      }
    rescue ActiveSupport::MessageVerifier::InvalidSignature, ArgumentError, TypeError
      render json: { error: "invalid_artist_list_params" }, status: :bad_request
    end

    def show
      payload = Analytics::SavedArtist.new(Current.user).fetch(params[:key], persist: !Current.session.operator?)
      payload ? render(json: payload) : head(:not_found)
    end
  end
end
