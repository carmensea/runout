require "test_helper"

class Analytics::ArtistActivityTest < ActiveSupport::TestCase
  test "rotation boundaries exclude quiet ends and bridge a single quiet month" do
    monthly = [ 1, 5, 2, 7, 0, 4, 5, 0 ].map.with_index do |plays, index|
      { month: format("2020-%02d", index + 1), plays: plays }
    end
    assert_equal [
      { startMonth: "2020-02", endMonth: "2020-04", months: 3, plays: 14, peakMonth: "2020-04", peakPlays: 7 },
      { startMonth: "2020-07", endMonth: "2020-07", months: 1, plays: 5, peakMonth: "2020-07", peakPlays: 5 }
    ], Analytics::ArtistActivity.rotations(monthly)
    assert_empty Analytics::ArtistActivity.rotations(monthly.first(1))
    assert_empty Analytics::ArtistActivity.rotations([])
  end

  test "runs can start and end at the edges of the span" do
    monthly = [ 5, 6, 0, 0, 8, 5 ].map.with_index do |plays, index|
      { month: format("2020-%02d", index + 1), plays: plays }
    end
    assert_equal [
      { startMonth: "2020-01", endMonth: "2020-02", months: 2, plays: 11, peakMonth: "2020-02", peakPlays: 6 },
      { startMonth: "2020-05", endMonth: "2020-06", months: 2, plays: 13, peakMonth: "2020-05", peakPlays: 8 }
    ], Analytics::ArtistActivity.rotations(monthly)
    assert_equal [
      { startMonth: "2020-01", endMonth: "2020-01", months: 1, plays: 5, peakMonth: "2020-01", peakPlays: 5 }
    ], Analytics::ArtistActivity.rotations(monthly.first(1))
  end

  test "a tied peak is the first qualifying month" do
    monthly = [ { month: "2020-12", plays: 5 }, { month: "2021-01", plays: 5 } ]
    assert_equal "2020-12", Analytics::ArtistActivity.rotations(monthly).sole.fetch(:peakMonth)
  end
end
