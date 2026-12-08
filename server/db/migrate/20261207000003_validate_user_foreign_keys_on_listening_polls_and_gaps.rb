class ValidateUserForeignKeysOnListeningPollsAndGaps < ActiveRecord::Migration[8.1]
  TABLES = %i[listening_polls listening_gaps].freeze

  def up
    counts = TABLES.to_h do |table|
      row = connection.select_one(<<~SQL)
        SELECT count(*) FILTER (WHERE users.id IS NULL) AS missing_users,
               count(*) FILTER (WHERE child.user_id IS DISTINCT FROM listening_sources.user_id) AS source_user_mismatches
          FROM #{connection.quote_table_name(table)} AS child
          JOIN listening_sources ON listening_sources.id = child.listening_source_id
          LEFT JOIN users ON users.id = child.user_id
      SQL
      [ table, row ]
    end
    if counts.values.any? { |row| row.values.any?(&:positive?) }
      say "WARNING: leaving listening user foreign keys NOT VALID (#{counts.inspect})"
      return
    end

    TABLES.each { |table| validate_foreign_key table, :users }
  end

  def down
    TABLES.each do |table|
      remove_foreign_key table, :users
      add_foreign_key table, :users, on_delete: :cascade, validate: false
    end
  end
end
