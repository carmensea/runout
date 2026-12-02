namespace :deploy do
  desc "Production only: prepare the databases at container start (docs/railway-deployment.md)"
  task release: :environment do
    abort "deploy:release runs only in production" unless Rails.env.production?

    fresh = DatabaseRelease.check!
    Rake::Task["db:prepare"].invoke
    # A restored archive arrives marked "development", which would disarm Rails' production guards.
    Rake::Task["db:environment:set"].invoke
    Rake::Task["taxonomy:seed"].invoke if fresh
  end

  desc "Read-only: can this server decrypt every stored credential? Counts only, never a value (docs/voyager-migration.md §4)"
  task verify_credentials: :environment do
    results = { "identities" => Identity, "listening_sources" => ListeningSource }.transform_values do |model|
      tally = { "stored" => 0, "decrypted" => 0, "failed" => 0 }
      model.where.not(credentials: nil).find_each do |record|
        tally["stored"] += 1
        record.credentials
        tally["decrypted"] += 1
      rescue ActiveRecord::Encryption::Errors::Base
        tally["failed"] += 1
      end
      tally
    end
    puts results.to_json
    abort "Some credentials do not decrypt with this server's ACTIVE_RECORD_ENCRYPTION_* keys." if results.values.sum { |t| t["failed"] }.positive?
  end
end
