require "test_helper"

# "Sync from Last.fm" (HistoryImport::ManualSync; docs/spotify-plan.md §5): behind LASTFM_SYNC_ENABLED,
# only for the listed Last.fm usernames, only with history storage on, one run at a time. The recurring
# tick needs LASTFM_SYNC_AUTOMATIC as well. Synthetic data only; no Last.fm request is made.
class LastfmSyncButtonTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include HistoryHelpers

  setup do
    @config = %i[lastfm_sync_enabled lastfm_sync_allowed_usernames lastfm_sync_automatic].to_h { |k| [ k, Rails.configuration.x.public_send(k) ] }
    sign_in_via_lastfm(username: "listener")
    @user = User.sole
  end

  teardown { @config.each { |k, v| Rails.configuration.x.public_send("#{k}=", v) } }

  def switch_on!(names = [ "listener" ])
    Rails.configuration.x.lastfm_sync_enabled = "true"
    Rails.configuration.x.lastfm_sync_allowed_usernames = names
  end

  def imported!
    @user.lastfm_connection.update!(history_state: "imported")
    ImportRun.create!(user: @user, kind: "full", state: "completed", started_at: 1.hour.ago, finished_at: 1.hour.ago)
    window(@user, from: 1.day.ago.beginning_of_month, to: 1.hour.ago.beginning_of_minute, state: "committed", committed_at: 1.hour.ago,
                  committed_count: 0, validated_at: 1.hour.ago)
  end

  def sync! = post("/api/listening-sources/lastfm/sync", headers: same_origin_headers, as: :json)
  def lastfm_status = (get("/api/listening-sources") && response.parsed_body["lastfm"])

  test "hidden and 404 while switched off, for an account not listed, and with no account listed" do
    imported!
    [ [ "false", [ "listener" ] ], [ "true", [] ], [ "true", [ "someone_else" ] ] ].each do |enabled, names|
      Rails.configuration.x.lastfm_sync_enabled = enabled
      Rails.configuration.x.lastfm_sync_allowed_usernames = names
      assert_nil lastfm_status["sync"], [ enabled, names ].inspect
      sync!
      assert_response :not_found
    end
    assert_equal 1, ImportRun.count, "nothing started"
  end

  test "the listed account (any case) sees it, but only with history storage on: hidden and 404 otherwise" do
    imported!
    switch_on!([ " LISTENER " ])
    assert_equal [ true, nil ], lastfm_status["sync"].values_at("canStart", "reason")

    Rails.configuration.x.history_import_enabled = "false"
    assert_nil lastfm_status["sync"]
    sync!
    assert_response :not_found
    assert_equal 1, ImportRun.count
  end

  test "the account feature grants access with an empty allowlist and requires both switches" do
    imported!
    @user.update!(features: [ "lastfm_sync" ])
    switch_on!([])
    assert_equal true, lastfm_status.dig("sync", "canStart")
    Rails.configuration.x.lastfm_sync_enabled = "false"
    assert_nil lastfm_status["sync"]
    sync!
    assert_response :not_found
  end

  test "before the import has completed it can't start" do
    switch_on!
    assert_equal "not_imported", lastfm_status["sync"]["reason"]
    sync!
    assert_response :conflict
    assert_equal "not_eligible", response.parsed_body["error"]
  end

  test "a click starts one sync from the frontier; a second click while it runs starts nothing" do
    imported!
    switch_on!
    assert_equal true, lastfm_status["sync"]["canStart"]
    assert_enqueued_jobs(1, only: ImportRunJob) { sync! }
    assert_response :accepted
    run = ImportRun.find(response.parsed_body["runId"])
    assert_equal [ "sync", "planning" ], [ run.kind, run.state ]
    assert_equal run.id, response.parsed_body.dig("sources", "lastfm", "sync", "activeRun", "id")

    assert_no_enqueued_jobs(only: ImportRunJob) { sync! }
    assert_response :ok
    assert_equal [ false, run.id ], response.parsed_body.values_at("started", "runId")
    assert_equal 1, ImportRun.where(kind: "sync").count
  end

  test "the recurring tick starts nothing unless automatic sync is switched on too" do
    imported!
    SyncScheduleJob.perform_now
    assert_equal 0, ImportRun.where(kind: "sync").count, "storage alone doesn't schedule syncs"

    Rails.configuration.x.lastfm_sync_automatic = "true"
    SyncScheduleJob.perform_now
    assert_equal 1, ImportRun.where(kind: %w[sync catch_up reconcile]).count
  end
end
