module Api
  module Admin
    class BaseController < ApplicationController
      require_authentication
      before_action :require_admin

      private

      def enforce_operator_session
        return if Current.user && !Current.user.admin?

        super
      end

      def require_authenticated_user
        head :not_found unless Current.user
      end

      def require_admin
        head :not_found unless Current.user.admin?
      end

      def log_write(action, target)
        Rails.logger.warn("Admin #{action} by #{Current.user.id} on #{target.id}")
      end
    end
  end
end
