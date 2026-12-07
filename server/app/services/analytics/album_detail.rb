module Analytics
  class AlbumDetail
    def initialize(user, key)
      @user, @key = user, key
    end

    def call
      data = aggregates
      return unless data

      counts = JSON.parse(data.fetch("days")).to_h { |day, plays| [ Date.iso8601(day), plays ] }
      months = ArtistActivity.monthly(counts)
      first, last = JSON.parse(data.fetch("bounds"))
      tracks = JSON.parse(data.fetch("tracks"))
      tracks.each { |track| track["share"] = track.fetch("plays").fdiv(data.fetch("total")) }
      { header: header(data), discovery: { firstPlay: first, lastPlay: last },
        monthly: months, rotations: ArtistActivity.rotations(months), days: ArtistActivity.days(counts),
        tracks: tracks, meta: { computedAt: Time.current.utc.iso8601(6), timezone: @user.reporting_timezone } }
    end

    def with_days_since_first(payload)
      discovery = payload.fetch(:discovery)
      zone = Period.zone(@user.reporting_timezone)
      first = Time.iso8601(discovery.fetch(:firstPlay).fetch("at")).in_time_zone(zone).to_date
      payload.merge(discovery: discovery.merge(daysSinceFirst: (Time.current.in_time_zone(zone).to_date - first).to_i))
    end

    private

    def header(data)
      { key: @key, name: data.fetch("name"), artist: { key: data.fetch("artist_key"), name: data.fetch("artist_name") },
        coverUrl: CoverArt::Client.approved(data.fetch("cover")), mbid: data.fetch("mbid"), totalPlays: data.fetch("total"),
        rankAllTime: data.fetch("rank"), shareAllTime: data.fetch("total").fdiv(data.fetch("history_total")),
        uniqueTracks: data.fetch("unique_tracks"), listeningMs: data.fetch("listening_ms"),
        playsMissingDuration: data.fetch("missing_duration") }
    end

    def aggregates
      binds = { user: @user.id, key: @key, tz: @user.reporting_timezone }
      ActiveRecord::Base.connection.select_all(ActiveRecord::Base.sanitize_sql_array([ <<~SQL, binds ])).first
        WITH per_variant AS (
          SELECT name_variant_id, count(*) AS plays
            FROM scrobbles WHERE user_id = :user AND removed_at IS NULL GROUP BY name_variant_id
        ), #{Identity.ctes("SELECT name_variant_id FROM per_variant")},
        variants AS MATERIALIZED (
          SELECT keyed.*, per_variant.plays FROM keyed JOIN per_variant ON per_variant.name_variant_id = keyed.id
        ),
        album_counts AS (
          SELECT album_key, sum(plays)::bigint AS total
            FROM variants WHERE album_key IS NOT NULL GROUP BY album_key
        ),
        ranked AS (
          SELECT album_key, total, row_number() OVER (ORDER BY total DESC, album_key) AS rank FROM album_counts
        ),
        target AS MATERIALIZED (
          SELECT * FROM ranked WHERE album_key = :key
        ),
        album_variants AS MATERIALIZED (
          SELECT variants.* FROM target JOIN variants USING (album_key)
        ),
        plays AS MATERIALIZED (
          SELECT s.id, s.played_at, ((s.played_at AT TIME ZONE 'UTC') AT TIME ZONE :tz)::date AS day,
                 v.track_key, v.track_name, v.album_name, duration.ms
            FROM album_variants v JOIN scrobbles s ON s.name_variant_id = v.id
            LEFT JOIN LATERAL (
              SELECT max(o.duration_ms) AS ms FROM listening_observations o
               WHERE o.user_id = :user AND o.scrobble_id = s.id AND o.duration_ms > 0
            ) duration ON TRUE
           WHERE s.user_id = :user AND s.removed_at IS NULL
        ),
        album_label AS (
          SELECT mode() WITHIN GROUP (ORDER BY album_name) AS name FROM plays
        ),
        album_artist AS (
          SELECT artist_key, artist_name FROM album_variants
           GROUP BY artist_key, artist_name ORDER BY sum(plays) DESC, artist_name, artist_key LIMIT 1
        ),
        tracks AS (
          SELECT track_key AS key, mode() WITHIN GROUP (ORDER BY track_name) AS name, count(*) AS plays,
                 min(played_at) AS first_at, max(played_at) AS last_at
            FROM plays GROUP BY track_key
        ),
        days AS (
          SELECT day, count(*) AS plays FROM plays GROUP BY day
        )
        SELECT target.total, target.rank, album_label.name, album_artist.*, al.mbid,
               coalesce(art.thumbnail_250, art.thumbnail_500, inferred.url) AS cover,
               (SELECT sum(plays)::bigint FROM per_variant) AS history_total,
               (SELECT coalesce(sum(ms), 0) FROM plays) AS listening_ms,
               (SELECT count(*) FROM plays WHERE ms IS NULL) AS missing_duration,
               (SELECT count(*) FROM tracks) AS unique_tracks,
               (SELECT json_agg(json_build_array(day, plays))::text FROM days) AS days,
               json_build_array(
                 (SELECT json_build_object('at', played_at AT TIME ZONE 'UTC', 'track', track_name)
                    FROM plays ORDER BY played_at, id LIMIT 1),
                 (SELECT json_build_object('at', played_at AT TIME ZONE 'UTC', 'track', track_name)
                    FROM plays ORDER BY played_at DESC, id DESC LIMIT 1)
               )::text AS bounds,
               (SELECT json_agg(json_build_object(
                    'key', key, 'name', name, 'plays', plays,
                    'firstPlayAt', first_at AT TIME ZONE 'UTC', 'lastPlayAt', last_at AT TIME ZONE 'UTC'
                 ) ORDER BY plays DESC, name, key)::text
                 FROM (SELECT * FROM tracks ORDER BY plays DESC, name, key LIMIT 200) breakdown) AS tracks
          FROM target CROSS JOIN album_label CROSS JOIN album_artist
          LEFT JOIN albums al ON al.id = CASE WHEN left(target.album_key, 1) = 'l' THEN substr(target.album_key, 2)::bigint END
          LEFT JOIN metadata_artworks art ON art.provider = 'coverartarchive' AND art.release_id = al.mbid AND art.found_on IS NOT NULL
          LEFT JOIN (#{Overview::INFERRED_SQL}) inferred ON inferred.subject_key = target.album_key
      SQL
    end
  end
end
