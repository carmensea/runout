module HistoryImport
  # "Sync from Last.fm" (Settings → Sources; docs/spotify-plan.md §5, docs/real-import-runbook.md):
  # the owner starts one synchronisation by hand. It is the ordinary `sync` run (HistoryImport::Sync),
  # from the frontier, where the last successful import or sync stopped (less the usual lookback),
  # to now; Last.fm plays already stored from Spotify or Navidrome are linked, not inserted
  # (LastfmLinker).
  #
  # Three switches, all needed:
  # - LASTFM_SYNC_ENABLED: the button and its endpoint exist at all;
  # - LASTFM_SYNC_ALLOWED_USERNAMES: the Last.fm usernames (of the user's linked Last.fm identity,
  #   case-insensitive) who may use it; empty means nobody. Everyone else sees no button and gets 404;
  # - LASTFM_HISTORY_STORAGE_ENABLED: storing Last.fm history at all (HistoryImport). Without it the
  #   button is hidden and the endpoint answers 404, as for anyone not listed.
  #
  # One run at a time per user (ImportRun's unique active index): a second click while a sync, import
  # or check runs starts nothing and reports the run in progress.
  module ManualSync
    ENABLED_VALUES = %w[true 1].freeze

    module_function

    def enabled? = ENABLED_VALUES.include?(Rails.configuration.x.lastfm_sync_enabled.to_s.strip.downcase)

    def allowed_usernames
      Array(Rails.configuration.x.lastfm_sync_allowed_usernames).map { |name| Lastfm::AccountPolicy.normalize(name) }.reject(&:empty?).uniq
    end

    # All three gates hold: this switch, history storage, and the user's linked Last.fm account is
    # one of the listed ones. Otherwise the button is hidden and the endpoint answers 404.
    def available?(user)
      return false unless enabled? && HistoryImport.enabled? && user

      identity = Identity.find_by(user_id: user.id, provider: Identity::LASTFM)
      identity.present? && identity.revoked_at.nil? && allowed_usernames.include?(Lastfm::AccountPolicy.normalize(identity.username))
    end

    # Starts a sync, or returns the one already running. Returns [run, started?]. Raises
    # Sync::NotEligible (with the reason) and DisabledError as Sync.start! does.
    def start!(user, now: Time.current)
      HistoryImport.ensure_enabled!
      active = ImportRun.active.where(user_id: user.id).order(:created_at).last
      return [ active, false ] if active

      [ Sync.start!(user, kind: "sync", now: now), true ]
    rescue Sync::Busy
      [ ImportRun.active.where(user_id: user.id).order(:created_at).last, false ]
    end

    # What Settings shows: nil unless available to the user.
    def status(user)
      return nil unless available?(user)

      runs = ImportRun.where(user_id: user.id).where.not(kind: "full")
      active = ImportRun.active.where(user_id: user.id).order(:created_at).last
      last = runs.where(state: %w[completed failed cancelled]).order(:finished_at).last
      frontier = ImportWindow.live.where(user_id: user.id).maximum(:window_to)
      reason = Sync.ineligible_reason(user)&.to_s if active.nil?
      { canStart: reason.nil? && active.nil?, reason: reason,
        syncedThrough: frontier&.iso8601, activeRun: active && run_json(active), lastRun: last && run_json(last) }
    end

    def run_json(run)
      { id: run.id, kind: run.kind, state: run.state, startedAt: run.started_at&.iso8601, finishedAt: run.finished_at&.iso8601,
        from: run.history_from&.iso8601, to: run.cutoff_at&.iso8601, added: run.committed_scrobbles, linked: linked_for(run),
        error: run.last_error.presence && run.last_error.to_s.lines.first.to_s.strip.truncate(200) }
    end

    # Last.fm plays this run linked to another source's play or held, from its windows' check summaries.
    def linked_for(run)
      ImportWindow.where(import_run_id: run.id).pluck(:last_check_summary).compact.each_with_object(Hash.new(0)) do |summary, total|
        summary.each { |k, n| total[k.delete_prefix("linked_")] += n.to_i if k.start_with?("linked_") || k == "held" }
      end
    end
  end
end
