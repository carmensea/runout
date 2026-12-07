class SpotifyPlaylistEntry < ApplicationRecord
  belongs_to :spotify_playlist
  belongs_to :spotify_track

  validate :track_belongs_to_playlist_user

  private

  def track_belongs_to_playlist_user
    errors.add(:spotify_track, :invalid) unless spotify_playlist&.user_id == spotify_track&.user_id
  end
end
