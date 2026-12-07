class CreateArtistStats < ActiveRecord::Migration[8.1]
  def change
    create_table :artist_stats do |t|
      t.references :user, type: :uuid, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.string :artist_key, null: false
      t.jsonb :payload, null: false
      t.string :timezone, null: false
      t.bigint :plays_count, null: false
      t.bigint :max_scrobble_id, null: false
      t.datetime :max_removed_at
      t.string :catalogue_version, null: false
      t.string :plays_version, null: false
      t.bigint :name_variant_ids, array: true, default: [], null: false
      t.datetime :computed_at, null: false

      t.index [ :user_id, :artist_key ], unique: true
    end

    add_column :users, :artist_stats_refreshed_at, :datetime
  end
end
