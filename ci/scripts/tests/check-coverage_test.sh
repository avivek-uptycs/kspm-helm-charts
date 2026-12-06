#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/check-coverage.sh (D5b – coverage measures; here: "keys" = values-key coverage)
#
# The "customer" is whoever reads the coverage report to decide which tests are still missing (us now,
# the Jenkins gate later). The report must be EXACT: a key no test changes must never show as covered
# (false 100%), and a key a test does change must never show as a gap (noise nobody trusts).
#
# Every test copies charts/ and ci/ to a temp folder, makes ONE change (a test file, values.yaml,
# a template or the exceptions file) and runs the check. Your working copy is never touched.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/check-coverage_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... check-coverage_test.sh "default value"
#
# Each test: Situation = what happened, Expect = what the check must do + why, Repro = by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/check-coverage.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
CHECK="ci/scripts/check-coverage.sh"
EXC=ci/coverage/exceptions.yaml
K8S_TESTS=charts/k8sosquery/tests
# Today's numbers (update when tests or values.yaml change – step 4 of D5b closes these gaps):
K8S_LINE="k8sosquery keys: 40/51 covered"
KQ_LINE="kubequery keys: 48/54 covered"

# ---------------------------------------------------------------- helpers ---
fresh_copy() {
  WORK=$(mktemp -d)
  tar -C "$REPO" -cf - charts ci | tar -C "$WORK" -xf -
  cd "$WORK" || exit 1
}
run_check() { OUT=$(env "$@" "$REPO/$CHECK" keys 2>&1); RC=$?; }    # run_check [VAR=value ...]
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_line()    { grep -qE -- "$1" <<<"$OUT" || ERR+="  - output should have a line matching: $1"$'\n'; }
want_no_line() { ! grep -qE -- "$1" <<<"$OUT" || ERR+="  - output must NOT have a line matching: $1"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }
valid_xml()    { yq -p xml --xml-strict-mode -o json '.' "$1" > /dev/null 2>&1 || fail_if "$1 is not valid XML (Jenkins would drop it)"; }
# add_test <file> <yaml body of one test (indented 2)>: a small extra suite for k8sosquery
add_test() {
  { echo "suite: coverage probe"; echo "templates: [templates/daemonset.yaml]"; echo "tests:"; printf '%s\n' "$2"; } \
    > "$K8S_TESTS/$1"
}
exceptions() { mkdir -p ci/coverage; printf '%s\n' "$1" > "$EXC"; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""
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

# Situation: repo as committed (report only, the default).
# Expect:    exit 0, today's numbers for both charts, known gaps listed, "REPORT ONLY" said clearly.
#            Pinned numbers catch a check that silently stops reading tests (it once showed 0% because
#            yq paths were counted from the top of the file – every key looked uncovered).
test_real_repo() {
  run_check
  want_rc 0; want_text "$K8S_LINE"; want_text "$KQ_LINE"
  want_line "NOT COVERED  daemonset\.containers\.name "
  want_line "NOT COVERED  serviceAccount\.create .*no effect"
  want_text "REPORT ONLY"; want_no_text "FAILED"
}
t "[keys] repo as committed -> exit 0, today's numbers ($K8S_LINE, $KQ_LINE), REPORT ONLY" \
  "ci/scripts/check-coverage.sh keys" test_real_repo

# Situation: a new test sets daemonset.containers.name (a gap today) via set:.
# Expect:    the key turns covered, count goes 40 -> 41, the covering test is named in verbose mode.
test_set_covers() {
  add_test zz_probe_test.yaml '  - it: "probe container name"
    set: {daemonset.containers.name: probe}
    asserts: [{isKind: {of: DaemonSet}}]'
  run_check COVERAGE_VERBOSE=1
  want_rc 0; want_text "k8sosquery keys: 41/51 covered"
  want_text 'covered      daemonset.containers.name  <- zz_probe_test.yaml: "probe container name"'
  want_no_line "NOT COVERED  daemonset\.containers\.name "
}
t "[keys] test sets daemonset.containers.name=probe -> key covered (41/51), covering test named" \
  "add a test with set: {daemonset.containers.name: probe}, then COVERAGE_VERBOSE=1 ci/scripts/check-coverage.sh keys" test_set_covers

# Situation: the value comes from a values: file (like the profile files), not from set:.
# Expect:    covered too, and the report says which file ("via ...").
test_values_file_covers() {
  printf 'daemonset:\n  containers:\n    resources:\n      limits:\n        cpu: 1500m\n' > ci/values-profiles/k8sosquery/zz-cpu.yaml
  add_test zz_probe_test.yaml '  - it: "probe cpu from file"
    values: [../../../ci/values-profiles/k8sosquery/zz-cpu.yaml]
    asserts: [{isKind: {of: DaemonSet}}]'
  run_check COVERAGE_VERBOSE=1
  want_rc 0
  want_text 'covered      daemonset.containers.resources.limits.cpu  <- zz_probe_test.yaml: "probe cpu from file" (via zz-cpu.yaml)'
}
t "[keys] values: file sets limits.cpu=1500m -> covered, report names the file" \
  "add a test with values: [<file with limits.cpu: 1500m>]" test_values_file_covers

# Situation: suite-level set: (applies to every test of the file).
# Expect:    counts for the key like a test-level set:.
test_suite_set_covers() {
  { echo "suite: coverage probe"; echo "templates: [templates/daemonset.yaml]"
    echo "set: {daemonset.containers.name: probe}"
    echo "tests:"; echo '  - it: "probe"'; echo '    asserts: [{isKind: {of: DaemonSet}}]'; } > "$K8S_TESTS/zz_probe_test.yaml"
  run_check
  want_no_line "NOT COVERED  daemonset\.containers\.name "
}
t "[keys] suite-level set: daemonset.containers.name -> covered" \
  "add a suite with top-level set: {daemonset.containers.name: probe}" test_suite_set_covers

# Situation: Jenkins asks for a JUnit report (report only).
# Expect:    valid XML, one case per key (51 + 54 = 105), gaps SKIPPED with "NOT COVERED", no failures
#            (report only must never turn the build red).
test_junit_report_only() {
  run_check JUNIT_FILE=out/junit-coverage.xml
  want_rc 0
  [ -f out/junit-coverage.xml ] || { fail_if "out/junit-coverage.xml not written"; return; }
  valid_xml out/junit-coverage.xml
  local n s f
  n=$(grep -c '<testcase' out/junit-coverage.xml); s=$(grep -c '<skipped' out/junit-coverage.xml); f=$(grep -c '<failure' out/junit-coverage.xml)
  [ "$n" = 105 ] || fail_if "expected 105 test cases (51 k8sosquery + 54 kubequery keys), got $n"
  [ "$s" = "$(grep -c 'NOT COVERED  ' <<<"$OUT")" ] || fail_if "skipped cases ($s) differ from NOT COVERED lines"
  [ "$f" = 0 ] || fail_if "report only must have 0 failures, got $f"
  grep -q 'classname="coverage.keys.k8sosquery" name="daemonset.containers.name"><skipped message="NOT COVERED' out/junit-coverage.xml \
    || fail_if "daemonset.containers.name not reported as skipped NOT COVERED"
}
t "[keys][junit] JUNIT_FILE set, report only -> valid XML, 105 cases, gaps skipped, 0 failures" \
  "JUNIT_FILE=out/junit-coverage.xml ci/scripts/check-coverage.sh keys" test_junit_report_only

# Situation: every gap of k8sosquery is listed as an exception with a reason; gate switched on.
# Expect:    exceptions shown as EXCEPTION, percentage counts without them (40/40 = 100%), gate PASSES.
test_all_excepted_gate_passes() {
  local body="exceptions:"
  for k in $(OUT=$("$REPO/$CHECK" keys k8sosquery 2>&1); sed -nE 's/^  NOT COVERED  ([^ ]+).*/\1/p' <<<"$OUT"); do
    body+=$'\n'"  - {measure: keys, chart: k8sosquery, item: $k, category: intent-question, reason: \"test\"}"
  done
  exceptions "$body"
  OUT=$(COVERAGE_GATE=1 "$REPO/$CHECK" keys k8sosquery 2>&1); RC=$?
  want_rc 0; want_text "k8sosquery keys: 40/40 covered (100.0%) – 51 keys, 11 exceptions, 0 not covered"
  want_line "EXCEPTION    daemonset\.containers\.name – intent-question: test"
  want_text "PASSED: every key is covered or a listed exception."
}
t "[keys][gate] all 11 k8sosquery gaps listed as exceptions + COVERAGE_GATE=1 -> 100%, exit 0" \
  "list the gaps in ci/coverage/exceptions.yaml, COVERAGE_GATE=1 ci/scripts/check-coverage.sh keys k8sosquery" test_all_excepted_gate_passes

# ================================================================ NEGATIVE ===

# Situation: a test sets limits.cpu to its DEFAULT value 1000m.
# Expect:    still NOT COVERED – setting the default proves nothing about the key.
test_default_value_not_counted() {
  add_test zz_probe_test.yaml '  - it: "probe cpu default"
    set: {daemonset.containers.resources.limits.cpu: 1000m}
    asserts: [{isKind: {of: DaemonSet}}]'
  run_check
  want_line "NOT COVERED  daemonset\.containers\.resources\.limits\.cpu "
  want_text "$K8S_LINE"
}
t "[keys] test sets limits.cpu=1000m (the default value) -> still NOT COVERED" \
  "add a test with set: {daemonset.containers.resources.limits.cpu: 1000m}" test_default_value_not_counted

# Situation: the only test that sets the key is skipped (a known-bug test), at test or suite level.
# Expect:    NOT COVERED – a skipped test checks nothing.
test_skipped_not_counted() {
  add_test zz_probe_test.yaml '  - it: "probe skipped"
    skip: {reason: "KNOWN BUG test"}
    set: {daemonset.containers.name: probe}
    asserts: [{isKind: {of: DaemonSet}}]'
  { echo "suite: coverage probe 2"; echo "templates: [templates/daemonset.yaml]"; echo "skip: {reason: whole suite}"; echo "tests:"
    echo '  - it: "probe in skipped suite"'; echo '    set: {daemonset.containers.name: probe2}'; echo '    asserts: [{isKind: {of: DaemonSet}}]'; } \
    > "$K8S_TESTS/zz_probe2_test.yaml"
  run_check
  want_line "NOT COVERED  daemonset\.containers\.name "
}
t "[keys] only a skipped test (test-level or suite-level skip) sets the key -> NOT COVERED" \
  "add a test with skip: + set: {daemonset.containers.name: probe}" test_skipped_not_counted

# Situation: gate on, gaps exist (the real repo today).
# Expect:    exit 1, FAILED with the fix, gaps reported as JUnit failures (red in Jenkins).
test_gate_fails() {
  run_check COVERAGE_GATE=1 JUNIT_FILE=out/j.xml
  want_rc 1; want_text "FAILED: cover the keys marked NOT COVERED"
  local f; f=$(grep -c '<failure' out/j.xml 2>/dev/null)
  [ "$f" = 17 ] || fail_if "expected 17 JUnit failures (11 + 6 gaps), got $f"
}
t "[keys][gate] COVERAGE_GATE=1 with 17 gaps -> exit 1, FAILED, 17 JUnit failures" \
  "COVERAGE_GATE=1 ci/scripts/check-coverage.sh keys" test_gate_fails

# Situation: an exception is listed for a key a test now covers (someone added the test, forgot the list).
# Expect:    STALE with the fix; report only -> exit 0, gate -> exit 1. Keeps the exception list honest.
test_stale_exception() {
  exceptions 'exceptions:
  - {measure: keys, chart: k8sosquery, item: daemonset.name, category: intent-question, reason: "old"}'
  run_check
  want_rc 0; want_line "STALE        daemonset\.name – listed as exception .* but covered now"
  run_check COVERAGE_GATE=1
  want_rc 1
}
t "[keys] exception for daemonset.name which a test covers -> STALE (exit 0 report, exit 1 gate)" \
  "add an exception for daemonset.name" test_stale_exception

# Situation: an exception names a key that does not exist (typo or key removed from values.yaml).
# Expect:    STALE "has no such key".
test_exception_unknown_key() {
  exceptions 'exceptions:
  - {measure: keys, chart: kubequery, item: deployment.spec.replicaz, category: equivalent, reason: "typo"}'
  run_check COVERAGE_GATE=1
  want_rc 1; want_text "STALE        deployment.spec.replicaz – listed as exception but kubequery has no such key"
}
t "[keys] exception for a key that does not exist -> STALE 'no such key', gate exit 1" \
  "add an exception for deployment.spec.replicaz" test_exception_unknown_key

# Situation: the exceptions file is wrong – unknown category, empty reason, duplicate, not YAML.
# Expect:    exit 1 every time (even in report mode), naming what to fix. An exception without a real
#            reason would hide a gap forever.
test_bad_exceptions_file() {
  exceptions 'exceptions:
  - {measure: keys, chart: k8sosquery, item: daemonset.name, category: lazy, reason: "x"}'
  run_check; want_rc 1; want_text "unknown category 'lazy'"
  exceptions 'exceptions:
  - {measure: keys, chart: k8sosquery, item: daemonset.name, category: equivalent, reason: " "}'
  run_check; want_rc 1; want_text "needs measure, chart, item, category and a reason"
  exceptions 'exceptions:
  - {measure: keys, chart: k8sosquery, item: daemonset.name, category: equivalent, reason: "a"}
  - {measure: keys, chart: k8sosquery, item: daemonset.name, category: equivalent, reason: "b"}'
  run_check; want_rc 1; want_text "duplicate exceptions: keys k8sosquery daemonset.name"
  exceptions 'exceptions: [ {broken'
  run_check; want_rc 1; want_text "is not valid YAML"
  exceptions 'exceptions:
  - {measure: keyz, chart: k8sosquery, item: daemonset.name, category: equivalent, reason: "a"}'
  run_check; want_rc 1; want_text "unknown measure 'keyz'"
}
t "[keys] exceptions file: unknown category / empty reason / duplicate / broken YAML / unknown measure -> exit 1" \
  "write a bad ci/coverage/exceptions.yaml, ci/scripts/check-coverage.sh keys" test_bad_exceptions_file

# Situation: a PR adds a new setting to values.yaml and a template reads it, but no test sets it.
# Expect:    the new key appears as NOT COVERED and the key count goes 51 -> 52.
test_new_key_without_test() {
  yq -i '.daemonset.newSetting = "x"' charts/k8sosquery/values.yaml
  echo '# {{ .Values.daemonset.newSetting }}' >> charts/k8sosquery/templates/daemonset.yaml
  run_check
  want_line 'NOT COVERED  daemonset\.newSetting \(default: "x"\)$'
  want_text "k8sosquery keys: 40/52 covered"
}
t "[keys] new values.yaml key daemonset.newSetting, no test -> NOT COVERED, 52 keys" \
  "add daemonset.newSetting to values.yaml" test_new_key_without_test

# Situation: a template reads .Values.daemonset.secretKnob that values.yaml does not declare.
# Expect:    listed as an (undeclared) key – customers can set it, so it needs a test too.
test_undeclared_key() {
  echo '# {{ .Values.daemonset.secretKnob }}' >> charts/k8sosquery/templates/daemonset.yaml
  run_check
  want_line 'NOT COVERED  daemonset\.secretKnob \(default: \(absent\)\)  \[undeclared \(read by a template, not in values.yaml\)\]$'
}
t "[keys] template reads undeclared .Values.daemonset.secretKnob -> listed as undeclared NOT COVERED" \
  "echo '# {{ .Values.daemonset.secretKnob }}' >> charts/k8sosquery/templates/daemonset.yaml" test_undeclared_key

# Situation: a key is read only inside a helper no template calls / read by nothing at all.
# Expect:    marked "no effect" with the helper name – the right test is a negative one.
test_no_effect() {
  yq -i '.deadA = "x" | .deadB = "y"' charts/k8sosquery/values.yaml
  printf '{{- define "k8sosquery.unusedProbe" -}}\n{{ .Values.deadA }}\n{{- end }}\n' >> charts/k8sosquery/templates/_helpers.tpl
  run_check
  want_line 'NOT COVERED  deadA .*\[no effect: read only by helper k8sosquery.unusedProbe, which no template calls\]'
  want_line 'NOT COVERED  deadB .*\[no effect: no template reads it\]'
  want_text "setting it changes nothing today: cover it with a negative test"
}
t "[keys] key read only by an uncalled helper / by nothing -> 'no effect' with the helper name" \
  "add deadA (read in an unused define) and deadB (unread) to values.yaml" test_no_effect

# ==================================================================== EDGE ===

# Situation: a test sets resources.requests: null (removes the whole parent map).
# Expect:    requests.cpu / requests.memory stay NOT COVERED – removing the parent does not test the
#            child's own value. (The real repo has such a test: "[resources] requests: null ...".)
test_parent_null_not_child() {
  run_check
  grep -q 'requests: null' "$K8S_TESTS/daemonset_test.yaml" || fail_if "setup: daemonset_test.yaml no longer has the requests: null test"
  want_line "NOT COVERED  daemonset\.containers\.resources\.requests\.cpu "
  want_line "NOT COVERED  daemonset\.containers\.resources\.requests\.memory "
}
t "[keys][edge] a test sets resources.requests: null -> requests.cpu/memory still NOT COVERED" \
  "grep -n 'requests: null' charts/k8sosquery/tests/daemonset_test.yaml" test_parent_null_not_child

# Situation: a test sets a sub-key of an empty-map key (extra: {} in values.yaml, test sets extra.a).
# Expect:    the empty-map key counts as covered.
test_empty_map_subkey() {
  yq -i '.extraProbe = {}' charts/k8sosquery/values.yaml
  echo '# {{ .Values.extraProbe }}' >> charts/k8sosquery/templates/daemonset.yaml
  add_test zz_probe_test.yaml '  - it: "probe extra"
    set: {extraProbe.a: b}
    asserts: [{isKind: {of: DaemonSet}}]'
  run_check
  want_no_line "NOT COVERED  extraProbe "
  want_text "k8sosquery keys: 41/52 covered"
}
t "[keys][edge] empty-map key extraProbe: {} and a test sets extraProbe.a -> covered" \
  "add extraProbe: {} to values.yaml, a test with set: {extraProbe.a: b}" test_empty_map_subkey

# Situation: a helper is only called by another helper that a template calls (helper chain).
# Expect:    the key it reads has an effect (no "no effect" mark) – calls are followed through helpers.
test_helper_chain_is_live() {
  yq -i '.chainProbe = "x"' charts/k8sosquery/values.yaml
  printf '{{- define "k8sosquery.chainInner" -}}\n{{ .Values.chainProbe }}\n{{- end }}\n{{- define "k8sosquery.chainOuter" -}}\n{{ include "k8sosquery.chainInner" . }}\n{{- end }}\n' \
    >> charts/k8sosquery/templates/_helpers.tpl
  echo '# {{ include "k8sosquery.chainOuter" . }}' >> charts/k8sosquery/templates/daemonset.yaml
  run_check
  want_line 'NOT COVERED  chainProbe \(default: "x"\)$'
}
t "[keys][edge] key read by a helper called through another helper -> has an effect (no 'no effect' mark)" \
  "add chainInner (reads chainProbe) called by chainOuter called by daemonset.yaml" test_helper_chain_is_live

# Situation: a test sets a list key (tolerations) as a whole – lists count as ONE key.
# Expect:    list items are not separate keys; the key count stays 51 with an extra list test.
test_list_is_one_key() {
  add_test zz_probe_test.yaml '  - it: "probe list"
    set: {daemonset.tolerations: [{key: a, effect: NoSchedule}, {key: b, effect: NoSchedule}]}
    asserts: [{isKind: {of: DaemonSet}}]'
  run_check
  want_text "$K8S_LINE"; want_no_text "daemonset.tolerations.0"
}
t "[keys][edge] list key set as a whole -> one key, no per-item keys, count unchanged" \
  "add a test with set: {daemonset.tolerations: [...]}" test_list_is_one_key

# Situation: no exceptions file at all.
# Expect:    treated as "no exceptions" (exit 0), not as an error.
test_no_exceptions_file() {
  rm -f "$EXC"
  run_check
  want_rc 0; want_text "0 exceptions"
}
t "[keys][edge] ci/coverage/exceptions.yaml missing -> no exceptions, exit 0" \
  "rm ci/coverage/exceptions.yaml" test_no_exceptions_file

# Situation: a test file is broken YAML.
# Expect:    exit 2 naming the file – a coverage number from half the tests would be a lie.
test_broken_test_file() {
  printf 'suite: x\ntests: [ {broken\n' > "$K8S_TESTS/zz_broken_test.yaml"
  run_check
  want_rc 2; want_text "cannot read charts/k8sosquery/tests/zz_broken_test.yaml"
}
t "[keys][edge] a test file is broken YAML -> exit 2 naming the file" \
  "printf 'tests: [ {broken' > charts/k8sosquery/tests/zz_broken_test.yaml" test_broken_test_file

# Situation: wrong usage.
# Expect:    exit 2 with a message (setup error, not a coverage result).
test_usage() {
  OUT=$("$REPO/$CHECK" 2>&1); RC=$?;                 want_rc 2; want_text "Usage:"
  OUT=$("$REPO/$CHECK" branchez 2>&1); RC=$?;        want_rc 2; want_text "unknown measure 'branchez'"
  OUT=$("$REPO/$CHECK" keys nochart 2>&1); RC=$?;    want_rc 2; want_text "unknown chart 'nochart'"
  OUT=$(cd /tmp && "$REPO/$CHECK" keys 2>&1); RC=$?; want_rc 2; want_text "run from the repo root"
}
t "[keys][usage] no args / unknown measure / unknown chart / wrong folder -> exit 2 with message" \
  "ci/scripts/check-coverage.sh" test_usage

# ================================================================= SUMMARY ===
echo
echo "Coverage check tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
