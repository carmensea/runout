module Navidrome
  # The token a listening client presents to Runout's ListenBrainz-compatible API
  # (docs/navidrome-plan.md §1.4). Random, shown once when issued, stored only as its SHA-256 digest
  # (like Session tokens), so a database copy reveals no usable token. Revoking clears the digest.
  module Token
    PREFIX = "rnt_".freeze

    module_function

    # Issues a token for the user's Navidrome source, creating the source if needed, and returns
    # [source, token]. Any previous token stops working at once.
    def issue!(user, display_name: nil, now: Time.current)
      token = PREFIX + SecureRandom.urlsafe_base64(32)
      source = ListeningSource.find_or_initialize_by(provider: "navidrome", external_account_id: account_id(user))
      source.user ||= user
      source.assign_attributes(display_name: display_name.presence || source.display_name || user.display_name.presence || "Runout",
                               state: "connected", connected_at: source.connected_at || now, disconnected_at: nil,
                               ingest_token_digest: digest(token), token_issued_at: now)
      source.save!
      [ source, token ]
    end

    # The token stops working; plays and submissions already stored stay.
    def revoke!(source, now: Time.current)
      source.update!(ingest_token_digest: nil, state: "disconnected", disconnected_at: now, now_playing: nil, now_playing_until: nil)
    end

    # The connected Navidrome source this token belongs to, or nil.
    def source_for(token)
      return nil if token.blank? || !token.start_with?(PREFIX)

      ListeningSource.find_by(provider: "navidrome", state: "connected", ingest_token_digest: digest(token))
    end

    def digest(token) = OpenSSL::Digest::SHA256.hexdigest(token)

    # One Navidrome source per Runout account.
    def account_id(user) = "navidrome:#{user.id}"
  end
end
