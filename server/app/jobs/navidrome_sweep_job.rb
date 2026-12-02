# The recurring Navidrome tick (Navidrome::Ingest#sweep!): submissions still pending a minute after
# they arrived, failed ones whose retry is due, and claims left by a stopped worker are queued again.
# Does nothing while NAVIDROME_INGESTION_ENABLED is off; stored submissions wait.
class NavidromeSweepJob < ApplicationJob
  queue_as :default

  limits_concurrency to: 1, key: "navidrome-sweep", duration: 5.minutes, on_conflict: :discard

  def perform
    return unless ListeningStorage.enabled?("navidrome")

    queued = Navidrome::Ingest.new.sweep!
    Rails.logger.info("NavidromeSweepJob: queued #{queued.size}") if queued.any?
  end
end
