module SpotifyHistory
  module Removal
    module_function

    def call(import, by:)
      ListeningStorage.writing_for(import.provider, removing_file_import: true) do
        import.with_lock do
          next false if import.state == "parsing"

          Listening::Recorder.lock_history!(import.user_id)
          observations = import.observations.where(user_id: import.user_id)
          created_ids = observations.where(link_state: "created").where.not(scrobble_id: nil).pluck(:scrobble_id)
          observations.delete_all

          Scrobble.present.where(user_id: import.user_id, id: created_ids, source: import.provider)
                  .where.not(id: ListeningObservation.where.not(scrobble_id: nil).select(:scrobble_id)).find_each do |play|
            play.update!(removed_at: Time.current)
            ReviewDecision.record!(play, :removed, source: "file_import", by: by, file_import_id: import.id, scrobble_id: play.id)
          end
          import.destroy!
        end
      end.tap { |removed| RawFiles.remove(import) if removed }
    end
  end
end
