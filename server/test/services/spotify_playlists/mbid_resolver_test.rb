require "test_helper"

class SpotifyPlaylists::MbidResolverTest < ActiveSupport::TestCase
  setup do
    @user = User.create!(display_name: "Listener")
    @track = SpotifyTrack.create!(user: @user, spotify_track_key: "spotify:one", name: "Don't Go!", duration_ms: 200_000, isrc: "GBAAA0000001")
    client = MusicBrainz::Client.new(pacer: SpotifyStubs::NullPacer.new)
    @resolver = SpotifyPlaylists::MbidResolver.new(client: client)
  end

  test "one recording is found, and the request identifies Runout" do
    request = stub_recordings([ { id: "one", title: "Different" } ])
    @resolver.resolve!(@track)
    assert_equal [ "found", "one", [] ], @track.values_at(:mbid_status, :recording_mbid, :candidate_mbids)
    assert @track.mbid_checked_at
    assert_requested request
  end

  test "a 404 is not found and a 500 is an error" do
    stub_recordings([], status: 404)
    @resolver.resolve!(@track)
    assert_equal "not_found", @track.mbid_status
    stub_recordings([], status: 500)
    @resolver.resolve!(@track)
    assert_equal "error", @track.mbid_status
  end

  test "picks one matching title and duration, otherwise keeps the candidate MBIDs" do
    near = { id: "near", title: "DON’T GO", length: 205_000 }
    far = { id: "far", title: "Don't Go", length: 205_001 }
    stub_recordings([ near, far, { id: "other", title: "Other", length: 200_000 } ])
    @resolver.resolve!(@track)
    assert_equal [ "found", "near" ], @track.values_at(:mbid_status, :recording_mbid)

    stub_recordings([ near, far.merge(length: 195_000) ])
    @resolver.resolve!(@track)
    assert_equal [ "ambiguous", nil, %w[near far] ], @track.values_at(:mbid_status, :recording_mbid, :candidate_mbids)
  end

  test "tracks without an ISRC do not call MusicBrainz" do
    @track.update!(isrc: nil)
    @resolver.resolve!(@track)
    assert_equal "no_isrc", @track.mbid_status
    assert_not_requested :get, %r{musicbrainz.org}
  end

  def stub_recordings(recordings, status: 200)
    stub_request(:get, "https://musicbrainz.org/ws/2/isrc/GBAAA0000001?fmt=json")
      .with(headers: { "User-Agent" => MusicBrainz::Client.user_agent })
      .to_return(status: status, body: { recordings: recordings }.to_json)
  end
end
