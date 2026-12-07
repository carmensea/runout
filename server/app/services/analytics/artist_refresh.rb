module Analytics
  class ArtistRefresh
    # Replay a short window for writes that set timestamps before their transaction commits.
    # The full weekly sweep also reconciles backdated changes.
    OVERLAP = 1.hour

    def initialize(user)
      @user = user
    end

    def call
      started_at = Time.current
      changes = changed_variants((@user.artist_stats_refreshed_at || started_at - 1.day) - OVERLAP, started_at)
      refresh(changes, started_at) if changes.any?
      User.where(id: @user.id).where("artist_stats_refreshed_at IS NULL OR artist_stats_refreshed_at < ?", started_at)
          .update_all(artist_stats_refreshed_at: started_at)
    end

    private

    def changed_variants(from, to)
      binds = { user: @user.id, from: from, to: to }
      ActiveRecord::Base.connection.select_rows(ActiveRecord::Base.sanitize_sql_array([ <<~SQL, binds ])).to_h
        SELECT variant, max(changed_at) FROM (
          SELECT name_variant_id AS variant, created_at AS changed_at FROM scrobbles WHERE user_id = :user
          UNION ALL
          SELECT name_variant_id, removed_at FROM scrobbles WHERE user_id = :user AND removed_at IS NOT NULL
          UNION ALL
          SELECT from_variant_id, updated_at FROM scrobble_corrections WHERE user_id = :user AND state = 'applied'
          UNION ALL
          SELECT to_variant_id, updated_at FROM scrobble_corrections WHERE user_id = :user AND state = 'applied'
          UNION ALL
          SELECT s.name_variant_id, r.updated_at FROM scrobble_removals r JOIN scrobbles s ON s.id = r.scrobble_id
           WHERE r.user_id = :user AND s.user_id = :user AND r.state = 'restored'
          UNION ALL
          SELECT s.name_variant_id, o.updated_at FROM listening_observations o JOIN scrobbles s ON s.id = o.scrobble_id
           WHERE o.user_id = :user AND s.user_id = :user AND o.duration_ms > 0
        ) changes WHERE changed_at >= :from AND changed_at < :to GROUP BY variant
      SQL
    end

    def refresh(changes, started_at)
      roster = ArtistRoster.new(@user)
      store = SavedArtist.new(@user)
      stats = ArtistStat.where(user_id: @user.id)
      previous = stats.where("name_variant_ids && ARRAY[?]::bigint[]", changes.keys).index_by(&:artist_key)
      roster.entries.each do |entry|
        key = entry.fetch("key")
        saved = previous.delete(key)
        ids = entry.fetch("variant_ids")
        newest_change = (ids | Array(saved&.name_variant_ids)).filter_map { |id| changes[id] }.max
        next unless newest_change
        next if saved && saved.computed_at >= newest_change && saved.name_variant_ids == ids && store.fresh?(saved)

        store.rebuild(key, roster, started_at: started_at)
      end
      stats.where(artist_key: previous.keys).where("computed_at < ?", started_at).delete_all
    end
  end
end
