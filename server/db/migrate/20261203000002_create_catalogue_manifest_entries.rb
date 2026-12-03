# Catalogue links changed by an identity manifest from the library pipeline (Catalogue::Manifest;
# docs/navidrome-plan.md §1.10). One row per variant and level the manifest moved: what it pointed at
# before, what it points at now, the manifest row as received, and whether it was reverted. Plays are
# never touched; these rows make every change traceable and reversible.
class CreateCatalogueManifestEntries < ActiveRecord::Migration[8.1]
  def change
    create_table :catalogue_manifest_entries do |t|
      t.uuid :user_id, null: false
      t.string :row_key, null: false             # SHA-256 of the manifest row, canonical JSON
      t.text :batch
      t.text :manifest_name                      # the file's name, for the report
      t.integer :line_number
      t.jsonb :row, null: false                  # the manifest row as received
      t.string :level, null: false               # track or album
      t.references :name_variant, null: false, foreign_key: true
      t.bigint :previous_id                      # what the variant linked to at this level before
      t.string :previous_match
      t.bigint :target_id, null: false
      t.boolean :created_target, null: false, default: false
      t.string :state, null: false, default: "applied"
      t.datetime :applied_at, null: false
      t.uuid :applied_by_id
      t.datetime :reverted_at
      t.uuid :reverted_by_id
      t.timestamps
    end
    add_foreign_key :catalogue_manifest_entries, :users, on_delete: :cascade
    add_index :catalogue_manifest_entries, :user_id
    add_index :catalogue_manifest_entries, :batch
    add_index :catalogue_manifest_entries, [ :row_key, :level, :name_variant_id ], unique: true, name: "index_catalogue_manifest_entries_identity"
    add_check_constraint :catalogue_manifest_entries, "level::text IN ('track', 'album')", name: "catalogue_manifest_entries_level"
    add_check_constraint :catalogue_manifest_entries, "state::text IN ('applied', 'reverted')", name: "catalogue_manifest_entries_state"
  end
end
