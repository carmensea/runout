#!/bin/sh
set +x
set -eu
umask 077

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

cd "${RUNOUT_INSTALL_DIR:?Run this command through the installed runout wrapper}"
unset COMPOSE_PROJECT_NAME RUNOUT_PROJECT RUNOUT_PORT RUNOUT_IMAGE

compose() {
    docker compose -f "$RUNOUT_INSTALL_DIR/source/selfhost/compose.yaml" \
        --env-file "$RUNOUT_INSTALL_DIR/.env.settings" --env-file "$RUNOUT_INSTALL_DIR/.env.secrets" "$@"
}

quiet_compose() {
    # Compose can include resolved environment values in error output.
    compose "$@" >/dev/null 2>&1
}

read_settings() {
    settings=$(compose config --environment 2>/dev/null) ||
        fail 'Could not read the Compose settings. Check .env.settings and .env.secrets.'
    project=$(printf '%s\n' "$settings" | sed -n 's/^RUNOUT_PROJECT=//p')
    image=$(printf '%s\n' "$settings" | sed -n 's/^RUNOUT_IMAGE=//p')
    unset settings
    case "$project" in
        ''|[!a-z0-9]*|*[!a-z0-9_-]*) fail 'Set RUNOUT_PROJECT to a valid Compose project name.' ;;
    esac
}

require_terminal() {
    # RUNOUT_ASSUME_TTY is used by the shell tests to supply answers on stdin.
    [ -t 0 ] || [ "${RUNOUT_ASSUME_TTY:-}" = 1 ] || fail "$1"
}

confirm() {
    printf '%s\n' "$1"
    IFS= read -r answer || return 1
    case "$answer" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

version() {
    if [ -f "${1:-.runout-version}" ]; then
        cat "${1:-.runout-version}"
    else
        printf '%s\n' unknown
    fi
}

app_container() {
    compose ps --status running --quiet app 2>/dev/null
}

# Inspect the running container, since a tag may already point at a different image.
running_image() {
    container=$(app_container) || return 1
    [ -n "$container" ] || return 1
    image_id=$(docker inspect --format '{{.Image}}' "$container" 2>/dev/null) || return 1
    case "$image_id" in
        sha256:''|sha256:*[!0123456789abcdef]*) return 1 ;;
        sha256:*) printf '%s\n' "$image_id" ;;
        *) return 1 ;;
    esac
}

timestamp() {
    date -u '+%Y%m%dT%H%M%SZ'
}

valid_backup_name() {
    case "$1" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z) return 0 ;;
        *) return 1 ;;
    esac
}

backup_names() {
    LC_ALL=C ls -1dr backups/* 2>/dev/null | while IFS= read -r directory; do
        name=${directory#backups/}
        valid_backup_name "${name%-before-rollback}" || continue
        if [ -d "$directory" ] && [ ! -L "$directory" ]; then
            printf '%s\n' "$name"
        fi
    done
    return 0
}

verify_dump() {
    compose exec -T db pg_restore --list < "$1" > "$lock/dump-list" 2>/dev/null &&
        [ -s "$lock/dump-list" ]
}

private_copy() {
    cp "$1" "$2" && chmod 600 "$2"
}

make_backup() {
    db_container=$(compose ps --status running --quiet db 2>/dev/null) || db_container=
    [ -n "$db_container" ] || fail 'Start Runout first: ./runout up -d'
    backup_time=$(timestamp)
    backup_name=$backup_time$1
    while [ -e "backups/$backup_name" ] || [ -L "backups/$backup_name" ]; do
        sleep 1
        backup_time=$(timestamp)
        backup_name=$backup_time$1
    done

    mkdir "$lock/backup"
    dump="$lock/backup/runout.dump"
    compose exec -T db pg_dump -U runout -Fc runout > "$dump" 2>/dev/null ||
        fail 'Could not back up the Runout database.'
    verify_dump "$dump" || fail 'Could not verify the Runout database backup.'
    private_copy .env.settings "$lock/backup/env.settings"
    private_copy .env.secrets "$lock/backup/env.secrets"
    {
        printf 'Timestamp: %s\nVersion:\n' "$backup_time"
        version
        backup_image=$(running_image) || backup_image=unknown
        printf 'App image ID: %s\n' "$backup_image"
        printf 'Dump size (bytes): %s\n' "$(wc -c < "$dump" | tr -d '[:space:]')"
    } > "$lock/backup/MANIFEST"
    if [ "$2" = pinned ]; then
        : > "$lock/backup/PINNED"
    fi
    mkdir -p backups
    mv "$lock/backup" "backups/$backup_name"
}

print_backup() {
    printf '%s\n' "$RUNOUT_INSTALL_DIR/backups/$backup_name" \
        'This folder contains your keys. Keep it private; it is useless without them and sensitive with them.'
}

prune_backups() {
    retained=0
    for name in $(backup_names); do
        if [ "$retained" != "$1" ]; then
            retained=$((retained + 1))
        elif [ ! -f "backups/$name/PINNED" ]; then
            rm -rf "backups/$name"
        fi
    done
}

backup() {
    keep=10
    if [ "$#" -eq 2 ] && [ "$1" = --keep ]; then
        keep=$2
    elif [ "$#" -ne 0 ]; then
        fail 'Usage: ./runout backup [--keep N]'
    fi
    case "$keep" in
        ''|*[!0-9]*) fail 'Choose a non-negative integer for --keep.' ;;
    esac
    keep=$(printf '%s\n' "$keep" | sed 's/^0*//')
    keep=${keep:-0}
    make_backup '' unpinned
    print_backup
    prune_backups "$keep"
}

backup_age() {
    # UTC Gregorian days and seconds, independent of the platform's date options.
    awk -v now="$(timestamp)" -v then="$1" '
        function seconds(stamp, year, month, day, days) {
            year = substr(stamp, 1, 4) + 0
            month = substr(stamp, 5, 2) + 0
            day = substr(stamp, 7, 2) + 0
            if (month < 3) {
                year--
                month += 12
            }
            days = 365 * year + int(year / 4) - int(year / 100) + int(year / 400) \
                + int((153 * (month - 3) + 2) / 5) + day
            return days * 86400 + substr(stamp, 10, 2) * 3600 \
                + substr(stamp, 12, 2) * 60 + substr(stamp, 14, 2)
        }
        BEGIN {
            age = seconds(now) - seconds(then)
            print (age > 0 ? int(age / 86400) : 0)
        }
    '
}

status() {
    printf 'Runout version: %s\n' "$(version)"
    compose ps 2>/dev/null || :
    endpoint=$(compose port app 3000 2>/dev/null) || endpoint=
    port=${endpoint##*:}
    case "$port" in
        ''|*[!0-9]*)
            port=$(compose config --environment 2>/dev/null | sed -n 's/^RUNOUT_PORT=//p')
            case "$port" in
                ''|*[!0-9]*)
                    port=$(sed -n 's/^RUNOUT_PORT=//p' .env.settings 2>/dev/null | tail -n 1)
                    case "$port" in ''|*[!0-9]*) port=3000 ;; esac ;;
            esac
            ;;
    esac
    printf 'Runout URL: http://localhost:%s\n' "$port"
    newest=$(backup_names | head -n 1)
    if [ -n "$newest" ]; then
        printf 'Newest backup: %s (%s days old)\n' "$newest" "$(backup_age "$newest")"
    else
        printf '%s\n' 'Newest backup: none'
    fi
    if [ -d previous ]; then
        printf '%s\n' 'Rollback available: yes'
    else
        printf '%s\n' 'Rollback available: no'
    fi
    container=$(app_container) || return 1
    [ -n "$container" ] || return 1
    health=$(docker inspect --format '{{.State.Health.Status}}' "$container" 2>/dev/null) || return 1
    [ "$health" = healthy ]
}

stage_source() {
    mkdir "$lock/source"
    curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --output "$lock/source.tar.gz" "https://codeload.github.com/carmensea/runout/tar.gz/$ref" 2>/dev/null ||
        fail 'Could not download the Runout source. Check the ref and your connection, then retry.'
    tar -xzf "$lock/source.tar.gz" --strip-components 1 -C "$lock/source" ||
        fail 'Could not unpack the Runout source archive. Retry the upgrade.'
    [ -f "$lock/source/Dockerfile" ] && [ -f "$lock/source/selfhost/compose.yaml" ] &&
        [ -f "$lock/source/selfhost/configure.sh" ] ||
        fail 'This source ref needs a Dockerfile and the self-host Compose and configuration files.'
    # Older refs can run with the helper already installed on this machine.
    if [ ! -f "$lock/source/selfhost/runout-helper.sh" ]; then
        cp source/selfhost/runout-helper.sh "$lock/source/selfhost/runout-helper.sh"
    fi
}

stage_settings() {
    settings_temp=$(mktemp ./.env.settings.XXXXXXXX)
    awk -v image="$requested_image" '
        /^[[:space:]]*(export[[:space:]]+)?RUNOUT_IMAGE[[:space:]]*=/ {
            if (!written++) print "RUNOUT_IMAGE=" image
            next
        }
        { print }
        END { if (!written) print "RUNOUT_IMAGE=" image }
    ' .env.settings > "$settings_temp"
}

clear_pins() {
    record=$1
    while [ -f "$record/backup" ]; do
        name=$(cat "$record/backup")
        if valid_backup_name "$name"; then
            rm -f "backups/$name/PINNED"
        fi
        if [ -f "$record/safety-backup" ]; then
            name=$(cat "$record/safety-backup")
            case "$name" in
                *-before-rollback)
                    if valid_backup_name "${name%-before-rollback}"; then
                        rm -f "backups/$name/PINNED"
                    fi ;;
            esac
        fi
        record="$record/superseded"
    done
}

start_app() {
    quiet_compose up -d --no-build --pull never --wait --wait-timeout 240
}

restore_image() {
    old_image=$(cat previous/image)
    docker tag -- "$old_image" "$project-app:previous" >/dev/null 2>&1 ||
        fail 'Could not recover the recorded app image for rollback.'
    case "$image" in
        *@*)
            # Docker accepts mutable tag destinations only. Verify the saved digest locally.
            restored_id=$(docker image inspect --format '{{.Id}}' -- "$image" 2>/dev/null) &&
                [ "$restored_id" = "$old_image" ] ||
                fail 'The saved image digest does not resolve to the recorded app image.'
            ;;
        *)
            docker tag -- "$project-app:previous" "${image:-$project-app:local}" >/dev/null 2>&1 ||
                fail 'Could not retag the app image for rollback.'
            ;;
    esac
}

upgrade() {
    ref=
    requested_image=
    yes=false
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --ref|--image)
                [ "$#" -ge 2 ] && [ -n "$2" ] || fail "$1 needs a value."
                case "$1" in --ref) ref=$2 ;; --image) requested_image=$2 ;; esac
                shift 2 ;;
            --yes) yes=true; shift ;;
            *) fail 'Usage: ./runout upgrade [--ref REF] [--image IMAGE] [--yes]' ;;
        esac
    done
    case "$ref" in
        -*|/*|*/|*..*|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-]*)
            fail 'Choose a GitHub branch, tag, or commit SHA for --ref.' ;;
    esac
    case "$requested_image" in
        *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/:@-]*)
            fail 'Set --image to a Docker image reference.' ;;
    esac
    if [ "$yes" = false ]; then
        require_terminal 'Upgrade needs a terminal or --yes.'
    fi
    read_settings
    if [ -n "$image" ]; then
        [ -z "$ref" ] || fail 'Use --image for an image install.'
        target=${requested_image:-$image}
    else
        [ -z "$requested_image" ] || fail 'Use --ref for a source install.'
        ref=${ref:-main}
        target=$ref
    fi
    if [ "$yes" = false ]; then
        confirm 'Upgrade now? Runout will restart briefly. [y/N]' || return 0
    fi

    make_backup '' unpinned
    print_backup
    old_image=$(running_image) || fail 'Could not identify the running app image. Start Runout and retry.'
    if [ -z "$image" ]; then
        stage_source
    elif [ -n "$requested_image" ]; then
        stage_settings
    fi

    mkdir "$lock/previous"
    printf '%s\n' "$backup_name" > "$lock/previous/backup"
    printf '%s\n' "$old_image" > "$lock/previous/image"
    version > "$lock/previous/version"
    if [ -n "$image" ]; then
        private_copy .env.settings "$lock/previous/env.settings"
    fi
    docker tag -- "$old_image" "$project-app:previous" >/dev/null 2>&1 ||
        fail 'Could not tag the running app image for rollback.'
    upgrade_pin="backups/$backup_name/PINNED"
    : > "$upgrade_pin"
    if [ -d previous ]; then
        mv previous "$lock/previous/superseded"
        if [ -d source.previous ]; then
            mv source.previous "$lock/previous/superseded/retained-source"
        fi
    fi
    mv "$lock/previous" previous
    upgrade_pin=

    if [ -z "$image" ]; then
        mv source source.previous
        if ! mv "$lock/source" source; then
            mv source.previous source
            fail 'Could not replace the Runout source.'
        fi
        quiet_compose build app && quiet_compose pull db ||
            fail 'Could not prepare the Runout images. Run ./runout rollback to restore the previous installation.'
    else
        if [ -n "$settings_temp" ]; then
            mv "$settings_temp" .env.settings
        fi
        quiet_compose pull app ||
            fail 'Could not pull the Runout image. Run ./runout rollback to restore the previous installation.'
    fi
    if ! start_app; then
        fail 'Runout did not become healthy. Migrations may have run. Use ./runout rollback to restore the backup and ./runout logs app for logs.'
    fi
    printf '%s\n%s\n' "$target" "$(timestamp)" > "$lock/version"
    mv "$lock/version" .runout-version
    if [ -d previous/superseded ]; then
        clear_pins previous/superseded
        rm -rf previous/superseded
    fi
    prune_backups 10
}

rollback() {
    [ "$#" -eq 0 ] || fail 'Usage: ./runout rollback'
    [ -d previous ] || fail 'There is no upgrade to roll back.'
    require_terminal 'Rollback needs a terminal.'
    restore_name=$(cat previous/backup)
    valid_backup_name "$restore_name" || fail 'The rollback record has an invalid backup name.'
    restore_backup="backups/$restore_name"
    [ -f "$restore_backup/PINNED" ] && [ -s "$restore_backup/runout.dump" ] &&
        [ -f "$restore_backup/env.secrets" ] || fail 'The pinned backup is incomplete.'
    printf 'Restore backup %s and version %s\n' "$restore_name" "$(version previous/version)"
    confirm 'Roll back? Database changes made since that backup will be lost. [y/N]' || return 0

    read_settings
    if [ ! -f previous/safety-backup ]; then
        # Keep the pre-restore database available if a partial restore needs to be retried.
        make_backup -before-rollback pinned
        print_backup
        printf '%s\n' "$backup_name" > previous/safety-backup
    fi
    verify_dump "$restore_backup/runout.dump" || fail 'Could not verify the pinned backup.'
    quiet_compose stop app || fail 'Could not stop the app for rollback.'
    if [ -d source.previous ]; then
        mv source previous/source.displaced
        if ! mv source.previous source; then
            mv previous/source.displaced source
            fail 'Could not restore the previous Runout source.'
        fi
    fi
    if [ -f previous/env.settings ]; then
        private_copy previous/env.settings "$lock/env.settings"
        mv "$lock/env.settings" .env.settings
    fi
    if ! cmp -s .env.secrets "$restore_backup/env.secrets"; then
        printf '%s\n' 'Restoring the backup keys and saving the current keys as env.secrets.rolled-back.'
        private_copy .env.secrets "$lock/env.secrets.rolled-back"
        private_copy "$restore_backup/env.secrets" "$lock/env.secrets"
        mv "$lock/env.secrets.rolled-back" env.secrets.rolled-back
        mv "$lock/env.secrets" .env.secrets
    fi
    read_settings
    restore_image
    # Each command runs separately because CREATE and DROP DATABASE cannot run in a transaction.
    for database in runout runout_queue; do
        quiet_compose exec -T db psql -U runout -d postgres -c "DROP DATABASE IF EXISTS $database WITH (FORCE)" &&
            quiet_compose exec -T db psql -U runout -d postgres -c "CREATE DATABASE $database" ||
            fail 'Could not recreate the Runout databases. Check ./runout logs db and retry rollback.'
    done
    quiet_compose exec -T db pg_restore -U runout -d runout --no-owner < "$restore_backup/runout.dump" ||
        fail 'Could not restore the Runout database. Check ./runout logs db and retry rollback.'
    start_app || fail 'Runout did not become healthy after rollback. Check ./runout logs app.'
    private_copy previous/version "$lock/version"
    mv "$lock/version" .runout-version
    mv previous "$lock/completed"
    clear_pins "$lock/completed"
}

uninstall() {
    case "$#" in
        0)
            require_terminal 'Uninstall needs a terminal or --yes.'
            confirm 'Stop Runout and remove its containers? Your data stays. [y/N]' || return 0 ;;
        1) [ "$1" = --yes ] || fail 'Usage: ./runout uninstall [--yes]' ;;
        *) fail 'Usage: ./runout uninstall [--yes]' ;;
    esac
    read_settings
    quiet_compose down || fail 'Could not remove the Runout containers. Check ./runout ps and retry.'
    printf 'Kept %s and %s Docker volumes.\n' "${project}_postgres" "${project}_imports"
    printf 'Kept %s, including settings, secrets and backups.\n' "$RUNOUT_INSTALL_DIR"
    printf 'To delete the Docker volume data yourself, run:\ndocker volume rm %s %s\n' \
        "${project}_postgres" "${project}_imports"
}

command=${1:-}
case "$command" in
    status) shift; [ "$#" -eq 0 ] || fail 'Usage: ./runout status'; status; exit ;;
    backup|upgrade|rollback|uninstall) shift ;;
    *) fail 'Choose backup, status, upgrade, rollback or uninstall.' ;;
esac

lock="$RUNOUT_INSTALL_DIR/.helper-lock"
mkdir "$lock" || fail "Another Runout command may be running. If it has stopped, remove $lock and retry."
settings_temp=
upgrade_pin=
cleanup() {
    if [ -n "$settings_temp" ]; then
        rm -f "$settings_temp"
    fi
    if [ -d "$lock/previous" ]; then
        if [ -d "$lock/previous/superseded" ] && [ ! -d previous ]; then
            if [ -d "$lock/previous/superseded/retained-source" ]; then
                mv "$lock/previous/superseded/retained-source" source.previous || return 1
            fi
            mv "$lock/previous/superseded" previous || return 1
        fi
        if [ -n "$upgrade_pin" ]; then
            rm -f "$upgrade_pin"
        fi
    fi
    # Recover the entry point if a signal interrupted a source rename.
    if [ ! -d source ]; then
        if [ -d source.previous ]; then
            mv source.previous source || return 1
        elif [ -d previous/source.displaced ]; then
            mv previous/source.displaced source || return 1
        fi
    fi
    rm -rf "$lock"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM

"$command" "$@"
