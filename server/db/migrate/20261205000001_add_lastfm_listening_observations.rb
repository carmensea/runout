# Last.fm reports as observations (docs/spotify-plan.md §5, "the reverse rule"). A Last.fm play that
# synchronisation finds already stored from Spotify or Navidrome is not inserted again: it is kept as
# a Last.fm observation linked to that play (or held for a person), the way a Spotify report of a
# Last.fm play is. Each user's Last.fm reports hang off one `lastfm` listening source with no
# credentials (Last.fm's own session stays on `identities`).
#
# Only the two provider constraints change; no row is rewritten. Low-lock: each table's constraint is
# swapped in its own short transaction and added NOT VALID (no scan under the exclusive lock), then
# validated separately, which only needs a lock that lets reads and writes go on. Constraints use the
# `::text IN (...)` form (20261106000003).
#
# Forward-only outside test databases. `down` refuses while any Last.fm source or observation exists:
# it never deletes them.
class AddLastfmListeningObservations < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  BEFORE = %w[spotify listenbrainz navidrome].freeze
  AFTER = %w[spotify listenbrainz navidrome lastfm].freeze
  TABLES = %i[listening_sources listening_observations].freeze

  def up
    swap AFTER
  end

  # Stop the app (web and jobs) before rolling back. One transaction: both tables are locked against
  # writes before the check, so no Last.fm row can appear between the check and the narrowed constraints.
  def down
    transaction do
      execute "LOCK TABLE #{TABLES.join(', ')} IN SHARE ROW EXCLUSIVE MODE"
      held = TABLES.sum { |table| select_value("SELECT count(*) FROM #{table} WHERE provider = 'lastfm'").to_i }
      if held.positive?
        raise ActiveRecord::IrreversibleMigration,
              "#{held} Last.fm listening sources or observations exist; this migration never deletes them. Not reverted."
      end

      list = BEFORE.map { |v| "'#{v}'" }.join(", ")
      TABLES.each do |table|
        remove_check_constraint table, name: "#{table}_provider"
        add_check_constraint table, "provider::text IN (#{list})", name: "#{table}_provider"
      end
    end
  end

  private

  def swap(values)
    list = values.map { |v| "'#{v}'" }.join(", ")
    TABLES.each do |table|
      name = "#{table}_provider"
      transaction do
        remove_check_constraint table, name: name
        add_check_constraint table, "provider::text IN (#{list})", name: name, validate: false
      end
      validate_check_constraint table, name: name
    end
  end
end
