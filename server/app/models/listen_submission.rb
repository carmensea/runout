# One request body a listening client submitted to Runout's ListenBrainz-compatible API
# (docs/navidrome-plan.md §1), kept verbatim before the client is told "ok". Navidrome::Ingest turns
# it into observations and plays; until then, and whenever that fails, the body stays here to be
# processed again. "Playing now" reports are not kept here: they are never plays.
#
# States: `pending` (stored, not yet processed), `processing` (claimed by a worker), `processed`,
# `failed` (to be retried at `next_attempt_at`), `rejected` (malformed: kept for inspection and
# manual reprocessing, never retried by itself).
class ListenSubmission < ApplicationRecord
  include HistoryStorage

  STATES = %w[pending processing processed failed rejected].freeze

  belongs_to :listening_source
  belongs_to :user

  validates :state, inclusion: { in: STATES }
  validates :body, :received_at, presence: true

  # Never the body (artist and track names) in logs or inspect output.
  def inspect = "#<ListenSubmission id=#{id.inspect} state=#{state.inspect} listens=#{listens_count.inspect}>"
end
