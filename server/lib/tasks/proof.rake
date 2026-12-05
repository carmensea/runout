# The proof run (docs/voyager-migration.md §4b, deploy/voyager/prove.sh): synthetic events on a disposable
# copy, so the rollback rehearsal has something of every kind to carry, and anonymous counts to compare
# both sides with. Nothing here calls Spotify, Last.fm or any other service, and nothing prints a name,
# title, token or user id: users are numbered by creation order (the same on both sides of a restore).
namespace :proof do
  # Writes only where all three hold: RUNOUT_PROOF=1, every configured origin is under `.invalid` (no
  # browser can reach the instance), and no Spotify client credentials are present (no token can be
  # refreshed). Production and staging fail the second or the third.
  proof_guard = lambda do
    abort "REFUSED: proof tasks run only with RUNOUT_PROOF=1" unless ENV["RUNOUT_PROOF"] == "1"
    hosts = Runout::Origins.hosts
    abort "REFUSED: an origin of this instance is not under .invalid" unless hosts.any? && hosts.all? { _1.to_s.end_with?(".invalid") }
    abort "REFUSED: Spotify client credentials are present" if Spotify::Config.client_id || Spotify::Config.client_secret
  end

  users_by_index = -> { User.order(:created_at, :id).to_a }

  desc "Proof instances only: synthetic post-freeze events for the first USERS (default 2) accounts. SINCE=<freeze time> picks the pre-freeze play each removes"
  task synthetic_events: :environment do
    proof_guard.call
    since = Time.iso8601(ENV.fetch("SINCE"))
    count = Integer(ENV.fetch("USERS", "2"))
    users = users_by_index.call.first(count)
    abort "REFUSED: needs #{count} accounts, found #{users.size}" if users.size < count

    # This process only: the switches its writes need. The running app's switches are unchanged.
    %i[spotify_ingestion_enabled history_import_enabled].each { Rails.configuration.x.public_send(:"#{_1}=", "true") }
    now = Time.current.change(usec: 0)
    stamp = SecureRandom.hex(4)
    tally = users.each_with_index.map do |user, i|
      spotify = ListeningSource.spotify.where(user: user, state: "connected").order(:id).first ||
                ListeningSource.create!(user: user, provider: "spotify", external_account_id: "proof-#{stamp}-#{i}", display_name: "Proof",
                                        connected_at: now)
      ms = ((now - (10 + i).minutes).to_f * 1000).round
      raw = Time.at(Rational(ms, 1000)).utc.iso8601(3)
      play = Listening::Recorder.new(spotify).record!(
        Listening::Event.new(provider: "spotify", source_event_id: "proof-#{stamp}-#{ms}", reported_at: Time.iso8601(raw), reported_at_raw: raw,
                             timestamp_kind: "spotify_played_at", duration_ms: 200_000, artist_name: "Proof Artist #{stamp}", track_name: "Proof Spotify #{i}",
                             album_name: "Proof LP", provider_track_id: "proof-#{stamp}-#{i}", provider_album_id: "proof", provider_artist_ids: [ "proof" ],
                             isrc: nil, context: nil)
      ).outcome
      at = now - (20 + i).minutes
      lastfm = Listening::Recorder.new(HistoryImport::LastfmEntries.source_for!(user.id)).record!(
        Listening::Event.new(provider: "lastfm", source_event_id: "#{at.to_i}:proof-#{stamp}-#{i}:0", reported_at: at, reported_at_raw: at.to_i.to_s,
                             timestamp_kind: "lastfm_start", duration_ms: nil, artist_name: "Proof Artist #{stamp}", track_name: "Proof Last.fm #{i}",
                             album_name: "Proof LP", provider_track_id: nil, provider_album_id: nil, provider_artist_ids: [], isrc: nil, context: nil)
      ).outcome
      # A report held for a person, then decided by them: a review decision since the freeze.
      held_at = now - (30 + i).minutes
      held = ListeningStorage.writing_for("spotify") do
        ListeningObservation.create!(user: user, listening_source: spotify, provider: "spotify", source_event_id: "proof-#{stamp}-held-#{i}",
                                     reported_at: held_at, reported_at_raw: held_at.utc.iso8601(3), timestamp_kind: "spotify_played_at",
                                     name_variant: NameVariant.for!(artist_name: "Proof Artist #{stamp}", track_name: "Proof Held #{i}", album_name: "Proof LP"),
                                     link_state: "pending_review", match_evidence: { "reason" => "proof" }, received_at: now, last_seen_at: now)
      end
      decision = Listening::Review.separate!(held, by: user)
      # A play from before the freeze, removed after it.
      removed = Scrobble.present.where(user: user).where(created_at: ...since).order(played_at: :desc).first
      removed&.update_columns(removed_at: now)
      { user: i, spotify: play, lastfm: lastfm, decision: decision, removed_pre_freeze_play: removed ? 1 : 0 }
    end
    puts({ created: tally }.to_json)
  end

  desc "Read-only: anonymous counts of what was recorded or changed since SINCE, per user index, and duplicates"
  task counts: :environment do
    since = Time.iso8601(ENV.fetch("SINCE"))
    index = users_by_index.call.each_with_index.to_h { |u, i| [ u.id, i ] }
    per_user = ->(scope) { scope.group(:user_id).count.to_h { |id, n| [ index.fetch(id, "?"), n ] }.sort.to_h }
    dup_obs = ListeningObservation.group(:listening_source_id, :source_event_id).having("count(*) > 1").count.size
    dup_plays = Scrobble.group(:user_id, :played_at, :seq).having("count(*) > 1").count.size
    puts({
      users: index.size,
      plays_since: Scrobble.where(created_at: since..).group(:source).count.sort.to_h,
      plays_since_by_user: per_user.(Scrobble.where(created_at: since..)),
      removed_since_by_user: per_user.(Scrobble.where(removed_at: since..)),
      observations_since_by_user: per_user.(ListeningObservation.where(received_at: since..)),
      decisions_since: ReviewDecision.where(subject_type: "ListeningObservation", created_at: since..).count,
      submissions_since: ListenSubmission.where(received_at: since..).group(:state).count.sort.to_h,
      active_spotify_sources_by_user: per_user.(ListeningSource.spotify.where(state: "connected", paused_at: nil)),
      duplicate_observations: dup_obs, duplicate_plays: dup_plays
    }.to_json)
  end
end
