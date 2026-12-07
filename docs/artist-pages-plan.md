# Artist pages API

Both endpoints use the signed-in user's current archive and the Overview's identity keys. An `a<id>` key refers to the root of a catalogue merge chain. An `n<hash>` key represents a normalized artist name. Removed plays are excluded and corrected plays use the current variant.

## Ranked list

`GET /api/artists` accepts the Overview's `period` parameter, a literal case-insensitive substring `q`, `limit` (default 100, maximum 500), and the opaque `cursor` returned by the previous page. Keep the period and search the same across pages. Page positions can shift as the archive changes.

The response has `period`, `total_artists`, `total_plays`, `artists`, and `next_cursor`. Each row has `key`, `name`, `plays`, `share`, `rank`, `first_play_at`, `last_play_at`, and `first_ever_play_at`. Rank orders by plays descending, then display name and key. Counts, shares and ranks refer to the whole period even when a search is active. The server caches by history version, user, timezone, period and page parameters.

## Artist detail

`GET /api/artists/:key` returns 404 when the artist has no plays in the signed-in archive. Its all-time response contains these fields.

- `header` contains `key`, `name`, `mbid`, `genres` (broad and subgenre weights), `kind`, `totalPlays`, `rankAllTime`, `shareAllTime`, `uniqueTracks`, `uniqueAlbums`, `tracksPlayedOnce`, `listeningMs`, and `playsMissingDuration`. The listening estimate sums one positive reported track duration per play, taking the largest when providers disagree.
- `discovery` contains `firstPlay` and `lastPlay` (each with `at`, `track` and `album`), `daysSinceFirst`, `firstYear`, and `rankFirstYear`. Discovery rank orders the artists first played in that local year chronologically, with artist key breaking ties.
- `monthly` contains `month` and `plays` for every local month from the first to the last play.
- `rotations` contains `startMonth`, `endMonth`, `months`, `plays`, `peakMonth`, and `peakPlays`. A qualifying month has at least five plays. A single quiet month between qualifying months stays inside the rotation and contributes its plays. Two quiet months split the run. Quiet months at the ends are excluded and an earlier month wins a tied peak.
- `days` contains `topDays` (up to ten pairs of `date` and `plays`), `weekdayHour` (7×24, Monday first), `longestStreak` (`days`, `from`, `to`) and `busiestDay`. Calendar buckets use the reporting timezone.
- `topTracks` contains up to twenty rows with `key`, `name`, `album`, `plays`, `firstPlayAt`, and `lastPlayAt`. `topAlbums` contains up to ten rows with `key`, `name`, `plays`, and `coverUrl` when available.
- `meta` contains `computedAt`, `timezone`, and `stale`. The API refreshes known-stale rows before serving them, so successful responses have `stale: false`.

## Saved results and maintenance

One `artist_stats` row per user and artist stores the response, bound to a timezone, the known variants' play signature and their catalogue, cover and profile data. A miss computes one artist against the archive roster. A single conditional upsert prevents an earlier computation from overwriting a later one. Operator sessions can read these results and compute misses without saving them.

A new spelling outside the saved variant set can lag until the nightly refresh, which resolves changed variants against the current roster. Each user's watermark lives on `users` because the refresh has one independent checkpoint per account. A one-hour overlap rechecks transactions that commit shortly after the timestamp they recorded. Other artists' changes can affect an otherwise valid row's rank, share and discovery rank until the weekly rebuild. Days since first play is calculated on read. The weekly run also reconciles catalogue-only changes that bring previously unknown variants into an artist.

`ArtistStatsRefreshJob` runs daily at 4am. `ArtistStatsRebuildJob` runs Sundays at 5am, builds the initial archive, continues in batches of 200 artist keys, and removes obsolete saved keys. Each continuation carries its account and last processed key. From `server/`, use `bin/rails 'artists:rebuild[username]'` to queue an account rebuild, or `bin/rails 'artists:status[username]'` for saved row count, stale row count and the oldest computation time. The username is the account's Last.fm username.
