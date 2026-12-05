require "test_helper"
require "rake"

# The rollback commands (docs/voyager-migration.md §7, R2): an export never overwrites a file, and the
# merge and verify commands end with a result line and an exit status the cutover scripts rely on.
class ArchiveDeltaTasksTest < ActiveSupport::TestCase
  include HistoryHelpers

  SINCE = Time.utc(2026, 12, 1, 9, 40, 0)

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.none? { |t| t.name == "archive:export_since" }
    @dir = Dir.mktmpdir
    @env = ENV.to_h.slice("SINCE", "FILE", "CONFIRM_DATABASE", "DRY_RUN")
    travel_to SINCE + 1.hour
    user = history_user
    scrobble(user, at: SINCE + 5.minutes)
  end

  teardown do
    travel_back
    %w[SINCE FILE CONFIRM_DATABASE DRY_RUN].each { ENV.delete(_1) }
    ENV.update(@env)
    FileUtils.remove_entry(@dir)
  end

  def run_task(name, **env)
    ENV.update(env.transform_keys(&:to_s))
    task = Rake::Task[name]
    task.reenable
    status = 0
    out, err = capture_io do
      task.invoke
    rescue SystemExit => e
      status = e.status
    end
    [ status, out + err ]
  end

  def as_database(identity)
    Listening::DeltaFingerprint.singleton_class.alias_method(:real_identity, :database_identity)
    Listening::DeltaFingerprint.define_singleton_method(:database_identity) { identity }
    yield
  ensure
    Listening::DeltaFingerprint.singleton_class.alias_method(:database_identity, :real_identity)
  end

  test "export refuses to overwrite a file; merge dry run and verify report with an exit status" do
    path = File.join(@dir, "delta.ndjson")
    status, = as_database("voyager") { run_task("archive:export_since", SINCE: SINCE.iso8601, FILE: path) }
    assert_equal 0, status
    first = File.read(path)

    status, output = run_task("archive:export_since", SINCE: SINCE.iso8601, FILE: path)
    assert_equal 1, status
    assert_match(/refusing to overwrite/, output)
    assert_equal first, File.read(path)

    database = ApplicationRecord.connection.current_database
    as_database("railway") do
      status, output = run_task("archive:merge_since", FILE: path, CONFIRM_DATABASE: database, DRY_RUN: "1")
      assert_equal [ 0, true ], [ status, output.include?("RESULT: DRY RUN OK") ]

      status, output = run_task("archive:verify_since", FILE: path, CONFIRM_DATABASE: database)
      assert_equal [ 0, true ], [ status, output.include?("VERIFIED") ]

      status, output = run_task("archive:merge_since", FILE: path, CONFIRM_DATABASE: "elsewhere", DRY_RUN: nil)
      assert_equal [ 1, true ], [ status, output.include?("RESULT: REFUSED") ]
    end
  end
end
