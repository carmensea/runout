module Invitations
  class Invalid < StandardError; end
  class InvalidDetails < StandardError; end
  class FirstAccountExists < StandardError; end

  ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ".chars.freeze
  SETUP_TTL = 15.minutes

  module_function

  def issue!(admin: nil, note: nil, days: 7)
    code, = issue_with_record!(admin: admin, note: note, days: days)
    code
  end

  def issue_with_record!(admin:, note:, days:)
    unless (days.is_a?(Integer) || days.is_a?(String)) && (1..14).cover?(Integer(days, exception: false)) &&
        (note.nil? || (note.is_a?(String) && !note.include?("\0") && note.length <= 120))
      raise InvalidDetails
    end

    create_code!(expires_at: Integer(days).days.from_now, created_by: admin, note: note.presence)
  end

  def issue_setup!
    raise Invalid unless Runout.self_hosted? && Passkeys.enabled?

    Invitation.transaction do
      lock_first_account!
      now = Time.current
      Invitation.where(setup: true, redeemed_at: nil, revoked_at: nil).where("expires_at > ?", now).update_all(revoked_at: now)
      code, = create_code!(expires_at: now + SETUP_TTL, setup: true)
      code
    end
  end

  def find_active(code)
    value = normalize(code)
    return unless value.length == 16 && value.chars.all? { |char| ALPHABET.include?(char) }

    invitation = Invitation.find_by(code_digest: Session.digest(value))
    return unless invitation&.active?
    return if invitation.setup? && (!Runout.self_hosted? || User.exists?)

    invitation
  end

  def normalize(code)
    return "" unless code.is_a?(String) && code.ascii_only?

    code.upcase.gsub(/[-[:space:]]/, "").tr("ILO", "110")
  end

  def redeem!(id)
    Invitation.transaction(requires_new: true) do
      self_hosted = Runout.self_hosted?
      lock_first_account! if self_hosted && Invitation.exists?(id: id, setup: true)
      invitation = Invitation.lock.find_by(id: id)
      raise Invalid unless invitation&.active?
      raise Invalid if invitation.setup? && !self_hosted

      yield invitation
    end
  rescue FirstAccountExists
    raise Invalid
  end

  def create_code!(expires_at:, **attributes)
    code = Array.new(16) { ALPHABET[SecureRandom.random_number(ALPHABET.length)] }.join
    invitation = Invitation.create!(**attributes, code_digest: Session.digest(code), expires_at: expires_at)
    [ code.scan(/.{4}/).join("-"), invitation ]
  end

  # Serializes setup issuance and redemption with every account insert, including ordinary joins.
  def lock_first_account!
    User.lease_connection.execute("LOCK TABLE users IN SHARE ROW EXCLUSIVE MODE")
    raise FirstAccountExists if User.uncached { User.exists? }
  end
end
