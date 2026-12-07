# Albums and tracks API

Both endpoints read the signed-in archive with the Overview's identity keys. Catalogue keys resolve to the root of a merge chain. Name-only keys use normalized names. Removed plays are excluded and corrected plays use their current variants.

## Ranked tracks

`GET /api/tracks` accepts `period` (default `all`), `q` (a literal case-insensitive substring of the displayed track or artist name), `limit` (default 100, clamped to 1–500), and the opaque `cursor` from the previous page. Keep the period and query consistent across pages.

The response contains `period`, `total_tracks`, `total_plays`, `tracks`, and `next_cursor`. Each track has `key`, `name`, `artist` and `album` (each with `key` and `name`, with `album` nullable), `plays`, `share`, `rank`, `first_play_at`, `last_play_at`, and `first_ever_play_at`. The list ranks by plays descending, display name, then key. Totals, ranks and shares use the whole period even when a search is active.

## Album detail

`GET /api/albums/:key` accepts an `l<id>` catalogue key or `o<hash>` name-only key. It returns 404 when the account has no active plays for that key.

- `header` contains `key`, `name`, `artist` (`key` and `name`), nullable `coverUrl` and `mbid`, `totalPlays`, `rankAllTime`, `shareAllTime`, `uniqueTracks`, `listeningMs`, and `playsMissingDuration`. Rank uses plays descending and album key for ties. Share uses all active plays, including plays without an album.
- `discovery` contains `firstPlay` and `lastPlay` (each with `at` and `track`), and `daysSinceFirst` in the reporting timezone.
- `monthly` contains `month` and `plays`, including zero months between the first and last local play. `rotations` uses the artist rotation rules and fields.
- `days` contains `topDays` (up to ten pairs of `date` and `plays`), `longestStreak` (`days`, `from`, and `to`), and `busiestDay` (`date` and `plays`).
- `tracks` contains `key`, `name`, `plays`, `share` of the album's plays, `firstPlayAt`, and `lastPlayAt`. The breakdown is ordered by plays descending, display name, then key, and capped at 200 tracks.
- `meta` contains `computedAt` and `timezone`.

Both endpoints use a one-day Rails cache keyed by history version, user, timezone and request parameters. Album detail uses one aggregate statement on a cache miss after the history version check. Operator album requests compute live without populating the cache.
