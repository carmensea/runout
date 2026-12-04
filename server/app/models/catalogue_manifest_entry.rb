# One catalogue link an identity manifest changed (Catalogue::Manifest). Kept after a reversal, with
# who reverted it and when.
class CatalogueManifestEntry < ApplicationRecord
  include HistoryStorage

  LEVELS = %w[artist album track].freeze
  STATES = %w[applied reverted].freeze

  belongs_to :user
  belongs_to :name_variant
  belongs_to :applied_by, class_name: "User", optional: true
  belongs_to :reverted_by, class_name: "User", optional: true

  validates :level, inclusion: { in: LEVELS }
  validates :state, inclusion: { in: STATES }
  validates :row_key, :row, :target_id, :applied_at, presence: true

  scope :applied, -> { where(state: "applied") }

  def model = Catalogue::Matcher::MODELS.fetch(level)
  def target = model.find_by(id: target_id)
  def previous = previous_id && model.find_by(id: previous_id)
end
