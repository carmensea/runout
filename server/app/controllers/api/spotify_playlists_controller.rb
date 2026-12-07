require "csv"

module Api
  class SpotifyPlaylistsController < ApplicationController
    before_action :require_import_enabled
    require_authentication
    before_action :require_import_available

    CSV_COLUMNS = %i[title artists album duration isrc recording_mbid mbid_status musicbrainz_url spotify_url playlists playlist_count].freeze

    def create
      run, started = SpotifyPlaylists::Runs.start!(Current.user)
      render json: SpotifyPlaylists::ReadModel.run(run), status: started ? :accepted : :conflict
    end

    def status
      render json: SpotifyPlaylists::ReadModel.status(Current.user)
    end

    def index
      playlists = user_playlists.current
      counts = SpotifyPlaylists::ReadModel.playlist_counts(playlists)
      render json: { playlists: playlists.order(:position, :id).map { |playlist| playlist_json(playlist, counts) } }
    end

    def show
      relation = user_playlists.where(id: params[:id])
      playlist = relation.first
      return head :not_found unless playlist

      counts = SpotifyPlaylists::ReadModel.playlist_counts(relation)
      entries = playlist.entries.includes(:spotify_track).map { |entry| SpotifyPlaylists::ReadModel.entry(entry) }
      render json: playlist_json(playlist, counts).merge(entries: entries)
    end

    def missing
      list = SpotifyPlaylists::ReadModel.missing(Current.user)
      if request.format.csv?
        csv = CSV.generate(row_sep: "\r\n", encoding: "UTF-8") do |rows|
          rows << CSV_COLUMNS
          list.fetch(:songs).each { |song| rows << song.values_at(*CSV_COLUMNS).map { |value| csv_cell(value) } }
        end
        response.headers["X-Unknown-Count"] = list.fetch(:unknown).to_s
        send_data csv, type: "text/csv; charset=utf-8", filename: "spotify-missing.csv"
      else
        render json: list
      end
    end

    private

    def user_playlists = SpotifyPlaylist.where(user: Current.user)

    def playlist_json(playlist, counts)
      SpotifyPlaylists::ReadModel.playlist(playlist, counts: counts.fetch(playlist.id, {}))
    end

    def csv_cell(value)
      # Quoting alone does not prevent spreadsheet software evaluating formulas.
      value.is_a?(String) && value.match?(/\A(?:[\t\r\n]|[[:space:]]*[=+\-@])/) ? "'#{value}" : value
    end

    def require_import_enabled
      head :not_found unless SpotifyPlaylists::Access.enabled?
    end

    def require_import_available
      head :not_found unless SpotifyPlaylists::Access.available?(Current.user)
    end
  end
end
