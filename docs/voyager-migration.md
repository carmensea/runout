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
| App | One container from the root `Dockerfile`: Puma, the built frontend, Solid Queue as threads in Puma (`SOLID_QUEUE_IN_PUMA=async`). Start runs `deploy:release` (`db:prepare`, refusing a database with tables but no migration records). Auto-deploys from `main`. | The same image, built from the reviewed commit, run by Docker Compose (`deploy/voyager/compose.yaml`), with Solid Queue forked (`SOLID_QUEUE_IN_PUMA=fork`): in async mode a short database outage stopped job processing until the next restart, while Puma kept accepting scrobbles (proof run 2026-12-06); forked, a dead worker is replaced and a dead supervisor stops Puma so Docker restarts it. **Railway must run that same commit before C1** (it carries the rollback tool, §7); `cutover.sh` checks `RAILWAY_GIT_COMMIT_SHA`. |
| Database | Railway PostgreSQL **18** with three databases: `runout` (live archive), `railway` (pre-merge fallback, kept untouched), `runout_queue` (Solid Queue). About 120 MB; an encrypted backup is about 11 MB. | `postgres:18`, its own container and internal network, data in `/srv/services/runout/postgres`. Only `runout` moves. `runout_queue` is created empty, and `railway` stays on Railway. |
| Accounts | The owner, and at least one other active user, each with their own sign-in, history, sources and settings. | All of them, unchanged: a `pg_dump` restore keeps every row and every UUID. C5 compares each user's counts (§5). |
| Recurring jobs (`config/recurring.yml`) | `spotify_poll` every 5 min (active, every connected account); `listenbrainz_poll` and `inferred_artwork` (only with the ListenBrainz switch); `metadata_enrichment` (only with its switch); `import_watchdog`, `history_sync`, `history_count_check` (do nothing while Last.fm storage is off); `clear_solid_queue_finished_jobs`. | The same list, plus `navidrome_sweep`, registered by the app on boot. Nothing to copy: queued jobs are transient. |
| Switches | `SPOTIFY_INGESTION_ENABLED=true` (approved 2026-11-03); `RUNOUT_PASSKEYS_ENABLED=true`; `LISTENBRAINZ_INGESTION_ENABLED` (read it in §2.1); Last.fm storage and enrichment off. | Each turned on at its step (§5). `cutover.sh freeze` records Railway's values so a stop or R1 restores them exactly. |
| Secrets | `SECRET_KEY_BASE`, three `ACTIVE_RECORD_ENCRYPTION_*`, `ROLLBACK_ACTIVE_RECORD_ENCRYPTION_*` (old keys for the `railway` database), Last.fm and Spotify app credentials. | Copied directly into `boss`-only files (§2.3). The `ROLLBACK_*` keys stay on Railway. |
| Hostnames | `APP_ORIGIN=https://runout.idlewinny.com`, `APP_ORIGINS=https://runout-production.up.railway.app`, `SPOTIFY_REDIRECT_URI` on the domain. **Passkeys are bound to `runout.idlewinny.com`.** DNS: a `runout` CNAME to Railway's target, at Namecheap. | Until step P, the private Tailscale address only. At P, `runout.idlewinny.com` through Cloudflare for SaaS and a Cloudflare Tunnel (§2.5, D1), with the Tailscale address kept as the owner's private second origin. Passkeys, cookies and both OAuth callbacks then work as before. |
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
| D1 | Hostname on Voyager | **Keep `runout.idlewinny.com`, served from Voyager through Cloudflare for SaaS on a second domain, with a Cloudflare Tunnel as its fallback origin, at step P** (§2.5, docs/idlewinny-dns.md), with the Tailscale address as the owner's private admin path. Passkeys, cookies and callbacks stay valid, and the other user needs nothing. idlewinny.com's DNS stays at Namecheap; the only DNS change at P is its `runout` CNAME ([LIVE]). Fallback if not: tailnet only (`PUBLIC=0`), as before. |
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
git -c tar.umask=0022 -C $SRC archive $SHA | docker build -t runout:$SHA -                     # git's file modes, not the checkout's
git -c tar.umask=0022 -C $SRC archive $SHA:deploy/backup | docker build -t runout-backup:$SHA -
cp $SRC/deploy/voyager/{compose.yaml,archive_fingerprint.sql,run-backup.sh} /srv/services/runout/
chmod 700 /srv/services/runout/run-backup.sh
docker pull postgres:18 && docker run --rm postgres:18 postgres --version   # same as Railway's minor, or newer
printf '%s\n' "SHA=$SHA" "NAVIDROME_USER=<D6>" "PUBLIC=<0 or 1, D1>" "PUBLIC_HOST=runout.idlewinny.com" \
  "SAAS_TARGET=customers.<second>" "SAAS_FALLBACK=origin.<second>" "RAILWAY_CNAME_TARGET=<Railway's target, §2.1>" > /srv/services/runout/cutover.conf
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

### 2.5 Public access: serving only Runout on runout.idlewinny.com [PREP on the second domain; LIVE at Namecheap; then step P]

Goal: `https://runout.idlewinny.com` keeps working for every user, served from Voyager, while nothing else
on Voyager (other services, admin interfaces, SSH, Docker, Navidrome, the database) becomes reachable from
the internet. Nothing in the repository enables it: `deploy/voyager/public-tunnel.example.yml` and
`cloudflared.example.yml` are disabled examples, and step P needs the owner's approval within Gate A.

**The route (the owner's decision, 2026-12-05).** idlewinny.com keeps its nameservers, email forwarding and
website at Namecheap: **no nameserver move**. Runout is served through **Cloudflare for SaaS on a separate
second domain held on Cloudflare** (`<second>` below), in the same Cloudflare account as the tunnel. The
Cloudflare Tunnel from Voyager is that domain's **fallback origin**, and `runout.idlewinny.com` is a **custom
hostname** there, pre-validated with additive TXT records at Namecheap. At step P the only DNS change is
Namecheap's `runout` CNAME, from Railway's target to `customers.<second>`; a rollback sets it back. The full
DNS inventory, the documentation behind each point and the console checklist are in docs/idlewinny-dns.md.

```
browser ── runout.idlewinny.com (CNAME at Namecheap) ──> customers.<second> (proxied, Cloudflare)
        ── Cloudflare edge: custom hostname runout.idlewinny.com, its own certificate
        ── fallback origin origin.<second> (proxied CNAME to <UUID>.cfargotunnel.com)
        ── cloudflared on Voyager (outbound only) ── ingress: Host runout.idlewinny.com ──> runout-public:3000
```

**Options compared**

| | (a) Cloudflare Tunnel behind Cloudflare for SaaS (chosen) | (b) Tailscale Funnel | (c) VPS reverse proxy over the tailnet |
|---|---|---|---|
| Keeps `runout.idlewinny.com` | Yes (custom hostname; one CNAME at Namecheap) | **No**: Funnel serves only `<machine>.<tailnet>.ts.net`; custom domains aren't supported | Yes (A record to the VPS) |
| Inbound ports on Voyager | None: `cloudflared` dials out | None, but the node itself is the public endpoint | None on Voyager; the VPS has 80/443 open |
| What can be reached | Exactly the ingress rules: one hostname, one service; everything else 404 | Whatever `tailscale serve` maps on that node and port (443, 8443 or 10000) | Whatever the proxy config forwards |
| Isolation | `cloudflared` in its own container, on its own network with the app only | Runs in the host's `tailscaled`, beside the admin path | Separate machine; Voyager reachable from it only through tailnet ACLs |
| Path filtering | Ingress rule by path regex (`http_status:404`) | Only by mounting another handler on the path | Proxy rule (Caddy `respond 404`) |
| TLS | Terminated at Cloudflare (it sees plaintext) | Terminated on Voyager | Terminated on the VPS |
| Passkeys, cookies, callbacks | Unchanged | All break (new hostname) | Unchanged |
| Cost and upkeep | Free plan (SaaS includes 100 hostnames) plus a cheap second domain; idlewinny.com's DNS, email and website stay at Namecheap | Free; bandwidth limits apply | A VPS to pay for, patch and monitor; its TLS key and traffic live there |
| Rollback to Railway | One CNAME back at Namecheap: about 5 minutes at TTL 300, up to 30 at 1800 | n/a | DNS back at Namecheap (TTL), or point the proxy's upstream at Railway |

**Classification.** Everything on the second domain's Cloudflare side is [PREP]: it changes nothing anyone
uses. **Every change at Namecheap is a live DNS change** ([LIVE]) and waits for the production approval
(Gate A), the additive TXT records and lowering the `runout` TTL included: the owner's rule is no live DNS
change before that approval.

1. **[PREP] The second domain** (docs/idlewinny-dns.md §5 steps 1–5): register `<second>` on Cloudflare (or
   elsewhere with Cloudflare's nameservers; a full setup). In its zone: **Minimum TLS 1.2** and **Always Use
   HTTPS** on. That second setting matters: behind the tunnel the app sees every request as HTTPS
   (`assume_ssl`, `force_ssl`), so Rails never redirects plain HTTP itself; Cloudflare must.
2. **[PREP] The tunnel**, on your own machine: `cloudflared tunnel login` (pick `<second>`), `cloudflared
   tunnel create runout` (prints its UUID, writes the credentials JSON). Copy the JSON to
   `/srv/services/runout/secrets/cloudflared.json` (boss, 0600). Keep the tunnel **locally managed**: its rules
   live in the reviewed file, and no "public hostname" is added in Cloudflare's dashboard.
3. **[PREP] The fallback origin**: `cloudflared tunnel route dns runout origin.<second>` (a proxied CNAME to
   `<UUID>.cfargotunnel.com`); a proxied CNAME `customers.<second>` → `origin.<second>`; SSL/TLS → Custom
   Hostnames: enable Cloudflare for SaaS and set the fallback origin to `origin.<second>`.
4. **[PREP] The custom hostname** `runout.idlewinny.com`, certificate validation **TXT**, minimum TLS inherited
   from the zone. Cloudflare shows two tokens (or a delegated DCV target, docs/idlewinny-dns.md §3.3). They
   expire after 7 to 14 days, so create the hostname within weeks of the cutover, once its date is set.
5. **[PREP] Put the files in place** (inactive until P): copy `public-tunnel.example.yml` to
   `/srv/services/runout/public-tunnel.yml` (pin `cloudflare/cloudflared` to a release) and
   `cloudflared.example.yml` to `/srv/services/runout/cloudflared.yml` (the UUID; boss, 0600), and set
   `TUNNEL_UID`/`TUNNEL_GID` in `instance.env` to boss's IDs (`id -u`, `id -g`): `cloudflared` runs as boss,
   so it can read those two 0600 files (its image's default user, 65532, could not), still without
   capabilities, on a read-only root, with nothing else mounted. `rc config --quiet` checks them. The tunnel
   service has a Compose profile, so nothing starts it except step P. Add `SAAS_TARGET=customers.<second>`,
   `SAAS_FALLBACK=origin.<second>` and `RAILWAY_CNAME_TARGET=<Railway's target, §2.1>` to `cutover.conf`.
6. **[LIVE, with the production approval] Pre-validation at Namecheap**: add TXT `_cf-custom-hostname.runout`
   and TXT `_acme-challenge.runout` with the tokens (new names only; Railway, Vercel and email are
   unaffected). Wait until the hostname and its certificate both show Active.
7. **[LIVE, with the production approval, a day before P]** At Namecheap, lower the `runout` CNAME's TTL to
   5 minutes, value unchanged. It changes where nothing goes, and makes the switch and a rollback take about
   5 minutes instead of up to 30.
8. **[CUTOVER] Step P**, after C9 when `PUBLIC=1` (or `cutover.sh public`). It first asks for the branch
   of C9's backup as `fetch-backup.sh check` reported it on your machine, and refuses unless it is the one
   C9 pushed: nothing is public before Voyager's backups are proven. It checks that `public-tunnel.yml`,
   `cloudflared.yml` and `secrets/cloudflared.json` are boss's, mode 600, and that `cutover.conf` names the
   SaaS target, the fallback origin and Railway's target, then the ingress rules with `cloudflared tunnel
   ingress rule` (every ListenBrainz path prefix, repeated slashes included, and another hostname map to
   cloudflared's `http_status:404`; the app's paths to the app). It makes the domain canonical in
   `runout.env` (Tailscale address kept in `APP_ORIGINS`), restores Railway's passkey switch, and sets
   `RUNOUT_INSTANCE_TAG` to a fresh random value: the app then sends it back on every response as
   `X-Runout-Instance` (Runout::InstanceTag, config/application.rb; unset everywhere else, Railway included),
   which proves an answer came from Voyager's app. It starts the app and the tunnel, records
   `dns_switch_pending` (from then on a rollback always checks the domain is back on Railway), and **before
   anyone changes DNS** runs `saas-check.sh resolve`: every request to `runout.idlewinny.com` forced to
   Cloudflare's edge address for `customers.<second>` with `curl --resolve`, so users (still on Railway) see
   nothing of it. It requires `/up` 200 with this run's tag; every ListenBrainz path, GET and POST, doubled
   slashes included, 404; `origin.<second>` itself 404 and never the app; plain HTTP 301 to https; the
   certificate naming the host (its expiry shown); TLS 1.2 accepted and TLS 1.1 refused. Only then does it ask
   you to change **Namecheap's `runout` CNAME from Railway's target to `customers.<second>`** and type
   `switched`. It waits until the domain's `/up` carries this run's tag, runs the same checks through public DNS
   (`saas-check.sh live`), checks another `Host` never reaches Voyager's app and the app itself answers 403 to
   it, and finally compares Railway's fingerprint with C5's and lists anything written on Railway since the
   dump. Railway's dashboard may flag the domain as misconfigured afterwards: expected; leave it attached.

**Path filtering.** Navidrome reaches the ListenBrainz-compatible API over the internal `runout-net` under
the name `runout`. `Runout::Origins.host_check_exempt?` (config/application.rb) lets exactly
`/up`, `/api/listenbrainz/1/validate-token` and `/api/listenbrainz/1/submit-listens` through host
authorization under any `Host`, which the internal name needs. Publicly the API must not be reachable, so
it is blocked twice: at the tunnel (`^/api/listenbrainz(/|$)` answers 404 before reaching the app) and in
the app (`ListenbrainzApiController#refuse_browser_hosts`, production only: a request under any
`APP_ORIGIN`/`APP_ORIGINS` host, the public domain included, answers 404 before the token is read).
Navidrome never uses those hosts, so it is unaffected. `/up` stays public; it says only "up".
With no custom origin, Cloudflare for SaaS sends the request on with **`Host` and SNI both
`runout.idlewinny.com`** (docs/idlewinny-dns.md §3.4), so the ingress in `cloudflared.example.yml` works as
written: requests under `origin.<second>` or any other name reach the catch-all 404 and never the app; no
rule for `origin.<second>` or a wildcard is added. The ingress is not a path allowlist: the SPA's client-side
routes (any path) and `/api` both need the app, so an allowlist would be the whole hostname less the
ListenBrainz API, which is what the rules are. What is public behind them is decided by Rails exactly as on
Railway, where the same app is public today (per-controller authentication, same-origin checks, host
authorization, rate limits).

**Origins, cookies and DNS.** After P: `APP_ORIGIN=https://runout.idlewinny.com` (canonical: Last.fm
callback, Spotify redirect, host authorization, passkey relying party) and
`APP_ORIGINS=https://<voyager>.<tailnet>.ts.net` (the owner's private path; it has its own session, and a
Last.fm sign-in started there moves to the domain, as Railway's second address does today). Railway's own
address isn't listed on Voyager. Cookies are `__Host-`, `Secure`, per host: Cloudflare terminates TLS and
forwards plain HTTP inside the tunnel's network, while the app runs with `assume_ssl` and `force_ssl`, so
cookies stay secure and HSTS is sent (plain HTTP itself is redirected by Cloudflare, step 1). Existing
browser sessions carry over, since the session rows move with the dump. DNS: one record changes at P, at
Namecheap (`runout` → `customers.<second>`); the apex, `www`, mail and `_railway-verify.runout` are untouched.

**Passkeys** stay valid: the relying-party ID is the host of `APP_ORIGIN`
(config/initializers/webauthn.rb), which is the same domain again. Before P they don't work on the
Tailscale address; sign in there with Last.fm.

**Spotify and Last.fm callbacks** stay on the domain: nothing changes at Spotify or Last.fm.
`SPOTIFY_REDIRECT_URI` is set back to the domain at P.

**Rate limits and host authorization.** Sign-in endpoints use Rails `rate_limit`, keyed by
`request.remote_ip`, in a per-process memory store. Behind the tunnel, requests come from the
`cloudflared` container's private address, which Rails trusts as a proxy, so `remote_ip` is taken from
`X-Forwarded-For`, where Cloudflare puts the client's address last; a client can't forge that position.
Check after P: two sign-in attempts from different networks are counted separately (the `rate_limited`
answer comes per client). Host authorization is unchanged: only the configured hosts, plus the three exempt
paths; the tunnel's catch-all answers 404 for any other hostname routed to it, and Cloudflare rejects a
hostname CNAMEd to `customers.<second>` that isn't a registered custom hostname (error 1001).

**Rollback with a moved domain.** From P on, the domain points at Cloudflare, so R2 includes switching it back
(§7): at Namecheap, the `runout` CNAME back to Railway's target (`RAILWAY_CNAME_TARGET`, recorded in §2.1).
Resolvers follow within the record's TTL: about 5 minutes at 300 s, up to 30 at 1800 s. Railway kept the
custom domain and its `_railway-verify` record throughout, so it answers as soon as traffic arrives, but its
Let's Encrypt certificate can't renew while the CNAME points elsewhere: a late rollback may show certificate
errors for up to an hour while Railway renews it. `rollback.sh` waits until the domain answers 200 without
Cloudflare's `cf-ray` header or Voyager's tag.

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

## 4b. Proof run: the scripts exercised against disposable environments [PREP]

The owner approved staging and isolated migration and rollback rehearsals before the cutover. `prove.sh`
runs them with the real scripts, so every Railway CLI operation the cutover and the rollback depend on
(`railway ssh` passing data through stdin and stdout, `railway variable set`, setting a switch for one
command, `railway variables --json`, `init`, `add`, `up`, `delete`) has run once before production depends on
it. Two rules keep it simple:

- **No real data and no production secret ever goes to Railway.** The disposable Railway project gets its
  own freshly generated keys and a synthetic archive (`proof:seed_dataset`: three accounts with Spotify-,
  Last.fm- and Navidrome-style plays, observations, reviews, decisions, encrypted tokens). The migration (d)
  and the rollback (e) run on that. prove.sh reads nothing from production's Railway project.
- **The owner's real backup is checked only on Voyager, offline** (r): restored into a disposable instance
  whose only network is internal, after a probe from that network proves no connection leaves it.

It never changes DNS, merges anything, touches the production Railway project, writes to
`/srv/services/runout` (it reads one file there, below), or switches traffic.

**Owner commands**

1. On Voyager, as boss, with the Railway CLI logged in, check out the reviewed release and initialize
   the workspace before copying any backup.
   ```sh
   git clone -q -b voyager-proof https://github.com/carmensea/runout.git ~/runout-prove 2>/dev/null || git -C ~/runout-prove pull -q --ff-only
   ~/runout-prove/deploy/voyager/prove.sh init
   ```
2. On your own machine (the backup private key stays there), run
   `deploy/voyager/fetch-backup.sh proof --repo <backups repository> --key runout-backup.key --voyager boss@<voyager>.<tailnet>.ts.net`.
   The hash-checked backup goes to `/srv/services/runout-proof/migration/proof.dump`. The local plaintext
   is deleted. Phase r reads the dump from that directory.
3. On Voyager, run `~/runout-prove/deploy/voyager/prove.sh`. Enter your sudo password at the start.
   At the end, type `tear down` to clean up the proof instances and journaled migration files.
   Anything else keeps them and exits nonzero. Run `prove.sh teardown` to retry cleanup.
   To start over (for example at a new commit, since a run proves the commit it started with), run
   `deploy/voyager/proof-reset.sh`: it removes the rehearsal's labelled Docker resources, staging's directory
   and the known files of `/srv/services/runout-proof` (keeping `prove.lock`), refuses and lists anything it
   doesn't recognise, and prints the Railway proof project to delete in the dashboard.
   `KEEP_STAGING=1` leaves staging running for Navidrome. The run takes about 1 to 1.5 hours and
   uses a lock so it can resume without overlapping another invocation.
4. Hand the report, `/tmp/runout-proof/report-<stamp>.txt` (0644), to the development agent.

**Without the backup key at hand**, skip step 2 and set `PROVE_DEFER_R=1` in step 3.
Phase d uses a proof-only rehearsal marker. Production cutover still requires a real rehearsal PASS.
If the other phases pass, the report says INCOMPLETE and the run exits 4. When the backup is
available, copy it in step 2 and rerun step 3 without the flag.

Phase r needs production's four keys. It reads them by name from §2.3's boss-only `runout.env`
(`PROOF_KEYS_FILE` overrides the path) into the offline instance's 0600 file, never shown. Nothing else of
production's instance is read. The SHA it proves is the clone's `HEAD`.

**What it does and proves**

| Phase | Does | Proves |
|---|---|---|
| a. Staging | `staging.sh <SHA>` with `STAGING_SYNTHETIC=1` (S6 by one synthetic scrobble; `cutover.sh freeze` still requires a real Navidrome play), two fresh synthetic accounts (`proof/smoke_seed.rb`), live smoke tests (`proof/smoke.py`) on `127.0.0.1:3001` | Unauthenticated calls 401; each account sees only its own data on every user-scoped route; the other's memory, review item and session are 404 on every write; CSRF and origin checks; a Navidrome token writes only into its account; host authorization; passkey routes 404 with the switch off; a scrobble and its resend ingested once. The same isolation is a Rails test over every user-scoped GET route (`test/integration/two_user_route_walk_test.rb`). |
| b. Recovery | The app's, then the database's main process killed (SIGKILL from the host; else `kill -9 1` inside), a paused source, a stopped database, a frozen app, `docker compose restart` | The restart count rises and the service comes back, or the check fails; 503 or no answer, and the retry ingested once (counted as deltas); Solid Queue and `navidrome_sweep` resume; restart policies; Docker enabled at boot. |
| c. Exposure (read-only) | `ss -tulpn`, `docker ps`, the compose configurations (production's from the repository, with a throwaway instance directory), `ufw`/`nft`, `tailscale funnel status`, `cloudflared tunnel ingress rule` offline | Only SSH, Samba and Tailscale listen on all interfaces; published ports on 127.0.0.1 only; Funnel off; the ingress forwards only the app. Any query that fails is a FAIL. With `prove.sh --saas` and all three SaaS values, also `saas-check.sh resolve`. Otherwise SaaS is skipped. |
| r. Real backup, offline | The dump (SHA-256 against its manifest) into an instance with exactly one network, `internal: true`, which publishes nothing and uses images pinned by ID beforehand (`pull_policy: never`, no build); from the app's container, **before** the keys are written or the app boots, probes to `1.1.1.1`, `9.9.9.9`, IPv6 `2606:4700:4700::1111`, `api.spotify.com` (TCP and the DNS lookup alone), the Docker bridge and the network's own gateway on the host; `pg_restore`; the switches read inside the container; the app started | Every probe fails (a refused connection counts as reachable), or it stops there, and again from the running app; production's keys (a regular 0600 file of boss's, each key once) leave the env file and the containers are removed on every exit; `pg_restore` exits 0 and the tables and rows equal the manifest's; `pg_amcheck` clean; every provider switch off and no provider credential; every migration up, `runout_queue` present; every stored credential, every account's, decrypts with production's keys (`deploy:verify_credentials`); active Spotify sources per anonymous account. |
| d. Migration (synthetic) | A new Railway project (`railway init` in a new empty directory no link covers; its ID taken from init's output and required on every later call), Postgres, a `runout` app service and a private `runout-merge` maintenance service; service and environment UUIDs and both PostgreSQL system identifiers recorded in `target.conf`; fresh keys through `variable set --stdin` and read back unseen; every switch false, no credential, `APP_ORIGIN` under `.invalid`; `railway up` of the reviewed commit archive with the generated revision and maintenance Dockerfile; switches read inside the container; `proof:seed_dataset`; then `cutover.sh a0`, `freeze`, a final dump over `railway ssh` stdout (SHA-256 equal on both sides), `finish` into a disposable Voyager instance (`runout-proof`, `127.0.0.1:3003`) | A0, shared C1 writer fence and terminal deployment digest before the dump, shared database identity checks before freeze and restore, C3 to C6 for real, C5's fingerprints identical; C7's proof checks; how the CLI passes arguments, exit codes, byte-exact stdin and stdout. |
| e. Rollback | Navidrome (inbound only) on for the proof instance, synthetic scrobbles through the API, `proof:synthetic_events`; `rollback.sh` checks both database identities, merges through maintenance, and uploads the pinned release to the app; a second invocation and another archive verification; a harmless variable set and read back | Everything since the freeze arrives, per anonymous account, with no duplicate; a second run changes nothing; `env NAME=true` over `railway ssh` sets a switch for one command only. |
| f. Teardown | After prompt 2: clean up both instances, journaled migration files with matching identities, and proof keys and tokens. Staging stops unless `KEEP_STAGING=1`. | Unjournaled migration entries are listed and kept. The Railway project is a MANUAL step: delete it in Project → Settings → Danger using the name and ID in the console and retained `project.journal`. |
| g. Report | `/tmp/runout-proof/report-<stamp>.txt`, written through a temporary file in a directory that must be boss's, 0755, not a link | Built only from fixed descriptions, check IDs, PASS/FAIL/SKIP/MANUAL and numbers, never from log lines. |

**Safeguards.** Sign in with your normal Railway account using `railway login --browserless`.
The scripts use the saved login in `~/.railway` and clear inherited selectors and tokens.
Isolation relies on validating the direct link and its ancestors in the local CLI config before
authentication, then pinning the project, environment and service UUIDs wherever the command supports them.
The CLI arguments were checked against Railway CLI 5.77.2. The scripts set `RAILWAY_NO_AUTO_UPDATE=1`
to prevent a CLI update during the run. `init` creates a project and has no project ID yet. `add` uses the
verified link for project and environment. The project creation journal records the intended name before
`init` and the ID, environment and link after verification. If `creating` remains, reconcile that exact
project name in the dashboard before resolving the journal.

The synthetic project has no backup service (`RAILWAY_BACKUP_SERVICE=none`). Phase d takes its final
dump directly over Railway SSH. The maintenance service runs the reviewed build with `sleep` as PID 1.
Phase e checks that the redeployed app answers `/up` and runs with the recorded switches.

Docker uses the default local Unix socket. Phase c reads host-wide port metadata using
`docker ps --format '{{.Names}}\t{{.Ports}}'` and `ss` so the owner can verify that only Runout is
public and every other Voyager service stays private. This inventory reads port metadata only
and never reads container configuration or environment.

Staging stays on the shared internal `runout-net` so Navidrome can reach it for the owner's
real-play test. Staging holds synthetic data and generated keys only. The port-3003 proof instance
uses project-owned networks because its synthetic submissions arrive over loopback. Neither proof
instance needs access to real service credentials. Run the synthetic fault tests before pointing
Navidrome at staging.

The scripts reject mountpoints at or below disposable roots, resolve Compose with env-file
reading disabled, and verify mount and env-file paths before acting. A new generation requires
empty proof and staging targets apart from the proof lock, and no Docker resources labeled for
the three proof projects. Teardown verifies the generation and filesystem identity of created
paths before deleting them.
The offline probe checks egress before copying the four keys. Proof tasks that enable provider storage disable HTTP in
their own process. On Voyager, install Python 3 with PyYAML and use a Compose version supporting
`config --no-env-resolution`, and a Railway CLI supporting explicit `status --project --environment`.

Phase PASS records include the SHA and run generation. `PROVE_DEFER_R=1` always bypasses r and only
accepts a prior complete record for that SHA and generation. Accepted teardown invalidates d/e and
resource-dependent staging progress. It verifies recorded Docker resources and their project labels before
removing them. If a command was interrupted before resource inventory could be recorded, reconcile the
unrecorded resources manually. `KEEP_STAGING=1` recovers a paused app or stopped database, pauses Navidrome
ingestion, and requires /up to answer 200. A later proof invocation regenerates removed inputs.

**Skipped, with the reason recorded.** Real Spotify polling at C7; Navidrome's production switch at C8; C9's
backups (the real backups repository and a system timer); step P and every DNS change (every change at
Namecheap waits for the production approval); A0's backup branch and auto-deploy confirmation; the router's
port forwarding (checked once by hand).

**What it can't prove.** Whether the router forwards anything to Voyager; real Spotify polling, which runs
only at the cutover's C7 with its automatic stop; public DNS and the SaaS route (step P checks them before and
after the switch); Railway's behaviour on the production project itself, and the real data's own journey
through Railway (the real archive is proven offline, the Railway path with synthetic data; the cutover joins
the two).

**Spotify without calling Spotify.** No Spotify request happens anywhere in a proof run. The integration is
verified by the test suite (the poller, the mapping, several sources and accounts), by every real stored token
decrypting with production's keys offline (r), and by C7's per-source checks, which run for real only at the
cutover, with the automatic stop.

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

**C1. Freeze Railway's writers** (`freeze`). Fill in the production pins in
`deploy/voyager/cutover.conf.example`. Collect each cluster's `system_identifier` using
`select system_identifier from pg_control_system()` at the reviewed database endpoints. The Railway
database name, Rails production metadata and system identifier must match. Voyager's database name and
cluster identifier must match before freeze and restore. Use a direct Railway link with the same IDs,
and include the separate worker ID if there is one.

The script records the switches and active sources, disables ingestion and checks for ten minutes of quiet.
Then it uses [`railway down`](https://docs.railway.com/cli/down) for the pinned app and any separate worker.
The command receives the pinned project, environment and service UUIDs after local link validation.
The script confirms all listed writer deployments are terminal before recording the freeze and keeps
Postgres and the backup service available. If the CLI cannot confirm the fence, reconcile deployments
in the dashboard before resuming. Prevent auto-deploys and manual deployments throughout the freeze.
The app is unavailable from this point until Voyager serves it or Railway is restored. This includes
the wait for the final backup. On resume, the writer deployment inventory must still match the recorded fence.

**C2, C3. Final backup; fetch, decrypt, copy** (your machine):
`fetch-backup.sh final --after <freeze time printed by freeze> --repo … --key … --voyager boss@…`.
It waits up to 90 minutes for a backup branch made after the freeze (the 10:00 UTC run, or start the
backup service's cron run from Railway's dashboard), checks both hashes against the manifest, copies
`final.dump` and `final.manifest`, and checks the hash on Voyager. *Stop:* no newer backup, or a hash
mismatch.

**C3 to C9, then P** (`finish`):

- **C3.** Immediately before restore, the dump's SHA-256 must equal the manifest's and the backup must
  date from after the freeze, including when C3 previously passed.
- **C4. Restore** into the pinned, empty database using a single transaction. A successful restore records
  its dump SHA-256, cluster identifier and logical fingerprint in the instance's data directory.
  `reset-db` requires this provenance, the original restored contents, a verified bind mount, stopped
  writers and confirmation. If the database has changed or an attempt reached C7, reconcile it manually.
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

### Upgrading Voyager

On Voyager, as `boss`, run these from a checkout of the new commit or from the production source
checkout. Replace `<full-sha>` with the reviewed 40-character commit SHA.

```sh
deploy/voyager/upgrade.sh --check <full-sha>
deploy/voyager/upgrade.sh <full-sha>
```

`--check` uses the production checkout's cached `origin/main` and leaves the instance and checkout
untouched. The upgrade fetches from origin, verifies that the target is on main and descends from the
running release, and lists the commits and added migrations. It takes a restore-checked encrypted backup
unless you explicitly pass `--skip-backup`, then builds the app and backup images. It saves
`instance.env.prev-<oldsha12>`, updates `RUNOUT_TAG`, and recreates only the app. The app runs migrations
at boot. The script checks `/up`, the running image tag, the user count, and the latest play time.

If only `/up` times out and there are no migration changes, the script tries to restore the previous
app automatically. Other failures after the tag switch print the command to restore the previous tag.
Review migration compatibility before running it. See §7 for the separate rollback to Railway.

## 7. Rollback to Railway [ROLLBACK, Gate A]

**Script: `rollback.sh`**, one invocation on Voyager, resumable. It decides R1 or R2 from `cutover.state`.
Railway's code, database, variables and custom domain are untouched throughout; only its switches change
at C1 (and its DNS record at P).

If no freeze was ever started (only A0, or nothing), it says there is nothing to roll back and leaves the
state as it is. Otherwise, starting it records `rollback_started`; from then on `cutover.sh freeze`, `finish`, `public` and `a0`
refuse, and a stop inside cutover.sh no longer restores anything on its own. After a finished rollback,
`cutover.sh archive-state` (asks first) sets that attempt's state aside so a new cutover can start. Only
one migration script runs at a time (`flock` on `cutover.state.lock`).

**R1. Before C7 starts.** Rollback stops Voyager's app and worker, checks for polls and submissions
since the freeze if a restore started, and restores the recorded Railway switches. If Railway was fenced,
the script redeploys the pinned services as in R2. Navidrome buffers while Voyager is down.

**R2. After C7.** Voyager has recorded events Railway doesn't have: Spotify plays of every account,
Navidrome plays, and, after Gate B, Last.fm plays. They are carried to Railway before Railway polls again:

1. **Stop Voyager's writers.** Stop the app, separate worker if configured, and public tunnel. Leave
   Postgres running. The script checks container state before export, before each merge command and on resume.
2. **Export** with a one-off Rails command. The script binds the file, checksum and Railway destination to
   this rollback attempt, and compares a fresh read-only Voyager export on resume to detect intervening writes.
   Production requires an owner-provisioned, private maintenance service in the pinned Railway environment.
   Use the reviewed image with `/rails/REVISION` set to the SHA and `sleep` as PID 1, with no web or
   job processes, no public domain, and access to the pinned Railway database. The stopped app cannot
   accept Railway SSH. The production script checks its writer fence and the actual merge connection's
   database name, Rails environment and cluster identifier before the merge.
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
   `rollback.sh` accepts only for the digest it was given. If SSH loses the merge result, it verifies
   before declaring an outcome. A resumed attempt verifies again before retrying.
6. **Railway's switches back on** (the recorded values). The fence removed every deployment and A0 disconnected the repository, so there
   is nothing for `railway redeploy` to restart ("No deployment found for service", proof run 2026-12-06): the script uploads
   the reviewed commit from Voyager's checkout (`git archive`, with `server/REVISION`) by `railway up` with the pinned project,
   environment and service UUIDs for the app and any separate worker. It waits for the reviewed revision (`/rails/REVISION`) and checks the app's health and running switch values. Each active Spotify source must have an `ok` poll within 20 minutes. Railway's poller re-reads each account's last 50 Spotify plays; those already merged
   are recognised by their event ID, so nothing doubles.
7. **The domain back to Railway** (whenever step P asked you to switch it, `dns_switch_pending`, even if
   you didn't or a later P check failed): you change Namecheap's `runout` CNAME back to Railway's
   target (`RAILWAY_CNAME_TARGET`, §2.5); the script waits until the domain's `/up` answers 200 without
   Cloudflare's `cf-ray` and without Voyager's tag (about 5 minutes at TTL 300, up to 30 at 1800; at once if it never moved; Railway's certificate may need up to an hour to renew). Users on the domain then reach Railway; passkeys and sessions there still work.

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
- **Proof runs never reach production** (§4b): a `RUNOUT_TARGET` profile is refused unless every path is under
  `/srv/services/runout-proof`, the Railway project is the one prove.sh created and recorded, and the port,
  compose project and hostname aren't production's; every compose action checks its effective configuration
  first. No real data or production key goes to Railway; the real backup is checked offline on Voyager.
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
| `fetch-backup.sh rehearsal\|final\|check\|proof` | your machine | §4 step 1; C2–C3; Gate B's backup check; §4b | stateless; deletes the plaintext on exit |
| `rehearsal.sh [cleanup]` | Voyager | §4 | `cleanup`, then again |
| `cutover.sh a0\|freeze\|finish\|public\|status\|reset-db\|archive-state` | Voyager | §5 A0, C0–C9 and P | `cutover.state`: done steps are skipped |
| `rollback.sh` | Voyager | §7 R1/R2 | `cutover.state` |
| `prove.sh [teardown\|report]` | Voyager | §4b, the proof run against disposable environments | `runout-proof/prove.state`: passed phases are skipped |
| `saas-check.sh resolve\|live HOST TARGET FALLBACK [TAG]` | anywhere | §2.5's public-route checks (P runs it; prove.sh optionally) | stateless, read-only |
| `lib.sh` | (sourced) | shared helpers; with `RUNOUT_TARGET=<profile>`, `cutover.sh` and `rollback.sh` act only on a disposable proof project and instance (§4b) | |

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

**Automatic restore.** Before production fencing starts, a failure before C7 can restore Railway's
switches after confirming Voyager's writers have stopped and it recorded nothing. Once production fencing
starts, a failed cutover preserves the fence and state. Resume the failed step or use `rollback.sh`. The
production-data `rehearsal.sh` copies only the four encryption keys and reports cleanup success only
after Compose, file removal and Tailscale cleanup succeed.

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
4. Remove the custom domain from Railway's service (the `runout` CNAME points at `customers.<second>` since P).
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
