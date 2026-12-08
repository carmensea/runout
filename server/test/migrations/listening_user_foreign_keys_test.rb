require "test_helper"
require_relative "../../db/migrate/20261207000002_add_user_foreign_keys_to_listening_polls_and_gaps"
require_relative "../../db/migrate/20261207000003_validate_user_foreign_keys_on_listening_polls_and_gaps"

class ListeningUserForeignKeysTest < ActiveSupport::TestCase
  include HistoryHelpers

  setup do
    @connection = ActiveRecord::Base.connection
    @add_keys = AddUserForeignKeysToListeningPollsAndGaps.new
    @validate_keys = ValidateUserForeignKeysOnListeningPollsAndGaps.new
    @source = ListeningSource.create!(user: history_user, provider: "spotify", external_account_id: "test",
                                      connected_at: Time.current)
    # Reconstruct the pre-migration schema inside this test's transaction.
    capture_io { @add_keys.exec_migration(@connection, :down) }
  end

  test "validates both foreign keys when legacy rows match the source owner" do
    poll = create_poll(@source.user_id)
    gap = create_gap(@source.user_id)
    capture_io { @add_keys.exec_migration(@connection, :up) }
    assert_equal [ false, false ], validation_states

    capture_io { @validate_keys.exec_migration(@connection, :up) }
    assert_equal [ true, true ], validation_states
    assert ListeningPoll.exists?(poll.id)
    assert ListeningGap.exists?(gap.id)
    assert_db_rejects(ActiveRecord::InvalidForeignKey) { create_poll(SecureRandom.uuid) }
  end

  test "reports orphaned or mismatched legacy rows and leaves both constraints unvalidated" do
    poll = create_poll(SecureRandom.uuid)
    gap = create_gap(history_user("other").id)
    capture_io { @add_keys.exec_migration(@connection, :up) }

    out, = capture_io { @validate_keys.exec_migration(@connection, :up) }
    assert_match(/WARNING: leaving listening user foreign keys NOT VALID/, out)
    assert_match(/listening_polls.{0,6}\{"missing_users" ?=> ?1, "source_user_mismatches" ?=> ?1\}/, out)
    assert_match(/listening_gaps.{0,6}\{"missing_users" ?=> ?0, "source_user_mismatches" ?=> ?1\}/, out)
    assert_equal [ false, false ], validation_states
    assert ListeningPoll.exists?(poll.id)
    assert ListeningGap.exists?(gap.id)
    assert_db_rejects(ActiveRecord::InvalidForeignKey) { create_gap(SecureRandom.uuid) }
  end

  private

  def create_poll(user_id)
    ListeningPoll.create!(listening_source: @source, user_id: user_id, trigger: "task", started_at: Time.current)
  end

  def create_gap(user_id)
    ListeningGap.create!(listening_source: @source, user_id: user_id, gap_from: 2.days.ago, gap_to: 1.day.ago, detected_at: Time.current)
  end

  def validation_states
    %i[listening_polls listening_gaps].map do |table|
      @connection.foreign_keys(table).find { |key| key.to_table == "users" }.validate?
    end
  end
end
