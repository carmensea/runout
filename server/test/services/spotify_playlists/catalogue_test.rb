require "test_helper"

class SpotifyPlaylists::CatalogueTest < ActiveSupport::TestCase
  include SpotifyPlaylistHelpers

  setup do
    @user = User.create!(display_name: "Listener")
    @source = connect_spotify(@user)
    account = Spotify::Account.new(client: Spotify::Client.new(pacer: SpotifyStubs::NullPacer.new))
    @catalogue = SpotifyPlaylists::Catalogue.new(@source, reader: SpotifyPlaylists::Reader.new(@source, account: account))
    stub_playlist_page("/me/tracks", status: 403)
  end

  test "deduplicates songs, skips complete snapshots, replaces changed snapshots and marks removed playlists" do
    stub_playlist_page("/me/playlists", items: [ playlist_listing("a"), playlist_listing("b") ])
    original = stub_playlist_page("/playlists/a/items", items: [ playlist_track("one"), playlist_track("one"), playlist_track("two") ])
    stub_playlist_page("/playlists/b/items", items: [ playlist_track("one") ])
    @catalogue.import!
    a = SpotifyPlaylist.find_by!(spotify_id: "a")
    b = SpotifyPlaylist.find_by!(spotify_id: "b")
    assert_equal [ 0, 1, 2 ], a.entries.pluck(:position)
    assert_equal [ "one", "one", "two" ], a.entries.pluck(:spotify_item_id)
    assert_equal a.entries.first.spotify_track_id, b.entries.first.spotify_track_id
    assert_equal 2, SpotifyTrack.where(user: @user).count
    assert_equal "unreadable", SpotifyPlaylist.find_by!(spotify_id: "liked").status

    ids = a.entries.pluck(:id)
    @catalogue.import!
    assert_requested original, times: 1
    assert_equal ids, a.entries.reload.pluck(:id)

    stub_playlist_page("/me/playlists", items: [ playlist_listing("a", snapshot: "second") ])
    stub_playlist_page("/playlists/a/items", items: [ playlist_track("three") ])
    @catalogue.import!
    assert_equal [ "three" ], a.reload.entries.pluck(:spotify_item_id)
    assert_equal "second", a.snapshot_id
    assert b.reload.removed_at
    assert_equal [ "one" ], b.entries.pluck(:spotify_item_id)
    assert_equal [ "three" ], SpotifyTrack.in_current_playlists(@user).pluck(:spotify_track_id)
  end

  test "normalizes local artist and title across playlists" do
    stub_playlist_page("/me/playlists", items: [ playlist_listing("a"), playlist_listing("b") ])
    stub_playlist_page("/playlists/a/items", items: [ playlist_track("local1", is_local: true, name: "A Song!") ])
    stub_playlist_page("/playlists/b/items", items: [ playlist_track("local2", is_local: true, name: "A SONG") ])
    @catalogue.import!
    assert_equal 2, SpotifyPlaylistEntry.count
    assert_equal [ nil, nil, "no_isrc" ], SpotifyTrack.sole.values_at(:spotify_track_id, :isrc, :mbid_status)
  end
end
