# The proof run (docs/voyager-migration.md §4b, deploy/voyager/prove.sh): a synthetic archive for the
# disposable Railway project, synthetic events on the disposable Voyager copy, anonymous counts to compare
# both sides with, and the effective switches as booleans. Nothing here calls Spotify, Last.fm or any other
# service: the tasks that switch storage on do it in their own process only, and every HTTP request from
# that process raises (Runout::ProofNoNetwork). Nothing prints a name, title, token or user id: users are
# numbered by creation order (the same on both sides of a restore).
require "net/http"
require "socket"

module Runout
  # While `on` is true, this process opens no connection: Net::HTTP (whichever class the constant names when
  # it is switched on) and TCP sockets themselves raise. Switched on by the proof tasks that turn storage on;
  # a test can switch it off again.
  module ProofNoNetwork
    MESSAGE = "proof task: no network from this process".freeze

    class << self
      attr_accessor :on

      def activate!
        Net::HTTP.prepend(HTTP) unless Net::HTTP.ancestors.include?(HTTP)
        TCPSocket.singleton_class.prepend(Sockets) unless TCPSocket.singleton_class.ancestors.include?(Sockets)
        Socket.singleton_class.prepend(Sockets) unless Socket.singleton_class.ancestors.include?(Sockets)
        self.on = true
      end
    end

    module HTTP
      def start(...)
        raise IOError, MESSAGE if ProofNoNetwork.on

        super
      end

      def request(...)
        raise IOError, MESSAGE if ProofNoNetwork.on

        super
      end
    end

    module Sockets
      %i[new open tcp].each do |name|
        define_method(name) do |*args, **kwargs, &block|
          raise IOError, MESSAGE if ProofNoNetwork.on && (name != :new || self <= TCPSocket)

          super(*args, **kwargs, &block)
        end
      end
    end
  end
end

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

  # This process only: the storage switches its writes need, with the network closed first.
  storage_on_offline = lambda do |*switches|
    Runout::ProofNoNetwork.activate!
    switches.each { Rails.configuration.x.public_send(:"#{_1}=", "true") }
  end

  users_by_index = -> { User.order(:created_at, :id).to_a }

  event = lambda do |provider:, id:, at:, kind:, track:, stamp:, duration: 200_000|
    raw = kind == "spotify_played_at" ? at.utc.iso8601(3) : at.to_i.to_s
    Listening::Event.new(provider: provider, source_event_id: id, reported_at: at, reported_at_raw: raw, timestamp_kind: kind,
                         duration_ms: provider == "lastfm" ? nil : duration, artist_name: "Proof Artist #{stamp}", track_name: track,
                         album_name: "Proof LP", provider_track_id: provider == "spotify" ? "proof-#{id}" : nil,
                         provider_album_id: provider == "spotify" ? "proof" : nil, provider_artist_ids: provider == "spotify" ? [ "proof" ] : [],
                         isrc: nil, context: nil)
  end

  desc "Read-only: the effective provider switches and whether provider credentials are present, as booleans only"
  task effective_config: :environment do
    on = ->(value) { %w[true 1].include?(value.to_s) }
    x = Rails.configuration.x
    switches = %i[spotify_ingestion_enabled listenbrainz_ingestion_enabled history_import_enabled lastfm_sync_enabled lastfm_sync_automatic
                  metadata_enrichment_enabled lastfm_loved_import_enabled catalogue_decisions_enabled passkeys_enabled navidrome_ingestion_enabled]
    credentials = %w[SPOTIFY_CLIENT_ID SPOTIFY_CLIENT_SECRET LASTFM_API_KEY LASTFM_SHARED_SECRET LASTFM_ALLOWED_USERNAME
                     LASTFM_SYNC_ALLOWED_USERNAMES MUSICBRAINZ_CONTACT]
    puts({ switches: switches.index_with { on.(x.public_send(_1)) },
           credentials_present: credentials.index_with { ENV[_1].present? } }.to_json)
  end

  desc "Proof projects only, on an empty database: a synthetic archive of USERS (default 3) accounts with plays from every provider"
  task seed_dataset: :environment do
    proof_guard.call
    count = Integer(ENV.fetch("USERS", "3"))
    storage_on_offline.call(:spotify_ingestion_enabled, :history_import_enabled, :navidrome_ingestion_enabled)
    ApplicationRecord.transaction do
      ApplicationRecord.connection.execute("SELECT pg_advisory_xact_lock(437921)")
      metadata = ApplicationRecord.connection_pool.internal_metadata
      if metadata[:runout_proof_seed]
        abort "REFUSED: the recorded seed has a different user count" unless metadata[:runout_proof_seed] == count.to_s
        next
      end
      abort "REFUSED: this database already holds accounts" if User.exists?

      now = Time.current.change(usec: 0)
      stamp = SecureRandom.hex(4)
      secret = -> { SecureRandom.hex(24) }
      count.times do |i|
        user = User.create!(display_name: "Proof #{stamp} #{i}", reporting_timezone: "UTC")
        identity = user.identities.create!(provider: Identity::LASTFM, uid: "proof-#{stamp}-#{i}", username: "proof-#{stamp}-#{i}",
                                           registered_at: now - 5.years, credentials: { "session_key" => secret.() })
        user.create_lastfm_connection!(identity: identity)
        spotify = ListeningSource.create!(user: user, provider: "spotify", external_account_id: "proof-#{stamp}-#{i}", display_name: "Proof",
                                          connected_at: now - 30.days,
                                          credentials: { "access_token" => secret.(), "refresh_token" => secret.(), "expires_at" => (now + 1.hour).to_i })
        navidrome, = Navidrome::Token.issue!(user, display_name: "Proof")
        lastfm = HistoryImport::LastfmEntries.source_for!(user.id)
        12.times do |n|
          at = now - (n + 1).days - i.hours
          Listening::Recorder.new(spotify).record!(event.(provider: "spotify", id: "#{stamp}-s-#{i}-#{n}", at: at, kind: "spotify_played_at",
                                                          track: "Proof Spotify #{i}-#{n}", stamp: stamp))
          Listening::Recorder.new(lastfm).record!(event.(provider: "lastfm", id: "#{(at - 3.hours).to_i}:#{stamp}-l-#{i}-#{n}:0", at: at - 3.hours,
                                                         kind: "lastfm_start", track: "Proof Last.fm #{i}-#{n}", stamp: stamp))
          Listening::Recorder.new(navidrome).record!(event.(provider: "navidrome", id: "#{(at - 6.hours).to_i}:#{stamp}-n-#{i}-#{n}", at: at - 6.hours,
                                                            kind: "navidrome_scrobble_time", track: "Proof Navidrome #{i}-#{n}", stamp: stamp))
        end
        # Two reports held for a person: one decided (a review decision), one still in the queue.
        2.times do |n|
          held_at = now - (2 + n).days - 9.hours
          held = ListeningStorage.writing_for("spotify") do
            ListeningObservation.create!(user: user, listening_source: spotify, provider: "spotify", source_event_id: "#{stamp}-held-#{i}-#{n}",
                                         reported_at: held_at, reported_at_raw: held_at.utc.iso8601(3), timestamp_kind: "spotify_played_at",
                                         name_variant: NameVariant.for!(artist_name: "Proof Artist #{stamp}", track_name: "Proof Held #{i}-#{n}", album_name: "Proof LP"),
                                         link_state: "pending_review", match_evidence: { "reason" => "proof" }, received_at: now, last_seen_at: now)
          end
          Listening::Review.separate!(held, by: user) if n.zero?
        end
        # One removed play.
        Scrobble.present.where(user: user).order(:played_at).first&.update_columns(removed_at: now - 1.day)
      end
      metadata[:runout_proof_seed] = count.to_s
    end
    puts({ users: User.count, plays: Scrobble.group(:source).count.sort.to_h, observations: ListeningObservation.count,
           sources: ListeningSource.group(:provider).count.sort.to_h, identities: Identity.count, decisions: ReviewDecision.count }.to_json)
  end

  desc "Proof instances only: synthetic post-freeze events for the first USERS (default 2) accounts. SINCE=<freeze time> picks the pre-freeze play each removes"
  task synthetic_events: :environment do
    proof_guard.call
    since = Time.iso8601(ENV.fetch("SINCE"))
    count = Integer(ENV.fetch("USERS", "2"))
    users = users_by_index.call.first(count)
    abort "REFUSED: needs #{count} accounts, found #{users.size}" if users.size < count

    storage_on_offline.call(:spotify_ingestion_enabled, :history_import_enabled)
    tally = ApplicationRecord.transaction do
      ApplicationRecord.connection.execute("SELECT pg_advisory_xact_lock(437921)")
      metadata = ApplicationRecord.connection_pool.internal_metadata
      attempt = "#{since.utc.iso8601}:#{count}"
      if metadata[:runout_proof_events]
        abort "REFUSED: events belong to a different freeze" unless metadata[:runout_proof_events] == attempt
        next []
      end

      now = Time.at(Integer(ENV.fetch("EVENTS_EPOCH", Time.current.to_i))).utc
      stamp = Digest::SHA256.hexdigest(attempt).first(8)
      created = users.each_with_index.map do |user, i|
        spotify = ListeningSource.spotify.where(user: user, state: "connected").order(:id).first ||
                  ListeningSource.create!(user: user, provider: "spotify", external_account_id: "proof-#{stamp}-#{i}", display_name: "Proof",
                                          connected_at: now)
        at = Time.at(Rational(((now - (10 + i).minutes).to_f * 1000).round, 1000)).utc
        play = Listening::Recorder.new(spotify).record!(
          event.(provider: "spotify", id: "proof-#{stamp}-#{(at.to_f * 1000).round}", at: at, kind: "spotify_played_at", track: "Proof Spotify #{i}", stamp: stamp)
        ).outcome
        at = now - (20 + i).minutes
        lastfm = Listening::Recorder.new(HistoryImport::LastfmEntries.source_for!(user.id)).record!(
          event.(provider: "lastfm", id: "#{at.to_i}:proof-#{stamp}-#{i}:0", at: at, kind: "lastfm_start", track: "Proof Last.fm #{i}", stamp: stamp)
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
      metadata[:runout_proof_events] = attempt
      created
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
