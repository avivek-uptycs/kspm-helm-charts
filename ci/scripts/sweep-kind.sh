#!/usr/bin/env bash
# =============================================================================
# sweep-kind.sh – E5: remove OLD throwaway kind clusters of the Fresh install tests that nobody deleted.
#
# fresh-install.sh deletes its clusters itself, and the Jenkinsfile's finally block removes this build's clusters
# after an abort or timeout. Neither runs when the agent or Jenkins dies in the middle of a build: those kind node
# containers (and their /var volumes, ~1 GB each) would stay on the agent forever and restart with Docker.
# This script runs at the start of every build and removes them.
#
# A cluster is removed only when ALL of these hold:
#   - its node containers carry kind's label io.x-k8s.kind.cluster (made by kind, not some other container)
#   - the cluster name (label value) AND every container name start with the SAME prefix: "helm-e2-" (made by
#     fresh-install.sh) or "helm-sc-" (made by cluster-scenarios.sh, piece 8b; stage limit 60 min, like Fresh install)
#     or "helm-um-" (made by upgrade-matrix.sh, H4: Helm-automation helm-um-b<build>-, Helm-regression helm-um-n<build>-;
#     stage limit 120 min) or "helm-cf-" (made by cluster-features.sh, helm-cf-b<build>-; stage limit 90 min)
#   - EVERY node container of the cluster was created more than SWEEP_HOURS ago (default 6)
# Why age and not "not my build": builds may run at the same time. A live cluster is at most ~65 min old (Fresh install
# stage limit 60 min + 5 min finally) and a whole build stops after 5 h, so a cluster older than 6 h belongs to no
# running build – even if a stage timer did not fire (e.g. after a Jenkins restart).
# Removal: docker rm -f -v (-v: the node's unnamed /var volume too – what "kind delete" does; proven in E5).
#
# Safe by default: any doubt -> the cluster is KEPT (creation time unreadable or in the future, docker inspect fails).
# Never fails the build: problems are printed as WARNING and the exit code is 0. Only wrong usage exits 2.
#
# Usage (from anywhere, on the machine that runs the kind clusters – NOT in the tool image):
#   ci/scripts/sweep-kind.sh
# Settings (environment):
#   SWEEP_HOURS         6     minimum age in whole hours; less than 2 is refused (would hit live clusters) -> nothing removed
#   SWEEP_DRY_RUN       0     1 = only print what would be removed
#   SWEEP_CALL_TIMEOUT  60    seconds for each docker call
#   DOCKER              docker   the docker command (tests use a fake)
#   SWEEP_NOW           (now) "now" in epoch seconds – for tests and the laptop proof only
# Note: FRESH_KEEP=1 debugging clusters on a Jenkins agent are removed too once they are older than SWEEP_HOURS.
# =============================================================================
set -uo pipefail

PREFIXES="helm-e2- helm-sc- helm-um- helm-cf-"
pfx() { local p; for p in $PREFIXES; do [[ "$1" == "$p"* ]] && { echo "$p"; return 0; }; done; return 1; }
LABEL=io.x-k8s.kind.cluster
DOCKER=${DOCKER:-docker}
HOURS=${SWEEP_HOURS:-6}
DRY=${SWEEP_DRY_RUN:-0}
CT=${SWEEP_CALL_TIMEOUT:-60}

say()  { echo "sweep: $*"; }
warn() { echo "sweep: WARNING: $*"; }
d()    { timeout "$CT" "$DOCKER" "$@"; }

if [ $# -gt 0 ]; then
  echo "usage: $0   (no arguments; settings via SWEEP_HOURS, SWEEP_DRY_RUN – see the header)" >&2; exit 2
fi
if ! [[ "$HOURS" =~ ^[0-9]+$ ]] || [ "$((10#$HOURS))" -lt 2 ]; then
  warn "SWEEP_HOURS='$HOURS' is not a whole number of at least 2 – nothing removed (a smaller age could hit a running build)"
  exit 0
fi
HOURS=$((10#$HOURS)); MIN_AGE=$((HOURS * 3600))
NOW=${SWEEP_NOW:-$(date -u +%s)}
[[ "$NOW" =~ ^[0-9]+$ ]] || { warn "SWEEP_NOW='$NOW' is not epoch seconds – nothing removed"; exit 0; }

if ! d info >/dev/null 2>&1; then warn "Docker is not reachable ('$DOCKER info' failed) – nothing swept"; exit 0; fi

# created_epoch <container id>: creation time in epoch seconds, empty when unknown
created_epoch() {
  local c; c=$(d inspect -f '{{.Created}}' "$1" 2>/dev/null) || return 0
  # Docker gives UTC RFC 3339, e.g. 2026-12-15T10:00:00.123456789Z -> "2026-12-15 10:00:00" (GNU and BusyBox date)
  [[ "$c" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})T([0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?Z$ ]] || return 0
  date -u -d "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}" +%s 2>/dev/null || true
}

if ! LIST=$(d ps -a --filter "label=$LABEL" --format "{{.ID}} {{.Names}} {{.Label \"$LABEL\"}}" 2>/dev/null); then
  warn "could not list kind containers ('$DOCKER ps' failed) – nothing swept"; exit 0
fi

# group containers by cluster; keep only clusters whose name AND every container name start with helm-e2-
declare -A IDS=() BAD=() PFX=()
ORDER=()
while read -r id name cl; do
  [ -n "${id:-}" ] || continue
  p=$(pfx "${cl:-}") || continue
  [ -n "${IDS[$cl]+x}" ] || ORDER+=("$cl")
  IDS[$cl]+="$id:$name "; PFX[$cl]=$p
  [[ "$name" == "$p"* ]] || BAD[$cl]=1
done <<<"$LIST"

REMOVED=0; KEPT=0
for cl in "${ORDER[@]}"; do
  if [ -n "${BAD[$cl]+x}" ]; then
    warn "kept $cl: a container of it is not named ${PFX[$cl]}* (not made by fresh-install.sh / cluster-scenarios.sh?)"; KEPT=$((KEPT + 1)); continue
  fi
  ids=(); youngest=""; why=""
  for pair in ${IDS[$cl]}; do
    id=${pair%%:*}; ids+=("$id")
    t=$(created_epoch "$id")
    if [ -z "$t" ]; then why="creation time of container ${pair#*:} unknown"; break; fi
    if [ "$t" -gt "$NOW" ]; then why="container ${pair#*:} was created in the future (clock?)"; break; fi
    age=$((NOW - t))
    if [ -z "$youngest" ] || [ "$age" -lt "$youngest" ]; then youngest=$age; fi
  done
  if [ -n "$why" ]; then warn "kept $cl: $why"; KEPT=$((KEPT + 1)); continue; fi
  agetxt="$((youngest / 3600)) h $(((youngest % 3600) / 60)) min"
  if [ "$youngest" -le "$MIN_AGE" ]; then
    say "kept $cl (age $agetxt, not older than $HOURS h – may belong to a running build)"; KEPT=$((KEPT + 1)); continue
  fi
  if [ "$DRY" = 1 ]; then
    say "would remove $cl (age $agetxt, ${#ids[@]} container(s)) – SWEEP_DRY_RUN=1"; continue
  fi
  if d rm -f -v "${ids[@]}" >/dev/null 2>&1; then
    say "removed $cl (age $agetxt, ${#ids[@]} container(s) + their volumes)"; REMOVED=$((REMOVED + 1))
  else
    warn "could not remove $cl ('$DOCKER rm -f -v' failed) – try again next build"; KEPT=$((KEPT + 1))
  fi
done

if [ ${#ORDER[@]} -eq 0 ]; then say "nothing to sweep (no helm-e2-* / helm-sc-* / helm-um-* kind clusters)"
else say "done: $REMOVED removed, $KEPT kept (minimum age $HOURS h)"; fi
exit 0
