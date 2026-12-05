# Last.fm reports as observations (docs/spotify-plan.md §5, "the reverse rule"). A Last.fm play that
# synchronisation finds already stored from Spotify or Navidrome is not inserted again: it is kept as
# a Last.fm observation linked to that play (or held for a person), the way a Spotify report of a
# Last.fm play is. Each user's Last.fm reports hang off one `lastfm` listening source with no
# credentials (Last.fm's own session stays on `identities`).
#
# Only the two provider constraints change; no row is rewritten. Constraints use the `::text IN (...)`
# form (20261106000003). Forward-only outside test databases: `down` fails while Last.fm
# observations exist, by design.
class AddLastfmListeningObservations < ActiveRecord::Migration[8.1]
  BEFORE = %w[spotify listenbrainz navidrome].freeze
  AFTER = %w[spotify listenbrainz navidrome lastfm].freeze

  def up
    swap AFTER
  end

  def down
    swap BEFORE
  end

  private

  def swap(values)
    list = values.map { |v| "'#{v}'" }.join(", ")
    %i[listening_sources listening_observations].each do |table|
      remove_check_constraint table, name: "#{table}_provider"
      add_check_constraint table, "provider::text IN (#{list})", name: "#{table}_provider"
    end
  end
end
