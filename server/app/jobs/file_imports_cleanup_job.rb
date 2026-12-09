class FileImportsCleanupJob < ApplicationJob
  queue_as :default

  def perform
    FileImport.where(state: %w[parsing received]).where(updated_at: ...1.day.ago).find_each do |import|
      import.with_lock do
        if %w[parsing received].include?(import.state) && import.updated_at < 1.day.ago
          import.update!(state: "failed", error_code: "internal", finished_at: Time.current)
        end
      end
    rescue ActiveRecord::RecordNotFound
      next
    end

    FileImport.where(state: "done").or(FileImport.where(state: "failed", finished_at: ..7.days.ago)).find_each do |import|
      import.with_lock do
        if import.state == "done" || (import.state == "failed" && import.finished_at <= 7.days.ago)
          SpotifyHistory::RawFiles.remove(import)
        end
      end
    rescue ActiveRecord::RecordNotFound
      next
    end
    SpotifyHistory::RawFiles.remove_orphans
  end
end
