class SpotifyPlaylist < ApplicationRecord
  belongs_to :user
  belongs_to :listening_source
  has_many :entries, -> { order(:position) }, class_name: "SpotifyPlaylistEntry", dependent: nil

  validates :spotify_id, presence: true
  validates :status, inclusion: { in: %w[readable unreadable] }
  validate :source_belongs_to_user

  scope :current, -> { where(removed_at: nil) }

  private

  def source_belongs_to_user
    errors.add(:listening_source, :invalid) unless listening_source&.user_id == user_id && listening_source&.provider == "spotify"
  end
end
