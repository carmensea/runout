require "test_helper"

class SpotifyPlaylists::LibraryCheckTest < ActiveSupport::TestCase
  include SpotifyPlaylistHelpers

  setup do
    @user = User.create!(display_name: "Listener")
    @tracks = SpotifyTrack.where(user: @user)
  end

  test "pages the complete library and matches MBID, ISRC array or string, then name and duration" do
    mbid = track("mbid", isrc: "A1", recording_mbid: "one")
    array = track("array", isrc: "A1")
    string = track("string", isrc: "S1")
    name = track("name", artist_names: %w[Band Guest], name: "Don't Leave!", duration_ms: 199_000)
    missing = track("missing", artist_names: %w[Band Guest], name: "Don't Leave!", duration_ms: 210_001)
    first = [
      { id: "array-song", isrc: %w[OTHER A1] },
      { id: "tagged", musicBrainzId: "one" },
      { id: "string-song", isrc: "s1" }
    ] + Array.new(497) { |i| { id: "filler-#{i}" } }
    second = [ { id: "name-song", artist: "Band & Guest", title: "DON’T LEAVE", duration: 204 } ]
    with_library do
      first_page = stub_search(0, first)
      second_page = stub_search(500, second)
      assert_nil SpotifyPlaylists::LibraryCheck.new.check!(@tracks)
      assert_requested first_page
      assert_requested second_page
    end
    assert_equal [ "present", "mbid", "tagged" ], status(mbid)
    assert_equal [ "present", "isrc", "array-song" ], status(array)
    assert_equal [ "present", "isrc", "string-song" ], status(string)
    assert_equal [ "present", "name", "name-song" ], status(name)
    assert_equal [ "missing", nil, nil ], status(missing)
  end

  test "unset settings leave songs unknown without any request" do
    song = track("one", library_status: "present", library_song_id: "old", library_match: "mbid")
    with_navidrome do
      assert_not Navidrome::SubsonicClient.configured?
      assert_nil SpotifyPlaylists::LibraryCheck.new.check!(@tracks)
    end
    assert_equal [ "unknown", nil, nil ], status(song)
    assert_not_requested :get, %r{navidrome.test}
  end

  test "a library error leaves no partial results and does not expose auth parameters" do
    song = track("one", library_status: "present")
    with_library do
      stub_search(0, [], body: { "subsonic-response" => { status: "failed", error: { message: "secret-password or token" } } })
      out, err = capture_io { @error = SpotifyPlaylists::LibraryCheck.new.check!(@tracks) }
      assert_empty out
      assert_empty err
      assert_equal "Navidrome library request was rejected", @error

      stub_request(:get, %r{navidrome.test:4533/rest/search3.view}).to_raise(IOError.new("secret-password"))
      error = assert_raises(Navidrome::SubsonicClient::Unavailable) { Navidrome::SubsonicClient.new.each_song.to_a }
      assert_nil error.cause
      assert_not_includes error.full_message, "secret-password"
    end
    assert_equal "unknown", song.reload.library_status
  end

  def with_library(&block)
    with_navidrome(url: "http://navidrome.test:4533", user: "reader", password: "secret-password", &block)
  end

  def stub_search(offset, songs, body: { "subsonic-response" => { status: "ok", searchResult3: { song: songs } } })
    stub_request(:get, %r{\Ahttp://navidrome\.test:4533/rest/search3\.view\?}).with do |request|
      params = Rack::Utils.parse_query(request.uri.query)
      salt = params["s"]
      salt&.match?(/\A[0-9a-f]{32}\z/) && params == {
        "query" => "", "songCount" => "500", "songOffset" => offset.to_s, "artistCount" => "0", "albumCount" => "0",
        "u" => "reader", "t" => Digest::MD5.hexdigest("secret-password#{salt}"), "s" => salt, "v" => "1.16.1", "c" => "runout", "f" => "json"
      }
    end.to_return(body: body.to_json)
  end

  def track(key, **attributes)
    @tracks.create!(spotify_track_key: "spotify:#{key}", **attributes)
  end

  def status(track)
    track.reload.values_at(:library_status, :library_match, :library_song_id)
  end
end
