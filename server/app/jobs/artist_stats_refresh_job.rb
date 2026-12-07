class ArtistStatsRefreshJob < ApplicationJob
  def perform(user_id = nil)
    if user_id
      user = User.find_by(id: user_id)
      Analytics::ArtistRefresh.new(user).call if user
    else
      User.where(id: Scrobble.select(:user_id)).find_each { |user| self.class.perform_later(user.id) }
    end
  end
end
