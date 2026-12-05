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
  # Counted (present_count): present `lastfm` plays, and linked or held Last.fm observations. A
  # `duplicate` is the same Last.fm report as an earlier one, so it is not counted again.
  module LastfmEntries
    PROVIDER = "lastfm".freeze
    OBSERVED_STATES = %w[linked pending_review duplicate].freeze
    COUNTED_STATES = %w[linked pending_review].freeze
    # A Last.fm report in an observation: placed after every stored play of its second when sorted.
    OBSERVED_SEQ = 1_000_000

    # A Last.fm report stored as an observation, shaped like a stored play for Reconciler's pairing.
    Observed = Data.define(:observation_id, :scrobble_id, :played_at, :name_variant_id, :artist_name, :track_name, :album_name, :link_state) do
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
                                    "name_variants.track_name", "name_variants.album_name", :link_state)
                             .map { |row| Observed.new(*row) }
      end
    end

    # What Last.fm should report for [from, to), as stored: Last.fm's present plays and its counted
    # observations.
    def present_count(user_id, from, to)
      Scrobble.from_lastfm.present.where(user_id: user_id).played_between(from, to).count +
        ListeningObservation.where(user_id: user_id, provider: PROVIDER, link_state: COUNTED_STATES, reported_at: from...to).count
    end

    # Anything Last.fm reported in [from, to), stored either way.
    def any?(user_id, from, to)
      Scrobble.from_lastfm.where(user_id: user_id).played_between(from, to).exists? || observations(user_id).where(reported_at: from...to).exists?
    end
  end
end
