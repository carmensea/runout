# Which source may write listening history right now (docs/spotify-plan.md §2;
# docs/long-term-architecture.md §9 #1). Last.fm history is gated by LASTFM_HISTORY_STORAGE_ENABLED
# (HistoryImport), Spotify's by SPOTIFY_INGESTION_ENABLED, the Last.fm loved list by
# LASTFM_LOVED_IMPORT_ENABLED (`lastfm_loved`), Navidrome's by NAVIDROME_INGESTION_ENABLED: each
# source has its own switch, so directly scrobbled plays never depend on Last.fm's terms, and
# turning Spotify on never lets Last.fm history in.
#
# A Spotify write runs inside `writing_for("spotify") { ... }`; models with HistoryStorage and the
# catalogue matcher check `ensure_writable!` before creating anything.
#
# `catalogue` (CATALOGUE_DECISIONS_ENABLED) isn't a source: inside `writing_for("catalogue")` only the
# catalogue's own records can be created (CATALOGUE_MODELS), never a play, observation or submission.
# Catalogue::Decisions runs there.
module ListeningStorage
  class DisabledError < StandardError; end

  ENABLED_VALUES = %w[true 1].freeze
  KEY = :runout_listening_source
  CATALOGUE = "catalogue".freeze
  CATALOGUE_MODELS = %w[Artist Album Track ArtistAlias CatalogueReview CatalogueInference ReviewDecision CatalogueManifestEntry].freeze

  module_function

  def enabled?(provider)
    case provider.to_s
    when "lastfm" then HistoryImport.enabled?
    when "spotify" then ENABLED_VALUES.include?(Rails.configuration.x.spotify_ingestion_enabled.to_s.strip.downcase)
    when "listenbrainz" then ENABLED_VALUES.include?(Rails.configuration.x.listenbrainz_ingestion_enabled.to_s.strip.downcase)
    when "navidrome" then ENABLED_VALUES.include?(Rails.configuration.x.navidrome_ingestion_enabled.to_s.strip.downcase)
    when "lastfm_loved" then ENABLED_VALUES.include?(Rails.configuration.x.lastfm_loved_import_enabled.to_s.strip.downcase)
    when CATALOGUE then ENABLED_VALUES.include?(Rails.configuration.x.catalogue_decisions_enabled.to_s.strip.downcase)
    else false
    end
  end

  def current = ActiveSupport::IsolatedExecutionState[KEY]

  # Runs the block as a write by `provider`, which must be switched on.
  def writing_for(provider)
    provider = provider.to_s
    raise DisabledError, "Storing #{provider} listening history is disabled" unless enabled?(provider)

    previous = current
    begin
      ActiveSupport::IsolatedExecutionState[KEY] = provider
      yield
    ensure
      ActiveSupport::IsolatedExecutionState[KEY] = previous
    end
  end

  # `model`: the class about to be written, when known (HistoryStorage passes it).
  def writable?(model = nil)
    return true if HistoryImport.enabled?
    return false unless current.present? && enabled?(current)

    current != CATALOGUE || model.nil? || CATALOGUE_MODELS.include?(model.name)
  end

  def ensure_writable!(model = nil)
    return if writable?(model)
    raise HistoryImport::DisabledError if current.nil?

    raise DisabledError, "Storing #{current} listening history is disabled"
  end
end
