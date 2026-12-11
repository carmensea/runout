require_relative "boot"

require "rails"
# Pick the frameworks you want:
require "active_model/railtie"
require "active_job/railtie"
require "active_record/railtie"
# require "active_storage/engine"
require "action_controller/railtie"
# require "action_mailer/railtie"
# require "action_mailbox/engine"
# require "action_text/engine"
require "action_view/railtie"
# require "action_cable/engine"
require "rails/test_unit/railtie"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

module Runout
  def self.mode(env = ENV)
    env.fetch("RUNOUT_MODE", "personal")
  end

  def self.hosted?(env = ENV) = mode(env) == "hosted"

  def self.self_hosted? = Rails.configuration.x.self_hosted && !hosted?

  def self.validate_mode!(env = ENV)
    raise ArgumentError, "RUNOUT_MODE must be personal or hosted" unless %w[personal hosted].include?(mode(env))
    return unless hosted?(env)

    credentials = %w[SPOTIFY_CLIENT_ID SPOTIFY_CLIENT_SECRET].any? { |key| env.key?(key) }
    switches = %w[SPOTIFY_INGESTION_ENABLED SPOTIFY_PLAYLIST_IMPORT_ENABLED].any? do |key|
      %w[true 1].include?(env[key].to_s.strip.downcase)
    end
    raise ArgumentError, "Spotify's API is not available in hosted mode" if credentials || switches
  end

  # The browser-facing origins. APP_ORIGIN is the canonical one: the frontend and /api are served
  # from it, OAuth callbacks land on it and sign-in starts there (in development the Vite server,
  # which proxies /api to Rails). APP_ORIGINS (comma-separated) adds other hostnames the app answers
  # on while a domain changes (docs/railway-deployment.md §10); the canonical one is always included.
  module Origins
    def self.list(env = ENV)
      [ env.fetch("APP_ORIGIN", "http://localhost:5173"), *env.fetch("APP_ORIGINS", "").split(",") ]
        .map(&:strip).reject(&:empty?).uniq
    end

    def self.hosts(env = ENV) = list(env).map { |origin| URI(origin).host }

    # The only paths production answers whatever the Host header (host authorization's `exclude`):
    # the health check, and the two token-authenticated ListenBrainz-compatible endpoints Navidrome
    # reaches under an internal name (docs/navidrome-plan.md §1.6). Exact matches only: no prefix,
    # trailing slash, dot segment or other method widens it, and nothing here reads cookies.
    HOST_CHECK_EXEMPT_PATHS = %w[/up /api/listenbrainz/1/validate-token /api/listenbrainz/1/submit-listens].freeze

    def self.host_check_exempt?(request) = HOST_CHECK_EXEMPT_PATHS.include?(request.path)
  end

  # Names the instance that answered, for the cutover's public check (docs/voyager-migration.md §2.5,
  # step P): with RUNOUT_INSTANCE_TAG set (a random value per check, not a secret), every response,
  # refusals included, carries it as X-Runout-Instance. Unset, the default and Railway's, nothing is added.
  class InstanceTag
    def initialize(app, tag = ENV["RUNOUT_INSTANCE_TAG"])
      @app = app
      @tag = tag.to_s.strip.then { _1.empty? ? nil : _1 }
    end

    def call(env)
      status, headers, body = @app.call(env)
      headers["x-runout-instance"] = @tag if @tag
      [ status, headers, body ]
    end
  end

  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.1
    config.before_initialize { Runout.validate_mode! }

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w[assets tasks])

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    # config.time_zone = "Central Time (US & Canada)"
    # config.eager_load_paths << Rails.root.join("extras")

    # Only loads a smaller set of middleware suitable for API only apps.
    # Middleware like session, flash, cookies can be added back manually.
    # Skip views, helpers and assets when generating a new resource.
    config.api_only = true

    # Session and sign-in state live in cookies; API-only apps omit this middleware by default.
    config.middleware.use ActionDispatch::Cookies
    config.middleware.insert_before 0, InstanceTag

    # See Runout::Origins above. Cookies are per host, so each origin has its own session.
    config.x.app_origins = Origins.list
    config.x.app_origin = config.x.app_origins.first
    # The built frontend's shell (put there by the Dockerfile; absent in development).
    config.x.frontend_index = Rails.root.join("frontend/index.html")
    config.x.self_hosted = ENV["RUNOUT_SELF_HOSTED"] == "true"

    # The Last.fm account allowed to sign in (single-account private deployment). See
    # Lastfm::AccountPolicy; without it, sign-in is refused.
    config.x.lastfm_allowed_usernames = [ ENV["LASTFM_ALLOWED_USERNAME"] ].compact

    # Storing Last.fm listening history: off unless explicitly "true" or "1" (HistoryImport).
    config.x.history_import_enabled = ENV.fetch("LASTFM_HISTORY_STORAGE_ENABLED", "false")
    # Manual Last.fm sync also requires history storage and per-account access.
    config.x.lastfm_sync_enabled = ENV.fetch("LASTFM_SYNC_ENABLED", "false")
    # Deprecated: grant the lastfm_sync account feature instead.
    config.x.lastfm_sync_allowed_usernames = ENV.fetch("LASTFM_SYNC_ALLOWED_USERNAMES", "").split(",")
    config.x.spotify_playlist_import_enabled = ENV.fetch("SPOTIFY_PLAYLIST_IMPORT_ENABLED", "false")
    # Deprecated: grant the spotify_playlists account feature instead.
    config.x.spotify_playlist_import_allowed_usernames = ENV.fetch("SPOTIFY_PLAYLIST_IMPORT_ALLOWED_USERNAMES", "").split(",")
    # The recurring synchronisation tick (SyncScheduleJob): off unless "true" or "1", and it also
    # needs LASTFM_HISTORY_STORAGE_ENABLED. Storage alone no longer starts automatic syncs.
    config.x.lastfm_sync_automatic = ENV.fetch("LASTFM_SYNC_AUTOMATIC", "false")
    # Metadata enrichment (MusicBrainz) is off unless switched on (docs/milestone-4-plan.md §5).
    config.x.metadata_enrichment_enabled = ENV.fetch("METADATA_ENRICHMENT_ENABLED", "false")
    # Storing plays reported by Spotify (ListeningStorage, docs/spotify-plan.md). Off unless exactly
    # "true" or "1"; connecting an account and read-only checks don't need it.
    config.x.spotify_history_import_enabled = ENV.fetch("SPOTIFY_HISTORY_IMPORT_ENABLED", "false")
    config.x.spotify_history_min_ms = 30_000
    config.x.file_imports_root = ENV["FILE_IMPORTS_ROOT"].presence || Rails.root.join("storage", "imports")

    config.x.spotify_ingestion_enabled = ENV.fetch("SPOTIFY_INGESTION_ENABLED", "false")
    # ListenBrainz as a listening source (docs/listenbrainz-spotify-feasibility.md): off unless "true"
    # or "1". While off, accounts cannot be connected and nothing is read or stored.
    config.x.listenbrainz_ingestion_enabled = ENV.fetch("LISTENBRAINZ_INGESTION_ENABLED", "false")
    # Importing a user-provided ListenBrainz export is independent of connecting or polling an
    # account and makes no request to ListenBrainz.
    config.x.listenbrainz_import_enabled = ENV.fetch("LISTENBRAINZ_IMPORT_ENABLED", "false")
    # Navidrome as a listening source (docs/navidrome-plan.md §1): Navidrome submits plays to Runout's
    # ListenBrainz-compatible API. Off unless "true" or "1": the API answers 503 and nothing is stored.
    config.x.navidrome_ingestion_enabled = ENV.fetch("NAVIDROME_INGESTION_ENABLED", "false")
    config.x.scrobbler_ingestion_enabled = ENV.fetch("SCROBBLER_INGESTION_ENABLED", "false")
    # Catalogue decisions (docs/navidrome-plan.md §1.10): merging and assigning artists, albums and
    # tracks from the Review tab or a reviewed identity manifest. Off unless "true" or "1". Its own
    # switch, so it never depends on Last.fm history storage, and it can't store plays.
    config.x.catalogue_decisions_enabled = ENV.fetch("CATALOGUE_DECISIONS_ENABLED", "false")
    # Importing the Last.fm loved list (Loved::Import, docs/loved-songs.md): off unless "true" or "1",
    # set for the one command that runs it. Nothing else writes Last.fm data.
    config.x.lastfm_loved_import_enabled = ENV.fetch("LASTFM_LOVED_IMPORT_ENABLED", "false")
    # The Spotify app's credentials are read from the environment when used (Spotify::Config).
    # Runout's own sign-in: passkeys, recovery codes, the operator link (docs/milestone-5-plan.md §2).
    # Off unless "true" or "1": the routes answer 404 and nothing can be enrolled.
    config.x.passkeys_enabled = ENV.fetch("RUNOUT_PASSKEYS_ENABLED", "false")

    # Ongoing synchronisation (HistoryImport::Sync, docs/milestone-2-plan.md §5.2). The recurring
    # tick (config/recurring.yml) starts whichever kind is due; these say how often each is due.
    config.x.history_sync = {
      sync_every: ENV.fetch("SYNC_EVERY_MINUTES", 30).to_i.minutes,            # recent plays
      catch_up_every: ENV.fetch("SYNC_CATCH_UP_EVERY_HOURS", 24).to_i.hours,   # back-dated plays
      catch_up_span: ENV.fetch("SYNC_CATCH_UP_DAYS", 14).to_i.days,
      reconcile_every: ENV.fetch("SYNC_RECONCILE_EVERY_DAYS", 7).to_i.days,    # monthly count comparison
      lookback: ENV.fetch("SYNC_LOOKBACK_HOURS", 24).to_i.hours,               # rechecked by every sync
      settle: ENV.fetch("SYNC_SETTLE_MINUTES", 15).to_i.minutes,               # not fetched yet: still arriving
      rearm_after: ENV.fetch("SYNC_REARM_AFTER_HOURS", 24).to_i.hours,         # a period that gave up is tried again
      fresh_within: ENV.fetch("SYNC_FRESH_DAYS", 30).to_i.days                 # a verified month counts as current
    }

    # Scrobble timestamps are stored and compared in UTC; reporting timezones are applied in queries.
    config.time_zone = "UTC"
    config.active_record.default_timezone = :utc
  end
end
