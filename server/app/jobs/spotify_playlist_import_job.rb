class SpotifyPlaylistImportJob < ApplicationJob
  def perform(run_id = nil)
    return SpotifyPlaylists::Runs.resume_stalled! unless run_id

    result = SpotifyPlaylists::Runs.with_active(run_id) { |run| import(run) }
    SpotifyTrackMbidJob.perform_later(run_id) if result == :resolve
  end

  private

  def import(run)
    return if run.catalogue_imported_at?

    run.update!(state: "running", started_at: run.started_at || Time.current, retry_at: nil, updated_at: Time.current)
    source = SpotifyPlaylists::Access.source_for(run.user)
    if SpotifyPlaylists::Access.needs_reconnect?(source)
      SpotifyPlaylists::Runs.finish!(run, "needs_reconnect", error: SpotifyPlaylists::Runs::RECONNECT)
      return
    end

    SpotifyPlaylists::Catalogue.new(source).import!
    tracks = SpotifyTrack.in_current_playlists(run.user)
    error = SpotifyPlaylists::LibraryCheck.new.check!(tracks)
    run.update!(catalogue_imported_at: Time.current, last_error: error, counts: SpotifyPlaylists::Counts.for(run.user))
    :resolve
  rescue Spotify::Account::NotConnected, Spotify::Account::InsufficientScope, Spotify::Error::Unauthorized
    SpotifyPlaylists::Runs.finish!(run, "needs_reconnect", error: SpotifyPlaylists::Runs::RECONNECT)
  rescue Spotify::Error::RateLimited => error
    wait = error.retry_after
    wait = [ wait, Spotify::Client::QUOTA_COOL_DOWN ].max if error.is_a?(Spotify::Error::QuotaExceeded)
    SpotifyPlaylists::Runs.retry_later(run, wait) { |at| retry_job(wait_until: at) }
  rescue Spotify::Error::Unavailable
    if executions < 5
      SpotifyPlaylists::Runs.retry_later(run, executions**4 + 2) { |at| retry_job(wait_until: at) }
    else
      SpotifyPlaylists::Runs.finish!(run, "failed", error: "Spotify could not be reached or returned invalid playlist data")
    end
  rescue Spotify::Error
    SpotifyPlaylists::Runs.finish!(run, "failed", error: "Spotify rejected the playlist request")
  end
end
