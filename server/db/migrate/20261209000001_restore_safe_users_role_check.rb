# users_role (20261207000001) was written `role IN (...)` on a string column, which comes back from a
# pg_restore with a different definition, so the backup job's schema comparison fails (the same
# "Schema gotcha" as 20261106000002). The `role::text IN (...)` form survives a restore unchanged.
# Same allowed values, same behaviour; forward-only in production (the down restores the earlier
# spelling for the disposable test database only).
class RestoreSafeUsersRoleCheck < ActiveRecord::Migration[8.1]
  def up = swap("role::text IN ('member', 'admin')")

  def down = swap("role IN ('member', 'admin')")

  private

  def swap(expression)
    remove_check_constraint :users, name: "users_role"
    add_check_constraint :users, expression, name: "users_role"
  end
end
