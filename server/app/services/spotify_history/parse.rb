module SpotifyHistory
  class Parse
    COUNTS = %w[entries recorded_created recorded_linked pending_review seen too_short private_session podcast malformed ignored_files].freeze
    TALLY_KEYS = { created: "recorded_created", linked: "recorded_linked", pending_review: "pending_review", seen: "seen", changed: "seen" }.freeze
    TRACK = "master_metadata_track_name".freeze
    ARTIST = "master_metadata_album_artist_name".freeze
    ALBUM = "master_metadata_album_album_name".freeze
    URI = "spotify_track_uri".freeze
    CONTEXT_TEXT = %w[reason_start reason_end].freeze
    CONTEXT_FLAGS = %w[shuffle skipped offline].freeze

    attr_reader :counts, :events

    def initialize(io, ignored_files:)
      @counts = COUNTS.index_with(0).merge("ignored_files" => ignored_files)
      @events = []
      recognized = false
      JsonEntries.new(io).each do |entry|
        @counts["entries"] += 1
        recognized ||= history_entry?(entry)
        classify(entry)
      end
      raise Error, "not_streaming_history" unless recognized

      @events.sort_by!(&:reported_at)
    end

    def record!(import)
      recorder = Listening::Recorder.new(import.listening_source, file_import: import)
      events.each_slice(500) do |batch|
        recorder.record_all!(batch).each { |outcome, count| @counts[TALLY_KEYS.fetch(outcome)] += count }
      end
    end

    private

    def history_entry?(entry)
      entry.is_a?(Hash) && (entry.key?(TRACK) || entry.key?(URI) || media_item?(entry))
    end

    def media_item?(entry)
      entry.any? { |key, value| key.start_with?("episode_", "audiobook_") && value.present? }
    end

    def classify(entry)
      reason = if !entry.is_a?(Hash) then "malformed"
      elsif entry["incognito_mode"] == true then "private_session"
      elsif !history_entry?(entry) then "malformed"
      elsif entry[TRACK].nil? || media_item?(entry) then "podcast"
      else
        add_event(entry)
      end
      @counts[reason] += 1 if reason
    end

    def add_event(entry)
      ts, ms, uri, artist, track, album = entry.values_at("ts", "ms_played", URI, ARTIST, TRACK, ALBUM)
      track_id = uri[/\Aspotify:track:([A-Za-z0-9]+)\z/, 1] if uri.is_a?(String)
      unless track_id && valid_name?(artist) && valid_name?(track) && (album.nil? || valid_name?(album, blank: true)) &&
             ms.is_a?(Integer) && ms.between?(0, 2_147_483_647) && ts.is_a?(String) &&
             ts.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|\+00:00)\z/)
        return "malformed"
      end

      Date.iso8601(ts[0, 10])
      reported_at = Time.iso8601(ts).utc
      return "malformed" unless reported_at.year.positive?
      return "too_short" if ms < Rails.configuration.x.spotify_history_min_ms

      @events << Listening::Event.new(
        provider: FileImport::PROVIDER, source_event_id: Digest::SHA256.hexdigest("#{uri}|#{ts}|#{ms}"),
        reported_at: reported_at, reported_at_raw: ts, timestamp_kind: Listening::CrossSource::FILE_END_KIND, duration_ms: ms,
        artist_name: artist, track_name: track, album_name: album, provider_track_id: track_id,
        provider_album_id: nil, provider_artist_ids: nil, isrc: nil, context: context_for(entry)
      )
      nil
    rescue ArgumentError
      "malformed"
    end

    def valid_name?(value, blank: false)
      value.is_a?(String) && !value.include?("\0") && (blank || value.present?)
    end

    def context_for(entry)
      entry.slice(*CONTEXT_TEXT).select { |_, value| valid_name?(value, blank: true) }
           .merge(entry.slice(*CONTEXT_FLAGS).select { |_, value| value == true || value == false })
    end
  end
end
