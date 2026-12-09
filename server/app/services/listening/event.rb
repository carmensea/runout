module Listening
  # A provider's report of one completed play, before it is stored (docs/spotify-plan.md §3).
  #
  # - `source_event_id`: unique per source account. Spotify sends no event ID, so it is the exact
  #   `played_at` in milliseconds: one account can't finish two plays in the same millisecond, while
  #   repeats of a track, same-second plays included, stay distinct. The track ID is deliberately not
  #   part of it: a later report of the same play with different track data is the same event.
  # - `reported_at` / `reported_at_raw`: the provider's timestamp, parsed at full precision and as
  #   sent. `timestamp_kind` names what it means (KINDS).
  # - Provider IDs stay in their own fields: never MusicBrainz IDs, and an ISRC is never a
  #   recording ID.
  # - `mbids`: MusicBrainz IDs the provider read from the file's own tags (Navidrome), as
  #   { artist_mbid:, track_mbid:, album_mbid: }; they go on the name variant like Last.fm's and the
  #   catalogue matcher decides whether to trust them. Nil for providers that send none.
  # - `duration_ms` is the provider's track length or, for Spotify history files, the time played.
  Event = Data.define(:provider, :source_event_id, :reported_at, :reported_at_raw, :timestamp_kind, :duration_ms,
                      :artist_name, :track_name, :album_name, :provider_track_id, :provider_album_id, :provider_artist_ids,
                      :isrc, :context, :mbids) do
    def initialize(mbids: nil, **fields) = super
  end

  # What each provider's timestamp means, and where another provider's start time for the same play
  # can lie relative to it (Listening::CrossSource).
  KINDS = {
    # Last.fm: when the track started, to the second (scrobbles.played_at).
    "lastfm_start" => { meaning: "start of the play, second precision" },
    # Spotify Recently Played `played_at`: documented only as "the date and time the track was
    # played", with millisecond precision. Widely reported to mark the end of playback; to be
    # measured against real plays before ingestion is switched on (docs/spotify-plan.md §4). The
    # candidate window covers both readings.
    "spotify_played_at" => { meaning: "Spotify played_at (documented as when the track was played; believed to be the end of playback)" },
    "spotify_history_end" => { meaning: "end of playback from Spotify Extended Streaming History" },
    # ListenBrainz listens from scrobblers (Pano, Web Scrobbler): when the track started, to the
    # second. Linked to other providers' plays by start time (Listening::CrossSource).
    "listen_started_at" => { meaning: "start of the play, second precision, as the scrobbler submitted it" },
    # A ListenBrainz listen from a client whose timestamp convention is not known: kept as submitted.
    "listenbrainz_listened_at" => { meaning: "ListenBrainz listened_at as submitted; start or end of play unknown, see context submission_client" },
    # Navidrome's scrobble time (docs/navidrome-plan.md §1.3): the moment playback stopped for players
    # that report playback (Navidrome's web player), or the time a Subsonic client sent with its
    # scrobble, usually the start. Which one is not in the payload, so it is never linked by itself.
    "navidrome_scrobble_time" => { meaning: "Navidrome scrobble time: end of playback for players that report playback, otherwise the client's time; not fixed" }
  }.freeze
end
