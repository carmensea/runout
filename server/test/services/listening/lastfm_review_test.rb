require "test_helper"

# A Last.fm report held for review (HistoryImport::LastfmLinks) can be decided with only
# LASTFM_SYNC_ENABLED on, as the manual sync that held it can run. Synthetic data only.
class Listening::LastfmReviewTest < ActiveSupport::TestCase
  include HistoryHelpers

  T = Time.utc(2026, 11, 2, 12)

  setup do
    @user = history_user
    @spotify_play = Scrobble.create!(user: @user, played_at: T + 200, seq: 0, source: "spotify", name_variant: variant(track: "Song"))
    source = ListeningSource.create!(user: @user, provider: "lastfm", external_account_id: "listener", connected_at: T)
    @held = Array.new(2) do |i|
      ListeningObservation.create!(user: @user, listening_source: source, provider: "lastfm", source_event_id: "#{T.to_i}:#{i}", reported_at: T + i,
                                   reported_at_raw: (T + i).to_i.to_s, timestamp_kind: "lastfm_start", name_variant: variant(track: "Song - 2011 Remaster"),
                                   link_state: "pending_review", received_at: T, last_seen_at: T,
                                   match_evidence: { "candidates" => [ { "scrobble_id" => @spotify_play.id } ] })
    end
    Rails.configuration.x.history_import_enabled = "false" # HistoryHelpers restores it
  end

  teardown { Rails.configuration.x.lastfm_sync_enabled = "false" }

  test "with storage off, deciding needs LASTFM_SYNC_ENABLED; with it, both decisions work" do
    assert_raises(ListeningStorage::DisabledError) { Listening::Review.separate!(@held.first, by: @user) }
    assert_equal "pending_review", @held.first.reload.link_state

    Rails.configuration.x.lastfm_sync_enabled = "true"
    assert_equal :kept_separate, Listening::Review.separate!(@held.first, by: @user)
    assert_equal [ "lastfm", "created" ], [ @held.first.reload.scrobble.source, @held.first.link_state ]
    assert_equal :linked, Listening::Review.link!(@held.last, @spotify_play.id, by: @user)
    assert_equal [ @spotify_play.id, "linked" ], [ @held.last.reload.scrobble_id, @held.last.link_state ]
  end
end
