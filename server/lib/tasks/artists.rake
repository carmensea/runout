namespace :artists do
  def artist_stats_user(username)
    abort "Supply a Last.fm username" if username.blank?

    uid = Lastfm::AccountPolicy.normalize(username)
    Identity.active.find_by(provider: Identity::LASTFM, uid: uid)&.user || abort("Account not found")
  end

  desc "Queue a complete rebuild of saved artist stats for a Last.fm username"
  task :rebuild, [ :username ] => :environment do |_task, args|
    ArtistStatsRebuildJob.perform_later(artist_stats_user(args[:username]).id)
  end

  desc "Print saved artist stat counts and the oldest computation time"
  task :status, [ :username ] => :environment do |_task, args|
    user = artist_stats_user(args[:username])
    stats = ArtistStat.where(user_id: user.id)
    store = Analytics::SavedArtist.new(user)
    roster = Analytics::ArtistRoster.new(user)
    stale = stats.find_each.count do |saved|
      entry = roster[saved.artist_key]
      entry.nil? || entry.fetch("variant_ids") != saved.name_variant_ids || !store.fresh?(saved)
    end
    puts({ rows: stats.count, stale: stale, oldest_computed_at: stats.minimum(:computed_at) }.to_json)
  end
end
