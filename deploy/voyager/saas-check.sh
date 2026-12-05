#!/bin/bash
# Checks the public route through Cloudflare for SaaS (docs/idlewinny-dns.md §4, docs/voyager-migration.md
# §2.5). Read-only: HTTP and TLS requests only, nothing changes anywhere. Run by boss on Voyager (step P
# runs it), or by prove.sh once the custom hostname is Active and the tunnel runs.
#
#   saas-check.sh resolve <public host> <SaaS CNAME target> <fallback origin> [instance tag]
#       before the DNS switch: every request to <public host> is sent to Cloudflare's edge address for the
#       SaaS target with curl --resolve, so users (still on Railway) see nothing of it
#   saas-check.sh live    <public host> <SaaS CNAME target> <fallback origin> [instance tag]
#       after the switch: the same checks through public DNS
#
# Checks: /up 200 (with the tag, if given); every ListenBrainz path, GET and POST, doubled slashes included,
# 404; the fallback origin's own name 404 and never the app; plain HTTP 301 to https; the certificate
# covers the host (expiry shown); TLS 1.2 accepted and TLS 1.1 refused. Exit 0 only if all pass.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)

MODE=${1:-}
HOST=${2:-}
TARGET=${3:-}
FALLBACK=${4:-}
TAG=${5:-}
case "$MODE" in resolve | live) ;; *) sed -n '2,16p' "$0" >&2; exit 2 ;; esac
{ [ -n "$HOST" ] && [ -n "$TARGET" ] && [ -n "$FALLBACK" ]; } || { sed -n '2,16p' "$0" >&2; exit 2; }
for tool in curl openssl; do command -v "$tool" > /dev/null || { echo "FAIL missing tool: $tool"; exit 1; }; done

# The ListenBrainz probes are shared with cutover.sh: only their array is read from lib.sh (nothing else of it runs).
LB_PROBES=()
eval "$(sed -n '/^LB_PROBES=(/,/^)/p' "$HERE/lib.sh")"

FAILED=0
ok() { echo "PASS  $*"; }
bad() { echo "FAIL  $*"; FAILED=1; }

EDGE=""
if [ "$MODE" = resolve ]; then
  if command -v dig > /dev/null; then EDGE=$(dig +short "$TARGET" A | grep -E '^[0-9.]+$' | head -n 1); fi
  [ -n "$EDGE" ] || EDGE=$(getent ahostsv4 "$TARGET" | awk '{print $1; exit}')
  [ -n "$EDGE" ] || { echo "FAIL can't resolve $TARGET to a Cloudflare edge address"; exit 1; }
  echo "Using Cloudflare's edge address for $TARGET (curl --resolve); public DNS for $HOST is not consulted."
fi
resolve_args() { [ -n "$EDGE" ] && printf '%s\n' --resolve "$HOST:$1:$EDGE"; }
mapfile -t R443 < <(resolve_args 443)
mapfile -t R80 < <(resolve_args 80)

# /up through the route.
headers=$(curl -sS -m 20 -o /dev/null -D - "${R443[@]}" "https://$HOST/up" 2>&1)
if grep -q '^HTTP/[0-9.]* 200' <<< "$headers"; then
  if [ -n "$TAG" ] && ! grep -qi "^x-runout-instance: $TAG" <<< "$headers"; then bad "/up answers 200 but not from this Voyager app (no instance tag)"; else ok "/up 200${TAG:+ from this Voyager app (instance tag)}"; fi
else
  bad "/up does not answer 200 ($(head -n 1 <<< "$headers" | tr -d '\r'))"
fi

# The ListenBrainz API is never public.
for probe in "${LB_PROBES[@]}"; do
  method=${probe%% *} path=${probe#* }
  args=(-s -m 20 -o /dev/null -w '%{http_code}' --path-as-is -X "$method")
  [ "$method" = POST ] && args+=(-H 'Content-Type: application/json' --data '{}')
  code=$(curl "${args[@]}" "${R443[@]}" "https://$HOST$path")
  [ "$code" = 404 ] && ok "$method $path 404" || bad "$method $path answers $code, not 404"
done

# The fallback origin's own name reaches cloudflared's catch-all 404, never the app.
headers=$(curl -sS -m 20 -o /dev/null -D - "https://$FALLBACK/up" 2>&1)
if grep -q '^HTTP/[0-9.]* 404' <<< "$headers" && ! grep -qi '^x-runout-instance:' <<< "$headers"; then ok "$FALLBACK/up 404, not the app"; else bad "$FALLBACK/up is not a plain 404 ($(head -n 1 <<< "$headers" | tr -d '\r'))"; fi

# Plain HTTP is redirected by Cloudflare ("Always Use HTTPS"): Rails behind the tunnel never redirects it.
read -r code location < <(curl -s -m 20 -o /dev/null -w '%{http_code} %{redirect_url}\n' "${R80[@]}" "http://$HOST/")
if [ "$code" = 301 ] && [[ "$location" == https://"$HOST"/* ]]; then ok "plain HTTP 301 to https"; else bad "plain HTTP answers $code ${location:-}, not 301 to https (turn on Always Use HTTPS on the SaaS zone)"; fi

# Certificate and TLS minimum, at the edge address (resolve) or the host's own (live).
CONNECT=${EDGE:-$HOST}
cert=$(openssl s_client -connect "$CONNECT:443" -servername "$HOST" < /dev/null 2> /dev/null | openssl x509 -noout -ext subjectAltName -enddate 2> /dev/null)
if grep -q "DNS:$HOST" <<< "$cert"; then ok "certificate covers $HOST ($(sed -n 's/^notAfter=/expires /p' <<< "$cert"))"; else bad "the certificate served for $HOST doesn't name it"; fi
if openssl s_client -connect "$CONNECT:443" -servername "$HOST" -tls1_2 < /dev/null > /dev/null 2>&1; then ok "TLS 1.2 accepted"; else bad "TLS 1.2 refused"; fi
# SECLEVEL=0 lets this machine's OpenSSL offer TLS 1.1 at all, so a refusal is the server's.
if openssl s_client -connect "$CONNECT:443" -servername "$HOST" -tls1_1 -cipher 'DEFAULT:@SECLEVEL=0' < /dev/null > /dev/null 2>&1; then
  bad "TLS 1.1 accepted (set Minimum TLS 1.2 on the SaaS zone)"
else
  ok "TLS 1.1 refused"
fi

[ "$FAILED" = 0 ] && echo "RESULT: PASS ($MODE)" || echo "RESULT: FAIL ($MODE)"
exit "$FAILED"
