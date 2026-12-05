# The rollback from Voyager to Railway (docs/voyager-migration.md §7, R2): every user's listening events,
# all sources, recorded since a moment. FILE=- reads or writes the standard streams, for `railway ssh`
# and `docker compose exec -T`; reports then go to standard error. Nothing printed holds a name, a
# credential or a token: counts, times, event IDs and hashes only.
namespace :archive do
  delta_input = ->(path) { path == "-" ? $stdin : path }
  say = ->(path, line) { path == "-" ? warn(line) : puts(line) }
  verification = lambda do |path, v|
    say.(path, "Expected #{v.expected[:counts].to_json} #{v.expected[:fingerprint]}")
    say.(path, "Found    #{v.found[:counts].to_json} #{v.found[:fingerprint]}")
    v.problems.each { |line| say.(path, "  problem: #{line}") }
  end

  desc "Read-only: write every user's listening events recorded since SINCE (ISO 8601) to FILE (a new file, or - for stdout)"
  task export_since: :environment do
    since = Time.iso8601(ENV.fetch("SINCE"))
    path = ENV.fetch("FILE")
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
       "ACCEPT_CONFLICTS=<n> commits despite exactly n listed conflicts"
  task merge_since: :environment do
    path = ENV.fetch("FILE")
    dry_run = ENV["DRY_RUN"] == "1"
    report = Listening::DeltaMerge.new(delta_input.(path))
                                  .run!(confirm_database: ENV["CONFIRM_DATABASE"], dry_run: dry_run, accept_conflicts: ENV["ACCEPT_CONFLICTS"])
    v = report.verification
    say.(path, "Tally: #{report.tally.to_json}")
    say.(path, "Not carried by the export: #{report.uncarried.to_json}")
    say.(path, "Conflicts (left for a person, nothing forced): #{report.conflicts.size}")
    report.conflicts.each { |line| say.(path, "  conflict: #{line}") }
    verification.(path, v)
    if dry_run
      say.(path, v.ok && report.conflicts.empty? ? "RESULT: DRY RUN OK (rolled back)" : "RESULT: DRY RUN NOT CLEAN (rolled back)")
      exit(v.ok && report.conflicts.empty? ? 0 : 1)
    end
    say.(path, report.committed ? "RESULT: COMMITTED#{v.ok ? " AND VERIFIED" : " WITH ACCEPTED CONFLICTS"}" : "RESULT: NOT COMMITTED (rolled back)")
    exit(report.committed ? 0 : 1)
  rescue Listening::DeltaMerge::Refused => e
    abort "RESULT: REFUSED: #{e.message}"
  end

  desc "Read-only: check that every event in a delta FILE (or - for stdin) is in this database, by counts and fingerprint. CONFIRM_DATABASE=<its name>"
  task verify_since: :environment do
    path = ENV.fetch("FILE")
    v = Listening::DeltaMerge.new(delta_input.(path)).verify!(confirm_database: ENV["CONFIRM_DATABASE"])
    verification.(path, v)
    say.(path, v.ok ? "VERIFIED" : "NOT VERIFIED")
    exit(v.ok ? 0 : 1)
  rescue Listening::DeltaMerge::Refused => e
    abort "REFUSED: #{e.message}"
  end
end
