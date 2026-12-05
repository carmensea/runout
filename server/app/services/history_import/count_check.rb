module HistoryImport
  # The background half of the constant-cost status (docs/milestone-2-plan.md §15.7): counts the
  # Last.fm plays present in every committed period of a user (LastfmEntries.present_count: its own
  # plays and the reports it still lists), in one statement, and records the
  # result (present_count) and whether it disagrees with the period's committed_count
  # (count_mismatch_at, kept from the first time it was seen). SyncStatus reads those, so status
  # requests never count plays.
  #
  # Runs under the per-user lock that commits and review decisions take, so a count is never taken
  # halfway through a change to the same periods. Rows are touched only when a value changes.
  module CountCheck
    UPDATE_SQL = <<~SQL.freeze
      UPDATE import_windows w
         SET present_count = c.present,
             count_mismatch_at = CASE WHEN c.present = w.committed_count THEN NULL ELSE COALESCE(w.count_mismatch_at, :now) END,
             updated_at = :now
        FROM (SELECT w2.id,
                     (SELECT COUNT(*) FROM scrobbles s
                       WHERE s.user_id = w2.user_id AND s.source = 'lastfm' AND s.removed_at IS NULL
                         AND s.played_at >= w2.window_from AND s.played_at < w2.window_to)
                     + (SELECT COUNT(*) FROM listening_observations o
                         WHERE o.user_id = w2.user_id AND o.provider = 'lastfm' AND o.link_state IN ('linked', 'pending_review', 'duplicate')
                           AND o.later_values->>'missing_from_lastfm' IS NULL
                           AND o.reported_at >= w2.window_from AND o.reported_at < w2.window_to) AS present
                FROM import_windows w2
               WHERE w2.user_id = :user AND w2.state = 'committed') c
       WHERE w.id = c.id AND w.state = 'committed'
         AND (w.present_count IS DISTINCT FROM c.present OR (c.present = w.committed_count) = (w.count_mismatch_at IS NOT NULL))
    SQL

    module_function

    # Returns { checked:, mismatched: } for the user.
    def run!(user_id, now: Time.current)
      HistoryImport.ensure_enabled!
      ImportWindow.uncached do
        ImportWindow.transaction do
          ImportWindow.connection.execute(ImportWindow.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(hashtext(?))", "history:#{user_id}" ]))
          ImportWindow.connection.exec_update(ImportWindow.sanitize_sql_array([ UPDATE_SQL, { user: user_id, now: now } ]))
          scope = ImportWindow.live.committed.where(user_id: user_id)
          { checked: scope.count, mismatched: scope.where.not(count_mismatch_at: nil).count }
        end
      end
    end

    def run_all!(now: Time.current)
      ImportWindow.live.committed.distinct.pluck(:user_id).to_h { |user_id| [ user_id, run!(user_id, now: now) ] }
    end
  end
end
