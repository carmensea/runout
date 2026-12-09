class SpotifyHistoryImportJob < ApplicationJob
  queue_as :default
  limits_concurrency to: 1, key: ->(_id, user_id) { user_id }, duration: 1.hour

  def perform(id, user_id)
    import = FileImport.find_by(id: id, user_id: user_id, provider: FileImport::PROVIDER)
    return unless import

    completed = ListeningStorage.writing_for(import.provider) do
      next false unless claim(import)

      parse_claim(import)
    end
    SpotifyHistory::RawFiles.remove(import) if completed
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
    ActiveRecord::Base.logger.silence(Logger::UNKNOWN) { parse_and_record(import, started_at) }
  rescue ListeningStorage::DisabledError
    fail_import(import, started_at, "storage_disabled")
    false
  rescue SpotifyHistory::Error => error
    fail_import(import, started_at, error.code)
    false
  rescue StandardError
    fail_import(import, started_at, "internal")
    false
  end

  def mark_disabled(import)
    import.with_lock do
      import.update!(state: "failed", error_code: "storage_disabled", finished_at: Time.current) if import.state == "received"
    end
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def parse_and_record(import, started_at)
    parsed = File.open(SpotifyHistory::RawFiles.path(import), "rb") do |io|
      SpotifyHistory::Parse.new(io, ignored_files: import.counts.fetch("ignored_files", 0))
    end

    import.with_lock do
      next false unless active_claim?(import, started_at)

      parsed.record!(import)
      import.update!(state: "done", counts: parsed.counts, finished_at: Time.current)
    end
  end

  def fail_import(import, started_at, code)
    import.with_lock do
      import.update!(state: "failed", error_code: code, finished_at: Time.current) if active_claim?(import, started_at)
    end
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def active_claim?(import, started_at) = import.state == "parsing" && import.started_at == started_at
end
