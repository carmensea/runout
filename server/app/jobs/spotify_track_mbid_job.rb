class SpotifyTrackMbidJob < ApplicationJob
  BATCH_SIZE = 25

  def perform(run_id)
    result = SpotifyPlaylists::Runs.with_active(run_id) do |run|
      resolve_batch(run) if run.catalogue_imported_at?
    end
    SpotifyTrackMbidJob.perform_later(run_id) if result == :continue
  end

  private

  def resolve_batch(run)
    run.update!(retry_at: nil, updated_at: Time.current)
    tracks = SpotifyTrack.in_current_playlists(run.user)
    pending = tracks.mbid_work(run.started_at - 1.day)
    resolver = SpotifyPlaylists::MbidResolver.new
    pending.order(:id).limit(BATCH_SIZE).each { |track| resolver.resolve!(track) }
    if pending.exists?
      :continue
    else
      finish(run, tracks)
    end
  rescue MusicBrainz::Client::RateLimited, Lastfm::Error::RateLimited => error
    SpotifyPlaylists::Runs.retry_later(run, error.retry_after) { |at| retry_job(wait_until: at) }
  end

  def finish(run, tracks)
    error = run.last_error
    if tracks.where(mbid_status: "found", mbid_checked_at: run.catalogue_imported_at..).exists?
      error = SpotifyPlaylists::LibraryCheck.new.check!(tracks)
    end
    SpotifyPlaylists::Runs.finish!(run, "done", error: error)
  end
end
