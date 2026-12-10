# Which source may write listening history right now (docs/spotify-plan.md §2;
# docs/long-term-architecture.md §9 #1). Last.fm history is gated by LASTFM_HISTORY_STORAGE_ENABLED
# (HistoryImport), Spotify's by SPOTIFY_INGESTION_ENABLED, the Last.fm loved list by
# LASTFM_LOVED_IMPORT_ENABLED (`lastfm_loved`), ListenBrainz file imports by
# LISTENBRAINZ_IMPORT_ENABLED, Navidrome's by NAVIDROME_INGESTION_ENABLED: each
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
  FILE_REMOVAL_KEY = :runout_removing_file_import
  CATALOGUE = "catalogue".freeze
  CATALOGUE_MODELS = %w[Artist Album Track ArtistAlias CatalogueReview CatalogueInference ReviewDecision CatalogueManifestEntry].freeze

  module_function

  def enabled?(provider)
    case provider.to_s
    when "lastfm" then HistoryImport.enabled?
    when "spotify" then ENABLED_VALUES.include?(Rails.configuration.x.spotify_ingestion_enabled.to_s.strip.downcase)
    when "spotify_history" then ENABLED_VALUES.include?(Rails.configuration.x.spotify_history_import_enabled.to_s.strip.downcase)
    when "listenbrainz_import" then ENABLED_VALUES.include?(Rails.configuration.x.listenbrainz_import_enabled.to_s.strip.downcase)
    when "listenbrainz" then ENABLED_VALUES.include?(Rails.configuration.x.listenbrainz_ingestion_enabled.to_s.strip.downcase)
    when "navidrome" then ENABLED_VALUES.include?(Rails.configuration.x.navidrome_ingestion_enabled.to_s.strip.downcase)
    when "scrobbler" then ENABLED_VALUES.include?(Rails.configuration.x.scrobbler_ingestion_enabled.to_s.strip.downcase)
    when "lastfm_loved" then ENABLED_VALUES.include?(Rails.configuration.x.lastfm_loved_import_enabled.to_s.strip.downcase)
    when CATALOGUE then ENABLED_VALUES.include?(Rails.configuration.x.catalogue_decisions_enabled.to_s.strip.downcase)
    else false
    end
  end

  def current = ActiveSupport::IsolatedExecutionState[KEY]

  # An import can be removed with its audit entry even while uploads are paused.
  def writing_for(provider, removing_file_import: false)
    provider = provider.to_s
    removing = removing_file_import && %w[spotify_history listenbrainz_import].include?(provider)
    raise DisabledError, "Storing #{provider} listening history is disabled" unless removing || enabled?(provider)

    previous = current
    previous_removing = ActiveSupport::IsolatedExecutionState[FILE_REMOVAL_KEY]
    begin
      ActiveSupport::IsolatedExecutionState[KEY] = provider
      ActiveSupport::IsolatedExecutionState[FILE_REMOVAL_KEY] = removing
      yield
    ensure
      ActiveSupport::IsolatedExecutionState[KEY] = previous
      ActiveSupport::IsolatedExecutionState[FILE_REMOVAL_KEY] = previous_removing
    end
  end

  # `model`: the class about to be written, when known (HistoryStorage passes it).
  def writable?(model = nil)
    return model == ReviewDecision if ActiveSupport::IsolatedExecutionState[FILE_REMOVAL_KEY]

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
