module SpotifyPlaylists
  module Counts
    module_function

    def for(user)
      playlists = SpotifyPlaylist.current.where(user: user)
      tracks = SpotifyTrack.in_current_playlists(user)
      playlist_states = playlists.group(:status).count
      mbid_states = tracks.group(:mbid_status).count
      library_states = tracks.group(:library_status).count
      {
        playlists: playlist_states.values.sum,
        readable: playlist_states.fetch("readable", 0),
        unreadable: playlist_states.fetch("unreadable", 0),
        entries: SpotifyPlaylistEntry.where(spotify_playlist_id: playlists.select(:id)).count,
        episodes_skipped: playlists.sum(:episodes_skipped),
        tracks: mbid_states.values.sum,
        mbid: %w[pending found not_found ambiguous no_isrc error].index_with { |status| mbid_states.fetch(status, 0) },
        library: %w[unknown present missing].index_with { |status| library_states.fetch(status, 0) }
      }
    end
  end
end
