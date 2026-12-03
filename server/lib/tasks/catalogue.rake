namespace :catalogue do
  desc "Match name variants to canonical artists, albums and tracks (offline; refuses while history storage is off)"
  task match: :environment do
    count = Catalogue::Matcher.new.match_pending!
    open_reviews = CatalogueReview.open.group(:level, :kind).count
    puts "Matched #{count} name variants. Open reviews: #{open_reviews.empty? ? 'none' : open_reviews.map { |(l, k), n| "#{l} #{k}: #{n}" }.join(', ')}"
  end

  desc "Artist names without an ID that would join the one identified artist with that name (read-only; APPLY=1 to apply)"
  task infer_artists: :environment do
    inference = Catalogue::ArtistInference.new
    candidates = inference.candidates
    eligible, excluded = candidates.partition(&:eligible?)
    puts "Name-only artists sharing a name with an identified one: #{candidates.size}"
    puts "Would join their identified artist: #{eligible.size} (#{eligible.sum { |c| c.variant_ids.size }} name variants, " \
         "#{eligible.sum(&:plays)} plays; #{eligible.sum { |c| c.albums.size }} name-only albums and #{eligible.sum { |c| c.tracks.size }} " \
         "tracks join same-titled ones)"
    puts "Excluded: #{excluded.size}"
    excluded.group_by(&:excluded).each do |reason, list|
      puts "  #{reason}: #{list.size} (#{list.sum(&:plays)} plays)"
      list.sort_by { |c| -c.plays }.first(10).each { |c| puts format("    %-40s %6d plays", c.from.name, c.plays) }
    end
    next puts "Dry run: nothing changed. Run with APPLY=1 to apply." unless ENV["APPLY"] == "1"

    applied = inference.apply!(candidates)
    puts "Applied #{applied.size} inferences."
  end

  desc "Undo one artist inference: ID=<catalogue_inferences id>"
  task revert_inference: :environment do
    inference = CatalogueInference.applied.find(ENV.fetch("ID"))
    Catalogue::ArtistInference.new.revert!(inference)
    puts "Reverted inference #{inference.id} (#{inference.normalized_name})."
  end
end

# Identity manifests from the library pipeline (Catalogue::Manifest; docs/navidrome-plan.md §1.10).
# Dry run unless APPLY=1. Prints one JSON line per outcome, then a summary. Reads the file only; never
# writes it or the library.
namespace :catalogue do
  manifest_user = lambda do
    next User.find(ENV["USER_ID"]) if ENV["USER_ID"].present?

    users = User.limit(2).to_a
    abort "Several Runout accounts exist: give USER_ID=<uuid>." if users.size > 1
    users.first or abort "No Runout account exists."
  end

  print_report = lambda do |outcomes, applied|
    outcomes.each { |o| puts o.to_h.to_json }
    summary = outcomes.map { |o| o.status.to_s }.tally
    puts({ summary: summary, applied: applied }.to_json)
    warn "Dry run: nothing was changed. Run again with APPLY=1 to apply." unless applied
  end

  desc "Reconcile the catalogue with an identity manifest: FILE=<jsonl> [APPLY=1] [MIN_CONFIDENCE=high|medium] [USER_ID=]"
  task manifest: :environment do
    path = ENV.fetch("FILE") { abort "FILE=<identity-map.jsonl> is required." }
    manifest = Catalogue::Manifest.new(user: manifest_user.call, min_confidence: ENV.fetch("MIN_CONFIDENCE", "high"))
    lines = File.readlines(path, chomp: true)
    apply = ENV["APPLY"] == "1"
    report = apply ? manifest.apply!(lines, name: File.basename(path)) : manifest.plan(lines, name: File.basename(path))
    print_report.call(report.outcomes, apply)
  rescue ListeningStorage::DisabledError => e
    abort e.message
  end

  desc "Revert catalogue links a manifest changed: ID=<entry id> or BATCH=<batch> [APPLY=1]"
  task manifest_revert: :environment do
    entries = if ENV["ID"].present? then CatalogueManifestEntry.where(id: ENV["ID"])
    elsif ENV["BATCH"].present? then CatalogueManifestEntry.where(batch: ENV["BATCH"])
    else abort "ID=<entry id> or BATCH=<batch> is required."
    end
    user = manifest_user.call
    apply = ENV["APPLY"] == "1"
    print_report.call(Catalogue::Manifest.new(user: user).revert(entries, apply: apply), apply)
  rescue ListeningStorage::DisabledError => e
    abort e.message
  end
end
