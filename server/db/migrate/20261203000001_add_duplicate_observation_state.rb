# A report a person confirmed is a retry of a play already recorded from the same source
# (Listening::Recorder, "possible retagged retry"; docs/navidrome-plan.md §1.9). It stays as evidence,
# attests no play and counts nothing, like a report still waiting for review.
#
# Constraints use the `::text IN (...)` form (20261106000003). Forward-only outside test databases.
class AddDuplicateObservationState < ActiveRecord::Migration[8.1]
  def up
    swap %w[created linked pending_review duplicate], %w[pending_review duplicate]
  end

  def down
    swap %w[created linked pending_review], %w[pending_review]
  end

  private

  def swap(states, without_play)
    list = ->(values) { values.map { |v| "'#{v}'" }.join(", ") }
    remove_check_constraint :listening_observations, name: "listening_observations_link_state"
    add_check_constraint :listening_observations, "link_state::text IN (#{list.(states)})", name: "listening_observations_link_state"
    remove_check_constraint :listening_observations, name: "listening_observations_scrobble"
    add_check_constraint :listening_observations, "(link_state::text IN (#{list.(without_play)})) = (scrobble_id IS NULL)",
                         name: "listening_observations_scrobble"
  end
end
