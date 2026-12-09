# Queues pending and failed ListenBrainz-compatible submissions and releases stale worker claims.
# Each provider's stored submissions wait while its ingestion switch is off.
class NavidromeSweepJob < ApplicationJob
  queue_as :default

  limits_concurrency to: 1, key: "navidrome-sweep", duration: 5.minutes, on_conflict: :discard

  def perform
    %w[navidrome scrobbler].each do |provider|
      next unless ListeningStorage.enabled?(provider)

      queued = Navidrome::Ingest.new.sweep!(provider: provider)
      Rails.logger.info("NavidromeSweepJob: queued #{queued.size}") if queued.any?
    end
  end
end
