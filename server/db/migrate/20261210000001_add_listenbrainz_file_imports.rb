class AddListenbrainzFileImports < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :file_imports, name: "file_imports_provider"
    add_check_constraint :file_imports, "provider::text IN ('spotify_history', 'listenbrainz')", name: "file_imports_provider"

    remove_index :listening_observations, name: "index_listening_observations_one_per_provider"
    add_index :listening_observations, %i[scrobble_id provider], unique: true,
              where: "scrobble_id IS NOT NULL AND provider::text <> 'listenbrainz'", name: "index_listening_observations_one_per_provider"
    add_index :listening_observations, %i[scrobble_id listening_source_id], unique: true,
              where: "scrobble_id IS NOT NULL AND provider::text = 'listenbrainz'", name: "index_listening_observations_one_per_source"

    create_table :file_import_attestations do |t|
      t.references :file_import, null: false, foreign_key: { on_delete: :cascade }
      t.references :listening_observation, null: false, foreign_key: { on_delete: :cascade }
      t.index %i[file_import_id listening_observation_id], unique: true, name: "index_file_import_attestations_identity"
    end

    execute <<~SQL
      INSERT INTO file_import_attestations (file_import_id, listening_observation_id)
      SELECT file_import_id, id FROM listening_observations WHERE file_import_id IS NOT NULL
    SQL
  end

  def down
    drop_table :file_import_attestations
    remove_index :listening_observations, name: "index_listening_observations_one_per_source"
    remove_index :listening_observations, name: "index_listening_observations_one_per_provider"
    add_index :listening_observations, %i[scrobble_id provider], unique: true,
              where: "scrobble_id IS NOT NULL", name: "index_listening_observations_one_per_provider"
    remove_check_constraint :file_imports, name: "file_imports_provider"
    add_check_constraint :file_imports, "provider::text IN ('spotify_history')", name: "file_imports_provider"
  end
end
