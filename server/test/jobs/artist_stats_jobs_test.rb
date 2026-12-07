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

  test "nightly refresh only recomputes artists affected by a correction" do
    travel_to(@started_at) do
      scrobble(@user, at: Time.utc(2020, 1, 1), variant: @a)
      corrected = scrobble(@user, at: Time.utc(2020, 1, 2), variant: @b)
      scrobble(@user, at: Time.utc(2020, 1, 5), variant: @b)
      stable = variant(artist: "Stable")
      scrobble(@user, at: Time.utc(2020, 1, 3), variant: stable)
      ArtistStatsRebuildJob.perform_now(@user.id)
      @user.update!(artist_stats_refreshed_at: Time.current)
      original = stats.index_by { |row| row.payload.dig("header", "name") }

      travel 1.day
      corrected.update!(name_variant: @a)
      ScrobbleCorrection.create!(user: @user, scrobble: corrected, from_variant: @b, to_variant: @a,
                                 state: "applied", reason: "test", decided_at: Time.current)

      # The just-committed events are in the window ending at the refresh start.
      travel 1.second
      ArtistStatsRefreshJob.perform_now(@user.id)
      alpha = original.fetch("Alpha").reload
      beta = original.fetch("Beta").reload
      assert_equal [ 2, Time.current ], [ alpha.plays_count, alpha.computed_at ]
      assert_equal [ 1, Time.current ], [ beta.plays_count, beta.computed_at ]
      assert_equal @started_at, original.fetch("Stable").reload.computed_at
      assert_equal Time.current, @user.reload.artist_stats_refreshed_at
    end
  end

  test "nightly refresh finds a new spelling without a change to any known variant" do
    travel_to(@started_at) do
      scrobble(@user, at: Time.utc(2020, 1, 1), variant: @a)
      ArtistStatsRebuildJob.perform_now(@user.id)
      @user.update!(artist_stats_refreshed_at: Time.current)
      saved = stats.sole

      travel 1.day
      new_spelling = variant(artist: "ALPHA", track: "Another Song")
      scrobble(@user, at: Time.utc(2020, 1, 2), variant: new_spelling)
      assert Analytics::SavedArtist.new(@user).fresh?(saved)

      travel 1.second
      ArtistStatsRefreshJob.perform_now(@user.id)
      assert_equal saved.id, stats.sole.id
      assert_equal [ @a.id, new_spelling.id ].sort, saved.reload.name_variant_ids
      assert_equal 2, saved.plays_count
      assert_equal Time.current, saved.computed_at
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
        completed = stats.find_by!(artist_key: keys.first)
        travel 1.second
        assert_no_changes -> { completed.reload.computed_at } do
          perform_enqueued_jobs(only: ArtistStatsRebuildJob)
        end
        assert_equal keys, stats.pluck(:artist_key).sort
        assert_equal Time.current, stats.find_by!(artist_key: keys.last).computed_at
      end
    end
  end
end
