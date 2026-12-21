#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/selftest.sh (review item H1: the Helm-selftest job). Each test builds a small fake repo (git)
# with fake *_test.sh / *_breaks.sh files that print exactly what a real suite prints (PASS / FAIL / CAUGHT / MISSED
# lines + the summary line), or misbehave (crash, hang, lie in the summary, exit 1), then runs selftest.sh there and
# checks the verdict, exit code, summary.txt and junit.xml.
#
# Run (repo root, in the CI tool image, ~1-2 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace \
#     bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/tests/selftest_test.sh ["part of a test name"]
# RUN_SCRIPT = a copy of selftest.sh to test instead (selftest_breaks.sh)
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/selftest.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
ST=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/selftest.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-selftest.sh}")
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# the job's own settings (Jenkins passes them into this container) must not leak into the fake runs
unset ONLY JOBS BASE_REF SLOW TEST_TIMEOUT BREAKS_TIMEOUT SELFTEST_DIR RESULTS_DIR TOOL_IMAGE BUILD_URL
G=(git -c user.name=t -c user.email=t@t -c init.defaultBranch=main -c commit.gpgsign=false)

# ------------------------------------------------------------------ fake repo
newrepo() {
  R=$T/repo; rm -rf "$R"; mkdir -p "$R/ci/scripts/tests" "$R/ci/scripts/lib" "$R/charts/x"
  printf '#!/usr/bin/env bash\necho script\n' > "$R/ci/scripts/fresh-install.sh"
  printf '#!/usr/bin/env bash\necho helper\n' > "$R/ci/scripts/helper.sh"
  printf '#!/usr/bin/env bash\necho other\n' > "$R/ci/scripts/other.sh"
  echo '# lib' > "$R/ci/scripts/lib/kind.sh"; echo 'name: x' > "$R/charts/x/Chart.yaml"; echo docs > "$R/README.md"
  "${G[@]}" init -q "$R"
}
commit() { "${G[@]}" -C "$R" add -A >/dev/null && "${G[@]}" -C "$R" commit -qm "${1:-c}" >/dev/null; }
# suite <file> <body>: a fake suite file (bash)
suite() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$R/ci/scripts/tests/$1"; chmod +x "$R/ci/scripts/tests/$1"; }
good()  { suite "$1" "echo 'PASS  [$1] one'; echo 'PASS  [$1] two'; echo 'Fake tests: 2 passed, 0 failed, 2 total'"; }
goodb() { suite "$1" "echo 'CAUGHT  [$1] break one   by: x'; echo; echo 'Fake breaks: 1 caught, 0 missed, 1 total'"; }
# st <args>: run selftest.sh in the fake repo (env vars in E=(...))
st() {  # a hang must FAIL the test, not stop the suite: every call has a time limit
  OUT=$(cd "$R" && timeout -k 5 120 env "${E[@]}" "$ST" "$@" 2>&1); RC=$?
  case $RC in 124|137|143) ERR+="  - selftest.sh $* did not finish within 120 s (hang)"$'\n' ;; esac
}
SUM() { cat "$R/ci-results/selftest/summary.txt" 2>/dev/null; }
JU()  { cat "$R/ci-results/selftest/junit.xml" 2>/dev/null; }

want_rc()    { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()  { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no()    { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_sum()   { grep -qE -- "$1" <<<"$(SUM)" || ERR+="  - summary.txt should match: $1"$'\n'; }
want_ju()    { grep -qF -- "$1" <<<"$(JU)" || ERR+="  - junit.xml should contain: $1"$'\n'; }
want_ran()   { [ -f "$R/ci-results/selftest/$1.log" ] || ERR+="  - $1 should have run (no log)"$'\n'; }
want_notran(){ [ ! -e "$R/ci-results/selftest/$1.log" ] || ERR+="  - $1 must NOT run (log exists)"$'\n'; }
want_red()   { want_rc 1; want_text "SELFTEST: RED"; want_sum "^RED +$1 .*$2"; }
fail_if()    { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; E=(JOBS=3); newrepo
  "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
       echo "  Output:"; sed 's/^/    | /' <<<"$OUT" | head -60; fi
}
RP="ci/scripts/tests/selftest_test.sh"

# ================================================================ positive
t_green() {
  good a_test.sh; good b_test.sh; commit; st run quick
  want_rc 0; want_text "SELFTEST: GREEN – 2 file(s), 4 tests/breaks, tier quick"; want_no "RED"
  want_sum '^GREEN +a_test.sh +2 '; want_sum '^GREEN +b_test.sh +2 '
  want_ju 'tests="6" failures="0"'; want_ju 'classname="selftest.a_test" name="[a_test.sh] one"'
  want_ju 'name="a_test.sh: ran completely"'
  grep -q '^PASS  \[a_test.sh\] one' "$R/ci-results/selftest/a_test.sh.log" || fail_if "a_test.sh.log must hold the file's full output"
}
t "[green] two passing test files -> GREEN, exit 0, one JUnit row per test + 'ran completely' per file" "$RP green" t_green

t_full() {
  good a_test.sh; goodb a_breaks.sh; commit
  st run quick; want_rc 0; want_ran a_test.sh; want_notran a_breaks.sh; want_text "1 file(s)"
  st run full;  want_rc 0; want_ran a_test.sh; want_ran a_breaks.sh; want_text "SELFTEST: GREEN – 2 file(s), 3 tests/breaks, tier full"
  want_ju 'classname="selftest.a_breaks" name="[a_breaks.sh] break one   by: x"'
}
t "[tiers] quick runs no breaks; full runs tests AND breaks (break rows in JUnit)" "$RP tiers" t_full

t_copy() {
  suite a_test.sh 'git rev-parse --verify -q HEAD >/dev/null && echo "PASS  sees git history"
rm -f ci/scripts/other.sh; touch made-by-test; echo "PASS  wrote"; echo "x tests: 2 passed, 0 failed, 2 total"'
  commit; st run quick
  want_rc 0; want_sum '^GREEN +a_test.sh +2 '
  [ -f "$R/ci/scripts/other.sh" ] || fail_if "the test deleted a file of the REAL workspace (must run on a copy)"
  [ ! -e "$R/made-by-test" ] || fail_if "the test wrote into the REAL workspace (must run on a copy)"
  [ ! -e "$R/ci-results/selftest/made-by-test" ] || fail_if "copy leaked into the results"
}
t "[copy] each file runs on its own copy with git history; the real workspace is never changed" "$RP copy" t_copy

t_nocopy_results() {
  mkdir -p "$R/ci-results"; echo old > "$R/ci-results/big.log"
  suite a_test.sh '[ -e ci-results/big.log ] && echo "FAIL  results copied" || echo "PASS  no results in the copy"; echo "x tests: 1 passed, 0 failed, 1 total"'
  commit; st run quick; want_rc 0
}
t "[copy] ci-results/ is not copied into the per-file copy" "$RP results" t_nocopy_results

t_cache() {
  mkdir -p "$R/.cache/kubeconform"; echo schema > "$R/.cache/kubeconform/x.json"
  suite a_test.sh '[ -f .cache/kubeconform/x.json ] && echo "PASS  schema cache in the copy" || echo "FAIL  no schema cache"; echo "x tests: 1 passed, 0 failed, 1 total"'
  commit; st run quick; want_rc 0
}
t "[copy] the schema cache .cache/ IS copied (else every schema check downloads again, 1-2 min each)" "$RP 'schema cache'" t_cache

par() {  # par <n files>: each logs start/end (absolute path, outside the copy) and sleeps
  local i
  for i in $(seq 1 "$1"); do
    suite "p${i}_test.sh" "echo \"+ \$EPOCHREALTIME\" >> $T/ev; sleep 1; echo \"- \$EPOCHREALTIME\" >> $T/ev; echo 'PASS  p'; echo 'x tests: 1 passed, 0 failed, 1 total'"
  done; commit; rm -f "$T/ev"
}
maxpar() { sort -k2 -g "$T/ev" | awk '$1=="+"{c++; if(c>m)m=c} $1=="-"{c--} END{print m+0}'; }
t_jobs() {
  par 4; E=(JOBS=2); st run quick; want_rc 0
  [ "$(maxpar)" = 2 ] || fail_if "JOBS=2: at most 2 at a time AND really in parallel – max seen $(maxpar)"
  E=(JOBS=1); rm -f "$T/ev"; st run quick; want_rc 0
  [ "$(maxpar)" = 1 ] || fail_if "JOBS=1: one at a time – max seen $(maxpar)"
}
t "[jobs] JOBS=2 runs exactly 2 at a time; JOBS=1 one at a time" "$RP jobs" t_jobs

t_only() {
  good a_test.sh; goodb a_breaks.sh; good b_test.sh; commit
  E=(ONLY=a_); st run quick; want_rc 0; want_ran a_test.sh; want_ran a_breaks.sh; want_notran b_test.sh
}
t "[only] ONLY=<part of a name> runs just the matching files, breaks included even in quick" "$RP only" t_only
t_noleak() {  # a file that fails when it sees any of selftest's own settings
  suite a_test.sh 'for v in RESULTS_DIR ONLY JOBS BASE_REF; do [ -z "${!v+x}" ] || { echo "FAIL  sees $v=${!v}"; echo "x tests: 0 passed, 1 failed, 1 total"; exit 1; }; done; echo "PASS  clean env"; echo "x tests: 1 passed, 0 failed, 1 total"'
  commit; E=(RESULTS_DIR=ci-results ONLY=a_ JOBS=2 BASE_REF=HEAD); st run quick
  want_rc 0; want_text "SELFTEST: GREEN"; grep -q 'sees ' "$R/ci-results/selftest/a_test.sh.log" 2>/dev/null && fail_if "a_test.sh saw a selftest setting: $(grep -o 'sees [^ ]*' "$R/ci-results/selftest/a_test.sh.log")"
}
t "[env] selftest's own RESULTS_DIR / ONLY / JOBS / BASE_REF are NOT passed to the files it runs (they read them too)" "$RP '[env]'" t_noleak

slowrepo() {  # a fast test, the slow fresh-install test (names helper.sh), and a base commit
  good a_test.sh; suite fresh-install_test.sh "# uses ci/scripts/helper.sh
echo 'PASS  slow'; echo 'x tests: 1 passed, 0 failed, 1 total'"; commit base; BASE=$("${G[@]}" -C "$R" rev-parse HEAD)
}
t_slow_skip() {
  slowrepo; echo more >> "$R/README.md"; echo x >> "$R/ci/scripts/other.sh"; commit
  E=("BASE_REF=$BASE" SLOW=fresh-install); st run quick
  want_rc 0; want_ran a_test.sh; want_notran fresh-install_test.sh
  want_text "LATER fresh-install_test.sh   (slow, nothing it uses changed since ${BASE:0:12}"
}
t "[slow] quick: slow test whose inputs did not change -> LATER (not run), fast ones run" "$RP 'slow test whose'" t_slow_skip

t_slow_run() {
  local p
  for p in ci/scripts/fresh-install.sh ci/scripts/helper.sh ci/scripts/lib/kind.sh charts/x/Chart.yaml ci/scripts/tests/fresh-install_test.sh; do
    newrepo; slowrepo; echo "# change" >> "$R/$p"; commit
    E=("BASE_REF=$BASE" SLOW=fresh-install); st run quick
    want_ran fresh-install_test.sh; want_text "(slow, runs: $p changed since ${BASE:0:12})"
  done
}
t "[slow] quick: slow test runs when its script, a script it names, lib/, charts/ or its own test changed" "$RP 'slow test runs'" t_slow_run

t_slow_nobase() {
  slowrepo
  E=(SLOW=fresh-install); st run quick; want_ran fresh-install_test.sh; want_text "(slow, runs: no BASE_REF"
  E=(SLOW=fresh-install BASE_REF=0000000000000000000000000000000000000000); st run quick
  want_ran fresh-install_test.sh; want_text "not found"
}
t "[slow][edge] no BASE_REF or an unknown one -> slow tests run too (never silently less)" "$RP 'BASE_REF or'" t_slow_nobase

t_plan() {
  good a_test.sh; goodb a_breaks.sh; commit; st plan full
  want_rc 0; want_text "RUN   a_test.sh"; want_text "RUN   a_breaks.sh"
  [ ! -e "$R/ci-results/selftest" ] || fail_if "plan must not run anything"
}
t "[plan] plan lists the files and runs nothing" "$RP plan" t_plan

t_order() {
  good a_test.sh; good fresh-install_test.sh; goodb a_breaks.sh; commit
  E=(SLOW=fresh-install JOBS=1); st run full; want_rc 0
  local o; o=$(grep -oE 'start [a-z_-]+\.sh' <<<"$OUT" | cut -d' ' -f2 | paste -sd' ')
  [ "$o" = "fresh-install_test.sh a_breaks.sh a_test.sh" ] || fail_if "slow tests and breaks must start first (longest first), got: $o"
}
t "[order] slow tests and breaks start before the quick tests (shorter total time)" "$RP order" t_order

# ================================================================ negative: a file is RED
t_fail() {
  good a_test.sh; suite b_test.sh "echo 'PASS  ok one'; echo 'FAIL  [b] broken thing'; echo '  - expected 1, got 2'; echo '  Repro: ci/scripts/tests/b_test.sh broken'; echo 'x tests: 1 passed, 1 failed, 2 total'; exit 1"
  commit; st run quick
  want_red b_test.sh "1 failed: \[b\] broken thing"; want_sum '^GREEN +a_test.sh'
  want_text "SELFTEST: RED – 1 of 2 file(s): b_test.sh (1 failed: [b] broken thing)"; want_text "Repro: docker run --rm"; want_text "ci/scripts/tests/b_test.sh"
  want_ju 'failures="2"'; want_ju 'name="[b] broken thing"><failure'
  local row; row=$(JU); row=${row#*'name="[b] broken thing">'}; row=${row%%</testcase>*}
  grep -qF '  - expected 1, got 2' <<<"$row" || fail_if "the test's own JUnit row must carry its failure details"
  grep -qF 'File repro: docker run' <<<"$row" || fail_if "the test's own JUnit row must carry the file repro"
}
t "[red] a FAIL line -> RED naming the test, exit 1; its JUnit row carries the reason and repro; other files still GREEN" "$RP 'FAIL line'" t_fail

t_crash() { suite a_test.sh "echo 'PASS  one'; echo boom >&2; exit 7"; commit; st run quick; want_red a_test.sh "no summary line.*exit 7"; want_ju 'name="a_test.sh: ran completely"><failure'; want_ju 'boom'; }
t "[red] file crashes before its summary line -> RED 'no summary line' (exit code shown, log tail in JUnit)" "$RP crashes" t_crash

t_zero() { suite a_test.sh "echo 'x tests: 0 passed, 0 failed, 0 total'"; commit; st run quick; want_red a_test.sh "0 tests ran"; }
t "[red] 0 tests ran (filter / harness broke) -> RED, never GREEN" "$RP '0 tests'" t_zero

t_rc() { suite a_test.sh "echo 'PASS  one'; echo 'x tests: 1 passed, 0 failed, 1 total'; exit 3"; commit; st run quick; want_red a_test.sh "exit 3 although"; }
t "[red] summary all passed but exit code 3 -> RED" "$RP 'exit code 3'" t_rc

t_lie() { suite a_test.sh "echo 'PASS  one'; echo 'PASS  two'; echo 'x tests: 3 passed, 0 failed, 3 total'"; commit; st run quick; want_red a_test.sh "says 3 passed but there are 2 result lines"; }
t "[red] summary does not match its own PASS lines -> RED 'not trusted'" "$RP 'not match'" t_lie

t_failcount() { suite a_test.sh "echo 'PASS  one'; echo 'x tests: 1 passed, 2 failed, 3 total'"; commit; st run quick; want_red a_test.sh "2 failed"; }
t "[red] failed count > 0 even with no FAIL line -> RED" "$RP 'failed count'" t_failcount

t_missed() {
  good a_test.sh; suite a_breaks.sh "echo 'CAUGHT  one   by: x'; echo 'MISSED  [a] check removed   (tests all passed)'; echo 'ERROR   break text found 0 times: old'; echo 'x breaks: 1 caught, 2 missed, 3 total'; exit 1"
  commit; st run full; want_red a_breaks.sh "2 missed: \[a\] check removed"; want_ju 'name="break text found 0 times: old"><failure'
}
t "[red] breaks: MISSED and ERROR lines -> RED with the break names" "$RP MISSED" t_missed

t_timeout() {
  suite a_test.sh "echo 'PASS  started'; sleep 61 & sleep 61; echo 'x tests: 1 passed, 0 failed, 1 total'"; good b_test.sh; commit
  local s=$SECONDS; E=(TEST_TIMEOUT=2); st run quick
  want_red a_test.sh "TIMEOUT after 2s"; want_sum '^GREEN +b_test.sh'
  [ $((SECONDS - s)) -lt 8 ] || fail_if "the timeout must stop the file and everything it started at once (run took $((SECONDS - s))s)"
  sleep 1; ! pgrep -f 'sleep 61' >/dev/null || { fail_if "a process the timed-out file started is still running"; pkill -f 'sleep 61'; }
}
t "[red] a file that hangs -> killed after TEST_TIMEOUT with everything it started, RED TIMEOUT; others still run" "$RP hangs" t_timeout

t_leftover() {
  suite a_test.sh "sleep 62 & echo 'PASS  one'; echo 'x tests: 1 passed, 0 failed, 1 total'"; commit; st run quick; want_rc 0
  sleep 1; ! pgrep -f 'sleep 62' >/dev/null || { fail_if "a background process the file left behind still runs (would eat the agent's CPU)"; pkill -f 'sleep 62'; }
}
t "[edge] a file that leaves a background process behind -> that process is killed when the file ends" "$RP 'background process'" t_leftover

t_btimeout() {
  good a_test.sh; suite a_breaks.sh "sleep 4; echo 'CAUGHT  x'; echo 'x breaks: 1 caught, 0 missed, 1 total'"; commit
  E=(TEST_TIMEOUT=2 BREAKS_TIMEOUT=30); st run full; want_rc 0; want_sum '^GREEN +a_breaks.sh'
  E=(TEST_TIMEOUT=30 BREAKS_TIMEOUT=2); st run full; want_red a_breaks.sh "TIMEOUT after 2s"
}
t "[edge] breaks files use BREAKS_TIMEOUT, test files TEST_TIMEOUT" "$RP BREAKS_TIMEOUT" t_btimeout

t_orphan() { good a_test.sh; goodb z_breaks.sh; commit; st run full; want_red z_breaks.sh "no z_test.sh"; want_ju 'name="z_breaks.sh: ran completely"><failure'; }
t "[red] a breaks file without its test file -> RED" "$RP 'without its test'" t_orphan

t_xml() {
  suite a_test.sh "echo 'PASS  a <b> & \"c\"'; echo 'FAIL  d < e'; echo '  - got & <x>'; echo 'x tests: 1 passed, 1 failed, 2 total'"; commit; st run quick
  want_rc 1; want_ju 'name="a &lt;b&gt; &amp; &quot;c&quot;"'; want_ju '  - got &amp; &lt;x&gt;'
  ! grep -q 'name="a <b>' <<<"$(JU)" || fail_if "junit.xml has unescaped < in a name"
}
t "[edge] test names and reasons with < > & \" are escaped in junit.xml" "$RP escaped" t_xml

t_stale() {
  good a_test.sh; commit; mkdir -p "$R/ci-results/selftest"; echo "RED old" > "$R/ci-results/selftest/old_test.sh.log"
  st run quick; want_rc 0; [ ! -e "$R/ci-results/selftest/old_test.sh.log" ] || fail_if "results of an earlier run must be removed"
}
t "[edge] results of an earlier run are removed first" "$RP earlier" t_stale

t_results_dir() { good a_test.sh; commit; E=(RESULTS_DIR=out2); st run quick; want_rc 0; [ -f "$R/out2/selftest/summary.txt" ] || fail_if "RESULTS_DIR not used"; }
t "[edge] RESULTS_DIR is used for every result file" "$RP RESULTS_DIR" t_results_dir

t_slack() {
  good a_test.sh; suite b_test.sh "echo 'FAIL  [b] broken'; echo 'x tests: 0 passed, 1 failed, 1 total'"; commit
  E=(BUILD_URL=http://jenkins/job/Helm-selftest/7/); st run quick; want_rc 1
  local j; j=$(jq -r .text "$R/ci-results/selftest/slack.json" 2>/dev/null) || fail_if "slack.json missing or not JSON"
  grep -qF 'Helm-selftest (quick): RED – 1 of 2 file(s): b_test.sh' <<<"$j" || fail_if "Slack text must start with the verdict, got: $j"
  grep -qE '^RED +b_test.sh' <<<"$j" || fail_if "Slack text must list the red file"; grep -qF 'Repro: docker run' <<<"$j" || fail_if "Slack text must carry the repro"
  grep -qF 'http://jenkins/job/Helm-selftest/7/' <<<"$j" || fail_if "Slack text must link the build"
  rm "$R/ci/scripts/tests/b_test.sh"; commit; E=(); st run full; want_rc 0
  j=$(jq -r .text "$R/ci-results/selftest/slack.json" 2>/dev/null)
  [ "$j" = "Helm-selftest (full): GREEN – 1 file(s), 2 tests/breaks, tier full" ] || fail_if "green Slack text wrong: $j"
}
t "[slack] slack.json: verdict, red files with repro, build link (GREEN: one line); written every run, sent by the job only on change" "$RP slack" t_slack

# ================================================================ usage / could not run
t_usage() {
  good a_test.sh; commit
  st; want_rc 2; st run; want_rc 2; st run slow; want_rc 2; st run quick extra; want_rc 2; st plan; want_rc 2
  local j; for j in 0 9 abc -1 " 3"; do E=("JOBS=$j"); st run quick; want_rc 2; done
  E=(TEST_TIMEOUT=0); st run quick; want_rc 2; E=(BREAKS_TIMEOUT=x); st run quick; want_rc 2
  E=(ONLY=nomatch); st run quick; want_rc 2; want_text "no self-test file to run"
}
t "[usage] bad tier / extra args / JOBS outside 1-8 (empty = default 3) / bad timeouts / ONLY matching nothing -> exit 2" "$RP usage" t_usage

t_nodir() { rm -rf "$R/ci/scripts/tests"; commit; st run quick; want_rc 2; want_text "not found"; }
t "[usage] no tests folder -> exit 2 (could not run), never GREEN" "$RP folder" t_nodir

# ================================================================ syntax
t_syntax() {
  good a_test.sh; commit; st syntax; want_rc 0; want_text "SYNTAX: OK –"
  printf 'if then\n' > "$R/ci/scripts/broken.sh"; st syntax; want_rc 1; want_text "FAIL  ci/scripts/broken.sh"; want_text "SYNTAX: FAILED – 1 of"
  st syntax extra; want_rc 2
}
t "[syntax] bash -n over every ci/ script: OK -> 0; a broken one is named -> 1" "$RP syntax" t_syntax

# ================================================================ Jenkins job (static)
# Situation: someone edits ci/jenkins/selftest.Jenkinsfile.
t_jenkinsfile() {
  local J=${RUN_JENKINSFILE:-$REPO/ci/jenkins/selftest.Jenkinsfile} main   # RUN_JENKINSFILE: a broken copy (selftest_breaks.sh)
  [ -f "$J" ] || { fail_if "ci/jenkins/selftest.Jenkinsfile missing"; return; }
  main=$(awk '/^  post \{/{exit} !/^ *\/\//{print}' "$J")   # the run part, comments removed (a comment proves nothing)
  grep -qF "pollSCM('H/5 * * * *')" "$J"   || fail_if "every push must start it (pollSCM every 5 min – the fork cannot call Jenkins)"
  grep -qF "cron('H 3 * * *')" "$J"        || fail_if "the full tier must run every night (~03:00, after Helm-nightly)"
  grep -qF "disableConcurrentBuilds()" "$J" || fail_if "one run at a time"
  grep -qF "currentBuild.getBuildCauses('hudson.triggers.TimerTrigger\$TimerTriggerCause') ? 'full' : 'quick'" "$J" || fail_if "TIER auto: full when the timer started it, else quick"
  grep -qF "if (!(tier ==~ /quick|full/))" "$J" || fail_if "TIER must be validated"
  grep -qF "if (!(jobs ==~ /[1-8]/))" "$J" || fail_if "JOBS must be validated (1-8)"
  grep -qF "if (!(only ==~ /[A-Za-z0-9_.-]*/))" "$J" || fail_if "ONLY must be validated"
  grep -qF "env.GIT_PREVIOUS_SUCCESSFUL_COMMIT" "$J" && grep -qF "if (!(base ==~ /([0-9a-f]{40})?/)) { base = '' }" "$J" \
    || fail_if "BASE_REF = the last green build's commit, only a full sha (else empty -> slow tests run)"
  grep -qF -- "-e KUBECONFIG=/nonexistent" <<<"$main" || fail_if "no kubeconfig may reach the self-tests"
  # every docker run (schema-cache warm-up + the tests) may mount the workspace and nothing else
  local mounts; mounts=$(grep -oE -- ' -v +[^ ]+' <<<"$main" | sort -u)
  [ "$mounts" = ' -v "$WORKSPACE":/workspace' ] || fail_if "only the workspace may be mounted, found: $(tr '\n' ' ' <<<"$mounts")"
  grep -qF -- ' -e ONLY -e JOBS -e BASE_REF -e TOOL_IMAGE -e BUILD_URL' <<<"$main" || fail_if "values must reach docker by NAME, never pasted into the command"
  grep -qF 'withEnv(["TIER=${tier}", "ONLY=${only}", "JOBS=${jobs}", "BASE_REF=${base}", "TOOL_IMAGE=${image}"])' "$J" || fail_if "validated values must be put in the environment"
  grep -qF "ci/scripts/selftest.sh syntax && ci/scripts/selftest.sh run" "$J" || fail_if "must run the syntax check, then the tier"
  grep -qF "sh 'git clean -ffdxq -e .cache/'" <<<"$main" || fail_if "clean workspace, but keep the schema cache .cache/"
  grep -qF -- '-e "K8S_VERSIONS=1.29.0 1.30.0 1.33.0"' <<<"$main" && grep -qF 'ci/scripts/validate-schemas.sh > /dev/null 2>&1' <<<"$main" \
    || fail_if "the schema cache must be warmed (1.29.0 1.30.0 1.33.0) before the tests"
  grep -qF "if (rc == 0) { currentBuild.result = 'SUCCESS' }" "$J" || fail_if "exit 0 -> SUCCESS"
  grep -qF "else if (rc == 1) { currentBuild.result = 'FAILURE' }" "$J" || fail_if "exit 1 -> FAILURE"
  grep -qF 'else { error("selftest.sh could not run' "$J" || fail_if "any other exit -> error (never green)"
  grep -qE '(^|[^a-zA-Z])retry *\(' "$J" && fail_if "no retry: a flaky test must stay visible"
  local creds; creds=$(grep -oE "credentialsId: '[^']+'" "$J" | sort -u)
  [ "$creds" = "credentialsId: 'helm-slack-webhook'" ] || fail_if "the only credential allowed is helm-slack-webhook, found: $creds"
  grep -q withCredentials <<<"$main" && fail_if "credentials only in post (Slack), never while the tests run"
  grep -qF "if (changed && params.SLACK_NOTIFY != false && fileExists('ci-results/selftest/slack.json'))" "$J" || fail_if "Slack only when the result changed"
  grep -qF "boolean changed = (prev == null) ? nowRed : ((prev.result != 'SUCCESS') != nowRed)" "$J" || fail_if "changed = red/green differs from the last build of the same tier (first build: only when red)"
  grep -qF "junit testResults: 'ci-results/selftest/junit.xml'" "$J" || fail_if "JUnit rows must be published"
  grep -qF "archiveArtifacts artifacts: 'ci-results/selftest/**'" "$J" || fail_if "results must be archived"
  grep -qiE 'git push|--force' "$J" && fail_if "the selftest job must never push"
}
t "[jenkinsfile] Helm-selftest: push poll + nightly cron, auto tier, validated params by name, no kubeconfig / extra mounts, 0/1/other -> green/red/error, Slack only on change, JUnit + archive" \
  "grep -n 'pollSCM\|cron\|rc ==\|credentialsId\|-e \|network' ci/jenkins/selftest.Jenkinsfile" t_jenkinsfile

echo
echo "Selftest tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
