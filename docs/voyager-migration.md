# Moving Runout production from Railway to Voyager

State on 2026-12-02: **plan only. Nothing here has run.** Railway serves production at
`https://runout.idlewinny.com` (docs/railway-deployment.md). This document moves production to Voyager,
the owner's server that also runs Navidrome. It keeps the whole archive, keeps Spotify ingestion going
with exactly one poller at any moment, and keeps Railway intact as the fallback.

**Who runs what.** Every command here is run by `boss`, or on the owner's own machine where it says so.
The development agent (`agent`) runs none of them and has no access to production databases, secrets,
backups or Docker (§8).

**Labels.** Each step is marked:

- **[PREP]** is safe preparation. It changes nothing on Railway and nothing anyone uses. Every
  [PREP] step can be repeated or abandoned.
- **[CUTOVER]** changes production. It needs the owner's go at the time, and is done in the order of §5.
- **[ROLLBACK]** returns production to Railway (§7).

Shorthands, defined once per `boss` shell on Voyager:

```sh
rc()  { docker compose -f /srv/services/runout/compose.yaml --env-file /srv/services/runout/instance.env "$@"; }           # production
rcs() { docker compose -f /srv/services/runout-staging/compose.yaml --env-file /srv/services/runout-staging/instance.env "$@"; }   # staging
rcr() { docker compose -f /srv/services/runout/compose.yaml --env-file /srv/services/runout-rehearsal/instance.env "$@"; } # rehearsal
```

Railway commands run wherever your Railway CLI is logged in and linked to the Runout project (`railway
link`), on Voyager as `boss` or on your own machine.

## 1. Audit: what Railway runs today

From the repository (`Dockerfile`, `config/`, docs/railway-deployment.md). §2.1 confirms the live values
read-only.

| Part | Today on Railway | On Voyager |
|---|---|---|
| App | One container from the root `Dockerfile`: Puma, the built frontend, Solid Queue as threads in Puma (`SOLID_QUEUE_IN_PUMA=async`). Start runs `deploy:release` (`db:prepare`, refusing a database with tables but no migration records). | The same image, built from the reviewed commit, run by Docker Compose (`deploy/voyager/compose.yaml`). |
| Database | Railway PostgreSQL **18** with three databases: `runout` (live archive), `railway` (pre-merge fallback, kept untouched), `runout_queue` (Solid Queue). About 120 MB; an encrypted backup is about 11 MB. | `postgres:18`, its own container and internal network, data in `/srv/services/runout/postgres`. Only `runout` moves. `runout_queue` is created empty, and `railway` stays on Railway. |
| Recurring jobs (`config/recurring.yml`) | `spotify_poll` every 5 min (active); `listenbrainz_poll` and `inferred_artwork` (only with the ListenBrainz switch); `metadata_enrichment` (only with its switch); `import_watchdog`, `history_sync`, `history_count_check` (do nothing while Last.fm storage is off); `clear_solid_queue_finished_jobs`. | The same list, plus `navidrome_sweep`, registered by the app on boot. Nothing to copy: queued jobs are transient. |
| Switches | `SPOTIFY_INGESTION_ENABLED=true` (approved 2026-11-03); `RUNOUT_PASSKEYS_ENABLED=true`; `LISTENBRAINZ_INGESTION_ENABLED` (read it in §2.1); Last.fm storage and enrichment off. | Each copied at the step that turns it on (§5). |
| Secrets | `SECRET_KEY_BASE`, three `ACTIVE_RECORD_ENCRYPTION_*`, `ROLLBACK_ACTIVE_RECORD_ENCRYPTION_*` (old keys for the `railway` database), Last.fm and Spotify app credentials. | Copied directly into `boss`-only files (§2.3). The `ROLLBACK_*` keys stay on Railway. |
| Hostnames | `APP_ORIGIN=https://runout.idlewinny.com`, `APP_ORIGINS=https://runout-production.up.railway.app`, `SPOTIFY_REDIRECT_URI` on the domain. **Passkeys are bound to `runout.idlewinny.com`.** | Private, through Tailscale: `https://<voyager>.<tailnet>.ts.net` (§2.4, decision D1). |
| Backups | A Railway cron service (`deploy/backup/`), daily at 10:00 UTC. Read-only role, dump at one snapshot, restore check, then encrypted to the owner's certificate and pushed to a private GitHub repository. A watchdog workflow there alerts if the newest backup is over 26 hours old. | The same image, run by a systemd timer at 10:00 UTC into the same repository, so the watchdog keeps working (§6). |

**What the archive contains, all of which moves.** Every table of `runout`: users, identities (Last.fm,
with encrypted session keys), sessions, passkeys and recovery codes, Last.fm connections, import runs,
windows, fetches and staging rows, scrobbles (Last.fm, Spotify, ListenBrainz), observations, polls,
gaps, listening sources (encrypted Spotify refresh tokens), name variants, the catalogue, genres and
MusicBrainz metadata, loved songs, memories, reviews and decisions. `pg_dump` takes it whole. The
restore is compared table by table (§5, C5).

**PostgreSQL compatibility.** Same major version (18) on both sides, and a logical dump and restore, so
there is no on-disk format question. Indexes are rebuilt on restore, which also rules out a collation
library difference between Railway's image and Voyager's. Both extensions, `btree_gist` and `pg_trgm`,
ship in `postgres:18`. Check constraints are written in the `::text IN (...)` form that survives a
restore (docs/railway-deployment.md §7; CI's `schema_restore_check.sh` enforces it). Two things to
confirm in §2.1: the database's locale (`datcollate`, normally `en_US.utf8` on both), and that
Voyager's `postgres:18` minor version is the same as Railway's or newer.

**What changes for you on Voyager.**

- **New address.** Sign in again on the Tailscale address. Cookies are per host. Session rows still
  move.
- **Passkeys don't follow.** They are bound to `runout.idlewinny.com`, so on the new hostname they don't
  work (D1). Last.fm sign-in does, since Last.fm takes the callback per request.
- **Spotify polling needs no change.** It uses the stored refresh token with the same client
  credentials, and token refresh sends no redirect URI. `SPOTIFY_REDIRECT_URI` matters only when
  reconnecting.
- **Other accounts.** Invited accounts, such as a ListenBrainz pilot tester, keep their data but can't
  reach a tailnet-only address unless you share the device with them (D2).

### Decisions needed before §5

| | Decision | Recommendation |
|---|---|---|
| D1 | Hostname on Voyager | The Tailscale name. Railway keeps `runout.idlewinny.com`, so rollback needs no DNS change. Passkeys: sign in with Last.fm, then, if you want, set `RUNOUT_PASSKEYS_ENABLED=true` on Voyager and enrol a new passkey for the new hostname (your approval, per `CLAUDE.md`). Keeping `runout.idlewinny.com` privately is possible (a DNS record to Voyager's Tailscale IP plus a certificate by DNS challenge), but it moves the domain away from the fallback. |
| D2 | Other accounts | Count them in §2.1. If one is in use, share Voyager with that person in Tailscale (they then use a recovery link, which needs passkeys on), or tell them the service has moved. |
| D3 | Backup destination | The existing private backups repository and watchdog (§6). |
| D4 | Railway's backup job after cutover | Pause it once Voyager's first backup is verified. Two producers in one repository halve how many days retention keeps. |
| D5 | Cutover window | A quiet hour, ending at the 10:00 UTC backup (§5). |

## 2. Preparation [PREP]

### 2.1 Read-only inventory of Railway

Counts and settings only, no content.

```sh
# Variable names, never values.
railway variables --service runout --json | python3 -c 'import json,sys; print("\n".join(sorted(json.load(sys.stdin))))'
railway variables --service backup --json | python3 -c 'import json,sys; print("\n".join(sorted(json.load(sys.stdin))))'
# Two switch values that §5 needs (booleans, not secrets).
railway variables --service runout --json | python3 -c 'import json,sys; v=json.load(sys.stdin); print({k: v.get(k) for k in ["SPOTIFY_INGESTION_ENABLED","LISTENBRAINZ_INGESTION_ENABLED","METADATA_ENRICHMENT_ENABLED","RUNOUT_PASSKEYS_ENABLED"]})'
# Server version, databases, locale, sizes, extensions.
railway ssh --service Postgres -- sh -c 'psql -X -A -t -d runout -c "select version()" -c "select datname, datcollate, datctype, pg_size_pretty(pg_database_size(datname)) from pg_database where not datistemplate order by 1" -c "select extname, extversion from pg_extension order by 1"'
# Accounts and sign-in methods (counts).
railway ssh --service runout -- bin/rails runner 'puts({ users: User.count, with_lastfm: Identity.where(provider: "lastfm").distinct.count(:user_id), passkeys: WebauthnCredential.group(:user_id).count.size, sources: ListeningSource.group(:provider, :state).count, plays: Scrobble.group(:source).count }.to_json)'
```

Record the answers next to D1–D5. If `railway ssh … psql` asks for a password, prefix the command inside
`sh -c` with `PGPASSWORD="$PGPASSWORD"`.

### 2.2 Voyager: Tailscale, folders, network, images

```sh
# Tailscale (if not already): install, join, and enable MagicDNS and HTTPS certificates in the admin console.
sudo tailscale up
tailscale status --self    # note the MagicDNS name: <voyager>.<tailnet>.ts.net

# Folders, boss-only. The agent has no access (checked in §8).
# /srv/services is boss's own (0700), so no sudo. Don't create postgres/: Docker creates it on first
# start so the container's postgres user (uid 999) can enter it; the 0700 folder around it keeps it private.
(umask 077 && mkdir -p /srv/services/runout/secrets /srv/services/runout/migration)

# The private network Navidrome and Runout share. Internal: no internet through it, no published port.
docker network create --internal runout-net

# Images from the reviewed commit on GitHub, never from /srv/apps/runout (the agent can write there).
SHA=<full SHA of the reviewed merge commit on main>
SRC=/srv/services/runout/src
[ -d $SRC ] || git clone -q https://github.com/carmensea/runout.git $SRC
git -C $SRC fetch -q origin && git -C $SRC checkout -q --detach $SHA && git -C $SRC rev-parse HEAD   # prints $SHA
docker build -t runout:$SHA $SRC
docker build -t runout-backup:$SHA $SRC/deploy/backup
cp $SRC/deploy/voyager/compose.yaml $SRC/deploy/voyager/archive_fingerprint.sql $SRC/deploy/voyager/run-backup.sh /srv/services/runout/
chmod 700 /srv/services/runout/run-backup.sh
docker pull postgres:18 && docker run --rm postgres:18 postgres --version   # same as Railway's minor, or newer
```

### 2.3 Production secrets, copied without being shown

```sh
cd /srv/services/runout && umask 077
cat > instance.env <<EOF
RUNOUT_PROJECT=runout
RUNOUT_DIR=/srv/services/runout
RUNOUT_TAG=$SHA
RUNOUT_PORT=3000
RUNOUT_ALIAS=runout
EOF
openssl rand -hex 32 | tr -d '\n' > secrets/db_password

# runout.env: Railway's keys and Last.fm credentials, copied straight into the file, plus Voyager's own values.
railway variables --service runout --json | python3 -c '
import json, sys
v = json.load(sys.stdin)
for k in ["SECRET_KEY_BASE", "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY", "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY",
          "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT", "LASTFM_API_KEY", "LASTFM_SHARED_SECRET", "LASTFM_ALLOWED_USERNAME"]:
    print(f"{k}={v[k]}")
' > runout.env
PW=$(cat secrets/db_password); ORIGIN=https://$(tailscale status --self --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
cat >> runout.env <<EOF
DATABASE_URL=postgres://runout:$PW@db:5432/runout
QUEUE_DATABASE_URL=postgres://runout:$PW@db:5432/runout_queue
APP_ORIGIN=$ORIGIN
SPOTIFY_INGESTION_ENABLED=false
LISTENBRAINZ_INGESTION_ENABLED=false
NAVIDROME_INGESTION_ENABLED=false
LASTFM_HISTORY_STORAGE_ENABLED=false
METADATA_ENRICHMENT_ENABLED=false
RUNOUT_PASSKEYS_ENABLED=false
EOF
unset PW

# spotify.env is written now but kept aside under another name. It becomes active only at C7.
railway variables --service runout --json | python3 -c '
import json, sys
v = json.load(sys.stdin)
for k in ["SPOTIFY_CLIENT_ID", "SPOTIFY_CLIENT_SECRET"]:
    print(f"{k}={v[k]}")
' > secrets/spotify.env.pending
echo "SPOTIFY_REDIRECT_URI=$ORIGIN/api/auth/spotify/callback" >> secrets/spotify.env.pending
echo "SPOTIFY_INGESTION_ENABLED=true" >> secrets/spotify.env.pending

chmod 600 runout.env secrets/*
cut -d= -f1 runout.env secrets/spotify.env.pending   # names only, to check
```

Keep `SECRET_KEY_BASE` and the three encryption values in your password manager. They are the same as
Railway's, which is what lets the restored Last.fm session keys and Spotify refresh tokens decrypt.

**Spotify dashboard [PREP]:** in the Runout app's Redirect URIs, *add*
`https://<voyager>.<tailnet>.ts.net/api/auth/spotify/callback` and keep the existing ones. Polling
doesn't use it; it lets you reconnect from Voyager if you ever need to.

### 2.4 Private HTTPS with Tailscale Serve

```sh
sudo tailscale serve --bg --https=443  http://127.0.0.1:3000   # production (staging has no web UI)
tailscale serve status
```

Never `tailscale funnel`: that publishes to the internet. Optionally restrict the device in the tailnet
policy to your own user.

### 2.5 Initialise production's empty database

```sh
rc up -d db && rc ps    # healthy; an empty "runout" database owned by the "runout" superuser of this cluster
```

The app is not started yet.

## 3. Staging, and a real Navidrome scrobble [PREP]

A fresh, empty instance tests Navidrome end to end before the cutover. It needs nothing from §2 and
touches nothing of production's. **It can't become a second Spotify poller**, for three independent
reasons: it has no archive, so no Spotify source; it has no `spotify.env`, so no Spotify credentials; and
its Spotify switch is off. It has no web UI either: its only published port is `127.0.0.1:3001`, with no
Tailscale Serve in front, and Navidrome reaches it over the internal `runout-net`.

Its own shorthand, which works before production exists:

```sh
rcs() { docker compose -f /srv/services/runout-staging/compose.yaml --env-file /srv/services/runout-staging/instance.env "$@"; }
```

**S1. Code and image, from a reviewed commit.** Built from a clone owned by `boss`, never from
`/srv/apps/runout`, which the agent can write.
```sh
SHA=<full SHA of the reviewed commit>
(umask 077 && mkdir -p /srv/services/runout-staging/secrets)
SRC=/srv/services/runout-staging/src
git clone -q https://github.com/carmensea/runout.git $SRC
git -C $SRC checkout -q --detach $SHA && git -C $SRC rev-parse HEAD     # prints $SHA
docker build -t runout:$SHA $SRC
cp $SRC/deploy/voyager/compose.yaml /srv/services/runout-staging/
```

**S2. Configuration.** Every key is new and belongs to staging alone. Nothing is printed.
```sh
cd /srv/services/runout-staging && umask 077
printf '%s\n' RUNOUT_PROJECT=runout-staging RUNOUT_DIR=/srv/services/runout-staging "RUNOUT_TAG=$SHA" \
  RUNOUT_PORT=3001 RUNOUT_ALIAS=runout-staging > instance.env
openssl rand -hex 32 | tr -d '\n' > secrets/db_password; PW=$(cat secrets/db_password)
printf '%s\n' "SECRET_KEY_BASE=$(openssl rand -hex 64)" \
  "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=$(openssl rand -hex 32)" \
  "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=$(openssl rand -hex 32)" \
  "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=$(openssl rand -hex 32)" \
  "DATABASE_URL=postgres://runout:$PW@db:5432/runout" "QUEUE_DATABASE_URL=postgres://runout:$PW@db:5432/runout_queue" \
  APP_ORIGIN=https://runout-staging.invalid NAVIDROME_INGESTION_ENABLED=true SPOTIFY_INGESTION_ENABLED=false > runout.env
unset PW
docker network inspect runout-net > /dev/null 2>&1 || docker network create --internal runout-net
rcs config --quiet && echo "compose OK"
```
`APP_ORIGIN` is a deliberately unreachable name: staging has no browser sign-in.

**S3. Start it.**
```sh
rcs up -d && rcs ps                     # db healthy, then app healthy after about a minute
rcs logs app | grep -E "Created database|Taxonomy|Listening on|Started Supervisor"
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: runout-staging:3000' http://127.0.0.1:3001/up   # 200
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: runout-staging:3000' http://127.0.0.1:3001/     # 403
```

**S4. An account and a token.**
```sh
rcs exec app bin/rails runner 'User.create!(display_name: "Staging", reporting_timezone: "UTC"); p ListeningSource.where(provider: "spotify").count'   # 0
rcs exec app bin/rails navidrome:token NAME=Voyager-staging      # prints the token once
```

**S5. Navidrome.** Read its current settings first (`docker compose config` in `/srv/services/navidrome/`),
then add to the Navidrome service and run `docker compose up -d` there:

```yaml
    environment:
      ND_LISTENBRAINZ_ENABLED: "true"
      ND_LISTENBRAINZ_BASEURL: "http://runout-staging:3000/api/listenbrainz/1/"
    networks: [ default, runout-net ]    # keep whatever network(s) it already uses
networks:
  runout-net:
    external: true
```

- `ND_ENABLEEXTERNALSERVICES` must not be `false`. It switches ListenBrainz off whatever the other
  settings say.
- Navidrome then scrobbles to Runout *instead of* listenbrainz.org. Last.fm scrobbling, if on, is
  unaffected.
- Its ListenBrainz *metadata* lookups still go to listenbrainz.org unless `listenbrainz` is removed from
  `ND_AGENTS`.

In Navidrome's UI: user menu, Personal, ListenBrainz on, paste the token. It shows user `Voyager-staging`.

**S6. The test** (docs/navidrome-plan.md §1.2 explains the codes):

1. Play a track in Navidrome past half its length, or 4 minutes. While it plays,
   `rcs exec app bin/rails navidrome:status` shows it under `now_playing`.
2. After it stops, Navidrome's log shows `Scrobbled`, and `navidrome:status` shows
   `submissions: {"processed":1}`, `plays_added: 1`, and `newest_play` in UTC.
3. Spotify untouched: `rcs exec app bin/rails runner 'p ListeningPoll.count'` prints 0.
4. **Until the cutover:** run `rcs exec app bin/rails navidrome:pause`. Navidrome keeps every play it
   can't deliver and retries, so plays from now until C8 arrive in production afterwards.

## 4. Rehearsal: restore a real backup into a throwaway instance [PREP]

Proves the restore, the keys and the timings on a copy, while Railway runs on. It handles real data,
so delete it when done.

1. **On your own machine** (where the backup private key lives), take the newest daily backup:
   ```sh
   git clone --depth 1 --branch backup/<newest stamp> git@github.com:<owner>/<backups repository>.git bk
   openssl cms -decrypt -binary -inform DER -inkey runout-backup.key -in bk/db.dump.cms -out db.dump
   openssl dgst -sha256 db.dump; grep -E 'dump_sha256|rows|server' bk/manifest.txt   # the two hashes must match
   scp db.dump boss@<voyager>.<tailnet>.ts.net:/srv/services/runout/migration/rehearsal.dump && rm db.dump
   ```
2. **On Voyager:** a rehearsal instance with production's keys but no Spotify credentials and every
   switch off. Create `/srv/services/runout-rehearsal` with `secrets/` and `postgres/` (0700, `boss`),
   then write `instance.env` from `deploy/voyager/instance.env.rehearsal.example`. For `runout.env`, copy
   production's (§2.3) and change only `APP_ORIGIN` (for example `:8444` with its own `tailscale serve`)
   and the database password. Then:
   ```sh
   rcr up -d db
   rcr exec -T db pg_restore -U runout -d runout --no-owner --no-privileges --exit-on-error < /srv/services/runout/migration/rehearsal.dump
   rcr exec -T db psql -U runout -d runout -X -A -t -q < /srv/services/runout/archive_fingerprint.sql > /srv/services/runout/migration/rehearsal.fp
   awk -F'|' '/^rows /{s+=$2} END{print s}' /srv/services/runout/migration/rehearsal.fp   # = rows= in the manifest
   rcr up -d app && rcr logs --tail 30 app
   rcr exec app bin/rails deploy:verify_credentials     # every "failed" is 0
   rcr exec app bin/rails db:migrate:status | tail -n 3  # all up, including the Navidrome migration
   ```
   Sign in on the rehearsal address with Last.fm. Overview, Time Machine, Search, Loved and Settings
   should show your archive, with Spotify shown as connected but nothing polled: `rcr exec app bin/rails
   runner 'p ListeningPoll.where("started_at > ?", 1.hour.ago).count'` prints 0. Note how long the
   restore and the first start took.
3. **Delete it** (it holds a real copy):
   ```sh
   rcr down && sudo rm -rf /srv/services/runout-rehearsal && rm /srv/services/runout/migration/rehearsal.*
   sudo tailscale serve --https=8444 off
   ```

## 5. Cutover [CUTOVER]

**Why the order.** Spotify's Recently Played keeps the last 50 plays, and Voyager's poller resumes from
the newest play in the restored archive. So no Spotify play is lost if fewer than about 50 are played
between C1 and C7. The 2026-11-04 move took 12 minutes and lost nothing; this one takes about 30. A
longer outage would show as a recorded gap, never as invented plays. Navidrome keeps undelivered plays
(§3 step 5). Railway is frozen *before* the final dump. That keeps the dump complete, and stops Railway
refreshing Spotify's token after the copy (Spotify may rotate refresh tokens). There is never a moment
with two pollers: Railway's switch goes off at C1, and Voyager's credentials only appear at C7.

Suggested timing: C1 at 09:40 UTC, so the scheduled 10:00 UTC backup is the final one.

**C0. Preconditions.** §2 and §3 done and the §4 rehearsal passed. D1–D5 decided. Railway's latest
backup and the watchdog are green. You have the backup private key at hand.

**C1. Freeze Railway's writers.** One redeploy, about 2 minutes. Include
`LISTENBRAINZ_INGESTION_ENABLED=false` and `METADATA_ENRICHMENT_ENABLED=false` only if §2.1 showed them
on.
```sh
railway variable set --service runout SPOTIFY_INGESTION_ENABLED=false LISTENBRAINZ_INGESTION_ENABLED=false
# Wait 10 minutes; both lines must be the same time (no poll since):
railway ssh --service runout -- bin/rails runner 'puts ListeningPoll.maximum(:started_at)'
```
From here on, don't use Railway's UI: a sign-in, memory or review there would not be in the dump.

**C2. Final backup.** Use the 10:00 UTC run, or start the backup service's cron run now from the
Railway dashboard. Wait for the new `backup/<stamp>` branch (stamp after C1) in the backups repository.

**C3. Fetch, decrypt and copy.** On your own machine, as in §4 step 1, with the new stamp. Copy it to
`/srv/services/runout/migration/final.dump`, then check `sha256sum` on Voyager matches `dump_sha256`.

**C4. Restore into production.**
```sh
rc exec -T db pg_restore -U runout -d runout --no-owner --no-privileges --exit-on-error < /srv/services/runout/migration/final.dump
```

**C5. Validate before anything starts.** The same read-only fingerprint on both sides must be identical.
```sh
cd /srv/services/runout/migration
railway ssh --service Postgres -- sh -c 'psql -X -A -t -q -d runout' < ../archive_fingerprint.sql > railway.fp
rc exec -T db psql -U runout -d runout -X -A -t -q < ../archive_fingerprint.sql > voyager.fp
diff railway.fp voyager.fp && echo IDENTICAL
awk -F'|' '/^rows /{s+=$2} END{print s}' voyager.fp   # equals rows= in the backup's manifest
rc exec db pg_amcheck -U runout -d runout --heapallindexed && echo "amcheck clean"
```
It compares every table's row count, every play by source (count, first and last time, a hash over
each play's identity), name variants, observations, the catalogue, users, identities, passkeys per
account, sources and their states, loved songs, memories (hashed), reviews and import runs. Any
difference means stop: [ROLLBACK] R1.

**C6. Start Voyager with every ingestion switch off.**
```sh
rc up -d app && rc logs --tail 40 app       # deploy:release applies pending migrations (forward only) and creates runout_queue
rc exec app bin/rails db:migrate:status | tail -n 3
rc exec app bin/rails deploy:verify_credentials      # identities and listening_sources: "failed":0
curl -fsS http://127.0.0.1:3000/up
```
Sign in at `https://<voyager>.<tailnet>.ts.net` with Last.fm. Overview, Time Machine, Search, Loved and
Settings show the archive, and Settings shows Spotify connected.

**C7. Move Spotify polling to Voyager.**
```sh
railway variables --service runout --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("SPOTIFY_INGESTION_ENABLED"))'   # false
mv /srv/services/runout/secrets/spotify.env.pending /srv/services/runout/spotify.env
rc up -d app
# Within 5 minutes:
rc exec app bin/rails runner 'p ListeningPoll.order(:started_at).last(2).map { |p| [p.started_at, p.outcome, p.recorded] }; p ListeningGap.where("detected_at > ?", 1.hour.ago).count'
rc exec -T db psql -U runout -d runout -X -A -t -c "select count(*) from (select listening_source_id, source_event_id from listening_observations group by 1,2 having count(*)>1) x" \
  -c "select count(*) from (select user_id, played_at, seq from scrobbles group by 1,2,3 having count(*)>1) x"   # 0 and 0
```
Expect the latest poll `ok`, with plays since C1 recorded and 0 new gaps (a gap means more than 50 plays
since C1; it is recorded, not invented). Then record the change in `CLAUDE.md` (the Spotify approval
moves from Railway to Voyager).

If your answer to D1 includes passkeys, set `RUNOUT_PASSKEYS_ENABLED=true` in `runout.env` now, run
`rc up -d app`, and enrol a passkey for the new hostname.

**C8. Move Navidrome to production.**
```sh
sed -i 's/^NAVIDROME_INGESTION_ENABLED=false/NAVIDROME_INGESTION_ENABLED=true/' /srv/services/runout/runout.env && rc up -d app
rc exec app bin/rails navidrome:token NAME=Voyager      # prints the production token once
```
In Navidrome's compose file, set `ND_LISTENBRAINZ_BASEURL: "http://runout:3000/api/listenbrainz/1/"` and
run `docker compose up -d`. In Navidrome's UI, Personal, ListenBrainz: paste the new token. Navidrome's
buffered plays from §3 step 5 arrive within 4 minutes, and `rc exec app bin/rails navidrome:status` shows
them. Then stop staging: `rcs down`.

**C9. Backups from Voyager**, §6. Run the first one by hand and see it arrive before ending the window.

**C10. Observation, 7 days.** Railway stays up with its switches off, as the fallback. Daily: the backup
branch arrives, Settings shows recent Spotify polls `ok`, and `navidrome:status` shows no failures.
Decommissioning Railway, its domain, or the `railway` and `runout` databases there are separate decisions
after that.

## 6. Encrypted backups and restore testing on Voyager

The job is unchanged (`deploy/backup/backup.sh`). It uses a read-only role and a dump at one snapshot,
proves the restore in a disposable server with schema, count and `pg_amcheck` checks, encrypts to your
certificate, pushes only ciphertext, then applies retention (30 daily, 12 monthly). It refuses to keep
anything that failed a step.

```sh
# Once, [CUTOVER] C9 (or [PREP] against staging to try it out):
cd /srv/services/runout && umask 077
openssl rand -hex 24 | tr -d '\n' > secrets/backup_db_password
rc exec -T db psql -U runout -d runout -v pw="$(cat secrets/backup_db_password)" <<'SQL'
CREATE ROLE runout_backup LOGIN PASSWORD :'pw' IN ROLE pg_read_all_data;
SQL
railway variables --service backup --json | python3 -c '
import json, sys
v = json.load(sys.stdin)
open("secrets/backup.crt", "w").write(v["BACKUP_PUBLIC_CERT"].strip() + "\n")
open("secrets/backup_deploy_key", "w").write(v["BACKUP_DEPLOY_KEY"].strip() + "\n")
print("BACKUP_REPO=" + v["BACKUP_REPO"])
if v.get("BACKUP_CHECK_SQL"): print("BACKUP_CHECK_SQL=" + v["BACKUP_CHECK_SQL"])
' > backup.env
echo "BACKUP_DATABASE_URL=postgres://runout_backup:$(cat secrets/backup_db_password)@db:5432/runout" >> backup.env
chmod 600 backup.env secrets/*
./run-backup.sh          # logs step names and counts; ends with the branch it pushed

sudo cp /srv/services/runout/src/deploy/voyager/runout-backup.service /srv/services/runout/src/deploy/voyager/runout-backup.timer /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now runout-backup.timer && systemctl list-timers runout-backup.timer
```

- **Watchdog.** The backups repository's watchdog keeps checking that the newest backup is under 26
  hours old, whichever machine made it. Test it with `gh workflow run watchdog.yml -R <owner>/<backups
  repository> -f max_age_hours=0`.
- **Railway's job (D4).** After Voyager's first backup is verified, pause Railway's backup cron from the
  dashboard. Its database is frozen, so it has nothing new, and its last run (the cutover snapshot) is
  kept by the monthly retention.
- **Restore drill** (every 3 months): §4 with the newest backup, which exercises the whole path and the
  keys. Then delete the rehearsal instance.
- **Local copy, optional.** Copy `/srv/services/runout/postgres` nowhere: copy backups instead. The
  repository is already off-site.

## 7. Rollback to Railway [ROLLBACK]

Railway's code, database, variables and domain are untouched throughout. Only its switches change at
C1, so going back means turning them on again.

**R1. Before C7** (Voyager never polled Spotify):
```sh
rc stop app                                                                   # if it was started
railway variable set --service runout SPOTIFY_INGESTION_ENABLED=true          # plus LISTENBRAINZ_INGESTION_ENABLED=true if it was on
railway ssh --service runout -- bin/rails runner 'p ListeningPoll.order(:started_at).last&.slice(:started_at, :outcome)'   # a new poll "ok" within 5 min
```
Railway catches up from Spotify's last 50 plays. Nothing to merge. Navidrome keeps buffering (staging is
paused), so leave it, or switch its ListenBrainz scrobbling off.

**R2. After C7:**
1. Stop Voyager's poller first: run `rm /srv/services/runout/spotify.env && rc up -d app`. Confirm no new
   `listening_polls` there for 10 minutes.
2. Turn Railway's on, as in R1. Railway's poller re-reads Spotify's last 50 plays and records any that
   Voyager took since C1. If more than about 50 were played on Voyager's watch, carry the rest over with
   the existing tools: `archive:export_spotify` on Voyager, then `archive:merge_spotify` per
   docs/railway-deployment.md §6. That needs your approval.
3. Navidrome: run `rc exec app bin/rails navidrome:pause`. Navidrome buffers new plays, since Railway
   can't receive them (it isn't on the private network). Navidrome plays already on Voyager stay in
   Voyager's database. Keep it: a later retry must carry those plays forward, not restore over them.
   There is no tool for moving Navidrome plays yet, which is a reason to keep C10's observation period
   short of real problems before rolling back.
4. Sign in on `https://runout.idlewinny.com` as before. Passkeys there still work.

A rollback writes nothing to Railway's database except what its own poller adds, so the C5 fingerprint of
Railway stays valid until Railway polls again.

## 8. Security boundaries

- **Production is `boss`'s alone.** Compose files, `runout.env`, `spotify.env`, `backup.env`,
  `secrets/`, the database cluster and the migration dumps live under `/srv/services/runout*`, mode 0700,
  owned by `boss` (the database files by the container's `postgres` user). The `agent` user isn't in the
  `docker` group and can't read any of it. Check after §2.2:
  ```sh
  sudo -u agent ls /srv/services/runout 2>&1 | grep -q "Permission denied" && echo "agent: no access"
  id agent | grep -qw docker && echo "WARNING: agent can use Docker" || echo "agent: no Docker"
  ```
- **Images come from GitHub at a reviewed SHA**, never from `/srv/apps/runout`, which the agent can
  write. Compose and backup files are fetched the same way.
- **Secrets travel straight from Railway into 0600 files.** No command above prints a secret value, and
  the backup private key never leaves your own machine. Delete plaintext dumps from `migration/` after
  C10: `rm /srv/services/runout/migration/*.dump`.
- **Nothing is public.** PostgreSQL has no published port. The app listens on `127.0.0.1` behind
  Tailscale Serve (tailnet only). Navidrome reaches it over the internal `runout-net`, where only the
  health check and the two token-authenticated ListenBrainz paths answer an internal hostname
  (`Runout::Origins.host_check_exempt?`).
- **The agent's development databases** are its own (a private socket in its home directory) and hold
  synthetic data only.
