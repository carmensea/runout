require "net/http"
require "json"
require "digest/md5"
require "securerandom"

module Navidrome
  class SubsonicClient
    class Unavailable < StandardError; end

    PAGE_SIZE = 500

    def self.configured?
      [ ENV["NAVIDROME_SUBSONIC_URL"], ENV["NAVIDROME_SUBSONIC_USER"], ENV["NAVIDROME_SUBSONIC_PASSWORD"] ].all?(&:present?)
    end

    def each_song
      return enum_for(__method__) unless block_given?

      offset = 0
      loop do
        songs = search_page(offset)
        songs.each { |song| yield song }
        break if songs.size < PAGE_SIZE

        offset += songs.size
      end
    end

    private

    def search_page(offset)
      uri = URI(ENV.fetch("NAVIDROME_SUBSONIC_URL"))
      unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?
        raise Unavailable, "Navidrome library URL is invalid"
      end

      uri.path = "#{uri.path.delete_suffix('/')}/rest/search3.view"
      salt = SecureRandom.hex(16)
      token = Digest::MD5.hexdigest(ENV.fetch("NAVIDROME_SUBSONIC_PASSWORD") + salt)
      uri.query = URI.encode_www_form(query: "", songCount: PAGE_SIZE, songOffset: offset, artistCount: 0, albumCount: 0,
                                      u: ENV.fetch("NAVIDROME_SUBSONIC_USER"), t: token, s: salt, v: "1.16.1", c: "runout", f: "json")
      answer = Net::HTTP.start(uri.host, uri.port, nil, use_ssl: uri.scheme == "https", open_timeout: 10, read_timeout: 30) do |http|
        http.request(Net::HTTP::Get.new(uri, "Accept" => "application/json"))
      end
      raise Unavailable, "Navidrome library request failed (HTTP #{answer.code.to_i})" unless answer.is_a?(Net::HTTPSuccess)

      parse_songs(answer.body)
    rescue URI::Error, KeyError, ArgumentError
      raise Unavailable, "Navidrome library configuration is invalid", cause: nil
    rescue Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse
      raise Unavailable, "Navidrome library could not be reached", cause: nil
    end

    def parse_songs(body)
      payload = JSON.parse(body)
      envelope = payload["subsonic-response"] if payload.is_a?(Hash)
      raise Unavailable, "Navidrome library request was rejected" unless envelope.is_a?(Hash) && envelope["status"] == "ok"

      result = envelope["searchResult3"]
      songs = result.fetch("song", []) if result.is_a?(Hash)
      unless songs.is_a?(Array) && songs.all? { |song| song.is_a?(Hash) && song["id"].is_a?(String) && song["id"].present? }
        raise Unavailable, "Navidrome returned an invalid library page"
      end

      songs
    rescue JSON::ParserError
      raise Unavailable, "Navidrome returned invalid library data", cause: nil
    end
  end
end
