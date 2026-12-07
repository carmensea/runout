require "test_helper"

class Analytics::SavedArtistTest < ActiveSupport::TestCase
  include HistoryHelpers
  include NavidromeHelpers

  setup do
    @user = history_user
    @user.update!(reporting_timezone: "Asia/Tokyo")
    @store = Analytics::SavedArtist.new(@user)
  end

  def matched(artist, track)
    variant(artist: artist, track: track, artist_mbid: SecureRandom.uuid).tap { Catalogue::Matcher.new.match!(_1) }.reload
  end

  test "identity, corrections, local time, duration and activity match the stored plays" do
    left = matched("Left", "One")
    root = matched("Root", "Two")
    left.artist.update!(merged_into: root.artist)
    early = scrobble(@user, at: Time.utc(2020, 1, 5, 23, 30), variant: left)
    scrobble(@user, at: Time.utc(2020, 1, 6, 23, 30), variant: left)
    corrected = scrobble(@user, at: Time.utc(2020, 1, 7, 23), variant: variant(artist: "Old Label"))
    corrected.update!(name_variant: root)
    scrobble(@user, at: Time.utc(2020, 1, 7, 23, 1), variant: root).update!(removed_at: Time.current)
    scrobble(@user, at: Time.utc(2020, 3, 1), variant: root)
    scrobble(@user, at: Time.utc(2020, 1, 1), variant: variant(artist: "Name only", album: ""))
    source = navidrome_source(@user)
    ListeningStorage.writing_for("navidrome") do
      ListeningObservation.create!(user: @user, listening_source: source, provider: "navidrome", source_event_id: "early",
                                   reported_at: early.played_at, reported_at_raw: early.played_at.to_i.to_s,
                                   timestamp_kind: "navidrome_scrobble_time", duration_ms: 90_000, scrobble: early,
                                   name_variant: left, link_state: "linked", received_at: Time.current, last_seen_at: Time.current)
    end

    key = "a#{root.artist_id}"
    result = @store.fetch(key)
    assert_nil @store.fetch("a#{left.artist_id}")
    header = result.fetch("header")
    assert_equal [ "Root", 4, 1, 0.8, 2 ], header.values_at("name", "totalPlays", "rankAllTime", "shareAllTime", "uniqueTracks")
    assert_equal [ 90_000, 3 ], header.values_at("listeningMs", "playsMissingDuration")
    assert_equal [ [ "2020-01", 3 ], [ "2020-02", 0 ], [ "2020-03", 1 ] ], result.fetch("monthly").map { |row| row.values_at("month", "plays") }
    assert_equal 1, result.dig("days", "weekdayHour", 0, 8)
    assert_equal({ "days" => 3, "from" => "2020-01-06", "to" => "2020-01-08" }, result.dig("days", "longestStreak"))
    assert_equal "2020-01-06", result.dig("days", "busiestDay", "date")
    assert_equal 2, result.dig("discovery", "rankFirstYear")
    assert_equal %W[t#{left.track_id} t#{root.track_id}], result.fetch("topTracks").pluck("key")
    name_only = Analytics::ArtistRoster.new(@user).entries.find { _1.fetch("key").start_with?("n") }
    assert_equal "Name only", @store.fetch(name_only.fetch("key")).dig("header", "name")
  end

  test "saved hits and invalidation by a known play, timezone and catalogue merge" do
    left = matched("Earlier", "Song One")
    root = matched("Later", "Song Two")
    key = "a#{left.artist_id}"
    travel_to(Time.utc(2025, 1, 1)) do
      scrobble(@user, at: Time.utc(2020, 1, 1), variant: left)
      initial = @store.fetch(key)
      travel 1.hour
      assert_equal initial, @store.fetch(key)
      scrobble(@user, at: Time.utc(2020, 1, 2), variant: left)
      assert_equal 2, @store.fetch(key).dig("header", "totalPlays")
      assert_equal Time.current, ArtistStat.find_by!(user: @user, artist_key: key).computed_at
      travel 1.hour
      @user.update!(reporting_timezone: "UTC")
      assert_equal "UTC", @store.fetch(key).dig("meta", "timezone")
      assert_equal Time.current, ArtistStat.find_by!(user: @user, artist_key: key).computed_at
      scrobble(@user, at: Time.utc(2020, 1, 3), variant: root)
      root_key = "a#{root.artist_id}"
      assert_equal 1, @store.fetch(root_key).dig("header", "totalPlays")
      left.artist.update!(merged_into: root.artist)
      assert_nil @store.fetch(key)
      assert_equal 3, @store.fetch(root_key).dig("header", "totalPlays")
    end
  end
end
