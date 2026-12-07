require "digest"

module SpotifyPlaylists
  class Catalogue
    def initialize(source, reader: Reader.new(source))
      @source = source
      @reader = reader
    end

    def import!
      listings = @reader.playlists
      listings << { "id" => "liked", "name" => "Liked Songs" }
      listings.each_with_index { |listing, position| import_playlist(listing, position) }
      playlists.current.where.not(spotify_id: listings.map { |listing| listing.fetch("id") }).update_all(removed_at: Time.current, updated_at: Time.current)
    end

    private

    def playlists = SpotifyPlaylist.where(user_id: @source.user_id)

    def import_playlist(listing, position)
      playlist = playlists.find_or_initialize_by(spotify_id: listing.fetch("id"))
      old_source = playlist.listening_source_id
      snapshot = listing["snapshot_id"].presence
      owner = listing["owner"].is_a?(Hash) ? listing["owner"] : {}
      metadata = {
        listening_source: @source, position: position, removed_at: nil, snapshot_id: snapshot,
        name: listing["name"], description: listing["description"], owner_name: owner["display_name"] || owner["id"],
        owned: playlist.spotify_id == "liked" || owner["id"] == @source.external_account_id,
        collaborative: listing["collaborative"] == true
      }
      if snapshot && playlist.snapshot_id == snapshot && playlist.status == "readable" && playlist.imported_at &&
          old_source == @source.id && listing["items"].is_a?(Hash)
        playlist.update!(metadata)
        return
      end

      contents = @reader.contents(listing)
      listed_total = listing["items"]["total"] if listing["items"].is_a?(Hash)
      SpotifyPlaylist.transaction do
        playlist.update!(metadata.merge(status: contents.reason ? "unreadable" : "readable", unreadable_reason: contents.reason,
                                        tracks_total: contents.total || listed_total, episodes_skipped: contents.episodes_skipped, imported_at: Time.current))
        if contents.reason.nil? || old_source != @source.id
          playlist.entries.delete_all(:delete_all)
        end
        contents.entries.each { |entry| store_entry(playlist, entry) }
      end
    end

    def store_entry(playlist, entry)
      key = track_key(playlist, entry)
      track = SpotifyTrack.find_or_initialize_by(user_id: playlist.user_id, spotify_track_key: key)
      isrc = entry[:isrc].presence
      if track.new_record? || (isrc && track.isrc != isrc)
        track.assign_attributes(isrc: isrc, mbid_status: isrc ? "pending" : "no_isrc", recording_mbid: nil,
                                candidate_mbids: [], mbid_checked_at: nil)
      end
      metadata = entry.slice(:name, :album_name, :duration_ms).compact
      metadata[:artist_names] = entry[:artist_names] if entry[:artist_names].present?
      track.update!(metadata.merge(spotify_track_id: entry[:spotify_item_id]))
      playlist.entries.create!(entry.merge(spotify_track: track, spotify_track_key: key))
    end

    def track_key(playlist, entry)
      return "spotify:#{entry[:spotify_item_id]}" if entry[:spotify_item_id]

      identity = Matching.name_key(entry[:artist_names], entry[:name]) || entry[:uri].presence || [ playlist.spotify_id, entry[:position] ]
      "local:#{Digest::SHA256.hexdigest(identity.to_json)}"
    end
  end
end
