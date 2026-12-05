module Listening
  # A person's decision on an observation Listening::CrossSource couldn't decide (docs/spotify-plan.md
  # §5): it is the same play as one of the candidates, or a separate play. Audited in
  # review_decisions; nothing is decided automatically.
  module Review
    class Invalid < StandardError; end

    module_function

    def link!(observation, scrobble_id, by:)
      return duplicate!(observation, scrobble_id, by: by) if possible_retry?(observation)

      decide(observation, by) do |o|
        ids = Array(o.match_evidence["candidates"]).map { |c| c["scrobble_id"] }
        raise Invalid, "not one of the candidates" unless ids.include?(scrobble_id)

        scrobble = Scrobble.present.find_by(id: scrobble_id, user_id: o.user_id) or raise Invalid, "that play is gone"
        raise Invalid, "already attested by another #{o.provider} report" if ListeningObservation.exists?(scrobble_id: scrobble.id, provider: o.provider)

        o.update!(scrobble: scrobble, link_state: "linked", linked_by: "person")
        :linked
      end
    end

    # A report held as a possible retry (Listening::Recorder) is the earlier report's play, sent again
    # with new tags: it becomes `duplicate`, attests nothing, and the earlier report counts one more
    # sighting. The play is the earlier one, unchanged.
    # With several candidates (a changed Last.fm report), the earlier report is the chosen candidate's.
    def duplicate!(observation, scrobble_id, by:, source: "person", **details)
      chosen = Array(observation.match_evidence["candidates"]).find { |c| c["scrobble_id"] == scrobble_id && c["observation_id"] }
      earlier_id = chosen&.dig("observation_id") || observation.match_evidence.dig("earlier", "observation_id")
      decide(observation, by, source: source, earlier_observation_id: earlier_id, **details) do |o|
        raise Invalid, "not a possible retry" unless possible_retry?(o)
        raise Invalid, "not one of the candidates" unless Array(o.match_evidence["candidates"]).any? { |c| c["scrobble_id"] == scrobble_id }

        earlier = ListeningObservation.find_by(id: earlier_id, user_id: o.user_id) or raise Invalid, "the earlier report is gone"
        earlier.update!(times_seen: earlier.times_seen + 1, last_seen_at: Time.current)
        o.update!(link_state: "duplicate", linked_by: "person")
        :duplicate
      end
    end

    # Also a Last.fm report that changed after it was linked (HistoryImport::LastfmLinker): the same
    # report, edited on Last.fm.
    RETRY_REASONS = %w[possible_retagged_retry changed_lastfm_report].freeze

    def possible_retry?(observation) = RETRY_REASONS.include?(observation.match_evidence["reason"])

    # A held Last.fm report that Last.fm no longer lists (HistoryImport::LastfmEntries::MISSING) can't
    # become a play of its own: it would count a play Last.fm doesn't have. It stays held (counted
    # nowhere) until Last.fm lists it again; linking it to a candidate is still possible.
    def separate!(observation, by:, at: nil, **details)
      decide(observation, by, at: at, **details) do |o|
        if o.provider == "lastfm" && o.later_values.to_h.key?(HistoryImport::LastfmEntries::MISSING)
          raise Invalid, "Last.fm no longer lists this play; it stays held until Last.fm lists it again"
        end

        played_at = Time.at(o.reported_at.to_i).utc
        taken = Scrobble.where(user_id: o.user_id, played_at: played_at).maximum(:seq)
        scrobble = Scrobble.create!(user_id: o.user_id, played_at: played_at, seq: taken ? taken + 1 : 0, name_variant_id: o.name_variant_id,
                                    source: o.provider)
        o.update!(scrobble: scrobble, link_state: "created", linked_by: "person")
        :kept_separate
      end
    end

    def decide(observation, by, at: nil, source: "person", **details)
      ListeningStorage.writing_for(observation.provider) do
        ApplicationRecord.transaction do
          ApplicationRecord.connection.execute(ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(hashtext(?))", format(Recorder::LOCK, observation.user_id) ]))
          o = ListeningObservation.lock.find(observation.id)
          raise Invalid, "already decided" unless o.link_state == "pending_review"

          action = yield(o)
          ReviewDecision.record!(o, action, source: source, by: by, at: at, **details, scrobble_id: o.scrobble_id)
          action
        end
      end
    end
  end
end
