require "test_helper"

class AlbumsTest < ActionDispatch::IntegrationTest
  include HistoryHelpers

  setup do
    @user = history_user
    @user.update!(reporting_timezone: "America/Los_Angeles")
    _, token = Session.start!(user: @user, ip_address: "127.0.0.1", user_agent: "test")
    cookies[Authentication::COOKIE_NAME] = token
    @store = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
  end

  teardown { Rails.cache = @store }

  test "catalogue merges resolve to the root release and its Overview cover" do
    left, right = %w[Left Right].map do |name|
      recording = variant(album: name, album_mbid: SecureRandom.uuid)
      Catalogue::Matcher.new.match!(recording)
      scrobble(@user, at: Time.utc(2020, 1, name == "Left" ? 1 : 2), variant: recording)
      recording.reload.album
    end
    path = "/api/albums/l#{left.id}"
    get path
    assert_response :ok
    left.update!(merged_into: right)
    get path
    assert_response :not_found

    cover = "https://archive.org/1-250.jpg"
    MetadataArtwork.create!(provider: "coverartarchive", release_id: right.mbid, found_on: "release", image_id: "1",
                            thumbnail_250: cover, source_url: "https://coverartarchive.org/release/#{right.mbid}", fetched_at: Time.current)
    get "/api/albums/l#{right.id}"
    assert_response :ok
    assert_equal [ "l#{right.id}", "Right", right.mbid, 2, cover ],
                 response.parsed_body.fetch("header").values_at("key", "name", "mbid", "totalPlays", "coverUrl")
  end

  test "name-only detail reflects corrections, removals and local calendar activity" do
    a = variant(track: "Alpha", album: "Night")
    b = variant(track: "Beta", album: "Night")
    old = variant(track: "Old", album: "Different")
    first = scrobble(@user, at: Time.utc(2020, 2, 1, 1), variant: old)
    ScrobbleCorrection.create!(user: @user, scrobble: first, from_variant: old, to_variant: a, reason: "test", state: "applied", decided_at: Time.current)
    first.update!(name_variant: a)
    4.times { |seq| scrobble(@user, at: first.played_at, seq: seq + 1, variant: a) }
    5.times { |seq| scrobble(@user, at: Time.utc(2020, 3, 1, 12), seq: seq, variant: b) }
    scrobble(@user, at: Time.utc(2020, 2, 15), variant: b).update!(removed_at: Time.current)
    scrobble(@user, at: Time.utc(2020, 4, 1), variant: variant(album: "Other"))
    scrobble(@user, at: Time.utc(2020, 4, 2), variant: variant(album: ""))

    key = "o#{Digest::MD5.hexdigest("n#{Digest::MD5.hexdigest('artist')}|night")}"
    get "/api/albums/#{key}"
    assert_response :ok
    body = response.parsed_body
    header = body.fetch("header")
    assert_equal [ "Night", 10, 1, 2, nil, nil, 0, 10 ],
                 header.values_at("name", "totalPlays", "rankAllTime", "uniqueTracks", "mbid", "coverUrl", "listeningMs", "playsMissingDuration")
    assert_in_delta 10.0 / 12, header.fetch("shareAllTime")
    assert_equal "Artist", header.dig("artist", "name")
    assert_equal "Alpha", body.dig("discovery", "firstPlay", "track")
    assert_equal first.played_at, Time.iso8601(body.dig("discovery", "firstPlay", "at"))
    assert_equal "Beta", body.dig("discovery", "lastPlay", "track")
    assert_equal [ { "month" => "2020-01", "plays" => 5 }, { "month" => "2020-02", "plays" => 0 },
                   { "month" => "2020-03", "plays" => 5 } ], body.fetch("monthly")
    assert_equal [ "2020-01", "2020-03", 3, 10, "2020-01", 5 ],
                 body.fetch("rotations").sole.values_at("startMonth", "endMonth", "months", "plays", "peakMonth", "peakPlays")
    assert_equal({ "date" => "2020-01-31", "plays" => 5 }, body.dig("days", "busiestDay"))
    assert_equal 2, body.dig("days", "topDays").size
    assert_equal 1, body.dig("days", "longestStreak", "days")
    assert_equal [ [ "Alpha", 5, 0.5 ], [ "Beta", 5, 0.5 ] ], body.fetch("tracks").map { |row| row.values_at("name", "plays", "share") }

    get "/api/albums/o#{'0' * 32}"
    assert_response :not_found
    get "/api/albums/invalid"
    assert_response :not_found
  end

  test "the cache serves a hit and a new play invalidates the cached detail" do
    recording = variant(album: "Album")
    Catalogue::Matcher.new.match!(recording)
    scrobble(@user, at: Time.utc(2020, 1, 1), variant: recording)
    path = "/api/albums/l#{recording.reload.album_id}"
    get path
    assert_response :ok
    computed = response.parsed_body.dig("meta", "computedAt")
    travel 1.second
    assert_no_queries_match(/album_counts AS/) do
      get path
      assert_response :ok
      assert_equal computed, response.parsed_body.dig("meta", "computedAt")
    end

    scrobble(@user, at: Time.utc(2020, 1, 2), variant: recording)
    get path
    assert_response :ok
    assert_equal 2, response.parsed_body.dig("header", "totalPlays")
    assert_not_equal computed, response.parsed_body.dig("meta", "computedAt")
  end

  test "operator requests can read detail without populating the cache" do
    recording = variant(album: "Album")
    Catalogue::Matcher.new.match!(recording)
    scrobble(@user, at: Time.utc(2020, 1, 1), variant: recording)
    path = "/api/albums/l#{recording.reload.album_id}"
    regular_token = cookies[Authentication::COOKIE_NAME]
    _, operator_token = Session.start!(user: @user, ip_address: "127.0.0.1", user_agent: "test", operator: true)
    cookies[Authentication::COOKIE_NAME] = operator_token

    get path
    assert_response :ok
    assert_equal 1, response.parsed_body.dig("header", "totalPlays")
    computed = response.parsed_body.dig("meta", "computedAt")

    travel 1.second
    cookies[Authentication::COOKIE_NAME] = regular_token
    get path
    assert_response :ok
    assert_not_equal computed, response.parsed_body.dig("meta", "computedAt")
  end
end
