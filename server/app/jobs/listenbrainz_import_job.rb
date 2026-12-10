class ListenbrainzImportJob < ApplicationJob
  queue_as :default
  limits_concurrency to: 1, key: ->(_id, user_id) { user_id }, duration: 1.hour

  def perform(id, user_id)
    import = FileImport.find_by(id: id, user_id: user_id, provider: "listenbrainz")
    return unless import

    completed = ListeningStorage.writing_for("listenbrainz_import") do
      next false unless claim(import)

      parse_claim(import)
    end
    FileImports::RawFiles.remove(import) if completed
  rescue ListeningStorage::DisabledError
    mark_disabled(import)
  end

  private

  def claim(import)
    import.with_lock do
      next false unless import.state == "received"
      import.update!(state: "parsing", started_at: Time.current.floor(6))
    end
  rescue ActiveRecord::RecordNotFound
    false
  end

  def parse_claim(import)
    started_at = import.started_at
    parsed = ListenbrainzImport::Parse.new(FileImports::RawFiles.path(import), ignored_files: import.counts.fetch("ignored_files", 0))
    ActiveRecord::Base.logger.silence(Logger::UNKNOWN) { parsed.record!(import) }
    import.with_lock do
      next false unless active_claim?(import, started_at)
      import.update!(state: "done", counts: parsed.counts, finished_at: Time.current)
    end
  rescue ListeningStorage::DisabledError
    fail_import(import, started_at, "storage_disabled")
    false
  rescue ListenbrainzImport::Error => error
    fail_import(import, started_at, error.code)
    false
  rescue StandardError
    fail_import(import, started_at, "internal")
    false
  end

  def mark_disabled(import)
    import&.with_lock { import.update!(state: "failed", error_code: "storage_disabled", finished_at: Time.current) if import.state == "received" }
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def fail_import(import, started_at, code)
    import.with_lock { import.update!(state: "failed", error_code: code, finished_at: Time.current) if active_claim?(import, started_at) }
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def active_claim?(import, started_at) = import.state == "parsing" && import.started_at == started_at
end
