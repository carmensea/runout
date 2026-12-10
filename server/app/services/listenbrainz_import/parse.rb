require "zip"

module ListenbrainzImport
  class Parse
    COUNTS = %w[entries recorded_created recorded_linked pending_review seen malformed ignored_files].freeze
    TALLY_KEYS = { created: "recorded_created", linked: "recorded_linked", pending_review: "pending_review", seen: "seen", changed: "seen" }.freeze
    BATCH = 500

    attr_reader :counts

    def initialize(path, ignored_files:)
      @path = path
      @counts = COUNTS.index_with(0).merge("ignored_files" => ignored_files)
    end

    def record!(import)
      recorder = Listening::Recorder.new(import.listening_source, file_import: import)
      Zip::File.open(@path) do |archive|
        listen_entries(archive).each do |entry|
          batch = []
          entry.get_input_stream.each_line do |line|
            @counts["entries"] += 1
            event = event_for(line)
            if event
              batch << event
              flush(batch, recorder) if batch.size >= BATCH
            else
              @counts["malformed"] += 1
            end
          end
          flush(batch, recorder)
        end
      end
    rescue Zip::Error, Zlib::Error, EOFError
      raise Error, "zip_invalid"
    end

    private

    def listen_entries(archive)
      archive.select { |entry| entry.file? && Upload::LISTEN_FILE.match?(entry.name) }
             .sort_by { |entry| entry.name.match(Upload::LISTEN_FILE).captures.map(&:to_i) }
    end

    def event_for(line)
      listen = JSON.parse(line)
      return unless listen.is_a?(Hash)

      listen["listened_at"] = Integer(Float(listen["listened_at"]))
      Listenbrainz::Mapping.event(listen)
    rescue JSON::ParserError, ArgumentError, TypeError, RangeError, Listenbrainz::Mapping::Malformed
      nil
    end

    def flush(batch, recorder)
      return if batch.empty?

      recorder.record_all!(batch).each { |outcome, count| @counts[TALLY_KEYS.fetch(outcome)] += count }
      batch.clear
    end
  end
end
