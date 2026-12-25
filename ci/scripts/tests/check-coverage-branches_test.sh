#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/check-coverage.sh branches (D5b step 2 – branch coverage of the chart templates)
#
# The "customer" is whoever reads the branch report to decide which tests are still missing (us now,
# the Jenkins gate later). The report must be EXACT:
#   - a side of an if / with / range that no active test takes must never show as covered (false 100%)
#   - a side a test does take must never show as a gap (noise nobody trusts)
#   - when the measurement itself could be wrong (markers changed the output, a render failed where no
#     test expects it), it must STOP with exit 2 and report no numbers at all
#
# Most tests use a small probe template (charts/k8sosquery/templates/zz-probe.yaml, blocks on known lines)
# and only the probe's test suite, so the expected result is exact and independent of the real chart.
# Every test works in a copy of charts/ and ci/ in a temp folder; your working copy is never touched.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/check-coverage-branches_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... check-coverage-branches_test.sh "else-if"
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
CH=charts/k8sosquery
# Today's numbers for the real chart (update when tests or templates change). Since D5b step 4: no gaps, every
# block not fully covered is a listed exception.
K8S_LINE="k8sosquery branches: 67/67 blocks fully covered (100.0%), sides 147/162 – 94 blocks, 0 not covered, 0 not reached, 15 exceptions, 0 stale, 12 not measured (value helpers)"
KQ_LINE="kubequery branches: 53/53 blocks fully covered (100.0%), sides 114/124 – 67 blocks, 0 not covered, 0 not reached, 10 exceptions, 0 stale, 4 not measured (value helpers)"

# ---------------------------------------------------------------- helpers ---
fresh_copy() {
  WORK=$(mktemp -d)
  tar -C "$REPO" -cf - charts ci | tar -C "$WORK" -xf -
  cd "$WORK" || exit 1
}
# run_check [VAR=value ...] – branch coverage of k8sosquery, with the check script of the COPY (so a test
# may change the script in its copy)
run_check() { OUT=$(env "$@" "$WORK/$CHECK" branches k8sosquery 2>&1); RC=$?; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_line()    { grep -qE -- "$1" <<<"$OUT" || ERR+="  - output should have a line matching: $1"$'\n'; }
want_no_line() { ! grep -qE -- "$1" <<<"$OUT" || ERR+="  - output must NOT have a line matching: $1"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }
# want_after <line regex> <text>: <text> is in one of the 2 lines after the first line matching <line regex>
want_after()   { grep -qF -- "$2" <<<"$(grep -A2 -E -- "$1" <<<"$OUT" | tail -n +2)" || ERR+="  - after the line matching $1 expected: $2"$'\n'; }
valid_xml()    { yq -p xml --xml-strict-mode -o json '.' "$1" > /dev/null 2>&1 || fail_if "$1 is not valid XML (Jenkins would drop it)"; }
exceptions()   { mkdir -p ci/coverage; printf '%s\n' "$1" > "$EXC"; }

# The probe template. Blocks (line: block, sides):
#   2: if .Values.probeA (1) / else if .Values.probeB (2) / else (E)
#   9: with .Values.probeW (1 = set, N = empty)
#  12: range .Values.probeL (1 = items, N = empty)     13: if .on inside the range (1, N)
#  17: if .Values.probeFail -> {{ fail }} on line 18   (1, N)
#  20: if .Values.probeFail2 with {{ fail }} on the SAME line   (1, N)
probe_tpl() {
  cat > "$CH/templates/zz-probe.yaml" <<'EOF'
probe: start
{{- if .Values.probeA }}
a: yes
{{- else if .Values.probeB }}
b: yes
{{- else }}
none: yes
{{- end }}
{{- with .Values.probeW }}
w: {{ . }}
{{- end }}
{{- range .Values.probeL }}
{{- if .on }}
item-on: {{ .n }}
{{- end }}
{{- end }}
{{- if .Values.probeFail }}
{{- fail "probe boom" }}
{{- end }}
{{- if .Values.probeFail2 }}{{ fail "probe boom2" }}{{ end }}
EOF
}
# probe_tests <tests yaml, indented 2> – the ONLY suite of the chart copy (other suites removed: faster,
# and the real chart's blocks do not mix into the probe's result)
probe_tests() {
  rm -f "$CH"/tests/*_test.yaml
  { echo "suite: coverage probe"; echo "templates: [templates/zz-probe.yaml]"; echo "tests:"; printf '%s\n' "$1"; } \
    > "$CH/tests/zz_probe_test.yaml"
}
# a test that takes every side of every probe block (used as the "all covered" base)
ALL_SIDES='  - it: "A"
    set: {probeA: true}
    asserts: [{matchRegexRaw: {pattern: probe}}]
  - it: "B"
    set: {probeB: true}
    asserts: [{matchRegexRaw: {pattern: probe}}]
  - it: "neither"
    asserts: [{matchRegexRaw: {pattern: probe}}]
  - it: "W and a list: first item off, second on"
    set: {probeW: x, probeL: [{on: false, n: 1}, {on: true, n: 2}]}
    asserts: [{matchRegexRaw: {pattern: probe}}]
  - it: "fails"
    set: {probeFail: true}
    asserts: [{failedTemplate: {errorPattern: "probe boom"}}]
  - it: "fails on the if line"
    set: {probeFail2: true}
    asserts: [{failedTemplate: {errorPattern: "probe boom2"}}]'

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

# Situation: repo as committed (report only, the default). Includes the hard real cases: a suite whose
#            tests are all skipped (known_bugs_test.yaml), helpers printed with | trim | nindent (env,
#            securityContext), value helpers (protectInspectorEnabled), 8 tests that expect {{ fail }}.
# Expect:    self-check ok, today's numbers (100%, gaps are listed exceptions), exit 0, "REPORT ONLY".
#            Then WITHOUT the exceptions file: the real gaps those exceptions explain are found again (the
#            namespace lookup of known bug #7, the dead serviceAccountName helper) – proves the 100% comes from
#            the listed exceptions, not from a check that stopped seeing gaps.
#            Pinned numbers catch a check that silently stops reading tests or markers.
test_real_repo() {
  run_check
  want_rc 0
  want_text "self-check ok: 285 active tests in both copies, output identical with markers removed, 8 expected failures at the same lines"
  want_text "$K8S_LINE"
  want_line "EXCEPTION    namespace\.yaml:1 \{\{ if ne \.Release\.Namespace \"default\" \}\} – known-bug: KNOWN BUG #7"
  want_line "NOT MEASURED _helpers\.tpl:513 .*k8sosquery\.protectInspectorEnabled"
  want_text "REPORT ONLY"; want_no_text "FAILED"; want_no_text "NOT COVERED  "
  exceptions "exceptions: []"
  run_check
  want_rc 0
  want_text "k8sosquery branches: 67/82 blocks fully covered"
  want_line "NOT COVERED  namespace\.yaml:1 \{\{ if ne \.Release\.Namespace \"default\" \}\}"
  want_line "NOT REACHED  _helpers\.tpl:57 .*helper k8sosquery\.serviceAccountName – no template calls it"
}
t "[branches] real k8sosquery as committed -> self-check ok, pinned numbers (100% with exceptions), gaps found again without them" \
  "ci/scripts/check-coverage.sh branches k8sosquery" test_real_repo

# Situation: real kubequery as committed: random webhook certificates and a generated cluster name
#            <tenant>-<unix time> differ between the two copies; helpers printed with | indent 2.
# Expect:    self-check ok (only those values masked, trailing spaces ignored), pinned numbers, exit 0.
test_real_kubequery() {
  OUT=$("$WORK/$CHECK" branches kubequery 2>&1); RC=$?
  want_rc 0
  want_text "self-check ok: 157 active tests in both copies, output identical with markers removed, 0 expected failures at the same lines"
  want_text "$KQ_LINE"
  want_line "EXCEPTION    _helpers\.tpl:57 \{\{ if \.Values\.serviceAccount\.create \}\} – intent-question: dead helper kubequery\.serviceAccountName"
  want_no_text "NOT COVERED  "; want_no_text "NOT REACHED  "
}
t "[branches] real kubequery as committed -> self-check ok (certs/time masked), pinned numbers, exit 0" \
  "ci/scripts/check-coverage.sh branches kubequery" test_real_kubequery

# Situation: probe tests take every side: if / else if / else, with set + empty, a list whose items are
#            on and off in ONE render, an empty list, and the {{ fail }} line (failedTemplate test).
# Expect:    no probe block is NOT COVERED; VERBOSE names the test per side. Proves: the else-if side,
#            implicit "not taken" per range pass, and the fail line counted for its block.
test_probe_all_covered() {
  probe_tpl; probe_tests "$ALL_SIDES"
  run_check COVERAGE_VERBOSE=1
  want_rc 0
  want_no_line "NOT COVERED  zz-probe"
  want_line "covered      zz-probe\.yaml:2 \{\{ if \.Values\.probeA \}\}  <- 1=zz_probe_test\.yaml: \"A\" ; 2=zz_probe_test\.yaml: \"B\" ; E=zz_probe_test\.yaml: \"neither\""
  want_line "covered      zz-probe\.yaml:9 .*1=zz_probe_test\.yaml: \"W and a list.*N="
  want_line "covered      zz-probe\.yaml:13 \{\{ if \.on \}\}  <- 1=zz_probe_test\.yaml: \"W and a list.*\" ; N=zz_probe_test\.yaml: \"W and a list"
  want_line "covered      zz-probe\.yaml:17 \{\{ if \.Values\.probeFail \}\}  <- 1=zz_probe_test\.yaml: \"fails\""
  want_line "covered      zz-probe\.yaml:20 \{\{ if \.Values\.probeFail2 \}\}  <- 1=zz_probe_test\.yaml: \"fails on the if line\""
}
t "[branches] probe tests take every side (else-if, with, range on+off in one render, fail line) -> all covered" \
  "add the probe template + tests, COVERAGE_VERBOSE=1 ci/scripts/check-coverage.sh branches k8sosquery" test_probe_all_covered

# Situation: the value comes from a suite-level set: and from a values: file, not from a test-level set:.
# Expect:    counted like a test-level set: (inputs of the test are kept as they are).
test_suite_set_and_values_file() {
  probe_tpl
  printf 'probeW: from-file\n' > "$CH/tests/probe-values.yaml"
  rm -f "$CH"/tests/*_test.yaml
  cat > "$CH/tests/zz_probe_test.yaml" <<'EOF'
suite: coverage probe
templates: [templates/zz-probe.yaml]
set: {probeB: true}
tests:
  - it: "values file"
    values: [probe-values.yaml]
    asserts: [{matchRegexRaw: {pattern: probe}}]
EOF
  run_check
  want_rc 0
  want_after "NOT COVERED  zz-probe\.yaml:2 " "taken:   2=zz_probe_test.yaml: \"values file\""   # else-if side
  want_after "NOT COVERED  zz-probe\.yaml:9 " "taken:   1=zz_probe_test.yaml: \"values file\""   # with: value set
}
t "[branches] value from suite-level set: and a values: file -> sides counted" \
  "suite set: {probeB: true} + test values: [probe-values.yaml]" test_suite_set_and_values_file

# Situation: JUNIT_FILE set, report only.
# Expect:    valid XML, one case per block in group coverage.branches.k8sosquery, covered = pass,
#            gaps = skipped (report only, never red), 0 failures.
test_junit() {
  probe_tpl; probe_tests "$ALL_SIDES"
  run_check JUNIT_FILE=out/j.xml
  want_rc 0
  [ -f out/j.xml ] || { fail_if "out/j.xml not written"; return; }
  valid_xml out/j.xml
  local n f
  n=$(grep -c '<testcase classname="coverage.branches.k8sosquery"' out/j.xml); f=$(grep -c '<failure' out/j.xml)
  [ "$n" = 100 ] || fail_if "expected 100 cases (94 chart blocks + 6 probe blocks), got $n"
  [ "$f" = 0 ] || fail_if "report only must have 0 failures, got $f"
  grep -qF 'classname="coverage.branches.k8sosquery" name="zz-probe.yaml:2 if .Values.probeA"></testcase>' out/j.xml \
    || fail_if "covered probe block zz-probe.yaml:2 not a passing case"
}
t "[branches][junit] JUNIT_FILE -> valid XML, 100 cases, covered pass, gaps skipped, 0 failures" \
  "JUNIT_FILE=out/j.xml ci/scripts/check-coverage.sh branches k8sosquery" test_junit

# ================================================================ NEGATIVE ===

# Situation: only the if side is tested (probeA true), never probeB, never neither.
# Expect:    NOT COVERED naming BOTH missing sides in words.
test_else_if_missing() {
  probe_tpl; probe_tests '  - it: "A only"
    set: {probeA: true}
    asserts: [{matchRegexRaw: {pattern: probe}}]'
  run_check
  want_line "NOT COVERED  zz-probe\.yaml:2 \{\{ if \.Values\.probeA \}\}"
  want_text "missing: else-if #1 true; else (every condition false)"
  want_text "taken:   1=zz_probe_test.yaml: \"A only\""
}
t "[branches] only the if side tested -> NOT COVERED, missing: else-if #1 true; else" \
  "probe test with set: {probeA: true} only" test_else_if_missing

# Situation: the only test that takes the else-if side is skipped (known-bug style).
# Expect:    the side stays missing – a skipped test checks nothing.
test_skipped_not_counted() {
  probe_tpl; probe_tests "$(sed 's/  - it: "B"/  - it: "B"\n    skip: {reason: "known bug"}/' <<<"$ALL_SIDES")"
  run_check
  want_text "missing: else-if #1 true"
}
t "[branches] only a skipped test takes the else-if side -> still NOT COVERED" \
  "add skip: to the probe test that sets probeB" test_skipped_not_counted

# Situation: every list item has on: true; the list is never empty.
# Expect:    inner if missing "condition false", range missing "list empty".
test_range_sides_missing() {
  probe_tpl; probe_tests '  - it: "all on"
    set: {probeL: [{on: true, n: 1}, {on: true, n: 2}]}
    asserts: [{matchRegexRaw: {pattern: probe}}]'
  run_check
  want_line "NOT COVERED  zz-probe\.yaml:12 \{\{ range \.Values\.probeL \}\}"
  want_text "missing: list empty"
  want_line "NOT COVERED  zz-probe\.yaml:13 \{\{ if \.on \}\}"
  want_text "missing: condition false (block skipped)"
}
t "[branches] list never empty, every item on -> range 'list empty' and inner if 'false' NOT COVERED" \
  "probe test with set: {probeL: [{on: true}, {on: true}]}" test_range_sides_missing

# Situation: the {{ fail }} side is only reached by a test that does NOT run (no failedTemplate test).
# Expect:    zz-probe.yaml:17 missing "condition true".
test_fail_side_missing() {
  probe_tpl; probe_tests '  - it: "no fail"
    asserts: [{matchRegexRaw: {pattern: probe}}]'
  run_check
  want_line "NOT COVERED  zz-probe\.yaml:17 \{\{ if \.Values\.probeFail \}\}"
  want_text "missing: condition true"
}
t "[branches] no test expects the {{ fail }} -> that side NOT COVERED" \
  "probe tests without probeFail" test_fail_side_missing

# Situation: the marker inserter is broken in the copy: value helpers get markers too
#            (protectInspectorEnabled returns "@@COV..@@true" -> eq fails -> the sidecar disappears).
# Expect:    the SELF-CHECK catches it: exit 2, "markers changed the rendered output", no numbers.
#            This is the guard that makes every reported number trustworthy.
test_selfcheck_catches_changed_output() {
  sed -i 's/-v exclude="\$exclude"/-v exclude=""/' ci/scripts/lib/coverage-branches.sh
  grep -q 'exclude=""' ci/scripts/lib/coverage-branches.sh || { fail_if "test setup: could not break the copy"; return; }
  run_check
  want_rc 2
  want_text "SELF-CHECK FAIL  k8sosquery: the markers changed the rendered output"
  want_text "k8sosquery branches: NOT MEASURED (self-check failed)"
  want_no_line "blocks fully covered"
}
t "[branches][self-check] markers put into value helpers (broken copy) -> exit 2, no numbers" \
  "in a copy: coverage-branches.sh passes exclude=\"\", then ci/scripts/check-coverage.sh branches k8sosquery" \
  test_selfcheck_catches_changed_output

# Situation: a test without failedTemplate hits {{ fail }} (that test is red in the unit stage too).
# Expect:    exit 2 "failed but not expected" – its render is missing, so numbers would be incomplete.
test_unexpected_failure() {
  probe_tpl; probe_tests '  - it: "boom without failedTemplate"
    set: {probeFail: true}
    asserts: [{matchRegexRaw: {pattern: probe}}]'
  run_check
  want_rc 2
  want_text "render failures do not match the tests that expect one"
  want_text "failed but not expected: COVT-"
}
t "[branches][self-check] a test hits {{ fail }} without failedTemplate -> exit 2, no numbers" \
  "probe test set: {probeFail: true} with a normal assert" test_unexpected_failure

# Situation: a failedTemplate test whose render does NOT fail (the test is red in the unit stage too).
# Expect:    exit 2 "expected a failure, none".
test_missing_failure() {
  probe_tpl; probe_tests '  - it: "expects a failure that never comes"
    asserts: [{failedTemplate: {}}]'
  run_check
  want_rc 2
  want_text "expected a failure, none: COVT-"
}
t "[branches][self-check] failedTemplate test that does not fail -> exit 2, no numbers" \
  "probe test with failedTemplate and no probeFail" test_missing_failure

# Situation: helm-unittest prints its results in a new format (simulated: the parser in the copy no longer
#            recognises the test header lines), so tests are not seen.
# Expect:    exit 2 "base ran 0" – a run that silently counts fewer tests would report too low/high.
test_parser_misses_tests() {
  probe_tpl; probe_tests "$ALL_SIDES"
  sed -i 's/COVT-\[0-9\]+-\[0-9\]+\$/COVT-NEVER$/' ci/scripts/lib/branch-raw.awk
  grep -q 'COVT-NEVER' ci/scripts/lib/branch-raw.awk || { fail_if "test setup: could not break the copy"; return; }
  run_check
  want_rc 2
  want_text "SELF-CHECK FAIL  k8sosquery: 6 active tests rewritten, but base ran 0 and instrumented ran 0"
}
t "[branches][self-check] helm-unittest output format changed (tests not recognised) -> exit 2, no numbers" \
  "in a copy: break the test-name pattern in ci/scripts/lib/branch-raw.awk" test_parser_misses_tests

# Situation: a test names a values file that does not exist (helm-unittest prints an error, no output).
# Expect:    exit 2 naming the error – that test's renders are missing, so numbers would be incomplete.
test_unknown_error() {
  probe_tpl; probe_tests "$ALL_SIDES
  - it: \"missing values file\"
    values: [no-such-file.yaml]
    asserts: [{matchRegexRaw: {pattern: probe}}]"
  run_check
  want_rc 2
  want_text "helm unittest output the parser does not understand"
  want_text "no-such-file.yaml"
}
t "[branches][self-check] a test's values file is missing (helm error) -> exit 2 naming it" \
  "probe test with values: [no-such-file.yaml]" test_unknown_error

# Situation: a helper with an if that no template calls.
# Expect:    NOT REACHED "no template calls it" (dead code is an intent question, not a missing test).
test_dead_helper() {
  probe_tpl; probe_tests "$ALL_SIDES"
  printf '{{- define "probe.dead" -}}\n{{- if .Values.x }}x{{- end }}\n{{- end }}\n' > "$CH/templates/_probe.tpl"
  run_check
  want_line "NOT REACHED  _probe\.tpl:2 \{\{ if \.Values\.x \}\}  \(helper probe\.dead – no template calls it"
}
t "[branches] helper no template calls -> NOT REACHED, dead code" \
  "add templates/_probe.tpl with an unused define containing an if" test_dead_helper

# Situation: two dead helpers (no template calls either); probe.dead's output is used as a VALUE by probe.user
#            (like k8sosquery.fullname inside serviceAccountName). Both ifs are listed as exceptions (intent question).
# Expect:    both reported as EXCEPTION and counted in "2 exceptions" – the value use must not hide the listed
#            exception among NOT MEASURED (that happened on the real charts: 2 dead-helper exceptions vanished).
test_dead_value_helper_exception() {
  probe_tpl; probe_tests "$ALL_SIDES"
  printf '%s\n' '{{- define "probe.dead" -}}{{- if .Values.x }}x{{- end }}{{- end }}' \
                '{{- define "probe.user" -}}{{- if eq (include "probe.dead" .) "x" }}y{{- end }}{{- end }}' > "$CH/templates/_probe.tpl"
  exceptions 'exceptions:
  - {measure: branches, chart: k8sosquery, item: "_probe.tpl: if .Values.x", category: intent-question, reason: "dead"}
  - {measure: branches, chart: k8sosquery, item: "_probe.tpl: if eq (include \"probe.dead\" .) \"x\"", category: intent-question, reason: "dead"}'
  run_check
  want_rc 0
  want_line "EXCEPTION    _probe\.tpl:1 \{\{ if \.Values\.x \}\} – intent-question: dead"
  want_line "EXCEPTION    _probe\.tpl:2 \{\{ if eq \(include \"probe\.dead\" \.\) \"x\" \}\} – intent-question: dead"
  want_text "2 exceptions"
  want_no_line "NOT MEASURED _probe"
}
t "[branches][exceptions] dead helper used as a value by another dead helper, both listed -> 2 EXCEPTION, not NOT MEASURED" \
  "add _probe.tpl (probe.dead used in eq by probe.user, both uncalled) + 2 exceptions" test_dead_value_helper_exception

# Situation: a helper whose output is compared (eq (include ..) "on") and one that is only printed
#            ({{ include .. | nindent 2 }}).
# Expect:    compared one: NOT MEASURED (a marker would change the comparison); printed one: measured.
test_value_vs_printed_helper() {
  probe_tpl; probe_tests "$ALL_SIDES"
  printf '%s\n' '{{- define "probe.val" -}}{{- if .Values.v }}on{{- end }}{{- end }}' \
                '{{- define "probe.print" -}}{{- if .Values.p }}p: 1{{- end }}{{- end }}' > "$CH/templates/_probe.tpl"
  printf '%s\n' 'x: 1' '{{- if eq (include "probe.val" .) "on" }}' 'v: on' '{{- end }}' 'y:' '  {{- include "probe.print" . | nindent 2 }}' \
    > "$CH/templates/zz-probe2.yaml"
  # probe.yml is used ONLY through a pipe into fromYaml (no other value use that would hide a mistake)
  printf '%s\n' '{{- define "probe.yml" -}}{{- if .Values.y }}k: 1{{- else }}k: 2{{- end }}{{- end }}' >> "$CH/templates/_probe.tpl"
  printf '%s\n' 'z:' '  {{- include "probe.yml" . | fromYaml | toYaml | nindent 2 }}' >> "$CH/templates/zz-probe2.yaml"
  run_check
  want_rc 0
  want_line "NOT MEASURED _probe\.tpl:1 \{\{ if \.Values\.v \}\}  \(in helper probe\.val"
  want_line "NOT COVERED  _probe\.tpl:2 \{\{ if \.Values\.p \}\}  \(helper probe\.print\)"
  want_line "NOT MEASURED _probe\.tpl:3 \{\{ if \.Values\.y \}\}  \(in helper probe\.yml"
  want_line "NOT COVERED  zz-probe2\.yaml:2 \{\{ if eq \(include \"probe\.val\" \.\) \"on\" \}\}"
}
t "[branches] helper used in eq or piped to fromYaml -> NOT MEASURED; helper only printed with nindent -> measured" \
  "add templates/_probe.tpl (probe.val, probe.print, probe.yml) + zz-probe2.yaml using them" test_value_vs_printed_helper

# Situation: text glued to a block by whitespace trim: "a: {{- if .Values.t -}}\n  joined" renders
#            "a:joined"; "b: x\n{{- if .Values.t }} c" renders "b: x c".
# Expect:    self-check ok – a marker next to {{- / -}} must copy that trim, else "a:@@..@@\n  joined"
#            would split the line (content change). Block sides counted as usual.
test_trim_glued_text() {
  probe_tests '  - it: "t on"
    set: {t: true}
    asserts: [{matchRegexRaw: {pattern: a}}]
  - it: "t off"
    asserts: [{matchRegexRaw: {pattern: a}}]'
  sed -i 's#templates/zz-probe.yaml#templates/zz-probe3.yaml#' "$CH/tests/zz_probe_test.yaml"
  printf '%s\n' 'a: {{- if .Values.t -}}' '  joined' '{{- end }}' 'b: x' '{{- if .Values.t }} c{{ end }}' > "$CH/templates/zz-probe3.yaml"
  run_check
  want_rc 0
  want_line "self-check ok: 2 active tests"
  want_no_line "NOT COVERED  zz-probe3"
}
t "[branches][edge] text glued to a block by {{- / -}} -> markers keep the trim, self-check ok, covered" \
  "add zz-probe3.yaml with 'a: {{- if .Values.t -}}' and tests t on/off" test_trim_glued_text

# ============================================================= EXCEPTIONS ===

# Situation: the probe if-chain is not fully covered and listed as an exception; then 3 lines are added
#            at the top of the template (line numbers shift).
# Expect:    EXCEPTION (matched by file + condition, not line), not counted as a gap.
test_exception_survives_line_shift() {
  probe_tpl; probe_tests '  - it: "A only"
    set: {probeA: true}
    asserts: [{matchRegexRaw: {pattern: probe}}]'
  exceptions 'exceptions:
  - {measure: branches, chart: k8sosquery, item: "zz-probe.yaml: if .Values.probeA", category: intent-question, reason: "probe"}'
  sed -i '1i # one\n# two\n# three' "$CH/templates/zz-probe.yaml"
  run_check
  want_line "EXCEPTION    zz-probe\.yaml:5 \{\{ if \.Values\.probeA \}\} – intent-question: probe"
  want_no_line "NOT COVERED  zz-probe\.yaml:5 "
  want_text "1 exceptions"
}
t "[branches][exceptions] gap listed as exception, lines shifted -> still EXCEPTION (file + condition)" \
  "exceptions.yaml item 'zz-probe.yaml: if .Values.probeA', add lines on top of the template" test_exception_survives_line_shift

# Situation: an exception is listed for a block every side of which is now tested.
# Expect:    STALE (keeps the exception list honest); report only -> exit 0.
test_stale_exception() {
  probe_tpl; probe_tests "$ALL_SIDES"
  exceptions 'exceptions:
  - {measure: branches, chart: k8sosquery, item: "zz-probe.yaml: if .Values.probeA", category: intent-question, reason: "probe"}'
  run_check
  want_rc 0
  want_line "STALE        zz-probe\.yaml:2 \{\{ if \.Values\.probeA \}\} – listed as exception"
}
t "[branches][exceptions] exception for a block that is fully covered now -> STALE" \
  "exceptions.yaml item for a covered probe block" test_stale_exception

# Situation: gate on, gaps exist.
# Expect:    exit 1, FAILED with the fix, gaps are JUnit failures (red in Jenkins).
test_gate_fails() {
  probe_tpl; probe_tests "$ALL_SIDES"
  run_check COVERAGE_GATE=1 JUNIT_FILE=out/j.xml
  want_rc 1
  want_text "FAILED: cover the blocks marked NOT COVERED / NOT REACHED"
  local f; f=$(grep -c '<failure' out/j.xml 2>/dev/null)
  [ "${f:-0}" -gt 0 ] || fail_if "expected JUnit failures with the gate on, got ${f:-0}"
}
t "[branches][gate] COVERAGE_GATE=1 with gaps -> exit 1, FAILED, JUnit failures" \
  "COVERAGE_GATE=1 ci/scripts/check-coverage.sh branches k8sosquery" test_gate_fails

# ==================================================================== EDGE ===

# Situation: a template comment contains {{ }} text (like kubequery's hostname helper comment).
# Expect:    read as a comment – no error, blocks after it still found.
test_comment_with_braces() {
  probe_tpl; probe_tests "$ALL_SIDES"
  sed -i '1i {{/*\nformat: "{{TENANT}}-{{TIME}}"\n*/}}' "$CH/templates/zz-probe.yaml"
  run_check
  want_rc 0
  want_no_line "NOT COVERED  zz-probe"
  want_line "self-check ok"
}
t "[branches][edge] comment containing {{TENANT}} text -> no error, probe still fully covered" \
  "add a {{/* \"{{X}}\" */}} comment on top of the probe template" test_comment_with_braces

# Situation: a template uses {{ break }} (Go template feature the marker inserter does not handle).
# Expect:    exit 2 naming the file and construct – never a silently wrong number.
test_unsupported_construct() {
  probe_tpl; probe_tests "$ALL_SIDES"
  sed -i 's/^item-on: {{ .n }}$/item-on: {{ .n }}{{ break }}/' "$CH/templates/zz-probe.yaml"
  run_check
  want_rc 2
  want_text "zz-probe.yaml: {{ break }} is not supported"
}
t "[branches][edge] {{ break }} in a template -> exit 2 naming file and construct" \
  "add {{ break }} inside the probe range" test_unsupported_construct

# Situation: one suite has only skipped tests (helm-unittest stops on a suite with no tests).
# Expect:    that suite is left out, the rest is measured, exit 0.
test_all_skipped_suite() {
  probe_tpl; probe_tests "$ALL_SIDES"
  { echo "suite: all skipped"; echo "templates: [templates/zz-probe.yaml]"; echo "tests:"
    echo '  - it: "s"'; echo '    skip: {reason: x}'; echo '    asserts: [{matchRegexRaw: {pattern: probe}}]'; } > "$CH/tests/zz_skipped_test.yaml"
  run_check
  want_rc 0; want_line "self-check ok: 6 active tests"
}
t "[branches][edge] a suite whose tests are all skipped -> left out, exit 0" \
  "add a suite with only skipped tests" test_all_skipped_suite

# Situation: a template file whose name itself starts with "templates." (like kubequery's
#            templates.gatekeeper.sh_constrainttemplate.yaml). Once it was silently not rendered.
# Expect:    its blocks are measured like any other (both sides covered by the two tests).
test_template_named_templates_dot() {
  probe_tests '  - it: "t on"
    set: {t: true}
    asserts: [{matchRegexRaw: {pattern: a}}]
  - it: "t off"
    asserts: [{matchRegexRaw: {pattern: a}}]'
  sed -i 's#templates/zz-probe.yaml#templates/templates.zz-probe4.yaml#' "$CH/tests/zz_probe_test.yaml"
  printf '%s\n' 'a: 1' '{{- if .Values.t }}' 'b: 2' '{{- end }}' > "$CH/templates/templates.zz-probe4.yaml"
  run_check COVERAGE_VERBOSE=1
  want_rc 0
  want_line "covered      templates\.zz-probe4\.yaml:2 \{\{ if \.Values\.t \}\}  <- 1=zz_probe_test\.yaml: \"t on\" ; N=zz_probe_test\.yaml: \"t off\""
}
t "[branches][edge] template file named templates.<x>.yaml -> rendered and measured" \
  "add templates/templates.zz-probe4.yaml with an if, tests t on/off" test_template_named_templates_dot

# Situation: helm-unittest reports an error INSIDE an assert (three tabs, message on the next line),
#            e.g. a template it cannot find. Fed straight to the output parser (lib/branch-raw.awk).
# Expect:    the parser reports it as X (unknown) – the driver then stops with exit 2. Once this
#            format was ignored and a whole template was silently left out of the measurement.
test_parser_assert_level_error() {
  OUT=$(printf '\t- COVT-1-0\n\n\t\t- asserts[0] `matchRegexRaw` fail\n\t\t\tError:\n\t\t\t\ttemplate "x/y.txt" not exists or not selected in test suite\n' \
        | awk -f ci/scripts/lib/branch-raw.awk); RC=0
  want_line "^X	COVT-1-0	Error: template \"x/y\.txt\" not exists or not selected in test suite$"
  OUT=$(printf '\t- COVT-1-0\n\t\tError: open k8sosquery/tests/no.yaml: no such file or directory\n' | awk -f ci/scripts/lib/branch-raw.awk)
  want_line "^X	COVT-1-0	Error: open k8sosquery/tests/no\.yaml: no such file or directory$"
  OUT=$(printf '\t- COVT-1-0\n\t\tError: execution error at (k8sosquery/templates/a.txt:3:4): boom\n' | awk -f ci/scripts/lib/branch-raw.awk)
  want_line "^E	COVT-1-0	a\.txt	3	4	boom$"
}
t "[branches][parser] error inside an assert / at test level / {{ fail }} -> X, X, E records" \
  "printf a helm-unittest error block | awk -f ci/scripts/lib/branch-raw.awk" test_parser_assert_level_error

# Situation: the chart CRASHES on a value (nil pointer, wrong type), directly or inside a helper, as helm-unittest prints it.
# Expect:    one K record with the place and the whole message (the driver compares both runs); the next test and the
#            totals are still read. A bare "file:line:col" without the "executing" line is NOT a crash we know -> X.
test_parser_crash() {
  local nl=$'\n' tb=$'\t'
  OUT=$(printf '%s\n' "${tb}- COVT-1-0" "${tb}${tb}Error: app/templates/a.txt:52:22" '  executing "app/templates/a.txt" at <include "h" .>:' \
    '    error calling include:' 'app/templates/_helpers.tpl:143:27' '  executing "h" at <.x>:' "    can't evaluate field x in type interface {}" '' \
    "${tb}- COVT-1-1" "${tb}${tb}Error: app/templates/a.txt:1:2" '' "${tb}- COVT-1-2" "${tb}${tb}Error: app/templates/b.txt:3:4" \
    '  executing "app/templates/b.txt" at <.a.b>:' '    nil pointer evaluating interface {}.b' | awk -f ci/scripts/lib/branch-raw.awk)
  want_line "^K	COVT-1-0	a\.txt	52	22	.*calling include.*_helpers\.tpl:143:27.*can't evaluate field x in type interface"
  want_line "^T	COVT-1-1$"
  want_line "^X	COVT-1-1	Error: app/templates/a\.txt:1:2$"
  want_line "^K	COVT-1-2	b\.txt	3	4	.*nil pointer evaluating interface"
  [ "$(wc -l <<<"$OUT")" = 6 ] || fail_if "exactly 6 records expected (3 T, 2 K, 1 X)$nl$OUT"
}
t "[branches][parser] chart crash (nil pointer, inside a helper) -> K record with the whole message; unknown shape -> X" \
  "printf a helm-unittest crash block | awk -f ci/scripts/lib/branch-raw.awk" test_parser_crash

# Situation: the second way helm-unittest prints a crash: everything on ONE line ("Error: template: <place>: executing …",
#            seen for len of null – PR #62, groups: null). Expect: the same K record; without "executing" it stays X.
test_parser_crash_oneline() {
  local tb=$'\t'
  OUT=$(printf '%s\n' "${tb}- COVT-1-0" "${tb}${tb}Error: template: app/templates/a.txt:53:133: executing \"app/templates/a.txt\" at <len \$g>: error calling len: reflect: call of reflect.Value.Type on zero Value" '' \
    "${tb}- COVT-1-1" "${tb}${tb}Error: template: app/templates/a.txt:7:1: something new" '' "${tb}- COVT-1-2" | awk -f ci/scripts/lib/branch-raw.awk)
  want_line "^K	COVT-1-0	a\.txt	53	133	executing .*error calling len: reflect: call of"
  want_line "^X	COVT-1-1	Error: template: app/templates/a\.txt:7:1: something new$"
  want_line "^T	COVT-1-2$"
  [ "$(wc -l <<<"$OUT")" = 5 ] || fail_if "exactly 5 records expected (3 T, 1 K, 1 X): $OUT"
}
t "[branches][parser] crash printed on one line (len of null) -> K record; same start without 'executing' -> X" \
  "printf the one-line crash | awk -f ci/scripts/lib/branch-raw.awk" test_parser_crash_oneline

# Situation: real helm-unittest, tests expect one-line crashes: len of null in a line behind a marked if (the marker moves
#            the column), and the same inside a helper. Expect: measured (exit 0), 2 expected failures, no side credited.
test_crash_oneline() {
  printf 'crash: probe\nn: {{ if .Values.crashA }}x{{ end }}{{ len .Values.crashN }}\nh: {{ if .Values.crashA }}x{{ end }}{{ include "crash.n" . }}\n' > "$CH/templates/zz-crash.yaml"
  printf '{{- define "crash.n" -}}\n{{ if .Values.crashA }}y{{ end }}{{ len .Values.crashH }}\n{{- end }}\n' > "$CH/templates/_crash.tpl"
  rm -f "$CH"/tests/*_test.yaml
  cat > "$CH/tests/zz_crash_test.yaml" <<'EOF'
suite: crash
templates: [templates/zz-crash.yaml]
tests:
  - {it: "ok", set: {crashN: [a], crashH: [a]}, asserts: [{matchRegexRaw: {pattern: probe}}]}
  - {it: "len of null", set: {crashN: null, crashH: [a]}, asserts: [{failedTemplate: {errorPattern: "error calling len"}}]}
  - {it: "len of null in a helper", set: {crashN: [a], crashH: null}, asserts: [{failedTemplate: {errorPattern: "error calling len"}}]}
EOF
  run_check
  want_rc 0
  want_text "self-check ok: 3 active tests in both copies, output identical with markers removed, 2 expected failures at the same lines"
  want_line "NOT COVERED +zz-crash\.yaml:2 "
}
t "[branches] tests that expect a one-line crash (len of null, also in a helper) -> measured, proves no side" \
  "zz-crash.yaml: len .Values.crashN with crashN: null, test with failedTemplate" test_crash_oneline

# Situation: tests expect a chart crash (failedTemplate), real helm-unittest output: a nil pointer in a condition, one on a
#            line inside an if, one inside a helper. PR #62's checklist asks for such tests; the measurement stopped on them.
# Expect:    exit 0 and "self-check ok" with 3 expected failures. NO side is credited to a crash: whether a condition that
#            crashed would have been true is unknown, so zz-crash.yaml:2 and :5 side 1 stay gaps (never a false 100%).
crash_tpl() {
  cat > "$CH/templates/zz-crash.yaml" <<'EOF'
crash: probe
{{- if .Values.crashA.on }}
a: yes
{{- end }}
{{- if .Values.crashB }}
b: {{ .Values.crashB.sub.x }}
{{- end }}
c: {{ include "crash.h" . }}
EOF
  printf '{{- define "crash.h" -}}\n{{- range .Values.crashL }}{{ .name }}{{- end }}\n{{- end }}\n' > "$CH/templates/_crash.tpl"
}
crash_tests() {   # crash_tests <asserts of the crash tests>
  rm -f "$CH"/tests/*_test.yaml
  cat > "$CH/tests/zz_crash_test.yaml" <<EOF
suite: crash
templates: [templates/zz-crash.yaml]
tests:
  - it: "off"
    set: {crashA: {on: false}}
    asserts: [{matchRegexRaw: {pattern: probe}}]
  - it: "condition crashes"
    asserts: $1
  - it: "line in the if crashes"
    set: {crashA: {on: false}, crashB: {y: 1}}
    asserts: $1
  - it: "helper crashes"
    set: {crashA: {on: false}, crashL: [text]}
    asserts: $1
EOF
}
test_crash_expected() {
  crash_tpl; crash_tests '[{failedTemplate: {}}]'
  run_check
  want_rc 0
  want_text "self-check ok: 4 active tests in both copies, output identical with markers removed, 3 expected failures at the same lines"
  want_no_text "SELF-CHECK FAIL"
  want_line "NOT COVERED +zz-crash\.yaml:2 "
  want_line "NOT COVERED +zz-crash\.yaml:5 "
}
t "[branches] tests that expect a chart crash (condition, line, helper) -> measured, the crash proves no side" \
  "zz-crash.yaml: .Values.crashA.on without crashA, test with failedTemplate" test_crash_expected

# Situation: the same crashes, but the tests do not expect them. Expect: exit 2, no numbers (as for {{ fail }}).
test_crash_unexpected() {
  crash_tpl; crash_tests '[{matchRegexRaw: {pattern: probe}}]'
  run_check
  want_rc 2
  want_text "failed but not expected: COVT-1-1 COVT-1-2 COVT-1-3"
}
t "[branches][self-check] a test hits a chart crash without failedTemplate -> exit 2, no numbers" \
  "the crash probe with normal asserts" test_crash_unexpected

# Situation: the cleanup applied to both runs before comparing (lib/branch-norm.awk), fed sample records.
# Expect:    ONLY these change: trailing spaces, lines with no text, tls.crt/tls.key/caBundle values,
#            a -<10 digit unix time>, the column of a {{ fail }}. Everything else stays byte for byte –
#            the cleanup must never hide a real difference (indentation, other numbers, other keys).
test_norm_only_masks_noise() {
  local in exp
  in=$(printf '%s\n' \
    $'C\tT1\ta.txt\tkey: value   ' \
    $'C\tT1\ta.txt\t      ' \
    $'C\tT1\ta.txt\t  tls.crt: LS0tABC' \
    $'C\tT1\ta.txt\t  caBundle: LS0tXYZ' \
    $'C\tT1\ta.txt\t  tls.crtx: keep' \
    $'C\tT1\ta.txt\thostname: ci-uptycs-example-1796626429' \
    $'C\tT1\ta.txt\tid: x-17966264290 port-5000 n-1796626429,' \
    $'C\tT1\ta.txt\t    indented: kept' \
    $'E\tT1\ta.txt\t3\t42\tboom' \
    $'A\tT1\ta.txt')
  exp=$(printf '%s\n' \
    $'C\tT1\ta.txt\tkey: value' \
    $'C\tT1\ta.txt\t  tls.crt: <MASKED: random cert>' \
    $'C\tT1\ta.txt\t  caBundle: <MASKED: random cert>' \
    $'C\tT1\ta.txt\t  tls.crtx: keep' \
    $'C\tT1\ta.txt\thostname: ci-uptycs-example-<unix time>' \
    $'C\tT1\ta.txt\tid: x-17966264290 port-5000 n-<unix time>,' \
    $'C\tT1\ta.txt\t    indented: kept' \
    $'E\tT1\ta.txt\t3\t\tboom' \
    $'A\tT1\ta.txt')
  OUT=$(awk -f ci/scripts/lib/branch-norm.awk <<<"$in"); RC=0
  [ "$OUT" = "$exp" ] || fail_if "cleanup output differs (< got > expected):"$'\n'"$(diff <(echo "$OUT") <(echo "$exp"))"
}
t "[branches][self-check] cleanup before comparing masks only noise (trailing/empty space, certs, unix time, fail column)" \
  "printf sample records | awk -f ci/scripts/lib/branch-norm.awk" test_norm_only_masks_noise

# Situation: wrong usage.
# Expect:    exit 2 with a message (setup error, not a coverage result).
test_usage() {
  OUT=$("$REPO/$CHECK" branches nochart 2>&1); RC=$?; want_rc 2; want_text "unknown chart 'nochart'"
  OUT=$(cd /tmp && "$REPO/$CHECK" branches 2>&1); RC=$?; want_rc 2; want_text "run from the repo root"
}
t "[branches][usage] unknown chart / wrong folder -> exit 2 with message" \
  "ci/scripts/check-coverage.sh branches nochart" test_usage

# ================================================================= SUMMARY ===
echo
echo "Branch coverage check tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
