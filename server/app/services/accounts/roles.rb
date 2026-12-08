module Accounts
  module Roles
    class LastAdmin < StandardError; end

    module_function

    def set!(user, role)
      raise ArgumentError, "Unknown account role" unless %w[member admin].include?(role)

      with_locked_account(user) do |admins|
        yield user if block_given?
        next false if user.role == role

        ensure_another_admin!(user, admins) if role == "member"
        user.update!(role: role)
        true
      end
    end

    def with_locked_account(user)
      User.transaction do
        admins = User.where(role: "admin").order(:id).lock.to_a
        user.lock!
        yield admins
      end
    end

    def ensure_another_admin!(user, admins)
      raise LastAdmin if user.admin? && admins.none? { |admin| admin.id != user.id }
    end
  end
end
