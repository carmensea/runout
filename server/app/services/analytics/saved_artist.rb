module Analytics
  class SavedArtist
    def initialize(user)
      @user = user
    end

    def fetch(key, persist: true)
      ActiveRecord::Base.uncached do
        saved = stats.find_by(artist_key: key)
        payload = if saved && fresh?(saved)
          saved.payload
        else
          started_at = Time.current
          rebuild(key, ArtistRoster.new(@user), started_at: started_at, persist: persist)
        end
        with_days_since_first(payload) if payload
      end
    end

    def fresh?(saved)
      return false unless saved.timezone == @user.reporting_timezone && saved.name_variant_ids.any?

      # An entirely new variant isn't in this probe. The nightly refresh resolves changed
      # variants against the full roster and finds new spellings, including the first play of a new key.
      scope = ArtistScope.new(@user, saved.artist_key, saved.name_variant_ids)
      scope.signature.all? { |field, value| saved[field] == value } && saved.catalogue_version == scope.catalogue_version
    end

    def rebuild(key, roster, started_at:, persist: true)
      entry = roster[key]
      return unless entry

      scope = ArtistScope.new(@user, key, entry.fetch("variant_ids"))
      signature = scope.signature
      version = scope.catalogue_version
      payload = ArtistDetail.new(scope, roster).call
      return unless payload

      payload[:meta] = { computedAt: started_at.utc.iso8601(6), timezone: @user.reporting_timezone, stale: false }
      payload = payload.as_json
      if persist
        ArtistStat.upsert(signature.merge(user_id: @user.id, artist_key: key, payload: payload, timezone: @user.reporting_timezone,
                                         catalogue_version: version, name_variant_ids: scope.variant_ids, computed_at: started_at),
                          unique_by: [ :user_id, :artist_key ], returning: false, on_duplicate: Arel.sql(<<~SQL.squish))
          payload = excluded.payload, timezone = excluded.timezone, plays_count = excluded.plays_count,
          max_scrobble_id = excluded.max_scrobble_id, max_removed_at = excluded.max_removed_at,
          catalogue_version = excluded.catalogue_version, plays_version = excluded.plays_version,
          name_variant_ids = excluded.name_variant_ids, computed_at = excluded.computed_at
          WHERE artist_stats.computed_at <= excluded.computed_at
        SQL
      end
      payload
    end

    private

    def stats = ArtistStat.where(user_id: @user.id)

    def with_days_since_first(payload)
      discovery = payload.fetch("discovery")
      time = Time.iso8601(discovery.fetch("firstPlay").fetch("at"))
      zone = Period.zone(@user.reporting_timezone)
      days = (Time.current.in_time_zone(zone).to_date - time.in_time_zone(zone).to_date).to_i
      payload.merge("discovery" => discovery.merge("daysSinceFirst" => days))
    end
  end
end
