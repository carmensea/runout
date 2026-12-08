module Api
  class JoinsController < ApplicationController
    include WebauthnChallenge

    prepend_before_action :require_passkeys_enabled
    skip_before_action :enforce_operator_session
    before_action :require_signed_out
    rate_limit store: Runout::RateLimitStore::STORE, name: "minute", to: 10, within: 1.minute, with: -> { rate_limited }
    rate_limit store: Runout::RateLimitStore::STORE, name: "hour", to: 30, within: 1.hour, with: -> { rate_limited }

    def options
      take_challenge(:join)
      invitation = Invitations.find_active(params[:code]) or return refuse("invite_invalid")
      name, timezone = params.values_at(:displayName, :timezone)
      return refuse("invalid_profile") unless name.is_a?(String) && timezone.is_a?(String) && !name.include?("\0")

      user = User.new(display_name: name.strip, reporting_timezone: timezone.strip,
                      webauthn_handle: WebAuthn.generate_user_handle)
      return refuse("invalid_profile") unless user.valid?

      options = WebAuthn::Credential.options_for_create(
        user: { id: user.webauthn_handle, name: user.display_name, display_name: user.display_name },
        authenticator_selection: { resident_key: "required", user_verification: "required" }
      )
      store_challenge(:join, { "challenge" => options.challenge, "invitation_id" => invitation.id,
                               "handle" => user.webauthn_handle, "name" => user.display_name, "timezone" => user.reporting_timezone })
      render json: options
    end

    def create
      pending = take_challenge(:join) or return refuse("challenge_expired")
      return refuse("invite_invalid") unless Invitation.find_by(id: pending.fetch("invitation_id"))&.active?

      credential = verified_credential(pending.fetch("challenge")) or return refuse("passkey_rejected")
      result = Invitations.redeem!(pending.fetch("invitation_id")) do |invitation|
        complete_join(invitation, pending, credential)
      end
      render json: result, status: :created
    rescue Invitations::Invalid
      refuse("invite_invalid")
    rescue ActiveRecord::RecordNotUnique
      refuse("passkey_rejected")
    end

    private

    def verified_credential(challenge)
      input = credential_params
      return unless input["type"] == "public-key"
      return unless input["id"].present? && input["rawId"] == input["id"]
      return unless %w[clientDataJSON attestationObject].all? { |key| input.dig("response", key).is_a?(String) }

      credential = WebAuthn::Credential.from_create(input)
      credential.verify(challenge, user_verification: true)
      credential
    rescue WebAuthn::Error, ActionController::ParameterMissing, ArgumentError, TypeError, JSON::ParserError, CBOR::UnpackError
      nil
    end

    def complete_join(invitation, pending, credential)
      user = User.create!(display_name: pending.fetch("name"), reporting_timezone: pending.fetch("timezone"),
                          webauthn_handle: pending.fetch("handle"), role: "member")
      user.webauthn_credentials.create!(
        external_id: credential.id, public_key: credential.public_key, sign_count: credential.sign_count,
        nickname: params[:nickname].to_s.delete("\0").strip.first(60).presence, transports: Array(credential.response.transports)
      )
      codes = RecoveryCode.regenerate!(user)
      invitation.update!(redeemed_at: Time.current, redeemed_by: user)
      start_session_for(user)
      Rails.logger.info("Invitation #{invitation.id} redeemed by user #{user.id}")
      { session: SessionState.for(user), recoveryCodes: codes }
    end

    def require_signed_out
      render json: { error: "already_signed_in" }, status: :conflict if Current.user
    end

    def rate_limited = render(json: { error: "rate_limited" }, status: :too_many_requests)

    def refuse(code) = render(json: { error: code }, status: :unprocessable_content)
  end
end
