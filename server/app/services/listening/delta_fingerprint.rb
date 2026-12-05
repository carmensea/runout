module Listening
  # Fingerprints of listening events that two databases compute independently and compare
  # (docs/voyager-migration.md §7, R2). Each record a DeltaExport carries gets a digest of its canonical
  # line, computed from the exporting database; after a merge, DeltaMerge computes the same line from
  # the receiving database's row for that record and compares, record by record. The file's aggregate
  # is the hash of all record digests.
  #
  # A line holds what the event is and how it is attributed: user, source, time, slot, name variant,
  # removal; a report's timestamps, provider IDs, context, evidence, link state, later values and the
  # play it attests; a decision's actor, source and details; a poll's state, a gap's state and poll, and a
  # raw submission's state and retry state.
  # Database IDs are left out (they differ between databases), and so are a report's seen count and
  # receipt time, which the receiving side may legitimately have moved on by recording the same report
  # itself. Users are named by their sign-in identities (provider and uid), or their UUID when they have
  # none; per-user sources (Last.fm, Navidrome) by their provider and user.
  module DeltaFingerprint
    # Sources whose account ID is derived from the user's UUID: matched by user, not by account.
    PER_USER_SOURCES = { "lastfm" => ->(user_id) { user_id.to_s }, "navidrome" => ->(user_id) { "navidrome:#{user_id}" } }.freeze

    module_function

    def time(value) = value&.utc&.iso8601(6)
    def hex(variant) = variant.variant_hash.unpack1("H*")
    def digest(line) = Digest::SHA256.hexdigest(line)

    # Stable JSON: keys sorted at every level.
    def canonical(value)
      case value
      when Hash
        hash = value.transform_keys(&:to_s)
        "{#{hash.keys.sort.map { |k| "#{k.to_json}:#{canonical(hash[k])}" }.join(",")}}"
      when Array then "[#{value.map { canonical(_1) }.join(",")}]"
      else value.to_json
      end
    end

    def play_identity(play)
      { user_id: play.user_id, source: play.source, played_at: time(play.played_at), seq: play.seq, variant_hash: hex(play.name_variant) }
    end

    def source_key(source) = { provider: source.provider, account: source.external_account_id }

    def observation_key(observation) = source_key(observation.listening_source).merge(source_event_id: observation.source_event_id)

    # The server's system identifier, so a merge can refuse the database the file came from. Nil where
    # the role may not read it.
    def database_identity
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.select_value("select system_identifier::text from pg_control_system()")
      end
    rescue ActiveRecord::StatementInvalid
      nil
    end

    # users: { uuid => key } for every user a line mentions (Users.keys). Each line is a canonical JSON
    # array, so no field's content can be mistaken for a separator.
    class Lines
      def initialize(users) = @users = users

      def user(id) = id && @users.fetch(id) { "id:#{id}" }

      def source(s)
        account = PER_USER_SOURCES.key?(s.provider) ? user(s.user_id) : s.external_account_id
        [ s.provider, account ]
      end

      def play(p)
        line("play", user(p.user_id), p.source, t(p.played_at), p.seq, DeltaFingerprint.hex(p.name_variant), t(p.removed_at))
      end

      def observation(o)
        attested = o.scrobble && [ o.scrobble.source, t(o.scrobble.played_at), o.scrobble.seq, DeltaFingerprint.hex(o.scrobble.name_variant) ]
        line("observation", source(o.listening_source), o.source_event_id, user(o.user_id), o.reported_at_raw, t(o.reported_at), o.timestamp_kind,
             o.duration_ms, DeltaFingerprint.hex(o.name_variant), o.link_state, o.linked_by, attested, o.provider_track_id, o.provider_album_id,
             o.provider_artist_ids, o.isrc, o.context, o.match_evidence, o.later_values)
      end

      def decision(observation, d)
        line("decision", source(observation.listening_source), observation.source_event_id, d.action, d.source, user(d.decided_by_id), d.details, t(d.created_at))
      end

      def poll(p)
        line("poll", source(p.listening_source), t(p.started_at), t(p.finished_at), p.trigger, p.outcome, p.items, p.pages, p.recorded, t(p.newest_reported_at))
      end

      def gap(g)
        line("gap", source(g.listening_source), t(g.gap_from), t(g.gap_to), t(g.detected_at), t(g.resolved_at), g.resolution, t(g.listening_poll&.started_at))
      end

      def submission(s)
        line("submission", source(s.listening_source), t(s.received_at), DeltaFingerprint.digest(s.body), s.state, s.listens_count, s.attempts,
             t(s.next_attempt_at), s.last_error, t(s.processed_at), s.recorded)
      end

      private

      def t(value) = DeltaFingerprint.time(value)
      def line(*fields) = DeltaFingerprint.canonical(fields)
    end

    # { uuid => "lastfm:alice" } (sign-in identities), or "id:<uuid>" for a user without one.
    def user_keys(ids)
      ids = ids.compact.uniq
      identities = Identity.where(user_id: ids).order(:provider, :uid).group_by(&:user_id)
      ids.index_with { |id| identities[id]&.map { |i| "#{i.provider}:#{i.uid}" }&.join(",").presence || "id:#{id}" }
    end

    def aggregate(digests_by_type)
      lines = digests_by_type.flat_map { |type, digests| digests.map { "#{type}:#{_1}" } }
      { sha256: digest(lines.sort.join("\n")), counts: digests_by_type.transform_values(&:size).transform_keys(&:to_s).sort.to_h }
    end
  end
end
