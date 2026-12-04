#!/usr/bin/env bash
# =============================================================================
# check-catalog.sh – D1: keep the feature catalog (ci/features/catalog.yaml) honest and show test gaps.
#
# Usage (from the repo root, inside the CI tool image):
#   ci/scripts/check-catalog.sh
#
# Checks – any failure exits 1:
#   1. catalog is valid YAML; every feature has id, chart, title, values, prs, tests, profiles, gaps;
#      ids are unique; chart is k8sosquery or kubequery
#   2. every "tests:" entry points to an existing test file and its text matches at least one test name
#      (so renaming or deleting a test can never silently leave a feature uncovered)
#   3. every "profiles:" entry is a real values profile of that chart (ci/values-profiles/profiles.yaml)
#   4. every PR merged to MAIN_REF is in the catalog (a feature's prs: or not_features), and every PR
#      number in the catalog really is on MAIN_REF (catches typos)
# Report – never fails the run:
#   coverage of each feature, computed from the tests (not typed by hand):
#     unit      at least one active unit test checks it (known-bug tests are skipped, so they don't count)
#     snapshot  no unit test, but a values profile snapshot shows it
#     none      nothing checks it -> gap
#
# Env:  MAIN_REF   branch whose PRs must all be catalogued (default origin/main)
#       CATALOG    catalog file (default ci/features/catalog.yaml)
#       JUNIT_FILE write a JUnit report (C4); features with coverage "none" are reported as skipped
# Exit codes: 0 = catalog correct, 1 = catalog wrong, 2 = usage / setup error.
# =============================================================================
set -uo pipefail

CATALOG=${CATALOG:-ci/features/catalog.yaml}
MAIN_REF=${MAIN_REF:-origin/main}
PROFILES=ci/values-profiles/profiles.yaml
CHARTS="k8sosquery kubequery"
# shellcheck source=lib/junit.sh
. "$(dirname "$0")/lib/junit.sh"

[ $# -eq 0 ] || { echo "Usage: $0   (no arguments; env MAIN_REF, CATALOG, JUNIT_FILE)" >&2; exit 2; }
[ -f "$PROFILES" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
[ -f "$CATALOG" ]  || { echo "ERROR: catalog $CATALOG not found" >&2; exit 2; }

RC=0
junit_open "${JUNIT_FILE:-}" "catalog"
bad()  { echo "FAIL  $1"; [ -n "${2:-}" ] && echo "      fix: $2"; junit_fail "catalog.check" "$1" "$1" "${2:-}"; RC=1; }
good() { echo "ok    $1"; junit_pass "catalog.check" "$1"; }
finish() { junit_close; exit "$RC"; }

# ---------------------------------------------------------------- 1. shape ---
if ! yq -e '.features | length > 0' "$CATALOG" >/dev/null 2>&1; then
  bad "catalog is not valid YAML or has no features" "yq '.features' $CATALOG"; finish
fi
NFEAT=$(yq '.features | length' "$CATALOG")
missing=$(yq -r '.features[] | select((has("id") and has("chart") and has("title") and has("values")
                  and has("prs") and has("tests") and has("profiles") and has("gaps")) | not)
                  | (.id // "(feature without id)")' "$CATALOG")
if [ -n "$missing" ]; then
  bad "features with missing fields: $(echo $missing)" "every feature needs id, chart, title, values, prs, tests, profiles, gaps (use [] when empty)"
fi
dups=$(yq -r '.features[].id' "$CATALOG" | sort | uniq -d)
[ -z "$dups" ] || bad "duplicate feature ids: $(echo $dups)" "every id must be unique"
badchart=$(yq -r '.features[] | select(.chart != "k8sosquery" and .chart != "kubequery") | .id' "$CATALOG")
[ -z "$badchart" ] || bad "unknown chart in: $(echo $badchart)" "chart must be k8sosquery or kubequery"
badid=$(yq -r '.features[] | .chart as $c | select((.id | test("^" + $c + "[.][a-z0-9-]+$")) | not) | .id' "$CATALOG")
[ -z "$badid" ] || bad "id must be <chart>.<lower-case-name>: $(echo $badid)" "e.g. k8sosquery.node-groups"
[ "$RC" = 0 ] && good "catalog has $NFEAT features, all fields present, ids unique"

# ------------------------------------------------- 2. tests entries are real ---
declare -A ACTIVE=()    # feature id -> number of active (non-known-bug) unit tests that match
names_of() { grep -E '^[[:space:]]*- it:' "$1" | sed -E 's/^[[:space:]]*- it:[[:space:]]*//; s/^"//; s/"[[:space:]]*$//'; }
bad_tests=0
while IFS=$'\t' read -r id chart file match; do
  [ -n "$id" ] || continue
  path="charts/$chart/tests/$file"
  if [ ! -f "$path" ]; then
    bad "$id: test file $path does not exist" "fix 'file:' in $CATALOG"; bad_tests=1; continue
  fi
  n=$(names_of "$path" | grep -cF -- "$match")
  if [ "$n" = 0 ]; then
    bad "$id: no test in $path has '$match' in its name" "a test was renamed or deleted – update 'match:' or add the test"; bad_tests=1; continue
  fi
  [ "$file" = known_bugs_test.yaml ] || ACTIVE[$id]=$(( ${ACTIVE[$id]:-0} + n ))
done < <(yq -r '.features[] | .id as $id | .chart as $c | (.tests // [])[] | [$id, $c, .file, .match] | @tsv' "$CATALOG")
[ "$bad_tests" = 0 ] && good "every tests: entry matches at least one unit test"

# --------------------------------------------------- 3. profiles are real ---
bad_prof=0
while IFS=$'\t' read -r id chart prof; do
  [ -n "$id" ] || continue
  if ! yq -e ".\"$chart\".profiles[] | select(.name == \"$prof\")" "$PROFILES" >/dev/null 2>&1; then
    bad "$id: profile '$prof' does not exist for $chart" "see $PROFILES"; bad_prof=1
  fi
done < <(yq -r '.features[] | .id as $id | .chart as $c | (.profiles // [])[] | [$id, $c, .] | @tsv' "$CATALOG")
[ "$bad_prof" = 0 ] && good "every profiles: entry is a real values profile"

# ------------------------------------------------ 4. every PR on main listed ---
if ! git -c safe.directory='*' rev-parse --verify -q "$MAIN_REF^{commit}" >/dev/null; then
  bad "branch $MAIN_REF not found – cannot list merged PRs" "git fetch origin main, or set MAIN_REF (e.g. MAIN_REF=upstream/main)"
else
  # PR numbers: "Merge pull request #N ..." (merge button) and "... (#N)" at the end (squash merge)
  on_main=$(git -c safe.directory='*' log "$MAIN_REF" --format=%s \
            | sed -nE 's/^Merge pull request #([0-9]+).*/\1/p; s/.*\(#([0-9]+)\)$/\1/p' | sort -un)
  in_cat=$( { yq -r '.features[].prs[]' "$CATALOG"; yq -r '(.not_features // [])[].pr' "$CATALOG"; } | sort -un)
  not_listed=$(comm -23 <(echo "$on_main") <(echo "$in_cat") | tr '\n' ' ')
  unknown=$(comm -13 <(echo "$on_main") <(echo "$in_cat") | tr '\n' ' ')
  if [ -n "${not_listed// }" ]; then
    bad "PRs merged to $MAIN_REF but missing from the catalog: ${not_listed% }" \
        "add each PR to the feature it changes (prs:) or to not_features with a reason"
  else
    good "every PR merged to $MAIN_REF is in the catalog ($(echo "$on_main" | grep -c .) PRs)"
  fi
  [ -z "${unknown// }" ] || bad "PR numbers in the catalog that are not on $MAIN_REF: ${unknown% }" "typo? check the PR number"
fi

# ------------------------------------------------------------ coverage report ---
echo
echo "Coverage by feature (unit = unit tests, snapshot = only seen in a profile snapshot, none = not checked):"
declare -A COUNT=([unit]=0 [snapshot]=0 [none]=0)
while IFS=$'\t' read -r id nprof ngaps; do
  [ -n "$id" ] || continue
  n=${ACTIVE[$id]:-0}
  if   [ "$n" -gt 0 ];    then cov=unit;     txt="unit ($n test$([ "$n" = 1 ] || echo s))"
  elif [ "$nprof" -gt 0 ]; then cov=snapshot; txt="snapshot only"
  else                          cov=none;     txt="NONE"
  fi
  COUNT[$cov]=$(( COUNT[$cov] + 1 ))
  printf '  %-40s %-18s %s\n' "$id" "$txt" "$([ "$ngaps" -gt 0 ] && echo "gaps: $ngaps")"
  if [ "$cov" = none ]; then
    junit_skip "catalog.coverage" "$id" "not checked by any test or profile – see gaps in $CATALOG"
  else
    junit_pass "catalog.coverage" "$id"
  fi
done < <(yq -r '.features[] | [.id, (.profiles // [] | length), (.gaps // [] | length)] | @tsv' "$CATALOG")

echo
echo "Known gaps (what is not checked yet):"
yq -r '.features[] | select((.gaps // []) | length > 0) | .id as $id | .gaps[] | "  " + $id + ": " + .' "$CATALOG"
echo
echo "Coverage: ${COUNT[unit]} unit, ${COUNT[snapshot]} snapshot only, ${COUNT[none]} none – of $NFEAT features"
if [ "$RC" = 0 ]; then echo "PASSED: catalog is complete and every test reference is real."
else echo "FAILED: fix the catalog lines marked FAIL above ($CATALOG)."; fi
finish
