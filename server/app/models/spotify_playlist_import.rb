class SpotifyPlaylistImport < ApplicationRecord
  belongs_to :user

  validates :state, inclusion: { in: %w[queued running done failed needs_reconnect] }

  scope :active, -> { where(state: %w[queued running]) }
end
