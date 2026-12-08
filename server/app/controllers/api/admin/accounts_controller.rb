module Api
  module Admin
    class AccountsController < BaseController
      def index
        render json: User.order(:created_at, :id).map { |user| account_json(user) }
      end

      def update
        user = User.find(params[:id])
        role = params[:role]
        return render json: { error: "invalid_role" }, status: :unprocessable_content unless %w[member admin].include?(role)

        Accounts::Roles.set!(user, role)
        log_write("set_role", user)
        render json: account_json(user)
      rescue Accounts::Roles::LastAdmin
        render json: { error: "last_admin" }, status: :conflict
      end

      def features
        user = User.find(params[:id])
        feature, enabled = params.values_at(:feature, :enabled)
        unless User::FEATURES.include?(feature) && [ true, false ].include?(enabled)
          return render json: { error: "invalid_feature" }, status: :unprocessable_content
        end

        user.set_feature!(feature, enabled)
        log_write("set_feature", user)
        render json: account_json(user)
      end

      private

      def account_json(user)
        invitation = Invitation.find_by(redeemed_by_id: user.id)
        {
          id: user.id, displayName: user.display_name, role: user.role, features: user.features,
          createdAt: user.created_at.iso8601, lastActiveAt: user.sessions.maximum(:last_seen_at)&.iso8601,
          passkeys: user.webauthn_credentials.active.count, recoveryCodesLeft: user.recovery_codes.unused.count,
          invitedBy: invitation&.created_by&.display_name
        }
      end
    end
  end
end
