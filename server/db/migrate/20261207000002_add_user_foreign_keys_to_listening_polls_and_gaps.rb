class AddUserForeignKeysToListeningPollsAndGaps < ActiveRecord::Migration[8.1]
  def change
    add_foreign_key :listening_polls, :users, on_delete: :cascade, validate: false
    add_foreign_key :listening_gaps, :users, on_delete: :cascade, validate: false
  end
end
