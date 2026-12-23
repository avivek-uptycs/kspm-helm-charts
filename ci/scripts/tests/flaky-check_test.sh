#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/flaky-check.sh (does every new test give the same answer every time?).
#
# The "customer" is QA: a flaky test that is called STABLE turns the pipeline red one day for no reason; a good test
# called FLAKY throws good work away; a test that never ran and is called STABLE is a hole nobody sees.
#
# Two kinds: with a FAKE helm (each test says which run is green, red, skipped or missing – every pattern is exact and
# fast) and with the REAL helm on the REAL kubequery chart (current time, random certificates, PR #66).
# The tests run at the same time (TEST_JOBS, default 6) and print in order.
#
# Run (from the repo root, inside the CI tool image, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/flaky-check_test.sh            # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of flaky-check.sh> runs the tests against that copy (used by flaky-check_breaks.sh).
# Each test: Situation, Expect (+ why), Repro.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/flaky-check.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/flaky-check.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-flaky-check.sh}")
FILTER=${1:-}; JOBS=${TEST_JOBS:-6}
ALL=$(mktemp -d); trap 'rm -rf "$ALL"' EXIT
N=0

# ---------------------------------------------------------------- fixture ---
# Fake helm + sleep in $T/bin. plan lines: "<test id> <run> <pass|fail|skip|none>" (id flk<file no>.<test no>, run 1.. or
# full; default pass) · "rc <run> <exit code>" · "hang <run>". Each sleep is logged, not slept.
fake() {
  mkdir -p "$T/bin"; touch "$T/plan"
  cat > "$T/bin/sleep" <<'S'
#!/bin/sh
echo "$1" >> "$FAKE/sleeps"
S
  cat > "$T/bin/helm" <<'S'
#!/usr/bin/env bash
# helm unittest -t JUnit -o <xml> [-f <file>]... <chart>
xml=""; c=""; alone=0; shift
while [ $# -gt 0 ]; do case $1 in -t) shift 2;; -o) xml=$2; shift 2;; -f) alone=1; shift 2;; *) c=$1; shift;; esac; done
if [ $alone = 1 ]; then echo x >> "$FAKE/n.$c"; run=$(wc -l < "$FAKE/n.$c" | tr -d ' '); else run=full; fi
echo "$run $c $PWD" >> "$FAKE/calls"
grep -qx "hang $run" "$FAKE/plan" && exec /bin/sleep 20
rc=0
{ echo '<testsuites><testsuite name="s">'
  for id in $(yq -r '.tests[].it' "$c"/tests/flk*_test.yaml | grep '^flk'); do
    r=$(awk -v i="$id" -v r="$run" '$1 == i && $2 == r {print $3}' "$FAKE/plan")
    case ${r:-pass} in
      pass) echo "<testcase classname=\"s\" name=\"$id\" time=\"0\"></testcase>";;
      fail) rc=1; printf '<testcase classname="s" name="%s" time="0">\n<failure message="Failed" type=""> - run %s: a &lt; b &#34;x&#34;</failure>\n</testcase>\n' "$id" "$run";;
      skip) printf '<testcase classname="s" name="%s" time="0">\n<skipped message="x"></skipped>\n</testcase>\n' "$id";;
    esac
  done; echo '</testsuite></testsuites>'; echo $rc > "$FAKE/rc.$c.$run"; } > "$xml"
rc=$(cat "$FAKE/rc.$c.$run"); p=$(awk -v r="$run" '$1 == "rc" && $2 == r {print $3}' "$FAKE/plan"); [ -z "$p" ] || { echo "boom: plugin crashed"; rc=$p; }
exit "$rc"
S
  chmod +x "$T/bin/helm" "$T/bin/sleep"; export FAKE=$T; PATH=$T/bin:$PATH
}
chart() { mkdir -p "$T/pr/charts/$1/templates" "$T/pr/charts/$1/tests"; printf 'apiVersion: v2\nname: %s\nversion: 1.0.0\n' "$1" > "$T/pr/charts/$1/Chart.yaml"; }
suite() {  # suite <name> <test name>... -> $T/<name>_test.yaml
  local f=$T/$1_test.yaml n; shift
  { echo "suite: s"; echo "tests:"; for n in "$@"; do printf '  - it: "%s"\n    asserts: [{hasDocuments: {count: 1}}]\n' "$n"; done; } > "$f"
}
plan() { printf '%s\n' "$@" > "$T/plan"; }
real_chart() {  # the real kubequery chart, without its own tests (they are not what is tested here, and take 16 s)
  mkdir -p "$T/pr/charts"; cp -R "$REPO/charts/kubequery" "$T/pr/charts/"; rm -rf "$T/pr/charts/kubequery/tests"
}

# ---------------------------------------------------------------- helpers ---
fail_if() { ERR+="  - $1"$'\n'; }
run() { OUT=$(FLAKY_OUT="$T/out" "$SCRIPT" "$T/pr" "$@" 2>&1); RC=$?; J=$(cat "$T/out/flaky-report.json" 2>/dev/null || echo '{}'); }
want() { local got; got=$(jq -c "$1" <<<"$J" 2>/dev/null); [ "$got" = "$2" ] || fail_if "$1 must be $2 ($3), got ${got:-<no json>}"; }
want_rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
want_out() { [[ "$OUT" == *"$1"* ]] || fail_if "output must say '$1' ($2)"; }
R="ci/scripts/flaky-check.sh <pr code> app:<suite>   (fixture: see the test)"
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  N=$((N + 1)); local o; o=$ALL/$(printf %03d $N)
  while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n; done
  (
    ERR=""; OUT=""; RC=""; J=""; SKIP=""; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
    "$fn"
    if [ -n "$SKIP" ]; then echo "SKIP  $name ($SKIP)"
    elif [ -z "$ERR" ]; then echo "PASS  $name"
    else echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"; echo "  Output (last 15 lines):"; tail -15 <<<"$OUT" | sed 's/^/    | /'; fi
  ) > "$o" 2>&1 &
}

# ================================================================= USAGE ===

# Situation: too few arguments, a missing folder, an argument without chart, an unknown chart, a missing file, a file
# that is no suite, a suite without tests. Expect: exit 2 and the reason – never STABLE.
test_usage() {
  fake; chart app; suite a one; echo "just text" > "$T/text.yaml"; echo "suite: s" > "$T/empty.yaml"; printf 'a: [\n' > "$T/broken.yaml"
  OUT=$("$SCRIPT" "$T/pr" 2>&1); RC=$?; want_rc 2 "no test file given"; want_out "Usage" "says how to call it"
  OUT=$("$SCRIPT" "$T/nope" "app:$T/a_test.yaml" 2>&1); RC=$?; want_rc 2 "no such folder"; want_out "not found" "why"
  local a w
  while IFS='|' read -r a w; do run "$a"; want_rc 2 "$a"; want_out "$w" "names the problem of $a"; done <<L
$T/a_test.yaml|is not <chart>:<test file>
../app:$T/a_test.yaml|is not <chart>:<test file>
other:$T/a_test.yaml|chart other does not exist
app:$T/none.yaml|none.yaml not found
app:$T/text.yaml|is not one helm-unittest suite
app:$T/empty.yaml|is not one helm-unittest suite
app:$T/broken.yaml|is not one helm-unittest suite
L
}
t "[usage][neg] wrong arguments or unreadable test files -> ERROR with the reason" "$R" test_usage

# Situation: one good file and one missing file in the same call. Expect: ERROR in total, the good file still reported.
test_usage_partial() {
  fake; chart app; suite a one; run "app:$T/a_test.yaml" "app:$T/none.yaml"
  want_rc 2 "one file could not be measured"; want '[.tests[].status]' '["STABLE"]' "the good file is still checked"
}
t "[usage][neg] one missing file next to a good one -> ERROR in total, good file still checked" "$R" test_usage_partial

# Situation: settings that would make the check blind (1 run, 0 s gap) or nonsense. Expect: exit 2, helm never started.
test_env() {
  fake; chart app; suite a one; local e
  for e in FLAKY_RUNS=1 FLAKY_RUNS=11 FLAKY_RUNS=x FLAKY_GAP=0 FLAKY_GAP=0.5 FLAKY_GAP=61 FLAKY_TIMEOUT=0 FLAKY_TIMEOUT=x; do
    OUT=$(env "$e" "$SCRIPT" "$T/pr" "app:$T/a_test.yaml" 2>&1); RC=$?; want_rc 2 "$e"; want_out "${e%%=*} must be" "$e is refused"
  done
  [ ! -f "$T/calls" ] || fail_if "helm must not run with a refused setting"
}
t "[usage][neg] settings that make the check blind (1 run, no gap) -> refused" "FLAKY_RUNS=1 $R" test_env

# =============================================================== DECIDE ===

# Situation: 2 tests, green everywhere. Expect: STABLE, exit 0; 3 runs alone + 1 full; a pause of 1.1 s between runs.
test_stable() {
  fake; chart app; suite a one two; run "app:$T/a_test.yaml"
  want_rc 0 "nothing flaky"; want '[.tests[] | [.it, .status]]' '[["one","STABLE"],["two","STABLE"]]' "both stable"
  want '.tests[0].runs' '{"1":"pass","2":"pass","3":"pass","full":"pass"}' "3 runs + full suite"
  want_out "FLAKY CHECK: STABLE" "last line"
  [ "$(cat "$T/sleeps" 2>/dev/null | paste -sd, -)" = "1.1,1.1" ] || fail_if "must pause 1.1 s between the runs (the chart's clock counts seconds)"
  [ "$(awk '$1 != "full" {print $3}' "$T/calls" | sort -u | wc -l)" = 1 ] || fail_if "the runs alone must share one copy (snapshots)"
}
t "[decide] green in every run -> STABLE, 3 runs 1.1 s apart + full suite" "$R" test_stable

# Situation: red only in run 1, 2 or 3. Expect: FLAKY each time – whichever run is the odd one.
test_flaky_each() {
  fake; chart app; suite a one two three four; plan "flk1.0 1 fail" "flk1.1 2 fail" "flk1.2 3 fail"; run "app:$T/a_test.yaml"
  want_rc 1 "flaky tests"; want '[.tests[].status]' '["FLAKY","FLAKY","FLAKY","STABLE"]' "each odd run is seen, the 4th is fine"
  want '.tests[1].runs' '{"1":"pass","2":"fail","3":"pass","full":"pass"}' "says which run"
}
t "[decide] red in only one of the runs (first, middle, last) -> FLAKY" "$R" test_flaky_each

# Situation: test one is green, red; test two red, green: the total (1 of 2 red) never changes.
# Expect: both FLAKY – comparing totals would miss it.
test_swap() {
  fake; chart app; suite a one two; plan "flk1.0 1 fail" "flk1.0 3 fail" "flk1.1 2 fail" "flk1.1 full fail"; run "app:$T/a_test.yaml"
  want_rc 1 "flaky"; want '[.tests[].status]' '["FLAKY","FLAKY"]' "decided per test"
}
t "[decide] two tests swap green and red, same total -> both FLAKY" "$R" test_swap

# Situation: red in every run. Expect: FAILING, exit 3, "not flaky" – the developer looks for a bug, not for chance.
test_failing() {
  fake; chart app; suite a one two; plan "flk1.0 1 fail" "flk1.0 2 fail" "flk1.0 3 fail" "flk1.0 full fail"; run "app:$T/a_test.yaml"
  want_rc 3 "failing, none flaky"; want '[.tests[].status]' '["FAILING","STABLE"]' "a steady red is a real failure"; want_out "not flaky" "said in words"
}
t "[decide][neg] red in every run -> FAILING, not FLAKY" "$R" test_failing

# Situation: green alone but red in the full suite, and the other way round. Expect: FLAKY + "depends on the other tests".
test_full() {
  fake; chart app; suite a one two; plan "flk1.0 full fail" "flk1.1 1 fail" "flk1.1 2 fail" "flk1.1 3 fail"; run "app:$T/a_test.yaml"
  want_rc 1 "flaky"; want '[.tests[].status]' '["FLAKY","FLAKY"]' "full suite differs"
  want '[.tests[].reason | contains("depends on the other tests")]' '[true,true]' "the cause is named"
  want '[.tests[].reason[0:9]]' '["green alo","red alone"]' "which way round"
}
t "[decide] different answer only with the full suite -> FLAKY, depends on the other tests" "$R" test_full

# Situation: a flaky and a failing test together. Expect: exit 1 (flaky wins), both named.
test_both() {
  fake; chart app; suite a one two; plan "flk1.0 2 fail" "flk1.1 1 fail" "flk1.1 2 fail" "flk1.1 3 fail" "flk1.1 full fail"; run "app:$T/a_test.yaml"
  want_rc 1 "flaky before failing"; want .summary '{"STABLE":0,"FLAKY":1,"FAILING":1,"ERROR":0}' "both counted"
}
t "[decide] a flaky and a failing test together -> exit FLAKY, both listed" "$R" test_both

# ========================================================== NOT MEASURED ===

# Situation: a test is skipped; another has no result in one run. Expect: ERROR, exit 2 – never STABLE.
test_notrun() {
  fake; chart app; suite a one two three; plan "flk1.0 1 skip" "flk1.0 2 skip" "flk1.0 3 skip" "flk1.0 full skip" "flk1.1 2 none"; run "app:$T/a_test.yaml"
  want_rc 2 "not measured"; want '[.tests[].status]' '["ERROR","ERROR","STABLE"]' "not run is not green"
  want_out "did not run in: 2" "says which run"; want_out "(skipped)" "says it was skipped"
}
t "[error][neg] skipped test or no result in one run -> ERROR, never STABLE" "$R" test_notrun

# Situation: one test is flaky, another did not run. Expect: exit 2, and the flaky one is still listed as FLAKY.
test_error_and_flaky() {
  fake; chart app; suite a one two; plan "flk1.0 2 fail" "flk1.1 3 none"; run "app:$T/a_test.yaml"
  want_rc 2 "something was not measured"; want '[.tests[].status]' '["FLAKY","ERROR"]' "the proof of flaky is not lost"
}
t "[error] a flaky test next to one that did not run -> ERROR in total, flaky one still named" "$R" test_error_and_flaky

# Situation: run 2 hangs. Expect: ERROR naming the time limit – not flaky, not stable.
test_timeout() {
  fake; chart app; suite a one; plan "hang 2"; export FLAKY_TIMEOUT=2; run "app:$T/a_test.yaml"
  want_rc 2 "time limit"; want_out "run 2: stopped at the time limit of 2 s" "says why"; want '[.tests[].status]' '["ERROR"]' "no answer in run 2"
}
t "[error][neg] a run hangs -> stopped at the time limit, ERROR" "FLAKY_TIMEOUT=2 $R" test_timeout

# Situation: helm unittest exits red although every test looks green (plugin crash). Expect: ERROR with its last lines.
# In the full suite a red exit is normal (an old test of the chart may fail): not our tests' problem.
test_crash() {
  fake; chart app; suite a one; plan "rc 3 7"; run "app:$T/a_test.yaml"
  want_rc 2 "result not understood"; want_out "run 3: helm unittest failed (exit 7) without a failed test: boom" "shows the log"
  rm -f "$T"/n.*; plan "rc full 1"; run "app:$T/a_test.yaml"; want_rc 0 "an old red test in the full suite does not count"
}
t "[error] helm fails without a red test -> ERROR; an old red test in the full suite -> ignored" "$R" test_crash

# ================================================================ REPORT ===

# Situation: two tests with the SAME name, only the second flaky. Expect: only the second FLAKY (results not mixed up).
test_samename() {
  fake; chart app; suite a same same; plan "flk1.1 2 fail"; run "app:$T/a_test.yaml"
  want '[.tests[] | [.it, .status]]' '[["same","STABLE"],["same","FLAKY"]]' "told apart"
}
t "[report] two tests with the same name -> told apart" "$R" test_samename

# Situation: files for two charts, flaky only in the second. Expect: right chart and file named.
test_charts() {
  fake; chart app; chart web; suite a one; suite b two; plan "flk2.0 1 fail"; run "app:$T/a_test.yaml" "web:$T/b_test.yaml"
  want_rc 1 "flaky"; want '[.tests[] | [.chart, .status]]' '[["app","STABLE"],["web","FLAKY"]]' "per chart"
  want ".tests[1].file == \"$T/b_test.yaml\"" true "the file as given"
}
t "[report] two charts -> the right chart and file are named" "$R" test_charts

# Situation: a flaky test. Expect: name, runs, message of the first red run (readable, not XML), a repro; text = file.
test_text() {
  fake; chart app; suite a "[spec positive 1] name <x>"; plan "flk1.0 2 fail" "flk1.0 3 fail"; run "app:$T/a_test.yaml"
  want_out 'FLAKY     [spec positive 1] name <x>' "the real name, not the ID"; want_out "runs: 1=pass 2=fail 3=fail full=pass" "every run"
  want_out 'first red run: - run 2: a < b "x"' "first red message, readable"; want_out "Repro: FLAKY_RUNS=5 ci/scripts/flaky-check.sh $T/pr app:$T/a_test.yaml" "repro"
  [ "$(cat "$T/out/flaky-report.txt")" = "$(sed 1d <<<"$OUT")" ] || fail_if "flaky-report.txt must hold the report"
}
t "[report] a flaky test shows its name, every run, the first red message and a repro" "$R" test_text

# Situation: FLAKY_RUNS=5, red only in run 5. Expect: 5 runs, FLAKY.
test_runs() {
  fake; chart app; suite a one; plan "flk1.0 5 fail"; export FLAKY_RUNS=5; run "app:$T/a_test.yaml"
  want_rc 1 "run 5 differs"; want '.tests[0].runs | length' 6 "5 + full"
}
t "[report] FLAKY_RUNS=5 -> five runs, the fifth counts too" "FLAKY_RUNS=5 $R" test_runs

# ================================================ REAL helm, REAL chart ===

REALR="ci/scripts/flaky-check.sh . kubequery:<suite>   (suite: see the test)"
# Situation: no cluster name set -> the hostname holds the current time; a snapshot of it, next to a test that sets the
# name. Expect: snapshot FLAKY, the fixed name STABLE. The PR code itself is not changed by the check.
test_real_time() {
  real_chart; cat > "$T/r_test.yaml" <<'Y'
suite: hostname
templates: [deployment.yaml]
tests:
  - it: hostname from the clock
    asserts: [{matchSnapshot: {path: spec.template.spec.hostname}}]
  - it: hostname set by the customer
    set: {deployment.spec.hostname: my-cluster}
    asserts: [{equal: {path: spec.template.spec.hostname, value: my-cluster}}, {matchSnapshot: {path: spec.template.spec.hostname}}]
Y
  local b a; b=$(cd "$T/pr" && find . -type f -exec cksum {} + | sort); run "kubequery:$T/r_test.yaml"; a=$(cd "$T/pr" && find . -type f -exec cksum {} + | sort)
  want_rc 1 "the clock moves"; want '[.tests[].status]' '["FLAKY","STABLE"]' "clock = flaky, fixed name = stable"
  [ "$a" = "$b" ] || fail_if "the PR code must not be changed (snapshots go to the copy)"
}
t "[real] hostname from the current time -> FLAKY; name set by the customer -> STABLE; PR code untouched" "$REALR" test_real_time

# Situation: webhooks on -> a new random certificate per run. Expect: a snapshot of it is FLAKY; "it exists" is STABLE.
test_real_cert() {
  real_chart; cat > "$T/r_test.yaml" <<'Y'
suite: certificate
templates: [validating-webhooks.yaml]
values: [../../../ci/values-profiles/kubequery/protect-admission.yaml]
tests:
  - it: exact certificate
    documentSelector: {path: kind, value: Secret}
    asserts: [{matchSnapshot: {path: "data[\"tls.crt\"]"}}]
  - it: a certificate exists
    documentSelector: {path: kind, value: Secret}
    asserts: [{exists: {path: "data[\"tls.crt\"]"}}]
Y
  run "kubequery:$T/r_test.yaml"; want_rc 1 "random certificate"; want '[.tests[].status]' '["FLAKY","STABLE"]' "exact value flaky, existence stable"
}
t "[real] exact random certificate -> FLAKY; certificate exists -> STABLE" "$REALR" test_real_cert

# Situation: a real test that is simply wrong. Expect: FAILING with helm-unittest's message.
test_real_failing() {
  real_chart; printf 'suite: s\ntemplates: [deployment.yaml]\ntests:\n  - it: wrong kind\n    asserts: [{isKind: {of: DaemonSet}}]\n' > "$T/r_test.yaml"
  run "kubequery:$T/r_test.yaml"; want_rc 3 "always red"; want '[.tests[].status]' '["FAILING"]' "steady red"; want '.tests[0].first_red | contains("isKind")' true "message kept"
}
t "[real][neg] a wrong expectation -> FAILING with the reason" "$REALR" test_real_failing

# Situation: PR #66 code + our 12 reviewed tests, with the whole kubequery suite. Expect: 12 STABLE.
test_real_pr66() {
  git -c safe.directory='*' cat-file -e origin/pr/66 2>/dev/null || { SKIP="origin/pr/66 not in this checkout"; return; }
  mkdir -p "$T/pr"; git -c safe.directory='*' archive origin/pr/66 charts | tar -x -C "$T/pr"
  mkdir -p "$T/pr/charts/kubequery/tests"; cp -R "$REPO/charts/kubequery/tests/." "$T/pr/charts/kubequery/tests/"
  run "kubequery:$REPO/ci/generated/pr-66/kubequery_test.yaml"
  want_rc 0 "our reviewed tests are stable"; want .summary '{"STABLE":12,"FLAKY":0,"FAILING":0,"ERROR":0}' "all 12"
}
t "[pr66-real] real PR #66 + our 12 reviewed tests -> all STABLE" \
  "ci/scripts/flaky-check.sh <PR 66 code> kubequery:ci/generated/pr-66/kubequery_test.yaml" test_real_pr66

# ---------------------------------------------------------------- summary ---
wait
cat "$ALL"/* 2>/dev/null
cnt() { cat "$ALL"/* 2>/dev/null | grep -c "^$1  "; }
P=$(cnt PASS); F=$(cnt FAIL); S=$(cnt SKIP)
echo
echo "Flaky check tests: $P passed, $F failed, $S skipped, $N total"
[ "$((P + F + S))" = "$N" ] || { echo "ERROR: $((N - P - F - S)) test(s) gave no result"; exit 1; }
[ "$F" = 0 ] || { cat "$ALL"/* | sed -n 's/^FAIL  /  failed: /p'; exit 1; }
