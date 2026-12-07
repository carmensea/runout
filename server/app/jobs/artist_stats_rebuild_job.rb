class ArtistStatsRebuildJob < ApplicationJob
  BATCH_SIZE = 200

  def perform(user_id = nil, after_key = nil)
    unless user_id
      users = User.where(id: Scrobble.select(:user_id)).or(User.where(id: ArtistStat.select(:user_id)))
      users.find_each { |user| self.class.perform_later(user.id) }
      return
    end

    user = User.find_by(id: user_id)
    return unless user

    started_at = Time.current
    roster = Analytics::ArtistRoster.new(user)
    keys = roster.entries.pluck("key").sort
    next_keys = after_key ? keys.drop_while { |key| key <= after_key } : keys
    store = Analytics::SavedArtist.new(user)
    next_keys.first(BATCH_SIZE).each { |key| store.rebuild(key, roster, started_at: started_at) }
    if next_keys.size > BATCH_SIZE
      self.class.perform_later(user.id, next_keys.fetch(BATCH_SIZE - 1))
    else
      # Only remove rows older than this roster snapshot. A concurrent request may have
      # computed a new key since it was taken.
      ArtistStat.where(user_id: user.id).where.not(artist_key: keys).where("computed_at < ?", started_at).delete_all
    end
  end
end
