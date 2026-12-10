module SpotifyHistory
  module Removal
    module_function

    def call(import, by:)
      storage_provider = import.provider == "listenbrainz" ? "listenbrainz_import" : import.provider
      ListeningStorage.writing_for(storage_provider, removing_file_import: true) do
        import.with_lock do
          next false if import.state == "parsing"

          Listening::Recorder.lock_history!(import.user_id)
          observations = import.attested_observations.where(user_id: import.user_id)
          created_ids = observations.where(link_state: "created").where.not(scrobble_id: nil).pluck(:scrobble_id)
          observations.to_a.each { |observation| remove_attestation(import, observation) }

          Scrobble.present.where(user_id: import.user_id, id: created_ids, source: import.provider)
                  .where.not(id: ListeningObservation.where.not(scrobble_id: nil).select(:scrobble_id)).find_each do |play|
            play.update!(removed_at: Time.current)
            ReviewDecision.record!(play, :removed, source: "file_import", by: by, file_import_id: import.id, scrobble_id: play.id)
          end
          import.destroy!
        end
      end.tap { |removed| FileImports::RawFiles.remove(import) if removed }
    end

    def remove_attestation(import, observation)
      observation.file_import_attestations.find_by(file_import: import)&.destroy!
      return unless observation.file_import_id == import.id

      replacement = observation.file_import_attestations.order(:id).first
      replacement ? observation.update!(file_import_id: replacement.file_import_id) : observation.destroy!
    end
  end
end
