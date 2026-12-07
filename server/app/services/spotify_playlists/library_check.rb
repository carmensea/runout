module SpotifyPlaylists
  class LibraryCheck
    def initialize(client: Navidrome::SubsonicClient.new)
      @client = client
    end

    def check!(tracks)
      unless Navidrome::SubsonicClient.configured?
        reset(tracks)
        return
      end

      index = LibraryIndex.new(@client.each_song)
      checked_at = Time.current
      SpotifyTrack.transaction do
        tracks.find_each do |track|
          method, id = index.match(track)
          track.update!(library_status: id ? "present" : "missing", library_match: method, library_song_id: id, library_checked_at: checked_at)
        end
      end
      nil
    rescue Navidrome::SubsonicClient::Unavailable => error
      reset(tracks)
      error.message
    end

    private

    def reset(tracks)
      tracks.update_all(library_status: "unknown", library_match: nil, library_song_id: nil,
                        library_checked_at: nil, updated_at: Time.current)
    end
  end
end
