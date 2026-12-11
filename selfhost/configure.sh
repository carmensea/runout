#!/bin/sh
set +x
set -eu
umask 077

if [ "$#" -gt 1 ]; then
    printf '%s\n' "Usage: $0 [install-directory]" >&2
    exit 2
fi

install_dir=${1:-"$HOME/runout"}
mkdir -p -- "$install_dir"
cd -- "$install_dir"
chmod 700 .

for file in .env.settings .env.secrets; do
    if [ -L "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ]; }; then
        printf 'Expected a regular file at %s.\n' "$file" >&2
        exit 1
    fi
done

# Publish each complete file without replacing an existing file, even if setup is run twice.
staging=$(mktemp -d .configure.XXXXXXXX)
trap 'rm -f "$staging/.env.settings" "$staging/.env.secrets"; rmdir "$staging"' EXIT
trap 'exit 1' HUP INT TERM

publish() {
    if ! ln "$staging/$1" "$1" 2>/dev/null && [ ! -f "$1" ]; then
        printf 'Could not create %s.\n' "$1" >&2
        exit 1
    fi
}

if [ ! -f .env.settings ]; then
    port=${RUNOUT_PORT:-3000}
    image=${RUNOUT_IMAGE:-}
    case "$port" in
        0*|*[!0123456789]*|??????*) printf '%s\n' 'Choose a port from 1 to 65535.' >&2; exit 1 ;;
    esac
    if [ "$port" -gt 65535 ]; then
        printf '%s\n' 'Choose a port from 1 to 65535.' >&2
        exit 1
    fi
    case "$image" in
        *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/:@-]*)
            printf '%s\n' 'Set RUNOUT_IMAGE to a Docker image reference.' >&2
            exit 1
            ;;
    esac
    project_suffix=$(openssl rand -hex 16)
    cat > "$staging/.env.settings" <<EOF
RUNOUT_PROJECT=runout-$project_suffix
RUNOUT_PORT=$port
RUNOUT_IMAGE=$image
RUNOUT_MODE=personal
RUNOUT_PASSKEYS_ENABLED=true

LASTFM_API_KEY=
LASTFM_SHARED_SECRET=
LASTFM_ALLOWED_USERNAME=
LASTFM_LOVED_IMPORT_ENABLED=false

SPOTIFY_CLIENT_ID=
SPOTIFY_CLIENT_SECRET=
SPOTIFY_INGESTION_ENABLED=false
SPOTIFY_PLAYLIST_IMPORT_ENABLED=false
SPOTIFY_HISTORY_IMPORT_ENABLED=true
LISTENBRAINZ_INGESTION_ENABLED=false
LISTENBRAINZ_IMPORT_ENABLED=true
NAVIDROME_INGESTION_ENABLED=false
SCROBBLER_INGESTION_ENABLED=false
METADATA_ENRICHMENT_ENABLED=false
CATALOGUE_DECISIONS_ENABLED=false
EOF
    publish .env.settings
fi

if [ ! -f .env.secrets ]; then
    secret_key_base=$(openssl rand -hex 64)
    primary_key=$(openssl rand -hex 32)
    deterministic_key=$(openssl rand -hex 32)
    derivation_salt=$(openssl rand -hex 32)
    db_password=$(openssl rand -hex 32)
    {
        printf 'SECRET_KEY_BASE=%s\n' "$secret_key_base"
        printf 'ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=%s\n' "$primary_key"
        printf 'ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=%s\n' "$deterministic_key"
        printf 'ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=%s\n' "$derivation_salt"
        printf 'RUNOUT_DB_PASSWORD=%s\n' "$db_password"
    } > "$staging/.env.secrets"
    publish .env.secrets
fi

chmod 600 .env.settings .env.secrets
