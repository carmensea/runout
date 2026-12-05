module Listening
  # Fingerprints of listening events that two databases compute independently and compare
  # (docs/voyager-migration.md §7, R2). Each record a DeltaExport carries gets a digest of its canonical
  # line, computed from the exporting database; after a merge, DeltaMerge computes the same line from
  # the receiving database's row for that record and compares, record by record. The file's aggregate
  # is the hash of all record digests.
  #
  # A line holds what the event is and how it is attributed: user, source, time, slot, name variant,
  # removal; a report's timestamps, provider IDs, context, evidence, link state, later values and the
  # play it attests; a decision's actor, source and details; a poll's, gap's or raw submission's state.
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

    # users: { uuid => key } for every user a line mentions (Users.keys).
    class Lines
      def initialize(users) = @users = users

      def user(id) = id && @users.fetch(id) { "id:#{id}" }

      def source(s)
        account = PER_USER_SOURCES.key?(s.provider) ? user(s.user_id) : s.external_account_id
        "#{s.provider}:#{account}"
      end

      def play(p)
        [ "play", user(p.user_id), p.source, DeltaFingerprint.time(p.played_at), p.seq, DeltaFingerprint.hex(p.name_variant), DeltaFingerprint.time(p.removed_at) ].join("|")
      end

      def observation(o)
        attested = o.scrobble && [ o.scrobble.source, DeltaFingerprint.time(o.scrobble.played_at), o.scrobble.seq, DeltaFingerprint.hex(o.scrobble.name_variant) ].join("/")
        [ "observation", source(o.listening_source), o.source_event_id, user(o.user_id), o.reported_at_raw, o.timestamp_kind, o.duration_ms,
          DeltaFingerprint.hex(o.name_variant), o.link_state, o.linked_by, attested, o.provider_track_id, o.provider_album_id,
          DeltaFingerprint.canonical(o.provider_artist_ids), o.isrc, DeltaFingerprint.canonical(o.context),
          DeltaFingerprint.canonical(o.match_evidence), DeltaFingerprint.canonical(o.later_values) ].join("|")
      end

      def decision(observation, d)
        [ "decision", source(observation.listening_source), observation.source_event_id, d.action, d.source, user(d.decided_by_id),
          DeltaFingerprint.canonical(d.details), DeltaFingerprint.time(d.created_at) ].join("|")
      end

      def poll(p)
        [ "poll", source(p.listening_source), DeltaFingerprint.time(p.started_at), DeltaFingerprint.time(p.finished_at), p.trigger, p.outcome,
          p.items, p.pages, DeltaFingerprint.canonical(p.recorded), DeltaFingerprint.time(p.newest_reported_at) ].join("|")
      end

      def gap(g)
        [ "gap", source(g.listening_source), DeltaFingerprint.time(g.gap_from), DeltaFingerprint.time(g.gap_to), DeltaFingerprint.time(g.detected_at),
          DeltaFingerprint.time(g.resolved_at), g.resolution ].join("|")
      end

      def submission(s)
        [ "submission", source(s.listening_source), DeltaFingerprint.time(s.received_at), DeltaFingerprint.digest(s.body), s.state, s.listens_count,
          DeltaFingerprint.canonical(s.recorded) ].join("|")
      end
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
