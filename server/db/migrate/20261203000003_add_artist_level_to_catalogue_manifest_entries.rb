# Identity manifests reconcile artists too (docs/navidrome-plan.md §1.10): an entry's level can be
# artist. Reversible while no artist entry exists.
class AddArtistLevelToCatalogueManifestEntries < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :catalogue_manifest_entries, name: "catalogue_manifest_entries_level"
    add_check_constraint :catalogue_manifest_entries, "level::text IN ('artist', 'album', 'track')", name: "catalogue_manifest_entries_level"
  end

  def down
    remove_check_constraint :catalogue_manifest_entries, name: "catalogue_manifest_entries_level"
    add_check_constraint :catalogue_manifest_entries, "level::text IN ('track', 'album')", name: "catalogue_manifest_entries_level"
  end
end
