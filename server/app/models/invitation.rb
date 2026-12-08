class Invitation < ApplicationRecord
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :redeemed_by, class_name: "User", optional: true

  validates :note, length: { maximum: 120 }

  def status
    return "redeemed" if redeemed_at
    return "revoked" if revoked_at
    return "expired" if expires_at <= Time.current

    "active"
  end

  def active? = status == "active"

  def as_api_json
    {
      id: id, note: note, createdAt: created_at.iso8601, expiresAt: expires_at.iso8601,
      status: status, redeemedBy: redeemed_by&.display_name, createdBy: created_by&.display_name
    }
  end
end
