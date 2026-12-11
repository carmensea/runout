namespace :selfhost do
  desc "Print a single-use 15-minute setup link for the first account"
  task setup_link: :environment do
    abort "selfhost: setup links require RUNOUT_SELF_HOSTED=true and RUNOUT_PASSKEYS_ENABLED=true" unless Runout.self_hosted? && Passkeys.enabled?

    code = Invitations.issue_setup!
    puts "#{Rails.configuration.x.app_origin}/join#setup=#{code}"
  rescue Invitations::FirstAccountExists
    abort "selfhost: an account already exists. Use bin/rails 'auth:recovery_link[user_id,display_name]' if you need to recover access."
  end
end
