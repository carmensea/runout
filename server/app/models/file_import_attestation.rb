class FileImportAttestation < ApplicationRecord
  include HistoryStorage

  belongs_to :file_import
  belongs_to :listening_observation
end
