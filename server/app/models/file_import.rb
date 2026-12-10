class FileImport < ApplicationRecord
  include HistoryStorage

  PROVIDER = "spotify_history".freeze
  PROVIDERS = [ PROVIDER, "listenbrainz" ].freeze

  belongs_to :user
  belongs_to :listening_source
  has_many :observations, class_name: "ListeningObservation"
  has_many :file_import_attestations, dependent: :delete_all
  has_many :attested_observations, through: :file_import_attestations, source: :listening_observation

  validates :provider, inclusion: { in: PROVIDERS }

  def status_json
    { id: id, provider: provider, state: state, originalFilename: original_filename, createdAt: created_at.iso8601,
      finishedAt: finished_at&.iso8601, counts: counts, errorCode: error_code }
  end
end
