require "test_helper"

class RateLimitCountersCleanupJobTest < ActiveJob::TestCase
  test "deletes only counters that expired more than one hour ago" do
    freeze_time do
      long_expired = create_counter(61.minutes.ago)
      cutoff = create_counter(1.hour.ago)
      recently_expired = create_counter(59.minutes.ago)
      active = create_counter(1.minute.from_now)

      RateLimitCountersCleanupJob.perform_now

      assert_not RateLimitCounter.exists?(long_expired.id)
      [ cutoff, recently_expired, active ].each do |counter|
        assert RateLimitCounter.exists?(counter.id)
      end
    end
  end

  private

  def create_counter(expires_at)
    RateLimitCounter.create!(key_digest: SecureRandom.random_bytes(32), count: 1, expires_at: expires_at)
  end
end
