require "digest"

module Navidrome
  # A listen submitted to Runout's ListenBrainz-compatible API, as a Listening::Event
  # (docs/navidrome-plan.md §1.3). What Navidrome sends (adapters/listenbrainz/agent.go, formatListen):
  # artist, title and album as tagged, `listened_at` (seconds), and in `additional_info` the
  # submitting client, track number, the track's artists and their MBIDs, the recording, release and
  # release group MBIDs, and the track's length in `duration_ms`. Nothing is inferred: a missing
  # album stays empty, a missing length stays nil, and the length is never taken for time listened.
  module Mapping
    # ListenBrainz's own lower bound (LISTEN_MINIMUM_TS, 2002-10-01): no scrobble is older.
    MIN_LISTENED_AT = 1_033_430_400
    # A clock a little ahead is tolerated; a play further in the future has not happened.
    FUTURE_SLACK = 1.hour
    MAX_DURATION_MS = 2_147_483_647
    MBID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

    module_function

    # Raises Malformed if the listen can't be a play.
    def event(listen, submission_id: nil, now: Time.current, provider: "navidrome")
      meta = metadata(listen)
      listened_at = listened_at(listen, now)
      artist, track, release = names(meta)
      info = info(meta)
      Listening::Event.new(
        provider: provider,
        # The second plus the exact names: a retried submission of the same play keeps its id, while
        # repeats of a track at different seconds, and different tracks in one second, stay apart.
        # Navidrome sends no ID of its own for a play.
        source_event_id: "#{listened_at}:#{Digest::SHA1.hexdigest("#{artist}\n#{track}\n#{release}")[0, 16]}",
        reported_at: Time.at(listened_at).utc, reported_at_raw: listened_at.to_s,
        timestamp_kind: provider == "scrobbler" ? "listen_started_at" : timestamp_kind(info),
        duration_ms: duration_ms(info),
        artist_name: artist, track_name: track, album_name: release,
        provider_track_id: nil, provider_album_id: nil, provider_artist_ids: [],
        isrc: info["isrc"].is_a?(String) ? info["isrc"].presence : nil,
        context: { "additional_info" => info, "listen_submission_id" => submission_id }.compact,
        mbids: mbids(info)
      )
    end

    # A "playing now" report: what is shown as currently playing, never stored as a play.
    def now_playing(listen)
      meta = metadata(listen)
      artist, track, release = names(meta)
      info = info(meta)
      { "artist_name" => artist, "track_name" => track, "release_name" => release.presence, "duration_ms" => duration_ms(info),
        "submission_client" => info["submission_client"], "recording_mbid" => mbid(info["recording_mbid"]),
        "release_mbid" => mbid(info["release_mbid"]) }.compact
    end

    def metadata(listen)
      raise Malformed, "a listen must be a JSON object." unless listen.is_a?(Hash)

      meta = listen["track_metadata"]
      raise Malformed, "track_metadata missing." unless meta.is_a?(Hash)

      meta
    end

    def listened_at(listen, now)
      value = listen["listened_at"]
      at = value.is_a?(Integer) ? value : (value.is_a?(String) && value.match?(/\A\d+\z/) ? value.to_i : nil)
      raise Malformed, "listened_at missing or not an integer." unless at
      raise Malformed, "listened_at is before 2002-10-01." if at < MIN_LISTENED_AT
      raise Malformed, "listened_at is in the future." if at > (now + FUTURE_SLACK).to_i

      at
    end

    def names(meta)
      artist, track, release = meta.values_at("artist_name", "track_name", "release_name")
      raise Malformed, "artist_name and track_name must be non-empty strings." unless [ artist, track ].all? { |n| n.is_a?(String) && n.strip.present? }
      raise Malformed, "release_name must be a string." unless release.nil? || release.is_a?(String)
      raise Malformed, "names must not contain NUL characters." if [ artist, track, release ].compact.any? { |n| n.include?("\u0000") }

      [ artist, track, release.to_s ]
    end

    def info(meta)
      meta["additional_info"].is_a?(Hash) ? meta["additional_info"] : {}
    end

    # Navidrome names itself "Navidrome". Another client using the same token keeps ListenBrainz's
    # rules for what its timestamp means (Listenbrainz::Mapping.timestamp_kind).
    def timestamp_kind(info)
      return "navidrome_scrobble_time" if info["submission_client"].to_s.casecmp?("Navidrome")

      Listenbrainz::Mapping.timestamp_kind(info)
    end

    # The track's length (`duration_ms`, or `duration` in seconds), as sent. Not time listened.
    def duration_ms(info)
      ms = Listenbrainz::Mapping.duration_ms(info)
      ms if ms&.between?(1, MAX_DURATION_MS)
    end

    # MusicBrainz IDs from the file's tags, for the name variant. The artist MBID only when the track
    # credits exactly one artist: with several, the display name ("A feat. B") is not any one of them.
    def mbids(info)
      artists = info["artist_mbids"].is_a?(Array) ? info["artist_mbids"] : []
      { artist_mbid: artists.one? ? mbid(artists.first) : nil, track_mbid: mbid(info["recording_mbid"]),
        album_mbid: mbid(info["release_mbid"]) }.compact.presence
    end

    def mbid(value) = value.is_a?(String) && value.match?(MBID) ? value.downcase : nil
  end
end
