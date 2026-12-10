# Multi-user Runout: audit and PR sequence (Spotify first, ListenBrainz ready)

Written 2026-11-05 at the owner's request. **Approved 2026-11-05 with two amendments (§7).** No production registration settings change and no
real user is invited without the owner's approval. PR #26 (playlists) stays parked. The owner's
account, archive and Spotify polling are preserved exactly.

## 1. Audit: single-user assumptions in the code today

Method: every API controller, job, rake task, table and the frontend copy were read for anything
that assumes one user or leaks across users. Severity: **blocker** (must change before a second
user), **fix** (wrong or confusing for a second user, not a leak), **ok** (already multi-user).

### 1.1 Authentication and registration

| Finding | Severity | Plan |
|---|---|---|
| No way in without Last.fm: users are created only by `Lastfm::SignIn` for an allowlisted username, or exist already for the operator's recovery link. There is no sign-up route (by design, 404). | blocker | PR 2: `bin/rails auth:invite_link[display_name,timezone]` creates the user and a single-use 15-minute link through the existing `SignInLink`; redeeming it signs the new user in and sends them to enrol a passkey. No public registration. |
| Sessions, passkeys, recovery codes, sign-in links are per user with cascading deletes; every passkey and recovery-code action uses `Current.user`; the recovery sign-in is rate-limited per IP. | ok | two-user tests in PR 1 |
| A new user has no passkey and no Last.fm identity. If the invitation link expires before enrolment, the account has no way in. | fix | PR 2: the operator re-issues a link (same task, by display name); the first visit lands on Settings → Account → Sign-in with "Add a passkey" first, and the session stays until a passkey exists. |
| `GET /api/session` reports `methods.lastfm`; the signed-out screen still offers "Sign in with Last.fm", which a tester cannot use (allowlist). | fix | PR 2: keep the button (the owner needs it until the cutover), add one line under it: "Last.fm sign-in is for the archive's owner; invited users sign in with a passkey." |
| The operator link lands on `/overview`, where a user with no plays sees "No listening history is stored yet". | fix | PR 2: land invited users on Settings → Sources after enrolment, with the onboarding steps (§3). |

### 1.2 User scoping on data

| Finding | Severity | Plan |
|---|---|---|
| Every data controller requires a session; every lookup is through `Current.user` (reviews, listening sources, passkeys, browser sessions, sync and import). No unscoped `find(params[:id])` exists. The archive gate is "this user's stored plays". Search joins the user's own scrobbles ("never anything only another user played"). | ok | PR 1 adds the two-user test matrix (every endpoint, both directions: 404 or empty, never the other user's data) |
| The catalogue is global by design: `artists`, `albums`, `tracks`, `name_variants`, genres, metadata, catalogue reviews and inferences carry no `user_id`. Plays, loved tracks, observations, sources, corrections, removals and decisions are per user. A second user's plays can create variants and catalogue rows that the first user never played; analytics only ever join through the user's own scrobbles, so nothing of another user's listening is visible. What *is* shared: catalogue merges and manual corrections (`catalogue_reviews`, `metadata_overrides`) apply to everyone's charts. | ok for the pilot | note in the plan; a per-user override layer is a later milestone if a tester's correction ever conflicts with the owner's |
| `review_decisions`, `scrobble_corrections`, `scrobble_removals`, `reconciliation_disputes` have `user_id` with cascade and `decided_by_id` with nullify: deleting a user removes their rows and keeps others' audit trails. | ok | |
| `listening_gaps` and `listening_polls` have no direct user FK but cascade through `listening_sources`. | ok | |
| Account deletion: `DELETE /api/account` destroys the user; every per-user table cascades (verified in the schema, §1.2 rows above); `Identity` holds the encrypted Last.fm key. Deletion confirms by display name (decoupling PR). | ok | PR 1 test: delete user B, assert user A's counts unchanged and B's rows gone from every table |

### 1.3 Background jobs

| Finding | Severity | Plan |
|---|---|---|
| Spotify: `SpotifyPollJob` enqueues one `SpotifyPollSourceJob` per active source; each runs under its own concurrency key and the poller's advisory lock; a failure backs off that source only (`consecutive_failures`, `next_poll_at`). One user's 401, `needs_reauth` or 429 never stops another's job, but a **429 or `QUOTA_EXCEEDED` pauses the shared pacer for everyone**, which is correct: the quota is per developer account. | ok | PR 3 test: source B failing (401, 429, invalid grant) while source A polls normally |
| Last.fm sync tick is per eligible user; off while history storage is off. | ok | |
| `CatalogueMatchJob`, `MetadataEnrichJob`, `CountCheckJob` work on the global catalogue, not per user. | ok | |
| Poll schedule: `SPOTIFY_POLL_SCHEDULE` every 5 minutes for every source → with N sources, N requests per 5 minutes, plus refreshes. Five users: 1,440 requests a day, well inside what a single source already does today times five. Rate limit is a 30-second rolling window; the pacer's 0.5 s spacing holds. | ok | PR 3: per-source stagger (sources spread across the 5 minutes) so five polls never land in the same second |

### 1.4 Source connections

| Finding | Severity | Plan |
|---|---|---|
| `Spotify::Account#connect!` binds the source to the user named in the signed OAuth `state`; the same Spotify account reconnecting keeps its source; a Spotify account already connected to another Runout user is refused (`AccountTaken`, unique index on provider + external account). Tokens are encrypted at rest; the client redacts them. Cursor and status live on the source (`high_water_at`, `next_poll_at`, `last_error`, `scopes`). | ok | PR 3 test: user B cannot connect user A's Spotify account; B's callback never touches A's source |
| The Spotify redirect URI and client are one app: fine, Development Mode allows 5 users on the dashboard's User Management list. The owner adds each tester's Spotify email there before they connect. | ok | PR 4 runbook step |
| `SPOTIFY_INGESTION_ENABLED` is global: on in production for the owner. A new user's polling is therefore on as soon as they connect. | fix | PR 3: a per-source `ingestion_enabled` is unnecessary for the pilot; instead the connect step tells the user collection starts now, and the source can be paused per user (exists). The global flag stays the kill switch. |
| `ListeningSource` and `ListeningObservation` providers are constrained to `spotify`; `scrobbles.source` to `lastfm`/`spotify`. | fix | PR 3: constraints gain `listenbrainz` now (additive), so the ListenBrainz PR later adds no migration to live tables |
| Last.fm: `LASTFM_ALLOWED_USERNAME` single-account mode refuses any second Last.fm account. Testers do not use Last.fm. | ok | unchanged |

### 1.5 Settings and pages for a user with no Last.fm

| Finding | Severity | Plan |
|---|---|---|
| Settings → History (import and sync) is Last.fm's. For a user with no connection the endpoints answer, but the panel talks about "your Last.fm history". | fix | **Amended:** History stays for every account and becomes provider-independent: a "Stored plays" panel (count, first and latest play, plays per source, from `GET /api/import` `stored`) for everyone; the Last.fm import, sync and period panels only when a Last.fm connection exists. Done in PR 1. |
| Sources → Last.fm panel shows "Historical archive / account". | fix | PR 2: for `none`, the panel says "Not connected" with no button (the owner's archive is the only Last.fm import; connecting Last.fm for others is a later decision). |
| Overview intro: "Every scrobble in your Last.fm history". Time Machine loading copy "Checking your Last.fm connection". Delete-account copy mentions the Last.fm key. `/connect` placeholder route says "Connect Last.fm". | fix | PR 2: copy becomes source-neutral ("your listening history"); `/connect` becomes the onboarding page |
| Empty archive: every chart and page already has an empty state ("No listening history is stored yet", "There are no scrobbles in your history yet"); the 409 gate makes the Overview show the connect prompt until the first play lands. | ok | PR 1 test with an account of 0, 1 and 3 plays |
| The shell banner's "attention" counts Last.fm review items and a failed Last.fm connection only; Spotify's "plays to check" show in Sources. A Spotify `needs_reauth` source is not in the banner. | fix | PR 3: `attention` gains sources in `needs_reauth`, so a revoked Spotify permission is visible on every page |
| Theme follows the account (`users.theme`); loved tracks, preferences and sessions are per user. | ok | |

### 1.6 Operations

| Finding | Severity | Plan |
|---|---|---|
| Rake tasks: `auth:recovery_link` takes a user id; `loved:import`, `spotify:verify` and the archive tasks act on the owner's account by configuration (single Last.fm user). | ok | tasks that need a user take an explicit id; documented in PR 2 |
| Backups dump the whole database (all users) and the restore test compares table checksums; the encryption keys are shared. A tester's data is in the owner's backups, which the beta terms state. | ok | PR 4 verifies a backup and restore after the first tester's data exists |
| Production smoke test signs in one fake Last.fm user. | fix | PR 4: the smoke test gains a second, invited, Spotify-only user and the isolation assertions |

### 1.7 Spotify API limits (checked 2026-11-05, see `docs/playlists-plan.md` §1 for sources)

Development Mode: the owner needs active Premium; **5 users per app**, allowlisted by email in the
dashboard; the quota is per developer account and shared by all its apps; `429` with
`reason: QUOTA_EXCEEDED` when used up; rate limit on a rolling 30 s window. Recently Played returns
the 50 most recent plays and is known to omit some events (`docs/spotify-plan.md` §9 and the
measured gaps): onboarding says so plainly. Polling does no metadata lookups: a play is stored from
the Recently Played item itself.

Pilot size: the owner plus at most four testers. The fifth slot is reserved for the owner's second
account if ever needed. Each connected source costs 12 requests an hour; five sources are 60 an hour.

## 2. Target design

- **Accounts:** a `User` with a display name, timezone and theme; sign-in by passkey or recovery
  code; Last.fm identity optional (the owner only); any number of `listening_sources` per user,
  one per provider account. Sources are independent: a user may have Spotify, ListenBrainz, both
  or none; each has its own credentials, cursor, status, schedule and errors.
- **Providers:** `Listening::Recorder` and `Listening::CrossSource` already take the provider from
  the source. A `Listening::Provider` registry (`spotify` now, `listenbrainz` after step 0) maps a
  provider name to its client, poller and settings panel, so adding ListenBrainz touches no
  Spotify code. Cross-provider dedup for a user with both runs through the existing rule (same
  artist and title within the play window → linked, never counted twice; similar → review).
- **Isolation rules, enforced and tested:** every endpoint scoped to `Current.user`; another
  user's id is 404 or an empty list; provider callbacks bind to the user in the signed `state`;
  jobs take a source id and re-check ownership on load; the catalogue stays shared, listening data
  never is.

## 3. Onboarding (the invited user, five screens, nothing else)

1. **Invitation:** the operator runs `bin/rails auth:invite_link["Dana",America/Los_Angeles]`
   over `railway ssh`, which prints a single-use link (15 minutes) and the beta note to send with it.
2. **Passkey:** the link signs them in and opens "Welcome to Runout. Add a passkey to sign in from
   now on." The existing enrolment runs; the recovery codes appear once with "Save these now".
3. **Connect Spotify:** one panel: what Runout stores (plays Spotify reports, in their own archive),
   the known limitation ("Spotify reports your 50 most recent plays and sometimes misses one; Runout
   records what it gets and never invents the rest"), the beta note (the owner can see the database
   and backups contain it), and the Connect button, which runs the existing OAuth flow.
4. **Collecting:** "Spotify is connected. Runout checks every five minutes; your first plays
   appear within ten minutes of listening." with the source status.
5. **Overview:** empty until the first play, then it grows. The sidebar shows their name.

Same tokens, same five themes, no new components beyond the onboarding page.

## 4. PRs

| PR | Contents | Deploy effect |
|---|---|---|
| **1. Multi-user security and account readiness** | the two-user test matrix (every endpoint both ways, deletion boundaries, empty and small archives, `ImportStatus` without a connection); `attention` includes `needs_reauth` sources; provider constraints gain `listenbrainz` (additive migration); source-neutral copy; the History tab hidden without Last.fm; the `/connect` placeholder removed | copy changes only for the owner |
| **2. Invitation-only registration and onboarding** | `auth:invite_link`, redeem → passkey-first landing, onboarding page, "invited users sign in with a passkey" note, landing on Settings → Sources, operator runbook | nothing until a link is issued |
| **3. Multi-user Spotify connections and polling** | poll stagger per source, per-user failure tests (401, 429, invalid grant, revoked permission), `AccountTaken` and callback-ownership tests, onboarding limitation copy, dashboard allowlist step in the runbook | no change for the owner's source |
| **4. Pilot verification** | smoke test with two users (one Last.fm, one invited Spotify-only); rehearsal on the disposable copy with two synthetic accounts; backup and restore check; the owner's go-live checklist: allowlist the tester's Spotify email, issue the link, watch the first poll | owner's go at each step |

Estimates: PR 1 one day, PR 2 one day, PR 3 one day, PR 4 half a day with the owner.

## 5. Verification before any real invitation (§6 of the owner's brief)

On the disposable copy with two synthetic accounts: no cross-user API access (the matrix), no
cross-user token or source access (connect B, read A's sources: empty), no cross-user job work
(poll B while A is paused; A's cursor unchanged), independent passkeys and recovery, independent
Spotify callbacks (the `state` names the user), empty and small archives, deletion boundaries, the
owner's data checksums unchanged before and after, the owner's polling unchanged ("polls ok"),
backup and restore valid. Only after all of that, and the owner's go: production deploy with no
invitation issued, then one tester.

## 6. Decisions for the owner

1. Invitations as operator-run links with a display name and timezone, no email service. Proposed: yes.
2. ~~Hide Settings → History for accounts without Last.fm~~ **Amended by the owner:** History stays for everyone, provider-independent; only Last.fm-specific controls hide without a connection.
3. The shared catalogue stays shared for the pilot. **Conditionally approved:** ordinary testers must not apply global merges, corrections or overrides. Audit result: no API route writes catalogue links, merges or overrides; those exist only as operator rake tasks. PR 1 adds a test that pins this (`multi_user_isolation_test.rb`, "cannot change the shared catalogue through the API"). Tester review suggestions stay in per-user tables.
4. Add the `listenbrainz` provider values to the constraints now, in PR 1, so step 0's outcome needs no live-table migration later. Proposed: yes.
5. Pilot size: owner plus up to four testers on the current Spotify app. Proposed: yes.

## 7. Owner's approval (2026-11-05) and PR 1 record

Approved with amendments: (1) invitations expiring, single-use, securely generated, scoped to the
intended enrolment; onboarding complete only after passkey enrolment and recovery codes; (2)
History kept for every account, provider-independent; (3) shared catalogue changes operator-only;
(4) ListenBrainz identifiers now, no ingestion before step 0; (5) pilot of the owner plus up to four
allowlisted Spotify accounts; registration invitation-only. No registration enablement, real
invitation or onboarding deploy without the owner's explicit approval.

**PR 1 (branch `multi-user-readiness`) contains:** the two-user isolation test
(`server/test/integration/multi_user_isolation_test.rb`: every endpoint both ways, empty and small
archives, deletion boundaries, catalogue unchanged by any user action, plays recorded through one
account's source belong to it only, lost permission counted for its owner only); the additive
migration `20261105000002` (provider constraints gain `listenbrainz`; `up`/`down` proven on the
test database; `ListeningStorage.enabled?("listenbrainz")` stays false); `attention` and sync
health count a source in `needs_reauth`; `GET /api/import` gains `stored`; Settings → History shows
"Stored plays" to every account and the Last.fm panels only with a connection; source-neutral copy
on Overview, Time Machine, the sidebar, account deletion and the `/connect` placeholder.

**PR 2 (branch `invitations`) contains:** `sign_in_links.kind` (`recovery` 15 minutes, `invitation`
24 hours; additive migration `20261105000003`); `bin/rails auth:invite_link[display_name,timezone]`
creates the account and prints the link (reuses an unfinished invitation's empty account, never one
with a passkey or an identity; refuses a bad timezone, an empty name, or the passkeys flag off); an
invitation is single use, expiring, and scoped to enrolment (dead once the account has a passkey,
even unopened); redeeming it lands on `/welcome`; the recovery link is unchanged. Frontend: the
onboarding page (`/welcome`: add a passkey, save the recovery codes shown once, connect Spotify or
skip; the known Recently Played gap and the beta note stated), the shell sends an account with no
passkey and no Last.fm to `/welcome` from every page until it has one, and the signed-out screen
says Last.fm sign-in is the owner's. Tests: `invitations_test.rb` (6), `OnboardingPage.test.tsx` (3).

**Operator runbook (production, only with the owner's approval):**
```
railway ssh -s runout -- bin/rails "auth:invite_link[Dana,America/Los_Angeles]"
```
Send the printed link to the person over a private channel with the beta note. It is valid for 24
hours and works once. If it expires unopened, run the task again with the same name. Before they
connect Spotify, add their Spotify email under User Management in the Spotify dashboard
(Development Mode, 5 users).

**PR 3 (branch `multi-user-spotify`) contains:** the tick spreads the accounts' polls evenly across
its five minutes (one account polls at once, as before); `multi_user_polling_test.rb` proves, with
two accounts against a stubbed Spotify: the stagger and that paused and re-auth accounts are left
out; a refused refresh token stops one account only (its owner is told through `attention`, the
other keeps polling and its plays); a 429 or 403 backs one account off while the other polls on
and nothing is added twice; every play belongs to the account whose source reported it, even the
same track at the same second, never linked across accounts; a Spotify account bound to one Runout
user cannot be connected to another. Nothing else changes: the existing OAuth flow, token
encryption, per-source cursor and status, and the shared pacer already work per account.

**Runbook additions (with the owner's approval only):** before a tester connects Spotify, add their
Spotify email under User Management in the Spotify dashboard (Development Mode, 5 users); after
they connect, confirm over `railway ssh` that `ListeningSource` has one row per account with its
own `high_water_at`, that each account's polls are `ok`, and that `Scrobble.group(:user_id).count`
grows only for the account that listened.

**Rate-limit review (owner's question before merging PR 3), with evidence:**
1. *401 or 403 affect one account only.* `Spotify::Poller#fail!` writes the polled source alone
   (`last_poll_at`, `consecutive_failures`, `last_error`, `next_poll_at`); a 401 triggers one
   refresh for that source (`Account#with_token`), and a refused refresh marks that source
   `needs_reauth` and clears only its credentials. Tests: `poller_test.rb` ("401 even after
   refreshing", "403 waits an hour", "refused refresh"), `multi_user_polling_test.rb` ("refused
   refresh token stops only that account", "a rate limit or a 403 on one account").
2. *A standard 429 is respected across accounts.* `Spotify::Client#check!` cools the shared pacer
   (`api_request_slots`, key `spotify`) down for Retry-After (capped at an hour), and every
   account's next request goes through `reserve!` on that same row: a worker that would wait
   longer than `MAX_WAIT` (120 s) gets `rate_limited` for that account at once with `next_poll_at`
   set to the pause and makes no request; a shorter wait is simply waited. Sync now cannot
   override it (`BINDING`). Test: "a standard 429 on one account holds every account".
3. *`QUOTA_EXCEEDED` is recognised* (`reason` in the 429 body, `Error::QuotaExceeded`), the
   polled account waits at least an hour, Sync now cannot override it. **Fix in this PR:** the
   shared cool-down for an exhausted quota is now at least an hour too (`Client::QUOTA_COOL_DOWN`),
   so the other accounts wait it out instead of each spending a request to learn the same answer.
   Tests: "an exhausted developer quota waits at least an hour" (single), "an exhausted developer
   quota on one account holds every account" (two accounts).
4. *A shared pause never touches cursors, status or history.* `fail!` never writes `high_water_at`,
   `covered_from`, `plays_added` or `state`; `finish_ok!` runs only on a successful read. The
   two-account 429 test asserts those columns and the play count unchanged.
5. *Resume without duplicates.* After the window the same page is read again and recorded as
   `seen` (unique `source_event_id` per source); the test asserts one play per account and
   `recorded: {seen: 1}` on the resumed poll, with failure counters back to zero.

**PR 4 (branch `pilot-verification`) contains the full-journey verification the owner asked for:**
invitation → passkey enrolment → recovery codes → Spotify connection → first recorded play →
returning sign-in → independent account deletion, three ways:

1. `server/test/integration/pilot_journey_test.rb`: the whole journey over HTTP beside the owner's
   account, with a fake authenticator and a stubbed Spotify: the invitation task and link, passkey
   enrolment with the ten codes, the link dead afterwards, the OAuth flow binding the source to the
   invited user, the first poll recording the first play on their account only (search never
   reaches the owner's plays), returning sign-in with the passkey and with a recovery code (used
   once), and deletion that leaves the owner's rows and browser session exactly as they were.
2. The production smoke test (`test/smoke/production`, run by CI on the production image with the
   fake Spotify and Last.fm): a second account is invited inside the container, redeems its link,
   is isolated on every answer, cannot take the owner's Spotify account (`account_taken`),
   connects its own (the stub now answers for a second account), gets its first plays on its own
   account from the real poll tick, and deletes itself without touching the owner's rows. The
   container runs with `RUNOUT_PASSKEYS_ENABLED=true`, as production does.
3. A browser rehearsal on the disposable copy (`runout_loved_check`, headless Chrome with a virtual
   authenticator): the invitation link opens `/welcome`, every page returns there until a passkey
   exists, the passkey brings the codes, the source step states the Recently Played gap, "Skip for
   now" opens the empty Overview with the invited name in the sidebar, sign-out from the account
   menu, sign-in with the passkey and then with a recovery code (used once), deletion by name, and
   the owner's copy unchanged before and after (plays, loved songs, passkeys, sources). Script:
   `server/test/smoke/rehearsal/journey.mjs` (refuses the development and production databases).
   Run 2026-11-06: 26 checks passed, 0 failed; the copy's 209,605 plays and 859 loved songs
   unchanged.

One layout fix found by the rehearsal: at 1280 px the period bar overflowed once the account menu
joined it; the compact spacing now applies up to 1339 px.

**Go-live checklist (each step on the owner's word):**
1. Merge PR 4; the deploy changes nothing visible for the owner.
2. Add the tester's Spotify email under User Management in the Spotify dashboard.
3. `railway ssh -s runout -- bin/rails "auth:invite_link[Name,Area/City]"`; send the link privately
   with the beta note (ListenBrainz-style public history does not apply; Spotify's Recently Played
   gap and the owner's access to the database and backups do).
4. After they connect: `ListeningSource` has their row, their first poll is `ok`, and
   `Scrobble.group(:user_id).count` grows only for them; the owner's polls continue.
5. A backup after the first tester's data exists, restore-tested as usual.

**Revocation and rollback (2026-11-06):** everything destructive takes the account's immutable id,
checks the display name against it, and needs an explicit confirmation.
- Revoke an unredeemed invitation (nothing else changes):
  `railway ssh -s runout -- bin/rails "auth:revoke_invitation[<uuid>,<display name>]"`. It expires
  every unused invitation link for that account and says whether the account is empty.
- Remove an invited account and everything stored for it:
  `railway ssh -s runout -- bin/rails "auth:remove_account[<uuid>,<display name>,DELETE <uuid>]"`.
  Without the exact third argument it only prints what it would remove. An account with a Last.fm
  identity (the owner's) is refused: that one is deleted from its own Settings, never by a task.
- A tester deletes themselves from Settings → Account; the notice names the service they connected
  (Spotify's Manage apps, or Last.fm's application settings) and the backup retention.
- App rollback: Railway, redeploy the previous deployment. The migrations since PR 1 are additive
  and their reversals were tested; no data step is needed.

**Beta disclosure** (on the onboarding source step): Spotify's Recently Played omissions; the
operator can read the database and so the listening history; encrypted backups keep daily copies
for 30 days and monthly ones for 12 months; deletion from Settings removes everything at once and
earlier backups age out on that schedule.

## 8. Phase 0 hardening (2026-12-07)

1. Catalogue decisions are now admin-only.
2. Request rate limits have a dedicated memory store and analytics use a 64 MB cache (B1 moves the counters to PostgreSQL, below).
3. Listening polls and gaps gain user foreign keys with validation when existing rows pass the ownership checks.
4. Track details and new memories require a non-removed play, for every role; existing memories keep their song details. Remembering a song never played here becomes a separate feature that does not address songs by catalogue id.
5. Identity manifests track applications per user and report conflicts for variants played by other accounts.
6. Metadata overrides invalidate cached analytics.

After deploy, the owner grants admin access to their own account before using catalogue decisions.
See [Catalogue administration](operator-access.md#4-catalogue-administration).

### B1: accounts and roles

`RUNOUT_MODE` defaults to `personal` and accepts `hosted` for the separate beta deployment for
5–20 trusted users. Hosted mode refuses Spotify API credentials and enabled Spotify ingestion or
playlist import at boot. Signed-in session responses include a `providers` array with availability
for Spotify polling, Last.fm, ListenBrainz and Navidrome. Each entry has an ID, an availability
boolean and a reason when unavailable.

Registration is invitation-only. An admin or operator issues a code valid for seven days by
default (one to fourteen days). The person supplies the code, a display name and an IANA timezone,
then registers a passkey. Successful registration creates the member account, starts their session
and shows their recovery codes once. Recovery uses those codes. Personal-mode invitation links
open a welcome confirmation page where the recipient can accept the link once.

Admins can list account and invitation metadata, change account roles and features, and issue or
revoke active invitations through `/api/admin`. An account list includes sign-in method counts and
the latest session activity. The last admin retains that role until another admin is granted
access. Operator sessions have read-only access.

Grant `lastfm_sync` and `spotify_playlists` per account. The global switches still apply, and
Last.fm sync also requires history storage. `LASTFM_SYNC_ALLOWED_USERNAMES` and
`SPOTIFY_PLAYLIST_IMPORT_ALLOWED_USERNAMES` continue to work during the transition and are
deprecated. `LASTFM_ALLOWED_USERNAME` still controls Last.fm sign-in.

### B1: PostgreSQL rate-limit counters

Request rate-limit counters are keyed by HMAC-SHA256, shared across application processes,
and survive restarts. An hourly job removes counters that expired more than an hour ago.

## B2a · Spotify Extended Streaming History

A signed-in account can upload JSON files from Spotify's Extended Streaming History export, or a ZIP
containing them, through `POST /api/imports/spotify-history`. `SPOTIFY_HISTORY_IMPORT_ENABLED` defaults
off. The importer runs in personal and hosted mode without Spotify API credentials. Each JSON file
has its own import status and SHA-256, including when uploaded as part of a ZIP. Only the matching
audio filenames in a ZIP are processed. Each import from that ZIP reports the archive's ignored
entry count.

Each track played for at least 30 seconds by default qualifies. Private sessions, podcast and
audiobook entries, short plays, and malformed entries are counted separately. The importer uses
Spotify's end timestamp and time played to estimate the start, and uses the existing one-second
tolerance for matching Spotify end timestamps and track IDs. A new play counts once. Another source's
matching play gets an observation, ambiguous matches go to review, and overlapping files report
existing observations as seen. The first import that recorded an observation owns it.

The parsed history drops IP addresses, country, platform, user agents, incognito flags, offline
timestamps and usernames. The raw export is stored privately while queued or parsing, removed on
success, and kept for up to seven days plus the daily cleanup interval on failure. Deleting an
import removes its observations. For plays created by that import, a surviving observation keeps
the play present. A file-only play is marked removed, and the removal is audited. Listing, viewing, and removing imports stay available when uploads are off.

ListenBrainz connection and reconnection require the account holder's public-data acknowledgement.
The connection status includes the time they acknowledged it.

### Owner runbook for an approved trial

With the owner's explicit approval, apply the migrations forward and enable
`SPOTIFY_HISTORY_IMPORT_ENABLED` for both the web process and the job worker in the approved
environment. Give both processes the same private storage directory using `FILE_IMPORTS_ROOT`
(`config.x.file_imports_root`, default `storage/imports`). Keep that directory outside public serving and backups.

Sign in as the owner and POST the approved export as multipart `files[]` using the signed-in,
same-origin API session. Check the returned IDs with `GET /api/imports/:id`. Review the counts for
created, linked, seen, skipped, and pending review entries. Re-upload the same file and confirm the
response returns the same ID. Check any pending matches in listening-source review. Turn the flag
off when the approved trial ends. Deleting an import or changing real listening history requires
separate owner approval.

## B2c · ListenBrainz Export History

A signed-in account can upload exactly one ZIP exported by ListenBrainz through
`POST /api/imports/listenbrainz`. `LISTENBRAINZ_IMPORT_ENABLED` defaults off and is independent of
`LISTENBRAINZ_INGESTION_ENABLED`: an import needs no connected account and makes no request to
ListenBrainz. The archive is limited to 250 MB compressed, 50 MB per entry, 1 GB uncompressed in
total, and 600 monthly listen files. Unsafe paths and entries whose size or CRC do not match are
rejected.

The importer reads monthly JSONL files one line at a time and records valid listens oldest first
through the same mapping and recorder as the ListenBrainz poller. Malformed lines are skipped and
counted. If the export username matches this account's verified ListenBrainz source, that source is
used; otherwise a private per-account file source is used. A file source is never polled or shown as
a connected account, and an unverified export username never binds an account.

Imports are deduplicated per account and archive SHA-256. Overlapping archives and a connected
source can independently attest the same listen without counting it twice. Deleting an import
removes only its attestation; a play remains when another import, a poll, or another source also
attests it. Raw ZIPs use the same private directory and seven-day failed-import cleanup as Spotify
history files, and are removed immediately after a successful import.

For an owner-approved import, enable `LISTENBRAINZ_IMPORT_ENABLED` in both the web and job-worker
processes and use the same `FILE_IMPORTS_ROOT`. Keep `LISTENBRAINZ_INGESTION_ENABLED` separate: it
continues to control account connection and polling only. Listing, status, and deletion remain
available while uploads are disabled.

## B2b · Personal scrobbler tokens

Runout accepts listens directly from clients that support a custom ListenBrainz submission URL.
`SCROBBLER_INGESTION_ENABLED` defaults off. Each signed-in account can have up to ten active
tokens, each with its own label, source, last-used time, and observation count. Runout shows
the token once when it is created and keeps only its digest. Revoking a token disconnects its
source and preserves its listening history.

Submissions are stored before acknowledgment and processed through the same recording and review
rules as other sources. The submitted `listened_at` is the start of the play. Now-playing reports
expire and are never counted as plays.

### Send plays from a scrobbler app

With scrobbler ingestion enabled, create a named token for the client. In the client, select the
custom ListenBrainz destination, then enter the following values.

| Client | ListenBrainz API URL | Token |
| --- | --- | --- |
| Pano Scrobbler · custom ListenBrainz account | `<your Runout>/api/listenbrainz/1/` | The `rst_` token |
| Web Scrobbler · custom ListenBrainz URL | `<your Runout>/api/listenbrainz/1/` | The `rst_` token |
| multi-scrobbler · ListenBrainz output client | `<your Runout>/api/listenbrainz/1/` | The `rst_` token |

If your client adds `/1/` itself, enter `<your Runout>/api/listenbrainz` as its base URL.
