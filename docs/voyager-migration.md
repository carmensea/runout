# Moving Runout production from Railway to Voyager

State on 2026-12-05: **plan and scripts only. Nothing here has run.** Railway serves production at
`https://runout.idlewinny.com` (docs/railway-deployment.md). This document moves production to Voyager,
the owner's server that also runs Navidrome. It keeps the whole archive of **every account** (the owner's
and at least one other active user's: their history, Spotify connection and public access), keeps
Spotify ingestion going with exactly one poller at any moment, and keeps Railway intact as the fallback
until Voyager is verified.

**Who runs what.** Every command here is run by `boss`, or on the owner's own machine where it says so.
The development agent (`agent`) runs none of them and has no access to production databases, secrets,
backups or Docker (§8). The scripts in `deploy/voyager/` (§9) do the steps with their checks built in.

## 0. Approval gates

The owner approves three gates, not each step. Inside a gate the scripts run on their own and stop
themselves at the first failed check.

| Gate | What it authorises | What it does not |
|---|---|---|
| **A. Migration** | Staging (§3), including pointing Navidrome at staging and then at production; the rehearsal with a real backup (§4); step **A0**, updating Railway to the reviewed commit after a fresh backup and then disconnecting its auto-deploy (§5); the cutover C1–C9 (§5), including freezing Railway's writers, restoring the final dump on Voyager, moving Spotify polling (every account's) and Navidrome to Voyager, and Voyager's backups (§6); step **P**, serving `runout.idlewinny.com` publicly from Voyager through the tunnel (§2.5), if the owner sets `PUBLIC=1`; and the rollback R1/R2 (§7), including carrying every event Voyager recorded into Railway's database and switching the domain back. | Last.fm history import or sync; enrichment; ListenBrainz ingestion; catalogue decisions; deleting anything on Railway. |
| **B. Last.fm historical import** | The owner-only "Sync from Last.fm" (in the release commit, switched off) on Voyager, for the owner's own Last.fm account, with `LASTFM_HISTORY_STORAGE_ENABLED` on only as that feature needs; and, if R2 ever runs afterwards, carrying those plays to Railway. Prerequisites in §10.1; **not** tied to the 7-day observation. | Another account's Last.fm history; writes to Last.fm; recurring sync beyond what the feature's approval says. |
| **C. Railway retirement** | After 7 days of observation (C10) with no rollback: pausing and then deleting Railway's services, its `railway` and `runout` databases and `ROLLBACK_*` keys, and its custom domain. | Anything on Voyager. |

Automatic stops stay in force inside every gate: a failed verification stops the script and says why
(§9). Before C7 a stop also restores Railway's previous switches automatically, but only once Voyager's
app is confirmed stopped without Spotify credentials and its database shows nothing recorded since the
freeze; from C7 on it changes nothing and prints the rollback command.

**Labels.** [PREP] changes nothing on Railway and nothing anyone uses, and can be repeated or abandoned.
[CUTOVER] changes production (Gate A, in the order of §5). [ROLLBACK] returns production to Railway (§7).

Shorthands, for looking around by hand (the scripts define their own, `deploy/voyager/lib.sh`):

```sh
rc()  { docker compose -f /srv/services/runout/compose.yaml --env-file /srv/services/runout/instance.env "$@"; }           # production
rcs() { docker compose -f /srv/services/runout-staging/compose.yaml --env-file /srv/services/runout-staging/instance.env "$@"; }   # staging
rcr() { docker compose -f /srv/services/runout/compose.yaml --env-file /srv/services/runout-rehearsal/instance.env "$@"; } # rehearsal
```

Once `/srv/services/runout/public-tunnel.yml` exists (§2.5), add `-f /srv/services/runout/public-tunnel.yml`
to `rc`, as the scripts do, so a restart keeps the app on the tunnel's network.

Railway commands run on Voyager as `boss`, where the Railway CLI is logged in and linked to the Runout
project (`railway link`).

## 1. Audit: what Railway runs today

From the repository (`Dockerfile`, `config/`, docs/railway-deployment.md). §2.1 confirms the live values
read-only.

| Part | Today on Railway | On Voyager |
|---|---|---|
| App | One container from the root `Dockerfile`: Puma, the built frontend, Solid Queue as threads in Puma (`SOLID_QUEUE_IN_PUMA=async`). Start runs `deploy:release` (`db:prepare`, refusing a database with tables but no migration records). Auto-deploys from `main`. | The same image, built from the reviewed commit, run by Docker Compose (`deploy/voyager/compose.yaml`). **Railway must run that same commit before C1** (it carries the rollback tool, §7); `cutover.sh` checks `RAILWAY_GIT_COMMIT_SHA`. |
| Database | Railway PostgreSQL **18** with three databases: `runout` (live archive), `railway` (pre-merge fallback, kept untouched), `runout_queue` (Solid Queue). About 120 MB; an encrypted backup is about 11 MB. | `postgres:18`, its own container and internal network, data in `/srv/services/runout/postgres`. Only `runout` moves. `runout_queue` is created empty, and `railway` stays on Railway. |
| Accounts | The owner, and at least one other active user, each with their own sign-in, history, sources and settings. | All of them, unchanged: a `pg_dump` restore keeps every row and every UUID. C5 compares each user's counts (§5). |
| Recurring jobs (`config/recurring.yml`) | `spotify_poll` every 5 min (active, every connected account); `listenbrainz_poll` and `inferred_artwork` (only with the ListenBrainz switch); `metadata_enrichment` (only with its switch); `import_watchdog`, `history_sync`, `history_count_check` (do nothing while Last.fm storage is off); `clear_solid_queue_finished_jobs`. | The same list, plus `navidrome_sweep`, registered by the app on boot. Nothing to copy: queued jobs are transient. |
| Switches | `SPOTIFY_INGESTION_ENABLED=true` (approved 2026-11-03); `RUNOUT_PASSKEYS_ENABLED=true`; `LISTENBRAINZ_INGESTION_ENABLED` (read it in §2.1); Last.fm storage and enrichment off. | Each turned on at its step (§5). `cutover.sh freeze` records Railway's values so a stop or R1 restores them exactly. |
| Secrets | `SECRET_KEY_BASE`, three `ACTIVE_RECORD_ENCRYPTION_*`, `ROLLBACK_ACTIVE_RECORD_ENCRYPTION_*` (old keys for the `railway` database), Last.fm and Spotify app credentials. | Copied directly into `boss`-only files (§2.3). The `ROLLBACK_*` keys stay on Railway. |
| Hostnames | `APP_ORIGIN=https://runout.idlewinny.com`, `APP_ORIGINS=https://runout-production.up.railway.app`, `SPOTIFY_REDIRECT_URI` on the domain. **Passkeys are bound to `runout.idlewinny.com`.** DNS: a `runout` CNAME to Railway's target, at Namecheap. | Until step P, the private Tailscale address only. At P, `runout.idlewinny.com` through a Cloudflare Tunnel (§2.5, D1), with the Tailscale address kept as the owner's private second origin. Passkeys, cookies and both OAuth callbacks then work as before. |
| Backups | A Railway cron service (`deploy/backup/`), daily at 10:00 UTC. Read-only role, dump at one snapshot, restore check, then encrypted to the owner's certificate and pushed to a private GitHub repository. A watchdog workflow there alerts if the newest backup is over 26 hours old. | The same image, run by a systemd timer at 10:00 UTC into the same repository, so the watchdog keeps working (§6). |

**What the archive contains, all of which moves.** Every table of `runout`, for every user: users,
identities (Last.fm, with encrypted session keys), sessions, passkeys and recovery codes, Last.fm
connections, import runs, windows, fetches and staging rows, scrobbles (Last.fm, Spotify, ListenBrainz),
observations, polls, gaps, listening sources (encrypted Spotify refresh tokens, one per connected
account), name variants, the catalogue, genres and MusicBrainz metadata, loved songs, memories, reviews
and decisions. `pg_dump` takes it whole. The restore is compared table by table and user by user (§5, C5).

**PostgreSQL compatibility.** Same major version (18) on both sides, and a logical dump and restore, so
there is no on-disk format question. Indexes are rebuilt on restore, which also rules out a collation
library difference between Railway's image and Voyager's. Both extensions, `btree_gist` and `pg_trgm`,
ship in `postgres:18`. Check constraints are written in the `::text IN (...)` form that survives a
restore (docs/railway-deployment.md §7; CI's `schema_restore_check.sh` enforces it). Two things to
confirm in §2.1: the database's locale (`datcollate`, normally `en_US.utf8` on both), and that
Voyager's `postgres:18` minor version is the same as Railway's or newer.

**What changes for users.**

- **With step P (recommended):** nothing visible. The address stays `https://runout.idlewinny.com`;
  existing session cookies keep working (the session rows move and cookies are per host); passkeys keep
  working (same relying-party ID); Last.fm and Spotify callbacks are unchanged.
- **Without P:** the service is reachable only on the tailnet. The owner signs in again on the Tailscale
  address (Last.fm; passkeys don't follow a new hostname), and other users can't reach it at all unless
  the device is shared with them in Tailscale.
- **Spotify polling needs no change, for any account.** Each account's stored refresh token is used with
  the same client credentials, and token refresh sends no redirect URI, so the other user's connection
  keeps working too. If the Spotify app is in development mode, its user allowlist belongs to the app
  (client ID) in Spotify's dashboard and is unchanged.
- **The cutover window is a maintenance window for everyone.** From C1 until P (or the end of §5), don't
  use Railway's UI and tell the other users: a write there after the final dump would not be in it. C5
  catches writes before it, and step P lists any after it (§5).

### Decisions needed before §5

| | Decision | Recommendation |
|---|---|---|
| D1 | Hostname on Voyager | **Keep `runout.idlewinny.com`, served from Voyager through a Cloudflare Tunnel at step P** (§2.5), with the Tailscale address as the owner's private admin path. Passkeys, cookies and callbacks stay valid, and the other user needs nothing. Needs idlewinny.com's DNS moved to Cloudflare beforehand ([PREP], §2.5). Fallback if not: tailnet only (`PUBLIC=0`), as before. |
| D2 | Other accounts | They move with everything else and keep their public access with P. Count them in §2.1 and tell them the maintenance window. Without P they lose access (share the device in Tailscale, or tell them it has moved). |
| D3 | Backup destination | The existing private backups repository and watchdog (§6). |
| D4 | Railway's backup job after cutover | Pause it once Voyager's first backup is verified. Two producers in one repository halve how many days retention keeps. |
| D5 | Cutover window | A quiet hour, ending at the 10:00 UTC backup (§5). |
| D6 | Navidrome's account | The Runout user Navidrome scrobbles to (`NAVIDROME_USER` in `cutover.conf`), normally the owner. |

## 2. Preparation [PREP]

### 2.1 Read-only inventory of Railway

Counts and settings only, no content.

```sh
# Variable names, never values.
railway variables --service runout --json | python3 -c 'import json,sys; print("\n".join(sorted(json.load(sys.stdin))))'
railway variables --service backup --json | python3 -c 'import json,sys; print("\n".join(sorted(json.load(sys.stdin))))'
# Switch values (booleans, not secrets).
railway variables --service runout --json | python3 -c 'import json,sys; v=json.load(sys.stdin); print({k: v.get(k) for k in ["SPOTIFY_INGESTION_ENABLED","LISTENBRAINZ_INGESTION_ENABLED","METADATA_ENRICHMENT_ENABLED","RUNOUT_PASSKEYS_ENABLED"]})'
# Server version, databases, locale, sizes, extensions.
railway ssh --service Postgres -- sh -c 'psql -X -A -t -d runout -c "select version()" -c "select datname, datcollate, datctype, pg_size_pretty(pg_database_size(datname)) from pg_database where not datistemplate order by 1" -c "select extname, extversion from pg_extension order by 1"'
# Accounts, sign-in methods and sources, per user (counts).
railway ssh --service runout -- bin/rails runner 'puts({ users: User.count, with_lastfm: Identity.where(provider: "lastfm").distinct.count(:user_id), passkeys: WebauthnCredential.group(:user_id).count.size, sources: ListeningSource.group(:user_id, :provider, :state).count.transform_keys { _1.join("/") }, plays: Scrobble.group(:user_id, :source).count.transform_keys { _1.join("/") } }.to_json)'
# The deployed commit (must become the reviewed SHA before C1).
railway ssh --service runout -- printenv RAILWAY_GIT_COMMIT_SHA
# The domain's DNS record today, for the rollback (§7): type, target, TTL.
dig +noall +answer runout.idlewinny.com CNAME
```

Record the answers next to D1–D6, including Railway's CNAME target. If `railway ssh … psql` asks for a
password, prefix the command inside `sh -c` with `PGPASSWORD="$PGPASSWORD"`.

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
cp $SRC/deploy/voyager/{compose.yaml,archive_fingerprint.sql,run-backup.sh} /srv/services/runout/
chmod 700 /srv/services/runout/run-backup.sh
docker pull postgres:18 && docker run --rm postgres:18 postgres --version   # same as Railway's minor, or newer
printf '%s\n' "SHA=$SHA" "NAVIDROME_USER=<D6>" "PUBLIC=<0 or 1, D1>" "PUBLIC_HOST=runout.idlewinny.com" > /srv/services/runout/cutover.conf
```

The scripts run from the clone: `/srv/services/runout/src/deploy/voyager/<script>`.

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
    if k in v: print(f"{k}={v[k]}")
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
CATALOGUE_DECISIONS_ENABLED=false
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

chmod 600 runout.env cutover.conf secrets/*
cut -d= -f1 runout.env secrets/spotify.env.pending   # names only, to check
```

Keep `SECRET_KEY_BASE` and the three encryption values in your password manager. They are the same as
Railway's, which is what lets every account's restored Last.fm session keys and Spotify refresh tokens
decrypt. `APP_ORIGIN` is the Tailscale address until step P, which makes the domain canonical, keeps the
Tailscale address in `APP_ORIGINS`, restores Railway's passkey switch and moves the Spotify redirect URI
to the domain.

**Spotify dashboard [PREP]:** in the Runout app's Redirect URIs, *add*
`https://<voyager>.<tailnet>.ts.net/api/auth/spotify/callback` and keep the existing ones (the domain's
stays). Polling doesn't use it; it lets the owner reconnect over the private address if ever needed.

### 2.4 Private HTTPS with Tailscale Serve (the owner's admin path)

```sh
sudo tailscale serve --bg --https=443  http://127.0.0.1:3000   # production (staging has no web UI)
tailscale serve status
```

Never `tailscale funnel` (§2.5 b). Restrict the device in the tailnet policy to your own user. This stays
after step P as the owner's private way in, independent of Cloudflare.

### 2.5 Public access: serving only Runout on runout.idlewinny.com [PREP, then step P]

Goal: `https://runout.idlewinny.com` keeps working for every user, served from Voyager, while nothing else
on Voyager (other services, admin interfaces, SSH, Docker, Navidrome, the database) becomes reachable from
the internet. Nothing in the repository enables it: `deploy/voyager/public-tunnel.example.yml` and
`cloudflared.example.yml` are disabled examples, and step P needs the owner's approval within Gate A.

**Options compared**

| | (a) Cloudflare Tunnel | (b) Tailscale Funnel | (c) VPS reverse proxy over the tailnet |
|---|---|---|---|
| Keeps `runout.idlewinny.com` | Yes (proxied CNAME to the tunnel) | **No**: Funnel serves only `<machine>.<tailnet>.ts.net`; custom domains aren't supported | Yes (A record to the VPS) |
| Inbound ports on Voyager | None: `cloudflared` dials out | None, but the node itself is the public endpoint | None on Voyager; the VPS has 80/443 open |
| What can be reached | Exactly the ingress rules: one hostname, one service; everything else 404 | Whatever `tailscale serve` maps on that node and port (443, 8443 or 10000) | Whatever the proxy config forwards |
| Isolation | `cloudflared` in its own container, on its own network with the app only | Runs in the host's `tailscaled`, beside the admin path | Separate machine; Voyager reachable from it only through tailnet ACLs |
| Path filtering | Ingress rule by path regex (`http_status:404`) | Only by mounting another handler on the path | Proxy rule (Caddy `respond 404`) |
| TLS | Terminated at Cloudflare (it sees plaintext) | Terminated on Voyager | Terminated on the VPS |
| Passkeys, cookies, callbacks | Unchanged | All break (new hostname) | Unchanged |
| Cost and upkeep | Free plan; idlewinny.com's DNS must move from Namecheap BasicDNS to Cloudflare (a tunnel CNAME works only in a Cloudflare zone) | Free; bandwidth limits apply | A VPS to pay for, patch and monitor; its TLS key and traffic live there |
| Rollback to Railway | Edit one record in Cloudflare; proxied records answer with a 300 s TTL | n/a | DNS back at Namecheap (TTL), or point the proxy's upstream at Railway |

**Recommendation: (a), the Cloudflare Tunnel.** It keeps the domain, opens no port, and confines what is
public to one reviewed file. (b) can't keep the domain, which is the point. (c) works without moving DNS
but adds a machine to secure. The cost of (a) is the DNS move, which is done well ahead, with no change in
behaviour:

1. **[PREP, days ahead] Move idlewinny.com's DNS to Cloudflare** (free plan). Import the zone and check the
   apex and `www` (Vercel) and the `runout` CNAME to Railway's target appear exactly as at Namecheap, with
   `runout` set to **DNS only** (grey cloud, TTL 60 s) so Railway keeps its own certificate. Then change
   the nameservers at Namecheap. The `.com` delegation can take up to 48 hours; nothing changes for users,
   since every record points where it did. `dig NS idlewinny.com` shows Cloudflare's when it's done.
2. **[PREP] Create the tunnel** on your own machine: `cloudflared tunnel login`, `cloudflared tunnel create
   runout` (prints its UUID, writes the credentials JSON). Copy the JSON to
   `/srv/services/runout/secrets/cloudflared.json` (boss, 0600). Don't create the DNS route yet.
3. **[PREP] Put the files in place** (inactive until P): copy `public-tunnel.example.yml` to
   `/srv/services/runout/public-tunnel.yml` (pin `cloudflare/cloudflared` to a release) and
   `cloudflared.example.yml` to `/srv/services/runout/cloudflared.yml` (the UUID; boss, 0600), and set
   `TUNNEL_UID`/`TUNNEL_GID` in `instance.env` to boss's IDs (`id -u`, `id -g`): `cloudflared` runs as boss,
   so it can read those two 0600 files (its image's default user, 65532, could not), still without
   capabilities, on a read-only root, with nothing else mounted. `rc config --quiet` checks them. The tunnel
   service has a Compose profile, so nothing starts it except step P.
4. **[CUTOVER] Step P**, after C9 when `PUBLIC=1` (or `cutover.sh public`). It first asks for the branch
   of C9's backup as `fetch-backup.sh check` reported it on your machine, and refuses unless it is the one
   C9 pushed: nothing is public before Voyager's backups are proven. It checks that `public-tunnel.yml`,
   `cloudflared.yml` and `secrets/cloudflared.json` are boss's, mode 600, then the ingress rules with
   `cloudflared tunnel ingress rule` (every ListenBrainz path prefix, repeated slashes included, and another
   hostname map to cloudflared's `http_status:404`; the app's paths to the app). It makes the domain
   canonical in `runout.env` (Tailscale address kept in `APP_ORIGINS`), restores Railway's passkey switch,
   and sets `RUNOUT_INSTANCE_TAG` to a fresh random value: the app then sends it back on every response as
   `X-Runout-Instance` (Runout::InstanceTag, config/application.rb; unset everywhere else, Railway
   included), which proves an answer came from Voyager's app. It starts the app and the tunnel, records
   `dns_switch_pending` (from then on a rollback always checks the domain is back on Railway), and asks you
   to change the `runout` record in Cloudflare to the tunnel (`<UUID>.cfargotunnel.com`, proxied) and type
   `switched`. It waits until the domain's `/up` carries this run's tag, then checks through the tunnel:
   `/up` is 200; every ListenBrainz probe (GET and POST, as in the ingress check) is 404; a request with
   another `Host` never reaches Voyager (no tag, not 200: Cloudflare's edge decides that answer, and
   cloudflared's own 404 for it was proven by the ingress check); and the app itself answers 403 to another
   `Host`. Finally it compares Railway's fingerprint with C5's and lists anything written on Railway since
   the dump.

**Path filtering.** Navidrome reaches the ListenBrainz-compatible API over the internal `runout-net` under
the name `runout`. `Runout::Origins.host_check_exempt?` (config/application.rb) lets exactly
`/up`, `/api/listenbrainz/1/validate-token` and `/api/listenbrainz/1/submit-listens` through host
authorization under any `Host`, which the internal name needs. Publicly the API must not be reachable, so
it is blocked twice: at the tunnel (`^/api/listenbrainz(/|$)` answers 404 before reaching the app) and in
the app (`ListenbrainzApiController#refuse_browser_hosts`, production only: a request under any
`APP_ORIGIN`/`APP_ORIGINS` host, the public domain included, answers 404 before the token is read).
Navidrome never uses those hosts, so it is unaffected. `/up` stays public; it says only "up".
The ingress is not a path allowlist: the SPA's client-side routes (any path) and `/api` both need the app,
so an allowlist would be the whole hostname less the ListenBrainz API, which is what the rules are. What is
public behind them is decided by Rails exactly as on Railway, where the same app is public today
(per-controller authentication, same-origin checks, host authorization, rate limits).

**Origins, cookies and DNS.** After P: `APP_ORIGIN=https://runout.idlewinny.com` (canonical: Last.fm
callback, Spotify redirect, host authorization, passkey relying party) and
`APP_ORIGINS=https://<voyager>.<tailnet>.ts.net` (the owner's private path; it has its own session, and a
Last.fm sign-in started there moves to the domain, as Railway's second address does today). Railway's own
address isn't listed on Voyager. `cloudflared` keeps the original `Host` header, which host authorization
accepts. Cookies are `__Host-`, `Secure`, per host: Cloudflare terminates TLS and forwards plain HTTP
inside the tunnel's network, while the app runs with `assume_ssl` and `force_ssl`, so cookies stay secure
and HSTS is sent. Existing browser sessions carry over, since the session rows move with the dump. DNS: one
record changes at P (`runout` → the tunnel, proxied); the apex and `www` are untouched.

**Passkeys** stay valid: the relying-party ID is the host of `APP_ORIGIN`
(config/initializers/webauthn.rb), which is the same domain again. D1's "enrol a new passkey" problem
disappears. Before P they don't work on the Tailscale address; sign in there with Last.fm.

**Spotify and Last.fm callbacks** stay on the domain: nothing changes at Spotify or Last.fm.
`SPOTIFY_REDIRECT_URI` is set back to the domain at P.

**Rate limits and host authorization.** Sign-in endpoints use Rails `rate_limit`, keyed by
`request.remote_ip`, in a per-process memory store. Behind the tunnel, requests come from the
`cloudflared` container's private address, which Rails trusts as a proxy, so `remote_ip` is taken from
`X-Forwarded-For`, where Cloudflare puts the client's address last; a client can't forge that position.
Check after P: two sign-in attempts from different networks are counted separately (the `rate_limited`
answer comes per client). Cloudflare's free plan adds one rate-limiting rule if wanted (for example on
`/api/auth/*`). Host authorization is unchanged: only the configured hosts, plus the three exempt paths;
the tunnel's catch-all answers 404 for any other hostname routed to it.

**Rollback with a moved domain.** From P on, the domain points at Voyager, so R2 includes switching it back
(§7): in Cloudflare, the `runout` record back to Railway's CNAME target (recorded in §2.1), **DNS only**.
Cloudflare's servers answer the new record within seconds; resolvers that cached the proxied record keep
it for up to its TTL (300 s), so allow 5 to 10 minutes, rarely longer. Railway kept the custom domain and
its certificate throughout, so it answers as soon as traffic arrives. `rollback.sh` waits until the domain
answers without Cloudflare's `cf-ray` header.

### 2.6 Initialise production's empty database

```sh
rc up -d db && rc ps    # healthy; an empty "runout" database owned by the "runout" superuser of this cluster
```

The app is not started yet.

## 3. Staging, and a real Navidrome scrobble [PREP]

**Script: `staging.sh <SHA>`** does S1 to S6 in one invocation, with a pass/fail summary, and writes
`result=PASS` to `/srv/services/runout-staging/state` (`cutover.sh freeze` requires it). S5 is yours:
the script prints what to set in Navidrome and waits up to 30 minutes for your test play. The steps it
performs:

A fresh, empty instance tests Navidrome end to end before the cutover. It touches nothing of
production's. **It can't become a second Spotify poller**: it has no archive, so no Spotify source; it has
no `spotify.env`, so no Spotify credentials; and its Spotify switch is off (all three checked). It has no
web UI: its only published port is `127.0.0.1:3001`, with no Tailscale Serve in front, and Navidrome
reaches it over the internal `runout-net`.

- **S1. Code and image**, from a clone of GitHub at the reviewed SHA owned by `boss`, never from `/srv/apps/runout`.
- **S2. Configuration.** New keys, staging's alone, written to 0600 files, never printed.
  `APP_ORIGIN=https://runout-staging.invalid`: staging has no browser sign-in.
- **S3. Start it.** `/up` answers 200 and `/` answers 403 under the internal name.
- **S4. An account and a token.** The token goes to `secrets/navidrome_token`, never to the terminal.
- **S5. Navidrome (you).** Read its settings first (`docker compose config` in `/srv/services/navidrome/`),
  then add:
  ```yaml
      environment:
        ND_LISTENBRAINZ_ENABLED: "true"
        ND_LISTENBRAINZ_BASEURL: "http://runout-staging:3000/api/listenbrainz/1/"
      networks: [ default, runout-net ]    # keep whatever network(s) it already uses
  networks:
    runout-net:
      external: true
  ```
  `ND_ENABLEEXTERNALSERVICES` must not be `false`. Navidrome then scrobbles to Runout *instead of*
  listenbrainz.org; Last.fm scrobbling, if on, is unaffected; its ListenBrainz metadata lookups still go
  to listenbrainz.org unless `listenbrainz` is removed from `ND_AGENTS`. In its UI: Personal,
  ListenBrainz on, paste the token (`cat /srv/services/runout-staging/secrets/navidrome_token`).
- **S6. The test.** Play a track past Navidrome's threshold (docs/navidrome-plan.md §1.7), then stop. The
  script checks: a processed submission, one Navidrome play, no failed or rejected submission, no
  Spotify poll. It then pauses staging: Navidrome keeps every play it can't deliver and retries, so plays
  from now until C8 arrive in production.

## 4. Rehearsal: restore a real backup into a throwaway instance [PREP]

Proves the restore, the keys and the timings on a copy, while Railway runs on. It handles real data of
every account, so it is deleted when done. Two invocations plus cleanup:

1. **On your own machine** (the backup private key stays there):
   `deploy/voyager/fetch-backup.sh rehearsal --repo <backups repository> --key runout-backup.key --voyager boss@<voyager>.<tailnet>.ts.net`
   takes the newest backup, checks the ciphertext's and the dump's hashes against the manifest, copies
   `rehearsal.dump` and `rehearsal.manifest` to `/srv/services/runout/migration/`, checks the hash there,
   and deletes the local plaintext.
2. **On Voyager: `rehearsal.sh`.** Builds `/srv/services/runout-rehearsal` with production's keys (§2.3),
   its own database password, every switch off and no `spotify.env`; restores; checks the row total
   against the manifest, the per-user fingerprint lines and `pg_amcheck`; starts the app; checks
   migrations, that every stored credential decrypts (all users), and that nothing polls for 6 minutes.
   Records timings and `result=PASS|FAIL` in `migration/rehearsal.result` (`cutover.sh freeze` requires
   PASS). Optionally sign in on `https://<voyager>.<tailnet>.ts.net:8444` (the script prints the `tailscale
   serve` command).
3. **`rehearsal.sh cleanup`** deletes the instance, the dump and the port.

## 5. Cutover [CUTOVER, Gate A]

**A0. Railway on the reviewed commit, first** (after §4's rehearsal has proven the migrations on a restored
real copy, and days or hours before C1). Railway must run the reviewed commit before C1, so that the
rollback tool (`archive:merge_since`, which carries Navidrome and Last.fm data back) exists there, and so
the dump at C2 has the same schema Voyager runs. In order:

1. Take a Railway backup immediately before (run the backup service's cron from Railway's dashboard) and
   check it on your machine: `fetch-backup.sh check`. Note its branch. `a0` refuses a branch more than 6
   hours old (its name carries its time).
2. Merge the reviewed commit to `main`; Railway deploys it and applies its migrations (forward only).
3. `cutover.sh a0` on Voyager: asks for that backup's branch, then checks Railway runs the SHA in
   `cutover.conf` and has `archive:merge_since`, that `db:migrate:status` reads and shows nothing down, that
   the domain answers `/up`, and, if Railway's Spotify switch is on, that every active Spotify source polls
   `ok` after the update (if it is off, it says so and checks no poll).
4. **Disconnect Railway's auto-deploy from `main`** right away: Railway dashboard, service `runout`,
   Settings, Source, disconnect the GitHub repository. `a0` waits for you to type `disconnected`. This is
   your confirmation only: the Railway CLI has no reviewed way to read that setting. What the scripts can
   check, they do: `freeze` and C0 refuse unless Railway still runs exactly the A0 SHA.

`freeze` refuses until A0 is recorded. *Stop:* any check above; then Railway keeps running the reviewed
commit, unfrozen, and nothing on Voyager has changed. If the deploy itself fails, restore from the backup
of step 1 only with the owner's approval.

**Three invocations:** `cutover.sh freeze` on Voyager; `fetch-backup.sh final` on your machine;
`cutover.sh finish` on Voyager. Then one action of yours at step P (the DNS record), if `PUBLIC=1`, and
the Navidrome change at C8. Each check below is built in; the first that fails stops the script (§9).

**Why the order.** Spotify's Recently Played keeps the last 50 plays **per account**, and Voyager's poller
resumes each account from the newest play in the restored archive. So no Spotify play is lost if each user
plays fewer than about 50 tracks between C1 and C7. The 2026-11-04 move took 12 minutes and lost nothing;
this one takes about 30 to 45. A longer outage shows as a recorded gap for that account, never as invented
plays. Navidrome keeps undelivered plays (§3 S6). Railway is frozen *before* the final dump. That keeps the
dump complete, and stops Railway refreshing any account's Spotify token after the copy (Spotify may rotate
refresh tokens). There is never a moment with two pollers: Railway's switch goes off at C1, and Voyager's
credentials only appear at C7.

Suggested timing: C1 at 09:40 UTC, so the scheduled 10:00 UTC backup is the final one.

**C0. Preconditions** (`freeze` checks them): §2 done, `cutover.conf` filled; staging and rehearsal
passed; files, modes and image in place; no `spotify.env` yet and every switch off in `runout.env`; the
agent not in the `docker` group; A0 recorded, and Railway still runs the reviewed SHA with `archive:merge_since`. Yours: D1–D6
decided; Railway's latest backup and the watchdog green; the backup private key at hand; other users told
about the window.

**C1. Freeze Railway's writers** (`freeze`). Records Railway's switch values and how many Spotify sources
are active (all users), sets Spotify, ListenBrainz and enrichment off (one redeploy), waits until the new
container runs with Spotify off, then watches 10 minutes: no poll from any account. *Stop:* the redeploy
doesn't come up off within 15 minutes, or any poll happens. From here on, don't use Railway's UI.

**C2, C3. Final backup; fetch, decrypt, copy** (your machine):
`fetch-backup.sh final --after <freeze time printed by freeze> --repo … --key … --voyager boss@…`.
It waits up to 90 minutes for a backup branch made after the freeze (the 10:00 UTC run, or start the
backup service's cron run from Railway's dashboard), checks both hashes against the manifest, copies
`final.dump` and `final.manifest`, and checks the hash on Voyager. *Stop:* no newer backup, or a hash
mismatch.

**C3 to C9, then P** (`finish`):

- **C3.** The dump's SHA-256 equals the manifest's, and the backup was made after the freeze.
- **C4. Restore** into production's empty database (`pg_restore --exit-on-error`). *Stop:* the database
  isn't empty (an earlier attempt: `cutover.sh reset-db` empties it, asking first, and only if no attempt
  ever reached C7), or the restore fails (partly restored: inspect, and ask before removing anything).
- **C5. Validate before anything starts.** `archive_fingerprint.sql`, read-only, on Railway's live
  database and on Voyager's restore, must be identical line for line. It covers every table's row count;
  every play by source (count, range, a hash over identity, slot, variant and removal); name variants,
  observations, the catalogue; users, identities, passkeys per account, sources and their states; loved
  songs, memories (hashed), reviews, import runs; and **per user**: plays by source (count, first, last,
  removed), observations by provider and state, polls, gaps, loved songs, memories and sessions. Then the
  row total equals the manifest's, and `pg_amcheck` is clean. *Stop:* any difference (only counts, times
  and hashes are shown).
- **C6. Start Voyager with every ingestion switch off.** `/up`, migration status readable with none down
  (pending ones are applied forward by `deploy:release`), `deploy:verify_credentials` (every account's
  Last.fm session key and Spotify refresh token decrypts), and no poll or submission since the freeze.
- **C7. Move Spotify polling to Voyager, for every account.** Railway's variable and running container both
  have Spotify off; Voyager has as many active Spotify sources as Railway had. Then `spotify.env` is put in
  place and the app restarted (its start time is recorded once; a retry keeps it, so polls and gaps are
  always measured from the first attempt). *Checks, within 15 minutes:* **each** active Spotify source has an `ok`
  poll since C7; no new gap on any source (a gap means more than 50 plays on that account since C1;
  recorded, never invented); no duplicate observation or play. **From here a stop no longer restores
  Railway automatically.** Afterwards, record the change in `CLAUDE.md` (the Spotify approval moves from
  Railway to Voyager).
- **C8. Navidrome to production** (skipped if `NAVIDROME_USER` is empty). Sets
  `NAVIDROME_INGESTION_ENABLED=true`, issues the token for that account into `secrets/navidrome_token`
  (not shown), checks it is valid, stops staging. **Yours:** in Navidrome's compose file set
  `ND_LISTENBRAINZ_BASEURL: "http://runout:3000/api/listenbrainz/1/"`, `docker compose up -d` there, and
  paste the new token in its UI. Buffered plays arrive within 4 minutes (`navidrome:status[<user>]`).
- **C9. Backups from Voyager** (§6): the backup role and `backup.env` from Railway's backup service
  variables (the role's password reaches `psql` on standard input, never on a command line), the first
  backup run by hand (it must report `OK`, which includes its own restore check; its branch is recorded, and C9 stops if it can't be read),
  and the daily timer. Then check it on your machine (`fetch-backup.sh check`; step P asks for the result)
  and pause Railway's backup cron (D4).
- **P. The public domain** (if `PUBLIC=1`; §2.5, step 4). *Stop:* C9's backup not confirmed verified, the
  ingress rules would forward the ListenBrainz API or another hostname, the domain doesn't reach the tunnel within
  30 minutes, `/up` isn't 200 publicly, the ListenBrainz API answers publicly, or another hostname is
  served. No automatic rollback (after C7); the record can simply be set back to Railway's target while you
  look. Once you have typed `switched`, `rollback.sh` always includes switching the record back.

**C10. Observation, 7 days.** Railway stays up with its switches off, as the fallback. Daily: the backup
branch arrives; Settings shows recent Spotify polls `ok` for each account (or
`rc exec app bin/rails runner 'puts ListeningSource.spotify.map { |s| [s.user_id, s.state, s.polls.order(:started_at).last&.outcome] }.inspect'`);
`navidrome:status` shows no failures. Railway's auto-deploy has been disconnected since A0, so merges to
`main` no longer reach the fallback.

## 6. Encrypted backups and restore testing on Voyager

The job is unchanged (`deploy/backup/backup.sh`). It uses a read-only role and a dump at one snapshot,
proves the restore in a disposable server with schema, count and `pg_amcheck` checks, encrypts to your
certificate, pushes only ciphertext, then applies retention (30 daily, 12 monthly). It refuses to keep
anything that failed a step. `cutover.sh finish` sets it up at C9 (role `runout_backup` with
`pg_read_all_data`; `backup.env`, `secrets/backup.crt` and `secrets/backup_deploy_key` copied from
Railway's backup service without being shown; the first run; `runout-backup.timer`).

- **Watchdog.** The backups repository's watchdog keeps checking that the newest backup is under 26
  hours old, whichever machine made it. Test it with `gh workflow run watchdog.yml -R <owner>/<backups
  repository> -f max_age_hours=0`.
- **Verifying Voyager's backups** (Gate B needs it): on your own machine,
  `fetch-backup.sh check --repo … --key …` decrypts the newest backup and checks it against its manifest,
  copying nothing.
- **Railway's job (D4).** After Voyager's first backup is verified, pause Railway's backup cron from the
  dashboard. Its database is frozen, so it has nothing new, and its last run (the cutover snapshot) is
  kept by the monthly retention.
- **Restore drill** (every 3 months): §4 with the newest backup, which exercises the whole path and the
  keys. Then `rehearsal.sh cleanup`.
- **Local copy, optional.** Copy `/srv/services/runout/postgres` nowhere: copy backups instead. The
  repository is already off-site.

## 7. Rollback to Railway [ROLLBACK, Gate A]

**Script: `rollback.sh`**, one invocation on Voyager, resumable. It decides R1 or R2 from `cutover.state`.
Railway's code, database, variables and custom domain are untouched throughout; only its switches change
at C1 (and its DNS record at P).

If no freeze was ever started (only A0, or nothing), it says there is nothing to roll back and leaves the
state as it is. Otherwise, starting it records `rollback_started`; from then on `cutover.sh freeze`, `finish`, `public` and `a0`
refuse, and a stop inside cutover.sh no longer restores anything on its own. After a finished rollback,
`cutover.sh archive-state` (asks first) sets that attempt's state aside so a new cutover can start. Only
one migration script runs at a time (`flock` on `cutover.state.lock`).

**R1. Before C7, or a C7 that recorded nothing** (Voyager's app not running and its database showing no
poll or submission since the freeze; R1 then doesn't need the failed app restarted). If Compose can't say
whether the app runs, the script stops and asks you to check by hand. The same as a stop before C7: Voyager's app stops (checked), its
database must show nothing recorded since the freeze, Railway's switches go back to the recorded values and
are read back, and the script waits until each active Spotify source on Railway
has an `ok` poll. Railway catches up from each account's last 50 Spotify plays. Nothing to merge, and no
DNS change unless step P had asked for one. Navidrome keeps buffering (staging is paused): leave it, or switch its
ListenBrainz scrobbling off.

**R2. After C7.** Voyager has recorded events Railway doesn't have: Spotify plays of every account,
Navidrome plays, and, after Gate B, Last.fm plays. They are carried to Railway before Railway polls again:

1. **Stop Voyager's writers.** `spotify.env` back to `secrets/spotify.env.pending`; Last.fm storage off;
   every Navidrome source paused (Navidrome buffers and retries); the public tunnel stopped, so no user
   writes on Voyager after the export. Then 6 minutes with no poll and no submission. *Stop* otherwise.
2. **Export** (read-only): `archive:export_since SINCE=<the freeze time>` writes every user's events
   recorded or changed on Voyager since then to `migration/rollback-<stamp>.ndjson` (a new file; it refuses to
   overwrite one).
3. **Dry run on Railway:** `archive:merge_since DRY_RUN=1`, over `railway ssh` (the file on stdin), with
   only that process's switches on for the providers in the file. It does the whole merge in a transaction,
   verifies it, reports the tally, the conflicts and what the export doesn't carry, and rolls back. *Stop* if
   it isn't clean: nothing has been written to Railway. The conflicts it lists come with a digest of their
   exact list; each conflict is named by its record's user (UUID) or source account, so one user's accepted
   conflict can't stand for another's record. If they are acceptable (each stays as Railway has it, listed for a person),
   `ACCEPT_CONFLICTS=<digest> rollback.sh` commits with exactly those: a different list, or any
   verification difference that isn't one of those conflicts (a count, the fingerprint, another record),
   still stops it.
4. **Merge:** the same, committed. It commits only if its own verification passes: every carried record
   (play, observation, decision, poll, gap, submission) found here and its fingerprint line equal to the
   one Voyager computed, counts by type equal, and the aggregate fingerprint equal. With an accepted
   digest, exactly the conflicting records are left out on both sides, and everything else must pass the
   same checks, counts and aggregate included.
5. **Verify again**, read-only: `archive:verify_since` runs the merge once more and rolls it back; it must
   change nothing and verify. It prints `VERIFIED`, or `VERIFIED WITH ACCEPTED CONFLICTS <digest>`, which
   `rollback.sh` accepts only for the digest it was given.
6. **Railway's switches back on** (the recorded values); each active Spotify source has an `ok` poll
   within 20 minutes. Railway's poller re-reads each account's last 50 Spotify plays; those already merged
   are recognised by their event ID, so nothing doubles.
7. **The domain back to Railway** (whenever step P asked you to switch it, `dns_switch_pending`, even if
   you didn't or a later P check failed): you change the `runout` record in Cloudflare to Railway's
   CNAME target, DNS only (§2.5); the script waits until the domain's `/up` answers 200 without
   Cloudflare's `cf-ray` and without Voyager's tag (allow 5 to 10 minutes; at once if it never moved). Users on the domain then reach Railway; passkeys and sessions there still work.

**The rollback tool** (`Listening::DeltaExport`, `Listening::DeltaMerge`, `Listening::DeltaFingerprint`,
tasks in `server/lib/tasks/archive_delta.rake`; tests in `test/services/listening/delta_merge_test.rb`
and `test/tasks/archive_delta_tasks_test.rb`). It generalises the 2026-11-04 Spotify-only tools
(`archive:export_spotify`/`merge_spotify`, docs/railway-deployment.md §6), which assume one Spotify source
and would refuse with two accounts.

- **What it carries, for every user and every source** (Spotify, Navidrome, ListenBrainz, and Last.fm:
  the `lastfm` source and observation provider of the Last.fm sync, migration 20261205000001): plays
  written since the freeze, with their time, slot (`seq`), source, name variant (exact strings and MBIDs)
  and removal, and older plays removed since then; observations received or updated since then, with
  everything they were reported with, their original `received_at`, seen count, later values, evidence and
  the play they attest (a new one, or an older one by its identity); review decisions on them, with their
  dates and actor; polls; gaps detected or resolved; the raw Navidrome submissions received or changed
  (state and retry state: attempts, next attempt, last error; what they recorded); sources missing on Railway (Last.fm's created connected as Runout
  creates it, others disconnected; never credentials or token); users missing on Railway, deciders included
  (created with the same UUID and their sign-in identities, without credentials).
- **Changes on Voyager to rows older than the freeze** are carried when Railway hasn't touched that row
  since the freeze: a play's removal, a review decided, later values, a gap resolved, a submission's
  processing state. When both sides changed it, it is a conflict.
- **Matching users** by a stable key: the UUID, which the restore keeps, cross-checked against the sign-in
  identities (provider and uid). A UUID whose identity belongs to another user on Railway is refused; a user
  whose UUID differs but whose identity matches is mapped to Railway's user. A source must belong to the
  same user on both sides.
- **No duplicates.** A play already on Railway is found through the file's observations of it first, then
  by its exact identity: user, time, slot, source and variant (two plays in the same second with the same
  names are told apart by their slot, never swapped). A play whose slot Railway holds with another play is
  never stored at another slot: it is a conflict, and its reports with it. An observation by (source, event ID). Found rows are
  never rewritten with something else; seen counts only move forward. An observation that differs in what
  was reported (provider IDs, context, timestamps, names) or in evidence is a conflict, listed, never
  forced. Repeating the merge adds nothing.
- **Fingerprint.** Each record carries the digest of a canonical line (a JSON array, so no field can be
  mistaken for a separator), computed on Voyager: for a play its
  user (by sign-in identity), source, time, slot, variant and removal; for an observation every reported
  field (`reported_at` included), evidence, link state, later values and the play it attests; for a
  decision its action, source, actor and details; for polls their state; for gaps their state and the poll
  that found them; for raw submissions their state and retry state (and a hash of the body).
  The merge recomputes each line from Railway's row and compares them one by one, then the aggregate.
- **Not carried, but listed** in the export header and the report: rows written since the freeze in other
  tables (catalogue entries the matcher creates again, metadata, Last.fm import bookkeeping, memories,
  reviews of catalogue items). Sessions and the job queue aren't needed.
- **Holds no credentials or tokens**; reports show counts, times, event IDs and hashes, never names.

A rollback writes nothing to Railway's database except the merge and what its own poller adds afterwards.
Voyager's database is never changed or deleted by it: it stays the record to retry from. Moving forward to
Voyager again later is a new cutover (§5) from a new freeze; the events merged into Railway come along in
its dump.

## 8. Security boundaries

- **Production is `boss`'s alone.** Compose files, `runout.env`, `spotify.env`, `backup.env`,
  `cutover.conf`, `cutover.state`, `secrets/` (database password, Spotify, backup and tunnel credentials,
  the Navidrome token), the database cluster and the migration dumps and exports live under
  `/srv/services/runout*`, mode 0700, owned by `boss` (the database files by the container's `postgres`
  user). The `agent` user isn't in the `docker` group and can't read any of it. Check after §2.2:
  ```sh
  sudo -u agent ls /srv/services/runout 2>&1 | grep -q "Permission denied" && echo "agent: no access"
  id agent | grep -qw docker && echo "WARNING: agent can use Docker" || echo "agent: no Docker"
  ```
- **Images and scripts come from GitHub at a reviewed SHA**, never from `/srv/apps/runout`, which the agent
  can write. The scripts run from `/srv/services/runout/src/deploy/voyager/`.
- **Secrets travel straight from Railway into 0600 files.** No script prints a secret value; tokens go to
  files you `cat` yourself; the backup private key never leaves your own machine, and its plaintext dump is
  deleted on exit. Delete plaintext dumps and rollback exports from `migration/` after Gate C:
  `rm /srv/services/runout/migration/*.dump /srv/services/runout/migration/*.ndjson`.
- **What is public, and only after step P:** `https://runout.idlewinny.com`, through Cloudflare, to the
  Runout app alone. Voyager opens no inbound port: `cloudflared` dials out from its own container, on its
  own network shared only with the app, with no access to the database network, `runout-net`, Navidrome,
  Docker, SSH or the host. Its ingress rules name one hostname; the ListenBrainz API answers 404 at the
  tunnel and in the app; any other hostname gets 404. Never `tailscale funnel`.
- **Everything else stays private.** PostgreSQL has no published port. The app listens on `127.0.0.1`
  behind Tailscale Serve (tailnet only), the owner's admin path. Navidrome reaches it over the internal
  `runout-net`, where only the health check and the two token-authenticated ListenBrainz paths answer an
  internal hostname (`Runout::Origins.host_check_exempt?`).
- **The agent's development databases** are its own (a private socket in its home directory) and hold
  synthetic data only.

## 9. The scripts (`deploy/voyager/`)

All are bash with `set -euo pipefail`, run by `boss` (or on the owner's machine where noted), never
print a secret, and check with `bash -n` (shellcheck wasn't available where they were written; run
`shellcheck deploy/voyager/*.sh` before Gate A if you have it). Each ends with a summary of PASS/FAIL lines.

| Script | Where | What | Resumable by |
|---|---|---|---|
| `staging.sh <SHA>` | Voyager | §3, S1–S6 | skips what exists; `runout-staging/state` |
| `fetch-backup.sh rehearsal\|final\|check` | your machine | §4 step 1; C2–C3; Gate B's backup check | stateless; deletes the plaintext on exit |
| `rehearsal.sh [cleanup]` | Voyager | §4 | `cleanup`, then again |
| `cutover.sh a0\|freeze\|finish\|public\|status\|reset-db\|archive-state` | Voyager | §5 A0, C0–C9 and P | `cutover.state`: done steps are skipped |
| `rollback.sh` | Voyager | §7 R1/R2 | `cutover.state` |
| `lib.sh` | (sourced) | shared helpers | |

**Gate A's owner invocations:** `staging.sh` (1, plus your Navidrome change), `fetch-backup.sh rehearsal`
and `rehearsal.sh` (2, plus `cleanup`), A0 (your backup and merge, then `cutover.sh a0`), then the cutover
itself: `cutover.sh freeze`, `fetch-backup.sh final`, `cutover.sh finish` (**3**), plus your outside
actions (Navidrome at C8, `fetch-backup.sh check` after C9, the DNS record at P).

**One at a time, one direction.** `cutover.sh` and `rollback.sh` take an exclusive lock
(`cutover.state.lock`) for their whole run. Once `rollback.sh` has started, the forward commands refuse
until `cutover.sh archive-state`.

**Stop conditions.** Every check named in §3–§7 stops its script with `STOPPED: <reason>`. In particular:
Railway not on the reviewed SHA; Railway still polling after the freeze; no backup after the freeze; any
hash mismatch; a non-empty or partly restored database; any fingerprint difference, row total or
`pg_amcheck` problem; a migration down; a credential that doesn't decrypt; a poll before C7; an active
source without an `ok` poll, a new gap, or a duplicate after C7; an invalid Navidrome token; a failed
backup; the domain not reaching the tunnel, the ListenBrainz API public, or another host served; in R2,
Voyager still recording after the stop, an unclean dry run, a merge that didn't commit, or a failed
verification.

**Automatic restore.** A stop after C1 and before C7 is complete (`done_C7` not recorded, no rollback
started) restores, each step checked (Compose unable to say whether the app runs counts as a failed step): `spotify.env` moved back if present; Voyager's app stopped and
confirmed not running; Voyager's database read and showing no poll or submission since the freeze (if C4
restored it); then Railway's recorded switches set and read back. Only then does it print `Restored` and set
the attempt's state aside (`cutover.state.aborted-<time>`); a new attempt starts with `freeze` (and
`reset-db`, which empties the disposable copy). If any step fails, or Voyager did record something (a C7
retry that polled before stopping), it says `NOT RESTORED`, changes nothing more, and points to
`rollback.sh`, which carries those events. A stop once C7 is complete changes nothing and prints
`rollback.sh`.

## 10. After the cutover: Gates B and C

### 10.1 Gate B: Last.fm historical import

Independent of the 7-day observation. Its prerequisites:

1. **Voyager stable:** the cutover completed (C1–C9, and P if chosen) with no stop left open; since then,
   every active Spotify source polling `ok`, no unexplained gap, no failed or rejected Navidrome submission
   (`navidrome:status`), and the daily backup arriving. 48 hours of that is a sensible minimum.
2. **Voyager's backups verified:** at least one backup made by Voyager, restore-checked by the job itself,
   and decrypted and matched on your machine with `fetch-backup.sh check`.
3. **Import tests pass:** the Last.fm sync code is already part of the reviewed release commit that Gate A
   deploys (on both Voyager and, at A0, Railway, switched off), so Gate B needs no new merge or deploy:
   the full backend suite at that commit passes, including the reverse matching rule (a Last.fm play
   matching a stored Spotify or Navidrome play is linked, not inserted; docs/spotify-plan.md §5), and
   `bin/rails sync:preview USERNAME=<owner>` on Voyager reports plausible counts before the first real sync.
4. **Storage terms resolved** (docs/lastfm-permission-email.md). The owner's position: Runout is private and
   noncommercial, and the owner has Last.fm Pro; the import is of the owner's own Last.fm history only. The
   owner has described Runout as single-user; with another active account now on it, reconcile that wording
   when resolving the terms (the other account's data comes from Spotify, not Last.fm).

Gate B's approval then authorises what §0 lists, and `CLAUDE.md`'s data rules are updated to match. If R2
runs afterwards, the imported Last.fm plays are among the events it carries (the merge needs
`LASTFM_HISTORY_STORAGE_ENABLED=true` for its own process on Railway; `rollback.sh` sets it only there).

### 10.2 Gate C: retiring Railway (after 7 days)

After C10's 7 days with no rollback:

1. **Confirm Railway's auto-deploy is still disconnected** (done at A0; Railway dashboard: service
   `runout`, Settings, Source). Railway keeps running the reviewed SHA, which carries the rollback tool.
2. Pause Railway's backup cron, if not done at D4. Its last backup (the cutover snapshot) stays under the
   monthly retention.
3. Optionally, one last encrypted dump of Railway's `runout` and `railway` databases, kept outside Railway.
4. Remove the custom domain from Railway's service (the DNS record points at the tunnel since P).
5. Delete Railway's services, databases and the `ROLLBACK_*` keys (each named in `CLAUDE.md` as needing
   the owner's approval; Gate C is that approval). Then update `CLAUDE.md` and docs/railway-deployment.md.
6. Delete the migration dumps and exports on Voyager (§8).

## 11. Accepted limitations (Navidrome ingestion review)

Each is low likelihood in this setup and accepted, not impossible. None loses a play silently.

1. **A retagged retry whose duration differs or is missing becomes a second play.** The retry lookup only
   runs when the report carries a duration, and matches the same second with the same duration to the
   millisecond (server/app/services/listening/recorder.rb:113-118). The event ID includes the names
   (server/app/services/navidrome/mapping.rb:31), so a retry after a retag that changes the names, and also
   arrives with a different or no duration, isn't recognised as a retry. Navidrome normally sends the
   track's duration (mapping.rb:93-97), and retagging doesn't change it.
2. **Two players on one source reporting the same artist, title and album in the same second collapse into
   one play.** The event ID is the second plus a hash of the names (mapping.rb:31); the second report is
   "seen again" (recorder.rb:49).
3. **A stale worker can overwrite a submission's state with `failed`.** A worker silent for over 15 minutes
   is reclaimed by the sweep (server/app/services/navidrome/ingest.rb:13, 73-75); if the original worker
   then fails, it writes `failed` unconditionally (ingest.rb:99-102), even after another worker processed
   the submission. A later sweep replays it. The play isn't duplicated (the unique index
   `index_listening_observations_identity`, server/db/schema.rb:410, and the per-user advisory lock,
   recorder.rb:61-62), but `times_seen` is inflated (recorder.rb:143).
4. **One malformed entry rejects a whole multi-listen request**, because a request is accepted or rejected
   whole (server/app/services/navidrome/payload.rb:26-38; the controller answers 400,
   server/app/controllers/listenbrainz_api_controller.rb:52-53). Navidrome sends one listen per request.
   **A client clock more than an hour ahead** gets a final 400 (mapping.rb:14, 67), which Navidrome doesn't
   retry; Navidrome runs on the same host as Runout, so their clocks agree.
5. **Cross-source time spans depend on each source's timestamp meaning** (server/app/services/listening/cross_source.rb:63-64, 76-82),
   so the same listen reported by two sources can occasionally become two plays, or go to review, rather
   than be linked (cross_source.rb:135-141). This is the conservative direction: timestamps alone never merge
   two plays.
