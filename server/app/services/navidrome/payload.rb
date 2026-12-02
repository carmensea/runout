module Navidrome
  # A submit-listens request body, checked against ListenBrainz's listen format
  # (https://listenbrainz.readthedocs.io/en/latest/users/json.html), which Navidrome follows
  # (adapters/listenbrainz/client.go). Every listen is checked here, before anything is acknowledged:
  # a request is accepted whole or rejected whole, as ListenBrainz does.
  module Payload
    LISTEN_TYPES = %w[single playing_now import].freeze
    MAX_LISTENS = 1000          # ListenBrainz's MAX_LISTENS_PER_REQUEST
    MAX_LISTEN_BYTES = 10_240   # ListenBrainz's MAX_LISTEN_SIZE
    MAX_BODY_BYTES = 1_048_576

    Parsed = Data.define(:listen_type, :listens)

    module_function

    # Returns Parsed, or raises Malformed.
    def parse(body, now: Time.current)
      raise Malformed, "Payload too large." if body.bytesize > MAX_BODY_BYTES

      data = decode(body)
      type = data["listen_type"]
      raise Malformed, "JSON document must contain listen_type: single, playing_now or import." unless LISTEN_TYPES.include?(type)

      listens = data["payload"]
      raise Malformed, "JSON document must contain a non-empty payload array." unless listens.is_a?(Array) && listens.any?
      raise Malformed, "JSON document should contain exactly one listen in payload for listen_type #{type}." if type != "import" && listens.size != 1
      raise Malformed, "Too many listens: at most #{MAX_LISTENS} per request." if listens.size > MAX_LISTENS

      listens.each_with_index do |listen, i|
        raise Malformed, "Listen #{i}: too large." if listen.to_json.bytesize > MAX_LISTEN_BYTES

        type == "playing_now" ? Mapping.now_playing(listen) : Mapping.event(listen, now: now)
      rescue Malformed => e
        raise if e.message.start_with?("Listen #{i}:")

        raise Malformed, "Listen #{i}: #{e.message}"
      end
      Parsed.new(listen_type: type, listens: listens)
    end

    # The listen type, if the body says one, for recording a rejected submission.
    def listen_type_of(body)
      type = decode(body)["listen_type"]
      LISTEN_TYPES.include?(type) ? type : nil
    rescue Malformed
      nil
    end

    def decode(body)
      text = body.dup.force_encoding(Encoding::UTF_8)
      raise Malformed, "Invalid JSON document submitted." unless text.valid_encoding?

      data = JSON.parse(text)
      raise Malformed, "Invalid JSON document submitted." unless data.is_a?(Hash)

      data
    rescue JSON::ParserError
      raise Malformed, "Invalid JSON document submitted."
    end
  end
end
