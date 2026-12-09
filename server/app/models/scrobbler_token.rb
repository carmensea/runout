class ScrobblerToken < ApplicationRecord
  PROVIDER = "scrobbler".freeze
  PREFIX = "rst_".freeze
  MAX_ACTIVE = 10

  belongs_to :user
  belongs_to :listening_source

  scope :active, -> { where(revoked_at: nil) }

  validates :name, presence: true, length: { maximum: 60 }, format: { without: /\u0000/ }
  validate :active_token_limit, on: :create

  def self.issue!(user, name, now: Time.current)
    raw_token = PREFIX + SecureRandom.urlsafe_base64(32)
    token = user.with_lock do
      source = user.listening_sources.build(provider: PROVIDER, external_account_id: "scrobbler:#{SecureRandom.uuid}",
                                            display_name: name, state: "connected", connected_at: now)
      user.scrobbler_tokens.create!(listening_source: source, name: name, token_digest: digest(raw_token))
    end
    [ token, raw_token ]
  end

  def self.authenticate(raw_token)
    return unless raw_token&.start_with?(PREFIX)

    active.find_by(token_digest: digest(raw_token))
  end

  def self.digest(raw_token) = OpenSSL::Digest::SHA256.hexdigest(raw_token)

  def revoke!(now: Time.current)
    with_lock do
      unless revoked_at
        update!(revoked_at: now)
        listening_source.update!(state: "disconnected", disconnected_at: now, now_playing: nil, now_playing_until: nil)
      end
    end
  end

  def mark_used!(now: Time.current)
    update_columns(last_used_at: now) if last_used_at.nil? || last_used_at <= now - 1.minute
  end

  def status_json(plays:)
    { id: id, name: name, createdAt: created_at, lastUsedAt: last_used_at, revokedAt: revoked_at, plays: plays }
  end

  private

  def active_token_limit
    if revoked_at.nil? && user && user.scrobbler_tokens.active.count >= MAX_ACTIVE
      errors.add(:base, :too_many_tokens)
    end
  end
end
