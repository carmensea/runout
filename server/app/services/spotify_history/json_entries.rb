require "strscan"

module SpotifyHistory
  # Keep the bounded file as bytes and decode one array element at a time. JSON.parse validates
  # each element in full. This scan only finds separators outside strings and nested values.
  class JsonEntries
    TOKEN = /"(?:[^"\\]++|\\.)*"|[\[\]{},"]/mn
    SPACE = /[ \r\n\t]*/n

    def initialize(io)
      bytes = io.read(Upload::MAX_JSON_BYTES + 1).to_s.b
      raise Error, "too_large" if bytes.bytesize > Upload::MAX_JSON_BYTES

      @scanner = StringScanner.new(bytes)
    end

    def each
      @scanner.skip(SPACE)
      unless @scanner.scan(/\[/)
        decode(@scanner.rest)
        raise Error, "not_streaming_history"
      end
      @scanner.skip(SPACE)
      unless @scanner.scan(/\]/)
        loop do
          start = @scanner.pos
          stop, delimiter = next_separator
          yield decode(@scanner.string.byteslice(start...stop))
          break if delimiter == "]"
        end
      end
      @scanner.skip(SPACE)
      raise Error, "not_json" unless @scanner.eos?
    end

    private

    def next_separator
      depth = 0
      while @scanner.skip_until(TOKEN)
        token = @scanner.matched
        if token.start_with?('"')
          raise Error, "not_json" if token == '"'

          next
        end

        return [ @scanner.pos - 1, token ] if depth.zero? && (token == "," || token == "]")

        depth += 1 if token == "{" || token == "["
        depth -= 1 if token == "}" || token == "]"
        raise Error, "not_json" if depth.negative? || depth > 100
      end
      raise Error, "not_json"
    end

    def decode(bytes)
      string = bytes.force_encoding(Encoding::UTF_8)
      raise Error, "not_json" unless string.valid_encoding?

      JSON.parse(string)
    rescue JSON::ParserError
      raise Error, "not_json"
    end
  end
end
