require "test_helper"

class RateLimitStoreTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @store = Runout::RateLimitStore::Postgres.new(namespace: "rate-limit-test")
    @key = "rate-limit:api/recovery_auth:192.0.2.1:#{SecureRandom.hex(8)}"
    @other_key = "#{@key}:other"
  end

  teardown do
    RateLimitCounter.where(key_digest: [ digest(@key), digest(@other_key) ]).delete_all
  end

  test "increments within a fixed window and resets after expiry" do
    assert_equal 2, @store.increment(@key, 2, expires_in: 1.hour)
    counter = RateLimitCounter.find(digest(@key))
    expiry = counter.expires_at

    assert_equal 3, @store.increment(@key, expires_in: 2.hours)
    assert_equal expiry, counter.reload.expires_at

    counter.update!(expires_at: 1.minute.ago)
    assert_equal 4, @store.increment(@key, 4, expires_in: 1.hour)
    assert_operator counter.reload.expires_at, :>, Time.current
  end

  test "separate keys have independent counters keyed by HMAC" do
    assert_equal 1, @store.increment(@key, expires_in: 1.hour)
    assert_equal 2, @store.increment(@key, expires_in: 1.hour)
    assert_equal 1, @store.increment(@other_key, expires_in: 1.hour)

    assert_equal 2, RateLimitCounter.find(digest(@key)).count
    assert_equal 1, RateLimitCounter.find(digest(@other_key)).count
    assert_not RateLimitCounter.exists?(key_digest: @key)
  end

  test "requires expires_in" do
    assert_raises(ArgumentError) { @store.increment(@key) }
  end

  test "concurrent increments return each count exactly once" do
    ready = Queue.new
    start = Queue.new
    threads = Array.new(10) do
      Thread.new do
        ready << true
        start.pop
        ActiveRecord::Base.connection_pool.with_connection do
          Array.new(20) { @store.increment(@key, expires_in: 1.hour) }
        end
      end
    end
    10.times { ready.pop }
    10.times { start << true }

    assert_equal (1..200).to_a, threads.flat_map(&:value).sort
    assert_equal 200, RateLimitCounter.find(digest(@key)).count
  end

  test "forked processes share the same counters" do
    skip "fork is unavailable on this platform" unless Process.respond_to?(:fork)

    db_config = ActiveRecord::Base.connection_db_config
    ActiveRecord::Base.connection_pool.disconnect!
    processes = Array.new(4) do
      Process.fork do
        ActiveRecord::Base.establish_connection(db_config)
        25.times { @store.increment(@key, expires_in: 1.hour) }
      end
    end

    statuses = processes.map { |pid| Process.wait2(pid).last }
    assert statuses.all?(&:success?), "child exit statuses: #{statuses.map(&:to_s).join(', ')}"
    assert_equal 100, RateLimitCounter.find(digest(@key)).count
  end

  test "a new store and database connection continue the existing window" do
    assert_equal 1, @store.increment(@key, expires_in: 1.hour)
    ActiveRecord::Base.connection_pool.disconnect!

    store = Runout::RateLimitStore::Postgres.new(namespace: "rate-limit-test")
    assert_equal 2, store.increment(@key, expires_in: 1.hour)
  end

  private

  def digest(key)
    secret = Rails.application.key_generator.generate_key("runout rate limit counters", 32)
    OpenSSL::HMAC.digest("SHA256", secret, "rate-limit-test:#{key}")
  end
end
