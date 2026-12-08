module Runout
  module RateLimitStore
    # Counters are per Puma process and reset on deploy. Analytics entries use Rails.cache.
    STORE = ActiveSupport::Cache::MemoryStore.new(size: 2.megabytes)
  end
end
