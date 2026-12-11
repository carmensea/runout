require "active_support/core_ext/integer/time"

Rails.application.configure do
  # Settings specified here will take precedence over those in config/application.rb.

  # Code is not reloaded between requests.
  config.enable_reloading = false

  # Eager load code on boot for better performance and memory savings (ignored by Rake tasks).
  config.eager_load = true

  # Full error reports are disabled.
  config.consider_all_requests_local = false

  # Cache assets for far-future expiry since they are all digest stamped.
  config.public_file_server.headers = { "cache-control" => "public, max-age=#{1.year.to_i}" }

  # Enable serving of images, stylesheets, and JavaScripts from an asset server.
  # config.asset_host = "http://assets.example.com"

  # Assume all access to the app is happening through a SSL-terminating reverse proxy.
  config.assume_ssl = true

  # Force all access to the app over SSL, use Strict-Transport-Security, and use secure cookies.
  config.force_ssl = true

  if ENV["RUNOUT_LOCAL_HTTP"] == "true"
    local_origins = config.x.app_origins
    unless !Runout.hosted? && local_origins.first&.match?(%r{\Ahttp://localhost(?::\d+)?\z}) &&
        local_origins.drop(1).all? { |origin| origin.match?(%r{\Ahttp://127\.0\.0\.1(?::\d+)?\z}) }
      raise ArgumentError, "RUNOUT_LOCAL_HTTP requires personal mode and an HTTP localhost origin"
    end

    # Match the browser's Origin header when the published port is 80.
    config.x.app_origins = local_origins.map { |origin| URI(origin).to_s }
    config.x.app_origin = config.x.app_origins.first
    config.assume_ssl = false
    config.force_ssl = false
  end

  # Skip http-to-https redirect for the default health check endpoint.
  # config.ssl_options = { redirect: { exclude: ->(request) { request.path == "/up" } } }

  # Log to STDOUT with the current request id as a default log tag.
  config.log_tags = [ :request_id ]
  config.logger   = ActiveSupport::TaggedLogging.logger(STDOUT)

  # Change to "debug" to log everything (including potentially personally-identifiable information!).
  config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")

  # Prevent health checks from clogging up the logs.
  config.silence_healthcheck_path = "/up"

  # Don't log any deprecations.
  config.active_support.report_deprecations = false

  config.cache_store = :memory_store, { size: 64 * 1024 * 1024 }

  # Replace the default in-process and non-durable queuing backend for Active Job.
  config.active_job.queue_adapter = :solid_queue
  config.solid_queue.connects_to = { database: { writing: :queue } }
  # On deploy, give a running job time to finish its current request before the process stops.
  # A job that doesn't finish is released and redelivered; import steps resume where they were.
  # Keep this below the platform's shutdown grace period (RAILWAY_DEPLOYMENT_DRAINING_SECONDS: 30).
  config.solid_queue.shutdown_timeout = ENV.fetch("SOLID_QUEUE_SHUTDOWN_TIMEOUT", 25).to_i.seconds

  # Enable locale fallbacks for I18n (makes lookups for any locale fall back to
  # the I18n.default_locale when a translation cannot be found).
  config.i18n.fallbacks = true

  # Do not dump schema after migrations.
  config.active_record.dump_schema_after_migration = false

  # Only use :id for inspections in production.
  config.active_record.attributes_for_inspect = [ :id ]

  # Enable DNS rebinding protection and other `Host` header attacks.
  # Only answer for the app's own host. Exempt, by exact path (Runout::Origins.host_check_exempt?):
  # the health check, so Railway can reach it directly, and the two token-authenticated endpoints
  # Navidrome reaches over the private network under an internal name (docs/navidrome-plan.md §1.6).
  config.hosts = Runout::Origins.hosts
  config.host_authorization = { exclude: ->(request) { Runout::Origins.host_check_exempt?(request) } }

  # The ListenBrainz-compatible API answers only under internal names, never under a browser origin
  # such as the public domain (ListenbrainzApiController#refuse_browser_hosts).
  config.x.listenbrainz_api_internal_only = true
end
