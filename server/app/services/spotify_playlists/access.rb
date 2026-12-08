module SpotifyPlaylists
  module Access
    SCOPES = %w[playlist-read-private playlist-read-collaborative user-library-read].freeze

    module_function

    def enabled?
      %w[true 1].include?(Rails.configuration.x.spotify_playlist_import_enabled.to_s.strip.downcase)
    end

    def available?(user)
      return false unless enabled? && user
      return true if user.feature?("spotify_playlists")

      identity = user.lastfm_identity
      identity && !identity.revoked_at && allowed_usernames.include?(Lastfm::AccountPolicy.normalize(identity.username))
    end

    def allowed_usernames
      Array(Rails.configuration.x.spotify_playlist_import_allowed_usernames)
        .map { |name| Lastfm::AccountPolicy.normalize(name) }.reject(&:blank?)
    end

    def source_for(user)
      user.listening_sources.spotify.where.not(state: "disconnected").order(:id).last
    end

    def needs_reconnect?(source)
      !source&.connected? || (SCOPES - source.scopes.to_s.split).any?
    end
  end
end
