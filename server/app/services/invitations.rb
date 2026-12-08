module Invitations
  class Invalid < StandardError; end
  class InvalidDetails < StandardError; end

  ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ".chars.freeze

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

    code = Array.new(16) { ALPHABET[SecureRandom.random_number(ALPHABET.length)] }.join
    invitation = Invitation.create!(created_by: admin, note: note.presence, code_digest: Session.digest(code),
                                    expires_at: Integer(days).days.from_now)
    [ code.scan(/.{4}/).join("-"), invitation ]
  end

  def find_active(code)
    value = normalize(code)
    return unless value.length == 16 && value.chars.all? { |char| ALPHABET.include?(char) }

    invitation = Invitation.find_by(code_digest: Session.digest(value))
    invitation if invitation&.active?
  end

  def normalize(code)
    return "" unless code.is_a?(String) && code.ascii_only?

    code.upcase.gsub(/[-[:space:]]/, "").tr("ILO", "110")
  end

  def redeem!(id)
    Invitation.transaction(requires_new: true) do
      invitation = Invitation.lock.find_by(id: id)
      raise Invalid unless invitation&.active?

      yield invitation
    end
  end
end
