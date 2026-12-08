class ScopeCatalogueManifestIdentityToUsers < ActiveRecord::Migration[8.1]
  OLD_INDEX = "index_catalogue_manifest_entries_identity".freeze
  USER_INDEX = "index_catalogue_manifest_entries_user_identity".freeze
  IDENTITY = %i[row_key level name_variant_id].freeze

  def up
    add_index :catalogue_manifest_entries, [ :user_id, *IDENTITY ], unique: true, name: USER_INDEX
    remove_index :catalogue_manifest_entries, name: OLD_INDEX
  end

  def down
    add_index :catalogue_manifest_entries, IDENTITY, unique: true, name: OLD_INDEX
    remove_index :catalogue_manifest_entries, name: USER_INDEX
  end
end
