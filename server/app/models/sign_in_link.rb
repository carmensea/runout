# An expiring, single-use sign-in link issued by the operator. Only the token's SHA-256 digest is stored.
class SignInLink < ApplicationRecord
  TTL = 15.minutes
  INVITATION_TTL = 24.hours
  KINDS = %w[recovery invitation operator].freeze

  belongs_to :user

  validates :kind, inclusion: { in: KINDS }

  def self.issue!(user, kind: "recovery")
    token = SecureRandom.urlsafe_base64(32)
    ttl = kind == "invitation" ? INVITATION_TTL : TTL
    create!(user: user, kind: kind, token_digest: Session.digest(token), expires_at: ttl.from_now)
    token
  end

  def self.for_token(token)
    return unless token.is_a?(String) && token.present?

    find_by(token_digest: Session.digest(token))
  end

  def redeemable?
    used_at.nil? && expires_at > Time.current && (kind != "invitation" || !user.webauthn_credentials.active.exists?)
  end

  def redeem!
    with_lock do
      next false unless redeemable?

      update!(used_at: Time.current)
    end
  end
end
