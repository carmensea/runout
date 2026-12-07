module Analytics
  class TrackList
    def initialize(user:, period:, query:, limit:, offset:)
      @user, @period, @query, @limit, @offset = user, period, query, limit, offset
    end

    def call
      roster = entries.sort_by { |row| [ -row.fetch("plays"), row.fetch("name"), row.fetch("key") ] }
      total = roster.sum { |row| row.fetch("plays") }
      matching = roster.each_with_index.filter_map do |row, index|
        [ row, index + 1 ] if row.fetch("name").downcase.include?(@query) || row.fetch("artist_name").downcase.include?(@query)
      end
      tracks = matching.drop(@offset).first(@limit).map do |row, rank|
        row.except("artist_key", "artist_name", "album_key", "album_name").merge(
          artist: { key: row.fetch("artist_key"), name: row.fetch("artist_name") },
          album: row["album_key"] && { key: row.fetch("album_key"), name: row.fetch("album_name") },
          share: row.fetch("plays").fdiv(total), rank: rank
        )
      end
      next_offset = @offset + tracks.length
      { period: @period.serialized, total_tracks: roster.length, total_plays: total, tracks: tracks,
        next_cursor: next_offset < matching.length ? self.class.verifier.generate(next_offset) : nil }
    end

    def self.offset(cursor)
      return 0 if cursor.nil? || cursor == ""
      raise ArgumentError unless cursor.is_a?(String)

      verifier.verify(cursor)
    end

    def self.verifier = Rails.application.message_verifier("track-list-cursor")

    private

    def entries
      range = @period.utc_range(@user.reporting_timezone)
      filter = @period.all? ? "TRUE" : "played_at >= :from AND played_at < :to"
      binds = { user: @user.id, from: range.begin, to: range.end }
      ActiveRecord::Base.connection.select_all(ActiveRecord::Base.sanitize_sql_array([ <<~SQL, binds ])).to_a
        WITH per_variant AS (
          SELECT name_variant_id, min(played_at) AS first_ever,
                 count(*) FILTER (WHERE #{filter}) AS plays,
                 min(played_at) FILTER (WHERE #{filter}) AS first_play,
                 max(played_at) FILTER (WHERE #{filter}) AS last_play
            FROM scrobbles WHERE user_id = :user AND removed_at IS NULL GROUP BY name_variant_id
        ), #{Identity.ctes("SELECT name_variant_id FROM per_variant")},
        variants AS MATERIALIZED (
          SELECT keyed.*, per_variant.plays, first_ever, first_play, last_play
            FROM per_variant JOIN keyed ON keyed.id = per_variant.name_variant_id
        ),
        labels AS (
          SELECT DISTINCT ON (track_key) track_key, track_name, artist_key, artist_name
            FROM variants WHERE plays > 0
           GROUP BY track_key, track_name, artist_key, artist_name
           ORDER BY track_key, sum(plays) DESC, track_name, artist_name, artist_key
        ),
        track_albums AS (
          SELECT DISTINCT ON (track_key) track_key, album_key, album_name
            FROM variants WHERE plays > 0 AND album_key IS NOT NULL
           GROUP BY track_key, album_key, album_name
           ORDER BY track_key, sum(plays) DESC, album_name, album_key
        ),
        totals AS (
          SELECT track_key AS key, min(first_ever) AS first_ever_play_at,
                 min(first_play) AS first_play_at, max(last_play) AS last_play_at, sum(plays)::bigint AS plays
            FROM variants GROUP BY track_key HAVING sum(plays) > 0
        )
        SELECT totals.*, labels.track_name AS name, labels.artist_key, labels.artist_name,
               track_albums.album_key, track_albums.album_name
          FROM totals JOIN labels ON labels.track_key = totals.key
          LEFT JOIN track_albums ON track_albums.track_key = totals.key
      SQL
    end
  end
end
