namespace :spotify_playlists do
  def spotify_playlist_user(username)
    abort "Spotify playlist import is unavailable" unless SpotifyPlaylists::Access.enabled? && username.present?

    uid = Lastfm::AccountPolicy.normalize(username)
    identity = Identity.active.find_by(provider: Identity::LASTFM, uid: uid)
    user = identity&.user
    abort "Spotify playlist import is unavailable for this account" unless SpotifyPlaylists::Access.available?(user)

    user
  end

  desc "Queue a read-only Spotify playlist import for a Runout username"
  task :import, [ :username ] => :environment do |_task, args|
    run, started = SpotifyPlaylists::Runs.start!(spotify_playlist_user(args[:username]))
    puts(started ? "Queued import #{run.id}" : "Import #{run.id} is already active")
  end

  desc "Show aggregate Spotify playlist counts for a Runout username"
  task :status, [ :username ] => :environment do |_task, args|
    puts SpotifyPlaylists::Counts.for(spotify_playlist_user(args[:username])).to_json
  end
end
