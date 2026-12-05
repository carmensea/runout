#!/bin/bash
# Resets the rehearsal to a clean slate so prove.sh can start over (for example at a new commit), removing
# only rehearsal artifacts: Docker resources labelled with the rehearsal's compose projects, staging's
# directory, and the known files of /srv/services/runout-proof (prove.lock stays). Run by boss on Voyager.
# Anything it doesn't recognise (a real backup copied in for phase r included) makes it refuse and list it:
# nothing is removed then. It never deletes the Railway proof project: it prints its name and ID from the
# journal for deletion in the dashboard. Production (/srv/services/runout, compose project `runout`) and the
# shared `runout-net` network are never touched.
#
#   proof-reset.sh     shows what it would remove, asks you to type 'reset', then removes it
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ "$(id -un)" != agent ] || { echo "proof-reset.sh is run by boss, not by the development agent" >&2; exit 2; }
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"
set +e
PROOF=/srv/services/runout-proof
PROJECTS=(runout-staging runout-proof runout-proof-offline)

refuse() { echo "REFUSED: $*" >&2; exit 2; }
for root in "$PROOF" "$STAGING"; do
  local_path "$root" "$root" || refuse "$root is not a plain directory on /srv/services's filesystem"
done
if [ -e "$PROOF" ]; then
  exec 8>> "$PROOF/prove.lock"
  flock -n 8 || refuse "a prove.sh run holds $PROOF/prove.lock"
fi

# Known entries. Anything else stops the reset.
proof_known() {
  case "$1" in
    prove.lock|prove.state|prove.state.tmp.*|paths.journal|results.tsv|project.journal|project.journal.tmp|teardown.pending|keys.env) return 0 ;;
    prove-[0-9]*T[0-9]*Z.log|migration|railway-*|src|upload|audit|voyager|offline) return 0 ;;
  esac
  return 1
}
migration_known() {
  case "$1" in
    target.conf|target.conf.tmp|rehearsal.result|offline.fp|stdin-probe.bin|stdout-probe.bin|final.dump|final-source.fp|final.manifest) return 0 ;;
    cutover.state|cutover.state.lock|cutover.state.*|railway.fp|voyager.fp|credentials.json|railway-after.fp|voyager.counts|railway.counts|railway-again.counts|rollback-*.ndjson) return 0 ;;
  esac
  return 1
}
staging_known() {
  case "$1" in
    state|compose.yaml|instance.env|runout.env|secrets|src|postgres|.docker-resources) return 0 ;;
  esac
  return 1
}

unexpected=()
if [ -d "$PROOF" ]; then
  while IFS= read -r -d '' p; do
    name=${p#"$PROOF/"}
    proof_known "$name" || unexpected+=("$p")
    [ ! -L "$p" ] || unexpected+=("$p (a link)")
  done < <(find "$PROOF" -mindepth 1 -maxdepth 1 -print0)
  if [ -d "$PROOF/migration" ]; then
    while IFS= read -r -d '' p; do
      migration_known "${p#"$PROOF/migration/"}" && [ -f "$p" ] && [ ! -L "$p" ] || unexpected+=("$p")
    done < <(find "$PROOF/migration" -mindepth 1 -maxdepth 1 -print0)
  fi
fi
if [ -d "$STAGING" ]; then
  while IFS= read -r -d '' p; do
    staging_known "${p#"$STAGING/"}" && [ ! -L "$p" ] || unexpected+=("$p")
  done < <(find "$STAGING" -mindepth 1 -maxdepth 1 -print0)
fi
if [ "${#unexpected[@]}" -gt 0 ]; then
  echo "Nothing removed. Unrecognised entries (keep, move or remove them by hand, then run this again):"
  printf '  %s\n' "${unexpected[@]}"
  exit 2
fi

resources=()
for project in "${PROJECTS[@]}"; do
  inv=$(proof_inventory "$project") || refuse "could not list Docker resources of $project"
  [ -z "$inv" ] || while read -r kind id; do resources+=("$project $kind $id"); done <<< "$inv"
done

echo "This removes:"
for r in "${resources[@]}"; do echo "  Docker ${r#* } (compose project ${r%% *})"; done
[ -d "$STAGING" ] && echo "  $STAGING (synthetic staging: its database, keys and checkout)"
[ -d "$PROOF" ] && echo "  every entry of $PROOF except prove.lock"
read -r -p "Type 'reset' to go on (anything else changes nothing): " answer
[ "$answer" = reset ] || { echo "Nothing changed."; exit 1; }
sudo -v || exit 1

failed=0
for r in "${resources[@]}"; do
  read -r project kind id <<< "$r"
  [ "$kind" = network ] && [ "$id" = runout-net ] && continue
  case "$kind" in
    container) label=$(local_docker container inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$id") ;;
    volume|network) label=$(local_docker "$kind" inspect --format '{{index .Labels "com.docker.compose.project"}}' "$id") ;;
    *) failed=1; continue ;;
  esac
  [ "$label" = "$project" ] || { echo "kept $kind $id: its label is not $project"; failed=1; continue; }
  if [ "$kind" = container ]; then local_docker container rm -f "$id" > /dev/null || failed=1
  else local_docker "$kind" rm "$id" > /dev/null || failed=1; fi
done
for project in "${PROJECTS[@]}"; do
  [ -z "$(proof_inventory "$project")" ] || { echo "Docker resources of $project remain"; failed=1; }
done

if [ -f "$PROOF/project.journal" ]; then
  read -r _ name id _ < "$PROOF/project.journal"
  echo "Delete the Railway project $name (ID $id) in the Railway dashboard (Project → Settings → Danger) if it still exists."
fi

# Re-checked immediately before removal: still plain directories on the same filesystem, no mount below.
if [ "$failed" = 0 ] && [ -d "$STAGING" ]; then
  local_path "$STAGING" "$STAGING" && sudo -n rm -rf --one-file-system -- "$STAGING" || failed=1
fi
if [ "$failed" = 0 ] && [ -d "$PROOF" ]; then
  local_path "$PROOF" "$PROOF" || failed=1
  while IFS= read -r -d '' p; do
    [ "$failed" = 0 ] || break
    [ "${p#"$PROOF/"}" = prove.lock ] && continue
    sudo -n rm -rf --one-file-system -- "$p" || failed=1
  done < <(find "$PROOF" -mindepth 1 -maxdepth 1 -print0)
fi
if [ "$failed" = 0 ]; then
  echo "Reset done: $(ls -A "$PROOF" 2> /dev/null | tr '\n' ' ')"
else
  echo "Reset incomplete: see the lines above. Nothing outside the rehearsal was touched."
  exit 1
fi
