#!/usr/bin/env bash
# =============================================================================
# pr-checks.sh – C1: the fast checks every chart PR must pass. The Jenkinsfile calls one stage at a
# time; developers run "all" on their laptop before pushing. Same script, same result everywhere.
#
# Usage (from the repo root, inside the CI tool image):
#   ci/scripts/pr-checks.sh all         # every stage; keeps going after a failure, summary at the end
#   ci/scripts/pr-checks.sh <stage>     # one stage: spec | lint | unit | snapshots | schemas | catalog | coverage | mutation
#
#   spec       ci/scripts/check-spec.sh $SPEC_FILE – D3: the PR spec (ci/specs/pr-<N>.yaml) is complete.
#              SPEC_FILE empty -> nothing to check: "spec" alone passes, "all" lists it as SKIPPED.
#              D6, CHART_BRANCH set: the branch's changed chart files (vs refs/chart-under-test/main; not tests/,
#              .helmignore, *.md) need a spec: none + SPEC_FILE empty -> INCOMPLETE (exit 3, Jenkins yellow: the
#              change's NEW behaviour is not tested yet – not a failure of the PR, but never a full pass; decision
#              2026-12-17, was FAILED); with SPEC_FILE its charts: must be exactly the changed charts (else FAILED);
#              no chart file changed -> passes without a spec.
#   generate   D4: with SPEC_FILE and no committed ci/generated/pr-<N>/ yet -> ci/scripts/generate-tests.sh writes a
#              DRAFT to $RESULTS_DIR/generated/pr-<N>/ (+ marker file NEEDS_REVIEW: Jenkins turns yellow) for QA to
#              review and commit. Already committed -> nothing to do. SPEC_FILE empty -> SKIPPED like spec.
#   unit       ... with SPEC_FILE, the committed ci/generated/pr-<N>/<chart>_test.yaml run too (copied into the
#              chart's tests/ for this run only, removed afterwards)
#   lint       helm lint --strict, every chart with every base values file used by a profile
#   unit       helm unittest for every chart (charts/<chart>/tests/*_test.yaml)
#   snapshots  ci/scripts/check-snapshots.sh – chart output unchanged vs. reviewed snapshots
#   schemas    ci/scripts/validate-schemas.sh – Kubernetes would accept the output (K8S_VERSIONS)
#   catalog    ci/scripts/check-catalog.sh – D1: every PR merged to main is in ci/features/catalog.yaml
#              and every test the catalog names still exists. Needs main of the upstream repo:
#                MAIN_REF set   -> use that branch as it is (e.g. MAIN_REF=origin/main on a laptop)
#                MAIN_REF empty -> fetch main from MAIN_REPO (default uptycslabs) into refs/catalog/main
#   coverage   ci/scripts/check-coverage.sh keys + branches – D5b: does a test change every values key, and
#              take every side of every if / with / range in the templates? REPORT ONLY for now (gaps are
#              skipped test cases, never a failure); COVERAGE_GATE=1 turns gaps into failures. A failed
#              branch self-check (measurement not trustworthy) is always red (exit 2).
#   mutation   ci/scripts/check-coverage.sh mutations – D5b: break the templates on purpose, one small break at a
#              time; does a unit test fail? MUTATION=changed (default: only lines CHART_BRANCH changed vs main;
#              no CHART_BRANCH = nothing to measure) | full (every line: ~40 min laptop, ~14 h on the 5-CPU Jenkins agent) | off. REPORT ONLY (survivors =
#              skipped test cases, one per template file); a failed baseline/measurement is red (exit 2).
#
# Each stage also writes its output to $RESULTS_DIR/<stage>.log (default ci-results/) and a JUnit report
# $RESULTS_DIR/junit-<stage>*.xml (C4) – Jenkins archives the logs and shows the reports as "Test Result".
# A stage that fails without producing a report (crash) gets a report with one failing test, so the
# failure is never missing from the Test Result page.
# Exit codes: 0 = passed, 1 = a check failed, 2 = usage error, 3 = INCOMPLETE (only spec: chart change without a spec;
#             "all": nothing failed but spec is INCOMPLETE – not a full pass).
# =============================================================================
set -uo pipefail

STAGES="spec generate lint unit snapshots schemas catalog coverage mutation"
PROFILES=ci/values-profiles/profiles.yaml
RESULTS_DIR=${RESULTS_DIR:-ci-results}
# shellcheck source=lib/junit.sh
. "$(dirname "$0")/lib/junit.sh"
usage() { echo "Usage: $0 all | $(tr ' ' '|' <<<"$STAGES")" >&2; exit 2; }

[ $# -eq 1 ] || usage
[ -f "$PROFILES" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
case " $STAGES all " in *" $1 "*) ;; *) echo "ERROR: unknown stage '$1'" >&2; usage ;; esac
CHARTS=$(yq 'keys | .[]' "$PROFILES") || { echo "ERROR: $PROFILES is not valid YAML" >&2; exit 2; }

stage_lint() {
  local chart base rc=0 out
  junit_open "$RESULTS_DIR/junit-lint.xml" "lint"
  for chart in $CHARTS; do
    for base in $(yq ".\"$chart\".profiles[].base" "$PROFILES" | sort -u); do
      echo "--- helm lint --strict charts/$chart -f charts/$chart/$base"
      if out=$(helm lint --strict "charts/$chart" -f "charts/$chart/$base" 2>&1); then
        echo "$out"; junit_pass "lint.$chart" "$base"
      else
        echo "$out"; junit_fail "lint.$chart" "$base" "helm lint --strict failed" "$out"; rc=1
      fi
    done
  done
  junit_close
  return $rc
}
spec_pr() { local n; n=$(basename "${SPEC_FILE:-}"); n=${n#pr-}; n=${n%.yaml}; [[ "$n" =~ ^[1-9][0-9]*$ ]] && echo "$n"; }
stage_generate() {
  if [ -z "${SPEC_FILE:-}" ]; then echo "SPEC_FILE not set – nothing to generate"; return 0; fi
  local n; n=$(spec_pr) || { echo "ERROR: SPEC_FILE must be ci/specs/pr-<N>.yaml (got $SPEC_FILE)"; return 1; }
  # Every passing path writes junit-generate.xml: pr-report.sh counts "PASSED but no JUnit report" as not proven
  # (Jenkins #73, PR 66: committed tests -> no report -> whole run INCOMPLETE although nothing was wrong).
  # A failing generate-tests.sh writes none here – run_stage then records the failure.
  if [ -d "ci/generated/pr-$n" ]; then
    echo "Committed generated tests found: ci/generated/pr-$n/ – they run in the unit stage. Nothing to generate."
    echo "(Spec changed on purpose? regenerate: ci/scripts/generate-tests.sh --force $SPEC_FILE, review, commit.)"
    junit_open "$RESULTS_DIR/junit-generate.xml" "generate"
    junit_pass "generate.pr-$n" "reviewed tests committed in ci/generated/pr-$n/ – they run in the unit stage"
    junit_close
    return 0
  fi
  local out="$RESULTS_DIR/generated/pr-$n" rc
  rm -rf "$RESULTS_DIR/generated"
  OUT_DIR="$out" ci/scripts/generate-tests.sh "$SPEC_FILE"; rc=$?
  if [ "$rc" = 0 ]; then
    junit_open "$RESULTS_DIR/junit-generate.xml" "generate"
    if [ -d "$out" ]; then
      : > "$RESULTS_DIR/generated/NEEDS_REVIEW"
      echo
      echo "ACTION (QA): draft tests written to $out/ (Jenkins: Build Artifacts). Review them against $SPEC_FILE,"
      echo "  then commit them as ci/generated/pr-$n/ on helm-automation and re-run – they then run in the unit stage."
      junit_pass "generate.pr-$n" "draft tests written to $out/ – QA reviews and commits them"
    else
      junit_pass "generate.pr-$n" "nothing generated from $SPEC_FILE (no key a draft can be written for)"
    fi
    junit_close
  fi
  return "$rc"
}
# D4: committed generated tests of the PR under test run together with ours (this run only). Used by the
# unit AND the coverage stage, so coverage counts exactly the tests the unit stage ran.
GEN_ADDED=()
add_generated_tests() {
  local chart n
  GEN_ADDED=()
  if [ -n "${SPEC_FILE:-}" ] && n=$(spec_pr) && [ -d "ci/generated/pr-$n" ]; then
    for chart in $CHARTS; do
      if [ -f "ci/generated/pr-$n/${chart}_test.yaml" ]; then
        cp "ci/generated/pr-$n/${chart}_test.yaml" "charts/$chart/tests/pr${n}_generated_test.yaml"
        GEN_ADDED+=("charts/$chart/tests/pr${n}_generated_test.yaml")
        echo "--- + generated tests of PR #$n: ci/generated/pr-$n/${chart}_test.yaml"
      fi
    done
  fi
}
remove_generated_tests() { [ ${#GEN_ADDED[@]} -eq 0 ] || rm -f "${GEN_ADDED[@]}"; GEN_ADDED=(); }

stage_unit() {
  local chart rc=0
  add_generated_tests
  for chart in $CHARTS; do
    echo "--- helm unittest charts/$chart"
    local report="$RESULTS_DIR/junit-unit-$chart.xml" out crc=0
    out=$(helm unittest -t JUnit -o "$report" "charts/$chart" 2>&1) || crc=$?
    echo "$out"
    # helm-unittest names each group "<chart> | <suite>" without a dot -> Jenkins showed them under "(root)".
    junit_group "$report" "unit.$chart" "$chart | "
    if [ "$crc" != 0 ]; then
      rc=1
      # A broken test file makes helm-unittest skip the WHOLE chart and write an empty report.
      # Never let that look green on the Test Result page: add a failing test case with the error.
      if ! grep -q "<failure" "$report" 2>/dev/null; then
        junit_open "$RESULTS_DIR/junit-unit-$chart-error.xml" "unit.$chart"
        junit_fail "unit.$chart.(not run)" "helm unittest could not run the $chart tests" \
          "helm unittest failed for charts/$chart without reporting a failed test (broken test file?) – see unit.log" "$out"
        junit_close
      fi
    fi
  done
  remove_generated_tests
  return $rc
}
# D6: chart files the branch under test changes vs the main it was combined with (refs/chart-under-test/main, left by
# use-chart-branch.sh) – the same base the Mutation stage uses, so only the developer's own changes count. New files
# git does not track yet count too (use-chart-branch.sh copies them in). Not counted: our tests/ and .helmignore
# (use-chart-branch.sh keeps ours) and *.md (docs change nothing that is installed).
changed_chart_files() {
  local g=(git -c safe.directory="$PWD")
  { "${g[@]}" diff --name-only refs/chart-under-test/main -- charts/ && "${g[@]}" ls-files --others --exclude-standard -- charts/; } \
    | grep -Ev '^charts/[^/]+/(tests/|\.helmignore$)|\.md$' | sort -u
  return "${PIPESTATUS[0]}"
}
# D6: a chart change needs a spec. CHART_BRANCH that changes chart files + no SPEC_FILE = INCOMPLETE (exit 3, yellow:
# new behaviour untested, not a failure of the PR); with SPEC_FILE the
# spec's charts: must be exactly the charts the branch changes (check-spec.sh, CHANGED_CHARTS).
stage_spec() {
  local files="" changed="" c
  if [ -n "${CHART_BRANCH:-}" ]; then
    if ! git -c safe.directory="$PWD" rev-parse -q --verify refs/chart-under-test/main >/dev/null; then
      echo "ERROR: refs/chart-under-test/main is missing – run ci/scripts/use-chart-branch.sh first (Jenkins stage 'Chart branch')"; return 2
    fi
    files=$(changed_chart_files) || { echo "ERROR: git diff against refs/chart-under-test/main failed"; return 2; }
    [ -z "$files" ] || changed=$(sed -E 's|^charts/([^/]+)/.*|\1|' <<<"$files" | sort -u | tr '\n' ' ')
    echo "chart branch $CHART_BRANCH changes: ${changed:-no chart file}"
    [ -z "$files" ] || sed 's/^/  /' <<<"$files"
  fi
  if [ -z "${SPEC_FILE:-}" ]; then
    if [ -z "${CHART_BRANCH:-}" ]; then echo "SPEC_FILE not set – no PR spec to check"; return 0; fi
    junit_open "$RESULTS_DIR/junit-spec.xml" "spec"
    if [ -z "$changed" ]; then
      echo "ok    no chart file changed (only tests/docs) – no spec needed"
      junit_pass "spec.branch" "no chart file changed – no spec needed"; junit_close; return 0
    fi
    local msg="INCOMPLETE: the change to charts/ (${changed% }) has no spec – its NEW behaviour is not tested yet (no tests were written for it)"
    echo "INCOMPLETE  the branch changes charts/ (${changed% }) but SPEC_FILE is empty – its NEW behaviour is not tested yet"
    echo "  This is NOT a failure of the change: the other stages show whether it breaks anything that works today."
    echo "  It is also NOT a full pass: nothing checks what the change adds until a spec exists and tests are written from it."
    echo "  fix: write ci/specs/pr-<PR number>.yaml (copy ci/specs/TEMPLATE.yaml, rules in ci/specs/README.md), commit it on"
    echo "       helm-automation and run again with SPEC_FILE=ci/specs/pr-<PR number>.yaml"
    junit_skip "spec.branch" "chart change has a spec" "$msg"; junit_close
    echo; echo "INCOMPLETE: chart change without a spec."
    return 3
  fi
  if [ -n "${CHART_BRANCH:-}" ]; then
    CHANGED_CHARTS="$changed" CHANGED_FILES="$files" JUNIT_FILE="$RESULTS_DIR/junit-spec.xml" ci/scripts/check-spec.sh "$SPEC_FILE"
  else
    JUNIT_FILE="$RESULTS_DIR/junit-spec.xml" ci/scripts/check-spec.sh "$SPEC_FILE"
  fi
}
stage_snapshots() { JUNIT_FILE="$RESULTS_DIR/junit-snapshots.xml" ci/scripts/check-snapshots.sh; }
stage_schemas()   { JUNIT_FILE="$RESULTS_DIR/junit-schemas.xml" ci/scripts/validate-schemas.sh; }
stage_catalog() {
  local ref=${MAIN_REF:-} repo=${MAIN_REPO:-https://github.com/uptycslabs/kspm-helm-charts.git}
  if [ -z "$ref" ]; then
    # Jenkins checks out only helm-automation (from the fork), so the list of merged PRs must come from
    # the real main. Always uptycslabs – not CHART_REPO, whose main may be an old fork copy.
    case "$repo" in -*) echo "ERROR: MAIN_REPO must not start with '-'"; return 2 ;; esac
    echo "--- git fetch main from $repo"
    if ! git -c safe.directory="$PWD" fetch --quiet --no-tags -- "$repo" "+refs/heads/main:refs/catalog/main" 2>&1; then
      echo "ERROR: could not fetch main from $repo – the catalog check needs it to list merged PRs."
      echo "  fix: check network/credentials, or set MAIN_REF to a local branch (e.g. MAIN_REF=origin/main)"
      return 2
    fi
    ref=refs/catalog/main
  fi
  JUNIT_FILE="$RESULTS_DIR/junit-catalog.xml" MAIN_REF="$ref" ci/scripts/check-catalog.sh
}

# both measures always run (one failing must not hide the other); the stage result is the worse exit code
stage_coverage()  {
  local rc=0 rc2=0
  add_generated_tests
  JUNIT_FILE="$RESULTS_DIR/junit-coverage.xml" ci/scripts/check-coverage.sh keys || rc=$?
  echo
  JUNIT_FILE="$RESULTS_DIR/junit-coverage-branches.xml" ci/scripts/check-coverage.sh branches || rc2=$?
  [ "$rc2" -gt "$rc" ] && rc=$rc2
  remove_generated_tests
  return "$rc"
}

# MUTATION=changed (default): only the template lines the chart branch changed vs main (left by use-chart-branch.sh
# in refs/chart-under-test/main); no CHART_BRANCH = no developer change = nothing to measure (passes in seconds).
# MUTATION=full: every template line of both charts (~40 min on a 20-CPU laptop, ~14 h on the 5-CPU Jenkins agent).
# MUTATION=off: nothing.
stage_mutation() {
  local mode=${MUTATION:-changed} rc=0
  echo "MUTATION=$mode; this machine has $(nproc) CPUs (mutation runs one break per CPU at a time)"
  case $mode in
    off) echo "mutation testing is off (MUTATION=off) – nothing measured"
         local c; junit_open "$RESULTS_DIR/junit-mutation.xml" "coverage.mutations"
         for c in $CHARTS; do junit_skip "coverage.mutations.$c" "mutation testing" "off (MUTATION=off)"; done; junit_close
         return 0 ;;
    changed)
      if [ -z "${CHART_BRANCH:-}" ]; then
        echo "nothing to measure: no CHART_BRANCH, so no developer change (MUTATION=full measures every template line)"
        # one case per chart, classname coverage.mutations.<chart> like every other mutation case (Jenkins makes the
        # package from the classname: "coverage.mutations" alone would show as package "coverage")
        local c; junit_open "$RESULTS_DIR/junit-mutation.xml" "coverage.mutations"
        for c in $CHARTS; do junit_pass "coverage.mutations.$c" "nothing to measure (no CHART_BRANCH)"; done; junit_close
        return 0
      fi
      if ! git -c safe.directory="$PWD" rev-parse -q --verify refs/chart-under-test/main >/dev/null; then
        echo "ERROR: refs/chart-under-test/main is missing – run ci/scripts/use-chart-branch.sh first (Jenkins stage 'Chart branch')"; return 2
      fi
      add_generated_tests
      MUTATION_BASE=refs/chart-under-test/main JUNIT_FILE="$RESULTS_DIR/junit-mutation.xml" ci/scripts/check-coverage.sh mutations || rc=$? ;;
    full)
      add_generated_tests
      MUTATION_BASE="" JUNIT_FILE="$RESULTS_DIR/junit-mutation.xml" ci/scripts/check-coverage.sh mutations || rc=$? ;;
    *) echo "ERROR: MUTATION must be changed, full or off (got '$mode')"; return 2 ;;
  esac
  remove_generated_tests
  return "$rc"
}

repro() {   # how to run the same stage by hand
  local env=""   # spec/generate always need SPEC_FILE; unit only when generated tests were included
  case "$1" in
    spec|generate) env="-e SPEC_FILE=${SPEC_FILE:-ci/specs/pr-<N>.yaml} " ;;
    unit)          [ -z "${SPEC_FILE:-}" ] || env="-e SPEC_FILE=$SPEC_FILE " ;;
    mutation)      env="-e MUTATION=${MUTATION:-changed} "; [ -z "${CHART_BRANCH:-}" ] || env+="-e CHART_BRANCH=$CHART_BRANCH " ;;
  esac
  echo "docker run --rm --network=host -u \$(id -u):\$(id -g) -v \$PWD:/workspace $env""bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/pr-checks.sh $1"
}

run_stage() {   # run_stage <stage> – prints and logs, returns the stage result
  local s=$1 rc
  mkdir -p "$RESULTS_DIR"
  rm -f "$RESULTS_DIR/junit-$s.xml" "$RESULTS_DIR/junit-$s-"*.xml      # no stale report from an earlier run
  echo "================================================================ $s"
  "stage_$s" 2>&1 | tee "$RESULTS_DIR/$s.log"
  rc=${PIPESTATUS[0]}
  local have_report=no f
  for f in "$RESULTS_DIR/junit-$s.xml" "$RESULTS_DIR/junit-$s-"*.xml; do [ -f "$f" ] && have_report=yes; done
  if [ "$rc" != 0 ] && [ "$have_report" = no ]; then
    junit_open "$RESULTS_DIR/junit-$s.xml" "$s"
    junit_fail "$s" "$s stage produced no test results" "stage '$s' failed before any test ran (exit $rc) – see $RESULTS_DIR/$s.log" "$(tail -30 "$RESULTS_DIR/$s.log")"
    junit_close
  fi
  # the result line also goes into the stage log: ci/scripts/pr-report.sh reads it (no line = did not finish)
  { if [ "$rc" = 0 ]; then echo "STAGE $s: PASSED"
  elif [ "$rc" = 3 ] && [ "$s" = spec ]; then
    echo "STAGE $s: INCOMPLETE – the change's new behaviour is not tested yet (no spec); NOT a failure of the change, NOT a full pass (Jenkins: UNSTABLE)"
    echo "  Repro: $(repro "$s")"
  elif [ "$s" = snapshots ] && [ -n "${CHART_BRANCH:-}" ]; then
    echo "STAGE $s: OUTPUT CHANGED by branch '$CHART_BRANCH' – review the diff above (Jenkins: UNSTABLE)"; echo "  Repro: $(repro "$s")"
  elif [ "$s" = catalog ] && [ -n "${CHART_BRANCH:-}" ]; then
    # The catalog lives on helm-automation, so this is our job, not the developer's (Jenkins: UNSTABLE).
    echo "STAGE $s: FAILED – the feature catalog on helm-automation needs updating; NOT caused by branch '$CHART_BRANCH' (Jenkins: UNSTABLE)"; echo "  Repro: $(repro "$s")"
  else echo "STAGE $s: FAILED – see the messages above (log: $RESULTS_DIR/$s.log)"; echo "  Repro: $(repro "$s")"; fi
  } | tee -a "$RESULTS_DIR/$s.log"
  return "$rc"
}

if [ "$1" != all ]; then run_stage "$1"; exit $?; fi

declare -A RESULT; failed=0; incomplete=0
for s in $STAGES; do
  # spec runs with CHART_BRANCH even without SPEC_FILE (D6: a chart change without a spec is INCOMPLETE)
  if [ "$s" = spec ] && [ -z "${SPEC_FILE:-}" ] && [ -z "${CHART_BRANCH:-}" ]; then RESULT[$s]="SKIPPED (SPEC_FILE not set)"; continue; fi
  if [ "$s" = generate ] && [ -z "${SPEC_FILE:-}" ]; then RESULT[$s]="SKIPPED (SPEC_FILE not set)"; continue; fi
  if run_stage "$s"; then RESULT[$s]=PASSED
  elif [ "$?" = 3 ] && [ "$s" = spec ]; then RESULT[$s]="INCOMPLETE (new behaviour not tested yet: no spec)"; incomplete=1
  else RESULT[$s]=FAILED; failed=1; fi
done
echo
echo "================================================================ summary"
for s in $STAGES; do printf '  %-10s %s\n' "$s" "${RESULT[$s]}"; done
if [ "$failed" = 0 ] && [ "$incomplete" = 0 ]; then echo "ALL PR CHECKS PASSED"; exit 0; fi
if [ "$failed" = 0 ]; then
  echo "PR CHECKS INCOMPLETE – nothing failed, but the change's new behaviour is not tested yet (spec missing): NOT a full pass"
  exit 3
fi
echo "PR CHECKS FAILED – fix the FAILED stages above; repro one stage with: $(repro '<stage>')"
exit 1
