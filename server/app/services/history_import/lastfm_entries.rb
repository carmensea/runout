module HistoryImport
  # Everything Last.fm has reported for a user, as Runout stores it (docs/spotify-plan.md §5, the
  # reverse rule). Reconciliation, window counts and the count comparison work on these, so a Last.fm
  # play that was linked to another source's play counts as present on Last.fm's side without being a
  # second play:
  #
  # - Last.fm's own plays: scrobbles with source `lastfm` (removed ones too, for reconciliation).
  # - Reports of plays another source recorded first: Last.fm observations (`lastfm` listening source),
  #   linked to that play, held for a person (`pending_review`), or confirmed `duplicate` of an
  #   earlier report. A held report a person keeps separate becomes a `lastfm` play with a `created`
  #   observation, and is represented by that play.
  #
  # Counted (present_count): present `lastfm` plays, and Last.fm observations that Last.fm still
  # reports. An observation the latest check of its range didn't find on Last.fm is marked
  # (`later_values.missing_from_lastfm`, by Reconciler) and not counted until Last.fm reports it again;
  # the play it attests, another source's, is never touched. A `duplicate` (a changed report a person
  # matched to an earlier one) counts in place of that earlier report, which Last.fm no longer lists.
  module LastfmEntries
    PROVIDER = "lastfm".freeze
    OBSERVED_STATES = %w[linked pending_review duplicate].freeze
    MISSING = "missing_from_lastfm".freeze
    NOT_MISSING_SQL = "listening_observations.later_values->>'#{MISSING}' IS NULL".freeze
    # A Last.fm report in an observation: placed after every stored play of its second when sorted.
    OBSERVED_SEQ = 1_000_000

    # A Last.fm report stored as an observation, shaped like a stored play for Reconciler's pairing.
    # `missing`: when a check last found it absent from Last.fm, or nil.
    Observed = Data.define(:observation_id, :scrobble_id, :played_at, :name_variant_id, :artist_name, :track_name, :album_name, :link_state,
                           :missing) do
      def id = nil
      def seq = OBSERVED_SEQ
      def removed_at = nil
      def observed? = true
    end

    module_function

    # The user's Last.fm listening source: no credentials, never polled. Created on first use, under
    # the caller's per-user lock.
    def source_for!(user_id)
      ListeningSource.find_by(user_id: user_id, provider: PROVIDER) ||
        ListeningSource.create!(user_id: user_id, provider: PROVIDER, external_account_id: user_id.to_s, display_name: "Last.fm",
                                connected_at: Time.current)
    end

    def observations(user_id) = ListeningObservation.where(user_id: user_id, provider: PROVIDER, link_state: OBSERVED_STATES)

    # Last.fm observations whose report lies in [from, to), oldest first. Read from the database.
    def observed(user_id, from, to)
      ListeningObservation.uncached do
        observations(user_id).where(reported_at: from...to).joins(:name_variant).order(:reported_at, :id)
                             .pluck("listening_observations.id", :scrobble_id, :reported_at, :name_variant_id, "name_variants.artist_name",
                                    "name_variants.track_name", "name_variants.album_name", :link_state,
                                    Arel.sql("listening_observations.later_values->>'#{MISSING}'"))
                             .map { |row| Observed.new(*row) }
      end
    end

    # What Last.fm should report for [from, to), as stored: Last.fm's present plays and its
    # observations it still reports.
    def present_count(user_id, from, to)
      Scrobble.from_lastfm.present.where(user_id: user_id).played_between(from, to).count +
        observations(user_id).where(reported_at: from...to).where(NOT_MISSING_SQL).count
    end

    # Marks observations a check didn't find on Last.fm, and clears the mark on those found again.
    # Only a change is written, so an unchanged check writes nothing.
    def mark_missing!(missing_ids, found_ids, now:)
      if missing_ids.any?
        ListeningObservation.where(id: missing_ids).where(NOT_MISSING_SQL)
                            .update_all([ "later_values = COALESCE(later_values, '{}'::jsonb) || jsonb_build_object('#{MISSING}', ?::text), updated_at = ?",
                                          now.utc.iso8601, now ])
      end
      return if found_ids.empty?

      ListeningObservation.where(id: found_ids).where.not(NOT_MISSING_SQL)
                          .update_all([ "later_values = NULLIF(later_values - '#{MISSING}', '{}'::jsonb), updated_at = ?", now ])
    end

    # Anything Last.fm reported in [from, to), stored either way.
    def any?(user_id, from, to)
      Scrobble.from_lastfm.where(user_id: user_id).played_between(from, to).exists? || observations(user_id).where(reported_at: from...to).exists?
    end
  end
end
