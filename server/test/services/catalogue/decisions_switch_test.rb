require "test_helper"

# CATALOGUE_DECISIONS_ENABLED (docs/navidrome-plan.md §1.10): catalogue merges and assignments have
# their own switch, independent of Last.fm history storage, and that switch can never store a play.
class Catalogue::DecisionsSwitchTest < ActiveSupport::TestCase
  include HistoryHelpers
  include CatalogueHelpers

  MBID = "aaaaaaaa-1111-4111-8111-000000000001".freeze

  setup do
    @user = history_user
    with_history do
      @identified = variant(track: "Song", artist: "Band", track_mbid: MBID)
      @name_only = variant(track: "Song", artist: "Band", album: "Other")
      scrobble(@user, at: Time.utc(2026, 11, 1), variant: @identified)
      scrobble(@user, at: Time.utc(2026, 11, 2), variant: @name_only)
      [ @identified, @name_only ].each { |v| Catalogue::Matcher.new.match!(v) }
    end
    Rails.configuration.x.history_import_enabled = "false"
    @identified.reload
    @name_only.reload
  end

  test "with both switches off, no catalogue decision can be made" do
    assert_raises(ListeningStorage::DisabledError) { Catalogue::Decisions.merge!(@name_only.track, @identified.track, by: @user) }
    assert_raises(ListeningStorage::DisabledError) { Catalogue::Decisions.assign!(@name_only, :track, @identified.track, by: @user) }
    refute Catalogue::Decisions.enabled?
  end

  test "the catalogue switch alone allows merges and assignments, with Last.fm storage off; plays are untouched" do
    before = play_rows
    catalogue_decisions do
      assert Catalogue::Decisions.enabled?
      Catalogue::Decisions.merge!(@name_only.track, @identified.track, by: @user)
    end
    assert_equal @identified.track, @name_only.reload.track.resolved
    assert_equal before, play_rows
    refute HistoryImport.enabled?
  end

  test "a catalogue write can create catalogue records, never a play, an observation or a name variant" do
    catalogue_decisions do
      ListeningStorage.writing_for("catalogue") do
        assert Track.create!(artist: @identified.artist, title: "New", mbid: nil).persisted?
        assert_raises(HistoryImport::DisabledError, ListeningStorage::DisabledError) do
          Scrobble.create!(user: @user, played_at: Time.utc(2026, 11, 3), name_variant: @identified)
        end
        assert_raises(HistoryImport::DisabledError, ListeningStorage::DisabledError) { NameVariant.for!(artist_name: "X", track_name: "Y") }
        assert_raises(HistoryImport::DisabledError, ListeningStorage::DisabledError) { Scrobble.insert_all([ { user_id: @user.id } ]) }
      end
    end
    assert_equal 2, Scrobble.count
  end

  test "Last.fm storage on still allows decisions, as before" do
    with_history { Catalogue::Decisions.assign!(@name_only, :track, @identified.track, by: @user) }
    assert_equal "manual", @name_only.reload.track_match
  end
end
