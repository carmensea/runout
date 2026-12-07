require "test_helper"

class SpotifyPlaylistImportJobTest < ActiveJob::TestCase
  include SpotifyPlaylistHelpers

  setup do
    @user = User.create!(display_name: "Listener")
    @user.identities.create!(provider: Identity::LASTFM, uid: "listener", username: "listener")
    connect_spotify(@user)
    enable_playlist_import("listener")
    @run = SpotifyPlaylistImport.create!(user: @user)
  end

  test "jobs no-op while disabled" do
    Rails.configuration.x.spotify_playlist_import_enabled = "false"
    assert_no_enqueued_jobs do
      SpotifyPlaylistImportJob.perform_now(@run.id)
      SpotifyTrackMbidJob.perform_now(@run.id)
    end
    assert_equal "queued", @run.reload.state
  end

  test "a retry leaves entries and finished resolutions intact" do
    listing = stub_playlist_page("/me/playlists", items: [ playlist_listing("a") ])
    stub_playlist_page("/playlists/a/items", items: [ playlist_track("one") ])
    stub_playlist_page("/me/tracks", items: [])
    mbid = stub_request(:get, "https://musicbrainz.org/ws/2/isrc/GBAAA0000001?fmt=json")
      .to_return(body: { recordings: [ { id: "recording" } ] }.to_json)
    with_navidrome do
      assert_enqueued_jobs(1, only: SpotifyTrackMbidJob) do
        2.times { SpotifyPlaylistImportJob.perform_now(@run.id) }
      end
      assert_equal "running", @run.reload.state
      id = SpotifyPlaylistEntry.sole.id
      2.times { SpotifyTrackMbidJob.perform_now(@run.id) }
      SpotifyPlaylistImportJob.perform_now(@run.id)
      assert_equal id, SpotifyPlaylistEntry.sole.id
    end
    assert_requested listing, times: 1
    assert_requested mbid, times: 1
    assert_equal [ "found", "recording", "unknown" ], SpotifyTrack.sole.values_at(:mbid_status, :recording_mbid, :library_status)
    assert_equal "done", @run.reload.state
    assert_equal 1, @run.counts.dig("mbid", "found")
  end

  test "recovery resumes the recorded phase and freshly found MBIDs win the library match" do
    stub_playlist_page("/me/playlists", items: [ playlist_listing("a") ])
    stub_playlist_page("/playlists/a/items", items: [ playlist_track("one") ])
    stub_playlist_page("/me/tracks", items: [])
    stub_request(:get, "https://musicbrainz.org/ws/2/isrc/GBAAA0000001?fmt=json")
      .to_return(body: { recordings: [ { id: "recording" } ] }.to_json)
    navidrome = stub_request(:get, %r{navidrome.test:4533/rest/search3.view}).to_return(body: {
      "subsonic-response" => { status: "ok", searchResult3: { song: [
        { id: "via-isrc", isrc: [ "GBAAA0000001" ] }, { id: "via-mbid", musicBrainzId: "recording" }
      ] } }
    }.to_json)

    with_navidrome(url: "http://navidrome.test:4533", user: "reader", password: "secret-password") do
      SpotifyPlaylistImportJob.perform_now(@run.id)
      assert_equal "via-isrc", SpotifyTrack.sole.library_song_id

      clear_enqueued_jobs
      @run.reload.update_columns(updated_at: 10.minutes.ago)
      assert_enqueued_with(job: SpotifyTrackMbidJob, args: [ @run.id ]) { SpotifyPlaylistImportJob.perform_now }
      SpotifyTrackMbidJob.perform_now(@run.id)
    end
    assert_requested navidrome, times: 2
    assert_equal [ "via-mbid", "mbid" ], SpotifyTrack.sole.values_at(:library_song_id, :library_match)
    assert_equal "done", @run.reload.state
  end

  test "Spotify rate limits schedule a retry and leave the run active" do
    travel_to Time.current.change(usec: 0) do
      stub_playlist_page("/me/playlists", status: 429, headers: { "Retry-After" => "65" })
      assert_enqueued_with(job: SpotifyPlaylistImportJob, args: [ @run.id ], at: 65.seconds.from_now) do
        SpotifyPlaylistImportJob.perform_now(@run.id)
      end
      assert_equal "running", @run.reload.state
      assert_equal 65.seconds.from_now, @run.retry_at
    end
  end
end
