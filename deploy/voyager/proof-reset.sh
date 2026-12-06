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
    # Never a dump or a manifest: a real backup can sit here for phase r. Those are removed by hand.
    target.conf|target.conf.tmp|rehearsal.result|offline.fp|stdin-probe.bin|stdout-probe.bin|final-source.fp) return 0 ;;
    cutover.state|cutover.state.lock|cutover.state.*|railway.fp|voyager.fp|credentials.json|railway-after.fp|voyager.counts|railway.counts|railway-again.counts|rollback-*.ndjson|rollback-*.ndjson.log) return 0 ;;
  esac
  return 1
}
staging_known() {
  case "$1" in
    state|state.tmp.*|compose.yaml|instance.env|runout.env|secrets|src|postgres|.docker-resources) return 0 ;;
  esac
  return 1
}

# Staging and Docker resources count as the rehearsal's only if the rehearsal recorded creating them: staging
# made by a standalone staging.sh (the owner's real Navidrome test) is never the reset's to remove.
GENERATION=$(sed -n 's/^generation=//p' "$PROOF/prove.state" 2> /dev/null | tail -n 1)
export PROOF_GENERATION=$GENERATION PROOF_PATH_ROOT=$PROOF
records() {
  case "$1" in
    runout-staging) echo "$STAGING/.docker-resources" ;;
    runout-proof) echo "$PROOF/voyager/.docker-resources" ;;
    runout-proof-offline) echo "$PROOF/offline/.docker-resources" ;;
  esac
}
scan() {
unexpected=()
if [ -d "$STAGING" ]; then
  [ -n "$GENERATION" ] && proof_path_owned "$STAGING" ||
    unexpected+=("$STAGING (not created by the recorded rehearsal: staging.sh's own staging is never reset)")
  ! grep -qx 's6=navidrome' "$STAGING/state" 2> /dev/null ||
    unexpected+=("$STAGING (holds a real Navidrome play)")
fi
for project in "${PROJECTS[@]}"; do
  inv=$(proof_inventory "$project") || { unexpected+=("Docker resources of $project (could not be listed)"); continue; }
  if [ -n "$inv" ]; then
    if ! { [ -n "$GENERATION" ] && [ -f "$(records "$project")" ] &&
      proof_owned_inventory "$project" "$(records "$project")" > /dev/null; }; then
      unexpected+=("Docker resources of $project not recorded by the rehearsal")
    fi
  fi
done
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
  echo "Nothing removed. Unrecognised or unowned entries (keep, move or remove them by hand, then run this again):"
  printf '  %s\n' "${unexpected[@]}"
  exit 2
fi
}
scan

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
scan   # again, right before anything is removed

failed=0
for r in "${resources[@]}"; do
  read -r project kind id <<< "$r"
  if [ "$kind" = network ]; then
    netname=$(local_docker network inspect --format '{{.Name}}' "$id") || { failed=1; continue; }
    [ "$netname" != runout-net ] || continue
  fi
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
  inv=$(proof_inventory "$project") && [ -z "$inv" ] || { echo "Docker resources of $project remain or could not be listed"; failed=1; }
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
    case "${p#"$PROOF/"}" in
      prove.lock) continue ;;
      migration)
        # Only the known files, one by one; then the directory if empty. Anything that arrived meanwhile stays.
        while IFS= read -r -d '' m; do
          migration_known "${m#"$p/"}" && [ -f "$m" ] && [ ! -L "$m" ] && rm -f -- "$m" || echo "kept $m"
        done < <(find "$p" -mindepth 1 -maxdepth 1 -print0)
        rmdir -- "$p" 2> /dev/null || echo "kept $p (not empty)"
        continue ;;
    esac
    sudo -n rm -rf --one-file-system -- "$p" || failed=1
  done < <(find "$PROOF" -mindepth 1 -maxdepth 1 -print0)
fi
if [ "$failed" = 0 ]; then
  echo "Reset done: $(ls -A "$PROOF" 2> /dev/null | tr '\n' ' ')"
else
  echo "Reset incomplete: see the lines above. Nothing outside the rehearsal was touched."
  exit 1
fi
