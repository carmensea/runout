module HistoryImport
  # The reverse matching rule (docs/spotify-plan.md §5): a Last.fm play about to be stored that is a
  # play another source already recorded (Spotify scrobbling to Last.fm, say) is not inserted again.
  # Listening::CrossSource decides, as it does for Spotify reports:
  # - a new play: inserted as a Last.fm scrobble, as before;
  # - the same play: a Last.fm observation `linked` to it; the play is counted once;
  # - unsure: a Last.fm observation `pending_review`, nothing counted until a person decides
  #   (Listening::Review).
  #
  # Those observations stand for the Last.fm play from then on: later checks of the month pair
  # fetched plays with them before inserting anything (Reconciler), and the month's present count
  # includes them, so it still equals Last.fm's own count. They are never proposed for removal:
  # retracting a Last.fm observation (docs/long-term-architecture.md §6.5) is not built yet.
  #
  # Runs inside the window commit's transaction, under the per-user history lock.
  class LastfmLinks
    STANDING = %w[linked pending_review].freeze

    def self.standing(user_id) = ListeningObservation.where(user_id: user_id, provider: "lastfm", link_state: STANDING)

    # Last.fm plays held as observations in the range, by second.
    def self.attested(user_id, range)
      standing(user_id).where(reported_at: range).includes(:name_variant).group_by { |o| o.reported_at.to_i }
    end

    # Whether any other source has plays in the range: if not, nothing can match and nothing is decided.
    def self.others?(user_id, range)
      Scrobble.where(user_id: user_id).where.not(source: "lastfm").played_between(range.begin, range.end).exists?
    end

    # Plays Last.fm reports in the range that Runout holds: its present scrobbles and the observations.
    def self.present_count(user_id, from, to)
      Scrobble.from_lastfm.present.where(user_id: user_id).played_between(from, to).count +
        standing(user_id).where(reported_at: from...to).count
    end

    def initialize(user_id:, now:)
      @user_id = user_id
      @now = now
    end

    # :create, :linked or :pending_review. Anything but :create has stored an observation.
    def decide!(row, variant_id)
      variant = NameVariant.find(variant_id)
      Catalogue::Matcher.new.match!(variant)
      variant.reload
      event = Listening::Event.new(provider: "lastfm", source_event_id: event_id(row, variant), reported_at: row.played_at,
                                   reported_at_raw: row.played_at.to_i.to_s, timestamp_kind: "lastfm_start", duration_ms: nil,
                                   artist_name: variant.artist_name, track_name: variant.track_name, album_name: variant.album_name,
                                   provider_track_id: nil, provider_album_id: nil, provider_artist_ids: [], isrc: nil, context: nil)
      decision = Listening::CrossSource.new(user_id: @user_id, provider: "lastfm").decide(event, variant)
      return :create if decision.action == :create

      state = decision.action == :link ? "linked" : "pending_review"
      ListeningObservation.create!(
        user_id: @user_id, listening_source: source, provider: "lastfm", source_event_id: event.source_event_id,
        reported_at: event.reported_at, reported_at_raw: event.reported_at_raw, timestamp_kind: event.timestamp_kind,
        name_variant: variant, scrobble_id: decision.scrobble_id, link_state: state, linked_by: state == "linked" ? "rule" : nil,
        match_evidence: decision.evidence, received_at: @now, last_seen_at: @now
      )
      state.to_sym
    end

    private

    # Last.fm sends no event ID: the second, the exact strings, and which repeat of them in that second.
    def event_id(row, variant)
      repeat = ListeningObservation.where(user_id: @user_id, provider: "lastfm", reported_at: row.played_at, name_variant_id: variant.id).count
      "#{row.played_at.to_i}:#{variant.id}:#{repeat}"
    end

    # The user's Last.fm source, which holds these observations. Created on the first one.
    def source
      @source ||= ListeningSource.create_with(external_account_id: identity_uid, state: "connected", connected_at: @now)
                                 .find_or_create_by!(user_id: @user_id, provider: "lastfm")
    end

    def identity_uid = Identity.where(user_id: @user_id, provider: Identity::LASTFM).pick(:uid) || "lastfm"
  end
end
