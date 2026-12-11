class AddSetupToInvitations < ActiveRecord::Migration[8.1]
  def change
    add_column :invitations, :setup, :boolean, default: false, null: false
  end
end
