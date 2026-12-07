module SpotifyPlaylists
  module Matching
    module_function

    def normalize(value)
      value.to_s.unicode_normalize(:nfkc).downcase.gsub(/[^\p{Alnum}]/, "")
    end

    def name_key(artists, title)
      normalized_artists = artists.map { |artist| normalize(artist) }.join
      normalized_title = normalize(title)
      [ normalized_artists, normalized_title ] if normalized_artists.present? && normalized_title.present?
    end

    def duration_matches?(first_ms, second_ms)
      first_ms.is_a?(Numeric) && second_ms.is_a?(Numeric) && (first_ms - second_ms).abs <= 5_000
    end
  end
end
