#!/usr/bin/env bash
# =============================================================================
# Tests for the JUnit reports (C4): ci/scripts/lib/junit.sh and the reports written by pr-checks.sh,
# check-snapshots.sh and validate-schemas.sh.
#
# The "customer" is whoever opens the Jenkins "Test Result" page: every failing check must appear there
# as a failed test with a clear name and the reason, known bugs as skipped, and the XML must always be
# valid (otherwise Jenkins drops the whole report). Every test copies the repo to a temp folder, makes ONE
# change, runs the checks there and inspects the XML. Your working copy is never touched.
#
# Run (from the repo root; run ci/scripts/validate-schemas.sh once first so the schema cache is warm):
#   docker run --rm --network=host -u $(id -u):$(id -g) -v $PWD:/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/junit-reports_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... junit-reports_test.sh "escape"
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/lib/junit.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
R=ci-results
G=(git -c safe.directory='*' -c user.name=ci -c user.email=ci@example.invalid)
# The catalog stage needs main's merged-PR list: rebuilt offline from the real origin/main subjects.
SUBJECTS=$(mktemp)
"${G[@]}" -C "$REPO" log origin/main --reverse --format=%s > "$SUBJECTS" 2>/dev/null
[ -s "$SUBJECTS" ] || { echo "ERROR: origin/main not found in $REPO – run 'git fetch origin main' first" >&2; exit 2; }
trap 'rm -f "$SUBJECTS"' EXIT
export MAIN_REF=main

# ---------------------------------------------------------------- helpers ---
fresh_copy() {
  WORK=$(mktemp -d)
  tar -C "$REPO" --exclude=./.git --exclude=./.debug --exclude=./ci-results -cf - . | tar -C "$WORK" -xf -
  cd "$WORK" || exit 1
  "${G[@]}" init -q -b main . && while IFS= read -r s; do "${G[@]}" commit -q --allow-empty -m "$s"; done < "$SUBJECTS"
}
pr()        { OUT=$(env K8S_VERSIONS=1.33.0 "$@" 2>&1); RC=$?; }          # pr ci/scripts/pr-checks.sh <stage> (with env)
fail_if()   { ERR+="  - $1"$'\n'; }
want_rc()   { [ "$RC" = "$1" ] || fail_if "exit code: expected $1, got $RC"; }
want_text() { grep -qF -- "$1" <<<"$OUT" || fail_if "console should contain: $1"; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || fail_if "console must NOT contain: $1"; }
valid_xml() { yq -p xml --xml-strict-mode -o json '.' "$1" > /dev/null 2>&1 || fail_if "$1 is not valid XML (Jenkins would drop it)"; }
count()     { grep -c "$2" "$1" 2>/dev/null || true; }                     # count <file> <pattern>
want_count() {   # want_count <file> <what> <pattern> <n>
  local n; n=$(count "$1" "$3"); [ "$n" = "$4" ] || fail_if "$1: expected $4 $2, got $n"; }
want_in()   { grep -qF -- "$2" "$1" 2>/dev/null || fail_if "$1 should contain: $2"; }
grace_30()  { sed -i 's/terminationGracePeriodSeconds: 10/terminationGracePeriodSeconds: 30/' charts/kubequery/templates/deployment.yaml; }
replace_first() { local n; n=$(grep -n -m1 -F -- "$2" "$1" | cut -d: -f1)
                  [ -n "$n" ] || { fail_if "test setup: '$2' not found in $1"; return 1; }; sed -i "${n}s|$2|$3|" "$1"; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""
  fresh_copy; "$fn"; cd "$REPO" || exit 1; rm -rf "$WORK"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Console (last 15 lines):"; tail -15 <<<"$OUT" | sed 's/^/    | /'
  fi
}

# ================================================================ POSITIVE ===

# Situation: clean run of all stages.
# Expect:    9 valid reports, every check is a test case (3 lint, 289+169 unit, 15 snapshots, 30 schemas,
#            56 catalog = 4 checks + 52 features, 105 coverage = 51 + 54 values keys, 161 branch coverage =
#            94 + 67 template blocks), no failures; known bugs
#            are SKIPPED (16 unit, 4 schema); a feature nothing tests would be SKIPPED in catalog (0 since D2);
#            values keys no test changes would be SKIPPED in coverage (0 since D5b step 4); template blocks that are
#            a listed exception or not measured are SKIPPED (41 = 25 exceptions + 16 not measured) – not hidden, not
#            failed. Mutation
#            (MUTATION=changed, no CHART_BRANCH): one passing case per chart "nothing to measure (no CHART_BRANCH)".
test_clean_run() {
  OUT=$(ci/scripts/pr-checks.sh all 2>&1); RC=$?   # both default K8s versions here
  want_rc 0
  for f in junit-lint junit-unit-k8sosquery junit-unit-kubequery junit-snapshots junit-schemas junit-catalog junit-coverage junit-coverage-branches junit-mutation; do
    [ -f "$R/$f.xml" ] || { fail_if "$R/$f.xml missing"; continue; }
    valid_xml "$R/$f.xml"; want_count "$R/$f.xml" failures "<failure" 0
  done
  want_count $R/junit-lint.xml test-cases "<testcase" 3
  want_count $R/junit-unit-k8sosquery.xml test-cases "<testcase" 289
  want_count $R/junit-unit-kubequery.xml test-cases "<testcase" 169
  want_count $R/junit-snapshots.xml test-cases "<testcase" 15
  want_count $R/junit-schemas.xml test-cases "<testcase" 30
  want_count $R/junit-unit-k8sosquery.xml skipped "<skipped" 4
  want_count $R/junit-unit-kubequery.xml skipped "<skipped" 12
  want_count $R/junit-schemas.xml skipped "<skipped" 4
  want_count $R/junit-catalog.xml test-cases "<testcase" 56
  want_count $R/junit-catalog.xml skipped "<skipped" 0
  want_count $R/junit-coverage.xml test-cases "<testcase" 105
  want_count $R/junit-coverage.xml skipped "<skipped" 0
  want_count $R/junit-coverage-branches.xml test-cases "<testcase" 161
  want_count $R/junit-coverage-branches.xml skipped "<skipped" 41
  want_count $R/junit-mutation.xml test-cases "<testcase" 2
  want_count $R/junit-mutation.xml skipped "<skipped" 0
}
t "[junit] clean run -> 9 valid reports, 830 test cases (3 lint, 458 unit, 15 snapshots, 30 schemas, 56 catalog, 105 + 161 coverage, 2 mutation), 0 failures, 61 skipped (20 known bugs + 41 branch exceptions/not measured)" \
  "ci/scripts/pr-checks.sh all; ls ci-results/junit-*.xml" test_clean_run

# Situation: OpenShift profiles hit known chart Bug 9 in the schema check.
# Expect:    shown as SKIPPED with bug number, jira and owner, so the Test Result page explains it.
test_known_bug_skipped() {
  pr ci/scripts/pr-checks.sh schemas
  want_in $R/junit-schemas.xml 'classname="schemas.k8s-1.33.0.k8sosquery" name="openshift"><skipped message="known chart bug #9 (jira: none yet, owner: unassigned)'
  want_in $R/junit-schemas.xml 'classname="schemas.k8s-1.33.0.kubequery" name="openshift"><skipped'
}
t "[junit][known-bug] OpenShift Bug 9 -> schema test cases SKIPPED 'known chart bug #9 (jira: none yet, owner: unassigned)'" \
  "ci/scripts/pr-checks.sh schemas; grep skipped ci-results/junit-schemas.xml" test_known_bug_skipped

# Situation: scripts run by hand on a laptop (no JUNIT_FILE).
# Expect:    no report files are written – no side effects outside Jenkins/pr-checks.
test_no_junit_by_default() {
  OUT=$(ci/scripts/check-snapshots.sh 2>&1); OUT+=$(K8S_VERSIONS=1.33.0 ci/scripts/validate-schemas.sh 2>&1)
  [ -z "$(ls $R/junit-*.xml 2>/dev/null)" ] || fail_if "report files written without JUNIT_FILE: $(ls $R)"
}
t "[junit] check-snapshots.sh / validate-schemas.sh run by hand without JUNIT_FILE -> no report files written" \
  "ci/scripts/check-snapshots.sh; ls ci-results" test_no_junit_by_default

# ================================================================ NEGATIVE ===

# Situation: branch renames the kubequery Deployment label (unit test protects it).
# Expect:    the kubequery unit report has a failure on the exact test, k8sosquery report has none.
test_unit_failure_named() {
  sed -i 's/app: kubequery/app: kq/' charts/kubequery/templates/deployment.yaml
  pr ci/scripts/pr-checks.sh unit
  want_rc 1; valid_xml $R/junit-unit-kubequery.xml
  [ "$(count $R/junit-unit-kubequery.xml "<failure")" -ge 1 ] || fail_if "no <failure> in junit-unit-kubequery.xml"
  want_count $R/junit-unit-k8sosquery.xml failures "<failure" 0
  ctx=$(grep -B3 '<failure' $R/junit-unit-kubequery.xml || true)   # no "| grep -q": with pipefail it reports SIGPIPE as failure
  grep -qF '<testcase classname="unit.kubequery.' <<<"$ctx" || fail_if "the failed unit test is not in group unit.kubequery"
  [ ! -e $R/junit-unit.xml ] || fail_if "extra placeholder report junit-unit.xml written although real reports exist"
}
t "[junit][unit] kubequery label app: kubequery -> kq -> failure in junit-unit-kubequery.xml (group unit.kubequery), none in k8sosquery" \
  "change the label, ci/scripts/pr-checks.sh unit, grep failure ci-results/junit-unit-*.xml" test_unit_failure_named

# Situation: intended change, grace period 10 -> 30.
# Expect:    the 7 kubequery profiles fail in the snapshot report and the failure text contains the diff.
test_snapshot_failure_with_diff() {
  grace_30
  pr ci/scripts/pr-checks.sh snapshots
  want_rc 1; valid_xml $R/junit-snapshots.xml
  want_count $R/junit-snapshots.xml failures "<failure" 7
  want_in $R/junit-snapshots.xml 'classname="snapshots.kubequery" name="default"><failure message="chart output changed'
  want_in $R/junit-snapshots.xml "terminationGracePeriodSeconds"
  want_in $R/junit-snapshots.xml 'classname="snapshots.k8sosquery" name="default"></testcase>'
}
t "[junit][snapshots] kubequery grace 10->30 -> 7 snapshot failures in the report, diff (terminationGracePeriodSeconds) inside, k8sosquery passed" \
  "change the grace period, ci/scripts/pr-checks.sh snapshots, open ci-results/junit-snapshots.xml" test_snapshot_failure_with_diff

# Situation: misspelled field that Kubernetes rejects.
# Expect:    schema report failure says what Kubernetes would reject.
test_schema_failure_reason() {
  replace_first charts/kubequery/templates/deployment.yaml 'replicas: 1' 'replica: 1'
  pr ci/scripts/pr-checks.sh schemas
  want_rc 1; valid_xml $R/junit-schemas.xml
  want_in $R/junit-schemas.xml "additional properties &apos;replica&apos; not allowed"
  want_in $R/junit-schemas.xml 'failure message="Kubernetes would reject a resource:'
}
t "[junit][schemas] 'replica' typo -> schema report failure 'Kubernetes would reject a resource: ... replica not allowed'" \
  "change replicas to replica, ci/scripts/pr-checks.sh schemas, grep failure ci-results/junit-schemas.xml" test_schema_failure_reason

# Situation: Chart.yaml version not SemVer.
# Expect:    lint report: kubequery values.yaml failed with helm's message, k8sosquery cases passed.
test_lint_failure() {
  replace_first charts/kubequery/Chart.yaml 'version:' 'version: not-semver #'
  pr ci/scripts/pr-checks.sh lint
  want_rc 1; valid_xml $R/junit-lint.xml
  want_in $R/junit-lint.xml 'classname="lint.kubequery" name="values.yaml"><failure message="helm lint --strict failed"'
  want_count $R/junit-lint.xml failures "<failure" 1
}
t "[junit][lint] kubequery Chart.yaml version 'not-semver' -> lint report: kubequery/values.yaml failed, others passed" \
  "set version: not-semver in charts/kubequery/Chart.yaml, ci/scripts/pr-checks.sh lint" test_lint_failure

# Situation: Bug 9 fixed in kubequery, but the known-failures entry not removed.
# Expect:    report has a failure "schemas.known-failures" asking to delete the entry.
test_stale_known_bug_reported() {
  n=$(grep -n -m1 'readOnlyRootFilesystem: false' charts/kubequery/templates/security-context-constraints.yaml | cut -d: -f1)
  sed -i "${n}a priority: null\ndefaultAddCapabilities: []\nrequiredDropCapabilities: []" charts/kubequery/templates/security-context-constraints.yaml
  pr ci/scripts/pr-checks.sh schemas
  want_rc 1; valid_xml $R/junit-schemas.xml
  want_in $R/junit-schemas.xml 'classname="schemas.known-failures" name="bug #9 (kubequery/openshift)"><failure message="known bug did not occur any more'
}
t "[junit][known-bug] Bug 9 fixed in kubequery, entry kept -> report failure 'schemas.known-failures bug #9 (kubequery/openshift)'" \
  "add the 3 SCC fields to charts/kubequery/templates/security-context-constraints.yaml, ci/scripts/pr-checks.sh schemas" test_stale_known_bug_reported

# Situation: a stage crashes before any test runs (profile file deleted -> rendering fails).
# Expect:    a report is still written with ONE failing test "<stage> stage produced no test results",
#            so the failure shows on the Test Result page instead of silently missing.
test_crash_still_reported() {
  rm ci/values-profiles/kubequery/agentless.yaml
  pr ci/scripts/pr-checks.sh snapshots
  want_rc 1; valid_xml $R/junit-snapshots.xml
  want_in $R/junit-snapshots.xml 'name="snapshots stage produced no test results"><failure'
  want_in $R/junit-snapshots.xml "agentless.yaml"
}
t "[junit][crash] snapshots stage crashes (profile file deleted) -> report with failing test 'snapshots stage produced no test results' + log tail" \
  "rm ci/values-profiles/kubequery/agentless.yaml; ci/scripts/pr-checks.sh snapshots" test_crash_still_reported

# Situation: a unit test file is broken YAML (helm-unittest cannot even load it).
# Expect:    stage fails AND some report contains a failure – never a green Test Result page.
test_unit_crash_reported() {
  printf 'suite: broken\ntests: [\n' > charts/kubequery/tests/zz_broken_test.yaml
  pr ci/scripts/pr-checks.sh unit
  want_rc 1
  fails=$(cat $R/junit-unit*.xml 2>/dev/null | grep -c "<failure" || true)
  [ "${fails:-0}" -ge 1 ] || fail_if "no failure in any unit report although the unit stage failed"
  for f in $R/junit-unit*.xml; do valid_xml "$f"; done
}
t "[junit][crash] broken unit test YAML -> unit stage fails and a report contains the failure" \
  "write 'tests: [' into charts/kubequery/tests/zz_broken_test.yaml, ci/scripts/pr-checks.sh unit" test_unit_crash_reported

# Situation: report from an earlier failed run is still in ci-results/ (laptop, or Jenkins without clean).
# Expect:    a new clean run replaces it – the Test Result page never shows an old failure.
test_stale_report_replaced() {
  mkdir -p $R; printf '<testsuites><testsuite name="old"><testcase classname="x" name="old"><failure message="old"/></testcase></testsuite></testsuites>' > $R/junit-snapshots.xml
  printf '<testsuites/>' > $R/junit-unit-old.xml
  pr ci/scripts/pr-checks.sh snapshots
  pr ci/scripts/pr-checks.sh unit
  want_rc 0; want_count $R/junit-snapshots.xml failures "<failure" 0
  [ ! -e $R/junit-unit-old.xml ] || fail_if "stale junit-unit-old.xml not removed"
}
t "[junit] stale failing reports from an earlier run -> replaced/removed by the new run" \
  "put an old failing ci-results/junit-snapshots.xml, run ci/scripts/pr-checks.sh snapshots" test_stale_report_replaced

# Situation: clean unit run – Jenkins groups test cases by the classname up to its LAST dot.
# Expect:    every unit case is in group unit.k8sosquery / unit.kubequery (not "(root)"), no extra dot
#            splits a suite (NOTES.txt -> NOTES-txt), test names and counts unchanged.
test_unit_grouping() {
  pr ci/scripts/pr-checks.sh unit
  want_rc 0
  for c in k8sosquery kubequery; do
    f=$R/junit-unit-$c.xml; valid_xml "$f"
    bad=$(grep -o 'classname="[^"]*"' "$f" | grep -v "^classname=\"unit\.$c\.[^.\"]*\"$" | sort -u)
    [ -z "$bad" ] || fail_if "$f: classnames not in group unit.$c (or with an extra dot): $bad"
  done
  want_count $R/junit-unit-k8sosquery.xml test-cases "<testcase" 289
  want_count $R/junit-unit-kubequery.xml test-cases "<testcase" 169
  want_in $R/junit-unit-kubequery.xml 'classname="unit.kubequery.NOTES-txt after install"'
  want_in $R/junit-unit-kubequery.xml 'classname="unit.kubequery.Deployment basics"'
  want_in $R/junit-unit-k8sosquery.xml 'classname="unit.k8sosquery.KNOWN BUGS (skipped until fixed)"'
}
t "[junit][unit] unit cases grouped as unit.<chart>.<suite> (not '(root)'), NOTES.txt -> NOTES-txt, 289+169 cases kept" \
  "ci/scripts/pr-checks.sh unit; grep -o 'classname=\"[^\"]*\"' ci-results/junit-unit-*.xml | sort -u" test_unit_grouping

# ============================================== DEVELOPER BRANCH WORDING (C2) ===

# Situation: Jenkins tests a developer branch (CHART_BRANCH set) with an intended change.
# Expect:    console says OUTPUT CHANGED + review (matches the yellow build), not "FAILED ... --update".
test_branch_wording() {
  grace_30
  pr env CHART_BRANCH=dev-grace ci/scripts/pr-checks.sh snapshots
  want_rc 1
  want_text "OUTPUT CHANGED by branch 'dev-grace' – a reviewer must look at the diff above (Jenkins: UNSTABLE, yellow)."
  want_text "STAGE snapshots: OUTPUT CHANGED by branch 'dev-grace'"
  want_no_text "FAILED: the chart output is different"; want_no_text "STAGE snapshots: FAILED"
}
t "[junit][branch] CHART_BRANCH set + intended change -> 'OUTPUT CHANGED by branch ... review' instead of FAILED" \
  "CHART_BRANCH=dev-grace ci/scripts/pr-checks.sh snapshots (after changing the grace period)" test_branch_wording

# Situation: same change on helm-automation itself (no CHART_BRANCH).
# Expect:    unchanged strict wording: FAILED + --update instructions (red build).
test_own_branch_wording() {
  grace_30
  pr ci/scripts/pr-checks.sh snapshots
  want_rc 1; want_text "STAGE snapshots: FAILED"; want_text "FAILED: the chart output is different"; want_no_text "OUTPUT CHANGED"
}
t "[junit][branch] no CHART_BRANCH + same change -> strict 'STAGE snapshots: FAILED' wording kept" \
  "ci/scripts/pr-checks.sh snapshots (after changing the grace period)" test_own_branch_wording

# ================================================================ LIBRARY ===

# Situation: test names / messages contain < > & " ' and control characters (e.g. NOTES test "'on'").
# Expect:    XML stays valid and the text comes back unchanged (Jenkins shows it as written).
test_escape() {
  # shellcheck source=../lib/junit.sh
  . ci/scripts/lib/junit.sh
  junit_open "$R/junit-lib.xml" "lib & <suite>"
  junit_pass "c<1>" "a & b \"q\" 'single'"
  junit_fail "c2" "fail <x>" "msg with <tag> & 'quote'" $'line1\nline2 </failure> \x01ctrl'
  junit_skip "c3" "skip" "known \"bug\" #9 <x>"
  junit_close
  valid_xml "$R/junit-lib.xml"
  local got; got=$(yq -p xml --xml-strict-mode -o json '.testsuites.testsuite.testcase[0]."+@name"' "$R/junit-lib.xml" 2>/dev/null | yq -p json -o yaml '.')
  [ "$got" = "a & b \"q\" 'single'" ] || fail_if "name not preserved: got [$got]"
  grep -q "</failure> " "$R/junit-lib.xml" && fail_if "a literal </failure> from the message broke out of the element"
  want_in "$R/junit-lib.xml" 'tests="3" failures="1" errors="0" skipped="1"'
}
t "[junit][lib] names/messages with < > & \" ' and control chars -> valid XML, text preserved, counts 3/1/1" \
  "source ci/scripts/lib/junit.sh and write such a test case" test_escape

# Situation: a name was shortened by bytes, in the middle of a "…" (busybox cut in the *_breaks.sh files; Helm-selftest #19: Jenkins
# refused the whole file). Expect: valid XML, whole special characters stay – with jq (tool image) and with iconv (the agent has no jq).
test_half_char() {
  # shellcheck source=../lib/junit.sh
  . ci/scripts/lib/junit.sh
  local tool half; half=$(printf 'whole … é 🟢 – half \342\200')
  for tool in jq iconv; do
    ( [ $tool = jq ] || command() { return 1; }
      junit_open "$R/junit-$tool.xml" "lib"; junit_pass "c1" "$half"; junit_fail "c2" "x" "$half" "$half"$'\nnext line'; junit_close )
    valid_xml "$R/junit-$tool.xml"; want_in "$R/junit-$tool.xml" 'name="whole … é 🟢 – half '; want_in "$R/junit-$tool.xml" 'next line</failure>'
    iconv -f UTF-8 -t UTF-8 "$R/junit-$tool.xml" > /dev/null 2>&1 || fail_if "$tool: broken character still in the file"
    [ ! -e "$R/junit-$tool.xml.utf8" ] || fail_if "$tool: work file left behind"
  done
}
t "[junit][lib] half a special character (text cut by bytes) -> repaired, valid XML, whole characters stay" \
  "source ci/scripts/lib/junit.sh, junit_pass c \"\$(printf 'a \\342\\200')\"" test_half_char

# Situation: junit_group edge cases – escaped text, two cases on one line, no prefix to strip,
#            empty classname, dots in test NAMES (must stay), missing file.
test_group_edges() {
  # shellcheck source=../lib/junit.sh
  . ci/scripts/lib/junit.sh
  mkdir -p $R; f=$R/g.xml
  printf '%s\n' '<testsuites><testsuite name="s.1">' \
    '<testcase classname="kq | a &amp; b.c" name="v1.2 -&gt; x"></testcase><testcase classname="other.x" name="n"></testcase>' \
    '<testcase classname="" name="e"></testcase>' '</testsuite></testsuites>' > $f
  junit_group $f unit.kq "kq | "
  valid_xml $f
  want_in $f 'classname="unit.kq.a &amp; b-c" name="v1.2 -&gt; x"'
  want_in $f 'classname="unit.kq.other-x" name="n"'
  want_in $f 'classname="unit.kq.(no suite name)" name="e"'
  want_in $f '<testsuite name="s.1">'
  junit_group $R/missing.xml unit.kq || fail_if "junit_group failed on a missing file"
  [ ! -e $R/missing.xml ] || fail_if "junit_group created a missing file"
}
t "[junit][lib] junit_group: &amp; kept, 2 cases per line, unprefixed/empty classnames, dots in names kept, missing file ignored" \
  "source ci/scripts/lib/junit.sh; junit_group <report> unit.kq 'kq | '" test_group_edges

# Situation: the XML validator used by these tests must itself be able to fail.
test_validator_catches_bad_xml() {
  mkdir -p $R; printf '<testsuites><testsuite><testcase name="a & b"></testsuite>' > $R/bad.xml
  ERR_BEFORE=$ERR; valid_xml $R/bad.xml
  [ "$ERR" != "$ERR_BEFORE" ] && ERR=$ERR_BEFORE || fail_if "valid_xml accepted broken XML – the other tests would not notice invalid reports"
}
t "[junit][lib] the XML check used by these tests rejects broken XML (unescaped &, unclosed tags)" \
  "yq -p xml . broken.xml" test_validator_catches_bad_xml

# ================================================================ JENKINSFILE ===

test_jenkinsfile() {
  J=Jenkinsfile
  grep -q "junit testResults: 'ci-results/junit-\*.xml', allowEmptyResults: true, skipMarkingBuildUnstable: true" $J \
    || fail_if "junit step missing or would change the build colour"
  grep -q "catch (NoSuchMethodError e)" $J || fail_if "no fallback when the JUnit plugin is not installed"
  grep -q "ci-results/\*.xml" $J || fail_if "XML reports not archived"
  grep -q -- "-e K8S_VERSIONS -e CHART_BRANCH" $J || fail_if "CHART_BRANCH not passed to the checks (branch wording)"
  grep -q "junit testResults" <<<"$(sed -n '/always {/,/^    }/p' $J)" || fail_if "junit step not in post { always } (would be skipped on failure)"
}
t "[junit][jenkinsfile] junit step in post always, no colour change, plugin-missing fallback, XML archived, CHART_BRANCH passed" \
  "grep -n 'junit\\|NoSuchMethodError\\|CHART_BRANCH' Jenkinsfile" test_jenkinsfile

# ================================================================= SUMMARY ===
echo
echo "JUnit report tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
