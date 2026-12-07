require "test_helper"

class ArtistsTest < ActionDispatch::IntegrationTest
  include HistoryHelpers

  setup do
    @user = history_user
    _, token = Session.start!(user: @user, ip_address: "127.0.0.1", user_agent: "test")
    cookies[Authentication::COOKIE_NAME] = token
  end

  test "period, literal case-insensitive search and pagination retain full ranks and totals" do
    alpha = variant(artist: "Alpha")
    scrobble(@user, at: Time.utc(2019, 12, 31), variant: alpha)
    scrobble(@user, at: Time.utc(2020, 1, 1), variant: alpha)
    scrobble(@user, at: Time.utc(2020, 1, 2), variant: variant(artist: "Beta 100%"))
    scrobble(@user, at: Time.utc(2020, 1, 3), variant: variant(artist: "Zulu"))
    scrobble(@user, at: Time.utc(2020, 2, 1), variant: variant(artist: "February"))

    get "/api/artists", params: { period: "month:2020-01", limit: 1 }
    assert_response :ok
    first = response.parsed_body
    assert_equal [ 3, 3 ], first.values_at("total_artists", "total_plays")
    alpha_row = first.fetch("artists").sole
    assert_equal [ "Alpha", 1, 1 ], alpha_row.values_at("name", "rank", "plays")
    assert_in_delta 1.0 / 3, alpha_row.fetch("share")
    assert_equal Time.utc(2019, 12, 31), Time.iso8601(alpha_row.fetch("first_ever_play_at"))
    assert_equal Time.utc(2020, 1, 1), Time.iso8601(alpha_row.fetch("first_play_at"))

    get "/api/artists", params: { period: "month:2020-01", limit: 2, cursor: first.fetch("next_cursor") }
    assert_response :ok
    assert_equal [ [ "Beta 100%", 2 ], [ "Zulu", 3 ] ], response.parsed_body.fetch("artists").map { |row| row.values_at("name", "rank") }
    assert_nil response.parsed_body.fetch("next_cursor")

    get "/api/artists", params: { period: "month:2020-01", q: "BETA 100%" }
    assert_response :ok
    assert_equal [ [ "Beta 100%", 2 ] ], response.parsed_body.fetch("artists").map { |row| row.values_at("name", "rank") }
    assert_equal 3, response.parsed_body.fetch("total_artists")

    get "/api/artists", params: { cursor: "garbage" }
    assert_response :bad_request
  end

  test "an account without plays has an empty list and no artist detail" do
    get "/api/artists"
    assert_response :ok
    assert_empty response.parsed_body.fetch("artists")
    get "/api/artists/a1"
    assert_response :not_found
  end
end
