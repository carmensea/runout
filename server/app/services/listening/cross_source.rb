module Listening
  # Is a new provider's play one already stored from another provider? (docs/spotify-plan.md §5;
  # docs/long-term-architecture.md §6; docs/listenbrainz-spotify-feasibility.md §4.3). Read-only:
  # it decides, Listening::Recorder writes.
  #
  # Two rules, in order.
  #
  # 1. The same external event. Runout's own Spotify observations and ListenBrainz's Spotify import
  #    carry Spotify's `played_at` and track id. The end stamp from Spotify history files can
  #    also match those reports. Same user, same `provider_track_id`, reported
  #    within a second of each other, from another provider: the same play, linked. Genuine repeats
  #    never share a timestamp.
  #
  # 2. The same play by start time. Each report and each stored play gives a span where its start
  #    must lie, from its timestamp and what that means (Listening::KINDS): a start stamp (Last.fm,
  #    scrobblers) is the start; an end-of-play stamp (Spotify) puts the start between a full
  #    `duration_ms` and the scrobble threshold (half the track, at most four minutes) before it. A
  #    play started later than that would have been too short to count; one started earlier is the
  #    previous play. So a track played twice in a row gives each report one candidate, not two. The
  #    usual window: the two spans meet, give or take SLACK for clock differences. Plays another
  #    observation from the same provider already attests are not candidates: each play is attested
  #    at most once per provider.
  #
  #    Real plays don't always fit that (docs/spotify-plan.md §12): Last.fm sometimes stamps a play
  #    with its end, not its start, and a skipped play's start can't be computed, because Spotify
  #    reports the track's length, not how much was heard. So a wider NEAR span is also searched,
  #    from the earliest start to the stamp itself. A play of the same track found only there is
  #    never linked and never ignored: it goes to a person. A timestamp whose meaning is unknown
  #    (`listenbrainz_listened_at`) never links by itself: a play of the same track nearby goes to a
  #    person too.
  #
  # 3. The same scrobble stamp (Last.fm <-> Navidrome). Navidrome sends one scrobble, with one
  #    timestamp, to every scrobbler it is linked to (navidrome v0.65.0 core/scrobbler/play_tracker.go;
  #    adapters/lastfm/client.go), so a Navidrome listen reaches Runout as `listened_at` and Last.fm as
  #    the scrobble's timestamp, in the same Unix second. A Navidrome report (`navidrome_scrobble_time`)
  #    and a Last.fm report in the same second with the same artist and title (normalised; the
  #    catalogue isn't consulted): exactly one such candidate is
  #    linked; several go to a person. Two genuine plays of one track can't share a second. Anything
  #    looser keeps rule 2 (a Navidrome stamp's meaning is unknown, so it never links by time alone).
  #
  # Last.fm reports (`lastfm_start`, synchronisation's reverse rule, docs/spotify-plan.md §5) meet the
  # same rules, unchanged: Last.fm's stamp is the start of the play, to the second. Last.fm plays are
  # committed oldest first, and a play another Last.fm report already attests is never a candidate,
  # so genuine repeats each find their own play or become their own play.
  #
  # Identity, per candidate:
  # - same: the same catalogue track, or the same artist and title once normalised (case, Unicode,
  #   spacing; CatalogName.normalize). The album is ignored: providers name editions differently.
  # - similar: the same normalised artist and the same title once a trailing " - ..." and bracketed
  #   parts are removed ("Song - 2011 Remaster", "Song (Live)"). Never merged automatically.
  #
  # Decision, in order:
  # - exactly one `same` candidate in the usual window: linked (a repeat's neighbours may sit in the
  #   near window; they belong to the neighbouring reports);
  # - more than one `same` there, or `similar` ones, or `same`/`similar` ones only in the near
  #   window: a person decides;
  # - otherwise a new play. Timestamps alone never link two plays.
  class CrossSource
    SLACK = 30.seconds
    THRESHOLD = 240 # seconds: a scrobble needs half the track or four minutes, whichever is less
    EXACT = 1.second # how far apart two providers' stamps of one Spotify play can be
    SCROBBLE_STAMP_KINDS = %w[navidrome_scrobble_time].freeze # stamps also sent to Last.fm, to the second (rule 3)
    LONGEST_TRACK = 1.hour # bounds the candidate query; the precise spans are applied in Ruby
    START_KINDS = %w[lastfm_start listen_started_at].freeze
    END_KINDS = %w[spotify_played_at].freeze

    FILE_END_KIND = "spotify_history_end".freeze
    FILE_PROVIDER = "spotify_history".freeze
    SPOTIFY_STAMP_PROVIDERS = %w[spotify listenbrainz].freeze

    Decision = Data.define(:action, :scrobble_id, :evidence) # action: :create, :link, :review

    Candidate = Data.define(:scrobble_id, :source, :played_at, :artist_name, :track_name, :track_id, :timestamp_kind, :duration_ms) do
      def start_span = CrossSource.start_span(played_at, timestamp_kind, duration_ms)
      def near_span = start_span.begin..played_at
      def known? = CrossSource.known?(timestamp_kind)
    end

    # Where a play's start can lie, given its stamp and what the stamp means. A stored play without
    # an observation (Last.fm) is stamped with its start.
    def self.start_span(at, kind, duration_ms)
      if kind == FILE_END_KIND
        start = at - Rational(duration_ms.to_i, 1000)
        return start..start
      end

      duration = duration_ms.to_i / 1000.0
      if END_KINDS.include?(kind) then (at - duration)..(at - [ duration / 2, THRESHOLD ].min)
      elsif kind.nil? || START_KINDS.include?(kind) then at..at
      else (at - duration)..at # unknown meaning: either reading
      end
    end

    def self.known?(kind) = kind.nil? || START_KINDS.include?(kind) || END_KINDS.include?(kind) || kind == FILE_END_KIND

    # `exclude`: play ids to treat as already attested by this provider (a dry run's own earlier
    # decisions, HistoryImport::CatchUpPreview). Nil in every writing path.
    def initialize(user_id:, provider:, exclude: nil)
      @user_id = user_id
      @provider = provider
      @exclude = exclude
    end

    # Where another provider's start of this play is expected.
    def window(event) = self.class.start_span(event.reported_at, event.timestamp_kind, event.duration_ms)

    # Where another provider's timestamp of this play can still be: never linked from here.
    def near_window(event) = window(event).begin..event.reported_at

    def decide(event, variant)
      exact = same_external_event(event)
      if exact.any?
        evidence = { rule: "same_external_event", provider_track_id: event.provider_track_id, candidates: exact }
        return Decision.new(action: :link, scrobble_id: exact.first[:scrobble_id], evidence: evidence.merge(reason: "same_external_event")) if exact.size == 1

        return Decision.new(action: :review, scrobble_id: nil, evidence: evidence.merge(reason: "several_same_external_events"))
      end

      stamped = same_scrobble_stamp(event, variant)
      if stamped.any?
        evidence = { rule: "same_scrobble_stamp", kind: event.timestamp_kind, candidates: stamped }
        return Decision.new(action: :link, scrobble_id: stamped.first[:scrobble_id], evidence: evidence.merge(reason: "same_scrobble_stamp")) if stamped.size == 1

        return Decision.new(action: :review, scrobble_id: nil, evidence: evidence.merge(reason: "several_same_scrobble_stamps"))
      end

      usual = window(event)
      near = near_window(event)
      known = self.class.known?(event.timestamp_kind)
      track_root = root_track(variant.track_id)
      rated = candidates(near).filter_map do |c|
        next if excluded?(c.scrobble_id) || !meet?(c.near_span, near)

        [ c, identity(c, variant, track_root), known && c.known? && meet?(c.start_span, usual) ? :usual : :near ]
      end
      pick = ->(rating, where) { rated.select { |_, r, w| r == rating && (where.nil? || w == where) }.map(&:first) }
      same = pick.(:same, :usual)
      evidence = { rule: "cross_source_v3", kind: event.timestamp_kind, window: [ usual.begin.iso8601(3), usual.end.iso8601(3) ],
                   near_window: [ near.begin.iso8601(3), near.end.iso8601(3) ],
                   candidates: rated.map { |c, rating, where| describe(c, rating, where, event) } }
      decision = lambda do |action, reason, id = nil|
        Decision.new(action: action, scrobble_id: id, evidence: evidence.merge(reason: reason))
      end

      if same.size == 1 then decision.(:link, "one_same_play", same.first.scrobble_id)
      elsif same.size > 1 then decision.(:review, "several_same_plays")
      elsif pick.(:similar, :usual).any? then decision.(:review, "similar_play")
      elsif !known && (pick.(:same, nil) + pick.(:similar, nil)).any? then decision.(:review, "unknown_timestamp_kind")
      elsif pick.(:same, :near).any? then decision.(:review, "same_track_unexpected_time")
      elsif pick.(:similar, :near).any? then decision.(:review, "similar_play_unexpected_time")
      else decision.(:create, rated.any? { |_, _, w| w == :usual } ? "different_plays" : "no_play_nearby")
      end
    end

    private

    # Two spans meet once one is widened by SLACK on both sides.
    def meet?(a, b) = a.begin <= b.end + SLACK && a.end >= b.begin - SLACK

    def excluded?(scrobble_id) = @exclude&.include?(scrobble_id)

    # Rule 3: a Last.fm report and a Navidrome report stamped in the same second, with the same
    # identity, whose play this provider doesn't attest yet. Last.fm's side is its own play (`lastfm`
    # source) or a Last.fm observation linked to another source's play.
    def same_scrobble_stamp(event, variant)
      second = Time.at(event.reported_at.to_i).utc
      seconds = second...(second + 1)
      found =
        if @provider == "lastfm"
          ListeningObservation.where(user_id: @user_id, provider: "navidrome", timestamp_kind: SCROBBLE_STAMP_KINDS, reported_at: seconds)
                              .where.not(scrobble_id: nil).includes(:name_variant).to_a
                              .map { |o| [ o.scrobble_id, "navidrome", o.reported_at, o.name_variant ] }
        elsif SCROBBLE_STAMP_KINDS.include?(event.timestamp_kind)
          own = Scrobble.from_lastfm.where(user_id: @user_id, played_at: second).includes(:name_variant).to_a
                        .map { |s| [ s.id, "lastfm", s.played_at, s.name_variant ] }
          linked = ListeningObservation.where(user_id: @user_id, provider: "lastfm", link_state: "linked", reported_at: seconds)
                                       .includes(:name_variant).to_a.map { |o| [ o.scrobble_id, "lastfm", o.reported_at, o.name_variant ] }
          own + linked
        else
          []
        end
      return [] if found.empty?

      present = Scrobble.present.where(user_id: @user_id, id: found.map(&:first)).pluck(:id).to_set
      attested = ListeningObservation.where(scrobble_id: present.to_a, provider: @provider).pluck(:scrobble_id).to_set
      found.select { |id, _, _, v| present.include?(id) && !attested.include?(id) && !excluded?(id) && same_names?(v, variant) }
           .map { |id, source, at, _| { scrobble_id: id, source: source, reported_at: at.utc.iso8601(3), identity: "same_scrobble_stamp" } }
           .uniq { |c| c[:scrobble_id] }
    end

    # Rule 1: another provider's observation of the same Spotify play, not yet attested by this one.
    def same_external_event(event)
      return [] if event.provider_track_id.blank?

      observations = ListeningObservation.where(user_id: @user_id, provider_track_id: event.provider_track_id).where.not(provider: @provider)
      observations = external_stamp_candidates(observations, event)
      observations
                          .where(reported_at: (event.reported_at - EXACT)..(event.reported_at + EXACT))
                          .where(scrobble_id: Scrobble.present.where(user_id: @user_id))
                          .where("NOT EXISTS (SELECT 1 FROM listening_observations o WHERE o.scrobble_id = listening_observations.scrobble_id AND o.provider = ?)", @provider)
                          .order(:reported_at).pluck(:scrobble_id, :provider, :reported_at)
                          .map { |id, provider, at| { scrobble_id: id, source: provider, reported_at: at.utc.iso8601(3), identity: "same_external_event" } }
                          .uniq { |c| c[:scrobble_id] }.reject { |c| excluded?(c[:scrobble_id]) }
    end

    def external_stamp_candidates(observations, event)
      if @provider == FILE_PROVIDER
        observations.where(provider: SPOTIFY_STAMP_PROVIDERS, timestamp_kind: END_KINDS)
      elsif SPOTIFY_STAMP_PROVIDERS.include?(@provider) && END_KINDS.include?(event.timestamp_kind)
        observations
      else
        observations.where.not(provider: FILE_PROVIDER)
      end
    end

    # With the creating file removed, use a remaining attestation's timestamp and kind.
    CANDIDATE_STAMP = <<~SQL.squish.freeze
      LEFT JOIN LATERAL (
        SELECT o.reported_at, o.timestamp_kind, o.duration_ms
          FROM listening_observations o
         WHERE o.scrobble_id = scrobbles.id
           AND (o.link_state = 'created' OR scrobbles.source = 'spotify_history')
         ORDER BY (o.link_state = 'created') DESC, o.id
         LIMIT 1
      ) stamp ON true
    SQL
    REPORTED_AT = <<~SQL.squish.freeze
      CASE WHEN scrobbles.source = 'spotify_history' THEN COALESCE(stamp.reported_at, scrobbles.played_at)
           ELSE scrobbles.played_at
      END
    SQL

    def candidates(near)
      plays = Scrobble.present.where(user_id: @user_id)
      plays = plays.where.not(source: @provider) unless @provider == FILE_PROVIDER
      plays.where(played_at: (near.begin - SLACK)..(near.end + SLACK + LONGEST_TRACK))
           .where("NOT EXISTS (SELECT 1 FROM listening_observations o WHERE o.scrobble_id = scrobbles.id AND o.provider = ?)", @provider)
           .joins(:name_variant).joins(CANDIDATE_STAMP).order(:played_at, :seq)
           .pluck("scrobbles.id", "scrobbles.source", Arel.sql(REPORTED_AT),
                  "name_variants.artist_name", "name_variants.track_name", "name_variants.track_id", "stamp.timestamp_kind", "stamp.duration_ms")
           .map { |row| Candidate.new(*row) }
    end

    def identity(candidate, variant, track_root)
      return :same if track_root && root_track(candidate.track_id) == track_root
      return :none unless CatalogName.normalize(candidate.artist_name) == CatalogName.normalize(variant.artist_name)
      return :same if CatalogName.normalize(candidate.track_name) == CatalogName.normalize(variant.track_name)

      core(candidate.track_name) == core(variant.track_name) ? :similar : :none
    end

    # The same artist and title once normalised (CatalogName.normalize); no catalogue links involved.
    def same_names?(a, b)
      CatalogName.normalize(a.artist_name) == CatalogName.normalize(b.artist_name) &&
        CatalogName.normalize(a.track_name) == CatalogName.normalize(b.track_name)
    end

    def core(title)
      CatalogName.normalize(title.to_s.sub(/\s+-\s+.*\z/, "").gsub(/\s*[(\[][^)\]]*[)\]]/, ""))
    end

    def root_track(id)
      return nil unless id

      (@roots ||= {})[id] ||= Track.find_by(id: id)&.resolved&.id
    end

    def describe(candidate, rating, where, event)
      { scrobble_id: candidate.scrobble_id, source: candidate.source, played_at: candidate.played_at.utc.iso8601,
        kind: candidate.timestamp_kind, seconds_before_report: (event.reported_at - candidate.played_at).round(1),
        identity: rating.to_s, window: where.to_s }
    end
  end
end
