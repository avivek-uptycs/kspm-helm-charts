#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/pr-checks.sh and the Jenkinsfile that calls it (C1 – PR pipeline)
#
# The "customer" is a developer whose PR is checked by Jenkins: they must see EVERY failing check in
# one build, know which stage failed, and get a command to reproduce it. Every test copies the repo to
# a temp folder, makes ONE change, runs the script there and checks exit code + message.
# Your working copy is never touched.
#
# Run (from the repo root; run ci/scripts/validate-schemas.sh once first so the schema cache is warm):
#   docker run --rm --network=host -u $(id -u):$(id -g) -v $PWD:/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/pr-checks_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... pr-checks_test.sh "usage"
#
# Each test: Situation = what happened, Expect = what the pipeline must do + why, Repro = by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/pr-checks.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
# shellcheck source=../lib/parts.sh
. "$(dirname "$0")/../lib/parts.sh"   # PARTS=4 PART=0..3: run a part of this file
PASS=0; FAILN=0; FAILED=()
CHECK="ci/scripts/pr-checks.sh"
G=(git -c safe.directory='*' -c user.name=ci -c user.email=ci@example.invalid)
# The catalog stage needs main's merged-PR list. Tests rebuild it offline from the real origin/main subjects.
SUBJECTS=$(mktemp)
"${G[@]}" -C "$REPO" log origin/main --reverse --format=%s > "$SUBJECTS" 2>/dev/null
[ -s "$SUBJECTS" ] || { echo "ERROR: origin/main not found in $REPO – run 'git fetch origin main' first" >&2; exit 2; }
trap 'rm -f "$SUBJECTS"' EXIT

# ---------------------------------------------------------------- helpers ---
fresh_copy() {
  WORK=$(mktemp -d)
  tar -C "$REPO" --exclude=./.git --exclude=./.debug --exclude=./ci-results -cf - . | tar -C "$WORK" -xf -
  cd "$WORK" || exit 1
  # local branch "main" = same PR subjects as the real main (no network needed)
  "${G[@]}" init -q -b main . && while IFS= read -r s; do "${G[@]}" commit -q --allow-empty -m "$s"; done < "$SUBJECTS"
}
merge_pr() { "${G[@]}" commit -q --allow-empty -m "$1"; }       # pretend a PR was merged to main
# MAIN_REF=main by default; a test can override it (later env assignments win), e.g. ENVV+=(MAIN_REF=)
run_check() { OUT=$(env MAIN_REF=main "${ENVV[@]}" "$CHECK" "$@" 2>&1); RC=$?; }
ENVV_DEFAULT=(K8S_VERSIONS=1.33.0)  # one version keeps the tests fast; both versions are tested in validate-schemas_test.sh
ENVV=("${ENVV_DEFAULT[@]}")         # reset by t() before every test, so ENVV+=(...) in one test never leaks into the next
want_rc()        { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()      { grep -qF -- "$1" <<<"$OUT" || ERR+="  - message should contain: $1"$'\n'; }
want_no_text()   { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - message must NOT contain: $1"$'\n'; }
want_summary()   { grep -qE "^  $1 +$2\$" <<<"$OUT" || ERR+="  - summary should show: $1 $2"$'\n'; }
fail_if()        { ERR+="  - $1"$'\n'; }
replace_first()  { local n; n=$(grep -n -m1 -F -- "$2" "$1" | cut -d: -f1)
                   [ -n "$n" ] || { fail_if "test setup: '$2' not found in $1"; return 1; }
                   sed -i "${n}s|$2|$3|" "$1"; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  mine || return 0
  ERR=""; OUT=""; RC=""; ENVV=("${ENVV_DEFAULT[@]}")
  fresh_copy; "$fn"; cd "$REPO" || exit 1; rm -rf "$WORK"
  if [ -z "$ERR" ]; then
    PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output (last 25 lines):"; tail -25 <<<"$OUT" | sed 's/^/    | /'
  fi
}

# ================================================================ POSITIVE ===

# Situation: PR that does not break anything.
# Expect:    every stage PASSED, summary lists all 5, a log per stage for Jenkins to archive.
#            No SPEC_FILE -> spec is listed as SKIPPED (never shown as PASSED) and writes no report.
test_all_pass() {
  run_check all
  want_rc 0; want_text "ALL PR CHECKS PASSED"
  for s in lint unit snapshots schemas catalog coverage mutation; do
    want_summary "$s" PASSED
    [ -s "ci-results/$s.log" ] || fail_if "ci-results/$s.log missing or empty"
  done
  want_summary spec "SKIPPED \\(SPEC_FILE not set\\)"; want_summary generate "SKIPPED \\(SPEC_FILE not set\\)"
  [ ! -e ci-results/junit-spec.xml ] || fail_if "junit-spec.xml written although no spec was checked"
}
t "[pr] clean PR -> all 7 stages PASSED, spec + generate SKIPPED (no SPEC_FILE), summary shown, ci-results/<stage>.log written" \
  "ci/scripts/pr-checks.sh all" test_all_pass

# Situation: Jenkins runs one stage (what the Jenkinsfile does).
# Expect:    only that stage runs and only its log is written.
test_one_stage() {
  run_check lint
  want_rc 0; want_text "STAGE lint: PASSED"; want_no_text "== unit"; want_no_text "summary"
  [ -f ci-results/lint.log ] || fail_if "ci-results/lint.log missing"
  [ ! -e ci-results/unit.log ] || fail_if "unit.log written although only lint ran"
  [ "$(tail -1 ci-results/lint.log)" = "STAGE lint: PASSED" ] || fail_if "lint.log must END with 'STAGE lint: PASSED' (pr-report.sh reads it; no line = did not finish), last line: $(tail -1 ci-results/lint.log)"
}
t "[pr] stage 'lint' only -> runs lint only, writes only ci-results/lint.log" \
  "ci/scripts/pr-checks.sh lint" test_one_stage

# Situation: lint must cover every values file customers start from (values.yaml AND gke-values.yaml).
# Expect:    one helm lint per chart and base values file in profiles.yaml.
test_lint_all_bases() {
  run_check lint
  want_text "helm lint --strict charts/k8sosquery -f charts/k8sosquery/values.yaml"
  want_text "helm lint --strict charts/k8sosquery -f charts/k8sosquery/gke-values.yaml"
  want_text "helm lint --strict charts/kubequery -f charts/kubequery/values.yaml"
}
t "[pr][lint] lint runs for k8sosquery values.yaml + gke-values.yaml and kubequery values.yaml" \
  "ci/scripts/pr-checks.sh lint | grep 'helm lint'" test_lint_all_bases

# Situation: Jenkins archives logs from another folder.
# Expect:    RESULTS_DIR is respected.
test_results_dir() {
  ENVV=(K8S_VERSIONS=1.33.0 RESULTS_DIR=out/logs); run_check lint
  ENVV=(K8S_VERSIONS=1.33.0)
  want_rc 0; [ -f out/logs/lint.log ] || fail_if "out/logs/lint.log missing"
}
t "[pr] RESULTS_DIR=out/logs -> log written to out/logs/lint.log" \
  "RESULTS_DIR=out/logs ci/scripts/pr-checks.sh lint" test_results_dir

# ================================================================ NEGATIVE ===

# Situation: Chart.yaml version is not SemVer (would break the chart release).
# Expect:    lint FAILED, and the other stages STILL RUN so the developer sees everything in one build.
test_lint_fails_others_run() {
  replace_first charts/kubequery/Chart.yaml 'version:' 'version: not-semver #'
  run_check all
  want_rc 1; want_text "STAGE lint: FAILED"; want_summary lint FAILED
  grep -q '^STAGE lint: FAILED' ci-results/lint.log || fail_if "lint.log must hold the 'STAGE lint: FAILED' line (pr-report.sh reads it)"
  grep -q '^  Repro: docker run' ci-results/lint.log || fail_if "lint.log must hold the Repro line after the STAGE line"
  for s in unit snapshots schemas catalog; do want_text "================================================================ $s"; done
  want_text "PR CHECKS FAILED"; want_text "Repro: docker run"; want_text "pr-checks.sh lint"
}
t "[pr][lint] kubequery Chart.yaml version 'not-semver' -> lint FAILED, other stages still run, Repro shown" \
  "set 'version: not-semver' in charts/kubequery/Chart.yaml, run ci/scripts/pr-checks.sh all" test_lint_fails_others_run

# Situation: template change breaks a feature a unit test protects (Protect sidecar removed).
# Expect:    unit FAILED; overall exit 1; summary names the stage.
test_unit_fails() {
  sed -i 's/app: kubequery/app: kq/' charts/kubequery/templates/deployment.yaml
  run_check unit
  want_rc 1; want_text "STAGE unit: FAILED"; want_text "pr-checks.sh unit"
}
t "[pr][unit] kubequery Deployment label app: kubequery -> kq -> unit FAILED with Repro" \
  "replace 'app: kubequery' with 'app: kq' in charts/kubequery/templates/deployment.yaml, run ci/scripts/pr-checks.sh unit" test_unit_fails

# Situation: default memory limit changed without updating snapshots.
# Expect:    snapshots FAILED (output changed), the stages before it still PASSED.
test_snapshots_fail() {
  replace_first charts/k8sosquery/values.yaml 'memory: 500Mi' 'memory: 600Mi'
  run_check all
  want_rc 1; want_summary lint PASSED; want_summary snapshots FAILED; want_text "600Mi"
}
t "[pr][snapshots] k8sosquery memory 500Mi->600Mi without --update -> snapshots FAILED, lint PASSED" \
  "change the first 'memory: 500Mi' in charts/k8sosquery/values.yaml, run ci/scripts/pr-checks.sh all" test_snapshots_fail

# Situation: misspelled field that only Kubernetes would reject.
# Expect:    schemas FAILED with the field name.
test_schemas_fail() {
  replace_first charts/kubequery/templates/deployment.yaml 'replicas: 1' 'replica: 1'
  run_check schemas
  want_rc 1; want_text "STAGE schemas: FAILED"; want_text "additional properties 'replica' not allowed"
}
t "[pr][schemas] kubequery 'replicas' misspelled 'replica' -> schemas FAILED naming the field" \
  "change 'replicas: 1' to 'replica: 1' in charts/kubequery/templates/deployment.yaml, run ci/scripts/pr-checks.sh schemas" test_schemas_fail

# Situation: K8S_VERSIONS from the Jenkins parameter reaches the schema stage.
# Expect:    a bad value fails the schema stage (it is not silently replaced by the default).
test_k8s_versions_passed_through() {
  ENVV=(K8S_VERSIONS=1.33); run_check schemas
  ENVV=(K8S_VERSIONS=1.33.0)
  want_rc 2; want_text "'1.33' is not a full version"
}
t "[pr][schemas] K8S_VERSIONS=1.33 -> schema stage stops with exit 2 'not a full version'" \
  "K8S_VERSIONS=1.33 ci/scripts/pr-checks.sh schemas" test_k8s_versions_passed_through

# ================================================================= CATALOG (D1) ===

# Situation: catalog up to date with main.
# Expect:    catalog PASSED and its JUnit report written (shows as group "catalog" on the Test Result page).
test_catalog_pass() {
  run_check catalog
  want_rc 0; want_text "STAGE catalog: PASSED"; want_text "every PR merged to main is in the catalog"
  [ -s ci-results/junit-catalog.xml ] || fail_if "ci-results/junit-catalog.xml missing"
  grep -q 'classname="catalog.check"' ci-results/junit-catalog.xml 2>/dev/null || fail_if "junit-catalog.xml has no catalog.check tests"
}
t "[pr][catalog] catalog up to date -> catalog PASSED, junit-catalog.xml written" \
  "MAIN_REF=origin/main ci/scripts/pr-checks.sh catalog" test_catalog_pass

# Situation: a new PR (#999) was merged to main, nobody added it to the catalog.
# Expect:    catalog FAILED naming #999 (on helm-automation itself -> red in Jenkins).
test_catalog_new_pr() {
  merge_pr "Add shiny feature (#999)"
  run_check catalog
  want_rc 1; want_text "STAGE catalog: FAILED – see the messages above"; want_text "missing from the catalog: 999"; want_no_text "NOT caused by branch"
}
t "[pr][catalog] PR #999 merged to main but not catalogued -> catalog FAILED naming #999" \
  "merge a PR to main without adding it to ci/features/catalog.yaml, run ci/scripts/pr-checks.sh catalog" test_catalog_new_pr

# Situation: testing a developer branch (CHART_BRANCH) while our catalog is behind main.
# Expect:    FAILED, but the message says it is the catalog's fault, not the developer's (Jenkins: UNSTABLE).
test_catalog_dev_branch() {
  merge_pr "Add shiny feature (#999)"
  ENVV=(K8S_VERSIONS=1.33.0 CHART_BRANCH=add-shiny); run_check catalog; ENVV=(K8S_VERSIONS=1.33.0)
  want_rc 1; want_text "NOT caused by branch 'add-shiny'"; want_text "(Jenkins: UNSTABLE)"
}
t "[pr][catalog] CHART_BRANCH set + catalog behind main -> message: catalog needs updating, NOT the branch's fault" \
  "CHART_BRANCH=add-shiny ci/scripts/pr-checks.sh catalog (with an uncatalogued PR on main)" test_catalog_dev_branch

# Situation: Jenkins – MAIN_REF not set, so the stage fetches main from MAIN_REPO (here a local copy, offline).
# Expect:    fetch shown, refs/catalog/main created, catalog PASSED.
test_catalog_fetch() {
  local up; up=$(mktemp -d)
  "${G[@]}" clone -q --bare . "$up/up.git"
  ENVV=(K8S_VERSIONS=1.33.0 MAIN_REF= MAIN_REPO="$up/up.git"); run_check catalog; ENVV=(K8S_VERSIONS=1.33.0)
  want_rc 0; want_text "git fetch main from $up/up.git"; want_text "every PR merged to refs/catalog/main is in the catalog"
  "${G[@]}" rev-parse -q --verify refs/catalog/main >/dev/null || fail_if "refs/catalog/main was not created"
  rm -rf "$up"
}
t "[pr][catalog] MAIN_REF empty -> fetches main from MAIN_REPO into refs/catalog/main, PASSED" \
  "MAIN_REF= MAIN_REPO=<repo url> ci/scripts/pr-checks.sh catalog" test_catalog_fetch

# Situation: Jenkins agent cannot reach GitHub (or MAIN_REPO is wrong).
# Expect:    stage fails with a clear fix hint, and a failing JUnit test so the Test Result page shows it.
test_catalog_fetch_fails() {
  ENVV=(K8S_VERSIONS=1.33.0 MAIN_REF= MAIN_REPO=/nonexistent/repo.git); run_check catalog; ENVV=(K8S_VERSIONS=1.33.0)
  want_rc 2; want_text "could not fetch main from /nonexistent/repo.git"; want_text "set MAIN_REF"; want_text "STAGE catalog: FAILED"
  grep -q "<failure" ci-results/junit-catalog.xml 2>/dev/null || fail_if "no failing test in ci-results/junit-catalog.xml"
}
t "[pr][catalog] main cannot be fetched -> exit 2 'could not fetch', fix hint, failing JUnit test" \
  "MAIN_REF= MAIN_REPO=/nonexistent/repo.git ci/scripts/pr-checks.sh catalog" test_catalog_fetch_fails

# Situation: MAIN_REPO looks like a git option (typo or injection, e.g. "--upload-pack=...").
# Expect:    refused before git runs.
test_catalog_repo_option() {
  ENVV=(K8S_VERSIONS=1.33.0 MAIN_REF= MAIN_REPO=--upload-pack=touch); run_check catalog; ENVV=(K8S_VERSIONS=1.33.0)
  want_rc 2; want_text "MAIN_REPO must not start with '-'"; want_no_text "git fetch main from"
}
t "[pr][catalog][edge] MAIN_REPO starting with '-' -> refused before git runs" \
  "MAIN_REF= MAIN_REPO=--upload-pack=x ci/scripts/pr-checks.sh catalog" test_catalog_repo_option

# ==================================================== SETUP / USAGE ERRORS ===

test_no_argument()   { run_check;                want_rc 2; want_text "Usage:"; }
test_unknown_stage() { run_check deploy;         want_rc 2; want_text "unknown stage 'deploy'"; want_text "Usage:"; }
test_two_arguments() { run_check lint unit;      want_rc 2; want_text "Usage:"; }
test_wrong_folder()  { cd ci || return; OUT=$(scripts/pr-checks.sh all 2>&1); RC=$?; cd ..
                       want_rc 2; want_text "run from the repo root"; }
t "[pr][usage] no argument -> exit 2 with usage"                     "ci/scripts/pr-checks.sh"            test_no_argument
t "[pr][usage] unknown stage 'deploy' -> exit 2 'unknown stage'"     "ci/scripts/pr-checks.sh deploy"     test_unknown_stage
t "[pr][usage] two stages 'lint unit' -> exit 2 with usage"          "ci/scripts/pr-checks.sh lint unit"  test_two_arguments
t "[pr][usage] started from ci/ -> exit 2 'run from the repo root'"  "cd ci && scripts/pr-checks.sh all"  test_wrong_folder

# ================================================================ SPEC (D3) ===

# Situation: QA runs the spec stage for the committed example spec.
# Expect:    STAGE spec: PASSED, JUnit report junit-spec.xml for the Test Result page.
test_spec_ok() {
  ENVV+=(SPEC_FILE=ci/specs/pr-60.yaml); run_check spec
  want_rc 0; want_text "STAGE spec: PASSED"
  [ -s ci-results/junit-spec.xml ] || fail_if "ci-results/junit-spec.xml missing"
  [ -s ci-results/spec.log ] || fail_if "ci-results/spec.log missing"
}
t "[pr][spec] SPEC_FILE=ci/specs/pr-60.yaml -> spec PASSED, junit-spec.xml written" \
  "SPEC_FILE=ci/specs/pr-60.yaml ci/scripts/pr-checks.sh spec" test_spec_ok

# Situation: spec with a values key that is not in values.yaml.
# Expect:    STAGE spec: FAILED, exit 1, Repro command carries -e SPEC_FILE=<that spec>.
test_spec_rejected() {
  replace_first ci/specs/pr-60.yaml "    - daemonset.volumes" "    - daemonset.volumez"
  ENVV+=(SPEC_FILE=ci/specs/pr-60.yaml); run_check spec
  want_rc 1; want_text "STAGE spec: FAILED"; want_text "daemonset.volumez"
  want_text "-e SPEC_FILE=ci/specs/pr-60.yaml bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/pr-checks.sh spec"
}
t "[pr][spec] spec names key daemonset.volumez -> spec FAILED, Repro includes -e SPEC_FILE" \
  "change the key in ci/specs/pr-60.yaml; SPEC_FILE=ci/specs/pr-60.yaml ci/scripts/pr-checks.sh spec" test_spec_rejected

# Situation: 'spec' stage called without SPEC_FILE (e.g. laptop).
# Expect:    exit 0 with 'SPEC_FILE not set' – nothing to check is not an error; no report written.
test_spec_not_set() {
  run_check spec
  want_rc 0; want_text "SPEC_FILE not set – no PR spec to check"
  [ ! -e ci-results/junit-spec.xml ] || fail_if "junit-spec.xml written although no spec was checked"
}
t "[pr][spec] stage spec without SPEC_FILE -> exit 0 'SPEC_FILE not set', no report" \
  "ci/scripts/pr-checks.sh spec" test_spec_not_set

# Situation: 'all' with a rejected spec.
# Expect:    spec FAILED in the summary, but every other stage still runs (one build shows every problem).
test_spec_all_keeps_going() {
  ENVV+=(SPEC_FILE=ci/specs/pr-404.yaml); run_check all
  want_rc 1; want_summary spec FAILED; want_summary lint PASSED; want_summary catalog PASSED
  want_text "file not found: ci/specs/pr-404.yaml"
}
t "[pr][spec] all with missing spec file -> spec FAILED, other stages still run and pass" \
  "SPEC_FILE=ci/specs/pr-404.yaml ci/scripts/pr-checks.sh all" test_spec_all_keeps_going

# ================================================================ GENERATE (D4) ===
pr70_spec() {   # complete feature spec for an existing key (daemonset.priorityClassName)
  cat > ci/specs/pr-70.yaml <<'EOF2'
pr: 70
jira: CON-1234
type: feature
title: "Customer can set a priority class for the osquery pods"
charts: [k8sosquery]
feature: k8sosquery.priority-class
values_keys:
  k8sosquery: [daemonset.priorityClassName]
expected_behavior:
  positive: ["priorityClassName high-prio -> DaemonSet pod spec has priorityClassName high-prio"]
  negative: ["priorityClassName unset -> no priorityClassName field in the pod spec"]
  edge: ["node groups enabled -> every node-group DaemonSet gets the same priorityClassName"]
EOF2
}

# Every passing generate path must write junit-generate.xml with one passed case: pr-report.sh counts
# "PASSED but no JUnit report" as not proven (Jenkins #73, PR 66: committed tests -> whole run INCOMPLETE).
want_generate_junit() {  # want_generate_junit <text the passed case must carry>
  local j=ci-results/junit-generate.xml
  [ -s "$j" ] || { fail_if "$j missing (pr-report.sh would call the stage not proven -> INCOMPLETE)"; return; }
  grep -q 'classname="generate.pr-' "$j" || fail_if "$j has no generate.pr-<N> test case"
  ! grep -qE '<failure|<skipped' "$j" || fail_if "$j must hold a passed case, not a failure/skip"
  grep -q "$1" "$j" || fail_if "$j case does not say '$1'"
}

# Situation: QA runs a new spec for the first time (nothing committed in ci/generated/pr-70/ yet).
# Expect:    generate PASSED, draft in ci-results/generated/pr-70/ + NEEDS_REVIEW (Jenkins: yellow), ACTION text;
#            nothing written into ci/generated/ (QA commits after review).
test_generate_draft() {
  pr70_spec; ENVV+=(SPEC_FILE=ci/specs/pr-70.yaml); run_check generate
  want_rc 0; want_text "STAGE generate: PASSED"; want_text "ACTION (QA): draft tests written to ci-results/generated/pr-70/"
  [ -s ci-results/generated/pr-70/k8sosquery_test.yaml ] || fail_if "draft ci-results/generated/pr-70/k8sosquery_test.yaml missing"
  [ -e ci-results/generated/NEEDS_REVIEW ] || fail_if "NEEDS_REVIEW marker missing (Jenkins would not turn yellow)"
  [ ! -e ci/generated/pr-70 ] || fail_if "draft must not be written to ci/generated/ (QA commits it after review)"
  want_generate_junit "draft tests written"
}
t "[pr][generate] new spec, nothing committed -> draft in ci-results/generated/pr-70 + NEEDS_REVIEW, ACTION text" \
  "SPEC_FILE=ci/specs/pr-70.yaml ci/scripts/pr-checks.sh generate" test_generate_draft

# Situation: spec whose keys cannot be generated (pr-60: only a list-item key).
# Expect:    PASSED, 'NOTHING GENERATED', no NEEDS_REVIEW (build must not turn yellow for nothing).
test_generate_nothing() {
  ENVV+=(SPEC_FILE=ci/specs/pr-60.yaml); run_check generate
  want_rc 0; want_text "NOTHING GENERATED"
  [ ! -e ci-results/generated/NEEDS_REVIEW ] || fail_if "NEEDS_REVIEW written although nothing was generated"
  want_generate_junit "nothing generated"
}
t "[pr][generate] spec with only list-item keys (pr-60) -> NOTHING GENERATED, no NEEDS_REVIEW" \
  "SPEC_FILE=ci/specs/pr-60.yaml ci/scripts/pr-checks.sh generate" test_generate_nothing

# Situation: QA reviewed and committed ci/generated/pr-70/.
# Expect:    generate does nothing; unit runs the generated tests too (+6) and removes the copy afterwards.
test_generated_tests_in_unit() {
  pr70_spec; ENVV+=(SPEC_FILE=ci/specs/pr-70.yaml)
  run_check generate; mkdir -p ci/generated; mv ci-results/generated/pr-70 ci/generated/pr-70; rm -rf ci-results/generated
  run_check generate
  want_rc 0; want_text "Committed generated tests found: ci/generated/pr-70/"
  [ ! -e ci-results/generated/NEEDS_REVIEW ] || fail_if "NEEDS_REVIEW although the tests are committed"
  want_generate_junit "reviewed tests committed"
  run_check unit
  want_rc 0; want_text "--- + generated tests of PR #70"; want_text "generated pr-70: Customer can set a priority class"
  want_text "Tests:       291 passed, 4 skipped, 295 total"
  ! ls charts/*/tests/pr70_generated_test.yaml >/dev/null 2>&1 || fail_if "generated test copy left in charts/*/tests after the run"
}
t "[pr][generate] committed ci/generated/pr-70 -> generate idle, unit runs +6 generated tests, copy removed after" \
  "commit the draft as ci/generated/pr-70/, SPEC_FILE=ci/specs/pr-70.yaml ci/scripts/pr-checks.sh unit" test_generated_tests_in_unit

# Situation: committed generated tests, then the branch breaks the feature (node groups lose priorityClassName).
# Expect:    unit FAILED naming the generated test – the generated tests guard the PR's behaviour.
test_generated_tests_catch_break() {
  pr70_spec; ENVV+=(SPEC_FILE=ci/specs/pr-70.yaml)
  run_check generate; mkdir -p ci/generated; mv ci-results/generated/pr-70 ci/generated/pr-70
  sed -i '/priorityClassName/d' charts/k8sosquery/templates/daemonset-nodegroups.yaml
  run_check unit
  want_rc 1; want_text "STAGE unit: FAILED"; want_text "[gen pr-70] daemonset.priorityClassName set (profile nodegroups)"
}
t "[pr][generate] committed generated tests + branch drops the field in node groups -> unit FAILED on the generated test" \
  "SPEC_FILE=ci/specs/pr-70.yaml ci/scripts/pr-checks.sh unit after removing priorityClassName from daemonset-nodegroups.yaml" test_generated_tests_catch_break

# ================================================================ COVERAGE (D5b) ===

# Situation: coverage stage; the repo as committed has no gaps (D5b step 4), so the copy gets one: a new values key
#            probeKnob that a template reads and no test sets.
# Expect:    stage PASSED (report only: gaps must not turn Jenkins red yet), junit-coverage.xml written
#            with the gap as a SKIPPED case in group coverage.keys.<chart>, branch exceptions SKIPPED too, numbers in the log.
test_coverage_report_only() {
  yq -i '.probeKnob = "x"' charts/k8sosquery/values.yaml
  echo '# {{ .Values.probeKnob }}' >> charts/k8sosquery/templates/daemonset.yaml
  run_check coverage
  want_rc 0; want_text "STAGE coverage: PASSED"; want_text "REPORT ONLY"; want_text "k8sosquery keys: "
  [ -s ci-results/junit-coverage.xml ] || fail_if "ci-results/junit-coverage.xml missing"
  grep -q 'classname="coverage.keys.kubequery"' ci-results/junit-coverage.xml 2>/dev/null || fail_if "junit-coverage.xml has no coverage.keys.kubequery cases"
  grep -q 'name="probeKnob"><skipped message="NOT COVERED' ci-results/junit-coverage.xml 2>/dev/null || fail_if "gap probeKnob not reported as skipped"
  ! grep -q '<failure' ci-results/junit-coverage.xml 2>/dev/null || fail_if "report only must not write failures"
  # branch coverage runs in the same stage, its own report
  want_text "k8sosquery branches: "; want_text "kubequery branches: "; want_text "self-check ok"
  [ -s ci-results/junit-coverage-branches.xml ] || fail_if "ci-results/junit-coverage-branches.xml missing"
  grep -q 'classname="coverage.branches.kubequery"' ci-results/junit-coverage-branches.xml 2>/dev/null || fail_if "junit-coverage-branches.xml has no coverage.branches.kubequery cases"
  grep -q '<skipped message="EXCEPTION' ci-results/junit-coverage-branches.xml 2>/dev/null || fail_if "branch exceptions not reported as skipped"
  ! grep -q '<failure' ci-results/junit-coverage-branches.xml 2>/dev/null || fail_if "report only must not write branch failures"
}
t "[pr][coverage] key gap + branch exceptions (report only) -> coverage PASSED, skipped in junit-coverage(-branches).xml" \
  "ci/scripts/pr-checks.sh coverage" test_coverage_report_only

# Situation: PR under test has committed generated tests (ci/generated/pr-70/) and one of them takes a side
#            no other test takes: node groups with tolerations: [] (daemonset-nodegroups.yaml:100, "value empty").
#            (Since D5b step 4 a real test takes that side too – the copy removes it, so the block is a gap again.)
# Expect:    the coverage stage counts the PR's generated tests exactly like the unit stage does: that block is
#            covered (k8sosquery 67/67), and the temporary copy in charts/*/tests is removed afterwards.
test_coverage_counts_generated_tests() {
  pr70_spec; ENVV+=(SPEC_FILE=ci/specs/pr-70.yaml)
  yq -i 'del(.tests[] | select(.it == "[nodegroups] tolerations: [] -> no tolerations key in the node-group and default DaemonSets"))' \
    charts/k8sosquery/tests/nodegroups_test.yaml
  run_check coverage
  want_text "k8sosquery branches: 66/67 blocks fully covered"; want_text "NOT COVERED  daemonset-nodegroups.yaml:100 "
  mkdir -p ci/generated/pr-70
  cat > ci/generated/pr-70/k8sosquery_test.yaml <<'EOF'
suite: "generated pr-70 probe"
templates: [templates/daemonset-nodegroups.yaml]
release: {name: k8sosquery, namespace: uptycs}
tests:
  - it: "node groups without tolerations"
    values: [../../../ci/values-profiles/k8sosquery/nodegroups.yaml]
    set: {daemonset.tolerations: []}
    asserts: [{notExists: {path: spec.template.spec.tolerations}}]
EOF
  run_check coverage
  want_rc 0; want_text "--- + generated tests of PR #70"
  want_text "k8sosquery branches: 67/67 blocks fully covered"
  want_no_text "NOT COVERED  daemonset-nodegroups.yaml:100 "
  ! ls charts/*/tests/pr70_generated_test.yaml >/dev/null 2>&1 || fail_if "generated test copy left in charts/*/tests after the coverage stage"
  run_check unit
  want_rc 0; want_text "Tests:       285 passed, 4 skipped, 289 total"
}
t "[pr][coverage] committed generated tests of the PR -> counted by coverage like by unit (66/67 -> 67/67), copy removed after" \
  "write ci/generated/pr-70/k8sosquery_test.yaml, SPEC_FILE=ci/specs/pr-70.yaml ci/scripts/pr-checks.sh coverage" \
  test_coverage_counts_generated_tests

# Situation: the branch self-check fails (simulated: the copy's marker inserter puts markers into value
#            helpers, which changes the chart output) – the branch numbers cannot be trusted.
# Expect:    stage FAILED, exit 2 (red, even in report-only mode): a wrong measurement must never look green.
#            The keys measure still runs and reports.
test_coverage_selfcheck_red() {
  sed -i 's/-v exclude="\$exclude"/-v exclude=""/' ci/scripts/lib/coverage-branches.sh
  run_check coverage
  want_rc 2; want_text "STAGE coverage: FAILED"; want_text "SELF-CHECK FAIL"; want_text "k8sosquery keys: "
}
t "[pr][coverage] branch self-check fails -> coverage FAILED (red even in report-only mode), keys still reported" \
  "in a copy: coverage-branches.sh passes exclude=\"\", then ci/scripts/pr-checks.sh coverage" test_coverage_selfcheck_red

# ================================================================ MUTATION ===
# The copy as the Chart branch stage leaves it: charts committed as "main" in refs/chart-under-test/main, then the
# developer's change on top (not committed – use-chart-branch.sh does not commit either).
chart_main_ref() {
  "${G[@]}" add -A charts && "${G[@]}" commit -qm "main charts" && "${G[@]}" update-ref refs/chart-under-test/main HEAD \
    || fail_if "test setup: could not create refs/chart-under-test/main"
}

# Situation: no CHART_BRANCH (Jenkins default) with MUTATION unset/changed; MUTATION=off.
# Expect:    PASSED in seconds with "nothing to measure" (no developer change); the CPU count is printed; the
#            report says so in one case per chart, classname coverage.mutations.<chart> (passed for nothing to measure,
#            skipped for off) – never an empty report, and always the same Jenkins package as real results.
test_mutation_nothing_or_off() {
  run_check mutation
  want_rc 0; want_text "STAGE mutation: PASSED"; want_text "MUTATION=changed; this machine has $(nproc) CPUs"
  want_text "nothing to measure: no CHART_BRANCH"; want_no_text "baseline ok"
  for c in k8sosquery kubequery; do
    grep -q "classname=\"coverage.mutations.$c\" name=\"nothing to measure (no CHART_BRANCH)\"></testcase>" ci-results/junit-mutation.xml 2>/dev/null \
      || fail_if "junit-mutation.xml: no passing 'nothing to measure' case for $c (classname coverage.mutations.$c – Jenkins groups by it)"
  done
  ENVV+=(MUTATION=off); run_check mutation
  want_rc 0; want_text "mutation testing is off (MUTATION=off)"
  [ "$(grep -c 'classname="coverage.mutations.[a-z0-9]*" name="mutation testing"><skipped message="off (MUTATION=off)"/>' ci-results/junit-mutation.xml 2>/dev/null)" = 2 ] \
    || fail_if "junit-mutation.xml: off must be one skipped case per chart"
}
t "[pr][mutation] no CHART_BRANCH -> nothing to measure (PASSED, seconds); MUTATION=off -> skipped; CPU count printed" \
  "ci/scripts/pr-checks.sh mutation; MUTATION=off ci/scripts/pr-checks.sh mutation" test_mutation_nothing_or_off

# Situation: CHART_BRANCH set and the branch changed one line of daemonset.yaml (hostNetwork: true + a trailing space:
#            same output, so every other check stays green); nothing in kubequery.
# Expect:    only that line is broken (MUTATION_BASE=refs/chart-under-test/main), both breaks killed, kubequery
#            "nothing to measure"; report only -> PASSED; junit-mutation.xml has the daemonset.yaml case.
test_mutation_changed_branch() {
  chart_main_ref
  sed -i '63s/hostNetwork: true$/hostNetwork: true /' charts/k8sosquery/templates/daemonset.yaml
  ENVV+=(CHART_BRANCH=dev-x); run_check mutation
  want_rc 0; want_text "STAGE mutation: PASSED"
  want_text "changed vs refs/chart-under-test/main: 1 template lines added/changed in 1 files (0 removed – nothing to break there); 2 breaks on them"
  want_text "k8sosquery mutations: 2/2 killed (100.0%) – 2 mutants, 2 by a unit test, 0 by the snapshot check only (0 YAML, 0 formatting), 0 survived"
  want_text "kubequery mutations: nothing to measure – no break on a line changed vs refs/chart-under-test/main"
  grep -q 'classname="coverage.mutations.k8sosquery" name="daemonset.yaml"></testcase>' ci-results/junit-mutation.xml 2>/dev/null \
    || fail_if "junit-mutation.xml: daemonset.yaml must be one passing case"
}
t "[pr][mutation] CHART_BRANCH changed one line -> only its breaks run (vs refs/chart-under-test/main), report in junit-mutation.xml" \
  "commit charts, git update-ref refs/chart-under-test/main HEAD, change daemonset.yaml:63, CHART_BRANCH=dev-x ci/scripts/pr-checks.sh mutation" \
  test_mutation_changed_branch

# Situation: survivors on the branch's changed lines (a comment inside an if no profile and no test turns on: its
#            breaks change no output – the cond-true break shows the comment, so the snapshot check kills it); then the main ref is missing
#            (Chart branch stage did not run); then a typo in MUTATION.
# Expect:    survivor = stage still PASSED (report only) with a skipped case; missing ref or bad MUTATION = red (exit 2)
#            with the reason – never "nothing to measure" when the measurement could not run.
test_mutation_survivor_and_errors() {
  chart_main_ref
  sed -i '63s/hostNetwork: true$/hostNetwork: true\n      {{- if .Values.devNeverSet }}\n      # dev note: {{ "x" }}\n      {{- end }}/' charts/k8sosquery/templates/daemonset.yaml
  ENVV+=(CHART_BRANCH=dev-x); run_check mutation
  want_rc 0; want_text "STAGE mutation: PASSED"; want_text "SURVIVED     daemonset.yaml:65"
  want_text "k8sosquery mutations: 1/3 killed (33.3%) – 3 mutants, 0 by a unit test, 1 by the snapshot check only (0 YAML, 1 formatting), 2 survived"
  grep -q 'name="daemonset.yaml"><skipped message="1 killed, 2 to fix' ci-results/junit-mutation.xml 2>/dev/null || fail_if "survivors must be a skipped daemonset.yaml case"
  "${G[@]}" update-ref -d refs/chart-under-test/main
  run_check mutation
  want_rc 2; want_text "ERROR: refs/chart-under-test/main is missing"; want_text "STAGE mutation: FAILED"
  ENVV+=(MUTATION=fulll); run_check mutation
  want_rc 2; want_text "ERROR: MUTATION must be changed, full or off (got 'fulll')"
}
t "[pr][mutation] survivor -> PASSED (report only, skipped case); no main ref or MUTATION typo -> red, exit 2" \
  "as above with an unchecked line added; then git update-ref -d refs/chart-under-test/main; then MUTATION=fulll" \
  test_mutation_survivor_and_errors

# Situation: "all" with CHART_BRANCH set, no SPEC_FILE, and the branch changed one chart line (hostNetwork + trailing
#            space: same output, every other stage stays green).
# Expect:    spec is NOT skipped: STAGE spec INCOMPLETE (chart change without a spec); every other stage passed, so
#            "all" says PR CHECKS INCOMPLETE and exits 3 – never "ALL PR CHECKS PASSED" (new behaviour untested).
test_all_branch_without_spec() {
  chart_main_ref
  sed -i '63s/hostNetwork: true$/hostNetwork: true /' charts/k8sosquery/templates/daemonset.yaml
  ENVV+=(CHART_BRANCH=dev-x MUTATION=off); run_check all
  want_rc 3; want_text "STAGE spec: INCOMPLETE"; ! grep -qE '^  spec +SKIPPED' <<<"$OUT" || fail_if "spec must not be SKIPPED when CHART_BRANCH is set"
  want_text "the branch changes charts/ (k8sosquery) but SPEC_FILE is empty"
  grep -qE '^  spec +INCOMPLETE \(new behaviour not tested yet: no spec\)' <<<"$OUT" || fail_if "summary must list spec as INCOMPLETE"
  want_text "PR CHECKS INCOMPLETE – nothing failed"
  ! grep -q "ALL PR CHECKS PASSED" <<<"$OUT" || fail_if "a change with untested new behaviour must never be ALL PR CHECKS PASSED"
  want_text "STAGE unit: PASSED"
}
t "[pr][spec] all + CHART_BRANCH changing a chart line, no SPEC_FILE -> spec INCOMPLETE (not skipped), 'PR CHECKS INCOMPLETE', exit 3" \
  "commit charts, git update-ref refs/chart-under-test/main HEAD, change daemonset.yaml:63, CHART_BRANCH=dev-x ci/scripts/pr-checks.sh all" \
  test_all_branch_without_spec

# Situation: "all" with CHART_BRANCH, no SPEC_FILE, and the change ALSO breaks an existing feature (kubequery label).
# Expect:    a real failure always wins over INCOMPLETE: spec INCOMPLETE, unit FAILED, "PR CHECKS FAILED", exit 1 –
#            never exit 3 or "INCOMPLETE" as the overall result.
test_all_branch_without_spec_and_failure() {
  chart_main_ref
  sed -i 's/app: kubequery/app: kq/' charts/kubequery/templates/deployment.yaml
  ENVV+=(CHART_BRANCH=dev-x MUTATION=off); run_check all
  want_rc 1; want_text "STAGE spec: INCOMPLETE"; want_text "STAGE unit: FAILED"; want_text "PR CHECKS FAILED"
  ! grep -q "PR CHECKS INCOMPLETE" <<<"$OUT" || fail_if "a failed stage must make the overall result FAILED, not INCOMPLETE"
}
t "[pr][spec] all + CHART_BRANCH, no SPEC_FILE, change also breaks a unit test -> spec INCOMPLETE, unit FAILED, overall FAILED exit 1" \
  "commit charts, git update-ref refs/chart-under-test/main HEAD, change 'app: kubequery' to 'app: kq', CHART_BRANCH=dev-x ci/scripts/pr-checks.sh all" \
  test_all_branch_without_spec_and_failure

# ================================================================ JENKINSFILE ===

# Situation: someone adds a stage to pr-checks.sh but forgets the Jenkinsfile (or the other way round).
# Expect:    this test fails – Jenkins must run exactly the stages the script defines.
test_jenkinsfile_stages_match() {
  script_stages=$(sed -n 's/^STAGES="\(.*\)"/\1/p' "$CHECK" | tr ' ' '\n' | sort)
  jenkins_stages=$(grep -o "prCheck('[a-z]*'" Jenkinsfile | sed "s/prCheck('\(.*\)'/\1/" | sort)
  [ "$script_stages" = "$jenkins_stages" ] || fail_if "script stages [$(echo $script_stages)] != Jenkinsfile stages [$(echo $jenkins_stages)]"
}
t "[pr][jenkinsfile] Jenkinsfile runs exactly the stages pr-checks.sh defines (spec generate lint unit snapshots schemas catalog coverage mutation)" \
  "compare STAGES= in ci/scripts/pr-checks.sh with prCheck('...') in Jenkinsfile" test_jenkinsfile_stages_match

# Situation: Helm-PR-watch starts PR runs with CHART_BRANCH=pr/<N> but no SPEC_FILE; QA has committed ci/specs/pr-<N>.yaml.
# Expect:    the Jenkinsfile uses that committed spec (specFileFor), a given SPEC_FILE wins, only exact pr/<N> (no leading
#            zero, nothing after it) is looked up, and SPEC_FILE is computed in the environment (after the checkout) so the
#            Spec / Generate / Validate stages and the report all see it. Behaviour of specFileFor itself: 8 Groovy cases
#            run by hand with a fake fileExists (see ci/DECISIONS.md, "SPEC_FILE from the PR number").
test_jenkinsfile_spec_from_pr() {
  grep -qF 'SPEC_FILE       = "${specFileFor((params.SPEC_FILE ?: '"''"').trim(), (params.CHART_BRANCH ?: '"''"').trim())}"' Jenkinsfile \
    || fail_if "environment SPEC_FILE must come from specFileFor(params.SPEC_FILE, params.CHART_BRANCH)"
  local f; f=$(sed -n '/^String specFileFor(String given, String branch) {/,/^}/p' Jenkinsfile)
  [ -n "$f" ] || { fail_if "function specFileFor(String given, String branch) missing"; return; }
  grep -qF 'if (given) { return given }' <<<"$f" || fail_if "a given SPEC_FILE must win"
  grep -qF 'if (branch ==~ /pr\/[1-9][0-9]*/) {' <<<"$f" || fail_if "only an exact pr/<N> (no leading zero) may be looked up"
  grep -qF 'String f = "ci/specs/pr-${branch.substring(3)}.yaml"' <<<"$f" || fail_if "the spec path must be ci/specs/pr-<N>.yaml"
  grep -qF 'if (fileExists(f)) {' <<<"$f" || fail_if "the spec must be used only when it is committed (fileExists)"
  [ "$(grep -c "return ''" <<<"$f")" = 1 ] || fail_if "no committed spec -> empty SPEC_FILE (exactly one fallback return '')"
}
t "[pr][jenkinsfile] CHART_BRANCH=pr/<N> without SPEC_FILE -> the committed ci/specs/pr-<N>.yaml is used (given SPEC_FILE wins)" \
  "grep -n 'specFileFor' Jenkinsfile" test_jenkinsfile_spec_from_pr

# Situation (review C1): CHART_BRANCH is a fork PR and someone ticks FRESH_INSTALL_TESTS or UPGRADE_TESTS.
# Expect:    both steps go through ci/scripts/origin-gate.sh first (Install Tests: the whole stage; Cluster: only the
#            upgrade step – the read-only check still runs); refused (exit 3) = UNSTABLE + reason in the title, never
#            red-or-green silence; any other exit = error. Behaviour of the gate: ci/scripts/tests/origin-gate_test.sh.
test_jenkinsfile_origin_gate() {
  local fstage; fstage=$(sed -n "/stage('Install Tests') {/,/^    }/p" Jenkinsfile)
  grep -qF "steps { script { if (originGate('fresh-install')) { freshInstall() } } }" <<<"$fstage" \
    || fail_if "Install Tests must run freshInstall() only when originGate('fresh-install') allows it"
  [ "$(grep -v '^def freshInstall() {' Jenkinsfile | grep -c 'freshInstall()')" = 1 ] || fail_if "freshInstall() must be called in exactly one place (the gated one; its definition line does not count)"
  local cstage; cstage=$(sed -n "/stage('Cluster') {/,/^    }/p" Jenkinsfile)
  grep -qF "} else if (originGate('upgrade')) {" <<<"$cstage" || fail_if "the upgrade step must be gated by originGate('upgrade')"
  [ "$(grep -c "'check upgrade'" Jenkinsfile)" = 1 ] || fail_if "'check upgrade' must be set in exactly one (gated) place"
  local g; g=$(sed -n '/^boolean originGate(String step) {/,/^}/p' Jenkinsfile)
  [ -n "$g" ] || { fail_if "no function boolean originGate(String step)"; return; }
  grep -qF 'int rc = sh(returnStatus: true, script: "ci/scripts/origin-gate.sh ${step}")' <<<"$g" || fail_if "originGate must run ci/scripts/origin-gate.sh <step> and read its exit code"
  grep -qF 'if (rc == 0) { return true }' <<<"$g" || fail_if "only exit 0 may allow the step"
  grep -qF 'unstable("REFUSED: ${step}' <<<"$g" || fail_if "a refusal must mark the stage/build UNSTABLE with REFUSED"
  grep -qF 'error("ci/scripts/origin-gate.sh ${step} exited ${rc}")' <<<"$g" || fail_if "any other exit code must be an error"
  [ "$(grep -c 'return true' <<<"$g")" = 1 ] || fail_if "originGate may return true in exactly one place (rc == 0)"
}
t "[pr][jenkinsfile] C1: Install Tests and the QA upgrade run only after ci/scripts/origin-gate.sh allows it (refused = UNSTABLE + reason)" \
  "grep -n 'originGate' Jenkinsfile" test_jenkinsfile_origin_gate

# Situation: C1b – the chart under test renders an image that is not in ci/cluster/image-allowlist.yaml.
# Expect: Install Tests exit 3 and an upgrade-refused.txt after the QA upgrade make the stage + build UNSTABLE (yellow)
# with the reason – never red (the chart may be fine), never green; any other non-zero Install Tests exit stays red.
test_jenkinsfile_image_gate() {
  local fn; fn=$(sed -n '/^def freshInstall/,/^}/p' Jenkinsfile)
  grep -qF "if (rc == 3) { imageRefused('fresh-install') } else if (rc != 0) { error(\"ci/scripts/fresh-install.sh exited \${rc}\") }" <<<"$fn" \
    || fail_if "freshInstall: exit 3 -> imageRefused('fresh-install'), any other non-zero exit -> error (red)"
  [ "$(grep -c "rc = sh(returnStatus: true, script: 'ci/scripts/fresh-install.sh')" Jenkinsfile)" = 1 ] || fail_if "fresh-install.sh must run in exactly one place (returnStatus, then the rc rule)"
  ! grep -qE "sh '+ci/scripts/fresh-install.sh'" Jenkinsfile || fail_if "a plain sh 'ci/scripts/fresh-install.sh' would turn the refusal (3) red"
  local cstage; cstage=$(sed -n "/stage('Cluster') {/,/^    }/p" Jenkinsfile)
  local a b; a=$(grep -n "clusterRun(steps, " <<<"$cstage" | cut -d: -f1)
  b=$(grep -nF "if (steps.contains('upgrade') && fileExists('ci-results/upgrade-refused.txt')) { imageRefused('upgrade') }" <<<"$cstage" | cut -d: -f1)
  [ -n "$a" ] && [ -n "$b" ] && [ "$b" -gt "$a" ] || fail_if "Cluster stage: after clusterRun, an upgrade run with ci-results/upgrade-refused.txt -> imageRefused('upgrade')"
  local g; g=$(sed -n '/^void imageRefused(String step) {/,/^}/p' Jenkinsfile)
  [ -n "$g" ] || fail_if "no imageRefused(step) function"
  grep -qF 'String f = "ci-results/${step}-refused.txt"' <<<"$g" || fail_if "imageRefused must read the reason from ci-results/<step>-refused.txt"
  grep -qF 'unstable("REFUSED: ${step} – image not allowed: ${why}")' <<<"$g" || fail_if "imageRefused must mark UNSTABLE with the reason"
  grep -qF "currentBuild.description = (currentBuild.description ?: '') + \" – \${step} REFUSED (image not allowed)\"" <<<"$g" || fail_if "imageRefused must put the refusal in the build title"
  ! grep -qE "error\(|FAILURE|currentBuild.result" <<<"$g" || fail_if "imageRefused must never make the build red"
  [ "$(grep -c "imageRefused('" Jenkinsfile)" = 2 ] || fail_if "imageRefused must be called in exactly 2 places (fresh-install, upgrade)"
}
t "[pr][jenkinsfile] C1b: image refused (Install Tests exit 3, upgrade-refused.txt after the upgrade) -> UNSTABLE + reason, never red; other Install Tests failures red" \
  "grep -n 'imageRefused\|returnStatus' Jenkinsfile" test_jenkinsfile_image_gate

# Situation: a failing stage must not stop the build before the other checks ran.
# Expect:    every prCheck runs inside catchError, and logs are archived even on failure (post always).
test_jenkinsfile_keeps_going() {
  grep -q "def prCheck(String stage, String onFail = 'FAILURE', int minutes = 30, boolean incompleteYellow = false)" Jenkinsfile || fail_if "prCheck does not default to FAILURE, 30 minutes and INCOMPLETE not allowed"
  local pc; pc=$(sed -n '/^def prCheck/,/^}/p' Jenkinsfile)
  grep -qF 'int rc = sh(returnStatus: true, script:' <<<"$pc" || fail_if "prCheck must read the exit code (returnStatus) to tell INCOMPLETE (3) from a failure"
  grep -qF 'if (rc == 3 && incompleteYellow) {' <<<"$pc" || fail_if "prCheck: exit 3 is yellow only where allowed (incompleteYellow)"
  grep -qF "unstable(\"INCOMPLETE: \${stage}" <<<"$pc" || fail_if "prCheck: INCOMPLETE must mark stage + build UNSTABLE with the word INCOMPLETE"
  grep -qF "currentBuild.description = (currentBuild.description ?: '') + ' – INCOMPLETE: new behaviour not tested (no spec)'" <<<"$pc" \
    || fail_if "prCheck: INCOMPLETE must be in the build title"
  grep -qF '} else if (rc != 0) {' <<<"$pc" && grep -qF 'error("ci/scripts/pr-checks.sh ${stage} exited ${rc}")' <<<"$pc" \
    || fail_if "prCheck: any other non-zero exit (incl. 3 where INCOMPLETE is not allowed) must fail the stage (onFail)"
  grep -q "timeout(time: minutes, unit: 'MINUTES')" <<<"$(grep -A1 "catchError(buildResult: onFail, stageResult: onFail)" Jenkinsfile)" \
    || fail_if "prCheck must be: catchError, then its own timeout inside (a timed-out stage is red, the next stages still run)"
  grep -q "timeout(time: 30, unit: 'MINUTES') { sh 'docker pull" Jenkinsfile || fail_if "docker pull has no 30-min limit (a hung download blocks the agent)"
  # read the whole range first: "grep -q" stops reading early and, with pipefail, the writing sed's SIGPIPE failed the test now and then
  local cbt; cbt=$(sed -n "/stage('Chart branch')/,/^    }/p" Jenkinsfile | sed -n "/timeout(time: 30, unit: 'MINUTES') {$/,/^        }$/p")
  [[ "$cbt" == *use-chart-branch.sh* ]] || fail_if "Chart branch step has no 30-min limit"
  grep -q "archiveArtifacts artifacts: 'ci-results/\*.log" <<<"$(grep -A4 "always {" Jenkinsfile)" || fail_if "logs not archived in post { always }"
  # piece 8: the report runs BEFORE archiving (its report.txt / report.json / slack.json are archived too)
  grep -q "buildReport()" <<<"$(grep -A4 "always {" Jenkinsfile | grep -B4 "archiveArtifacts")" || fail_if "buildReport() must run in post { always } before archiveArtifacts"
  grep -q "ci-results/\*.json" Jenkinsfile || fail_if "report.json / slack.json (ci-results/*.json) not archived"
  grep -q -- '-e K8S_VERSIONS' Jenkinsfile || fail_if "K8S_VERSIONS parameter not passed into the tool container"
  grep -q "timeout(time:" Jenkinsfile || fail_if "no build timeout – a hung download could block the agent"
  grep -q "prCheck('catalog', env.CHART_BRANCH ? 'UNSTABLE' : 'FAILURE')" Jenkinsfile || fail_if "Catalog stage must be yellow (not red) for developer branches"
}
t "[pr][jenkinsfile] failing stage -> marked red, later stages still run, logs archived, K8S_VERSIONS passed, timeout set" \
  "grep -n 'catchError\\|archiveArtifacts\\|K8S_VERSIONS\\|timeout' Jenkinsfile" test_jenkinsfile_keeps_going

# Situation: QA sets SPEC_FILE in Jenkins.
# Expect:    Spec stage runs when SPEC_FILE or CHART_BRANCH is set (D6: a chart branch without a spec is INCOMPLETE/yellow), AFTER Chart branch (so the branch's new values keys
#            exist) and BEFORE Lint; SPEC_FILE reaches the container; a rejected spec is red (default FAILURE).
test_jenkinsfile_spec() {
  grep -q "string(name: 'SPEC_FILE'" Jenkinsfile || fail_if "no SPEC_FILE parameter"
  grep -q -- '-e SPEC_FILE' Jenkinsfile || fail_if "SPEC_FILE not passed into the tool container"
  grep -q "steps { prCheck('spec', 'FAILURE', 30, true) }" Jenkinsfile || fail_if "Spec stage must be red on a failure and yellow on INCOMPLETE: prCheck('spec', 'FAILURE', 30, true)"
  [ "$(grep -c ', true) }' Jenkinsfile)" = 1 ] || fail_if "only the Spec stage may turn exit 3 into yellow INCOMPLETE"
  grep -qF "return (env.SPEC_FILE ?: '') != '' || (env.CHART_BRANCH ?: '') != ''" <<<"$(grep -A1 "stage('Spec')" Jenkinsfile)" \
    || fail_if "Spec stage must run when SPEC_FILE or CHART_BRANCH is set"
  local order; order=$(grep -o "stage('[A-Za-z ]*')" Jenkinsfile | tr '\n' ' ')
  local want="stage('Tool image') stage('Chart branch') stage('Spec') stage('Generate') stage('Lint') stage('Unit Tests') stage('Snapshots') stage('Schemas') stage('Feature Catalog') stage('Coverage') stage('Test Quality') stage('Validate') stage('PR Tests') stage('Install Tests') stage('Upgrade Tests') stage('Feature Tests') stage('Cluster') "
  [ "$order" = "$want" ] || fail_if "stages must be exactly (each once, in this order): $want – got: $order"
}
t "[pr][jenkinsfile] Spec stage: with SPEC_FILE or CHART_BRANCH, after Chart branch, before Lint, red on reject, yellow INCOMPLETE without a spec" \
  "grep -n \"SPEC_FILE\\|stage('\" Jenkinsfile" test_jenkinsfile_spec

# Situation: Generate wrote a draft.
# Expect:    Jenkins Generate stage only with SPEC_FILE, marks the build UNSTABLE when NEEDS_REVIEW exists, and
#            archives ci-results/generated/** so QA can download the draft.
test_jenkinsfile_generate() {
  grep -q "env.SPEC_FILE" <<<"$(grep -A1 "stage('Generate')" Jenkinsfile)" || fail_if "Generate stage must run only when SPEC_FILE is set"
  grep -q "fileExists('ci-results/generated/NEEDS_REVIEW')" Jenkinsfile || fail_if "Generate stage must check NEEDS_REVIEW"
  grep -q "unstable(" <<<"$(grep -A2 "fileExists('ci-results/generated/NEEDS_REVIEW')" Jenkinsfile)" || fail_if "NEEDS_REVIEW must turn the build UNSTABLE"
  grep -q "ci-results/generated/\*\*" Jenkinsfile || fail_if "draft tests (ci-results/generated/**) not archived"
}
t "[pr][jenkinsfile] Generate stage: only with SPEC_FILE, NEEDS_REVIEW -> UNSTABLE, drafts archived" \
  "grep -n 'Generate\\|NEEDS_REVIEW\\|generated' Jenkinsfile" test_jenkinsfile_generate

# Situation: QA picks MUTATION in Jenkins (changed / full / off).
# Expect:    a choice parameter with changed FIRST (the default of a choice), env fallback 'changed' for the first build
#            of a new job, MUTATION reaches the container, Mutation stage red only on FAILURE (measurement failed),
#            4 h for full (the most we allow; ~40 min on a laptop), 1 h for changed; the build backstop is longer than 4 h.
test_jenkinsfile_mutation() {
  grep -q "choice(name: 'MUTATION', choices: \['changed', 'full', 'off'\]" Jenkinsfile || fail_if "no MUTATION choice parameter with changed first"
  grep -q "MUTATION        = \"\${params.MUTATION ?: 'changed'}\"" Jenkinsfile || fail_if "no env fallback MUTATION=changed (first build of a new job has no params)"
  grep -q -- '-e MUTATION' Jenkinsfile || fail_if "MUTATION not passed into the tool container"
  grep -q "stage('Test Quality') { steps { prCheck('mutation', 'FAILURE', env.MUTATION == 'full' ? 240 : 60) } }" Jenkinsfile \
    || fail_if "Mutation stage must be prCheck('mutation', 'FAILURE', full ? 240 : 60)"
  grep -q "timeout(time: 5, unit: 'HOURS')" Jenkinsfile || fail_if "build backstop must be 5 h (longer than a 4 h full mutation run)"
  ! grep -q "timeout(time: 30, unit: 'MINUTES')               //" Jenkinsfile || fail_if "old 30-min build timeout still there: it would stop every full mutation run"
}
t "[pr][jenkinsfile] Mutation stage: MUTATION choice (changed default), passed to the container, 4 h for full, 5 h backstop" \
  "grep -n 'MUTATION\\|timeout' Jenkinsfile" test_jenkinsfile_mutation

# Situation: D5b step 4 closed every gap, so Jenkins runs the coverage measures as a GATE.
# Expect:    boolean parameter COVERAGE_GATE, default true; passed into the tool container as 1 unless it is explicitly
#            false (the first build of a new job has no params -> gate ON, never silently report only).
test_jenkinsfile_gate() {
  grep -q "booleanParam(name: 'COVERAGE_GATE', defaultValue: true," Jenkinsfile || fail_if "no COVERAGE_GATE boolean parameter with default true"
  grep -qF -- "-e COVERAGE_GATE=\${params.COVERAGE_GATE == false ? '0' : '1'}" Jenkinsfile \
    || fail_if "COVERAGE_GATE must reach the container as 1 unless the parameter is explicitly false"
}
t "[pr][jenkinsfile] COVERAGE_GATE parameter (default on) passed to the container; missing param = gate on" \
  "grep -n COVERAGE_GATE Jenkinsfile" test_jenkinsfile_gate

# Situation: E1 – QA ticks CLUSTER_TESTS to run the read-only smoke check on the QA cluster.
# Expect:    off by default (no cluster access unless asked); the stage runs cluster-run.sh with a known step, last;
#            kubeconfig from the Secret-file credential qa-cluster-kubeconfig, mounted read-only, never put into the
#            Groovy string (would show in the log); this build is the lock holder; the container has a fixed name and
#            --init, and a finally block stops it (Jenkins Abort stops only the docker CLI – without this the lock is
#            not released); 45-min limit (30 min lock wait + steps); red on failure; baseline archived; and NO
#            disableConcurrentBuilds (the lock serialises cluster use – render-only builds must not queue).
test_jenkinsfile_cluster() {
  grep -q "booleanParam(name: 'CLUSTER_TESTS', defaultValue: false," Jenkinsfile || fail_if "no CLUSTER_TESTS boolean parameter with default false"
  grep -qF "when { expression { return params.CLUSTER_TESTS == true || params.UPGRADE_TESTS == true } }" <<<"$(grep -A1 "stage('Cluster')" Jenkinsfile)" \
    || fail_if "Cluster stage must run only when CLUSTER_TESTS (or UPGRADE_TESTS) is ticked (missing param = off)"
  local cstage; cstage=$(sed -n "/stage('Cluster')/,/^    }/p" Jenkinsfile)
  grep -qF "clusterRun(steps, " <<<"$cstage" || fail_if "Cluster stage does not call clusterRun(steps, <minutes>)"
  local steps; steps=$(grep -oE "steps = '[a-z ]+'" <<<"$cstage" | sed "s/steps = '\(.*\)'/\1/")
  [ -n "$steps" ] || fail_if "Cluster stage sets no steps ('check' ...)"
  local known; known=$(sed -n 's/.*for s in "\$@"; do case \$s in \([a-z|]*\)) ;; \*).*/\1/p' ci/scripts/cluster-run.sh | tr '|' ' ')
  for st in $steps; do [[ " $known " == *" $st "* ]] || fail_if "clusterRun step '$st' is not a cluster-run.sh step ($known)"; done
  grep -qF "file(credentialsId: 'qa-cluster-kubeconfig', variable: 'CLUSTER_KUBECONFIG')" Jenkinsfile || fail_if "kubeconfig must come from the Secret-file credential qa-cluster-kubeconfig"
  grep -qF -- '-v "\$CLUSTER_KUBECONFIG":/run/helm-automation/kubeconfig:ro -e KUBECONFIG=/run/helm-automation/kubeconfig' Jenkinsfile \
    || fail_if "kubeconfig must be mounted read-only and given as KUBECONFIG, via the shell variable (\\\$CLUSTER_KUBECONFIG)"
  ! grep -qE '\$\{(env\.)?CLUSTER_KUBECONFIG\}' Jenkinsfile || fail_if "kubeconfig path interpolated by Groovy – Jenkins warns and it may leak into the log"
  grep -qF '"LOCK_HOLDER=jenkins:${env.JOB_NAME}#${env.BUILD_NUMBER}"' Jenkinsfile || fail_if "lock holder must be this build (jenkins:<job>#<build>)"
  grep -qF -- '-e LOCK_HOLDER -e LOCK_INFO' Jenkinsfile || fail_if "LOCK_HOLDER / LOCK_INFO not passed into the container"
  grep -qF 'docker run --rm --init --name "\$CLUSTER_CONTAINER"' Jenkinsfile || fail_if "cluster container needs --rm --init and the fixed name (abort handling)"
  grep -qF 'ci/scripts/cluster-run.sh ${steps}' Jenkinsfile || fail_if "the container must run ci/scripts/cluster-run.sh <steps>"
  # read first: "grep -q" stops reading early and, with pipefail, the writing grep's SIGPIPE failed the test now and then
  local fin3 fin6; fin3=$(grep -A3 "} finally {" Jenkinsfile); fin6=$(grep -A6 "} finally {" Jenkinsfile)
  grep -q 'docker inspect "\$CLUSTER_CONTAINER"' <<<"$fin3" || fail_if "finally block must check whether the container still runs"
  grep -qF 'docker stop -t 90 "$CLUSTER_CONTAINER"' <<<"$fin6" || fail_if "finally block must stop the container (TERM, 90 s grace) – else an abort leaves the lock held"
  grep -qF "def clusterRun(String steps, int minutes = 45) {" Jenkinsfile || fail_if "clusterRun must default to a 45-min limit (30 min lock wait + check)"
  grep -q "timeout(time: minutes, unit: 'MINUTES')" <<<"$(sed -n '/^def clusterRun/,/^}/p' Jenkinsfile | sed -n '/try {/,/} finally {/p')" || fail_if "cluster step needs its time limit inside the try"
  grep -qF "clusterRun(steps, steps.contains('upgrade') ? 120 : 45)" <<<"$cstage" || fail_if "Cluster stage: 45 min for check + agents, 120 min with the upgrade (30 lock + ~25 per release + 3 x 5 min agent checks per release, worst case)"
  grep -q "catchError(buildResult: 'FAILURE', stageResult: 'FAILURE')" <<<"$(sed -n '/^def clusterRun/,/^}/p' Jenkinsfile)" \
    || fail_if "Cluster stage must be red (FAILURE) on failure and let the build finish (catchError)"
  grep -q "ci-results/cluster/\*\*" Jenkinsfile || fail_if "ci-results/cluster/** (baseline.json) not archived"
  ! grep -q "disableConcurrentBuilds" Jenkinsfile || fail_if "disableConcurrentBuilds would queue every PR build – the cluster lock already serialises cluster use"
  local pdef edef; pdef=$(sed -n "s/.*string(name: 'TOOL_IMAGE', defaultValue: '\([^']*\)'.*/\1/p" Jenkinsfile)
  edef=$(sed -n "s/.*TOOL_IMAGE *= \"\${params.TOOL_IMAGE ?: '\([^']*\)'}\".*/\1/p" Jenkinsfile)
  [ -n "$pdef" ] && [ "$pdef" = "$edef" ] || fail_if "TOOL_IMAGE parameter default ('$pdef') and env fallback ('$edef') must be the same image"
  [ "$pdef" != "bparekhuptycs/kspm:helm-ci-tools-1.0" ] || fail_if "TOOL_IMAGE default is 1.0 – it has no kubectl/helm4, every CLUSTER_TESTS build would fail its preflight"
}
t "[pr][jenkinsfile] Cluster stage (E1): CLUSTER_TESTS off by default, credential ro, build = lock holder, abort stops container, 45 min, red, baseline archived" \
  "grep -n 'CLUSTER\\|clusterRun\\|finally' Jenkinsfile" test_jenkinsfile_cluster

# Situation: E3 – QA ticks UPGRADE_TESTS to upgrade the QA cluster's releases to this build's charts and roll back.
# Expect:    off by default; the Cluster stage runs for it (the read-only check must run first, so 'check upgrade' in
#            that order); upgrade added ONLY when nothing is red yet (a chart that failed lint/unit/fresh install is not
#            put on the shared cluster – the build says why); 120 min; every helm/kubectl call stays in the scripts.
#            Without the upgrade the steps are 'check agents' (the upgrade runs the agent checks itself).
test_jenkinsfile_upgrade() {
  grep -q "booleanParam(name: 'UPGRADE_TESTS', defaultValue: false," Jenkinsfile || fail_if "no UPGRADE_TESTS boolean parameter with default false"
  local cstage; cstage=$(sed -n "/stage('Cluster')/,/^    }/p" Jenkinsfile)
  grep -qF "params.UPGRADE_TESTS == true } }" <<<"$cstage" || fail_if "Cluster stage must also run when only UPGRADE_TESTS is ticked"
  grep -qF "String steps = 'check agents'" <<<"$cstage" || fail_if "without upgrade the steps must be 'check agents' (read-only check first, then the agent checks)"
  grep -q 'check|agents|upgrade)' ci/scripts/cluster-run.sh || fail_if "cluster-run.sh does not know the step 'agents'"
  grep -qF "steps = 'check upgrade'" <<<"$cstage" || fail_if "with UPGRADE_TESTS the steps must be 'check upgrade' (check first)"
  # C1: the else branch is now "else if (originGate('upgrade'))" – upgrade only when nothing is red AND the gate allows it
  [ "$(awk 'index($0, "currentBuild.currentResult == '"'"'FAILURE'"'"'") {f=1} f && index($0, "} else if (originGate('"'"'upgrade'"'"')) {") {e=1}
       e && index($0, "steps = '"'"'check upgrade'"'"'") {print "ok"; exit}' <<<"$cstage")" = ok ] \
    || fail_if "upgrade must be added only in the 'else if (originGate(upgrade))' branch of 'currentBuild.currentResult == FAILURE'"
  grep -qF "UPGRADE_TESTS: SKIPPED – an earlier stage is red" <<<"$cstage" || fail_if "the build must say why the upgrade was skipped"
  ! grep -qE "helm4? (upgrade|rollback)|kubectl " <<<"$cstage" || fail_if "no helm/kubectl in the Jenkinsfile – the scripts do it (tested, same on a laptop)"
  grep -q 'upgrade) ;;\|check|upgrade)' ci/scripts/cluster-run.sh || fail_if "cluster-run.sh does not know the step 'upgrade'"
}
t "[pr][jenkinsfile] Upgrade tests (E3): UPGRADE_TESTS off by default, runs the Cluster stage as 'check upgrade', skipped when a stage is already red, 120 min, no helm in the Jenkinsfile; else 'check agents'" \
  "grep -n 'UPGRADE_TESTS\\|check upgrade' Jenkinsfile" test_jenkinsfile_upgrade

# Situation: E2 – QA ticks FRESH_INSTALL_TESTS to install both charts on brand-new throwaway kind clusters on the agent.
# Expect:    off by default; Kubernetes versions as a choice with 1.30 (= QA cluster) first; the stage runs
#            ci/scripts/fresh-install.sh on the agent itself (NOT in the tool image: that would need the Docker socket =
#            root on the agent) with RUN_ID = this build and FRESH_K8S from the choice; 60-min limit; red on failure
#            (catchError); a finally block removes ONLY this build's kind containers (name prefix helm-e2-b<build>-, with
#            the trailing dash so build 35 never removes build 350's) WITH their /var volumes (-v, E5: without it ~1 GB per
#            node stays on the agent); no QA credential anywhere near it.
test_jenkinsfile_fresh() {
  grep -q "booleanParam(name: 'FRESH_INSTALL_TESTS', defaultValue: false," Jenkinsfile || fail_if "no FRESH_INSTALL_TESTS boolean parameter with default false"
  grep -qF "choice(name: 'FRESH_K8S', choices: ['1.30', '1.29 1.30 1.33']," Jenkinsfile || fail_if "no FRESH_K8S choice with 1.30 first and the full list second"
  local known; known=$(sed -n 's/^    \(1\.[0-9]*\)) echo "kindest.*/\1/p' ci/scripts/fresh-install.sh | paste -sd' ')
  [ "$known" = "1.29 1.30 1.33" ] || fail_if "fresh-install.sh node images ($known) must match the FRESH_K8S full choice (1.29 1.30 1.33)"
  grep -qF "when { expression { return params.FRESH_INSTALL_TESTS == true } }" <<<"$(grep -A1 "stage('Install Tests')" Jenkinsfile)" \
    || fail_if "Install Tests stage must run only when FRESH_INSTALL_TESTS is ticked (missing param = off)"
  local fn; fn=$(sed -n '/^def freshInstall/,/^}/p' Jenkinsfile)
  [ -n "$fn" ] || fail_if "no freshInstall() function"
  grep -qF "timeout(time: 90, unit: 'MINUTES') { rc = sh(returnStatus: true, script: 'ci/scripts/fresh-install.sh') }" <<<"$fn" \
    || fail_if "the stage must run ci/scripts/fresh-install.sh directly on the agent (not in docker run), with a 90-min limit (3 clusters per Kubernetes version)"
  grep -qF '"RUN_ID=b${env.BUILD_NUMBER}"' <<<"$fn" || fail_if "RUN_ID must be b<build> (cluster names helm-e2-b<build>-...)"
  grep -qF '"FRESH_K8S=${params.FRESH_K8S ?: '"'1.30'"'}"' <<<"$fn" || fail_if "FRESH_K8S must come from the choice, 1.30 when missing"
  grep -qF '"FRESH_PREFIX=helm-e2-b${env.BUILD_NUMBER}-"' <<<"$fn" || fail_if "cleanup prefix must be helm-e2-b<build>- (with the dash)"
  grep -qF "catchError(buildResult: 'FAILURE', stageResult: 'FAILURE')" <<<"$fn" || fail_if "Install Tests must be red on failure and let the build go on (catchError)"
  grep -qF 'docker ps -aq --filter "name=^${FRESH_PREFIX}"' <<<"$(sed -n '/} finally {/,$p' <<<"$fn")" || fail_if "finally block must find this build's kind containers by name prefix"
  grep -qF 'docker rm -f -v $left' <<<"$(sed -n '/} finally {/,$p' <<<"$fn")" || fail_if "finally block must remove the left-over kind containers WITH their volumes (docker rm -f -v)"
  ! grep -nE 'docker rm( -f)? \$' Jenkinsfile ci/JENKINS_SETUP.md || fail_if "a 'docker rm' of kind containers without -v leaves each node's /var volume (~1 GB) behind (E5)"
  grep -qF "if (rc == 3 && fileExists('ci-results/fresh-install-not-tested.txt')) { installNotTested() }" <<<"$fn" || fail_if "exit 3 because of images must not be called 'image not allowed'"
  local nt; nt=$(sed -n '/^void installNotTested/,/^}/p' Jenkinsfile)
  grep -qF "unstable(" <<<"$nt" && grep -qF "readFile('ci-results/fresh-install-not-tested.txt')" <<<"$nt" && ! grep -qE "error\(|FAILURE" <<<"$nt" || fail_if "installNotTested: yellow with the reason, never red"
  ! grep -qE "credentialsId|KUBECONFIG|docker run" <<<"$fn" || fail_if "freshInstall must not use the QA credential, a kubeconfig or docker run"
  local order; order=$(grep -oE "stage\('(Install Tests|Cluster)'\)" Jenkinsfile | paste -sd' ')
  [ "$order" = "stage('Install Tests') stage('Cluster')" ] || fail_if "Install Tests must come right before Cluster, got: $order"
}
test_jenkinsfile_images() {
  local s; for s in "$(sed -n "/stage('PR Tests') {/,/^    }/p" Jenkinsfile)" "$(sed -n '/^def freshInstall/,/^}/p' Jenkinsfile)" "$(sed -n '/^def upgradeMatrix/,/^}/p' Jenkinsfile)" "$(sed -n '/^def clusterFeatures/,/^}/p' Jenkinsfile)"; do
    grep -qE '^ *withEnv\(\["RUN_ID=.*"KIND_PRELOAD=1"\]\) \{' <<<"$s" || fail_if "images must be downloaded once by the agent, not by every cluster: $(head -1 <<<"$s")"; done
  [ "$(grep -c '"KIND_PRELOAD=1"' Jenkinsfile)" = 4 ] || fail_if "KIND_PRELOAD=1 in exactly the 4 stages with temporary clusters"
}
t "[pr][jenkinsfile] all 4 stages with temporary clusters copy the images from the agent (Docker Hub limit)" "grep -n KIND_PRELOAD Jenkinsfile" test_jenkinsfile_images
t "[pr][jenkinsfile] Install Tests stage (E2): off by default, FRESH_K8S choice 1.30 first, script on the agent, 60 min, red, finally removes only this build's clusters" \
  "grep -n 'FRESH\\|freshInstall' Jenkinsfile" test_jenkinsfile_fresh

# Situation: H4 – release check: tick UPGRADE_MATRIX to upgrade the released versions to this build on kind.
# Expect:    off by default; the stage runs only when ticked and only when originGate('upgrade-matrix') allows it (fork
#            code never on a cluster); ci/scripts/upgrade-matrix.sh on the agent itself (not docker run: Docker socket =
#            root), RUN_ID = this build, 120-min limit; exit 3 -> yellow, other non-zero -> red (catchError); a finally
#            block removes ONLY this build's clusters (prefix helm-um-b<build>- with the dash) WITH their volumes; no QA
#            credential; the report gets UPGRADE_MATRIX; it comes after Install Tests and before Cluster.
test_jenkinsfile_upgrade_matrix() {
  grep -q "booleanParam(name: 'UPGRADE_MATRIX', defaultValue: false," Jenkinsfile || fail_if "no UPGRADE_MATRIX boolean parameter with default false"
  local st; st=$(sed -n "/stage('Upgrade Tests')/,/^    }/p" Jenkinsfile)
  grep -qF "when { expression { return params.UPGRADE_MATRIX == true } }" <<<"$st" || fail_if "Upgrade Tests stage must run only when UPGRADE_MATRIX is ticked"
  grep -qF "steps { script { if (originGate('upgrade-matrix')) { upgradeMatrix() } } }" <<<"$st" || fail_if "Upgrade Tests must run upgradeMatrix() only when originGate('upgrade-matrix') allows it"
  [ "$(grep -v '^def upgradeMatrix() {' Jenkinsfile | grep -c 'upgradeMatrix()')" = 1 ] || fail_if "upgradeMatrix() must be called in exactly one place (the gated one)"
  local fn; fn=$(sed -n '/^def upgradeMatrix/,/^}/p' Jenkinsfile)
  [ -n "$fn" ] || fail_if "no upgradeMatrix() function"
  grep -qF "timeout(time: 120, unit: 'MINUTES') { rc = sh(returnStatus: true, script: 'ci/scripts/upgrade-matrix.sh') }" <<<"$fn" \
    || fail_if "the stage must run ci/scripts/upgrade-matrix.sh directly on the agent with a 120-min limit"
  grep -qF '"RUN_ID=b${env.BUILD_NUMBER}"' <<<"$fn" || fail_if "RUN_ID must be b<build> (cluster names helm-um-b<build>-...)"
  grep -qF '"UM_PREFIX=helm-um-b${env.BUILD_NUMBER}-"' <<<"$fn" || fail_if "cleanup prefix must be helm-um-b<build>- (with the dash)"
  grep -qF "if (rc == 3) { unstable(" <<<"$fn" || fail_if "exit 3 (something could not be checked) -> UNSTABLE"
  grep -qF 'else if (rc != 0) { error("ci/scripts/upgrade-matrix.sh exited ${rc}") }' <<<"$fn" || fail_if "any other non-zero exit -> error (red)"
  grep -qF "catchError(buildResult: 'FAILURE', stageResult: 'FAILURE')" <<<"$fn" || fail_if "red on failure and the build goes on (catchError)"
  grep -qF 'docker ps -aq --filter "name=^${UM_PREFIX}"' <<<"$(sed -n '/} finally {/,$p' <<<"$fn")" || fail_if "finally block must find this build's kind containers by name prefix"
  grep -qF 'docker rm -f -v $left' <<<"$(sed -n '/} finally {/,$p' <<<"$fn")" || fail_if "finally block must remove the left-over containers WITH their volumes"
  ! grep -qE "credentialsId|KUBECONFIG|docker run" <<<"$fn" || fail_if "upgradeMatrix must not use the QA credential, a kubeconfig or docker run"
  grep -qF -- '-e UPGRADE_MATRIX=${params.UPGRADE_MATRIX}' Jenkinsfile || fail_if "the report (pr-report.sh) must get UPGRADE_MATRIX, else an asked-for matrix is never checked"
  local order; order=$(grep -oE "stage\('(Install Tests|Upgrade Tests|Cluster)'\)" Jenkinsfile | paste -sd' ')
  [ "$order" = "stage('Install Tests') stage('Upgrade Tests') stage('Cluster')" ] || fail_if "order must be Install Tests, Upgrade Tests, Cluster – got: $order"
}
t "[pr][jenkinsfile] Upgrade Tests stage (H4): off by default, origin-gated, script on the agent, 120 min, exit 3 yellow / else red, finally removes only this build's clusters, report told" \
  "grep -n 'UPGRADE_MATRIX\\|upgradeMatrix' Jenkinsfile" test_jenkinsfile_upgrade_matrix

# Situation: tick CLUSTER_FEATURES to try the customer options on kind. Expect: the same rules as the Upgrade Tests stage.
test_jenkinsfile_cluster_features() {
  grep -q "booleanParam(name: 'CLUSTER_FEATURES', defaultValue: false," Jenkinsfile || fail_if "no CLUSTER_FEATURES boolean parameter with default false"
  local st; st=$(sed -n "/stage('Feature Tests')/,/^    }/p" Jenkinsfile)
  grep -qF "when { expression { return params.CLUSTER_FEATURES == true } }" <<<"$st" || fail_if "the stage must run only when CLUSTER_FEATURES is ticked"
  grep -qF "steps { script { if (originGate('cluster-features')) { clusterFeatures() } } }" <<<"$st" || fail_if "clusterFeatures() only when originGate('cluster-features') allows it"
  [ "$(grep -v '^def clusterFeatures() {' Jenkinsfile | grep -c 'clusterFeatures()')" = 1 ] || fail_if "clusterFeatures() must be called in exactly one place (the gated one)"
  local fn; fn=$(sed -n '/^def clusterFeatures/,/^}/p' Jenkinsfile)
  grep -qF "timeout(time: 90, unit: 'MINUTES') { rc = sh(returnStatus: true, script: 'ci/scripts/cluster-features.sh') }" <<<"$fn" || fail_if "the script must run directly on the agent with a 90-min limit"
  grep -qF '"RUN_ID=b${env.BUILD_NUMBER}"' <<<"$fn" || fail_if "RUN_ID must be b<build>"
  grep -qF '"CF_LEFT=helm-cf-b${env.BUILD_NUMBER}-"' <<<"$fn" || fail_if "cleanup prefix must be helm-cf-b<build>- (with the dash)"
  grep -qF "if (rc == 3) { unstable(" <<<"$fn" || fail_if "exit 3 -> UNSTABLE"
  grep -qF 'else if (rc != 0) { error("ci/scripts/cluster-features.sh exited ${rc}") }' <<<"$fn" || fail_if "any other non-zero exit -> error (red)"
  grep -qF "catchError(buildResult: 'FAILURE', stageResult: 'FAILURE')" <<<"$fn" || fail_if "red on failure and the build goes on"
  grep -qF 'docker ps -aq --filter "name=^${CF_LEFT}"' <<<"$(sed -n '/} finally {/,$p' <<<"$fn")" || fail_if "finally must find this build's kind containers by name prefix"
  grep -qF 'docker rm -f -v $left' <<<"$(sed -n '/} finally {/,$p' <<<"$fn")" || fail_if "finally must remove them WITH their volumes"
  ! grep -qE "credentialsId|KUBECONFIG|docker run" <<<"$fn" || fail_if "no QA credential, kubeconfig or docker run"
  grep -qF -- '-e CLUSTER_FEATURES=${params.CLUSTER_FEATURES}' Jenkinsfile || fail_if "the report must get CLUSTER_FEATURES"
  local order; order=$(grep -oE "stage\('(Upgrade Tests|Feature Tests|Cluster)'\)" Jenkinsfile | paste -sd' ')
  [ "$order" = "stage('Upgrade Tests') stage('Feature Tests') stage('Cluster')" ] || fail_if "order must be Upgrade Tests, Feature Tests, Cluster – got: $order"
}
t "[pr][jenkinsfile] Feature Tests stage: off by default, origin-gated, script on the agent, 90 min, exit 3 yellow / else red, finally removes only this build's clusters, report told" \
  "grep -n 'CLUSTER_FEATURES\\|clusterFeatures' Jenkinsfile" test_jenkinsfile_cluster_features

# Situation: E5 – the agent died in the middle of a Install Tests build, so its kind clusters were never deleted.
# Expect:    EVERY build (not only Install Tests ones) runs ci/scripts/sweep-kind.sh in the first stage, on the agent
#            (kind containers live in the agent's Docker, not in the tool image), after git clean; it can never fail
#            the build (|| true); no settings passed, so the safe default of 6 h applies.
test_jenkinsfile_sweep() {
  local first; first=$(sed -n "/stage('Tool image')/,/stage('/p" Jenkinsfile | sed '$d')
  [ -n "$first" ] || fail_if "no stage 'Tool image'"
  [ "$(grep -oE "stage\('[^']+'\)" Jenkinsfile | head -1)" = "stage('Tool image')" ] || fail_if "'Tool image' must be the first stage"
  grep -qxF "        sh 'ci/scripts/sweep-kind.sh || true'" <<<"$first" || fail_if "the first stage must run: sh 'ci/scripts/sweep-kind.sh || true' (on the agent, never failing the build)"
  ! grep -q "when" <<<"$first" || fail_if "the first stage must not have a 'when' (the sweep runs in every build)"
  local nclean nsweep; nclean=$(grep -n "git clean" <<<"$first" | cut -d: -f1); nsweep=$(grep -n "sweep-kind.sh" <<<"$first" | cut -d: -f1 | head -1)
  [ -n "$nclean" ] && [ -n "$nsweep" ] && [ "$nsweep" -gt "$nclean" ] || fail_if "the sweep must run after git clean"
  [ "$(grep -c 'sweep-kind.sh' Jenkinsfile | tr -d ' ')" -ge 1 ] && ! grep -q "SWEEP_HOURS\|SWEEP_DRY_RUN" Jenkinsfile || fail_if "the Jenkinsfile must not change SWEEP_HOURS / SWEEP_DRY_RUN (safe default 6 h)"
  [ -x ci/scripts/sweep-kind.sh ] || fail_if "ci/scripts/sweep-kind.sh must be executable"
}
t "[pr][jenkinsfile] Sweep (E5): every build runs sweep-kind.sh in the first stage, after git clean, never fails the build, default 6 h" \
  "grep -n 'sweep-kind' Jenkinsfile" test_jenkinsfile_sweep

# Situation: coverage stage with the gate on (as in Jenkins): first the repo as committed (no gaps), then a new values
#            key probeKnob that a template reads and no test sets.
# Expect:    no gaps -> PASSED, exit 0; the gap -> stage FAILED (exit 1) with the key as a JUnit failure – a developer
#            who adds a setting without a test gets a red build.
test_coverage_gate() {
  ENVV+=(COVERAGE_GATE=1); run_check coverage
  want_rc 0; want_text "STAGE coverage: PASSED"; want_text "PASSED: every key is covered or a listed exception."
  yq -i '.probeKnob = "x"' charts/k8sosquery/values.yaml
  echo '# {{ .Values.probeKnob }}' >> charts/k8sosquery/templates/daemonset.yaml
  run_check coverage
  want_rc 1; want_text "STAGE coverage: FAILED"
  grep -q 'name="probeKnob"><failure message="NOT COVERED' ci-results/junit-coverage.xml 2>/dev/null || fail_if "gap probeKnob must be a JUnit failure with the gate on"
}
t "[pr][coverage] COVERAGE_GATE=1: repo as committed -> PASSED; new key without a test -> FAILED, JUnit failure" \
  "COVERAGE_GATE=1 ci/scripts/pr-checks.sh coverage (then add probeKnob to values.yaml + a template)" test_coverage_gate

# ================================================================= SUMMARY ===
# Piece 8b: Validate + PR Tests stages – after Test Quality, before Install Tests; only for a CHART_BRANCH build;
# validate in the tool image, scenarios on the agent; exit 1 red, other non-zero yellow (never green);
# CLUSTER_SCENARIOS default on; finally removes only THIS build's helm-sc-b<N>- clusters.
test_jenkinsfile_prove() {
  local order; order=$(grep -oE "stage\('(Test Quality|Validate|PR Tests|Install Tests)'\)" Jenkinsfile | tr '\n' ' ')
  [ "$order" = "stage('Test Quality') stage('Validate') stage('PR Tests') stage('Install Tests') " ] || fail_if "stage order must be Test Quality, Validate, PR Tests, Install Tests – got: $order"
  local v; v=$(sed -n "/stage('Validate')/,/^    }/p" Jenkinsfile)
  [[ "$v" == *"return (env.CHART_BRANCH ?: '') != ''"* ]] || fail_if "Validate must run only with CHART_BRANCH"
  [[ "$v" == *"prove('validate', 60)"* ]] || fail_if "Validate must call prove('validate', 60)"
  local c; c=$(sed -n "/stage('PR Tests')/,/^    }/p" Jenkinsfile)
  [[ "$c" == *"params.CLUSTER_SCENARIOS != false"* ]] || fail_if "PR Tests must be switchable by CLUSTER_SCENARIOS"
  [[ "$c" == *"prove('scenarios', 60)"* ]] || fail_if "PR Tests must call prove('scenarios', 60)"
  [[ "$c" == *'RUN_ID=b${env.BUILD_NUMBER}'* ]] || fail_if "RUN_ID must be b<build> (cluster names helm-sc-b<N>-...)"
  [[ "$c" == *'docker ps -aq --filter "name=^helm-sc-${RUN_ID}-"'* ]] || fail_if "finally must remove only this build's helm-sc-b<N>- containers"
  grep -q "booleanParam(name: 'CLUSTER_SCENARIOS', defaultValue: true," Jenkinsfile || fail_if "CLUSTER_SCENARIOS parameter (default on) missing"
  local p; p=$(sed -n '/^def prove(/,/^}/p' Jenkinsfile)
  [[ "$p" == *'"\$TOOL_IMAGE" ci/scripts/pr-prove.sh validate'* ]] || fail_if "validate must run in the tool image"
  [[ "$p" == *"sh(returnStatus: true, script: 'ci/scripts/pr-prove.sh scenarios')"* ]] || fail_if "scenarios must run on the agent (kind needs its Docker)"
  [[ "$p" == *'if (rc == 1) {'* && "$p" == *'error('* ]] || fail_if "exit 1 must turn the stage red"
  [[ "$p" == *'} else if (rc != 0) {'* && "$p" == *'unstable('* ]] || fail_if "any other non-zero exit must be yellow (never green)"
  [[ "$p" != *"withCredentials"* ]] || fail_if "prove must never see credentials (it runs PR code)"
}
t "[pr][jenkinsfile] 8b: Validate (tool image) + PR Tests (agent, CLUSTER_SCENARIOS, own clusters removed) after Test Quality; 1 red, other yellow, no credentials" \
  "sed -n \"/stage('Validate')/,/^def prCheck/p\" Jenkinsfile" test_jenkinsfile_prove

# Situation: a build finished – QA must see EVERY test case by name, its result and how to run it again.
# Expect:    buildReport() calls testCaseList() AFTER pr-report.sh (the list shows its verdict) and BEFORE Slack (the
#            message gets the link); test-report.sh in the tool image, no credentials, 5-min limit; exit 0 -> links in
#            the log; 3 or anything else -> yellow, never green; ci-results/*.html archived.
test_jenkinsfile_test_case_list() {
  local b; b=$(sed -n '/^def buildReport()/,/^}/p' Jenkinsfile)
  local order; order=$(grep -noE "ci/scripts/pr-report.sh|testCaseList\(\)|sendSlack\(" <<<"$b" | cut -d: -f2 | paste -sd' ')
  [ "$order" = "ci/scripts/pr-report.sh testCaseList() sendSlack(" ] || fail_if "buildReport order must be pr-report.sh, testCaseList(), sendSlack() – got: $order"
  local f; f=$(sed -n '/^def testCaseList()/,/^}/p' Jenkinsfile)
  [ -n "$f" ] || fail_if "no testCaseList() function"
  [[ "$f" == *'"$TOOL_IMAGE" ci/scripts/test-report.sh'* ]] || fail_if "test-report.sh must run in the tool image"
  [[ "$f" == *'-e CHART_BRANCH -e CHART_REPO -e SPEC_FILE -e BUILD_URL -e GIT_COMMIT -e TOOL_IMAGE'* ]] || fail_if "test-report.sh needs CHART_BRANCH, CHART_REPO, SPEC_FILE (repro lines), BUILD_URL (Slack link), GIT_COMMIT (shown on the page), TOOL_IMAGE"
  [[ "$f" == *"timeout(time: 5, unit: 'MINUTES')"* ]] || fail_if "test-report.sh must have a 5-min limit"
  [[ "$f" == *'if (rc == 0) {'*'artifact/ci-results/test-cases.html'* ]] || fail_if "exit 0 must print the link to the HTML list"
  [[ "$f" == *'} else if (rc == 3) {'*'unstable('*'} else {'*'unstable('* ]] || fail_if "exit 3 and any other exit must be yellow (never green)"
  [[ "$f" != *withCredentials* && "$f" != *"currentBuild.result = 'SUCCESS'"* ]] || fail_if "the list must never see credentials nor make the build greener"
  grep -qF "ci-results/*.html" Jenkinsfile || fail_if "test-cases.html (ci-results/*.html) not archived"
  grep -qF "ci-results/*.css" Jenkinsfile || fail_if "test-cases.css (ci-results/*.css) not archived – Jenkins would show the page without its style"
}
t "[pr][jenkinsfile] test case list: after the report, before Slack, tool image, 5 min, 0 = links, else yellow; HTML archived" \
  "sed -n '/^def testCaseList()/,/^}/p' Jenkinsfile" test_jenkinsfile_test_case_list

echo; parts_line
echo "PR check tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
