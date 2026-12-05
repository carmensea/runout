# Two synthetic accounts for prove.sh's live smoke tests on staging (docs/voyager-migration.md §4b).
# Run on staging only, through `bin/rails runner -` with this file on stdin. Prints one JSON line with the
# accounts' session and Navidrome tokens, which prove.sh writes to a 0600 file in staging's secrets/ and
# never shows. Their plays arrive through the ListenBrainz API (smoke.py); memories through the web API.
hosts = Runout::Origins.hosts
abort "REFUSED: staging only (APP_ORIGIN must be runout-staging.invalid alone)" unless hosts == [ "runout-staging.invalid" ]
abort "REFUSED: Spotify client credentials are present" if Spotify::Config.client_id || Spotify::Config.client_secret
abort "REFUSED: staging holds Spotify sources" if ListeningSource.spotify.exists?

run = SecureRandom.hex(3)
users = %w[A B].each_with_index.map do |letter, i|
  marker = "Proof#{run}#{letter}"
  user = User.create!(display_name: marker, reporting_timezone: "UTC", features: [ "memories" ])
  session, token = Session.start!(user: user, ip_address: "127.0.0.1", user_agent: "runout-proof")
  source, nav_token = Navidrome::Token.issue!(user, display_name: "Proof")
  # A report held for a person: the user's review queue has one item of its own.
  at = Time.current.change(usec: 0) - 3.days
  review = ListeningStorage.writing_for("navidrome") do
    ListeningObservation.create!(user: user, listening_source: source, provider: "navidrome", source_event_id: "#{marker}-review",
                                 reported_at: at, reported_at_raw: at.to_i.to_s, timestamp_kind: "navidrome_scrobble_time",
                                 name_variant: NameVariant.for!(artist_name: "#{marker} Band", track_name: "#{marker} Review", album_name: "#{marker} LP"),
                                 link_state: "pending_review", received_at: Time.current, last_seen_at: Time.current)
  end
  { index: i, marker: marker, session: token, session_id: session.id, nav_token: nav_token, review_id: review.id }
end
puts({ run: run, shared: "Shared#{run}", users: users }.to_json)
