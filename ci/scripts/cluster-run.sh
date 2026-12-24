#!/usr/bin/env bash
# =============================================================================
# cluster-run.sh – E1: run cluster steps while holding the cluster lock (ci/scripts/cluster-lock.sh).
#
#   0. preflight: kubectl, helm4, helm, jq and the kubeconfig must be there (else exit 2, lock not touched)
#   1. take the lock (waits while another run holds it; stops at once if the lock is BROKEN)
#   2. keep it alive (heartbeat in the background, every LOCK_RENEW_SECONDS)
#   3. run the steps in order: they all run even if one fails (each writes its own JUnit report)
#   4. stop the heartbeat, release the lock – also when a step fails or the run is aborted (Jenkins "Abort")
#   5. if the heartbeat lost the lock on the way, say so: another run may have used the cluster at the same time,
#      so this run's cluster results are NOT trustworthy (red); the remaining steps are not run
#   Abort in the middle of a step that CHANGES the cluster (all steps except the read-only ones): the cluster may be
#   half-changed, so the lock is marked BROKEN instead of released – no run starts until a human checked the cluster.
#
# Usage (inside the CI tool image, KUBECONFIG set):   LOCK_HOLDER=<who> ci/scripts/cluster-run.sh <step>...
#   steps: check     ci/scripts/cluster-check.sh – read-only smoke check + baseline (E1)
#          agents    ci/scripts/cluster-agents.sh before – read-only: are the agents enrolled at Uptycs, did the chart's
#                    settings reach the nodes, are the switched-on features active (known QA problems: KNOWN, not red).
#                    For a run WITHOUT upgrade; the upgrade step runs these checks itself (before / after upgrade /
#                    after rollback), so "check agents upgrade" is refused.
#          upgrade   ci/scripts/cluster-upgrade.sh – upgrade the installed releases to the workspace charts, check,
#                    always roll back (E3). Runs only if every earlier step passed. If it ends with exit 4 (a release
#                    is NOT back at its baseline) the lock is marked BROKEN and the remaining steps do not run.
#
# Environment: LOCK_HOLDER (required, unique per run, e.g. jenkins:helm-pr-checks#123), LOCK_INFO (e.g. build URL),
#   all LOCK_* of cluster-lock.sh, RESULTS_DIR (ci-results). Report: $RESULTS_DIR/junit-cluster-lock.xml
# Exit codes: 0 all good · 1 a step failed, the cluster stayed busy, or aborted · 2 usage, or preflight failed (tool or
#             kubeconfig missing – the lock is not touched) · 3 cluster API unreachable ·
#             4 lock is BROKEN (a human must check the cluster) · 5 lock lost during the run (results not trustworthy)
# =============================================================================
set -uo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
LOCK=${CLUSTER_LOCK:-$DIR/cluster-lock.sh}        # tests replace these with stand-ins
CHECK=${CLUSTER_CHECK:-$DIR/cluster-check.sh}
UPGRADE=${CLUSTER_UPGRADE:-$DIR/cluster-upgrade.sh}
AGENTS=${CLUSTER_AGENTS:-$DIR/cluster-agents.sh}
RESULTS_DIR=${RESULTS_DIR:-ci-results}
READ_ONLY_STEPS=${CLUSTER_READ_ONLY_STEPS-" check agents "}   # tests set "" to test the BROKEN-on-abort path
CLASS=cluster.lock
# shellcheck source=lib/junit.sh
. "$DIR/lib/junit.sh"
usage() { sed -n '/^# Usage/,/^# Environment/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }

[ $# -gt 0 ] || usage
for s in "$@"; do case $s in check|agents|upgrade) ;; *) echo "ERROR: unknown step '$s'" >&2; usage ;; esac; done
if [[ " $* " == *" agents "* && " $* " == *" upgrade "* ]]; then
  echo "ERROR: steps 'agents' and 'upgrade' together – the upgrade step runs the agent checks itself (before / after upgrade / after rollback)" >&2; exit 2
fi
[ -n "${LOCK_HOLDER:-}" ] || { echo "ERROR: LOCK_HOLDER is not set (who is running, e.g. jenkins:<job>#<build>)" >&2; exit 2; }

mkdir -p "$RESULTS_DIR"
junit_open "$RESULTS_DIR/junit-cluster-lock.xml" "cluster-lock"

# 0. preflight: the tools and the kubeconfig must be there BEFORE the lock is touched – an old tool image (1.0 has no
#    kubectl/helm4) or a missing Jenkins credential would otherwise fail later with an unclear message.
TOOLS=${CLUSTER_TOOLS:-"${KUBECTL:-kubectl} ${HELM4:-helm4} ${HELM3:-helm} jq"}   # tests set CLUSTER_TOOLS
PRE=""
for tool in $TOOLS; do
  command -v "$tool" >/dev/null 2>&1 || PRE+="  - '$tool' not found: use the CI tool image 1.1 or newer (TOOL_IMAGE; ci/tool-image/)"$'\n'
done
if [ -n "${KUBECONFIG:-}" ]; then
  IFS=: read -ra KCS <<<"$KUBECONFIG"
  for kc in "${KCS[@]}"; do
    [ -z "$kc" ] && continue
    if [ ! -f "$kc" ] || [ ! -r "$kc" ]; then PRE+="  - KUBECONFIG file '$kc' does not exist or cannot be read"$'\n'
    elif [ ! -s "$kc" ]; then PRE+="  - KUBECONFIG file '$kc' is empty"$'\n'; fi
  done
elif [ ! -r "${HOME:-/}/.kube/config" ]; then
  PRE+="  - no kubeconfig: KUBECONFIG is not set and ${HOME:-/}/.kube/config cannot be read"$'\n'
fi
if [ -n "$PRE" ]; then
  junit_fail "$CLASS" "preflight: tools and kubeconfig" "the run cannot start – tools or kubeconfig missing" \
"$PRE
In Jenkins the kubeconfig comes from the credential 'qa-cluster-kubeconfig' (Secret file, see ci/JENKINS_SETUP.md).
Repro: command -v kubectl helm4 helm jq; echo \$KUBECONFIG"
  for s in "$@"; do junit_skip "$CLASS" "step $s" "preflight failed – the step did not run"; done
  junit_close
  printf 'ERROR: preflight failed – the cluster lock was not touched, no cluster step ran:\n%s' "$PRE" >&2
  exit 2
fi
junit_pass "$CLASS" "preflight: tools and kubeconfig"

TMP=$(mktemp -d)
export LOCK_LOST_FILE=$TMP/lost          # the heartbeat creates it when the lock is lost
ACQUIRED=0; DONE=0; BROKEN=0; HB=""; CHILD=""; STEP=""; RC=0
worst() { [ "$1" -gt "$RC" ] && RC=$1; return 0; }   # keep the highest exit code

# run <cmd...>: in the background + wait, so an abort is handled AT ONCE (bash runs a trap only after a foreground
# command has ended – an acquire may wait 30 min). Output goes straight to ours.
run() { "$@" & CHILD=$!; wait "$CHILD"; local rc=$?; CHILD=""; return "$rc"; }
stop_heartbeat() { [ -z "$HB" ] || { kill "$HB" 2>/dev/null; wait "$HB" 2>/dev/null; HB=""; }; }

# release (or keep, if lost) the lock and write the lock test cases; runs once
finish() {
  [ "$DONE" = 1 ] && return 0; DONE=1
  stop_heartbeat
  [ "$BROKEN" = 0 ] || return 0      # marked BROKEN on purpose: it must stay, nothing to release
  if [ "$ACQUIRED" = 1 ]; then
    if [ -f "$LOCK_LOST_FILE" ]; then
      junit_fail "$CLASS" "lock: held until the end of the run" "the cluster lock was LOST during the run – results are NOT trustworthy" \
"$(cat "$LOCK_LOST_FILE")
Another run may have used the cluster at the same time. Run again; if it repeats, check the network to the cluster.
Repro: ci/scripts/cluster-lock.sh status"
      echo "ERROR: the cluster lock was lost during the run – this run's cluster results are NOT trustworthy" >&2
      worst 5
    else
      junit_pass "$CLASS" "lock: held until the end of the run"
    fi
  fi
  # release frees the lock only if it is ours, so it is safe in every case – also after an abort while acquiring
  # (the killed acquire may have taken the lock just before)
  "$LOCK" release > "$TMP/release" 2>&1; local rc=$?; cat "$TMP/release"
  if [ "$ACQUIRED" = 1 ]; then
    if [ "$rc" = 0 ]; then junit_pass "$CLASS" "lock: released"
    else
      junit_fail "$CLASS" "lock: released" "could not release the cluster lock (exit $rc)" \
"$(cat "$TMP/release")
Other runs wait until the lock is STALE (LOCK_LEASE_SECONDS, default 5 min) and then take it over.
Repro: ci/scripts/cluster-lock.sh status"
      worst 1
    fi
  fi
}
bye() { junit_close; rm -rf "$TMP"; exit "$RC"; }

aborted() {
  trap '' TERM INT HUP
  [ -z "$CHILD" ] || { kill "$CHILD" 2>/dev/null; wait "$CHILD" 2>/dev/null; CHILD=""; }
  worst 1
  if [ "$ACQUIRED" = 0 ]; then
    echo "ABORTED while waiting for the cluster lock" >&2
    junit_fail "$CLASS" "lock: acquired" "run aborted while waiting for the cluster lock" "Repro: ci/scripts/cluster-lock.sh status"
  elif [ -n "$STEP" ] && [[ "$READ_ONLY_STEPS" != *" $STEP "* ]]; then
    echo "ABORTED during step '$STEP' – it changes the cluster and was stopped half-way: marking the lock BROKEN" >&2
    stop_heartbeat
    local brc
    "$LOCK" broken "run aborted during step '$STEP' (${LOCK_INFO:-$LOCK_HOLDER}) – check the cluster, then: cluster-lock.sh clear"; brc=$?
    if [ "$brc" = 0 ]; then
      junit_fail "$CLASS" "step $STEP" "run aborted during step '$STEP' – the cluster may be half-changed, lock marked BROKEN" \
        "No run starts until a human checked the cluster. Then: ci/scripts/cluster-lock.sh clear"
    else
      junit_fail "$CLASS" "step $STEP" "run aborted during step '$STEP' – the cluster may be half-changed, and marking the lock BROKEN FAILED (exit $brc)" \
"The lock stays held without heartbeat: after LOCK_LEASE_SECONDS another run may take it over and test a half-changed cluster.
Check the cluster NOW, e.g. ci/scripts/cluster-lock.sh status"
    fi
    BROKEN=1; worst 4
  else
    echo "ABORTED – releasing the cluster lock" >&2
    [ -z "$STEP" ] || junit_fail "$CLASS" "step $STEP" "run aborted during step '$STEP' (read-only – nothing to repair)" ""
  fi
  finish; bye
}
trap aborted TERM INT HUP

# 1. take the lock
run "$LOCK" acquire; arc=$?
if [ "$arc" != 0 ]; then
  case $arc in
    1) why="the cluster stayed busy (another run held the lock the whole wait)" ;;
    2) why="cluster-lock.sh acquire: usage error" ;;
    3) why="cannot talk to the cluster API" ;;
    4) why="the cluster lock is BROKEN: an earlier run left the cluster in a bad state – a human must check it" ;;
    *) why="cluster-lock.sh acquire failed (exit $arc)" ;;
  esac
  junit_fail "$CLASS" "lock: acquired" "$why" "Lock now (cluster-lock.sh status):
$("$LOCK" status 2>&1)
Repro: ci/scripts/cluster-lock.sh status"
  for s in "$@"; do junit_skip "$CLASS" "step $s" "the cluster lock was not taken – the step did not run"; done
  echo "ERROR: $why – no cluster step ran" >&2
  RC=$arc; [ "$arc" -le 5 ] || RC=1
  bye
fi
ACQUIRED=1
junit_pass "$CLASS" "lock: acquired"

# 2. heartbeat (own process)
"$LOCK" heartbeat & HB=$!

# 3. steps (all of them; the worst exit code counts)
for s in "$@"; do
  if [ -f "$LOCK_LOST_FILE" ]; then   # going on could change the cluster under another run
    junit_skip "$CLASS" "step $s" "the cluster lock was lost – the step did not run"; continue
  fi
  if [ "$BROKEN" = 1 ]; then
    junit_skip "$CLASS" "step $s" "an earlier step left the cluster changed (lock BROKEN) – the step did not run"; continue
  fi
  if [ "$s" = upgrade ] && [ "$RC" != 0 ]; then   # never change a cluster whose state is not known to be good
    junit_skip "$CLASS" "step $s" "an earlier step failed – the cluster is not in a known-good state, nothing was upgraded"
    echo "== step $s: SKIPPED – an earlier step failed, nothing is upgraded"; continue
  fi
  echo "== step $s"
  STEP=$s
  case $s in check) run "$CHECK"; src=$? ;; agents) run "$AGENTS" before; src=$? ;; upgrade) run "$UPGRADE"; src=$? ;; esac
  STEP=""
  if [ "$src" = 0 ]; then junit_pass "$CLASS" "step $s"
  else junit_fail "$CLASS" "step $s" "step '$s' failed (exit $src) – its own report (junit-cluster-$s*.xml) has the details" ""; fi
  worst "$src"
  # exit 4 from a step that changes the cluster = it says the cluster is NOT back where it was: keep everyone out
  if [ "$src" = 4 ] && [[ "$READ_ONLY_STEPS" != *" $s "* ]]; then
    echo "ERROR: step '$s' left the cluster changed – marking the lock BROKEN (a human must check the cluster)" >&2
    stop_heartbeat
    "$LOCK" broken "step '$s' left the cluster changed (${LOCK_INFO:-$LOCK_HOLDER}) – check the cluster, then: cluster-lock.sh clear"; brc=$?
    if [ "$brc" = 0 ]; then
      junit_fail "$CLASS" "lock: marked BROKEN" "step '$s' left the cluster changed – lock marked BROKEN, no run starts until a human checked the cluster" \
        "See the step's report (junit-cluster-$s.xml) for what is not back. Then: ci/scripts/cluster-lock.sh clear"
    else
      junit_fail "$CLASS" "lock: marked BROKEN" "step '$s' left the cluster changed, and marking the lock BROKEN FAILED (exit $brc)" \
"The lock stays held without heartbeat: after LOCK_LEASE_SECONDS another run may take it over and test a changed cluster.
Check the cluster NOW, e.g. ci/scripts/cluster-lock.sh status"
    fi
    BROKEN=1
  fi
done

# 4./5.
finish; bye
