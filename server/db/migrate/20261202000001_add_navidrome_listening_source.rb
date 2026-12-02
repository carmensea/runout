# Navidrome as a listening source (docs/navidrome-plan.md §1). Navidrome submits plays to Runout
# through a ListenBrainz-compatible API, authenticated by a token Runout issues and keeps only as a
# digest. Every accepted request body is kept verbatim in `listen_submissions` before Navidrome is
# told "ok", then processed by a job into observations and plays through Listening::Recorder.
#
# Constraints use the `::text IN (...)` form (20261106000003). Forward-only outside test databases.
class AddNavidromeListeningSource < ActiveRecord::Migration[8.1]
  CONSTRAINTS = {
    [ :listening_sources, :listening_sources_provider, :provider ] => [ %w[spotify listenbrainz], %w[spotify listenbrainz navidrome] ],
    [ :listening_observations, :listening_observations_provider, :provider ] => [ %w[spotify listenbrainz], %w[spotify listenbrainz navidrome] ],
    [ :scrobbles, :scrobbles_source, :source ] => [ %w[lastfm spotify listenbrainz], %w[lastfm spotify listenbrainz navidrome] ]
  }.freeze

  def up
    CONSTRAINTS.each { |(table, name, column), (_, after)| swap table, name, column, after }

    # The submission token: SHA-256 of a random value shown once to the owner. Null when revoked.
    add_column :listening_sources, :ingest_token_digest, :string
    add_column :listening_sources, :token_issued_at, :datetime
    add_index :listening_sources, :ingest_token_digest, unique: true, where: "ingest_token_digest IS NOT NULL"
    # The latest "playing now" report: never a play, shown until `now_playing_until`.
    add_column :listening_sources, :now_playing, :jsonb
    add_column :listening_sources, :now_playing_at, :datetime
    add_column :listening_sources, :now_playing_until, :datetime

    create_table :listen_submissions do |t|
      t.references :listening_source, null: false, foreign_key: { on_delete: :cascade }
      t.uuid :user_id, null: false
      t.string :listen_type
      t.text :body, null: false
      t.integer :listens_count, null: false, default: 0
      t.string :state, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.datetime :next_attempt_at
      t.text :last_error
      t.jsonb :recorded, null: false, default: {}
      t.datetime :received_at, null: false
      t.datetime :processed_at
      t.timestamps
    end
    add_foreign_key :listen_submissions, :users, on_delete: :cascade
    add_index :listen_submissions, :user_id
    add_index :listen_submissions, [ :state, :next_attempt_at ]
    add_index :listen_submissions, [ :listening_source_id, :received_at ], name: "index_listen_submissions_on_source_and_received_at"
    add_check_constraint :listen_submissions, "state::text IN ('pending', 'processing', 'processed', 'failed', 'rejected')",
                         name: "listen_submissions_state"
  end

  def down
    drop_table :listen_submissions
    remove_index :listening_sources, :ingest_token_digest
    remove_column :listening_sources, :ingest_token_digest
    remove_column :listening_sources, :token_issued_at
    remove_column :listening_sources, :now_playing
    remove_column :listening_sources, :now_playing_at
    remove_column :listening_sources, :now_playing_until
    CONSTRAINTS.each { |(table, name, column), (before, _)| swap table, name, column, before }
  end

  private

  def swap(table, name, column, values)
    remove_check_constraint table, name: name
    add_check_constraint table, "#{column}::text IN (#{values.map { |v| "'#{v}'" }.join(', ')})", name: name
  end
end
