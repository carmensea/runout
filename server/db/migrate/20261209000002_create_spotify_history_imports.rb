class CreateSpotifyHistoryImports < ActiveRecord::Migration[8.1]
  def up
    swap_constraints(include_history: true)

    create_table :file_imports do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :listening_source, null: false, foreign_key: { on_delete: :cascade }
      t.string :provider, null: false
      t.string :state, null: false
      t.text :original_filename, null: false
      t.bigint :byte_size, null: false
      t.text :sha256, null: false
      t.jsonb :counts, null: false, default: {}
      t.string :error_code
      t.datetime :started_at
      t.datetime :finished_at
      t.timestamps

      t.index %i[user_id provider sha256], unique: true
      t.check_constraint "provider::text IN ('spotify_history')", name: "file_imports_provider"
      t.check_constraint "state::text IN ('received', 'parsing', 'done', 'failed')", name: "file_imports_state"
      t.check_constraint "char_length(original_filename) <= 255", name: "file_imports_filename_length"
    end
    add_reference :listening_observations, :file_import, foreign_key: { on_delete: :nullify }
    add_column :listening_sources, :public_data_acknowledged_at, :timestamptz
  end

  def down
    swap_constraints(include_history: false)
    remove_column :listening_sources, :public_data_acknowledged_at
    remove_reference :listening_observations, :file_import, foreign_key: true
    drop_table :file_imports
  end

  private

  def swap_constraints(include_history:)
    providers = %w[spotify listenbrainz navidrome lastfm]
    sources = %w[lastfm spotify listenbrainz navidrome]
    swap_constraint(:listening_sources, :provider, providers, include_history:)
    swap_constraint(:listening_observations, :provider, providers, include_history:)
    swap_constraint(:scrobbles, :source, sources, include_history:)
  end

  def swap_constraint(table, column, values, include_history:)
    name = "#{table}_#{column}"
    values = values + [ "spotify_history" ] if include_history
    remove_check_constraint table, name: name
    add_check_constraint table, "#{column}::text IN (#{values.map { |value| connection.quote(value) }.join(', ')})", name: name
  end
end
