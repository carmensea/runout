require "test_helper"

class TrackListTest < ActionDispatch::IntegrationTest
  include HistoryHelpers

  setup do
    @user = history_user
    @user.update!(reporting_timezone: "UTC")
    _, token = Session.start!(user: @user, ip_address: "127.0.0.1", user_agent: "test")
    cookies[Authentication::COOKIE_NAME] = token
  end

  test "period, literal search and cursor paging retain whole-period ranks and totals" do
    alpha = variant(track: "Alpha", artist: "Zed", album: "")
    scrobble(@user, at: Time.utc(2019, 12, 31), variant: alpha)
    scrobble(@user, at: Time.utc(2020, 1, 1), variant: alpha)
    scrobble(@user, at: Time.utc(2020, 1, 2), variant: variant(track: "Beta 100%", artist: "Needle Band"))
    scrobble(@user, at: Time.utc(2020, 1, 3), variant: variant(track: "Beta 100%", artist: "Another Band"))
    scrobble(@user, at: Time.utc(2020, 2, 1), variant: variant(track: "February"))
    period = "month:2020-01"

    get "/api/tracks", params: { period: period, limit: 1 }
    assert_response :ok
    page = response.parsed_body
    assert_equal [ period, 3, 3 ], page.values_at("period", "total_tracks", "total_plays")
    row = page.fetch("tracks").sole
    assert_equal [ "Alpha", 1, 1, nil ], row.values_at("name", "rank", "plays", "album")
    assert_in_delta 1.0 / 3, row.fetch("share")
    assert_equal Time.utc(2019, 12, 31), Time.iso8601(row.fetch("first_ever_play_at"))
    assert_equal Time.utc(2020, 1, 1), Time.iso8601(row.fetch("first_play_at"))
    assert_equal row.fetch("first_play_at"), row.fetch("last_play_at")

    get "/api/tracks", params: { period: period, limit: 2, cursor: page.fetch("next_cursor") }
    assert_response :ok
    ties = response.parsed_body.fetch("tracks")
    assert_equal [ 2, 3 ], ties.pluck("rank")
    assert_equal ties.pluck("key").sort, ties.pluck("key")
    assert_nil response.parsed_body.fetch("next_cursor")

    { "TA 100%" => 2, "NEEdle" => 1 }.each do |query, expected|
      get "/api/tracks", params: { period: period, q: query }
      assert_response :ok
      assert_equal expected, response.parsed_body.fetch("tracks").size
      assert_equal 3, response.parsed_body.fetch("total_tracks")
    end
    assert_equal "Needle Band", response.parsed_body.fetch("tracks").sole.dig("artist", "name")

    get "/api/tracks", params: { cursor: "garbage" }
    assert_response :bad_request
  end

  test "limits clamp and merged catalogue tracks share a single row" do
    left, right = %w[Left Right].map do |name|
      recording = variant(track: name, track_mbid: SecureRandom.uuid)
      Catalogue::Matcher.new.match!(recording)
      scrobble(@user, at: Time.utc(2020, 1, 1), seq: name == "Left" ? 0 : 1, variant: recording)
      recording.reload.track
    end
    left.update!(merged_into: right)
    500.times do |index|
      scrobble(@user, at: Time.utc(2020, 1, 2), seq: index, variant: variant(track: format("Song %03d", index)))
    end

    get "/api/tracks", params: { limit: 0 }
    assert_response :ok
    assert_equal [ "t#{right.id}", "Right", 2 ], response.parsed_body.fetch("tracks").sole.values_at("key", "name", "plays")

    get "/api/tracks", params: { limit: 501 }
    assert_response :ok
    page = response.parsed_body
    assert_equal [ 501, 502 ], page.values_at("total_tracks", "total_plays")
    assert_equal 500, page.fetch("tracks").size
    get "/api/tracks", params: { cursor: page.fetch("next_cursor") }
    assert_response :ok
    assert_equal "Song 499", response.parsed_body.fetch("tracks").sole.fetch("name")
    assert_nil response.parsed_body.fetch("next_cursor")
  end
end
