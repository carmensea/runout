module Listening
  # Every listening event this database recorded since a moment, for every user and every source, as a
  # portable file: the rollback from Voyager to Railway (docs/voyager-migration.md §7, R2). Read-only.
  # Holds no credentials and no tokens.
  #
  # "Recorded since" means written here at or after `since`: plays (scrobbles, any source, Last.fm
  # included) created since then, observations received or updated since then, their review decisions,
  # polls, gaps and the raw Navidrome submissions. A play is carried with its time, source, name variant
  # (exact strings and MBIDs) and removal; an observation with everything it was reported with and how
  # it was linked. Plays an observation attests that are older than `since` are referred to by their
  # identity, (user, played_at, seq) plus source and variant, which a pg_dump restore keeps.
  #
  # Users are carried with their UUID and their sign-in identities' (provider, uid), never credentials,
  # so the merge can match each user on the other side and refuse a mismatch (DeltaMerge).
  #
  # One JSON object per line. The last line counts the lines, hashes them, and carries a fingerprint of
  # the events (DeltaFingerprint) computed from this database.
  class DeltaExport
    FORMAT = "delta-1".freeze
    # Rows the rollback carries, or doesn't need (bookkeeping, sessions, the job queue).
    CARRIED = %w[scrobbles listening_observations name_variants listening_polls listening_gaps listen_submissions
                 listening_sources users identities].freeze
    NOT_NEEDED = %w[sessions sign_in_links ar_internal_metadata schema_migrations api_request_slots].freeze

    def initialize(since:)
      raise ArgumentError, "since must be a time" unless since.is_a?(Time) || since.is_a?(ActiveSupport::TimeWithZone)

      @since = since
    end

    def plays = Scrobble.where(created_at: @since..).includes(:name_variant).order(:played_at, :seq)

    def observations
      ListeningObservation.where(received_at: @since..).or(ListeningObservation.where(updated_at: @since..))
                          .includes(:name_variant, :listening_source, scrobble: :name_variant).order(:received_at, :id)
    end

    def decisions
      ReviewDecision.where(subject_type: "ListeningObservation", created_at: @since..).order(:created_at, :id)
    end

    def write(io)
      digest = Digest::SHA256.new
      lines = 0
      emit = lambda do |record|
        line = record.to_json
        digest << line
        lines += 1
        io.puts line
      end

      plays_list = plays.to_a
      observation_list = observations.to_a
      decision_list = decisions.to_a
      subjects = ListeningObservation.where(id: decision_list.map(&:subject_id)).includes(:listening_source).index_by(&:id)
      polls = ListeningPoll.where(created_at: @since..).includes(:listening_source).order(:started_at)
      gaps = ListeningGap.where(created_at: @since..).includes(:listening_source, :listening_poll).order(:gap_from)
      submissions = ListenSubmission.where(received_at: @since..).or(ListenSubmission.where(updated_at: @since..))
                                    .includes(:listening_source).order(:received_at, :id)
      user_ids = (plays_list.map(&:user_id) + observation_list.map(&:user_id) + decision_list.map(&:user_id) +
                  polls.map(&:user_id) + gaps.map(&:user_id) + submissions.map(&:user_id) + User.where(created_at: @since..).pluck(:id)).uniq
      source_ids = (observation_list.map(&:listening_source_id) + polls.map(&:listening_source_id) + gaps.map(&:listening_source_id) +
                    submissions.map(&:listening_source_id) + subjects.values.map(&:listening_source_id)).uniq
      sources = ListeningSource.where(id: source_ids).order(:id).to_a
      providers = (plays_list.map(&:source) + sources.map(&:provider)).uniq.sort

      emit.call(type: "header", format: FORMAT, since: DeltaFingerprint.time(@since), exported_at: DeltaFingerprint.time(Time.current),
                database: ApplicationRecord.connection.current_database, database_identity: DeltaFingerprint.database_identity,
                providers: providers, uncarried: uncarried)
      User.where(id: user_ids).includes(:identities).order(:created_at, :id).each { |u| emit.call(user(u)) }
      sources.each { |s| emit.call(source(s)) }
      plays_list.each { |p| emit.call(type: "play", **DeltaFingerprint.play_identity(p), removed_at: DeltaFingerprint.time(p.removed_at), seq: p.seq, created_at: DeltaFingerprint.time(p.created_at), variant: variant(p.name_variant)) }
      observation_list.each { |o| emit.call(observation(o)) }
      decision_list.each do |d|
        subject = subjects.fetch(d.subject_id)
        emit.call(type: "decision", subject: DeltaFingerprint.observation_key(subject), action: d.action, source: d.source,
                  decided_by_id: d.decided_by_id, details: d.details, created_at: DeltaFingerprint.time(d.created_at))
      end
      polls.each { |p| emit.call(type: "poll", source: source_key(p.listening_source), row: p.attributes.except("id", "listening_source_id")) }
      gaps.each do |g|
        emit.call(type: "gap", source: source_key(g.listening_source), poll_started_at: DeltaFingerprint.time(g.listening_poll&.started_at),
                  row: g.attributes.except("id", "listening_source_id", "listening_poll_id"))
      end
      submissions.each { |s| emit.call(type: "submission", source: source_key(s.listening_source), row: s.attributes.except("id", "listening_source_id")) }

      fingerprint = DeltaFingerprint.from_database(plays: plays_list, observations: observation_list, decisions: decision_list.map { |d| [ subjects.fetch(d.subject_id), d ] })
      io.puts({ type: "end", lines: lines, sha256: digest.hexdigest, counts: fingerprint[:counts], fingerprint: fingerprint[:sha256] }.to_json)
      fingerprint
    end

    # Rows written since `since` in tables this file doesn't carry, by table: listed, never silently dropped.
    def uncarried
      connection = ApplicationRecord.connection
      tables = connection.select_values(<<~SQL)
        select table_name from information_schema.columns
         where table_schema = 'public' and column_name = 'created_at' order by 1
      SQL
      (tables - CARRIED - NOT_NEEDED).filter_map do |table|
        count = connection.select_value("select count(*) from #{connection.quote_table_name(table)} where created_at >= #{connection.quote(@since)}").to_i
        count = ReviewDecision.where(created_at: @since..).where.not(subject_type: "ListeningObservation").count if table == "review_decisions"
        [ table, count ] if count.positive?
      end.to_h
    end

    private

    def user(u)
      { type: "user", id: u.id, display_name: u.display_name, reporting_timezone: u.reporting_timezone, created_at: DeltaFingerprint.time(u.created_at),
        identities: u.identities.sort_by(&:id).map { |i| { provider: i.provider, uid: i.uid, username: i.username, profile_url: i.profile_url,
                                                         registered_at: DeltaFingerprint.time(i.registered_at), created_at: DeltaFingerprint.time(i.created_at) } } }
    end

    def source(s)
      { type: "source", provider: s.provider, account: s.external_account_id, user_id: s.user_id, display_name: s.display_name, state: s.state,
        connected_at: DeltaFingerprint.time(s.connected_at), covered_from: DeltaFingerprint.time(s.covered_from),
        high_water_at: DeltaFingerprint.time(s.high_water_at), last_new_play_at: DeltaFingerprint.time(s.last_new_play_at) }
    end

    def source_key(s) = { provider: s.provider, account: s.external_account_id }

    def variant(v) = NameVariant::IDENTITY_FIELDS.index_with { |field| v.public_send(field) }

    def observation(o)
      { type: "observation", **DeltaFingerprint.observation_key(o), user_id: o.user_id, reported_at_raw: o.reported_at_raw,
        reported_at: DeltaFingerprint.time(o.reported_at), timestamp_kind: o.timestamp_kind, duration_ms: o.duration_ms, variant: variant(o.name_variant),
        provider_track_id: o.provider_track_id, provider_album_id: o.provider_album_id, provider_artist_ids: o.provider_artist_ids,
        isrc: o.isrc, context: o.context, link_state: o.link_state, linked_by: o.linked_by, match_evidence: o.match_evidence,
        received_at: DeltaFingerprint.time(o.received_at), last_seen_at: DeltaFingerprint.time(o.last_seen_at), times_seen: o.times_seen,
        later_values: o.later_values, created_at: DeltaFingerprint.time(o.created_at), updated_at: DeltaFingerprint.time(o.updated_at),
        play: o.scrobble && DeltaFingerprint.play_identity(o.scrobble).merge(seq: o.scrobble.seq) }
    end
  end
end
