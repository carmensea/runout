module Api
  # GET /api/auth/link/:token: the operator's emergency link (bin/rails auth:recovery_link), an
  # operator link (auth:sign_in_as) or, in personal mode, an invitation (auth:invite_link). Recovery
  # and operator links sign in on the GET; an invitation only opens the welcome page, whose POST to
  # /api/auth/link/accept spends it, so link previews in chat apps can't use it up.
  class SignInLinksController < ApplicationController
    before_action :require_passkeys_enabled
    rate_limit store: Runout::RateLimitStore::STORE, to: 10, within: 1.minute, with: -> { rate_limited }

    # Link previews fetch what people paste into a chat; they get the front page, not a session.
    PREVIEW_FETCHERS = /Discordbot|Slackbot|Twitterbot|facebookexternalhit|WhatsApp|TelegramBot|LinkedInBot|Googlebot|bingbot|Applebot|SkypeUriPreview/i

    def show
      return redirect_to("/overview") if request.user_agent.to_s.match?(PREVIEW_FETCHERS)

      link = SignInLink.for_token(params[:token]) or return invalid_redirect
      if link.kind == "invitation"
        return invalid_redirect if Runout.hosted? || !link.redeemable?

        response.headers["Referrer-Policy"] = "no-referrer"
        return redirect_to("/welcome/accept?#{URI.encode_www_form(token: params[:token])}")
      end

      return invalid_redirect unless link.redeem!

      sign_in(link)
      redirect_to "/overview"
    end

    def accept
      return head :not_found if Runout.hosted?
      return render json: { error: "already_signed_in" }, status: :conflict if Current.user

      link = SignInLink.for_token(params[:token])
      unless link&.kind == "invitation" && SignInLink.transaction { link.redeem! && sign_in(link) }
        return render json: { error: "link_invalid" }, status: :unprocessable_content
      end

      render json: SessionState.for(link.user)
    end

    private

    def invalid_redirect = redirect_to("/overview?auth_error=link_invalid")

    def rate_limited
      return redirect_to("/overview?auth_error=rate_limited") if action_name == "show"

      render json: { error: "rate_limited" }, status: :too_many_requests
    end

    def sign_in(link)
      Rails.logger.warn("Operator #{link.kind} link used for user #{link.user_id}")
      start_session_for(link.user, operator: link.kind == "operator")
    end
  end
end
