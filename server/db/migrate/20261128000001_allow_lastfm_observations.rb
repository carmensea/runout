# The reverse matching rule (docs/spotify-plan.md §5): a Last.fm play that matches a stored play
# from another source is kept as a Last.fm observation linked to it, not inserted again. That needs
# a Last.fm listening source and Last.fm observations. Additive; reversible while no row uses it.
class AllowLastfmObservations < ActiveRecord::Migration[8.1]
  PROVIDERS = %w[spotify listenbrainz lastfm].freeze
  BEFORE = %w[spotify listenbrainz].freeze

  def up
    swap :listening_sources, :listening_sources_provider, PROVIDERS
    swap :listening_observations, :listening_observations_provider, PROVIDERS
  end

  def down
    swap :listening_sources, :listening_sources_provider, BEFORE
    swap :listening_observations, :listening_observations_provider, BEFORE
  end

  private

  def swap(table, name, values)
    remove_check_constraint table, name: name
    # `::text`, so the constraint survives pg_restore unchanged (docs/railway-deployment.md, "Schema gotcha").
    add_check_constraint table, "provider::text IN (#{values.map { |v| "'#{v}'" }.join(", ")})", name: name
  end
end
