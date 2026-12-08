require "openssl"

module Runout
  module RateLimitStore
    class Postgres < ActiveSupport::Cache::Store
      # clock_timestamp(), not now(): now() is fixed for a whole transaction.
      INCREMENT_SQL = <<~SQL.freeze
        INSERT INTO rate_limit_counters (key_digest, count, expires_at)
        VALUES (decode(:digest, 'hex'), :amount, clock_timestamp() + :ttl * INTERVAL '1 second')
        ON CONFLICT (key_digest) DO UPDATE SET
          count = CASE WHEN rate_limit_counters.expires_at <= clock_timestamp()
            THEN EXCLUDED.count ELSE rate_limit_counters.count + EXCLUDED.count END,
          expires_at = CASE WHEN rate_limit_counters.expires_at <= clock_timestamp()
            THEN EXCLUDED.expires_at ELSE rate_limit_counters.expires_at END
        RETURNING count
      SQL

      def increment(name, amount = 1, **options)
        expires_in = options[:expires_in]
        raise ArgumentError, "expires_in is required" if expires_in.nil?

        key = expand_and_namespace_key(name, self.options.merge(options))
        secret = Rails.application.key_generator.generate_key("runout rate limit counters", 32)
        digest = OpenSSL::HMAC.hexdigest("SHA256", secret, key)
        sql = ActiveRecord::Base.sanitize_sql_array([
          INCREMENT_SQL, { digest: digest, amount: Integer(amount), ttl: Float(expires_in) }
        ])

        # Let database errors fail the request so sign-in and connection limits stay enforced.
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          connection.exec_query(sql, "Rate limit increment").rows.first.first
        end
      end

      # Action Controller's rate limiter only calls increment.
      def read(...) = raise(NotImplementedError)
      def write(...) = raise(NotImplementedError)
      def delete(...) = raise(NotImplementedError)
      def decrement(...) = raise(NotImplementedError)
    end

    STORE = Postgres.new
  end
end
