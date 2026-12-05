# The rollback from Voyager to Railway (docs/voyager-migration.md §7, R2): every user's listening events,
# all sources, recorded or changed since a moment. FILE=- reads or writes the standard streams, for
# `railway ssh` and `docker compose exec -T`; reports then go to standard error. Nothing printed holds a
# name, a credential or a token: counts, times, event IDs and hashes only.
namespace :archive do
  delta_input = ->(path) { path == "-" ? $stdin : path }
  say = ->(path, line) { path == "-" ? warn(line) : puts(line) }
  report_lines = lambda do |path, report|
    v = report.verification
    say.(path, "Tally: #{report.tally.to_json}")
    say.(path, "Not carried by the export: #{report.uncarried.to_json}")
    say.(path, "Conflicts (left as they are here, for a person): #{report.conflicts.size}#{" digest #{report.conflict_digest}" if report.conflict_digest}")
    report.conflicts.each { |c| say.(path, "  conflict: #{c}") }
    say.(path, "Expected #{v.expected[:counts].to_json} #{v.expected[:fingerprint]}")
    say.(path, "Found    #{v.found[:counts].to_json} #{v.found[:fingerprint]}")
    v.problems.each { |p| say.(path, "  problem: #{p}") }
  end

  desc "Read-only: write every user's listening events recorded or changed since SINCE (ISO 8601) to FILE (a new file, or - for stdout)"
  task export_since: :environment do
    since = Time.iso8601(ENV.fetch("SINCE"))
    path = ENV.fetch("FILE")
    if (expected = ENV["EXPECT_SOURCE_ID"])
      connection = ApplicationRecord.connection
      actual = connection.select_value("select system_identifier::text from pg_control_system()")
      abort "REFUSED: export source does not match the pinned database" unless connection.current_database == "runout" && actual == expected
    end
    export = Listening::DeltaExport.new(since: since)
    result = if path == "-"
      export.write($stdout)
    else
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| export.write(file) }
    end
    say.(path, "Exported since #{since.utc.iso8601}: #{result[:counts].to_json}, fingerprint #{result[:sha256]}")
    say.(path, "Not carried (rows written since then in other tables): #{export.uncarried.to_json}")
  rescue Errno::EEXIST
    abort "#{path} exists: refusing to overwrite it"
  end

  desc "Merge a delta FILE (or - for stdin) into this database. CONFIRM_DATABASE=<its name>; DRY_RUN=1 reports and rolls back; " \
       "ACCEPT_CONFLICTS=<digest from the dry run> commits despite exactly those conflicts"
  task merge_since: :environment do
    path = ENV.fetch("FILE")
    dry_run = ENV["DRY_RUN"] == "1"
    report = Listening::DeltaMerge.new(delta_input.(path))
                                  .run!(confirm_database: ENV["CONFIRM_DATABASE"], dry_run: dry_run, accept_conflicts: ENV["ACCEPT_CONFLICTS"])
    report_lines.(path, report)
    clean = report.verification.ok && report.conflicts.empty?
    if dry_run
      say.(path, clean ? "RESULT: DRY RUN OK (rolled back)" : "RESULT: DRY RUN NOT CLEAN (rolled back)#{" ACCEPTABLE AS #{report.conflict_digest}" if report.accepted}")
      exit(clean ? 0 : 1)
    end
    say.(path, report.committed ? "RESULT: COMMITTED #{clean ? "AND VERIFIED" : "WITH ACCEPTED CONFLICTS #{report.conflict_digest}"}" : "RESULT: NOT COMMITTED (rolled back)")
    exit(report.committed ? 0 : 1)
  rescue Listening::DeltaMerge::Refused => e
    abort "RESULT: REFUSED: #{e.message}"
  end

  desc "Check a merged delta FILE (or - for stdin): the merge run again and rolled back must change nothing and verify. " \
       "CONFIRM_DATABASE=<its name>; ACCEPT_CONFLICTS=<digest> if the merge accepted conflicts. Needs the same switches as the merge"
  task verify_since: :environment do
    path = ENV.fetch("FILE")
    ok, report = Listening::DeltaMerge.new(delta_input.(path)).verify!(confirm_database: ENV["CONFIRM_DATABASE"], accept_conflicts: ENV["ACCEPT_CONFLICTS"])
    report_lines.(path, report)
    result = if !ok then "NOT VERIFIED"
    elsif report.conflicts.any? then "VERIFIED WITH ACCEPTED CONFLICTS #{report.conflict_digest}"
    else "VERIFIED"
    end
    say.(path, result)
    exit(ok ? 0 : 1)
  rescue Listening::DeltaMerge::Refused => e
    abort "REFUSED: #{e.message}"
  end
end
