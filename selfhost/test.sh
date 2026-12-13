#!/bin/sh
set -eu
umask 077

configure=$(cd "$(dirname "$0")" && pwd)/configure.sh
scratch=$(mktemp -d "${TMPDIR:-/tmp}/runout-configure.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

install="$scratch/install with spaces"
sh "$configure" "$install" > "$scratch/output" 2>&1
[ ! -s "$scratch/output" ] || fail "configure produced output"
[ -n "$(find "$install" -type d -perm 0700)" ] || fail "install directory mode"
for file in .env.settings .env.secrets; do
    [ -n "$(find "$install/$file" -type f -perm 0600)" ] || fail "$file mode"
done

grep -Eq '^RUNOUT_PROJECT=runout-[0-9a-f]{32}$' "$install/.env.settings" || fail "project name"
grep -qx 'RUNOUT_PORT=3000' "$install/.env.settings" || fail "default port"
grep -qx 'RUNOUT_MODE=personal' "$install/.env.settings" || fail "default mode"
grep -qx 'RUNOUT_PASSKEYS_ENABLED=true' "$install/.env.settings" || fail "passkeys default"
for key in LASTFM_API_KEY LASTFM_SHARED_SECRET LASTFM_ALLOWED_USERNAME SPOTIFY_CLIENT_ID SPOTIFY_CLIENT_SECRET; do
    grep -qx "$key=" "$install/.env.settings" || fail "$key default"
done
for key in SECRET_KEY_BASE ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT RUNOUT_DB_PASSWORD; do
    length=64
    [ "$key" != SECRET_KEY_BASE ] || length=128
    grep -Eq "^${key}=[0-9a-f]{$length}$" "$install/.env.secrets" || fail "$key format"
done
[ "$(cut -d= -f2 "$install/.env.secrets" | sort -u | wc -l | tr -d '[:space:]')" = 5 ] ||
    fail "generated secrets must be independent"

printf '\n# Local settings edit\n' >> "$install/.env.settings"
cp "$install/.env.settings" "$scratch/original-settings"
cp "$install/.env.secrets" "$scratch/original-secrets"
sh "$configure" "$install" > "$scratch/output" 2>&1
[ ! -s "$scratch/output" ] || fail "configure produced output on retry"
cmp -s "$scratch/original-settings" "$install/.env.settings" || fail "retry changed settings"
cmp -s "$scratch/original-secrets" "$install/.env.secrets" || fail "retry changed secrets"

HOME="$scratch/home" sh "$configure"
second="$scratch/home/runout"
[ -f "$second/.env.secrets" ] || fail "default install path"
[ "$(sed -n '/^RUNOUT_PROJECT=/p' "$install/.env.settings")" != "$(sed -n '/^RUNOUT_PROJECT=/p' "$second/.env.settings")" ] ||
    fail "installs share a project name"
if cmp -s "$install/.env.secrets" "$second/.env.secrets"; then
    fail "installs share secrets"
fi

mkdir "$scratch/bin"
real_openssl=$(command -v openssl)
export real_openssl
cat > "$scratch/bin/openssl" <<'EOF'
#!/bin/sh
[ "$*" = "rand -hex 16" ] && exec "$real_openssl" "$@"
exit 1
EOF
chmod 700 "$scratch/bin/openssl"
if PATH="$scratch/bin:$PATH" sh "$configure" "$scratch/interrupted" > "$scratch/output" 2>&1; then
    fail "openssl failure was ignored"
fi
[ ! -e "$scratch/interrupted/.env.secrets" ] || fail "failed run published secrets"
[ -s "$scratch/interrupted/.env.settings" ] || fail "failed run lost settings"
sh "$configure" "$scratch/interrupted"
[ -s "$scratch/interrupted/.env.secrets" ] || fail "failed run could not be retried"

printf '%s\n' "configure checks passed"

selfhost=$(dirname "$configure")
sh "$selfhost/test-install.sh"
sh "$selfhost/test-helpers.sh"
sh "$selfhost/test-windows-static.sh"
