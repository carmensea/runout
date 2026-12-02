# Processes one stored Navidrome submission into observations and plays (Navidrome::Ingest#process!).
# Queued on receipt; anything this misses, or that fails, is queued again by NavidromeSweepJob.
class NavidromeSubmissionJob < ApplicationJob
  queue_as :default

  limits_concurrency to: 1, key: ->(submission_id, **) { "navidrome-submission-#{submission_id}" }, duration: 15.minutes, on_conflict: :discard

  def perform(submission_id, force: false)
    outcome = Navidrome::Ingest.new.process!(submission_id, force: force)
    Rails.logger.info("NavidromeSubmissionJob #{submission_id}: #{outcome}")
  end
end
