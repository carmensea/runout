module Listening
  # Stores provider reports of plays (docs/spotify-plan.md §3, §5). Each event in its own
  # transaction, under the user's history lock (the one Last.fm commits take), so two workers, or a
  # worker and a Last.fm commit, never interleave:
  #
  # - Already recorded (same source, same event ID): nothing new. `times_seen` and `last_seen_at`
  #   move on; anything reported differently is noted in `later_values`, never applied.
  # - Otherwise the exact strings become a name variant (with the MusicBrainz IDs from the file's
  #   tags when the provider sends them, as Navidrome does; none otherwise), linked to the catalogue
  #   by the usual conservative rules (Catalogue::Matcher), and
  #   Listening::CrossSource decides: a new play (`created`, `source` = the provider, the next free
  #   slot in its second), a link to the matching play from another source (`linked`; that play is
  #   untouched), or a person's decision (`pending_review`, no play yet, not counted).
  #
  # The canonical time of a created play is the provider's timestamp truncated to the second; the
  # observation keeps it in full with its meaning.
  #
  # Retagged retries (RETAGGED_RETRY_PROVIDERS): Navidrome rebuilds a buffered scrobble from the
  # file's current tags each time it retries, so a play delivered once, whose acknowledgement was
  # lost, can come back with corrected names or MusicBrainz IDs, and so a new event ID, for the same
  # second. An earlier report from the same source at the same time with the same length, to the
  # millisecond, is that candidate. It is the same play only on strong evidence: the same names (only
  # MBIDs changed), or the same recording MBID on both. Then it is seen again and what changed goes
  # into `later_values`. Otherwise it might be a retry or a second player's different recording of
  # the same length: the report is kept, held for a person (`possible_retagged_retry`), and counts
  # nothing until decided (Listening::Review). The earlier play and its name variant never change.
  class Recorder
    Result = Data.define(:outcome, :observation) # outcome: :created, :linked, :pending_review, :seen, :changed

    LOCK = "history:%s".freeze
    RETAGGED_RETRY_PROVIDERS = %w[navidrome].freeze

    def self.lock_history!(user_id)
      ApplicationRecord.connection.execute(ApplicationRecord.sanitize_sql_array(
        [ "SELECT pg_advisory_xact_lock(hashtext(?))", format(LOCK, user_id) ]
      ))
    end

    def initialize(source, now: -> { Time.current }, file_import: nil)
      if file_import && [ file_import.user_id, file_import.listening_source_id, file_import.provider ] != [ source.user_id, source.id, source.provider ]
        raise ArgumentError, "file import is for a different listening source"
      end

      @file_import = file_import
      @source = source
      @now = now
    end

    # Events oldest first, so slots follow play order. Returns a tally of outcomes.
    def record_all!(events)
      events.sort_by(&:reported_at).map { |event| record!(event).outcome }.tally
    end

    def record!(event)
      raise ArgumentError, "event is for #{event.provider}, source is #{@source.provider}" unless event.provider == @source.provider

      ListeningStorage.writing_for(storage_provider) do
        ApplicationRecord.transaction do
          self.class.lock_history!(@source.user_id)
          existing = ListeningObservation.find_by(listening_source_id: @source.id, source_event_id: event.source_event_id)
          if existing then seen!(existing, event)
          elsif (earlier = retry_candidate(event))
            same_play?(earlier, event) ? seen!(earlier, event, matched_on: "same_second_and_length") : hold_possible_retry!(event, earlier)
          else add!(event)
          end
        end
      end
    end

    private

    def storage_provider
      @file_import&.provider == "listenbrainz" ? "listenbrainz_import" : @source.provider
    end

    def add!(event)
      variant = variant_for(event)
      decision = same_provider_event(event) || CrossSource.new(user_id: @source.user_id, provider: @source.provider).decide(event, variant)
      observe!(event, variant, decision)
    end

    # ListenBrainz exports use the poller's event id. A connected source and the per-user file
    # source may therefore attest the same event; keep both observations so removing the file does
    # not remove the connected source's attestation.
    def same_provider_event(event)
      return unless event.provider == "listenbrainz"

      earlier = ListeningObservation.where(user_id: @source.user_id, provider: event.provider, source_event_id: event.source_event_id)
                                    .where.not(listening_source_id: @source.id).order(:id).first
      return unless earlier

      evidence = { rule: "same_provider_event", candidates: [ { observation_id: earlier.id, scrobble_id: earlier.scrobble_id } ] }
      action = earlier.scrobble_id ? :link : :review
      CrossSource::Decision.new(action: action, scrobble_id: earlier.scrobble_id,
                                evidence: evidence.merge(reason: action == :link ? "same_provider_event" : "pending_same_provider_event"))
    end

    def variant_for(event)
      variant = NameVariant.for!(artist_name: event.artist_name, track_name: event.track_name, album_name: event.album_name.to_s,
                                 **event.mbids.to_h.slice(:artist_mbid, :track_mbid, :album_mbid))
      Catalogue::Matcher.new.match!(variant)
      variant.reload
    end

    # Kept and shown to a person, with the earlier report as the candidate; no play until decided.
    def hold_possible_retry!(event, earlier)
      variant = variant_for(event)
      candidate = { scrobble_id: earlier.scrobble_id, source: earlier.provider, observation_id: earlier.id,
                    reported_at: earlier.reported_at.utc.iso8601(3), identity: "possible_retry" }
      evidence = { rule: "retagged_retry_v1", reason: "possible_retagged_retry", duration_ms: event.duration_ms,
                   candidates: earlier.scrobble_id ? [ candidate ] : [], earlier: candidate }
      observe!(event, variant, CrossSource::Decision.new(action: :review, scrobble_id: nil, evidence: evidence))
    end

    def observe!(event, variant, decision)
      scrobble = case decision.action
      when :create then create_scrobble!(event, variant)
      when :link then Scrobble.find(decision.scrobble_id)
      end
      state = { create: "created", link: "linked", review: "pending_review" }.fetch(decision.action)
      now = @now.call
      observation = ListeningObservation.create!(
        user_id: @source.user_id, listening_source: @source, provider: event.provider, source_event_id: event.source_event_id,
        reported_at: event.reported_at, reported_at_raw: event.reported_at_raw, timestamp_kind: event.timestamp_kind,
        duration_ms: event.duration_ms, name_variant: variant, provider_track_id: event.provider_track_id,
        provider_album_id: event.provider_album_id, provider_artist_ids: Array(event.provider_artist_ids), isrc: event.isrc,
        context: event.context, file_import: @file_import, scrobble: scrobble, link_state: state, linked_by: state == "linked" ? "rule" : nil,
        match_evidence: decision.evidence, received_at: now, last_seen_at: now
      )
      attest!(observation)
      Result.new(outcome: state.to_sym, observation: observation)
    end

    def create_scrobble!(event, variant)
      played_at = Time.at(event.reported_at.to_i).utc
      taken = Scrobble.where(user_id: @source.user_id, played_at: played_at).maximum(:seq)
      Scrobble.create!(user_id: @source.user_id, played_at: played_at, seq: taken ? taken + 1 : 0, name_variant: variant,
                       source: event.provider)
    end

    def retry_candidate(event)
      return unless RETAGGED_RETRY_PROVIDERS.include?(event.provider) && event.duration_ms

      ListeningObservation.where(listening_source_id: @source.id, reported_at: event.reported_at, duration_ms: event.duration_ms)
                          .where.not(link_state: "duplicate").order(:id).first
    end

    # Strong evidence only: the same names (just the MBIDs differ), or one recording MBID on both.
    def same_play?(earlier, event)
      v = earlier.name_variant
      return true if [ v.artist_name, v.track_name, v.album_name ] == [ event.artist_name, event.track_name, event.album_name.to_s ]

      recording = event.mbids.to_h[:track_mbid]
      recording.present? && recording == v.track_mbid
    end

    # Never applied: the observation, its name variant and the play keep what was first reported.
    def seen!(observation, event, matched_on: nil)
      variant = observation.name_variant
      mbids = event.mbids.to_h
      reported = { "provider_track_id" => event.provider_track_id, "provider_album_id" => event.provider_album_id,
                   "artist_name" => event.artist_name, "track_name" => event.track_name, "album_name" => event.album_name.to_s,
                   "duration_ms" => event.duration_ms, "isrc" => event.isrc,
                   "artist_mbid" => mbids[:artist_mbid], "track_mbid" => mbids[:track_mbid], "album_mbid" => mbids[:album_mbid] }
      stored = { "provider_track_id" => observation.provider_track_id, "provider_album_id" => observation.provider_album_id,
                 "artist_name" => variant.artist_name, "track_name" => variant.track_name, "album_name" => variant.album_name,
                 "duration_ms" => observation.duration_ms, "isrc" => observation.isrc,
                 "artist_mbid" => variant.artist_mbid, "track_mbid" => variant.track_mbid, "album_mbid" => variant.album_mbid }
      differs = reported.reject { |k, v| stored[k] == v }
      differs["matched_on"] = matched_on if matched_on && differs.any?
      attributes = { times_seen: observation.times_seen + 1, last_seen_at: @now.call }
      # A later poll of the same connected source makes this observation independent of its file.
      attributes[:file_import_id] = nil if @file_import.nil? && observation.file_import_id
      attributes[:later_values] = differs if differs.any?
      observation.update!(attributes)
      attest!(observation)
      Result.new(outcome: differs.any? ? :changed : :seen, observation: observation)
    end

    def attest!(observation)
      return unless @file_import

      FileImportAttestation.find_or_create_by!(file_import: @file_import, listening_observation: observation)
    end
  end
end
