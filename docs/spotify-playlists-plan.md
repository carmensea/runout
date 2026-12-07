# Spotify playlists

Phase 1 saves the owner's Spotify playlists and Liked Songs in Runout. It resolves recording
MBIDs for ListenBrainz and produces one list of songs to buy or rip, with playlist membership and
an export. Playlist details keep missing songs in their original positions. Phase 2 will mirror
playlists into Navidrome. Phase 1 reads Spotify, MusicBrainz and Navidrome and stores no plays.

Spotify's [February 2026 Development Mode changes](https://developer.spotify.com/documentation/web-api/tutorials/february-2026-migration-guide)
require an active Spotify Premium subscription for the app owner. Runout can read the songs in
playlists the connected Spotify account owns or collaborates on. Other playlists show as unreadable.
If a previously imported playlist becomes unreadable, its last saved entries remain visible.
Runout retains removed playlists and excludes them from current lists and counts.

Runout looks up the ISRC in MusicBrainz. One recording wins. For multiple recordings, a unique
normalized title match within five seconds wins. Otherwise Runout keeps the candidate MBIDs.
Tracks without an ISRC have no recording lookup. Once Navidrome's library has been paged through,
Runout checks recording MBID, ISRC, then normalized artist and title within five seconds.
An unset or unsuccessful library connection leaves tracks unknown.

## Enable on Voyager

1. Once the server migration is applied through the normal deployment process, create a dedicated
   **non-admin** Navidrome user and grant it access to the music libraries you want to check.
2. Set `NAVIDROME_SUBSONIC_URL` (for example `http://navidrome:4533`),
   `NAVIDROME_SUBSONIC_USER` and `NAVIDROME_SUBSONIC_PASSWORD` in the Runout server and worker
   environment. These settings are optional if you only want the Spotify and MusicBrainz data.
3. When ready, set `SPOTIFY_PLAYLIST_IMPORT_ENABLED=true` and set
   `SPOTIFY_PLAYLIST_IMPORT_ALLOWED_USERNAMES` to the owner's Runout username, as used by the
   linked Last.fm identity. The allowlist is comma-separated and case-insensitive. An empty list
   grants nobody access. Restart the server and worker so they see the environment changes.
4. Reconnect Spotify in Settings and grant the private-playlist, collaborative-playlist and saved
   library scopes. The existing recently-played scope remains sufficient for Spotify polling.
5. Start the import using `bin/rails 'spotify_playlists:import[username]'`. The worker batches the
   MusicBrainz lookups at roughly one request per second. Use
   `bin/rails 'spotify_playlists:status[username]'` for counts or the API status for the run state.
   A later import refreshes playlist membership and the library check.

## Phase 1 API

Use a signed-in Runout session and the standard same-origin headers for POST. The routes are
under `/api/spotify_playlists` and return snake_case fields.

| Request | Response |
| --- | --- |
| `POST /import` | Run with HTTP 202. If one is already queued or running, the active run with HTTP 409. |
| `GET /status` | Latest run, live counts, `needs_reconnect`, `navidrome_configured` and `mbid_pending`. |
| `GET /` | Current `playlists` in Spotify's order, with readability and library counts. |
| `GET /:id` | Playlist and ordered `entries`, with recording resolution and library status for each entry. |
| `GET /missing` | Distinct `songs` sorted by playlist count, artist and title, with a separate `unknown` count. |
| `GET /missing.csv` | The missing songs as UTF-8 CSV, with the unknown count in `X-Unknown-Count`. |

The missing list's `duration` is in milliseconds. CSV cells that could be interpreted as spreadsheet
formulas are prefixed with an apostrophe.
