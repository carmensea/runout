# Navidrome as a listening source (docs/navidrome-plan.md §1.4). Run by the owner on the server.
# Nothing here prints a stored secret: a token is shown once, when issued, and only its digest is kept.
namespace :navidrome do
  find_user = lambda do |id|
    next User.find(id) if id.present?

    users = User.limit(2).to_a
    abort "Several Runout accounts exist: give the account id, e.g. bin/rails \"navidrome:token[<user uuid>]\"." if users.size > 1
    users.first or abort "No Runout account exists yet: sign in once first."
  end

  find_source = lambda do |user|
    ListeningSource.find_by(provider: "navidrome", external_account_id: Navidrome::Token.account_id(user)) or
      abort "This account has no Navidrome source yet: run bin/rails navidrome:token first."
  end

  desc "Issue the token Navidrome submits listens with ([user_id], NAME=<shown in Navidrome>). Replaces any previous token."
  task :token, [ :user_id ] => :environment do |_t, args|
    user = find_user.(args[:user_id])
    source, token = Navidrome::Token.issue!(user, display_name: ENV["NAME"])
    puts "Navidrome source #{source.id} for account #{user.id} (#{source.display_name})."
    puts "Token (shown once; paste it into Navidrome → Personal → ListenBrainz, then keep it nowhere else):"
    puts token
    warn "Note: NAVIDROME_INGESTION_ENABLED is off here: the API answers 503 (Navidrome keeps retrying) until it is on." unless ListeningStorage.enabled?("navidrome")
  end

  desc "Revoke the Navidrome token ([user_id]). Stored plays and submissions stay."
  task :revoke, [ :user_id ] => :environment do |_t, args|
    source = find_source.(find_user.(args[:user_id]))
    Navidrome::Token.revoke!(source)
    puts "Revoked: Navidrome's submissions now answer 401. Unlink ListenBrainz in Navidrome as well."
  end

  desc "Pause accepting listens ([user_id]): Navidrome is told to retry later and keeps them meanwhile"
  task :pause, [ :user_id ] => :environment do |_t, args|
    find_source.(find_user.(args[:user_id])).update!(paused_at: Time.current)
    puts "Paused."
  end

  desc "Resume accepting listens ([user_id])"
  task :resume, [ :user_id ] => :environment do |_t, args|
    find_source.(find_user.(args[:user_id])).update!(paused_at: nil)
    puts "Resumed."
  end

  desc "Show the Navidrome source's state and its submissions by state ([user_id]). Read-only."
  task :status, [ :user_id ] => :environment do |_t, args|
    source = find_source.(find_user.(args[:user_id]))
    puts({ source: source.id, state: source.state, paused: source.paused?, token: source.ingest_token_digest ? "issued #{source.token_issued_at&.utc&.iso8601}" : "none",
           enabled: ListeningStorage.enabled?("navidrome"), last_success_at: source.last_success_at&.utc&.iso8601,
           last_new_play_at: source.last_new_play_at&.utc&.iso8601, plays_added: source.plays_added, newest_play: source.high_water_at&.utc&.iso8601,
           consecutive_failures: source.consecutive_failures, last_error: source.last_error,
           now_playing: source.now_playing_report && source.now_playing_report.slice("artist_name", "track_name"),
           submissions: source.submissions.group(:state).count,
           observations: ListeningObservation.where(listening_source: source).group(:link_state).count }.to_json)
  end

  desc "Process stored submissions again now (STATE=failed|rejected|pending, default failed; ID=<one submission>)"
  task reprocess: :environment do
    scope = ListenSubmission.where(listening_source: ListeningSource.where(provider: "navidrome"))
    scope = ENV["ID"].present? ? scope.where(id: ENV["ID"]) : scope.where(state: ENV.fetch("STATE", "failed"))
    ingest = Navidrome::Ingest.new
    results = scope.order(:received_at).pluck(:id).map { |id| ingest.process!(id, force: true) }
    puts results.tally.to_json
  end
end
