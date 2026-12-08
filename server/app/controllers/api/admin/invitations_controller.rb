module Api
  module Admin
    class InvitationsController < BaseController
      def index
        render json: Invitation.includes(:created_by, :redeemed_by).order(created_at: :desc, id: :desc).map(&:as_api_json)
      end

      def create
        code, invitation = Invitations.issue_with_record!(admin: Current.user, note: params[:note], days: params.fetch(:days, 7))
        log_write("issue_invitation", invitation)
        render json: { invitation: invitation.as_api_json, code: code }, status: :created
      rescue Invitations::InvalidDetails
        render json: { error: "invalid_invitation_details" }, status: :unprocessable_content
      end

      def destroy
        invitation = Invitation.find(params[:id])
        revoked = invitation.with_lock do
          invitation.active? && invitation.update!(revoked_at: Time.current)
        end
        return render json: { error: "invite_inactive" }, status: :conflict unless revoked

        log_write("revoke_invitation", invitation)
        head :no_content
      end
    end
  end
end
