#!/usr/bin/env bash
# =============================================================================
# pr-prove.sh – piece 8b: the Jenkins side of "a PR must PROVE its new behaviour". Runs after the Chart branch stage
# (the PR's combined charts are in charts/, main's commit in refs/chart-under-test/main).
#
#   validate   (CI tool image) ci/scripts/validate-tests.sh on main vs the PR with the PR's spec and its REVIEWED tests
#              ci/generated/pr-<N>/<chart>_test.yaml (each test names the spec line it proves: [spec <kind> <n>],
#              added by QA on review). Writes $RESULTS_DIR/validate/report.json (+ report.txt).
#   scenarios  (agent: bash, git, docker, kind – like fresh-install.sh) ci/scripts/cluster-scenarios.sh on main vs the
#              PR with ci/cluster-cases/pr-<N>/*.yaml. SCEN_ORIGIN from the "origin:" line of chart-under-test.txt;
#              no line = fork (fail closed: fork code never runs on a cluster). Writes cluster-scenarios.txt.
# When there is nothing to run, the reason goes to $RESULTS_DIR/validate/skipped.txt / cluster-scenarios-skipped.txt
# (ci/scripts/pr-report.sh shows it). PR number: CHART_BRANCH pr/<N>, else the spec's "pr:".
#
# Usage (repo root):  ci/scripts/pr-prove.sh validate|scenarios
# Env: CHART_BRANCH, SPEC_FILE, RESULTS_DIR (ci-results); VALIDATE (validate-tests.sh), SCENARIOS (cluster-scenarios.sh)
#      – tests point these at stand-ins.
# Exit: the tool's own code (0 proved · 1 failed · 3 gaps / only skipped or incomplete · 2 error), and
#       0 = nothing to prove (no chart change) · 3 = cannot prove (no spec, no reviewed tests) · 2 = usage / setup error
# =============================================================================
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
RD=${RESULTS_DIR:-ci-results}; CB=${CHART_BRANCH:-}; SF=${SPEC_FILE:-}
VALIDATE=${VALIDATE:-$HERE/validate-tests.sh}; SCENARIOS=${SCENARIOS:-$HERE/cluster-scenarios.sh}
MODE=${1:-}
case $MODE in validate|scenarios) ;; *) echo "Usage: $0 validate|scenarios" >&2; exit 2 ;; esac
[ $# -eq 1 ] || { echo "Usage: $0 validate|scenarios" >&2; exit 2; }
[ -f ci/values-profiles/profiles.yaml ] && [ -d .git ] || { echo "ERROR: run from the repo root of a git checkout" >&2; exit 2; }
mkdir -p "$RD"
if [ "$MODE" = validate ]; then OUTD=$RD/validate; rm -rf "$OUTD"; mkdir -p "$OUTD"; SKIP=$OUTD/skipped.txt
else rm -f "$RD/cluster-scenarios.txt" "$RD/cluster-scenarios-skipped.txt"; SKIP=$RD/cluster-scenarios-skipped.txt; fi
skip() { echo "$2" > "$SKIP"; echo "$MODE: $2"; exit "$1"; }

[ -n "$CB" ] || skip 0 "not a PR / branch build – nothing new to prove"
grep -q 'no chart file changed' "$RD/spec.log" 2>/dev/null && grep -q '^STAGE spec: PASSED' "$RD/spec.log" \
  && skip 0 "the PR changes no chart file – nothing new to prove"
PR=""
[[ "$CB" =~ ^pr/([0-9]+)$ ]] && PR=${BASH_REMATCH[1]}
if [ -z "$PR" ] && [ -n "$SF" ] && [ -f "$SF" ]; then PR=$(sed -nE 's/^pr: *"?([0-9]+)"?.*$/\1/p' "$SF" | head -1); fi
[ -n "$PR" ] || skip 3 "PR number unknown (CHART_BRANCH is not pr/<N> and no SPEC_FILE with pr:)"
git -c safe.directory="$PWD" rev-parse -q --verify refs/chart-under-test/main > /dev/null \
  || { echo "ERROR: refs/chart-under-test/main not found – run ci/scripts/use-chart-branch.sh first" >&2; echo "main's code not available (Chart branch stage did not run)" > "$SKIP"; exit 2; }

# main's chart code (+ our tests: existing tests are the same on both sides) in a work folder
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/main/charts"
# our tests read values profiles as ../../../ci/... – main's side needs the same ci/ (else every such test looks CHANGED)
ln -s "$PWD/ci" "$T/main/ci"
for d in charts/*/; do
  c=$(basename "$d")
  if git -c safe.directory="$PWD" cat-file -e "refs/chart-under-test/main:charts/$c/Chart.yaml" 2>/dev/null; then
    git -c safe.directory="$PWD" archive refs/chart-under-test/main -- "charts/$c" ":(exclude)charts/$c/tests" | tar -x -C "$T/main" || exit 2
    [ -d "charts/$c/tests" ] && cp -r "charts/$c/tests" "$T/main/charts/$c/"
  fi
done

if [ "$MODE" = validate ]; then
  [ -n "$SF" ] || skip 3 "no spec for PR $PR – the validator needs ci/specs/pr-$PR.yaml"
  [ -f "$SF" ] || skip 3 "spec $SF not found"
  ARGS=()
  for f in ci/generated/pr-"$PR"/*_test.yaml; do
    [ -f "$f" ] || continue
    c=$(basename "$f" _test.yaml)
    [ -d "charts/$c" ] || { echo "ERROR: $f is for chart '$c', which does not exist" >&2; echo "reviewed test $f names an unknown chart '$c'" > "$SKIP"; exit 2; }
    ARGS+=("$c:$f")
  done
  [ ${#ARGS[@]} -gt 0 ] || skip 3 "no reviewed tests for PR $PR yet: review the Generate draft, tag each test with its spec line [spec <kind> <n>], commit it as ci/generated/pr-$PR/<chart>_test.yaml"
  echo "validate: PR $PR, spec $SF, tests: ${ARGS[*]}"
  VALIDATE_OUT=$OUTD "$VALIDATE" "$T/main" "$PWD" "$SF" "${ARGS[@]}"; rc=$?
  [ -f "$OUTD/report.json" ] || { echo "validator wrote no report (exit $rc)" > "$SKIP"; [ "$rc" = 0 ] && rc=2; }
  exit "$rc"
fi

# scenarios
FILES=(); for f in ci/cluster-cases/pr-"$PR"/*.yaml; do [ -f "$f" ] && FILES+=("$f"); done
[ ${#FILES[@]} -gt 0 ] || skip 0 "no cluster scenarios for PR $PR (ci/cluster-cases/pr-$PR/)"
ORIGIN=$(sed -nE 's/^  origin: +(upstream|fork) .*/\1/p' "$RD/chart-under-test.txt" 2>/dev/null | head -1)
[ -n "$ORIGIN" ] || { ORIGIN=fork; echo "scenarios: no 'origin:' line in $RD/chart-under-test.txt – treated as fork (nothing runs on a cluster)"; }
echo "scenarios: PR $PR, origin $ORIGIN, ${#FILES[@]} scenario file(s)"
mkdir -p "$T/pr"; cp -r charts "$T/pr/"
SCEN_ORIGIN=$ORIGIN RESULTS_DIR=$RD "$SCENARIOS" "$T/main" "$T/pr" "${FILES[@]}"; rc=$?
[ -f "$RD/cluster-scenarios.txt" ] || { echo "cluster scenarios wrote no summary (exit $rc)" > "$SKIP"; [ "$rc" = 0 ] && rc=2; }
exit "$rc"
