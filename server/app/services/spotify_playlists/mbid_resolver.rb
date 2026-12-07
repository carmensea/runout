module SpotifyPlaylists
  class MbidResolver
    def initialize(client: MusicBrainz::Client.new)
      @client = client
    end

    def resolve!(track)
      result = track.isrc.present? ? lookup(track) : { mbid_status: "no_isrc" }
      track.update!({ recording_mbid: nil, candidate_mbids: [], mbid_checked_at: Time.current }.merge(result))
    rescue MusicBrainz::Client::Unavailable
      track.update!(mbid_status: "error", mbid_checked_at: Time.current)
    end

    private

    def lookup(track)
      response = @client.recordings_by_isrc(track.isrc)
      return { mbid_status: "not_found" } if response.status == 404
      raise MusicBrainz::Client::Unavailable unless response.status == 200 && response.body.is_a?(Hash)

      recordings = response.body["recordings"]
      raise MusicBrainz::Client::Unavailable unless recordings.is_a?(Array)

      recordings = recordings.select { |row| row.is_a?(Hash) && row["id"].is_a?(String) && row["id"].present? }.uniq { |row| row["id"] }
      return { mbid_status: "not_found" } if recordings.empty?

      candidates = recordings.one? ? recordings : matching_recordings(recordings, track)
      return { mbid_status: "found", recording_mbid: candidates.first.fetch("id") } if candidates.one?

      { mbid_status: "ambiguous", candidate_mbids: recordings.map { |row| row.fetch("id") } }
    end

    def matching_recordings(recordings, track)
      title = Matching.normalize(track.name)
      return [] if title.blank?

      recordings.select do |row|
        Matching.normalize(row["title"]) == title && Matching.duration_matches?(row["length"], track.duration_ms)
      end
    end
  end
end
