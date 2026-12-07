module Analytics
  # The bounded checks used on a saved hit. Every entry point takes a user, including
  # the inferred cover lookup and the observation lookup in ArtistDetail.
  class ArtistScope
    attr_reader :user, :key, :variant_ids

    def initialize(user, key, variant_ids)
      @user, @key, @variant_ids = user, key, variant_ids
    end

    def rows(sql)
      ActiveRecord::Base.connection.select_all(ActiveRecord::Base.sanitize_sql_array([
        sql, { user: user.id, ids: variant_ids, key: key, tz: user.reporting_timezone }
      ])).to_a
    end

    def signature
      rows(<<~SQL).first
        SELECT coalesce(sum(plays), 0)::bigint AS plays_count, max(last_id) AS max_scrobble_id,
               max(removed) AS max_removed_at,
               md5(string_agg(concat_ws(':', name_variant_id, plays, last_id, removed, active_ids), '|' ORDER BY name_variant_id)) AS plays_version
          FROM (
            SELECT name_variant_id, count(*) FILTER (WHERE removed_at IS NULL) AS plays,
                   max(id) AS last_id, max(removed_at) AS removed,
                   sum(id) FILTER (WHERE removed_at IS NULL) AS active_ids
              FROM scrobbles WHERE user_id = :user AND name_variant_id = ANY(ARRAY[:ids]::bigint[])
             GROUP BY name_variant_id
          ) versions
      SQL
    end

    def keyed_ctes
      Identity.ctes("SELECT unnest(ARRAY[:ids]::bigint[]) AS name_variant_id")
    end

    def catalogue
      @catalogue ||= rows(<<~SQL)
        WITH #{keyed_ctes},
        merged_members AS (
          SELECT root_id, string_agg(id::text, ',' ORDER BY id) AS ids
            FROM #{Catalogue::Roots.sql("artists")} roots
           WHERE 'a' || root_id = :key
           GROUP BY root_id
        )
        SELECT k.*, ar.mbid, COALESCE(art.thumbnail_250, art.thumbnail_500, inferred.url) AS cover,
               members.ids AS merged_members, profile.updated_at AS profile_updated, genres.computed_at AS genres_computed, overrides.version AS overrides_version
          FROM keyed k
          LEFT JOIN artists ar ON ar.id = CASE WHEN left(k.artist_key, 1) = 'a' THEN substr(k.artist_key, 2)::bigint END
          LEFT JOIN merged_members members ON members.root_id = ar.id
          LEFT JOIN albums al ON al.id = CASE WHEN left(k.album_key, 1) = 'l' THEN substr(k.album_key, 2)::bigint END
          LEFT JOIN metadata_artworks art ON art.provider = 'coverartarchive' AND art.release_id = al.mbid AND art.found_on IS NOT NULL
          LEFT JOIN (#{Overview::INFERRED_SQL}) inferred ON inferred.subject_key = k.album_key
          LEFT JOIN metadata_artists profile ON profile.provider = '#{Metadata::Enrichment::PROVIDER}' AND profile.provider_id = ar.mbid
          LEFT JOIN genre_classifications genres ON genres.level = 'artist' AND genres.provider_id = ar.mbid
          LEFT JOIN LATERAL (
            SELECT jsonb_agg(value ORDER BY field) AS version FROM metadata_overrides
             WHERE entity_kind = 'artist' AND provider_id = ar.mbid AND field IN ('artist_type', 'gender')
          ) overrides ON TRUE
         ORDER BY k.id
      SQL
    end

    def catalogue_version = Digest::SHA256.hexdigest(catalogue.to_json)
  end
end
