# Navidrome: listening history, library and visibility

State on 2026-12-02. Navidrome plays the music on Voyager; Runout collects, keeps and analyses what
was played. Milestone 1 (listening history) is implemented on the branch `navidrome-listenbrainz` and
not deployed. Milestones 2 and 3 are planned below. §4 holds every command the owner runs as `boss`.

Boundaries, all binding: Runout talks to Navidrome only through documented APIs, never its database;
nothing here changes a Docker service, publishes a port beyond `127.0.0.1`, or stores a secret in Git;
the agent account builds and tests, and `boss` deploys after review.

## 1. Milestone 1: listening history (implemented)

### 1.1 How it works

Navidrome has a built-in ListenBrainz scrobbler whose server address is configurable
(`ND_LISTENBRAINZ_BASEURL`). Runout answers the two ListenBrainz endpoints that scrobbler calls, so
Navidrome submits plays straight to Runout over the private network, with no external service.

```
Navidrome ──POST /api/listenbrainz/1/submit-listens──▶ Runout
              │ "playing_now" ─▶ listening_sources.now_playing (never a play)
              │ "single"      ─▶ listen_submissions (verbatim, committed) ─▶ 200 {"status":"ok"}
              ▼
          NavidromeSubmissionJob (Solid Queue) ─▶ Navidrome::Mapping ─▶ Listening::Recorder
              ─▶ name variant + catalogue match (MBIDs) ─▶ CrossSource ─▶ scrobble + observation
          NavidromeSweepJob every 5 min: re-queues missed, failed-and-due and abandoned submissions
```

Navidrome is a listening source like Spotify and ListenBrainz: provider `navidrome` in
`listening_sources`, `listening_observations` and `scrobbles.source`. Its plays sit in the same history
as the Last.fm archive and are counted, searched and analysed by the existing code. One Navidrome source
per Runout account; the single-user, single-identity model is unchanged.

`NAVIDROME_INGESTION_ENABLED` (off by default, like every source) is its own storage switch
(`ListeningStorage`). While off, both endpoints answer 503 and nothing is stored: Navidrome keeps the plays and retries, so
a deployment that forgot the switch loses nothing.

### 1.2 The contract, checked against Navidrome's code

Checked against Navidrome v0.65.0 (`adapters/listenbrainz/client.go`, `agent.go`, `auth_router.go`,
`core/scrobbler/buffered_scrobbler.go`, `play_tracker.go`). `test/integration/listenbrainz_api_test.rb`
holds these cases.

| Navidrome does | Runout answers |
|---|---|
| `GET <base>/validate-token`, `Authorization: Token <t>`, body `{}`, when a token is entered in its UI | `200 {"code":200,"message":"Token valid.","valid":true,"user_name":"<source name>"}`; a wrong token gets `200 … "valid":false` (Navidrome shows "Invalid token"); no header gets `400` |
| `POST <base>/submit-listens` `{"listen_type":"playing_now","payload":[{track_metadata…}]}` when a track starts | `200 {"status":"ok"}`; kept as now playing only |
| `POST <base>/submit-listens` `{"listen_type":"single","payload":[{"listened_at":…,"track_metadata":…}]}` once a play counts | `200 {"status":"ok"}` only after the body is committed to `listen_submissions` |

`<base>` is joined with Go's `path.Join`, so `http://runout:3000/api/listenbrainz/1/` and the same
without the trailing slash both work. `import` (up to 1,000 listens) is accepted too, for other clients.

**What Navidrome does with errors decides what is lost.** It reads the JSON body's `code`. A `500` or
`503` code, or a body that isn't JSON, makes it keep the scrobble in its own buffer and retry with
backoff (5 s doubling to 4 min). Any other code makes it log and drop the scrobble. `playing_now` errors
are never retried. Runout therefore answers:

| Situation | Answer | Navidrome |
|---|---|---|
| Stored | `200 {"status":"ok"}` | done |
| Could not be stored (database down, storage switch flipped mid-request) | `503 {"code":503,…}` | keeps it, retries |
| Source paused (`navidrome:pause`) | `503` | keeps it until resumed |
| Malformed (no `listened_at`, no artist or title, bad JSON, >1,000 listens, >10 KB per listen) | `400`, body kept as `rejected` | drops it |
| No or wrong token, token revoked | `401` | drops it |
| Body over 1 MB | `413` | drops it |
| `NAVIDROME_INGESTION_ENABLED` off | `503` | keeps it, retries |

So before switching Runout off or revoking the token, turn the ListenBrainz scrobbler off in Navidrome
first, or use `navidrome:pause`, which loses nothing.

### 1.3 What is stored, and what isn't invented

What Navidrome sends per play (`formatListen`): artist (display string), title, album, `listened_at`
(seconds), and in `additional_info` the client name and version, track number, the track's artists and
their MBIDs, the recording, release and release-group MBIDs, and `duration_ms`.

- **The request body, verbatim**, in `listen_submissions.body`, with its state, attempts, last error and
  outcome tally. Observations point back to it (`context.listen_submission_id`) so any play can be
  reprocessed from its original payload.
- **The play**: a `scrobbles` row with `source = navidrome` at `listened_at`, in UTC.
- **The observation**: the exact names as a name variant, `reported_at` and its raw value, the track
  length in `duration_ms`, and the whole `additional_info` in `context`.
- **MBIDs from the file's tags** go on the name variant (recording, release, and the artist only when the
  track credits exactly one artist), so the catalogue matcher links the play by MBID exactly as it does
  Last.fm's. Malformed IDs are kept in the context only.
- **Never invented.** `duration_ms` is the track's length as tagged, never time listened: Navidrome's
  ListenBrainz client doesn't report time listened. A missing album stays empty and a missing length
  stays empty.
- **What the time means.** Navidrome's web player reports playback, and Navidrome then scrobbles with the
  time playback *stopped*. A Subsonic client calling `scrobble` sends its own time, usually the start, or
  none, in which case it's the submission time. The payload doesn't say which, so the timestamp kind is
  `navidrome_scrobble_time`, recorded as "not fixed". Listening::CrossSource never links a play of
  unknown timing to another source's play by itself. If the same track from another source lies within
  the track's length, the observation goes to the Review tab instead of becoming a duplicate.
- **Idempotency without losing repeats.** The event id is `listened_at` plus a hash of artist, title and
  album. A retried submission is the same play: it is seen again (`times_seen`), never stored twice. A
  repeat at another second, or two tracks in the same second, are separate plays. Navidrome sends no
  play id of its own.
- **Now playing** is kept on the source (`now_playing`, `now_playing_at`, `now_playing_until` = start
  plus track length plus 30 s, or 10 minutes without a length). It is never a submission, observation or
  play.

### 1.4 The token

`bin/rails navidrome:token` creates the account's Navidrome source if needed and prints a new random
token (`rnt_` + 43 characters) once. Only its SHA-256 digest is stored, as session tokens are. Issuing a
new one invalidates the previous one at once.

| Task | Does |
|---|---|
| `navidrome:token[user_id] NAME=<label>` | issue or rotate; `user_id` optional with one account |
| `navidrome:revoke[user_id]` | token stops working (401); plays and submissions stay |
| `navidrome:pause[user_id]` / `navidrome:resume[user_id]` | 503 meanwhile: Navidrome buffers and retries |
| `navidrome:status[user_id]` | state, last submission, plays added, failures, now playing; no secret |
| `navidrome:reprocess STATE=failed\|rejected\|pending` or `ID=<id>` | process stored submissions again now |

The token goes into Navidrome's own UI: user menu, Personal, ListenBrainz, then paste. Navidrome stores
it in its database and sends it as `Authorization: Token …`. The endpoints accept no cookie and need no
same-origin header. A browser session can't submit.

### 1.5 Failures and retries

`listen_submissions.state`: `pending`, then `processing` (claimed atomically), then `processed`; or
`failed`, retried at `next_attempt_at` (2, 4, 8 … minutes, at most 6 hours, never given up); or
`rejected` (malformed, never retried by itself). The job is queued on receipt. If the queue can't take
it, the request still answers 200, because the body is stored, and the sweep queues it within 5
minutes. A worker that dies mid-way leaves `processing`, which the sweep releases after 15 minutes.
Reprocessing is always safe: already recorded listens are only seen again. Failures also show on the
source (`consecutive_failures`, `last_error`) and in `/api/listening-sources` under `navidrome`.

### 1.6 Decisions

- **Reuse, not a parallel pipeline.** Plays go through `Listening::Recorder`, so Navidrome gets the same
  name variants, catalogue links, per-user history lock, per-second slots, cross-source rules and review
  queue as Spotify and ListenBrainz. The only new tables or columns are the submission log, the token
  digest and now playing.
- **Durable first, process later.** Storing the raw body is a single insert. Matching and cross-source
  checks run in Solid Queue, so a slow match or a bug never makes Navidrome drop a play, and the body
  stays for reprocessing.
- **Separate from the existing ListenBrainz source.** `listenbrainz` polls listenbrainz.org for an
  account. This is the reverse direction, with its own provider, switch and token. Neither depends on the
  other.
- **Production host check.** Navidrome reaches Runout under an internal name (`runout`), which isn't in
  `config.hosts`. Production's host authorization exempts exactly three paths, compared as whole strings
  (`Runout::Origins::HOST_CHECK_EXEMPT_PATHS`): `/up`, `/api/listenbrainz/1/validate-token` and
  `/api/listenbrainz/1/submit-listens`. No prefix, trailing slash, `.json`, dot segment, encoded slash or
  case variant matches, so every other route (the UI, `/api/session`, sign-in, OAuth callbacks) still
  answers 403 under an unknown host. Both exempt endpoints authenticate by token only and never read
  cookies, so a forged Host gains nothing. `test/config/host_authorization_test.rb` and the production
  smoke test check this.
- **Switch off answers 503, not 404.** Navidrome drops a play on any 4xx, so a disabled endpoint must say
  "try later".
- **One transaction on receipt.** The submission row and the source's `last_success_at` are written
  together, so a 503 never leaves a stored body behind that Navidrome then resends.
- **Logs.** `track_metadata` is filtered from request logs, and the token is never logged or printed
  except once at issue.

### 1.7 Limitations

- **Real-Navidrome check pending.** Verified against Navidrome's source and by replaying its exact requests
  against a running Runout with Solid Queue, not yet with a running Navidrome. §4.6 is that check.
- **Navidrome's own drops.** Navidrome drops a scrobble on 4xx (see the table), and `playing_now` is never
  retried. A play Navidrome drops before sending can't be recovered from Runout's side.
- **Ambiguous play time.** Timing differs per player (§1.3). Plays keep the reported time and do not
  pretend to know the start.
- **The playback client's threshold decides what counts as a play; Runout can't enforce 50%.** Runout
  receives only the track's length, never the time listened, so it accepts every scrobble it is sent.
  What reaches it depends on the client:
  - Navidrome's web player (OpenSubsonic `reportPlayback`) scrobbles once the playhead reaches
    min(50% of the track, 240 s). Tracks over 8 minutes therefore count before half, and seeking past
    half counts even if little was heard.
  - A Subsonic client's `scrobble` with `submission=true` is forwarded as it comes: Navidrome applies no
    threshold of its own there, so each client's setting decides.
  - **Owner policy:** set clients to 50% where it is configurable (Feishin: percentage mode, 50;
    Supersonic: `ThresholdPercent=50`, `ThresholdTimeSeconds=-1`; Symfonium: its minimum play
    percentage, 50) and accept the 4-minute cap elsewhere (the web player, Amperfy, DSub).
  - There is no review queue or guard for closely spaced repeats (owner decision); the read-only query
    in §1.8 finds candidates.
- **Retries are counted.** A reprocessed submission adds to `times_seen` on observations it already
  recorded.
- **Two plays in one second collapse.** The same track with the same names in the same second is one
  play, as in ListenBrainz itself.
- **Cross-source matches go to review.** A Navidrome play of the same track near a Last.fm or Spotify play
  goes to review rather than being linked automatically, because its timing is unknown.

### 1.8 Review: deduplication and repeats (2026-12-02)

A play's identity is `source_event_id` = `<listened_at>:<hash of artist, track, release>`, unique per
source. What follows from that, each case covered by a test in `test/services/navidrome/`:

| Situation | Result |
|---|---|
| Navidrome retries a submission whose acknowledgement was lost | Same identity: the observation is *seen* again (`times_seen`), no second play |
| The retry comes after a retag: only MBIDs changed, or names changed under the same recording MBID | The same play, seen again; the new values go into `later_values` (§1.9) |
| Same second, same length, other names and no shared recording MBID | Kept and held for review: a retry after a retag, or a second player's different recording (§1.9) |
| The same track played twice, at different seconds | Two plays (genuine repeat) |
| Two different tracks reported in the same second (two players) | Two plays |
| Two workers process the same submission at once | One claim wins (`update_all` on state); the per-user advisory lock and the unique index cover the rest |
| A Navidrome play near a Spotify or Last.fm play of the same track | Kept, and held for review; never linked automatically, never a duplicate |
| `navidrome:reprocess` of a processed submission | Only *seen* again |

Known limitations, accepted and documented rather than guessed around:

- **Double report seconds apart.** If a player reports one play twice a few seconds apart (two clients,
  or a client that retries with a fresh timestamp), Runout stores two plays. It can't be told apart from
  a real repeat by a second client, and Navidrome's own play count counts it twice too. The query below
  finds candidates, read-only.
- **A file replaced (not just retagged) between a lost acknowledgement and the retry** changes its
  length too, so the retry is a second play (§1.9).
- **Mixed timestamp conventions.** Navidrome's web player reports the stop time; some Subsonic clients
  send the start. Two consecutive plays of one track whose start and stop happen to land in the same
  second collapse into one.
- **If Last.fm sync is ever switched on** while Navidrome also scrobbles to Last.fm, every pair goes to
  review (the reverse matching rule in docs/spotify-plan.md §5 applies first).

Candidate double reports (read-only; same source and variant, closer than half the track or 4 minutes):

```sql
select a.id, b.id, a.played_at, b.played_at - a.played_at as gap
from scrobbles a
join scrobbles b on b.user_id = a.user_id and b.source = a.source and b.name_variant_id = a.name_variant_id
                and b.played_at > a.played_at
left join lateral (select max(o.duration_ms) as ms from listening_observations o where o.scrobble_id = a.id) d on true
where a.source = 'navidrome' and a.removed_at is null and b.removed_at is null
  and b.played_at - a.played_at < least(coalesce(d.ms, 480000) / 2, 240000) * interval '1 millisecond'
order by a.played_at desc;
```

### 1.9 Track identity while the library is retagged (review, 2026-12-02)

Another process is enriching the library: MusicBrainz recording and release IDs, AcoustID, metadata
fixes and new file paths. What that means for Runout, requirement by requirement, with the tests in
`test/services/navidrome/identity_test.rb` and `test/integration/listenbrainz_api_test.rb`:

| Requirement | How Runout meets it |
|---|---|
| Plays are immutable | A play (`scrobbles`) points at a name variant: the exact strings and MBIDs it was reported with, immutable (`NameVariant#identity_unchanged`). Catalogue work moves only the variant's links to `artists`, `albums` and `tracks`. Every test there compares every play column before and after. |
| Not keyed on Navidrome ids or paths | Navidrome's scrobble carries no track id and no path (names, MBIDs, track number, length only), so nothing in Runout can depend on them. Moving files changes nothing for plays. Measured on Navidrome 0.65.0 (library pipeline, 2026-12-02): the track ID survives a retag in place and a later move, but a retag that changes the PID plus a move in the same scan gets a new ID (`navidrome missing fix` restores it), and a recording MBID doesn't change the PID. More reason never to key on them. |
| MusicBrainz recording IDs used | The recording MBID becomes `track_mbid`; the catalogue matcher links by MBID first, so one recording is one `tracks` row whatever its title. |
| A fallback without MBIDs | The normalised title within the normalised (or MBID-identified) artist: a name-only track. It never joins an MBID-identified track on name alone; a `possible_match` review is opened instead. |
| Enrichment reconciles without duplicating | A later MBID gives a new variant and the identified track. The old variant stays on its name-only track until a decision (`Catalogue::Decisions.merge!` or `assign!`) joins them. That only re-links variants: no play is added, removed or rewritten. |
| Retries after a retag | Navidrome buffers an undelivered scrobble as *file id + play time* and rebuilds it from the file's current tags on each retry (v0.65.0 `scrobble_buffer_repository.go`, `buffered_scrobbler.go`). Only MBIDs changed: the names, so the event id, are the same, and it is that play seen again. Names changed: a new event id. An earlier report from the same source at the same second with the same length (to the millisecond) is then the candidate, and it is the same play only on strong evidence: the same names, or the same recording MBID on both. New values go into `later_values`. |
| Two recordings, same second and length | Other names and no shared recording MBID could be a retag or a second player's different recording. Nothing is merged and nothing is lost: the report is kept with its evidence (`possible_retagged_retry`, the earlier play as candidate) and shown under Settings → Plays to check. "Same play" makes it `duplicate` (kept, attests nothing, the earlier report counts one more sighting); "A separate play" makes it a play. Plays a second apart, or of another length, are always separate. |
| Spotify and Navidrome, one recording | Spotify sends no MBID; its artist and track are name-only. Re-matching opens an artist `possible_match`, then a track one; two decisions join them. Same-play linking across sources is unchanged (§1.8). Spotify's ISRC stays on its observation for later evidence; Runout has no ISRC lookup today. |
| Live, remix, demo, alternate | Different recording MBIDs are different tracks. Without MBIDs, titles are compared whole once normalised (case, Unicode, spacing only), so "Song (Live)", "Song (Demo)" and "Song - Alternate Take" stay apart from "Song". Across sources such pairs are `similar` and go to review, never linked. |
| Originals kept | Each request body verbatim (`listen_submissions`, also every retry's), the exact strings on the variant, every ID Navidrome sent in the observation's `context.additional_info` (artist MBIDs, recording, release, release group, track number), and what later retries reported differently in `later_values`. |

**Open points, for the owner:**

- **Catalogue decisions had no production path:** they needed Last.fm history storage and had no web
  action. Addressed in §1.10: their own switch, Review tab actions, and the manifest task.
- **Don't purge missing files while plays are buffered.** If Navidrome purges a missing file
  (`Scanner.PurgeMissing`) that a buffered scrobble points at, the retry has almost no metadata. Runout
  refuses it (400), keeps the body as `rejected`, and Navidrome discards it. Moves that Navidrome's
  scanner matches keep the file's id and are safe. In practice: keep staging paused only briefly while
  the library is reorganised, and leave `PurgeMissing` at its default.
- **A retag between a lost acknowledgement and a retry that also changes the file's length** (file
  replaced, not just retagged) still gives a second play. The §1.8 query finds such pairs.

**The identity manifest** comes from the library pipeline. Its contract is in that session's
`RUNOUT-IDENTITY-CONTRACT.md`. It writes one JSON object per changed file: `identity-map.proposed.jsonl`
per staging batch, then appended to `/srv/media/music/.migration/identity-map.jsonl` once promoted.

Each row has the batch and reasons (`mbid_added`, `mbid_corrected`, `retag`, `moved`, later
`file_replaced`), plus:
- `old{…}` and `new{…}` with artist, album artist, album, title, track and disc number, and date;
- old and new recording, release, release-group and artist MBIDs (the old ones read from the file's tags);
- `navidrome_display_before` and `_after`: artist, title, album, duration and MBID exactly as Navidrome
  reports them, which is what its scrobbles send;
- `file_uid`: a stable key per physical file, the same in every row for that file;
- old and new `duration_ms`, `audio_sha256` and size (the audio hash isn't unique: identical audio can
  exist as several differently tagged files);
- AcoustID id and score, and separate recording and release confidences;
- paths and Navidrome ids, as context.

How Runout reads a row:
- **Key.** A play's name variant is Navidrome's `artist_name`, `track_name` and `release_name`, plus the
  recording MBID, the release MBID, and the artist MBID when exactly one artist is credited. So the *old*
  values of all of these find the variants to reconcile, with `navidrome_display_before` as the exact
  strings. It is filled only in the retag map and the permanent `identity-map.jsonl`, after the admin's
  snapshot; a proposed map has raw `old{}` tags, which may differ from what Navidrome reported (the
  multi-artist joiner ` • `, for one). Apply the retag or permanent file, not a proposed one.
- **Paths and Navidrome ids** are context for debugging, never a key.
- **Scope.** Only variants seen from the `navidrome` source are considered. Last.fm and Spotify variants
  with the same strings come from other tags and are left to the normal review.
- **Effect.** Each such variant's artist, album and track links go where the file's new plays will go
  (§1.10): by MBID with enough confidence, else following the file's displayed names. Release links need
  their own `release_confidence`: a confirmed recording doesn't prove the edition.
- **Replaced audio.** An unchanged `audio_sha256` plus the same old and new `duration_ms` means the file was only
  retagged, so the §1.9 retry rule holds for it. A `file_replaced` row warns that a retry in flight may
  become a second play.
- **Order of changes.** The pipeline promotes in two phases, retag in place and then move, because
  Navidrome 0.65 can't follow a file whose tags and path change in one scan. Plays don't depend on that
  either way. The pipeline's runbook also requires Navidrome's `PurgeMissing` to stay `never`.

Nothing is applied automatically: `catalogue:manifest` (§1.10) is a dry run unless asked to apply,
and needs the catalogue switch to do so.

### 1.10 Catalogue decisions: the switch, the Review tab, identity manifests (approved 2026-12-03)

**The switch.** `CATALOGUE_DECISIONS_ENABLED` (off by default, everywhere) allows `Catalogue::Decisions`:
merging and assigning artists, albums and tracks. It doesn't depend on Last.fm history storage, which
also still allows decisions, as before. Inside a catalogue write only catalogue records can be created:
artists, albums, tracks, aliases, reviews and audit rows (`ListeningStorage::CATALOGUE_MODELS`). A play,
observation, submission or name variant is refused even while it is on.

**The Review tab** (Settings → Listening history → Catalogue matches; `GET /api/catalogue/reviews`,
`POST /api/catalogue/reviews/:id/approve|resolve|reject`) lists open `possible_match` and `ambiguous`
questions for your plays. Each shows the names as reported, how many plays they carry, what they are
linked to now, and each candidate with its MusicBrainz ID and plays.

- **Approve** ("Same recording"): the name-only entity is the identified candidate. It is merged, so
  every name linked to it follows. Needs a confirmation step.
- **Resolve** ("Only these plays", or "This one" when the names fit several): just these names are
  assigned to the candidate.
- **Reject** ("None of these"): the question closes and doesn't reopen for those candidates.

Every decision names the version shown (409 if it changed), is audited in `review_decisions` (source
`web`), and moves catalogue links only. While the switch is off the questions can be read but not
decided. Operator sessions can't decide.

**Identity manifests** (`Catalogue::Manifest`):

```sh
bin/rails catalogue:manifest FILE=identity-map.jsonl                              # dry run: one JSON line per outcome, then a summary
bin/rails catalogue:manifest FILE=identity-map.jsonl APPLY=1                      # needs CATALOGUE_DECISIONS_ENABLED
bin/rails catalogue:manifest FILE=… MIN_CONFIDENCE=medium                         # default: high only
bin/rails catalogue:manifest_revert BATCH=<batch>          # or ID=<entry id>; dry run unless APPLY=1
```

- **Key.** Each row finds the variant Navidrome stored its plays under: `navidrome_display_before`'s
  artist, title and album (else `old{}`), with `old_recording_mbid`, `old_release_mbid`, and
  `old_artist_mbids` when exactly one artist is credited. Paths and Navidrome ids are kept in the entry,
  never used.
- **The rule: a file's earlier plays go where its new plays will go.** The file's new identity (the
  names Navidrome displays after the retag, `navidrome_display_after`, and its trusted MBIDs) is resolved
  by the matcher's own rules (`Matcher#resolve`, which in a dry run creates nothing), and the old
  variant's artist, album and track links are assigned there through `Decisions.assign!`, as a person's
  decision, artist first. Per level:
  - **By MBID.** A new recording (`new_recording_mbid`), release (`release_mbid`) or artist MBID, when
    its confidence reaches `MIN_CONFIDENCE`: `recording_confidence`, `release_confidence`, and
    `artist_confidence` (else the recording's). An artist MBID counts only when exactly one artist is
    credited, as in Runout's key. A credit of several artists ("A vs B") has none and follows its names.
    So a sole artist MBID added (pilot-1 #4, #5) moves the artist link to the identified artist, as the
    new plays will.
  - **Following the file, without MBIDs** (pilot-1 #3: artist, title and album retagged, no IDs). Plays
    join the names the file plays under now. This needs `same_audio`, `navidrome_display_after`, and
    `display_before_file_count` = 1: if the old names were shared by several files, nothing says which
    plays were this one's (`old_names_shared_by_files`, `file_count_unknown`).
  - **An MBID the pipeline removed** (`mbid_removed`) doesn't move plays off the identified entity.
- **Retries after the retag.** A scrobble Navidrome sent again after the retag, read with the new tags,
  is held as a possible retry (§1.9). When a row shows it is the same file at the same moment, it is
  confirmed as the earlier play: its names are the row's `navidrome_display_after`, the earlier
  report's variant is the row's old one, the audio is unchanged, and the play time isn't after
  `phase1_completed_at`. The report is kept, marked `duplicate`, audited with source `manifest`. This
  writes listening records, so it needs Navidrome storage on (`navidrome_storage_off` otherwise).
  Anything else stays in Plays to check for a person.
- **Batches rolled back.** The pipeline never edits the map: to undo a batch it appends one row per
  file, `{"row_type": "reversal", "file_uid", "batch", "reverses_sha256", "reverted_at",
  "restored_path"}`, where `reverses_sha256` is the SHA-256 of the original line's exact text. A
  reversed row is neither applied nor chained (`reversed_in_map`). What Runout applied for it is
  reverted like `manifest_revert`, audited, and not over a later change (`changed_since`). Plays
  recorded while the new tags were live keep the links their names matched: they happened under those
  tags, and plays are never re-keyed by time. A later attempt for the file is a new forward row. A
  reversal naming no line in the file is `reverses_row_not_in_manifest`; an unknown `row_type` is a
  conflict.
- **Chaining.** Rows for one `file_uid` chain: plays go to the file's latest identity, so a corrected
  MBID never strands them on the wrong one. Not by `audio_sha256`, which several files can share. The
  audio hash is a consistency check: if it changes along a file's rows without `file_replaced`, that
  file's rows are `audio_mismatch` and not applied.
- **Outcomes.**
  - `would_apply` / `applied`, and `would_confirm_retry` / `confirmed_retry` (level `play`).
  - `already`: applied before, or already linked there; idempotent.
  - `skipped`: `not_in_runout`; `not_in_runout_raw_tags` (no `navidrome_display_before`: use the retag
    or permanent map); `not_from_navidrome`; `no_new_mbid` (nothing to follow);
    `confidence_below_minimum`; `mbid_removed`; `audio_replaced`; `file_count_unknown`; `no_album`;
    `no_old_names`; `navidrome_storage_off`; `reversed_in_map`; `reverses_row_not_in_manifest`.
  - `would_revert` / `reverted`, for a row the map reversed.
  - `conflict`: `decided_by_a_person`, `shared_with_other_sources`, `old_names_shared_by_files`,
    `conflicting_rows`, `audio_mismatch`, `target_ambiguous`, `target_unknown`, `invalid_json`,
    `not_an_object`, `unknown_row_type`.

  Conflicts are never forced; the Review tab handles them.
- **Audit and reversal.** Each change is a `catalogue_manifest_entries` row with the link before, the
  link after and the manifest row as received, plus a `review_decisions` row. `manifest_revert` puts the
  link back exactly, unless something changed it since (`changed_since`), and records that too.
- **Plays and the library.** Plays are never touched. The manifest file is only read; the task never
  writes it or the music library.

Running it against a real manifest, and switching `CATALOGUE_DECISIONS_ENABLED` on in a deployment, are
the owner's steps.

## 2. Milestone 2: library synchronisation (plan)

A separate integration that reads what is in the library through the Subsonic/OpenSubsonic API. It is
kept apart from listening history: library rows never create, change or remove plays, and removing a
song from Navidrome never touches its listens.

**Credential.** A dedicated Navidrome user, for example `runout-sync`, that is not an admin and has
access only to the libraries to sync. Navidrome has no read-only role, so a non-admin user is the
minimum. Turn scrobbling off for its players and never use it to play. Authentication: if
`getOpenSubsonicExtensions` lists `apiKeyAuthentication`, an API key; otherwise Subsonic token auth (`u`,
`t = md5(password + salt)`, `s`), which needs the password. Either is stored encrypted on a new
`listening_sources`-like row (`library_sources`, provider `navidrome`), set with a rake task, never in
Git.

**Reading.** Probe `ping` and `getOpenSubsonicExtensions`, then use `getScanStatus` (`lastScan`) to
skip when nothing changed. A full pass reads `search3?query=""&songCount=500&songOffset=…&artistCount=0&albumCount=0`
until a short page, paced like the other clients. About 100 requests cover 50,000 tracks.
`getArtists` and `getAlbumList2?type=alphabeticalByName` (pages of 500) fill in artist and album
records.

**Identity.** Navidrome's track ids change when files move in ways its scanner can't match, so a
library row's identity is the recording MBID where tagged, otherwise its exact names and length. The
Navidrome id is a mutable attribute, updated in place. A row that disappears and a new one with the same
MBID (or the same names and length) in one completed run is the same track moved, not a removal plus an
addition (§1.9).

**Stored per track** (`library_tracks`, Navidrome id indexed but not the identity): Navidrome track,
album and artist ids; title; `artist`, `displayArtist`, `artists[]`, `albumArtists[]`; album; year;
`genres[]`; track and disc number; duration; `musicBrainzId` and the album's and artists' MBIDs;
`suffix`, `contentType`, `bitRate`, `samplingRate`, `bitDepth`, `channelCount`, `size`; `created` (date
added); `present`, `first_seen_at`, `last_seen_at`, `removed_at`; and the raw item as jsonb. Metadata
only, never audio, no file paths. `library_albums` and `library_artists` hold the same for albums and
artists.

**Matching.** Each track's exact names and MBIDs become a name variant through `NameVariant.for!` and
`Catalogue::Matcher`, the same path Navidrome plays take. So a library track and its plays meet at the
catalogue `tracks` row, and MBIDs make it exact where tagged. Duplicates are avoided by the matcher's own
rules: never merging on name alone, and opening a review instead.

**Sync runs** (`library_syncs`: trigger, started, finished, pages, seen, added, changed, removed, error).
A run is mark-and-sweep: rows not seen in a *completed* run become `present = false` with `removed_at`. A
run that fails part-way marks nothing removed. Triggers: a recurring job (daily, plus after
`getScanStatus` changes) and a manual "Sync library" action. One run per source at a time
(`limits_concurrency`). Behind its own switch, `NAVIDROME_LIBRARY_SYNC_ENABLED`.

**Tests:** WebMock'd Subsonic responses in Navidrome's shape (OpenSubsonic fields present and absent),
pagination edges, a removed track keeping its plays, an interrupted run marking nothing, matching by MBID
and by name, and no audio or path stored.

## 3. Milestone 3: visibility (plan)

Reuse what exists: Settings → Sources (`src/pages/settings/SourcesSection.tsx`), which already renders
the Spotify and ListenBrainz cards from `GET /api/listening-sources`, and the existing Overview, Plays
and Time Machine pages, which already show every source's plays. No new dashboard.

- **Navidrome card in Sources.** Data is already served under `navidrome` in `/api/listening-sources`:
  state, connected and token-issued times, last submission, plays added, newest play, now playing,
  consecutive failures and last error, and counts of waiting, failed and rejected submissions. Add the TS
  type and a card in the existing style: "Receiving from Navidrome", "Last play received …", "Now
  playing: …", plus a failures line linking to the list below.
- **Ingestion failures.** `GET /api/listening-sources/navidrome/submissions?state=failed|rejected` lists
  received time, state, attempts and error, never the body. `POST …/submissions/:id/retry` runs
  `process!(force: true)`. Both are owner-only and blocked for operator sessions like other writes.
- **Library card** (after Milestone 2): last successful sync, tracks, albums and artists counted,
  removed since last sync, last error, and a "Sync library now" button (`POST …/navidrome/library-sync`,
  rate-limited like Spotify's manual sync).
- **Listening source.** Show "Navidrome" in the existing source labels (play rows and Overview's
  per-source counts, `HistoryImport::ImportStatus` already counts it). Recent activity is the existing
  Plays list.
- **Now playing** in the app header or Overview when `nowPlaying` is present, refreshed on focus.

## 4. Deployment on Voyager (commands for `boss`)

Superseded by **docs/voyager-migration.md**, which moves the whole of production (archive, Spotify
polling, backups) from Railway to Voyager and includes Navidrome:

- a staging instance and a real Navidrome scrobble with no Spotify poller: §3;
- pointing Navidrome at production: cutover step C8;
- the Compose file, env examples and backup timer: `deploy/voyager/`.

Navidrome-specific notes kept here:

**Troubleshooting.** `navidrome:status` shows `last_error` and the submission states. Navidrome's log
shows the code it got: 401 means the token (revoked, rotated or mistyped), 503 means Runout is switched
off, paused or couldn't store it, and Navidrome will retry. 400 means a malformed listen, kept in Runout
as `rejected` (`navidrome:reprocess STATE=rejected` after a fix).

**Rollback.**

- **Stop sending, lose nothing:** `navidrome:pause` (Navidrome buffers), or switch the ListenBrainz
  toggle off in Navidrome.
- **Stop for good:** switch the toggle off in Navidrome, then `navidrome:revoke` and
  `NAVIDROME_INGESTION_ENABLED=false`. Stored plays and submissions stay.
- **Undo the Navidrome config:** remove `ND_LISTENBRAINZ_BASEURL` and `runout-net` from its compose file,
  then `docker compose up -d`.
