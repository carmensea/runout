module Analytics
  class ArtistDetail
    def initialize(scope, roster)
      @scope = scope
      @roster = roster
      @entry = roster[scope.key]
    end

    def call
      data = aggregates
      return if data.fetch("total").zero?

      counts = Hash.new(0)
      matrix = Array.new(7) { Array.new(24, 0) }
      JSON.parse(data.fetch("hours")).each do |date, weekday, hour, plays|
        counts[Date.iso8601(date)] += plays
        matrix[weekday - 1][hour] += plays
      end
      months = ArtistActivity.monthly(counts)
      first, last = JSON.parse(data.fetch("bounds"))
      { header: header(data), discovery: discovery(first, last), monthly: months, rotations: ArtistActivity.rotations(months),
        days: ArtistActivity.days(counts, matrix), topTracks: JSON.parse(data.fetch("tracks")),
        topAlbums: albums(JSON.parse(data.fetch("albums"))) }
    end

    private

    def aggregates
      @scope.rows(<<~SQL).first
        WITH #{@scope.keyed_ctes},
        plays AS MATERIALIZED (
          SELECT s.id, s.played_at, (s.played_at AT TIME ZONE 'UTC') AT TIME ZONE :tz AS local_at,
                 k.artist_name, k.track_key, k.track_name, k.album_key, k.album_name, duration.ms
            FROM scrobbles s JOIN keyed k ON k.id = s.name_variant_id
            LEFT JOIN LATERAL (
              SELECT max(o.duration_ms) AS ms FROM listening_observations o
               WHERE o.user_id = :user AND o.scrobble_id = s.id AND o.duration_ms > 0
            ) duration ON TRUE
           WHERE s.user_id = :user AND s.removed_at IS NULL AND k.artist_key = :key
        ),
        tracks AS (
          SELECT track_key AS key, mode() WITHIN GROUP (ORDER BY track_name) AS name,
                 mode() WITHIN GROUP (ORDER BY album_name) AS album, count(*) AS plays,
                 min(played_at) AS first_at, max(played_at) AS last_at
            FROM plays GROUP BY track_key
        ),
        albums AS (
          SELECT album_key AS key, mode() WITHIN GROUP (ORDER BY album_name) AS name, count(*) AS plays
            FROM plays WHERE album_key IS NOT NULL GROUP BY album_key
        ),
        hours AS (
          SELECT local_at::date AS day, extract(isodow FROM local_at)::int AS weekday,
                 extract(hour FROM local_at)::int AS hour, count(*) AS plays
            FROM plays GROUP BY 1, 2, 3
        )
        SELECT count(*) AS total, mode() WITHIN GROUP (ORDER BY artist_name) AS name,
               coalesce(sum(ms), 0) AS listening_ms, count(*) FILTER (WHERE ms IS NULL) AS missing_duration,
               (SELECT count(*) FROM tracks) AS unique_tracks, (SELECT count(*) FROM albums) AS unique_albums,
               (SELECT count(*) FROM tracks WHERE plays = 1) AS tracks_played_once,
               (SELECT json_agg(json_build_array(day, weekday, hour, plays))::text FROM hours) AS hours,
               json_build_array(
                 (SELECT json_build_object('at', played_at AT TIME ZONE 'UTC', 'track', track_name, 'album', album_name)
                    FROM plays ORDER BY played_at, id LIMIT 1),
                 (SELECT json_build_object('at', played_at AT TIME ZONE 'UTC', 'track', track_name, 'album', album_name)
                    FROM plays ORDER BY played_at DESC, id DESC LIMIT 1)
               )::text AS bounds,
               (SELECT coalesce(json_agg(json_build_object(
                    'key', key, 'name', name, 'album', album, 'plays', plays,
                    'firstPlayAt', first_at AT TIME ZONE 'UTC', 'lastPlayAt', last_at AT TIME ZONE 'UTC'
                 ) ORDER BY plays DESC, name, key), '[]')::text
                 FROM (SELECT * FROM tracks ORDER BY plays DESC, name, key LIMIT 20) top) AS tracks,
               (SELECT coalesce(json_agg(top ORDER BY plays DESC, name, key), '[]')::text
                 FROM (SELECT * FROM albums ORDER BY plays DESC, name, key LIMIT 10) top) AS albums
          FROM plays
      SQL
    end

    def header(data)
      profile = ArtistProfiles.for_keys([ @scope.key ]).fetch(@scope.key)
      { key: @scope.key, name: data.fetch("name"), mbid: @scope.catalogue.find { |row| row["artist_key"] == @scope.key }&.fetch("mbid"),
        genres: { broad: profile.genres.broad, sub: profile.genres.sub }, kind: profile.kind,
        totalPlays: data.fetch("total"), rankAllTime: @entry.fetch("rank"), shareAllTime: @entry.fetch("plays").fdiv(@roster.total_plays),
        uniqueTracks: data.fetch("unique_tracks"), uniqueAlbums: data.fetch("unique_albums"), tracksPlayedOnce: data.fetch("tracks_played_once"),
        listeningMs: data.fetch("listening_ms"), playsMissingDuration: data.fetch("missing_duration") }
    end

    def discovery(first, last)
      year = Time.iso8601(first.fetch("at")).in_time_zone(@scope.user.reporting_timezone).year
      { firstPlay: first, lastPlay: last, firstYear: year, rankFirstYear: @roster.discovery_rank(@entry) }
    end

    def albums(rows)
      covers = @scope.catalogue.to_h { |variant| [ variant["album_key"], variant["cover"] ] }
      rows.each do |row|
        url = CoverArt::Client.approved(covers[row.fetch("key")])
        row["coverUrl"] = url if url
      end
    end
  end
end
