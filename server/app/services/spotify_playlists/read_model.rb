module SpotifyPlaylists
  module ReadModel
    module_function

    def run(run)
      return unless run

      { id: run.id, state: run.state, started_at: run.started_at, finished_at: run.finished_at,
        counts: run.counts, last_error: run.last_error }
    end

    def status(user)
      source = Access.source_for(user)
      latest = SpotifyPlaylistImport.where(user: user).order(created_at: :desc, id: :desc).first
      configured = Navidrome::SubsonicClient.configured?
      counts = Counts.for(user)
      {
        run: run(latest), counts: counts, needs_reconnect: Access.needs_reconnect?(source),
        navidrome_configured: configured, navidrome_message: configured ? nil : "Navidrome library not connected",
        mbid_pending: counts.fetch(:mbid).fetch("pending")
      }
    end

    def playlist(playlist, counts:)
      {
        id: playlist.id, spotify_id: playlist.spotify_id, name: playlist.name, description: playlist.description,
        owner_name: playlist.owner_name, owned: playlist.owned, collaborative: playlist.collaborative,
        status: playlist.status, unreadable_reason: playlist.unreadable_reason,
        position: playlist.position, tracks_total: playlist.tracks_total, imported_at: playlist.imported_at,
        removed_at: playlist.removed_at, entry_count: counts.values.sum,
        present_count: counts.fetch("present", 0), missing_count: counts.fetch("missing", 0),
        unknown_count: counts.fetch("unknown", 0)
      }
    end

    def playlist_counts(playlists)
      counts = SpotifyPlaylistEntry.joins(:spotify_track).where(spotify_playlist_id: playlists.select(:id))
                                   .group(:spotify_playlist_id, "spotify_tracks.library_status").count
      counts.each_with_object({}) do |((playlist_id, status), count), grouped|
        (grouped[playlist_id] ||= {})[status] = count
      end
    end

    def entry(entry)
      track = entry.spotify_track
      {
        position: entry.position, spotify_track_id: entry.spotify_item_id, title: entry.name, artists: entry.artist_names,
        album: entry.album_name, duration_ms: entry.duration_ms, isrc: entry.isrc, is_local: entry.is_local,
        uri: entry.uri, added_at: entry.added_at, recording_mbid: track.recording_mbid, candidate_mbids: track.candidate_mbids,
        mbid_status: track.mbid_status, library_status: track.library_status, library_match: track.library_match,
        library_song_id: track.library_song_id
      }
    end

    def missing(user)
      tracks = SpotifyTrack.in_current_playlists(user)
      missing_tracks = tracks.where(library_status: "missing")
      memberships = playlist_memberships(user, missing_tracks)
      songs = missing_tracks.map { |track| missing_song(track, memberships.fetch(track.id, [])) }
      songs.sort_by! { |song| [ -song.fetch(:playlist_count), song.fetch(:artists).downcase, song.fetch(:title).to_s.downcase, song.fetch(:id) ] }
      { songs: songs, unknown: tracks.where(library_status: "unknown").count }
    end

    def playlist_memberships(user, tracks)
      playlists = SpotifyPlaylist.current.where(user: user)
      SpotifyPlaylistEntry.joins(:spotify_playlist).where(spotify_playlist_id: playlists.select(:id), spotify_track_id: tracks.select(:id))
                          .order("spotify_playlists.position", "spotify_playlists.id").distinct
                          .pluck(:spotify_track_id, "spotify_playlists.position", "spotify_playlists.id", "spotify_playlists.name")
                          .group_by(&:first)
    end

    def missing_song(track, playlists)
      {
        id: track.id, title: track.name, artists: track.artist_names.join("; "), album: track.album_name,
        duration: track.duration_ms, isrc: track.isrc, recording_mbid: track.recording_mbid,
        mbid_status: track.mbid_status, candidate_mbids: track.candidate_mbids,
        musicbrainz_url: track.recording_mbid && "https://musicbrainz.org/recording/#{ERB::Util.url_encode(track.recording_mbid)}",
        spotify_url: track.spotify_track_id && "https://open.spotify.com/track/#{ERB::Util.url_encode(track.spotify_track_id)}",
        playlists: playlists.map(&:last).join("; "), playlist_count: playlists.size
      }
    end
  end
end
