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

    get "/api/artists", params: { period: "month:2020-01", q: "Ta 100%" }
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

  test "list limits clamp to one and five hundred" do
    at = Time.utc(2020, 1, 1)
    501.times do |index|
      scrobble(@user, at: at, seq: index, variant: variant(artist: format("Artist %03d", index)))
    end

    get "/api/artists", params: { limit: 0 }
    assert_response :ok
    assert_equal "Artist 000", response.parsed_body.fetch("artists").sole.fetch("name")
    assert response.parsed_body.fetch("next_cursor")

    get "/api/artists", params: { limit: 501 }
    assert_response :ok
    page = response.parsed_body
    assert_equal 500, page.fetch("artists").size
    get "/api/artists", params: { cursor: page.fetch("next_cursor") }
    assert_response :ok
    assert_equal "Artist 500", response.parsed_body.fetch("artists").sole.fetch("name")
    assert_nil response.parsed_body.fetch("next_cursor")
  end

  test "name-only detail reuses saved results and refreshes on a play, removal and timezone change" do
    @user.update!(reporting_timezone: "UTC")
    recording = variant(artist: "Name only")
    first = scrobble(@user, at: Time.utc(2020, 1, 1, 1), variant: recording)
    get "/api/artists"
    assert_response :ok
    key = response.parsed_body.fetch("artists").sole.fetch("key")
    assert_equal "n#{Digest::MD5.hexdigest('name only')}", key
    path = "/api/artists/#{key}"

    get path
    assert_response :ok
    assert_equal [ key, "Name only", 1 ], response.parsed_body.fetch("header").values_at("key", "name", "totalPlays")
    saved = ArtistStat.find_by!(user: @user, artist_key: key)

    travel 1.second
    assert_no_queries_match(/WITH per_variant/) do
      get path
      assert_response :ok
      assert_equal 1, response.parsed_body.dig("header", "totalPlays")
    end

    travel 1.second
    scrobble(@user, at: Time.utc(2020, 1, 2, 1), variant: recording)
    assert_recomputed(path, saved, plays: 2)

    travel 1.second
    first.update!(removed_at: Time.current)
    assert_recomputed(path, saved, plays: 1)

    travel 1.second
    @user.update!(reporting_timezone: "America/Los_Angeles")
    assert_recomputed(path, saved, plays: 1)
    assert_equal "America/Los_Angeles", response.parsed_body.dig("meta", "timezone")
    assert_equal "2020-01-01", response.parsed_body.dig("days", "busiestDay", "date")
  end

  test "merging catalogue artists refreshes the surviving key and retires the old key" do
    left, right = %w[Left Right].map do |name|
      recording = variant(artist: name, artist_mbid: SecureRandom.uuid)
      Catalogue::Matcher.new.match!(recording)
      recording.reload
    end
    scrobble(@user, at: Time.utc(2020, 1, 1), variant: left)
    scrobble(@user, at: Time.utc(2020, 1, 2), variant: right)
    left_path = "/api/artists/a#{left.artist_id}"
    right_path = "/api/artists/a#{right.artist_id}"
    [ left_path, right_path ].each do |path|
      get path
      assert_response :ok
      assert_equal 1, response.parsed_body.dig("header", "totalPlays")
    end
    saved = ArtistStat.find_by!(user: @user, artist_key: "a#{right.artist_id}")

    travel 1.second
    left.artist.update!(merged_into: right.artist)
    get left_path
    assert_response :not_found
    assert_recomputed(right_path, saved, plays: 2)
    get "/api/artists"
    assert_response :ok
    assert_equal [ "a#{right.artist_id}", 2 ], response.parsed_body.fetch("artists").sole.values_at("key", "plays")
  end

  test "operator detail reads live results without creating or updating saved stats" do
    recording = variant(artist: "Operator read")
    scrobble(@user, at: Time.utc(2020, 1, 1), variant: recording)
    key = "n#{Digest::MD5.hexdigest('operator read')}"
    path = "/api/artists/#{key}"
    stats = ArtistStat.where(user: @user)
    regular_token = cookies[Authentication::COOKIE_NAME]
    _, operator_token = Session.start!(user: @user, ip_address: "127.0.0.1", user_agent: "test", operator: true)
    cookies[Authentication::COOKIE_NAME] = operator_token
    assert_no_difference -> { stats.count } do
      get path
      assert_response :ok
      assert_equal 1, response.parsed_body.dig("header", "totalPlays")
    end

    cookies[Authentication::COOKIE_NAME] = regular_token
    get path
    assert_response :ok
    saved = stats.sole
    scrobble(@user, at: Time.utc(2020, 1, 2), variant: recording)

    cookies[Authentication::COOKIE_NAME] = operator_token
    assert_no_changes -> { saved.reload.attributes } do
      get path
      assert_response :ok
      assert_equal 2, response.parsed_body.dig("header", "totalPlays")
    end
  end

  test "a rebuild with an earlier start time preserves a newer result saved by a request" do
    recording = variant(artist: "Concurrent")
    scrobble(@user, at: Time.utc(2020, 1, 1), variant: recording)
    key = "n#{Digest::MD5.hexdigest('concurrent')}"
    path = "/api/artists/#{key}"
    job_started_at = Time.current.change(usec: 0) - 1.second
    get path
    assert_response :ok
    saved = ArtistStat.find_by!(user: @user, artist_key: key)
    assert_operator saved.computed_at, :>, job_started_at

    # Replay the job's write with an earlier start timestamp, after the request has saved its result.
    assert_no_changes -> { saved.reload.attributes } do
      travel_to(job_started_at) { ArtistStatsRebuildJob.perform_now(@user.id) }
    end
  end

  private

  def assert_recomputed(path, saved, plays:)
    assert_changes -> { saved.reload.computed_at }, to: Time.current do
      get path
      assert_response :ok
      assert_equal plays, response.parsed_body.dig("header", "totalPlays")
    end
  end
end
