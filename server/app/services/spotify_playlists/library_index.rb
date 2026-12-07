module SpotifyPlaylists
  class LibraryIndex
    def initialize(songs)
      @mbids = {}
      @isrcs = {}
      @names = Hash.new { |index, key| index[key] = [] }
      songs.each { |song| index(song) }
    end

    def match(track)
      id = @mbids[track.recording_mbid.to_s.downcase]
      return [ "mbid", id ] if id

      id = @isrcs[track.isrc.to_s.strip.upcase]
      return [ "isrc", id ] if id

      key = Matching.name_key(track.artist_names, track.name)
      song = @names.fetch(key, []).find { |duration, _id| Matching.duration_matches?(duration, track.duration_ms) }
      [ "name", song.last ] if song
    end

    private

    def index(song)
      id = song.fetch("id")
      mbid = song["musicBrainzId"].to_s.downcase.presence
      @mbids[mbid] ||= id if mbid
      Array(song["isrc"]).each do |value|
        isrc = value.strip.upcase.presence if value.is_a?(String)
        @isrcs[isrc] ||= id if isrc
      end

      duration = song["duration"] * 1_000 if song["duration"].is_a?(Numeric)
      return unless duration

      artists = Array(song["artists"]).filter_map { |artist| artist["name"] if artist.is_a?(Hash) }
      [ artists, [ song["displayArtist"] ], [ song["artist"] ] ].each do |names|
        key = Matching.name_key(names, song["title"])
        @names[key] << [ duration, id ] if key
      end
    end
  end
end
