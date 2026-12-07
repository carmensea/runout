class CreateSpotifyPlaylistImports < ActiveRecord::Migration[8.1]
  def change
    create_table :spotify_playlists do |t|
      t.uuid "user_id", null: false
      t.bigint "listening_source_id", null: false
      t.text "spotify_id", null: false
      t.text "name"
      t.text "description"
      t.text "owner_name"
      t.boolean "owned", default: false, null: false
      t.boolean "collaborative", default: false, null: false
      t.text "snapshot_id"
      t.string "status", null: false
      t.text "unreadable_reason"
      t.integer "tracks_total"
      t.integer "position", null: false
      t.integer "episodes_skipped", default: 0, null: false
      t.datetime "imported_at"
      t.datetime "removed_at"
      t.timestamps
      t.index [ "listening_source_id" ], name: "index_spotify_playlists_on_listening_source_id"
      t.index [ "user_id", "removed_at", "position" ], name: "spotify_playlists_current_order"
      t.index [ "user_id", "spotify_id" ], name: "index_spotify_playlists_on_user_id_and_spotify_id", unique: true
    end

    create_table :spotify_tracks do |t|
      t.uuid "user_id", null: false
      t.text "spotify_track_key", null: false
      t.text "spotify_track_id"
      t.text "isrc"
      t.text "name"
      t.text "artist_names", default: [], null: false, array: true
      t.text "album_name"
      t.integer "duration_ms"
      t.text "recording_mbid"
      t.jsonb "candidate_mbids", default: [], null: false
      t.string "mbid_status", default: "pending", null: false
      t.datetime "mbid_checked_at"
      t.string "library_status", default: "unknown", null: false
      t.text "library_song_id"
      t.string "library_match"
      t.datetime "library_checked_at"
      t.timestamps
      t.index [ "user_id", "mbid_status", "mbid_checked_at" ], name: "spotify_tracks_mbid_work"
      t.index [ "user_id", "spotify_track_key" ], name: "index_spotify_tracks_on_user_id_and_spotify_track_key", unique: true
    end

    create_table :spotify_playlist_entries do |t|
      t.bigint "spotify_playlist_id", null: false
      t.bigint "spotify_track_id", null: false
      t.integer "position", null: false
      t.text "spotify_item_id"
      t.text "name"
      t.text "artist_names", default: [], null: false, array: true
      t.text "album_name"
      t.integer "duration_ms"
      t.text "isrc"
      t.boolean "is_local", default: false, null: false
      t.text "uri"
      t.datetime "added_at"
      t.text "spotify_track_key", null: false
      t.timestamps
      t.index [ "spotify_playlist_id", "position" ], name: "spotify_playlist_entries_position", unique: true
      t.index [ "spotify_track_id" ], name: "index_spotify_playlist_entries_on_spotify_track_id"
    end

    create_table :spotify_playlist_imports do |t|
      t.uuid "user_id", null: false
      t.string "state", default: "queued", null: false
      t.datetime "started_at"
      t.datetime "finished_at"
      t.datetime "catalogue_imported_at"
      t.datetime "retry_at"
      t.jsonb "counts", default: {}, null: false
      t.text "last_error"
      t.timestamps
      t.index [ "user_id", "created_at" ], name: "index_spotify_playlist_imports_on_user_id_and_created_at"
      t.index [ "user_id" ], name: "spotify_playlist_imports_active_user", unique: true, where: "state::text = ANY (ARRAY['queued'::text, 'running'::text])"
    end

    add_foreign_key "spotify_playlist_entries", "spotify_playlists", on_delete: :cascade
    add_foreign_key "spotify_playlist_entries", "spotify_tracks", on_delete: :cascade
    add_foreign_key "spotify_playlist_imports", "users", on_delete: :cascade
    add_foreign_key "spotify_playlists", "listening_sources", on_delete: :cascade
    add_foreign_key "spotify_playlists", "users", on_delete: :cascade
    add_foreign_key "spotify_tracks", "users", on_delete: :cascade
  end
end
