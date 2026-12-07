require "test_helper"

class SpotifyPlaylists::ReaderTest < ActiveSupport::TestCase
  include SpotifyPlaylistHelpers

  setup do
    @source = connect_spotify(User.create!(display_name: "Listener"))
    @pacer = SpotifyStubs::NullPacer.new
    account = Spotify::Account.new(client: Spotify::Client.new(pacer: @pacer))
    @reader = SpotifyPlaylists::Reader.new(@source, account: account)
  end

  test "pages listings and uses item for playlist tracks, skipping nulls and counting episodes" do
    stub_playlist_page("/me/playlists", items: [ playlist_listing("alpha") ], next: "https://untrusted.example/?offset=1")
    stub_playlist_page("/me/playlists", offset: 1, items: [ { id: "followed", name: "Followed" } ])
    first, followed = @reader.playlists
    assert_equal [ "alpha", "followed" ], [ first["id"], followed["id"] ]
    assert_equal SpotifyPlaylists::Reader::UNREADABLE, @reader.contents(followed).reason
    assert_not_requested :get, %r{spotify.com/v1/playlists/followed/items}

    stub_playlist_page("/playlists/alpha/items", items: [
      playlist_track("one").merge(track: true), nil, { item: nil, track: true }, { item: true, track: { id: "legacy" } },
      { item: { type: "episode" } }, playlist_track("ignored", is_local: true, uri: "spotify:local:one")
    ], total: 7, next: "https://api.spotify.com/v1/playlists/alpha/items?offset=6")
    stub_playlist_page("/playlists/alpha/items", offset: 6, items: [ { item: {} } ])
    result = @reader.contents(first)
    assert_equal [ 7, 1, nil ], [ result.total, result.episodes_skipped, result.reason ]
    assert_equal [ 0, 3, 5, 6 ], result.entries.pluck(:position)
    assert_equal %w[one legacy], result.entries.first(2).pluck(:spotify_item_id)
    assert_equal [ nil, nil, true, "spotify:local:one" ], result.entries.fetch(2).values_at(:spotify_item_id, :isrc, :is_local, :uri)
    assert_nil result.entries.last.fetch(:name)
    assert_not_requested :get, %r{spotify.com/v1/playlists/alpha/tracks}
  end

  test "tries playlist contents for legacy listings and owned or collaborative listings without totals" do
    stub_playlist_page("/me/playlists", items: [
      { id: "legacy", tracks: { total: 1 } },
      { id: "owned", owner: { id: @source.external_account_id } },
      { id: "shared", collaborative: true }
    ])
    playlists = @reader.playlists
    assert_equal %w[legacy owned shared], playlists.pluck("id")
    playlists.each do |playlist|
      id = playlist.fetch("id")
      request = stub_playlist_page("/playlists/#{id}/items", items: [ playlist_track(id) ])
      result = @reader.contents(playlist)
      assert_nil result.reason
      assert_equal [ id ], result.entries.pluck(:spotify_item_id)
      assert_requested request, times: 1
    end
  end

  test "liked songs uses saved track wrappers and tolerates missing access" do
    stub_playlist_page("/me/tracks", items: [ { track: { id: "saved", name: "Saved" } } ],
                          next: "https://api.spotify.com/v1/me/tracks?offset=1")
    stub_playlist_page("/me/tracks", offset: 1, items: [ { item: { id: "next" }, track: true } ])
    assert_equal %w[saved next], @reader.contents("id" => "liked").entries.pluck(:spotify_item_id)
    [ 403, 404 ].each do |status|
      stub_playlist_page("/me/tracks", status: status)
      assert_equal SpotifyPlaylists::Reader::LIKED_UNREADABLE, @reader.contents("id" => "liked").reason
    end
  end

  test "items absent from contents is unreadable and a 429 preserves Retry-After without the body" do
    listing = { "id" => "alpha", "items" => {} }
    stub_playlist_page("/playlists/alpha/items")
    assert_equal SpotifyPlaylists::Reader::UNREADABLE, @reader.contents(listing).reason

    cooled = []
    @pacer.define_singleton_method(:cool_down!) { |seconds| cooled << seconds }
    stub_playlist_page("/playlists/alpha/items", status: 429, headers: { "Retry-After" => "67" }, error: { message: "private-data" })
    error = assert_raises(Spotify::Error::RateLimited) { @reader.contents(listing) }
    assert_equal 67, error.retry_after
    assert_equal [ 67 ], cooled
    assert_not_includes error.message, "private-data"
  end

  test "the flag adds OAuth scopes while connecting still requires only recently played" do
    Rails.configuration.x.spotify_playlist_import_enabled = "false"
    assert_equal Spotify::Config::SCOPES, scopes_in_authorize_url
    enable_playlist_import("listener")
    assert_equal Spotify::Config::SCOPES + SpotifyPlaylists::Access::SCOPES, scopes_in_authorize_url
    source = connect_spotify(@source.user, scopes: Spotify::Config::SCOPES)
    assert_equal "connected", source.state
    assert SpotifyPlaylists::Access.needs_reconnect?(source)
  end

  def scopes_in_authorize_url
    Rack::Utils.parse_query(URI(Spotify::Config.authorize_url(state: "state")).query).fetch("scope").split
  end
end
