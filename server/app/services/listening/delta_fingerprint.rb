module Listening
  # A fingerprint of listening events that two databases can compute independently and compare
  # (docs/voyager-migration.md §7, R2). DeltaExport computes it from the exporting database; after a
  # merge, DeltaMerge computes it again from the receiving database, for the same events found there by
  # their identity. Equal fingerprints mean every carried play and observation is present once, with
  # the same user, source, time, name variant, removal, link state and attribution.
  #
  # Database IDs are left out, because they differ between databases. So are a play's slot (`seq`), an
  # observation's seen count and when it was received: the receiving side may have recorded the same
  # report itself (Railway's poller, after a rollback). The merge keeps them as they were for what it adds. Users are
  # named by their sign-in identities (provider and uid), or their UUID when they have none.
  module DeltaFingerprint
    module_function

    def time(value) = value&.utc&.iso8601(6)

    def play_identity(play)
      { user_id: play.user_id, source: play.source, played_at: time(play.played_at), variant_hash: play.name_variant.variant_hash.unpack1("H*") }
    end

    def observation_key(observation)
      { provider: observation.listening_source.provider, account: observation.listening_source.external_account_id,
        source_event_id: observation.source_event_id }
    end

    # The server's system identifier, so a merge can refuse the database the file came from. Nil where
    # the role may not read it.
    def database_identity
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.select_value("select system_identifier::text from pg_control_system()")
      end
    rescue ActiveRecord::StatementInvalid
      nil
    end

    # plays: Scrobbles; observations: ListeningObservations; decisions: [observation, ReviewDecision] pairs.
    def from_database(plays:, observations:, decisions:)
      users = user_keys((plays.map(&:user_id) + observations.map(&:user_id)).uniq)
      lines = plays.map { |p| play_line(p, users) }
      lines += observations.map { |o| observation_line(o, users) }
      lines += decisions.map { |o, d| [ "decision", *observation_key(o).values, d.action, time(d.created_at) ].join("|") }
      { sha256: Digest::SHA256.hexdigest(lines.sort.join("\n")),
        counts: { "plays" => plays.size, "observations" => observations.size, "decisions" => decisions.size } }
    end

    def user_keys(ids)
      identities = Identity.where(user_id: ids).order(:provider, :uid).group_by(&:user_id)
      ids.index_with { |id| identities[id]&.map { |i| "#{i.provider}:#{i.uid}" }&.join(",").presence || "id:#{id}" }
    end

    def play_line(play, users)
      [ "play", users.fetch(play.user_id), play.source, time(play.played_at), play.name_variant.variant_hash.unpack1("H*"), time(play.removed_at) ].join("|")
    end

    def observation_line(o, users)
      play = o.scrobble && [ o.scrobble.source, time(o.scrobble.played_at), o.scrobble.name_variant.variant_hash.unpack1("H*") ].join("/")
      [ "observation", *observation_key(o).values, users.fetch(o.user_id), o.reported_at_raw, o.timestamp_kind, o.duration_ms,
        o.name_variant.variant_hash.unpack1("H*"), o.link_state, o.linked_by, play ].join("|")
    end
  end
end
