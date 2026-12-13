# Self-host Runout

Use Docker Desktop on macOS or Docker Engine 28 or later on Linux on amd64 or arm64. Have the Docker Compose plugin (v2 or v5), `openssl`, and `curl` on your PATH. Start Docker and make sure `docker info` works as your user.

### Windows

Use Windows 10 22H2 or later, or Windows 11, with Docker Desktop in Linux container mode. Docker Desktop can use its WSL 2 backend without a separate Linux distribution. If Docker is missing, the installer offers to install Docker Desktop with winget. Open Docker Desktop, accept its terms, and wait for the engine to start before rerunning the installer.

Run this in Windows PowerShell 5.1 or PowerShell 7.

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/carmensea/runout/main/selfhost/install.ps1))) -Ref main
```

To read the installer before running it, download it and open it in Notepad.

```powershell
Invoke-WebRequest -UseBasicParsing -Uri https://raw.githubusercontent.com/carmensea/runout/main/selfhost/install.ps1 -OutFile install.ps1
notepad .\install.ps1
```

After reading it, run the downloaded file.

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1 -Ref main
```

The installer defaults to `$env:USERPROFILE\runout`. Use `-Dir PATH` to choose a different folder, `-Port 3000` to set the port for a new install, or `-NoStart` to prepare the files before building or starting services. When Runout is ready, open the printed localhost setup link to create the first account.

Run `& "$env:USERPROFILE\runout\runout.cmd" status` to check the installation, or use the wrapper path printed by the installer. The wrapper also accepts Docker Compose commands. Backup, upgrade, rollback, and uninstall are coming to Windows.

### Install from a checkout

Run this from the root of the checkout.

```sh
sh selfhost/install.sh
```

### Download, read, then run

Download the installer and read it before running it. Use the same ref in the download URL and in `--ref`. Choose a branch, tag, or commit that includes the installer.

```sh
ref=main
curl -fL -o install.sh "https://raw.githubusercontent.com/carmensea/runout/$ref/selfhost/install.sh"
less install.sh
sh install.sh --ref "$ref"
```

The standalone installer downloads a source archive from GitHub. Both methods save the source and Compose files under the install directory, so you can remove the original checkout.

### If you don't have Docker

The installer offers to install Docker when it is missing. The default answer is No. Use `--install-docker` to accept in advance, including when running without a terminal. On Linux, it runs Docker's official installer and may ask you to log out and back in so your Docker group membership takes effect. On macOS, it uses Homebrew if available or directs you to the Docker Desktop download. Open Docker Desktop, accept its terms, and wait for it to start. Exit status 3 means you should finish the Docker setup and then rerun the Runout installer.

### Install options

| Option | Use |
| --- | --- |
| `--dir DIRECTORY` | Choose the install directory. The default is `$HOME/runout`. To reuse a directory from an earlier manual setup, pass its path here. |
| `--port PORT` | Set the loopback port when creating settings. The default is 3000. Choose a free port for each install. |
| `--ref REF` | Choose the GitHub source ref for a standalone install. The default is `main`. A checkout install uses the files in the checkout. |
| `--no-start` | Prepare the files and settings. Run the installer again without this option when you're ready to build or pull images and start. |
| `--install-docker` | Accept the offer to install Docker when it is missing. |

Installer test hooks are for tests only. `RUNOUT_ASSUME_TTY=1` reads the Docker prompt answer from `RUNOUT_DOCKER_ANSWER_FILE`, and `RUNOUT_ASSUME_TTY=0` simulates a missing terminal. `RUNOUT_DOCKER_WAIT=0` skips the sleep between Docker Desktop probes.

The installer builds the app image from source by default. To use a published image, set `RUNOUT_IMAGE` in the environment on the first run, or use `--no-start` and set it in `.env.settings` before starting. Use the full image reference.

Run the installer again with the same directory to retry a failure. It keeps the saved settings, secrets, source and prepared images. Use `runout upgrade` to update.

Use the installed wrapper to run Compose commands. Set `runout` to the wrapper path for your chosen directory.

```sh
runout="$HOME/runout/runout"
"$runout" ps
```

Use `localhost` in the browser for passkeys. To change the port after installation, set `RUNOUT_PORT` in `.env.settings` and apply the change with `"$runout" up -d --no-build --pull never --wait`.

### Everyday commands

- `"$runout" backup [--keep N]` saves the archive and settings and keeps the newest 10 backups by default.
- `"$runout" status` shows the service health, localhost URL, newest backup, and rollback availability.
- `"$runout" upgrade [--ref REF] [--image IMAGE] [--yes]` backs up and updates Runout. Use `--ref` for source installs or `--image` for image installs.
- `"$runout" rollback` restores the previous app and pre-upgrade backup, discarding database changes made since that backup.
- `"$runout" uninstall [--yes]` removes the containers and networks and keeps the volumes and install files.

Backups contain your encryption keys. Keep them private.

### Create the first account

Once Runout is healthy, the installer prints the address and a setup link if the first account is still unclaimed. Open the link in a browser on the machine running Docker. Enter your display name and timezone, create a passkey, and save the recovery codes. You can add listening sources from Settings after signing in.

To replace an expired link before creating the first account, run the setup task again.

```sh
"$runout" exec -T app bin/rails selfhost:setup_link
```

The link is private, expires after 15 minutes, and works once. Running the task again replaces the unused link. After the first account is created, use a saved recovery code or run `"$runout" exec app bin/rails 'auth:recovery_link[user_id,display_name]'` to recover access.

### Settings and data

`configure.sh` creates the install directory with mode `0700` and writes `.env.settings` and `.env.secrets` with mode `0600`. Re-running preserves both files. Keep the generated `RUNOUT_PROJECT` and `.env.secrets` with the install. The project name includes a random suffix, which gives each install its own containers, networks, and volumes.

Docker manages the named `postgres` and `imports` volumes. This gives PostgreSQL and the upload staging directory Linux filesystem permissions under both Docker Engine and Docker Desktop. PostgreSQL holds the archive and queue in the same volume. On a fresh start, the database container creates `runout` and the app entrypoint runs Rails' `db:prepare` to create `runout_queue` and set up both schemas.

`"$runout" down` stops the services and keeps the volumes. Keep copies of the volumes and both env files together when saving an install.

### Last.fm

Set these three values in `.env.settings` and apply them with `"$runout" up -d --no-build --pull never --wait`.

| Variable | Value |
| --- | --- |
| `LASTFM_API_KEY` | The API key from your own Last.fm API application. |
| `LASTFM_SHARED_SECRET` | The shared secret from the same API application. |
| `LASTFM_ALLOWED_USERNAME` | The single Last.fm username allowed to connect, sign in, and sync. |

Compose enables sign-in, history storage, manual sync, and automatic sync when all three values are present. Clear all three to turn Last.fm off. The sign-in callback uses the app's localhost origin and chosen port, followed by `/api/auth/lastfm/callback`.

Sign in to Runout with your passkey. In **Settings → Sources**, choose **Connect Last.fm** and authorize the configured Last.fm account. When you return to Settings, open **Listening history** and choose **Start import** to bring in your full history. That tab also shows progress.

To start the import or check progress from the container, use these commands.

```sh
"$runout" exec app bin/rails import:start
"$runout" exec app bin/rails import:status
```

Wait for the full import to complete. You can then use **Sync from Last.fm** in **Settings → Sources**. The background schedule also starts checking for new and backdated plays.

### Other sources

Personal mode and passkeys are on by default. The Spotify and ListenBrainz file uploads are also on. They process exports you explicitly upload and need no connected account or API credentials. Live sources and metadata enrichment start off. Edit `.env.settings` and run `"$runout" up -d --no-build --pull never --wait` after changing a setting.

| Source | Settings and use |
| --- | --- |
| Spotify recent plays | Set `SPOTIFY_CLIENT_ID` and `SPOTIFY_CLIENT_SECRET` from your own app and set `SPOTIFY_INGESTION_ENABLED=true`. Register `http://127.0.0.1:3000/api/auth/spotify/callback` with your chosen port in the Spotify app, then connect in **Settings → Sources**. |
| Spotify playlists | With the same Spotify credentials and callback, set `SPOTIFY_PLAYLIST_IMPORT_ENABLED=true` and grant the account the `spotify_playlists` feature with `bin/rails features:grant[user_id,display_name,spotify_playlists]` inside the app container. Reconnect Spotify if prompted for playlist permissions. |
| ListenBrainz live | Set `LISTENBRAINZ_INGESTION_ENABLED=true` and connect your ListenBrainz account in **Settings → Sources**. |
| Navidrome | Set `NAVIDROME_INGESTION_ENABLED=true`. Use `"$runout" exec app bin/rails navidrome:token` to issue a token for the sole Runout account. For a Navidrome container on the install's `<RUNOUT_PROJECT>_web` network, use `http://app:3000/api/listenbrainz/1/` as the ListenBrainz base URL. |
| Scrobbler apps | Set `SCROBBLER_INGESTION_ENABLED=true`. Create a personal token in **Settings → Sources** and use the ListenBrainz-compatible endpoint `http://localhost:3000/api/listenbrainz/1/` with your chosen port from a client on the Docker host. |
| File uploads | `SPOTIFY_HISTORY_IMPORT_ENABLED` and `LISTENBRAINZ_IMPORT_ENABLED` independently control the Spotify Extended Streaming History and ListenBrainz export uploads in **Settings → Sources**. Set either to `false` to hide its upload. |

Keep the env files local. Use `"$runout" config --quiet` to validate the Compose settings without displaying the resolved values.
