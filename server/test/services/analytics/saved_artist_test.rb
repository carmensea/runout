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
    old_label = variant(artist: "Old Label")
    corrected = scrobble(@user, at: Time.utc(2020, 1, 7, 23), variant: old_label)
    scrobble(@user, at: Time.utc(2020, 1, 7, 22), variant: old_label)
    assert_equal 2, @store.fetch("n#{Digest::MD5.hexdigest('old label')}").dig("header", "totalPlays")
    corrected.update!(name_variant: root)
    ScrobbleCorrection.create!(user: @user, scrobble: corrected, from_variant: old_label, to_variant: root,
                               state: "applied", reason: "test", decided_at: Time.current)
    assert_equal 1, @store.fetch("n#{Digest::MD5.hexdigest('old label')}").dig("header", "totalPlays")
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
    assert_equal [ "Root", 4, 1, 2.0 / 3, 2 ], header.values_at("name", "totalPlays", "rankAllTime", "shareAllTime", "uniqueTracks")
    assert_equal [ 90_000, 3 ], header.values_at("listeningMs", "playsMissingDuration")
    assert_equal [ [ "2020-01", 3 ], [ "2020-02", 0 ], [ "2020-03", 1 ] ], result.fetch("monthly").map { |row| row.values_at("month", "plays") }
    assert_equal 1, result.dig("days", "weekdayHour", 0, 8)
    assert_equal({ "days" => 3, "from" => "2020-01-06", "to" => "2020-01-08" }, result.dig("days", "longestStreak"))
    assert_equal [ [ "2020-01-06", 1 ], [ "2020-01-07", 1 ], [ "2020-01-08", 1 ], [ "2020-03-01", 1 ] ],
                 result.dig("days", "topDays").map { |row| row.values_at("date", "plays") }
    assert_equal result.dig("days", "topDays", 0), result.dig("days", "busiestDay")
    first, last = result.fetch("discovery").values_at("firstPlay", "lastPlay")
    assert_equal [ "One", "Two" ], [ first.fetch("track"), last.fetch("track") ]
    assert_equal [ early.played_at, Time.utc(2020, 3, 1) ], [ first, last ].map { |play| Time.iso8601(play.fetch("at")) }
    assert_equal 2, result.dig("discovery", "rankFirstYear")
    assert_equal %W[t#{left.track_id} t#{root.track_id}], result.fetch("topTracks").pluck("key")
    name_only = Analytics::ArtistRoster.new(@user).entries.find { _1.fetch("key").start_with?("n") }
    assert_equal "Name only", @store.fetch(name_only.fetch("key")).dig("header", "name")
  end

  test "Pacific local dates and hours put 23:30 UTC on Sunday afternoon and rank busier days first" do
    @user.update!(reporting_timezone: "America/Los_Angeles")
    artist = variant(artist: "Pacific")
    scrobble(@user, at: Time.utc(2020, 1, 5, 23, 30), variant: artist)
    scrobble(@user, at: Time.utc(2020, 1, 6, 1), variant: artist)
    scrobble(@user, at: Time.utc(2020, 1, 4, 23, 30), variant: artist)

    days = @store.fetch("n#{Digest::MD5.hexdigest('pacific')}").fetch("days")
    assert_equal [ [ "2020-01-05", 2 ], [ "2020-01-04", 1 ] ], days.fetch("topDays").map { |row| row.values_at("date", "plays") }
    assert_equal [ 1, 1 ], days.fetch("weekdayHour").fetch(6).values_at(15, 17)
    assert_equal 2, days.fetch("weekdayHour").fetch(6).sum
    assert_equal 1, days.fetch("weekdayHour").fetch(5).fetch(15)
  end

  test "top tracks and albums order by play count then name and cap the results" do
    22.downto(1) do |index|
      recording = variant(artist: "Charts", track: format("Track %02d", index), album: format("Album %02d", index))
      scrobble(@user, at: Time.utc(2020, 1, index), variant: recording)
      next unless index == 22

      scrobble(@user, at: Time.utc(2020, 1, 23), variant: recording)
    end

    result = @store.fetch("n#{Digest::MD5.hexdigest('charts')}")
    assert_equal [ 22, 22 ], result.fetch("header").values_at("uniqueTracks", "uniqueAlbums")
    assert_equal [ [ "Track 22", 2 ] ] + (1..19).map { |index| [ format("Track %02d", index), 1 ] },
                 result.fetch("topTracks").map { |row| row.values_at("name", "plays") }
    assert_equal [ [ "Album 22", 2 ] ] + (1..9).map { |index| [ format("Album %02d", index), 1 ] },
                 result.fetch("topAlbums").map { |row| row.values_at("name", "plays") }
  end
end
