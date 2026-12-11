# Self-host Runout

Use Docker Desktop on macOS or Docker Engine 28 or later on Linux, with the Docker Compose plugin and `openssl`. Run these commands from the root of the checkout.

```sh
checkout=$(pwd -P)
install="$HOME/runout"
"$checkout/selfhost/configure.sh" "$install"

compose() {
    RUNOUT_INSTALL_DIR="$install" docker compose -f "$checkout/selfhost/compose.yaml" \
        --env-file "$install/.env.settings" --env-file "$install/.env.secrets" "$@"
}

compose build app
compose up -d --no-build --wait
```

Open `http://localhost:3000` on the machine running Docker. Set `RUNOUT_PORT` in `.env.settings` before starting to choose a different port. Each install needs its own published port. Use `localhost` in the browser for passkeys. If you have a published Runout image, set `RUNOUT_IMAGE` to its full image reference in `.env.settings` and run `compose pull app` in place of the build command.

### Create the first account

Run the setup task and open the link it prints in a browser on the machine running Docker. Enter your display name and timezone, create a passkey, and save the recovery codes. You can add listening sources from Settings after signing in.

```sh
compose exec app bin/rails selfhost:setup_link
```

The link is private, expires after 15 minutes, and works once. Running the task again replaces the unused link. After the first account is created, use a saved recovery code or run `compose exec app bin/rails 'auth:recovery_link[user_id,display_name]'` to recover access.

### Settings and data

`configure.sh` creates the install directory with mode `0700` and writes `.env.settings` and `.env.secrets` with mode `0600`. Re-running preserves both files. Keep the generated `RUNOUT_PROJECT` and `.env.secrets` with the install. The project name includes a random suffix, which gives each install its own containers, networks, and volumes.

Docker manages the named `postgres` and `imports` volumes. This gives PostgreSQL and the upload staging directory Linux filesystem permissions under both Docker Engine and Docker Desktop. PostgreSQL holds the archive and queue in the same volume. On a fresh start, the database container creates `runout` and the app entrypoint runs Rails' `db:prepare` to create `runout_queue` and set up both schemas.

`compose down` stops the services and keeps the volumes. Keep copies of the volumes and both env files together when saving an install.

### Last.fm

Set these three values in `.env.settings` and apply them with `compose up -d --no-build --wait`.

| Variable | Value |
| --- | --- |
| `LASTFM_API_KEY` | The API key from your own Last.fm API application. |
| `LASTFM_SHARED_SECRET` | The shared secret from the same API application. |
| `LASTFM_ALLOWED_USERNAME` | The single Last.fm username allowed to connect, sign in, and sync. |

Compose enables sign-in, history storage, manual sync, and automatic sync when all three values are present. Clear all three to turn Last.fm off. The sign-in callback uses the app's localhost origin and chosen port, followed by `/api/auth/lastfm/callback`.

Sign in to Runout with your passkey. In **Settings → Sources**, choose **Connect Last.fm** and authorize the configured Last.fm account. When you return to Settings, open **Listening history** and choose **Start import** to bring in your full history. That tab also shows progress.

To start the import or check progress from the container, use these commands.

```sh
compose exec app bin/rails import:start
compose exec app bin/rails import:status
```

Wait for the full import to complete. You can then use **Sync from Last.fm** in **Settings → Sources**. The background schedule also starts checking for new and backdated plays.

### Other sources

Personal mode and passkeys are on by default. The Spotify and ListenBrainz file uploads are also on. They process exports you explicitly upload and need no connected account or API credentials. Live sources and metadata enrichment start off. Edit `.env.settings` and run `compose up -d --no-build --wait` after changing a setting.

| Source | Settings and use |
| --- | --- |
| Spotify recent plays | Set `SPOTIFY_CLIENT_ID` and `SPOTIFY_CLIENT_SECRET` from your own app and set `SPOTIFY_INGESTION_ENABLED=true`. Register `http://127.0.0.1:3000/api/auth/spotify/callback` with your chosen port in the Spotify app, then connect in **Settings → Sources**. |
| Spotify playlists | With the same Spotify credentials and callback, set `SPOTIFY_PLAYLIST_IMPORT_ENABLED=true` and grant the account the `spotify_playlists` feature with `bin/rails features:grant[user_id,display_name,spotify_playlists]` inside the app container. Reconnect Spotify if prompted for playlist permissions. |
| ListenBrainz live | Set `LISTENBRAINZ_INGESTION_ENABLED=true` and connect your ListenBrainz account in **Settings → Sources**. |
| Navidrome | Set `NAVIDROME_INGESTION_ENABLED=true`. Use `compose exec app bin/rails navidrome:token` to issue a token for the sole Runout account. For a Navidrome container on the install's `<RUNOUT_PROJECT>_web` network, use `http://app:3000/api/listenbrainz/1/` as the ListenBrainz base URL. |
| Scrobbler apps | Set `SCROBBLER_INGESTION_ENABLED=true`. Create a personal token in **Settings → Sources** and use the ListenBrainz-compatible endpoint `http://localhost:3000/api/listenbrainz/1/` with your chosen port from a client on the Docker host. |
| File uploads | `SPOTIFY_HISTORY_IMPORT_ENABLED` and `LISTENBRAINZ_IMPORT_ENABLED` independently control the Spotify Extended Streaming History and ListenBrainz export uploads in **Settings → Sources**. Set either to `false` to hide its upload. |

Keep the env files local. Use `compose config --quiet` to validate the Compose settings without displaying the resolved values.
