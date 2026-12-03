# Catalogue decisions in tests: CATALOGUE_DECISIONS_ENABLED on or off for one block, and Last.fm
# history storage on only while synthetic plays are created.
module CatalogueHelpers
  extend ActiveSupport::Concern

  included do
    setup do
      @catalogue_flag = Rails.configuration.x.catalogue_decisions_enabled
      Rails.configuration.x.catalogue_decisions_enabled = "false"
    end
    teardown { Rails.configuration.x.catalogue_decisions_enabled = @catalogue_flag }
  end

  def catalogue_decisions(on = true)
    previous = Rails.configuration.x.catalogue_decisions_enabled
    Rails.configuration.x.catalogue_decisions_enabled = on ? "true" : "false"
    yield
  ensure
    Rails.configuration.x.catalogue_decisions_enabled = previous
  end

  def with_history
    previous = Rails.configuration.x.history_import_enabled
    Rails.configuration.x.history_import_enabled = "true"
    yield
  ensure
    Rails.configuration.x.history_import_enabled = previous
  end

  # Every column that makes a play what it is.
  def play_rows = Scrobble.order(:id).pluck(:id, :user_id, :played_at, :seq, :name_variant_id, :source, :removed_at)
end
