require "test_helper"
require "csv"

class SpotifyPlaylistsApiTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include SpotifyPlaylistHelpers

  PATH = "/api/spotify_playlists"

  setup do
    sign_in_via_lastfm(username: "listener")
    @user = User.sole
  end

  test "an account feature grants playlist access with an empty allowlist and requires the global switch" do
    @user.update!(features: [ "spotify_playlists" ])
    enable_playlist_import
    get "/api/spotify_playlists"
    assert_response :ok

    Rails.configuration.x.spotify_playlist_import_enabled = "false"
    get "/api/spotify_playlists"
    assert_response :not_found
  end

  test "absent behind the flag or allowlist on all endpoints" do
    [ [ "false", [ "listener" ] ], [ "true", [] ], [ "true", [ "someone_else" ] ] ].each do |enabled, names|
      Rails.configuration.x.spotify_playlist_import_enabled = enabled
      Rails.configuration.x.spotify_playlist_import_allowed_usernames = names
      [ "", "/1", "/status", "/missing", "/missing.csv" ].each do |suffix|
        get "#{PATH}#{suffix}"
        assert_response :not_found
      end
      start_import
      assert_response :not_found
    end
    assert_no_enqueued_jobs
  end

  test "one active run, missing scopes request reconnect, stale running rows are retired on the next attempt" do
    enable_playlist_import(" LISTENER ")
    connect_spotify(@user, scopes: Spotify::Config::SCOPES)
    assert_enqueued_jobs(1, only: SpotifyPlaylistImportJob) { start_import }
    assert_response :accepted
    id = response.parsed_body.fetch("id")
    start_import
    assert_response :conflict
    assert_equal id, response.parsed_body.fetch("id")

    SpotifyPlaylistImportJob.perform_now(id)
    with_navidrome do
      get "#{PATH}/status"
    end
    assert_response :ok
    assert_equal "needs_reconnect", response.parsed_body.dig("run", "state")
    assert_equal true, response.parsed_body.fetch("needs_reconnect")
    assert_equal "Navidrome library not connected", response.parsed_body.fetch("navidrome_message")
    assert_not_requested :get, %r{api.spotify.com/v1/me/playlists}

    stale = SpotifyPlaylistImport.create!(user: @user, state: "running", started_at: 3.hours.ago, updated_at: 3.hours.ago)
    start_import
    assert_response :accepted
    assert_equal "failed", stale.reload.state
  end

  test "details keep positions and missing placeholders; missing JSON and CSV are distinct, scoped, and sorted" do
    enable_playlist_import("listener")
    source = connect_spotify(@user)
    first = make_playlist(source, "a", "First; list", 0)
    second = make_playlist(source, "b", "Second", 1)
    removed = make_playlist(source, "past", "Old playlist", 2)
    removed.update!(removed_at: Time.current)
    unknown = make_track(@user, "unknown", "Unknown", "A Artist", library_status: "unknown")
    shared = make_track(@user, "shared", 'A "Song", é', "Z Artist", recording_mbid: "recording", mbid_status: "found")
    single = make_track(@user, "single", "First Alphabetically", "A Artist")
    make_entry(first, shared, 0)
    make_entry(first, shared, 1)
    make_entry(first, unknown, 3)
    make_entry(second, single, 0)
    make_entry(second, shared, 1)
    make_entry(removed, single, 0)
    other_user = User.create!(display_name: "Another listener")
    other_playlist = make_playlist(connect_spotify(other_user, id: "other-spotify"), "other", "Private", 0)
    make_entry(other_playlist, make_track(other_user, "other", "Private Song", "Artist"), 0)

    get "#{PATH}/#{other_playlist.id}"
    assert_response :not_found
    get PATH
    assert_equal [ first.id, second.id ], response.parsed_body.fetch("playlists").pluck("id")
    assert_equal [ 3, 2, 1 ], response.parsed_body.fetch("playlists").first.values_at("entry_count", "missing_count", "unknown_count")

    get "#{PATH}/#{first.id}"
    entries = response.parsed_body.fetch("entries")
    assert_equal [ 0, 1, 3 ], entries.pluck("position")
    assert_equal [ "missing", "missing", "unknown" ], entries.pluck("library_status")

    get "#{PATH}/missing"
    list = response.parsed_body
    assert_equal 1, list.fetch("unknown")
    assert_equal [ shared.name, single.name ], list.fetch("songs").pluck("title")
    assert_equal [ 2, 1 ], list.fetch("songs").pluck("playlist_count")
    assert_equal "First; list; Second", list.fetch("songs").first.fetch("playlists")

    get "#{PATH}/missing.csv"
    assert_response :ok
    assert_equal "text/csv", response.media_type
    assert_equal "1", response.headers["X-Unknown-Count"]
    assert_includes response.body, "\r\n"
    csv = CSV.parse(response.body, headers: true)
    assert_equal %w[title artists album duration isrc recording_mbid mbid_status musicbrainz_url spotify_url playlists playlist_count], csv.headers
    assert_equal [ shared.name, single.name ], csv["title"]
    assert_equal [ "2", "1" ], csv["playlist_count"]
    assert_equal "https://musicbrainz.org/recording/recording", csv.first["musicbrainz_url"]
    assert_equal "https://open.spotify.com/track/shared", csv.first["spotify_url"]
  end

  def start_import = post("#{PATH}/import", headers: same_origin_headers, as: :json)

  def make_playlist(source, id, name, position)
    SpotifyPlaylist.create!(user: source.user, listening_source: source, spotify_id: id, name: name, position: position, status: "readable")
  end

  def make_track(user, id, title, artist, **attributes)
    SpotifyTrack.create!({ user: user, spotify_track_key: "spotify:#{id}", spotify_track_id: id, name: title,
                          artist_names: [ artist ], library_status: "missing" }.merge(attributes))
  end

  def make_entry(playlist, track, position)
    playlist.entries.create!(spotify_track: track, spotify_track_key: track.spotify_track_key, name: track.name, position: position)
  end
end
