module SpotifyPlaylists
  class Reader
    UNREADABLE = "Spotify only shares songs of playlists you own or collaborate on".freeze
    LIKED_UNREADABLE = "Spotify did not share Liked Songs".freeze
    Contents = Data.define(:entries, :total, :episodes_skipped, :reason)

    def initialize(source, account: nil)
      @source = source
      interval = ENV.fetch("SPOTIFY_MIN_REQUEST_INTERVAL", Spotify::Client::DEFAULT_INTERVAL).to_f
      pacer = Lastfm::RequestPacer.new(key: "spotify-playlists", interval: interval)
      @account = account || Spotify::Account.new(client: Spotify::Client.new(pacer: pacer))
    end

    def playlists
      items, = pages("/me/playlists")
      items.filter_map do |item|
        item if item.is_a?(Hash) && item["id"].is_a?(String) && item["id"].match?(/\A[a-zA-Z0-9]+\z/)
      end
    end

    def contents(playlist)
      liked = playlist.fetch("id") == "liked"
      return unreadable(UNREADABLE) unless liked || readable_to_try?(playlist)

      path = liked ? "/me/tracks" : "/playlists/#{playlist.fetch('id')}/items"
      items, total = liked ? pages(path, allow_absent: true) : pages(path, allow_absent: true, additional_types: "track,episode")
      reason = liked ? LIKED_UNREADABLE : UNREADABLE
      return unreadable(reason) unless items

      episodes = 0
      entries = items.each_with_index.filter_map do |row, position|
        next unless row.is_a?(Hash)

        track = row["item"].is_a?(Hash) ? row["item"] : row["track"]
        next unless track.is_a?(Hash)

        if track["type"] == "episode"
          episodes += 1
          next
        end
        next unless track["type"].nil? || track["type"] == "track"

        entry(row, track, position)
      end
      Contents.new(entries: entries, total: total, episodes_skipped: episodes, reason: nil)
    rescue Spotify::Error => error
      raise unless [ 403, 404 ].include?(error.status)

      unreadable(liked ? LIKED_UNREADABLE : UNREADABLE)
    end

    private

    def readable_to_try?(playlist)
      owner = playlist["owner"]
      playlist["items"].is_a?(Hash) || playlist["tracks"].is_a?(Hash) ||
        playlist["collaborative"] == true || (owner.is_a?(Hash) && owner["id"] == @source.external_account_id)
    end

    def pages(path, allow_absent: false, **options)
      rows = []
      offset = 0
      total = nil
      loop do
        page = @account.with_token(@source) do |token|
          raise Spotify::Account::InsufficientScope if Access.needs_reconnect?(@source)

          @account.client.playlist_page(token, path, offset: offset, **options)
        end
        if allow_absent && offset.zero? && page.is_a?(Hash) && !page.key?("items")
          return nil
        end
        unless page.is_a?(Hash) && page["items"].is_a?(Array)
          raise Spotify::Error::Unavailable, "Spotify returned an invalid playlist page"
        end

        total ||= page["total"] if page["total"].is_a?(Integer)
        rows.concat(page["items"])
        return [ rows, total || rows.size ] if page["next"].blank?

        # Follow the offset only. All requests stay on the original Spotify endpoint.
        next_offset = URI.decode_www_form(URI(page.fetch("next")).query.to_s).to_h["offset"]
        unless next_offset&.match?(/\A\d+\z/) && next_offset.to_i > offset
          raise Spotify::Error::Unavailable, "Spotify returned an invalid playlist offset"
        end
        offset = next_offset.to_i
      end
    rescue URI::Error, ArgumentError
      raise Spotify::Error::Unavailable, "Spotify returned an invalid playlist page"
    end

    def unreadable(reason)
      Contents.new(entries: [], total: nil, episodes_skipped: 0, reason: reason)
    end

    def entry(row, track, position)
      local = track["is_local"] == true || row["is_local"] == true
      artists = track["artists"].is_a?(Array) ? track["artists"] : []
      {
        position: position, spotify_item_id: local ? nil : string(track["id"]),
        name: string(track["name"]), artist_names: artists.filter_map { |artist| field(artist, "name") },
        album_name: field(track["album"], "name"), duration_ms: track["duration_ms"].is_a?(Integer) ? track["duration_ms"] : nil,
        isrc: local ? nil : field(track["external_ids"], "isrc")&.strip&.upcase,
        is_local: local, uri: string(track["uri"]), added_at: string(row["added_at"])
      }
    end

    def field(object, key)
      string(object[key]) if object.is_a?(Hash)
    end

    def string(value)
      value.presence if value.is_a?(String)
    end
  end
end
