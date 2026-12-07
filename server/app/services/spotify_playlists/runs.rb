module SpotifyPlaylists
  module Runs
    STALE_AFTER = 2.hours
    RECOVERY_DELAY = 5.minutes
    RECONNECT = "Reconnect Spotify in Settings to grant playlist and library access".freeze

    module_function

    def start!(user)
      run, started = user.with_lock do
        active = SpotifyPlaylistImport.active.where(user: user)
        active.where(state: "running", updated_at: ...STALE_AFTER.ago)
              .update_all(state: "failed", finished_at: Time.current, last_error: "Spotify playlist import timed out", updated_at: Time.current)
        current = active.first
        current ? [ current, false ] : [ SpotifyPlaylistImport.create!(user: user), true ]
      end
      SpotifyPlaylistImportJob.perform_later(run.id) if started
      [ run, started ]
    end

    def resume_stalled!
      return unless Access.enabled?

      now = Time.current
      active = SpotifyPlaylistImport.active.where(updated_at: ...(now - RECOVERY_DELAY))
      active.where(retry_at: nil).or(active.where(retry_at: ..now)).find_each do |run|
        next unless Access.available?(run.user)

        job = run.catalogue_imported_at? ? SpotifyTrackMbidJob : SpotifyPlaylistImportJob
        job.perform_later(run.id)
      end
    end

    # Both phases use the same session lock. No transaction or pacing row is held while doing HTTP.
    def with_active(run_id)
      return unless Access.enabled?

      run = SpotifyPlaylistImport.active.includes(:user).find_by(id: run_id)
      return unless run && Access.available?(run.user)

      SpotifyPlaylistImport.with_connection do |conn|
        key = ActiveRecord::Relation::QueryAttribute.new("lock_key", "spotify-playlist-import:#{run.user_id}", ActiveRecord::Type::String.new)
        locked = conn.exec_query("SELECT pg_try_advisory_lock(hashtextextended($1, 0))", "Spotify playlist import", [ key ]).rows.dig(0, 0)
        next unless locked

        begin
          run.reload
          yield run if run.state.in?(%w[queued running]) && (run.retry_at.nil? || run.retry_at <= Time.current)
        ensure
          conn.exec_query("SELECT pg_advisory_unlock(hashtextextended($1, 0))", "Spotify playlist import", [ key ])
        end
      end
    end

    def retry_later(run, seconds)
      retry_at = Time.current + [ seconds.to_f.ceil, 1 ].max.seconds
      run.update!(retry_at: retry_at)
      yield retry_at
    end

    def finish!(run, state, error: run.last_error)
      # An operator may already have started a replacement after this run timed out.
      SpotifyPlaylistImport.active.where(id: run.id).update_all(
        state: state, finished_at: Time.current, last_error: error, counts: Counts.for(run.user), retry_at: nil, updated_at: Time.current
      )
    end
  end
end
