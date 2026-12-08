class CreateInvitations < ActiveRecord::Migration[8.1]
  def change
    create_table :invitations do |t|
      t.string :code_digest, null: false
      t.references :created_by, type: :uuid, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :note, limit: 120
      t.datetime :expires_at, null: false
      t.datetime :redeemed_at
      t.references :redeemed_by, type: :uuid, foreign_key: { to_table: :users, on_delete: :nullify }
      t.datetime :revoked_at
      t.timestamps
      t.index :code_digest, unique: true
      t.check_constraint "redeemed_by_id IS NULL OR redeemed_at IS NOT NULL", name: "invitations_redemption"
    end
  end
end
