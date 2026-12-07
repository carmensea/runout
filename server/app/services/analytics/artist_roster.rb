module Analytics
  # One history aggregation, shared by ranking, discovery ranks and batch jobs.
  class ArtistRoster
    ALL = Period.parse("all", time_zone: "UTC")

    attr_reader :entries, :total_plays

    def initialize(user, period: ALL)
      @timezone = user.reporting_timezone
      range = period.utc_range(@timezone)
      filter = period.all? ? "TRUE" : "played_at >= :from AND played_at < :to"
      binds = { user: user.id, from: range.begin, to: range.end }
      @entries = ActiveRecord::Base.connection.select_all(ActiveRecord::Base.sanitize_sql_array([ <<~SQL, binds ])).to_a
        WITH per_variant AS (
          SELECT name_variant_id, min(played_at) AS first_ever,
                 count(*) FILTER (WHERE #{filter}) AS plays,
                 min(played_at) FILTER (WHERE #{filter}) AS first_play,
                 max(played_at) FILTER (WHERE #{filter}) AS last_play
            FROM scrobbles WHERE user_id = :user AND removed_at IS NULL GROUP BY name_variant_id
        ), #{Identity.ctes("SELECT name_variant_id FROM per_variant")},
        names AS (
          SELECT DISTINCT ON (artist_key) artist_key, artist_name
            FROM per_variant JOIN keyed ON keyed.id = per_variant.name_variant_id
           WHERE plays > 0
           GROUP BY artist_key, artist_name ORDER BY artist_key, sum(plays) DESC, artist_name
        ),
        totals AS (
          SELECT artist_key AS key, min(first_ever) AS first_ever_play_at,
                 min(first_play) AS first_play_at, max(last_play) AS last_play_at,
                 sum(plays)::bigint AS plays, json_agg(id ORDER BY id)::text AS variant_ids
            FROM per_variant JOIN keyed ON keyed.id = per_variant.name_variant_id
           GROUP BY artist_key HAVING sum(plays) > 0
        )
        SELECT totals.*, names.artist_name AS name FROM totals JOIN names ON names.artist_key = totals.key
      SQL
      @entries.each { |entry| entry["variant_ids"] = JSON.parse(entry.fetch("variant_ids")) }
      @entries.sort_by! { |entry| [ -entry.fetch("plays"), entry.fetch("name"), entry.fetch("key") ] }
      @total_plays = @entries.sum { |entry| entry.fetch("plays") }
      @entries.each_with_index { |entry, index| entry["rank"] = index + 1 }
      @by_key = @entries.index_by { |entry| entry.fetch("key") }
    end

    def [](key) = @by_key[key]

    def discovery_rank(entry)
      @discovery_ranks ||= @entries.group_by { |item| local_year(item) }.values.each_with_object({}) do |cohort, ranks|
        cohort.sort_by { |item| [ item.fetch("first_ever_play_at"), item.fetch("key") ] }.each_with_index do |item, index|
          ranks[item.fetch("key")] = index + 1
        end
      end
      @discovery_ranks.fetch(entry.fetch("key"))
    end

    private

    def local_year(entry) = entry.fetch("first_ever_play_at").in_time_zone(@timezone).year
  end
end
