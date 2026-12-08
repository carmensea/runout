class RateLimitCountersCleanupJob < ApplicationJob
  queue_as :default

  def perform
    RateLimitCounter.where(expires_at: ...1.hour.ago).in_batches(of: 10_000).delete_all
  end
end
