require "test_helper"

class ArtistStatsJobsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include HistoryHelpers

  setup do
    @user = history_user
    @a = variant(artist: "Alpha", track: "Song One")
    @b = variant(artist: "Beta", track: "Song Two")
    @started_at = Time.utc(2026, 1, 1)
  end

  def stats = ArtistStat.where(user: @user)

  test "nightly refresh picks up a new variant and refreshes both sides of a correction" do
    travel_to(@started_at) do
      scrobble(@user, at: Time.utc(2020, 1, 1), variant: @a)
      corrected = scrobble(@user, at: Time.utc(2020, 1, 2), variant: @b)
      stable = variant(artist: "Stable")
      scrobble(@user, at: Time.utc(2020, 1, 3), variant: stable)
      ArtistStatsRebuildJob.perform_now(@user.id)
      @user.update!(artist_stats_refreshed_at: Time.current)
      original = stats.index_by { |row| row.payload.dig("header", "name") }

      travel 1.day
      new_variant = variant(artist: "alpha", track: "Another Song")
      scrobble(@user, at: Time.utc(2020, 1, 4), variant: new_variant)
      corrected.update!(name_variant: new_variant)
      ScrobbleCorrection.create!(user: @user, scrobble: corrected, from_variant: @b, to_variant: new_variant,
                                 state: "applied", reason: "test", decided_at: Time.current)

      # The just-committed events are in the window ending at the refresh start.
      travel 1.second
      ArtistStatsRefreshJob.perform_now(@user.id)
      assert_equal 3, original.fetch("Alpha").reload.plays_count
      assert_includes original.fetch("Alpha").name_variant_ids, new_variant.id
      assert_not ArtistStat.exists?(original.fetch("Beta").id)
      assert_equal @started_at, original.fetch("Stable").reload.computed_at
      assert_equal Time.current, @user.reload.artist_stats_refreshed_at
    end
  end

  test "weekly rebuild resumes after its last key and removes keys that no longer have plays" do
    travel_to(@started_at) do
      obsolete = scrobble(@user, at: Time.utc(2020, 1, 1), variant: variant(artist: "Obsolete"))
      ArtistStatsRebuildJob.perform_now(@user.id)
      obsolete_stat = stats.sole
      travel 1.day
      obsolete.update!(removed_at: Time.current)
      scrobble(@user, at: Time.utc(2020, 1, 2), variant: @a)
      scrobble(@user, at: Time.utc(2020, 1, 3), variant: @b)

      stub_const(ArtistStatsRebuildJob, :BATCH_SIZE, 1) do
        keys = Analytics::ArtistRoster.new(@user).entries.pluck("key").sort
        assert_enqueued_with(job: ArtistStatsRebuildJob, args: [ @user.id, keys.first ]) do
          ArtistStatsRebuildJob.perform_now(@user.id)
        end
        assert_equal [ keys.first, obsolete_stat.artist_key ].sort, stats.pluck(:artist_key).sort
        perform_enqueued_jobs(only: ArtistStatsRebuildJob)
        assert_equal keys, stats.pluck(:artist_key).sort
      end
    end
  end
end
