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
# Today's numbers (update when tests or values.yaml change). Since D5b step 4 the real charts have NO gaps, so a
# test that needs a gap makes its own: new_key adds a key no test sets (51 k8sosquery keys -> 52).
K8S_LINE="k8sosquery keys: 51/51 covered (100.0%) – 51 keys, 0 exceptions, 0 not covered, 0 stale, 5 covered with no effect"
KQ_LINE="kubequery keys: 54/54 covered (100.0%) – 54 keys, 0 exceptions, 0 not covered, 0 stale, 6 covered with no effect"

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
# new_key <key> <yq value>: a k8sosquery key no test sets (in values.yaml, read by daemonset.yaml) = a gap
new_key() {
  yq -i ".$1 = $2" charts/k8sosquery/values.yaml
  echo "# {{ .Values.$1 }}" >> charts/k8sosquery/templates/daemonset.yaml
}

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
# Expect:    exit 0, today's numbers for both charts (100%, no gaps), keys with no effect listed, "REPORT ONLY".
#            Pinned numbers catch a check that silently stops reading tests (it once showed 0% because
#            yq paths were counted from the top of the file – every key looked uncovered).
test_real_repo() {
  run_check
  want_rc 0; want_text "$K8S_LINE"; want_text "$KQ_LINE"
  want_line "NO EFFECT    serviceAccount\.create – set by .*no effect: read only by helper k8sosquery\.serviceAccountName"
  want_no_text "NOT COVERED  "
  want_text "REPORT ONLY"; want_no_text "FAILED"
}
t "[keys] repo as committed -> exit 0, today's numbers ($K8S_LINE, $KQ_LINE), REPORT ONLY" \
  "ci/scripts/check-coverage.sh keys" test_real_repo

# Situation: new key probeKnob (a gap: 51/52); then a new test sets it via set:.
# Expect:    the key turns covered, count goes 51/52 -> 52/52, the covering test is named in verbose mode.
test_set_covers() {
  new_key probeKnob '"x"'
  run_check
  want_text "k8sosquery keys: 51/52 covered"; want_line "NOT COVERED  probeKnob "
  add_test zz_probe_test.yaml '  - it: "probe knob"
    set: {probeKnob: y}
    asserts: [{isKind: {of: DaemonSet}}]'
  run_check COVERAGE_VERBOSE=1
  want_rc 0; want_text "k8sosquery keys: 52/52 covered"
  want_text 'covered      probeKnob  <- zz_probe_test.yaml: "probe knob"'
  want_no_line "NOT COVERED  probeKnob "
}
t "[keys] new key probeKnob (51/52), test sets it -> covered (52/52), covering test named" \
  "add probeKnob to values.yaml + a test with set: {probeKnob: y}, then COVERAGE_VERBOSE=1 ci/scripts/check-coverage.sh keys" test_set_covers

# Situation: the value comes from a values: file (like the profile files), not from set:.
# Expect:    covered too, and the report says which file ("via ...").
test_values_file_covers() {
  new_key probeCpu '"1000m"'
  printf 'probeCpu: 1500m\n' > ci/values-profiles/k8sosquery/zz-cpu.yaml
  add_test zz_probe_test.yaml '  - it: "probe cpu from file"
    values: [../../../ci/values-profiles/k8sosquery/zz-cpu.yaml]
    asserts: [{isKind: {of: DaemonSet}}]'
  run_check COVERAGE_VERBOSE=1
  want_rc 0
  want_text 'covered      probeCpu  <- zz_probe_test.yaml: "probe cpu from file" (via zz-cpu.yaml)'
}
t "[keys] values: file sets new key probeCpu=1500m -> covered, report names the file" \
  "add probeCpu: 1000m to values.yaml, a test with values: [<file with probeCpu: 1500m>]" test_values_file_covers

# Situation: suite-level set: (applies to every test of the file).
# Expect:    counts for the key like a test-level set:.
test_suite_set_covers() {
  new_key probeKnob '"x"'
  { echo "suite: coverage probe"; echo "templates: [templates/daemonset.yaml]"
    echo "set: {probeKnob: y}"
    echo "tests:"; echo '  - it: "probe"'; echo '    asserts: [{isKind: {of: DaemonSet}}]'; } > "$K8S_TESTS/zz_probe_test.yaml"
  run_check
  want_no_line "NOT COVERED  probeKnob "; want_text "k8sosquery keys: 52/52 covered"
}
t "[keys] suite-level set: new key probeKnob -> covered" \
  "add probeKnob to values.yaml, a suite with top-level set: {probeKnob: y}" test_suite_set_covers

# Situation: Jenkins asks for a JUnit report (report only), one gap (new key probeKnob).
# Expect:    valid XML, one case per key (52 + 54 = 106), the gap SKIPPED with "NOT COVERED", no failures
#            (report only must never turn the build red).
test_junit_report_only() {
  new_key probeKnob '"x"'
  run_check JUNIT_FILE=out/junit-coverage.xml
  want_rc 0
  [ -f out/junit-coverage.xml ] || { fail_if "out/junit-coverage.xml not written"; return; }
  valid_xml out/junit-coverage.xml
  local n s f
  n=$(grep -c '<testcase' out/junit-coverage.xml); s=$(grep -c '<skipped' out/junit-coverage.xml); f=$(grep -c '<failure' out/junit-coverage.xml)
  [ "$n" = 106 ] || fail_if "expected 106 test cases (52 k8sosquery + 54 kubequery keys), got $n"
  [ "$s" = 1 ] && [ "$(grep -c 'NOT COVERED  ' <<<"$OUT")" = 1 ] || fail_if "expected 1 skipped case and 1 NOT COVERED line, got $s skipped"
  [ "$f" = 0 ] || fail_if "report only must have 0 failures, got $f"
  grep -q 'classname="coverage.keys.k8sosquery" name="probeKnob"><skipped message="NOT COVERED' out/junit-coverage.xml \
    || fail_if "probeKnob not reported as skipped NOT COVERED"
}
t "[keys][junit] JUNIT_FILE set, report only, 1 gap -> valid XML, 106 cases, gap skipped, 0 failures" \
  "JUNIT_FILE=out/junit-coverage.xml ci/scripts/check-coverage.sh keys" test_junit_report_only

# Situation: 2 gaps (new keys probeA, probeB), both listed as exceptions with a reason; gate switched on.
# Expect:    exceptions shown as EXCEPTION, percentage counts without them (51/51 = 100%), gate PASSES.
test_all_excepted_gate_passes() {
  new_key probeA '"a"'; new_key probeB '"b"'
  local body="exceptions:"
  for k in $(OUT=$("$REPO/$CHECK" keys k8sosquery 2>&1); sed -nE 's/^  NOT COVERED  ([^ ]+).*/\1/p' <<<"$OUT"); do
    body+=$'\n'"  - {measure: keys, chart: k8sosquery, item: $k, category: intent-question, reason: \"test\"}"
  done
  exceptions "$body"
  OUT=$(COVERAGE_GATE=1 "$REPO/$CHECK" keys k8sosquery 2>&1); RC=$?
  want_rc 0; want_text "k8sosquery keys: 51/51 covered (100.0%) – 53 keys, 2 exceptions, 0 not covered"
  want_line "EXCEPTION    probeA – intent-question: test"
  want_text "PASSED: every key is covered or a listed exception."
}
t "[keys][gate] both gaps (probeA, probeB) listed as exceptions + COVERAGE_GATE=1 -> 100%, exit 0" \
  "list the gaps in ci/coverage/exceptions.yaml, COVERAGE_GATE=1 ci/scripts/check-coverage.sh keys k8sosquery" test_all_excepted_gate_passes

# ================================================================ NEGATIVE ===

# Situation: new key probeCpu (default 1000m); the only test sets it to its DEFAULT value 1000m.
# Expect:    still NOT COVERED – setting the default proves nothing about the key.
test_default_value_not_counted() {
  new_key probeCpu '"1000m"'
  add_test zz_probe_test.yaml '  - it: "probe cpu default"
    set: {probeCpu: 1000m}
    asserts: [{isKind: {of: DaemonSet}}]'
  run_check
  want_line "NOT COVERED  probeCpu "
  want_text "k8sosquery keys: 51/52 covered"
}
t "[keys] test sets new key probeCpu=1000m (its default value) -> still NOT COVERED" \
  "add probeCpu: 1000m to values.yaml, a test with set: {probeCpu: 1000m}" test_default_value_not_counted

# Situation: the only test that sets the key is skipped (a known-bug test), at test or suite level.
# Expect:    NOT COVERED – a skipped test checks nothing.
test_skipped_not_counted() {
  new_key probeKnob '"x"'
  add_test zz_probe_test.yaml '  - it: "probe skipped"
    skip: {reason: "KNOWN BUG test"}
    set: {probeKnob: probe}
    asserts: [{isKind: {of: DaemonSet}}]'
  { echo "suite: coverage probe 2"; echo "templates: [templates/daemonset.yaml]"; echo "skip: {reason: whole suite}"; echo "tests:"
    echo '  - it: "probe in skipped suite"'; echo '    set: {probeKnob: probe2}'; echo '    asserts: [{isKind: {of: DaemonSet}}]'; } \
    > "$K8S_TESTS/zz_probe2_test.yaml"
  run_check
  want_line "NOT COVERED  probeKnob "
}
t "[keys] only a skipped test (test-level or suite-level skip) sets the key -> NOT COVERED" \
  "add probeKnob to values.yaml, a test with skip: + set: {probeKnob: probe}" test_skipped_not_counted

# Situation: gate on, 2 gaps (new keys probeA, probeB); then gate on with the real repo (no gaps).
# Expect:    exit 1, FAILED with the fix, the 2 gaps reported as JUnit failures (red in Jenkins); no gaps -> exit 0.
test_gate_fails() {
  run_check COVERAGE_GATE=1
  want_rc 0; want_text "PASSED: every key is covered or a listed exception."
  new_key probeA '"a"'; new_key probeB '"b"'
  run_check COVERAGE_GATE=1 JUNIT_FILE=out/j.xml
  want_rc 1; want_text "FAILED: cover the keys marked NOT COVERED"
  local f; f=$(grep -c '<failure' out/j.xml 2>/dev/null)
  [ "$f" = 2 ] || fail_if "expected 2 JUnit failures (probeA, probeB), got $f"
}
t "[keys][gate] COVERAGE_GATE=1: real repo -> exit 0; 2 gaps -> exit 1, FAILED, 2 JUnit failures" \
  "COVERAGE_GATE=1 ci/scripts/check-coverage.sh keys (then add probeA/probeB to values.yaml)" test_gate_fails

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
  want_text "k8sosquery keys: 51/52 covered"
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

# Situation: new map key probeRes {cpu, memory}; the only test sets probeRes: null (removes the whole map).
# Expect:    probeRes.cpu / probeRes.memory stay NOT COVERED – removing the parent does not test the
#            child's own value. (The real repo has such a test too: "[resources] requests: null ...".)
test_parent_null_not_child() {
  new_key probeRes '{"cpu": "1", "memory": "2"}'
  add_test zz_probe_test.yaml '  - it: "probe parent null"
    set: {probeRes: null}
    asserts: [{isKind: {of: DaemonSet}}]'
  run_check
  want_line "NOT COVERED  probeRes\.cpu "
  want_line "NOT COVERED  probeRes\.memory "
}
t "[keys][edge] a test sets probeRes: null -> probeRes.cpu/memory still NOT COVERED" \
  "add probeRes: {cpu: 1, memory: 2} to values.yaml, a test with set: {probeRes: null}" test_parent_null_not_child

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
  want_text "k8sosquery keys: 52/52 covered"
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
