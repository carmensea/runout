module Listening
  # Every listening event this database recorded or changed since a moment, for every user and every
  # source, as a portable file: the rollback from Voyager to Railway (docs/voyager-migration.md §7, R2).
  # Read-only. Holds no credentials and no tokens.
  #
  # Carried, each with the digest of its fingerprint line (DeltaFingerprint), computed here:
  # - plays (scrobbles, any source, Last.fm included) created since then, or removed since then;
  # - observations (reports, every provider: Spotify, Navidrome, ListenBrainz, Last.fm) received or
  #   changed since then (a review decided, later values, seen again), with the play they attest by its
  #   identity (user, time, slot, source, variant), which a pg_dump restore keeps for older plays;
  # - review decisions on observations made since then, with their actor;
  # - polls started, gaps detected or resolved, and raw Navidrome submissions received or changed since then;
  # - the users all of these mention, with their sign-in identities (provider and uid, never
  #   credentials), and the sources.
  # Rows written since then in other tables are counted in the header (`uncarried`), never dropped silently.
  #
  # One JSON object per line. The last line counts the lines, hashes them, and carries the aggregate
  # fingerprint and counts by type.
  class DeltaExport
    FORMAT = "delta-2".freeze
    CARRIED = %w[scrobbles listening_observations name_variants listening_polls listening_gaps listen_submissions
                 listening_sources users identities].freeze
    NOT_NEEDED = %w[sessions sign_in_links ar_internal_metadata schema_migrations api_request_slots].freeze

    def initialize(since:)
      raise ArgumentError, "since must be a time" unless since.is_a?(Time) || since.is_a?(ActiveSupport::TimeWithZone)

      @since = since
    end

    def plays = Scrobble.where(created_at: @since..).or(Scrobble.where(removed_at: @since..)).includes(:name_variant).order(:played_at, :seq)

    def observations
      ListeningObservation.where(received_at: @since..).or(ListeningObservation.where(updated_at: @since..))
                          .includes(:name_variant, :listening_source, scrobble: :name_variant).order(:received_at, :id)
    end

    def decisions = ReviewDecision.where(subject_type: "ListeningObservation", created_at: @since..).order(:created_at, :id)
    def polls = ListeningPoll.where(created_at: @since..).includes(:listening_source).order(:started_at, :id)
    def gaps = ListeningGap.where(created_at: @since..).or(ListeningGap.where(updated_at: @since..)).includes(:listening_source, :listening_poll).order(:gap_from, :id)

    def submissions
      ListenSubmission.where(received_at: @since..).or(ListenSubmission.where(updated_at: @since..)).includes(:listening_source).order(:received_at, :id)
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

      play_list, observation_list, decision_list = plays.to_a, observations.to_a, decisions.to_a
      poll_list, gap_list, submission_list = polls.to_a, gaps.to_a, submissions.to_a
      subjects = ListeningObservation.where(id: decision_list.map(&:subject_id)).includes(:listening_source).index_by(&:id)
      sources = ListeningSource.where(id: (observation_list + poll_list + gap_list + submission_list + subjects.values).map(&:listening_source_id).uniq).order(:id).to_a
      user_ids = (play_list + observation_list + decision_list + sources).map(&:user_id) + decision_list.map(&:decided_by_id) +
                 User.where(created_at: @since..).pluck(:id)
      users = DeltaFingerprint.user_keys(user_ids)
      fp = DeltaFingerprint::Lines.new(users)
      providers = (play_list.map(&:source) + sources.map(&:provider)).uniq.sort
      digests = Hash.new { |h, k| h[k] = [] }
      sign = ->(type, line) { DeltaFingerprint.digest(line).tap { digests[type] << _1 } }

      emit.call(type: "header", format: FORMAT, since: DeltaFingerprint.time(@since), exported_at: DeltaFingerprint.time(Time.current),
                database: ApplicationRecord.connection.current_database, database_identity: DeltaFingerprint.database_identity,
                providers: providers, uncarried: uncarried)
      User.where(id: users.keys).includes(:identities).order(:created_at, :id).each { |u| emit.call(user(u)) }
      sources.each { |s| emit.call(source(s)) }
      play_list.each do |p|
        emit.call(type: "play", **DeltaFingerprint.play_identity(p), removed_at: DeltaFingerprint.time(p.removed_at),
                  created_at: DeltaFingerprint.time(p.created_at), variant: variant(p.name_variant), fp: sign.("play", fp.play(p)))
      end
      observation_list.each { |o| emit.call(observation(o).merge(fp: sign.("observation", fp.observation(o)))) }
      decision_list.each do |d|
        subject = subjects.fetch(d.subject_id)
        emit.call(type: "decision", subject: DeltaFingerprint.observation_key(subject), action: d.action, source: d.source,
                  decided_by_id: d.decided_by_id, details: d.details, created_at: DeltaFingerprint.time(d.created_at), fp: sign.("decision", fp.decision(subject, d)))
      end
      poll_list.each do |p|
        emit.call(type: "poll", source: DeltaFingerprint.source_key(p.listening_source), row: row(p, "id", "listening_source_id"), fp: sign.("poll", fp.poll(p)))
      end
      gap_list.each do |g|
        emit.call(type: "gap", source: DeltaFingerprint.source_key(g.listening_source), poll_started_at: DeltaFingerprint.time(g.listening_poll&.started_at),
                  row: row(g, "id", "listening_source_id", "listening_poll_id"), fp: sign.("gap", fp.gap(g)))
      end
      submission_list.each do |s|
        emit.call(type: "submission", source: DeltaFingerprint.source_key(s.listening_source), row: row(s, "id", "listening_source_id"),
                  fp: sign.("submission", fp.submission(s)))
      end

      result = DeltaFingerprint.aggregate(%w[play observation decision poll gap submission].index_with { digests[_1] })
      io.puts({ type: "end", lines: lines, sha256: digest.hexdigest, counts: result[:counts], fingerprint: result[:sha256] }.to_json)
      result
    end

    # Rows written since `since` in tables this file doesn't carry, by table: listed, never silently dropped.
    def uncarried
      connection = ApplicationRecord.connection
      tables = connection.select_values(<<~SQL)
        select table_name from information_schema.columns
         where table_schema = 'public' and column_name = 'created_at' order by 1
      SQL
      (tables - CARRIED - NOT_NEEDED).filter_map do |table|
        count = if table == "review_decisions"
          ReviewDecision.where(created_at: @since..).where.not(subject_type: "ListeningObservation").count
        else
          connection.select_value("select count(*) from #{connection.quote_table_name(table)} where created_at >= #{connection.quote(@since)}").to_i
        end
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
      { type: "source", **DeltaFingerprint.source_key(s), user_id: s.user_id, display_name: s.display_name, state: s.state,
        connected_at: DeltaFingerprint.time(s.connected_at), covered_from: DeltaFingerprint.time(s.covered_from),
        high_water_at: DeltaFingerprint.time(s.high_water_at), last_new_play_at: DeltaFingerprint.time(s.last_new_play_at) }
    end

    # A row's columns, times at full precision (JSON's default keeps milliseconds only).
    def row(record, *except)
      record.attributes.except(*except).transform_values { |v| v.respond_to?(:utc) ? DeltaFingerprint.time(v) : v }
    end

    def variant(v) =NameVariant::IDENTITY_FIELDS.index_with { |field| v.public_send(field) }

    def observation(o)
      { type: "observation", **DeltaFingerprint.observation_key(o), user_id: o.user_id, reported_at_raw: o.reported_at_raw,
        reported_at: DeltaFingerprint.time(o.reported_at), timestamp_kind: o.timestamp_kind, duration_ms: o.duration_ms, variant: variant(o.name_variant),
        provider_track_id: o.provider_track_id, provider_album_id: o.provider_album_id, provider_artist_ids: o.provider_artist_ids,
        isrc: o.isrc, context: o.context, link_state: o.link_state, linked_by: o.linked_by, match_evidence: o.match_evidence,
        received_at: DeltaFingerprint.time(o.received_at), last_seen_at: DeltaFingerprint.time(o.last_seen_at), times_seen: o.times_seen,
        later_values: o.later_values, created_at: DeltaFingerprint.time(o.created_at), updated_at: DeltaFingerprint.time(o.updated_at),
        play: o.scrobble && DeltaFingerprint.play_identity(o.scrobble) }
    end
  end
end
