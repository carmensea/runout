module Api
  class AlbumsController < ApplicationController
    require_authentication

    def show
      user = Current.user
      album = Analytics::AlbumDetail.new(user, params[:key])
      payload = if Current.session.operator?
        album.call
      else
        key = [ "album-detail", user.id, user.reporting_timezone, params[:key], Analytics::HistoryVersion.for(user) ]
        Rails.cache.fetch(key, expires_in: 1.day, skip_nil: true) { album.call }
      end
      payload ? render(json: album.with_days_since_first(payload)) : head(:not_found)
    end
  end
end
