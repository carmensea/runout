# A connected provider account that reports plays (docs/spotify-plan.md §2). Credentials are
# encrypted at rest and never leave the server: the API serialises status, never this record.
class ListeningSource < ApplicationRecord
  # `lastfm`: one per user, without credentials, holding the Last.fm reports that synchronisation linked
  # to another source's play or held for review (HistoryImport::LastfmEntries). Never polled.
  PROVIDERS = %w[spotify listenbrainz navidrome lastfm spotify_history scrobbler].freeze
  STATES = %w[connected needs_reauth disconnected].freeze

  belongs_to :user
  has_many :observations, class_name: "ListeningObservation", dependent: :restrict_with_exception
  has_many :polls, class_name: "ListeningPoll", dependent: :delete_all
  has_many :gaps, class_name: "ListeningGap", dependent: :delete_all
  has_many :submissions, class_name: "ListenSubmission", dependent: :delete_all

  # { "access_token", "refresh_token", "expires_at" (epoch seconds) }. Non-deterministic encryption.
  serialize :credentials, coder: JSON
  encrypts :credentials

  validates :provider, inclusion: { in: PROVIDERS }
  validates :state, inclusion: { in: STATES }
  validates :external_account_id, presence: true

  scope :spotify, -> { where(provider: "spotify") }
  scope :active, -> { where(state: "connected") }
  scope :listenbrainz_accounts, -> { where(provider: "listenbrainz").where.not("external_account_id LIKE ?", "file:%") }

  def paused? = paused_at.present?
  def connected? = state == "connected"

  # A "playing now" report that is still current (Navidrome), or nil.
  def now_playing_report(now = Time.current)
    now_playing if now_playing_until && now_playing_until > now
  end

  # Never in logs or inspect output.
  def inspect = "#<ListeningSource id=#{id.inspect} provider=#{provider.inspect} state=#{state.inspect}>"
end
