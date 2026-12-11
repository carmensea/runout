# Runout: development instructions

Personal Last.fm listening archive. React/TypeScript frontend at the repo root, Rails 8 API in
`server/`. Plans: `docs/backend-plan.md`, `docs/milestone-2-plan.md`, `docs/navidrome-plan.md`
(Navidrome on Voyager). Deployment: `docs/railway-deployment.md`.

## Database safety (mandatory)

These rules follow an incident in Milestone 2 Stage 2.1: a step-count rollback
(`db:rollback STEP=4`) on the development database, run after a migration had failed partway,
reverted two Milestone 1 migrations and dropped real rows (a session and a Last.fm connection).

- **Never** run broad rollbacks against the development database: no `db:rollback`,
  `db:rollback STEP=n`, `db:migrate VERSION=<older>`, `db:reset`, `db:drop`, `db:setup`,
  `db:schema:load`, `db:prepare` that would load a schema, or `db:migrate:redo`.
- **Before applying migrations to development:**
  1. Run `bin/rails db:migrate:status` and confirm which migrations are up.
  2. Record the counts of existing rows that must survive (`users`, `identities`,
     `lastfm_connections`, `sessions`).
  3. Migrate forward only.
  4. Confirm the status and the counts again afterwards.
- **If a migration fails partway:** don't roll back. Inspect what was applied
  (`db:migrate:status`, `\d` in psql), fix the migration, and migrate forward again. If a
  partially created object blocks that, explain the exact objects involved and ask before removing
  anything.
- **Reversibility is tested only on disposable test databases** (`RAILS_ENV=test`), one named
  version at a time with `bin/rails db:migrate:down VERSION=<that migration>`, newest first. Never
  use step counts.
- **Never reset, drop, recreate or truncate** the development database or its tables. Never run
  destructive SQL against it.
- **Before any potentially destructive database operation** in any environment other than
  disposable test databases: explain the exact scope (database, tables, rows) and get the owner's
  approval first.
- Preserve existing user, identity, connection and session data in development.
- Tools that write synthetic data (`runout:storage_estimate`) run only with `RAILS_ENV=test`,
  inside a transaction that rolls back. They refuse production, and refuse to run where history
  tables already hold data.

## Data and licensing

- **Self-hosted Last.fm is opt-in.** Users of the standalone self-hosted installer may enable Last.fm
  sign-in, history storage and sync for their own username with their own Last.fm API key and shared
  secret. This applies to self-hosted installs only. The repository's environments keep their
  existing Last.fm settings and approvals.
- **Production moved to Voyager (2026-12-06).** The owner moved production from Railway to
  Voyager, private through Tailscale (its address is `APP_ORIGIN` in Voyager's `runout.env`) (`docs/voyager-migration.md`).
  Railway is frozen as the fallback, with ingestion switches and backup cron off.
  `runout.idlewinny.com` still points to frozen Railway. The owner decides when to retire it at
  Gate C, after a seven-day observation ending about 2026-12-13. Don't change Railway, DNS,
  Tailscale exposure, `APP_ORIGIN` or OAuth callbacks without asking.
- **History storage is on for the owner's account in Voyager production (2026-12-06, Gate B).**
  The owner enabled `LASTFM_HISTORY_STORAGE_ENABLED`. Storage stays off in every other
  environment, and local imports and other accounts need the owner's explicit approval.
  Don't import or persist real listening history outside the approved scope until Last.fm's
  storage terms are resolved (`docs/lastfm-permission-email.md`). History models refuse to create
  rows while storage is off.
- **One authorised local import (2026-10-30):** the owner explicitly authorised a single supervised
  import of their own Last.fm history into the local `runout_development` database, with storage
  switched on only in that import's processes (`docs/real-import-runbook.md`, "Import record").
  It's done and local storage is off again. Another import or sync with storage on needs the
  owner's explicit approval. The imported history is real data: never reset, truncate,
  restore over or rewrite it without the owner's approval.
- **Spotify ingestion needs the owner's approval.** `SPOTIFY_INGESTION_ENABLED` gates storing plays
  reported by Spotify (`docs/spotify-plan.md`). Connecting an account and read-only API checks
  don't need it. Don't switch it on for the real account, or schedule recurring real-account
  Spotify writes, without the owner's explicit approval.
- **Spotify history import stays off until the owner switches it on.**
  `SPOTIFY_HISTORY_IMPORT_ENABLED` defaults off. Don't switch it on in a deployed environment
  or import a real account's files without the owner's explicit approval. Imported plays are real
  listening data: never delete or rewrite them without approval.
- **ListenBrainz export import stays off until the owner switches it on.**
  `LISTENBRAINZ_IMPORT_ENABLED` defaults off independently of ListenBrainz account ingestion. Don't
  switch it on in a deployed environment or import a real account's file without the owner's explicit
  approval. Imported plays are real listening data: never delete or rewrite them without approval.
- **Spotify playlist import stays off until the owner switches it on.**
  `SPOTIFY_PLAYLIST_IMPORT_ENABLED` defaults off. The import is read-only towards Spotify,
  MusicBrainz and Navidrome and stores no plays (`docs/spotify-playlists-plan.md`).
- **Personal scrobbler ingestion stays off until the owner switches it on.**
  `SCROBBLER_INGESTION_ENABLED` defaults off. Don't switch it on in a deployed environment
  or issue a token for the real account without the owner's explicit approval. Received listens
  are real listening data.
- **One approved Spotify exception (2026-11-03, moved 2026-12-06):** the owner authorised
  continuous scrobbling of their real account through Solid Queue. The owner moved polling to
  Voyager production and set Railway's `SPOTIFY_INGESTION_ENABLED` to false. Don't switch Voyager
  polling off or pause it without asking. Keep Railway polling off, and don't restart local
  polling without asking (`SPOTIFY_INGESTION_ENABLED=false` in `server/.env`, source paused,
  no Solid Queue worker). Two pollers would split new plays between two databases. Enrichment in
  production, Render, Neon or another account each need the owner's explicit approval.
- **One approved archive move (2026-11-04):** the owner explicitly authorised merging the local
  Last.fm archive with Railway's Spotify plays and running production from the result
  (`docs/railway-deployment.md` §6, "Done"). The merged copy on Railway uses the database `runout`.
  Don't delete the previous Railway database `railway` or its `ROLLBACK_*` variables without asking.
  Leave Railway's fallback address in `APP_ORIGINS`. The local `runout_development` archive
  remains the owner's fallback, and the same real-data protections apply to the deployed copies.
  This archive move granted approval for the merge only.
- **One approved loved-songs import (2026-11-04):** the owner authorised importing their Last.fm
  loved list into `loved_tracks` (`docs/loved-songs.md`), read-only towards Last.fm, run by hand with
  `LASTFM_LOVED_IMPORT_ENABLED=true bin/rails loved:import` on Railway. It's done (2026-11-04, 859 songs):
  the flag is off again. It stores no plays and edits no scrobble, variant or catalogue link. Not a
  recurring refresh, not another run, not writes to Last.fm: each needs approval.
- **ListenBrainz stays off until the owner switches it on.** `LISTENBRAINZ_INGESTION_ENABLED` is off in
  every environment; while off, no ListenBrainz account can be connected and nothing is read or stored.
  Connecting verifies the user's token once and discards it (`docs/listenbrainz-spotify-feasibility.md` §8).
  Don't switch it on in production, or connect a real account, without the owner's explicit approval.
- **Navidrome ingestion is on in Voyager production (2026-12-06).** The owner switched it on at cutover.
  `NAVIDROME_INGESTION_ENABLED` gates Runout's ListenBrainz-compatible API (`docs/navidrome-plan.md` §1); while off it answers 503 and stores nothing. The
  owner (`boss`) deploys and switches it on (§4); don't switch it on in a deployed environment, issue a
  token for the real account, or change Navidrome's configuration without the owner's explicit approval.
  Received submissions are real listening data: never delete or rewrite them without approval.
- **Catalogue decisions are off until the owner switches them on.** `CATALOGUE_DECISIONS_ENABLED` gates merging
  and assigning artists, albums and tracks (`docs/navidrome-plan.md` §1.10); it can't store plays. Don't switch it
  on in a deployed environment, or run `catalogue:manifest APPLY=1` against a real identity manifest, without the
  owner's explicit approval. Dry runs are read-only. Never write the manifest or the music library.
- **Last.fm sync is on for the owner in Voyager production (2026-12-06, Gate B).**
  `LastfmLinker` implements the reverse rule: a Last.fm play matching a
  stored Spotify or Navidrome play is linked as a Last.fm observation, not inserted (`docs/spotify-plan.md`
  §5). "Sync from Last.fm" (Settings → Sources) needs `LASTFM_SYNC_ENABLED`, the account in
  `LASTFM_SYNC_ALLOWED_USERNAMES` (empty = nobody) and `LASTFM_HISTORY_STORAGE_ENABLED`; the recurring
  tick also needs `LASTFM_SYNC_AUTOMATIC`. The owner enabled these for their account on Voyager:
  checks every 30 minutes, daily catch-up and weekly count comparison. The flags default off.
  Any other enablement or real sync outside this scope needs the owner's explicit approval.
  `bin/rails sync:preview` is the read-only dry run (`docs/real-import-runbook.md`, "Catching up from Last.fm").
- **Live API checks are read-only.** Any live Last.fm verification must be read-only and
  conservatively paced, and must not persist scrobbles.
- **Storage figures prove nothing about compliance.** Measured sizes don't establish compliance
  with Last.fm's terms. Future measurements must include staging, reconciliation and metadata
  tables, not just scrobbles.

## Authentication

- `RUNOUT_MODE` defaults to `personal` and `hosted` refuses Spotify credentials.
- **Runout's own sign-in is behind `RUNOUT_PASSKEYS_ENABLED`** (`docs/milestone-5-plan.md` §2): passkeys,
  recovery codes, the operator link (`bin/rails auth:recovery_link`) and the session routes answer 404
  while it is off. Don't switch it on in production, enrol a passkey for the real account, or remove
  Last.fm sign-in without the owner's explicit approval; the Last.fm fallback stays at least seven
  days after the first passkey and is retired only on the owner's say-so.
- **Passkeys are on in Voyager production (2026-12-06).** The owner enabled `RUNOUT_PASSKEYS_ENABLED`,
  enrolled a passkey and holds recovery codes. Passkeys are bound to that Tailscale hostname.
  Last.fm sign-in remains the fallback for at least seven days.

## Secrets

- **Where secrets live.** Credentials go in `server/.env` (git-ignored). Never print, log or
  commit API keys, shared secrets, session keys or tokens.
- **Exceptions and logs.** These must not contain them either; the Last.fm client redacts them.
- **Load environment files without echoing them:** `set -a; . ./.env; set +a`.

## Local environment

Don't modify Homebrew, the PostgreSQL installation, or unrelated local configuration without
asking. Ruby is 3.4.13 via chruby (`source /usr/local/share/chruby/chruby.sh && chruby ruby-3.4.13`).

**Runout's database is the PostgreSQL 17 cluster in `~/.local`** (`~/.local/postgresql-17/bin`, data
`~/.local/var/postgresql-17`), started by hand with the command in `docs/real-import-runbook.md`; it
does not start by itself after a reboot. Homebrew's `postgresql@14` cluster belongs to other projects:
never start it on port 5432, use it, or modify it for Runout.

## Repositories (public history, private fallback)

Since 2026-11-06 `origin` is the public repository `carmensea/runout`, whose history was rewritten to the
GitHub noreply identity. Everything pushed there is public.

- **Commit as** `nemrac <20374946+carmensea@users.noreply.github.com>`, set repo-locally in the primary
  checkout and inherited by its worktrees. Never commit with a personal address; check
  `git var GIT_AUTHOR_IDENT` when in doubt.
- **The pre-publication checkout** `~/projects/runout-private` (with its worktrees under
  `~/projects/runout-worktrees/`) keeps the original history with the personal email. It is a read-only
  fallback whose `origin` is the private `carmensea/runout-private`: never push, fetch into, merge, rebase
  or cherry-pick its commits into the public repository. Work that exists only there is carried over as a
  patch (`git diff` there, `git apply` here) and committed afresh.
- **Equivalent branches have different hashes** in the two repositories; compare trees
  (`git diff <old> <new>`), not commits.

## Working trees (one per task, one per session)

Two Claude sessions must never share a working tree: on 2026-11-05 a checkout in one moved the
branch under another. The primary checkout `~/projects/runout` stays on `main` and is the owner's
console (pull, review, merge, worktree admin); task work happens in a git worktree of its own.

- **Create** one worktree per task, named after its branch, outside the primary:
  `git -C ~/projects/runout fetch origin && git -C ~/projects/runout worktree add ~/projects/runout-worktrees/<task> -b <task> origin/main`.
- **Prepare** it once: copy `.env`, `server/.env` and `server/tmp/local_secret.txt` from the primary
  (git-ignored; the secret file keeps development encryption keys the same), run `npm ci`. Gems are
  shared through chruby. Link the project memory so the session sees it:
  `P=$(echo "$HOME/projects/runout" | tr / -) && mkdir -p ~/.claude/projects/$P-worktrees-<task> && ln -sfn ~/.claude/projects/$P/memory ~/.claude/projects/$P-worktrees-<task>/memory`
  (Claude Code names a project folder after its path with `/` as `-`).
- **Launch** the session inside it: `cd ~/projects/runout-worktrees/<task> && claude`. Sessions are
  named after the folder. `git checkout main` fails there by design (main is checked out in the primary).
- **Background tasks never run `git checkout` or `git pull`.** Merge with `gh pr merge`, verify with
  `git fetch` and `git log origin/main`. Confirm `git branch --show-current` before every commit.
- **Databases are shared.** Every worktree uses the same PostgreSQL 17 server and `runout_test`; run
  one backend suite at a time. Local servers need their own `PORT`.
- **Remove** after the PR merges: `git -C ~/projects/runout worktree remove ~/projects/runout-worktrees/<task>`.

## Checks before committing

- Frontend (repo root): `npm run lint`, `npm run typecheck`, `npm test`, `npm run build`.
- Backend (`server/`): `bin/rails test`, `bin/rubocop`, `bin/brakeman --no-pager --quiet`,
  `bin/bundler-audit`.
