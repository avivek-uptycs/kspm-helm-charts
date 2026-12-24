#!/usr/bin/env bash
# =============================================================================
# origin-gate.sh – may the code under test run on a REAL cluster? (review finding C1, 2026-12-19)
#
# These Jenkins steps put the chart code of this build on a real cluster with real power:
#   fresh-install   ci/scripts/fresh-install.sh: installs the charts on kind clusters on the Jenkins agent (kind nodes
#                   are privileged containers on the agent's Docker; the chart decides which images run there)
#   upgrade         ci/scripts/cluster-upgrade.sh: helm upgrade of the shared QA cluster's releases, cluster-admin
#   upgrade-matrix  ci/scripts/upgrade-matrix.sh (H4): released versions upgraded to this build on kind clusters on the
#                   agent – same power as fresh-install
#   cluster-features ci/scripts/cluster-features.sh: customer options on kind clusters on the agent – same power
# Cluster scenarios already refuse code that is not proven to come from uptycslabs (pr-prove.sh / cluster-scenarios.sh,
# "origin" line of ci-results/chart-under-test.txt). This gate applies the SAME rule to the steps above:
#   CHART_BRANCH empty          -> ALLOWED: the charts of helm-automation itself (our own, reviewed branch)
#   CHART_BRANCH set            -> ALLOWED only when ci-results/chart-under-test.txt (written by use-chart-branch.sh in
#                                  THIS build – the Tool image stage removes ci-results/ first) names this same branch / PR
#                                  AND says "origin: upstream". Anything else is REFUSED (fail closed): origin fork, no
#                                  origin line, file missing, file for another branch / PR, unreadable.
# The read-only QA cluster check (cluster-check.sh) installs nothing, so it is never gated.
#
# Usage (repo root, on the agent: bash, sed):   ci/scripts/origin-gate.sh fresh-install|upgrade|upgrade-matrix|cluster-features
# Env: CHART_BRANCH, RESULTS_DIR (ci-results)
# Output: one line "ALLOWED: …" or "REFUSED: …"; when refused also $RESULTS_DIR/<step>-refused.txt (the reason, one
#         line) – ci/scripts/pr-report.sh shows it (INCOMPLETE: the asked-for test did not run).
# Exit: 0 allowed · 3 refused · 2 usage error
# =============================================================================
set -uo pipefail
RD=${RESULTS_DIR:-ci-results}
CB=${CHART_BRANCH:-}

[ $# -eq 1 ] && [[ "$1" =~ ^(fresh-install|upgrade|upgrade-matrix|cluster-features)$ ]] || { echo "Usage: $0 fresh-install|upgrade|upgrade-matrix|cluster-features" >&2; exit 2; }
STEP=$1
refuse() {
  local why="$STEP refused: $1 – fork / unproven code never runs on a real cluster (only uptycslabs branches and PRs)"
  mkdir -p "$RD" && printf '%s\n' "$why" > "$RD/$STEP-refused.txt"
  echo "REFUSED: $why"; exit 3
}

if [ -z "$CB" ]; then echo "ALLOWED: $STEP – no CHART_BRANCH, the charts of helm-automation itself"; exit 0; fi

F="$RD/chart-under-test.txt"
[ -f "$F" ] || refuse "no $F (the Chart branch stage did not finish), so the code's origin is unknown"
S=$(cat "$F" 2>/dev/null) || refuse "$F cannot be read"

# the summary must be about THIS branch / PR (never trust a summary of something else)
if [[ "$CB" =~ ^pr/([1-9][0-9]*)$ ]]; then
  grep -qE "^  PR: +#${BASH_REMATCH[1]} " <<<"$S" || refuse "$F is not about $CB"
else
  grep -qF "  branch:  $CB @ " <<<"$S" || refuse "$F is not about branch $CB"
fi

ORIGINS=$(sed -nE 's/^  origin: +([a-z]+) .*/\1/p' <<<"$S")
case "$ORIGINS" in
  upstream) echo "ALLOWED: $STEP – $CB is proven to come from uptycslabs ($(sed -nE 's/^  origin: +upstream (.*)/\1/p' <<<"$S"))"; exit 0 ;;
  fork)     refuse "$CB is not proven to come from uptycslabs $(sed -nE 's/^  origin: +fork (.*)/\1/p' <<<"$S")" ;;
  "")       refuse "$F has no origin line" ;;
  *)        refuse "$F has an unexpected origin line: $(tr '\n' ' ' <<<"$ORIGINS")" ;;
esac
