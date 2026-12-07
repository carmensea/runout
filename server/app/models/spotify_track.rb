class SpotifyTrack < ApplicationRecord
  belongs_to :user

  validates :spotify_track_key, presence: true
  validates :mbid_status, inclusion: { in: %w[pending found not_found ambiguous no_isrc error] }
  validates :library_status, inclusion: { in: %w[unknown present missing] }

  def self.in_current_playlists(user)
    playlist_ids = SpotifyPlaylist.current.where(user: user).select(:id)
    entries = SpotifyPlaylistEntry.reorder(nil).where(spotify_playlist_id: playlist_ids)
    where(user: user, id: entries.select(:spotify_track_id))
  end

  scope :mbid_work, ->(cutoff) { where(mbid_status: "pending").or(where(mbid_status: "error", mbid_checked_at: ...cutoff)) }
end
