#!/usr/bin/env bash
# =============================================================================
# ai-draft-cluster.sh – runs the cluster tests of the AI drafts that ai-draft-check.sh has just checked, on temporary
# kind clusters on THIS machine (Docker is needed, so it runs on the Jenkins agent itself, not in the tool image).
#
#   ai-draft-check.sh check / auto   (tool image)  format checked, charts + tests copied to .cache/ai-draft-check/cluster/
#   ai-draft-cluster.sh              (this one)    cluster-scenarios.sh per draft: must fail on main and pass on the PR
#   ai-draft-check.sh finish         (tool image)  adds the result to the draft's verdict
#
# Only drafts in .cache/ai-draft-check/cluster/todo are run; ai-draft-check.sh lists a draft there only when its PR is
# proven to come from uptycslabs. A test is data in a fixed format (ci/scripts/lib/scenario.sh), it cannot name a command
# to run. Never the QA cluster: cluster-scenarios.sh uses only the clusters it makes, and deletes them.
#
# Usage (repo root, on the agent):  ci/scripts/ai-draft-cluster.sh
# Output: ci-results/ai-draft-check/pr-<N>/cluster/{run.log,rc,cluster-scenarios.txt,junit-cluster-scenarios.xml}
# Env: CLUSTER_TIMEOUT (s per draft, default 2700) · CLUSTER_TOTAL (s for all drafts, default 5400; drafts that no longer
#      fit are not run: "stopped at the time limit") · RUN_ID (names the clusters helm-sc-<RUN_ID>-<N>-…) · RESULTS_DIR ·
#      SCENARIOS (cluster-scenarios.sh; tests use a stand-in)
# Exit: 0 every listed draft has an rc file (whatever the verdict – "finish" reads it) · 2 usage / nothing listed
# =============================================================================
set -uo pipefail
[ $# = 0 ] || { sed -n '/^# Usage/,/^# Exit/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
IN=$PWD/.cache/ai-draft-check/cluster
OUT=${RESULTS_DIR:-ci-results}; case $OUT in /*) ;; *) OUT=$PWD/$OUT ;; esac; OUT+=/ai-draft-check
SCENARIOS=${SCENARIOS:-$(cd "$(dirname "$0")" && pwd)/cluster-scenarios.sh}
ONE=${CLUSTER_TIMEOUT:-2700}; TOTAL=${CLUSTER_TOTAL:-5400}; ID=${RUN_ID:-d$$}
for v in "$ONE" "$TOTAL"; do [[ "$v" =~ ^[1-9][0-9]{0,4}$ ]] || { echo "ERROR: CLUSTER_TIMEOUT / CLUSTER_TOTAL must be 1-99999 seconds, got '$v'" >&2; exit 2; }; done
[ -s "$IN/todo" ] || { echo "ERROR: no cluster tests listed in $IN/todo" >&2; exit 2; }
while read -r n <&3; do
  [[ "$n" =~ ^[1-9][0-9]{0,5}$ ]] || { echo "ERROR: unexpected line in $IN/todo: '${n:0:40}'" >&2; exit 2; }
  o=$OUT/pr-$n/cluster; mkdir -p "$o" || exit 2; rm -f "$o/rc" "$o/cluster-scenarios.txt"
  left=$((TOTAL - SECONDS)); [ "$left" -le "$ONE" ] || left=$ONE
  if [ "$left" -le 0 ]; then echo 124 > "$o/rc"; echo "== PR #$n: cluster tests not started, the time for all drafts is used up"; continue; fi
  echo "== PR #$n: cluster tests on temporary clusters (at most $((left / 60)) min)"
  SCEN_ORIGIN=upstream RUN_ID=$ID-$n RESULTS_DIR=$o timeout -k 120 "$left" "$SCENARIOS" "$IN/pr-$n/main" "$IN/pr-$n/pr" "$IN/pr-$n/cases"/*.yaml > "$o/run.log" 2>&1
  rc=$?; echo "$rc" > "$o/rc"
  if [ -f "$o/cluster-scenarios.txt" ]; then cat "$o/cluster-scenarios.txt"; else tail -20 "$o/run.log"; fi
  echo "== PR #$n: cluster tests ended (exit $rc)"
done 3< "$IN/todo"
exit 0
