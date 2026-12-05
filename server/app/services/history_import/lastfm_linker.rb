module HistoryImport
  # The reverse rule (docs/spotify-plan.md §5): a Last.fm play that a window commit would add is first
  # compared with the plays other sources already recorded (Spotify, Navidrome, ListenBrainz), by the
  # same rules a Spotify report of a Last.fm play meets (Listening::CrossSource, provider `lastfm`,
  # `lastfm_start`: Last.fm's stamp is the start of the play, to the second):
  #
  # - the same play: not inserted. Kept as a Last.fm observation linked to that play (`linked`, by
  #   `rule`), which keeps its own source, slot, name variant and catalogue links;
  # - ambiguous: kept as a Last.fm observation held for a person (`pending_review`), counted as no
  #   play until decided (Listening::Review);
  # - otherwise: inserted as a Last.fm play, exactly as before.
  #
  # Runs inside WindowCommitter's transaction, under the per-user history lock, oldest play first, so
  # each decision sees the earlier ones (a play is attested at most once by Last.fm). A window with no
  # other source's plays nearby skips the comparison: history from before Spotify is untouched.
  #
  # Each Last.fm observation's event id is its second, the staged variant hash and the occurrence of
  # those exact strings in that second, unique per source: a later check of the same window pairs the
  # staged row with that observation (LastfmEntries) and writes nothing.
  class LastfmLinker
    # How far around the window other sources' plays can be candidates (CrossSource looks up to an
    # hour and its slack after a Last.fm start).
    LOOKAROUND = 2.hours
    RULE = "lastfm_sync_v1".freeze

    attr_reader :tally

    def initialize(user_id:, range:, fetch:, now:)
      @user_id = user_id
      @range = range
      @fetch = fetch
      @now = now
      @tally = Hash.new(0)
    end

    # Decides one staged row. Returns :create when it is a new Last.fm play (the caller inserts it);
    # otherwise records the observation and returns :linked or :pending_review.
    # `changed_from`: Last.fm observations of the same second that the snapshot no longer reports as they
    # were (a report edited on Last.fm): the row is held for a person, never linked or added.
    def place!(row, variant_id, changed_from: [])
      return created unless changed_from.any? || others_nearby?

      variant = NameVariant.find(variant_id)
      decision = if changed_from.any? then changed_report(changed_from)
      else Listening::CrossSource.new(user_id: @user_id, provider: LastfmEntries::PROVIDER).decide(self.class.event_for(row), variant)
      end
      return created if decision.action == :create

      observe!(row, variant, decision)
    end

    def self.event_id(row) = "#{row.played_at.to_i}:#{row.variant_hash.unpack1('H*')}:#{row.occurrence}"

    # A staged row as a provider report (Listening::Event). Also used by the dry run.
    def self.event_for(row, event_id: event_id(row))
      Listening::Event.new(provider: LastfmEntries::PROVIDER, source_event_id: event_id, reported_at: row.played_at.utc,
                           reported_at_raw: row.played_at.to_i.to_s, timestamp_kind: "lastfm_start", duration_ms: nil,
                           artist_name: row.artist_name, track_name: row.track_name, album_name: row.album_name.to_s,
                           provider_track_id: nil, provider_album_id: nil, provider_artist_ids: [], isrc: nil, context: nil)
    end

    private

    def created
      @tally[:added] += 1
      :create
    end

    def others_nearby?
      return @others_nearby unless @others_nearby.nil?

      @others_nearby = Scrobble.where(user_id: @user_id).where.not(source: LastfmEntries::PROVIDER)
                               .where(played_at: (@range.begin - LOOKAROUND)...(@range.end + LOOKAROUND)).exists?
    end

    # Held with every earlier report of that second that attests a play as a candidate; a person
    # confirms which one it is (Listening::Review.duplicate!) or keeps it separate. Earlier reports
    # still waiting for review attest no play, so they are not offered: those are decided on their own.
    def changed_report(observed)
      candidates = observed.select(&:scrobble_id).map do |o|
        { scrobble_id: o.scrobble_id, source: LastfmEntries::PROVIDER, observation_id: o.observation_id,
          reported_at: o.played_at.utc.iso8601(3), identity: "possible_retry" }
      end
      evidence = { rule: RULE, reason: "changed_lastfm_report", candidates: candidates }
      evidence[:earlier] = candidates.first if candidates.size == 1
      Listening::CrossSource::Decision.new(action: :review, scrobble_id: nil, evidence: evidence)
    end

    def observe!(row, variant, decision)
      linked = decision.action == :link
      scrobble = Scrobble.find(decision.scrobble_id) if linked
      ListeningObservation.create!(
        user_id: @user_id, listening_source: source, provider: LastfmEntries::PROVIDER, source_event_id: self.class.event_id(row),
        reported_at: row.played_at, reported_at_raw: row.played_at.to_i.to_s, timestamp_kind: "lastfm_start", duration_ms: nil,
        name_variant: variant, provider_artist_ids: [], scrobble: scrobble, link_state: linked ? "linked" : "pending_review",
        linked_by: linked ? "rule" : nil, match_evidence: decision.evidence.merge(fetch_id: @fetch.id), received_at: @now, last_seen_at: @now
      )
      if linked
        @tally[:"linked_#{scrobble.source}"] += 1
        :linked
      else
        @tally[:held] += 1
        :pending_review
      end
    end

    def source = @source ||= LastfmEntries.source_for!(@user_id)
  end
end
