class CreateRateLimitCounters < ActiveRecord::Migration[8.1]
  def change
    create_table :rate_limit_counters, id: :binary, primary_key: :key_digest do |t|
      t.integer :count, null: false
      t.timestamptz :expires_at, null: false
      t.index :expires_at
    end
  end
end
