#!/usr/bin/env bash
# =============================================================================
# Proves the pr-prove tests can FAIL: breaks ci/scripts/pr-prove.sh on purpose, one
# rule at a time, in a COPY (the real files are never touched), and runs the tests that must notice it.
# Every break must be CAUGHT.
#
# Run (from the repo root, ~2 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/pr-prove_breaks.sh          # add a part of a break description to run only those
# =============================================================================
set -uo pipefail
TESTS=ci/scripts/tests/pr-prove_test.sh
[ -f ci/scripts/pr-prove.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
ONLY=${1:-}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()
# brk <what it breaks> <tests to run (name part)> pr-prove.sh <exact old text> <new text>
brk() {
  local what=$1 filter=$2 file=$3 old=$4 new=$5 src rest n=0
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  rm -rf "$TMP/s"; mkdir -p "$TMP/s"; cp ci/scripts/pr-prove.sh "$TMP/s/"
  src=$(<"ci/scripts/$file"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$TMP/s/$file"
  RUN_SCRIPT="$TMP/s/pr-prove.sh" timeout 900 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter': $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   ($(grep -m1 '^FAIL  ' "$TMP/out" | cut -c7-))"; CAUGHT=$((CAUGHT + 1)); fi
}
P=pr-prove.sh
brk "no CHART_BRANCH runs anyway" "no CHART_BRANCH -> exit 0, not run" $P '[ -n "$CB" ] || skip 0 "not a PR' '[ -n "x" ] || skip 0 "not a PR'
brk "tests/docs-only PR validated anyway" "changes no chart file" $P '&& skip 0 "the PR changes no chart file' '&& true "x'
brk "no spec = exit 0 (green)" "no SPEC_FILE" $P 'skip 3 "no spec for PR' 'skip 0 "no spec for PR'
brk "spec file existence not checked" "does not exist" $P '[ -f "$SF" ] || skip 3 "spec $SF not found"' ':'
brk "no reviewed tests = exit 0" "no reviewed tests" $P '[ ${#ARGS[@]} -gt 0 ] || skip 3' '[ ${#ARGS[@]} -gt 0 ] || skip 0'
brk "unknown chart in a test file accepted" "chart that does not exist" $P '[ -d "charts/$c" ] || {' '[ -n "x" ] || {'
brk "main side = PR code" "main (with our tests)" $P 'git -c safe.directory="$PWD" archive refs/chart-under-test/main -- "charts/$c"' 'git -c safe.directory="$PWD" archive HEAD -- "charts/$c"'
brk "main side without our tests" "main (with our tests)" $P '[ -d "charts/$c/tests" ] && cp -r "charts/$c/tests" "$T/main/charts/$c/"' ':'
brk "chart missing on main invented" "main (with our tests)" $P 'if git -c safe.directory="$PWD" cat-file -e "refs/chart-under-test/main:charts/$c/Chart.yaml" 2>/dev/null; then' 'if true; then mkdir -p "$T/main/charts/$c";'
brk "missing main ref ignored" "refs/chart-under-test/main missing" $P '|| { echo "ERROR: refs/chart-under-test/main not found' '|| true || { echo "x'
brk "validator exit code lost" "exit 1 / 3 / 2" $P '  exit "$rc"
fi' '  exit 0
fi'
brk "validator without report = green" "writes no report" $P '[ "$rc" = 0 ] && rc=2; }
  exit "$rc"
fi' 'true; }
  exit "$rc"
fi'
brk "old report.json kept" "old validate/report.json" $P 'OUTD=$RD/validate; rm -rf "$OUTD"; mkdir -p "$OUTD"' 'OUTD=$RD/validate; mkdir -p "$OUTD"'
brk "PR number not taken from the spec" "from the spec" $P 'PR=$(sed -nE' 'true || PR=$(sed -nE'
brk "missing origin = upstream" "no origin line" $P '[ -n "$ORIGIN" ] || { ORIGIN=fork;' '[ -n "$ORIGIN" ] || { ORIGIN=upstream;'
brk "any origin word accepted" "unknown origin word" $P "'s/^  origin: +(upstream|fork) .*/\\1/p'" "'s/^  origin: +([a-z]+) .*/\\1/p'"
brk "no scenarios = exit 3" "no ci/cluster-cases" $P 'skip 0 "no cluster scenarios for PR' 'skip 3 "no cluster scenarios for PR'
brk "scenario runner exit code lost" "runner exit 1 / 3 / 2" $P '[ "$rc" = 0 ] && rc=2; }
exit "$rc"' '[ "$rc" = 0 ] && rc=2; }
exit 0'
brk "scenarios without summary = green" "without a summary" $P '{ echo "cluster scenarios wrote no summary (exit $rc)" > "$SKIP"; [ "$rc" = 0 ] && rc=2; }' '{ echo "cluster scenarios wrote no summary (exit $rc)" > "$SKIP"; }'
brk "old scenario summary kept" "old cluster-scenarios.txt" $P 'else rm -f "$RD/cluster-scenarios.txt" "$RD/cluster-scenarios-skipped.txt";' 'else rm -f "$RD/cluster-scenarios-skipped.txt";'
brk "main side without ci/ (profiles unreachable)" "main (with our tests)" $P 'ln -s "$PWD/ci" "$T/main/ci"' ':'
brk "unknown mode accepted" "unknown or missing mode" $P 'case $MODE in validate|scenarios) ;; *)' 'case $MODE in *) ;; x)'

echo
echo "pr-prove breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
