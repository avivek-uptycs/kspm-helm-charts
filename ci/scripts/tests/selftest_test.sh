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
unset SPLIT PART PARTS
unset SHELLCHECK_RC SHELLCHECK_OUT SHELLCHECK_FILES SHELLCHECK_IMAGE
G=(git -c user.name=t -c user.email=t@t -c init.defaultBranch=main -c commit.gpgsign=false)

# ------------------------------------------------------------------ fake repo
# for the shellcheck-gate tests – scjob <rc> <output> [list]: what the job leaves behind (list default: the fake repo's tracked ci/*.sh); sets E
SCDIG='koalaman/shellcheck:v0.10.0@sha256:2097951f02e735b613f4a34de20c40f937a6c8f18ecb170612c88c34517221fb'
scjob() {
  mkdir -p "$R/ci-results/shellcheck"
  printf '%s' "$2" > "$R/ci-results/shellcheck/out.txt"
  if [ $# -ge 3 ]; then printf '%s' "$3" > "$R/ci-results/shellcheck/files.txt"
  else "${G[@]}" -C "$R" ls-files 'ci/*.sh' > "$R/ci-results/shellcheck/files.txt"; fi
  E=(JOBS=3 "SHELLCHECK_RC=$1")
}
NSC() { "${G[@]}" -C "$R" ls-files 'ci/*.sh' | wc -l | tr -d ' '; }
W1='ci/scripts/helper.sh:3:5: warning: foo is referenced but not assigned. [SC2154]'
W2='ci/scripts/helper.sh:7:1: warning: Quote this to prevent word splitting. [SC2046]'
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
  suite a_test.sh 'for v in RESULTS_DIR ONLY JOBS BASE_REF SHELLCHECK_RC SHELLCHECK_OUT SHELLCHECK_FILES SHELLCHECK_IMAGE; do [ -z "${!v+x}" ] || { echo "FAIL  sees $v=${!v}"; echo "x tests: 0 passed, 1 failed, 1 total"; exit 1; }; done; echo "PASS  clean env"; echo "x tests: 1 passed, 0 failed, 1 total"'
  commit; scjob 0 ''; E=(RESULTS_DIR=ci-results ONLY=a_ JOBS=2 BASE_REF=HEAD SHELLCHECK_RC=0 SHELLCHECK_OUT=ci-results/shellcheck/out.txt SHELLCHECK_FILES=ci-results/shellcheck/files.txt SHELLCHECK_IMAGE=x/sc:1); st run quick
  want_rc 0; want_text "SELFTEST: GREEN"; grep -q 'sees ' "$R/ci-results/selftest/a_test.sh.log" 2>/dev/null && fail_if "a_test.sh saw a selftest setting: $(grep -o 'sees [^ ]*' "$R/ci-results/selftest/a_test.sh.log")"
}
t "[env] selftest's own RESULTS_DIR / ONLY / JOBS / BASE_REF / SHELLCHECK_* are NOT passed to the files it runs (they read them too)" "$RP '[env]'" t_noleak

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

# Situation (night run 2026-12-25): the watchdog slept the whole time limit; killed at the wrong moment its sleep stayed
# and kept the output open -> the caller waited 30 min. Expect: no sleep as long as the limit ever exists.
t_watchdog() {
  suite a_test.sh "sleep 2; if pgrep -x -f 'sleep 47' >/dev/null; then echo 'FAIL  the watchdog sleeps the whole limit'; echo 'x tests: 0 passed, 1 failed, 1 total'; exit 1; fi; echo 'PASS  one'; echo 'x tests: 1 passed, 0 failed, 1 total'"
  commit; E=(TEST_TIMEOUT=47); st run quick; want_rc 0; want_sum '^GREEN +a_test.sh'
}
t "[edge] watchdog never sleeps the whole time limit (a leftover sleep kept the output open for 30 min)" "$RP watchdog" t_watchdog

t_stubborn() {
  suite a_test.sh "trap '' TERM; echo 'PASS  started'; for i in \$(seq 1 40); do sleep 1; done; echo 'x tests: 1 passed, 0 failed, 1 total'"; commit
  local s=$SECONDS; E=(TEST_TIMEOUT=2); st run quick; want_red a_test.sh "TIMEOUT after 2s"
  [ $((SECONDS - s)) -lt 30 ] || fail_if "a file that ignores the stop signal must be killed ~10 s later (run took $((SECONDS - s))s)"
}
t "[red] a file that ignores the stop signal -> killed ~10 s later, RED TIMEOUT" "$RP 'stop signal'" t_stubborn

# Situation: "cmd | grep -q" in a test file with pipefail: grep stops at the first match, cmd gets a broken pipe, and the
# test fails by chance (18 of 6000). Expect: nobody writes it again; write  grep -q X <<<"$(cmd)".
t_nopipe() {
  local bad; bad=$(cd "$REPO" && grep -nE '(^|[^|])\| *grep -[a-zA-Z]*q' ci/scripts/tests/*_test.sh | grep -vE '^[^:]+:[0-9]+: *#|# .*\| *grep')
  [ -z "$bad" ] || fail_if "a pipe into grep -q fails by chance under pipefail, use grep -q X <<<\"\$(cmd)\": $(cut -c1-150 <<<"$bad" | head -5)"
}
t "[static] no test file pipes into grep -q (random failures)" "$RP static" t_nopipe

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
t_half() { suite a_test.sh "printf 'PASS  a …) x\\nPASS  cut here \\342\\200\\nFake tests: 2 passed, 0 failed, 2 total\\n'"; commit; st run quick; want_rc 0; want_text "SELFTEST: GREEN – 1 file(s), 2 tests"
  yq -p xml --xml-strict-mode -o json '.' "$R/ci-results/selftest/junit.xml" > /dev/null 2>&1 || fail_if "junit.xml must stay readable for Jenkins"; want_ju 'name="a …) x"'; }
t "[edge] a name cut in the middle of a character -> junit.xml still readable, GREEN" "$RP 'middle of a character'" t_half
t_unreadable() { good b_test.sh; suite a_test.sh "printf 'PASS  a \\357\\277\\276 b\\nFake tests: 1 passed, 0 failed, 1 total\\n'"; commit; st run quick; want_red junit.xml "Jenkins cannot read the result file"; want_text "RED – 1 of 3 file(s)"; want_sum "^GREEN +a_test.sh"; }
t "[red] junit.xml that Jenkins could not read -> RED naming it, never a silent yellow" "$RP 'could not read'" t_unreadable

# ================================================================ long files in parts (SPLIT, lib/parts.sh)
# psuite <file> <n> [<extra line in t()>]: a fake file with n tests that supports PART; breaks files say CAUGHT
psuite() {
  local ok=PASS a=passed b=failed; [[ "$1" != *_breaks.sh ]] || { ok=CAUGHT; a=caught; b=missed; }
  cp "$REPO/ci/scripts/lib/parts.sh" "$R/ci/scripts/lib/parts.sh"
  suite "$1" ". ci/scripts/lib/parts.sh; N=0; F=0
t() { mine || return 0; ${3:-:}
  N=\$((N + 1)); echo \"$ok  test \$1\"; }
for i in \$(seq 1 $2); do t \$i; done; echo; parts_line
echo \"Fake tests: \$N $a, \$F $b, \$((N + F)) total\"; [ \$F = 0 ]"
}
t_parts() {
  local i; psuite a_test.sh 5; psuite b_breaks.sh 7; good b_test.sh; commit; E=(JOBS=3 "SPLIT=a_test:2 b_breaks:3"); st run full
  want_rc 0; want_sum '^GREEN +a_test.sh +5 .*longest of 2 parts'; want_sum '^GREEN +b_breaks.sh +7 .*longest of 3 parts'
  want_text "SELFTEST: GREEN – 3 file(s), 14 tests/breaks"; want_text "start a_test.sh (part 2 of 2)"
  for i in 1 2 3 4 5; do [ "$(grep -c "^PASS  test $i\$" "$R/ci-results/selftest/a_test.sh.log")" = 1 ] || fail_if "test $i must be in the joined log exactly once"; done
  want_ju 'classname="selftest.a_test" name="test 5"'; [ -z "$(find "$R/ci-results/selftest" -name "*.part[0-9]*")" ] || fail_if "the logs of the parts must be joined, not left over"
}
t "[parts] SPLIT: tests and breaks run in parts -> one GREEN row per file, every test exactly once" "$RP parts" t_parts
t_parts_fail() {
  psuite a_test.sh 5 '[ $1 != 4 ] || { F=1; echo "FAIL  test 4"; return; }'; commit; E=(SPLIT=a_test:2); st run quick
  want_red a_test.sh "1 failed: test 4"; want_ju 'name="test 4"><failure'
}
t "[parts] a failure in one part -> the file is RED with the test's name" "$RP 'failure in one part'" t_parts_fail
t_parts_crash() { psuite a_test.sh 5 '[ $1 != 4 ] || exit 7'; commit; E=(SPLIT=a_test:2); st run quick; want_red a_test.sh "no summary line in part 1 of 2 .*exit 7"; }
t "[parts] one part crashes -> RED, the part is named" "$RP 'part crashes'" t_parts_crash
t_parts_timeout() { psuite a_test.sh 4 '[ $1 != 4 ] || sleep 63'; commit; E=(SPLIT=a_test:2 TEST_TIMEOUT=2); st run quick; want_red a_test.sh "TIMEOUT after 2s"; }
t "[parts] one part hangs -> RED TIMEOUT" "$RP 'part hangs'" t_parts_timeout
t_parts_ignored() { good a_test.sh; commit; E=(SPLIT=a_test:2); st run quick; want_red a_test.sh "does not say which tests it ran"; }
t "[parts] a file that ignores PART (runs everything in every part) -> RED, not counted twice" "$RP 'ignores PART'" t_parts_ignored
t_parts_lost() {
  suite a_test.sh 'echo "PASS  t$PART"; echo "PART $PART/2: 1 of 3"; echo "Fake tests: 1 passed, 0 failed, 1 total"'
  suite b_test.sh 'echo "PASS  t$PART"; echo "PART $PART/2: 2 of 4"; echo "Fake tests: 1 passed, 0 failed, 1 total"'
  suite c_test.sh 'echo "PASS  t$PART"; echo "PART $PART/2: 1 of $((PART + 2))"; echo "Fake tests: 1 passed, 0 failed, 1 total"'
  commit; E=(JOBS=3 "SPLIT=a_test:2 b_test:2 c_test:2"); st run quick
  want_red a_test.sh "the 2 parts ran 2 of 3"; want_red b_test.sh "part 1 of 2 ran 2 but reports 1 results"; want_red c_test.sh "parts do not agree"
}
t "[parts] a test that no part ran / a result missing / parts that disagree -> RED (never silently less)" "$RP 'no part ran'" t_parts_lost
t_parts_env() {
  suite a_test.sh '[ -z "${PART+x}${PARTS+x}" ] && echo "PASS  clean" || echo "FAIL  sees PART"; echo "x tests: 1 passed, 0 failed, 1 total"'
  psuite b_test.sh 2 '[ -z "$(printenv PART PARTS)" ] || { F=1; echo "FAIL  tests started by this file would run only a part"; return; }'
  commit; E=(PART=1 PARTS=2 SPLIT=b_test:2); st run quick; want_rc 0
}
t "[parts] PART / PARTS reach only the split file, not other files or the tests it starts" "$RP 'reach only'" t_parts_env
t_parts_lib() {
  local p all="" o; psuite a_test.sh 11
  for p in 0 1 2 3; do all+=$(cd "$R" && PARTS=4 PART=$p ci/scripts/tests/a_test.sh | grep '^PASS')$'\n'; done
  [ "$(grep . <<<"$all" | sort -u | wc -l)" = 11 ] && [ "$(grep -c . <<<"$all")" = 11 ] || fail_if "4 parts together must run the 11 tests exactly once"
  o=$(cd "$R" && ci/scripts/tests/a_test.sh); [ "$(grep -c '^PASS' <<<"$o")" = 11 ] || fail_if "without PART the whole file must run"
  for p in "4 4" "x 2" "0 0" "0 x" "-1 2"; do (cd "$R" && PART=${p% *} PARTS=${p#* } ci/scripts/tests/a_test.sh >/dev/null 2>&1); [ $? = 2 ] || fail_if "PART / PARTS '$p' must be refused (exit 2)"; done
}
t "[parts] lib/parts.sh: 4 parts = every test once; not set = all; wrong values refused" "$RP 'lib/parts.sh'" t_parts_lib
t_parts_usage() { local v; good a_test.sh; commit; for v in a_test a_test:1 a_test:10 a:2 'a_test:2;x'; do E=("SPLIT=$v"); st run quick; want_rc 2; want_text "SPLIT: "; done; }
t "[parts] bad SPLIT -> exit 2" "$RP 'bad SPLIT'" t_parts_usage
# Situation: a file is added to SPLIT or renamed. Expect: the real files of the default SPLIT exist and support PART.
t_parts_static() {
  local e f; e=$(sed -n 's/^SPLIT=${SPLIT-\(.*\)}$/\1/p' "$ST"); [ -n "$e" ] || fail_if "no default SPLIT"
  for f in $e; do f="$REPO/ci/scripts/tests/${f%:*}.sh"; [ -f "$f" ] || { fail_if "SPLIT names $f, which does not exist"; continue; }
    grep -qE '^\. .*lib/parts.sh' "$f" && grep -qF 'mine || return 0' "$f" && grep -qE '^echo; parts_line$' "$f" || fail_if "$(basename "$f") does not use lib/parts.sh (source, mine, parts_line)"; done
}
t "[parts][static] every file of the default SPLIT exists and supports PART" "$RP 'default SPLIT'" t_parts_static

t_stale() {
  good a_test.sh; commit; mkdir -p "$R/ci-results/selftest"; echo "RED old" > "$R/ci-results/selftest/old_test.sh.log"
  st run quick; want_rc 0; [ ! -e "$R/ci-results/selftest/old_test.sh.log" ] || fail_if "results of an earlier run must be removed"
}
t "[edge] results of an earlier run are removed first" "$RP earlier" t_stale

t_results_dir() { good a_test.sh; commit; E=(RESULTS_DIR=out2); st run quick; want_rc 0; [ -f "$R/out2/selftest/summary.txt" ] || fail_if "RESULTS_DIR not used"; }
t "[edge] RESULTS_DIR is used for every result file" "$RP RESULTS_DIR" t_results_dir

t_no_slack() { good a_test.sh; commit; st run quick; want_rc 0; [ ! -e "$R/ci-results/selftest/slack.json" ] || fail_if "selftest.sh must not write a message (selftest-message.sh does)"; }
t "[slack] selftest.sh itself writes no Slack message" "$RP slack" t_no_slack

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

# ================================================================ shellcheck gate (the job's result -> one row, fail closed)
# Situation: the Jenkins job ran shellcheck on every tracked ci/*.sh and passes SHELLCHECK_RC; output and list are files.
want_scred() { want_rc 1; want_text "SELFTEST: RED"; want_sum "^RED +shellcheck .*$1"; want_sum "Repro: docker run --rm --network=none -v \\\$PWD:/workspace:ro -w /workspace $SCDIG"; want_ju 'name="shellcheck: every tracked ci/*.sh clean (-S warning)"><failure'; }

t_sc_clean() {
  good a_test.sh; commit; scjob 0 ''; st run quick
  want_rc 0; want_text "SELFTEST: GREEN – 1 file(s), 2 tests/breaks, shellcheck clean ($(NSC) scripts), tier quick"
  want_sum "^GREEN +shellcheck +$(NSC) +scripts clean"; want_ju 'classname="selftest.shellcheck" name="shellcheck: every tracked ci/*.sh clean (-S warning)"'
  grep -q 'selftest.shellcheck.*<failure' <<<"$(JU)" && fail_if "a clean shellcheck must not be a JUnit failure"
}
t "[shellcheck] exit 0, no output, list = every tracked ci/*.sh -> GREEN row 'shellcheck clean (N scripts)', exit 0" "$RP '[shellcheck] exit 0, no'" t_sc_clean

t_sc_find() {
  good a_test.sh; commit; scjob 1 "$W1"$'\n'"$W2"$'\n'; st run quick
  want_scred "2 finding\(s\) in 1 file\(s\): ci/scripts/helper.sh:3:5: warning"
  want_ran a_test.sh; want_sum '^GREEN +a_test.sh'
  want_text "RED – 1 of 2 file(s): shellcheck (2 finding(s)"
  want_ju 'SC2046'; grep -qE '^RED +shellcheck ' "$R/ci-results/selftest/summary.txt" || fail_if "the summary must name the shellcheck row"
}
t "[shellcheck] exit 1 with 2 warnings -> RED row with count, files, first findings, digest-pinned repro; tests still run; JUnit + summary name it" "$RP '[shellcheck] exit 1 with'" t_sc_find

t_sc_rc0out() { good a_test.sh; commit; scjob 0 "$W1"$'\n'; st run quick; want_scred "exit 0 but it printed output.*not trusted"; }
t "[shellcheck] exit 0 but output printed -> RED 'not trusted' (never GREEN on a code alone)" "$RP 'exit 0 but output'" t_sc_rc0out

t_sc_rc1none() { good a_test.sh; commit; scjob 1 $'something odd\n'; st run quick; want_scred "exit 1 but no finding could be read \(something odd\)"; }
t "[shellcheck] exit 1 but no readable finding -> RED 'not trusted'" "$RP 'no readable finding'" t_sc_rc1none

t_sc_rc3() { good a_test.sh; commit; scjob 3 $'shellcheck: unrecognized option\n'; st run quick; want_scred "could not run \(exit 3\): shellcheck: unrecognized option"; }
t "[shellcheck] exit 3 (bad options) -> RED 'could not run' with its first line" "$RP 'exit 3 (bad'" t_sc_rc3

t_sc_rc125() { good a_test.sh; commit; scjob 125 $'docker: Error response from daemon: pull access denied\n'; st run quick; want_scred "could not run \(exit 125\): docker: Error"; }
t "[shellcheck] exit 125 (image not pulled / docker error) -> RED 'could not run'" "$RP 'exit 125'" t_sc_rc125

t_sc_nan() {
  good a_test.sh; commit; scjob x ''; E=(JOBS=3 SHELLCHECK_RC=abc); st run quick; want_scred "exit code 'abc' is not a number"
  E=(JOBS=3 SHELLCHECK_RC=); st run quick; want_scred "exit code '' is not a number"
}
t "[shellcheck] SHELLCHECK_RC 'abc' or empty -> RED (not a number, not trusted)" "$RP 'not a number'" t_sc_nan

t_sc_noout() { good a_test.sh; commit; scjob 0 ''; rm "$R/ci-results/shellcheck/out.txt"; st run quick; want_scred "no output file ci-results/shellcheck/out.txt \(exit 0\)"; }
t "[shellcheck] exit 0 but no output file -> RED 'could not run'" "$RP 'no output file'" t_sc_noout

t_sc_nolist() { good a_test.sh; commit; scjob 0 ''; rm "$R/ci-results/shellcheck/files.txt"; st run quick; want_scred "no list of checked scripts"; }
t "[shellcheck] no list of checked scripts -> RED" "$RP 'no list'" t_sc_nolist

t_sc_empty() { good a_test.sh; commit; scjob 0 '' ''; st run quick; want_scred "list of checked scripts is empty"; }
t "[shellcheck] empty list (nothing was checked) + exit 0 -> RED" "$RP 'empty list'" t_sc_empty

t_sc_subset() {
  good a_test.sh; commit; scjob 0 '' $'ci/scripts/fresh-install.sh\n'; st run quick
  want_scred "checked 1 script\(s\), but the repo has $(NSC) tracked ci/\*.sh – the list differs \(missing ci/scripts/helper.sh"
  scjob 0 '' "$("${G[@]}" -C "$R" ls-files 'ci/*.sh')"$'\nci/scripts/not-in-git.sh\n'; st run quick; want_scred "extra ci/scripts/not-in-git.sh"
}
t "[shellcheck] list missing a tracked script, or naming one not in git -> RED 'list differs' (a gate on a subset proves nothing)" "$RP 'list missing'" t_sc_subset

t_sc_unset() { good a_test.sh; commit; scjob 1 "$W1"; E=(JOBS=3); st run quick; want_rc 0; want_no "shellcheck"; ! grep -q shellcheck <<<"$(SUM)$(JU)" || fail_if "no SHELLCHECK_RC -> no shellcheck row anywhere"; }
t "[shellcheck] SHELLCHECK_RC not set (run by hand) -> no row, verdict as before" "$RP 'not set (run'" t_sc_unset

t_sc_only() { good a_test.sh; good b_test.sh; commit; scjob 1 "$W1"; E+=(ONLY=b_); st run quick; want_scred "1 finding"; want_notran a_test.sh; }
t "[shellcheck] the row is judged with ONLY too (a filtered build cannot hide a red gate)" "$RP 'with ONLY too'" t_sc_only

t_sc_image() { good a_test.sh; commit; scjob 1 "$W1"; E+=(SHELLCHECK_IMAGE=reg.example/sc:9@sha256:abc); st run quick; want_sum "Repro: docker run --rm --network=none .* reg.example/sc:9@sha256:abc -S warning -f gcc"; }
t "[shellcheck] SHELLCHECK_IMAGE from the job is the image in the repro line" "$RP 'image in the repro'" t_sc_image

t_sc_full() { good a_test.sh; goodb a_breaks.sh; commit; scjob 1 "$W1"; st run full; want_scred "1 finding"; want_ran a_breaks.sh; }
t "[shellcheck] full tier: row judged, breaks still run" "$RP 'full tier: row'" t_sc_full

# ================================================================ Jenkins job (static)
# Situation: someone edits ci/jenkins/selftest.Jenkinsfile.
t_jenkinsfile() {
  local J=${RUN_JENKINSFILE:-$REPO/ci/jenkins/selftest.Jenkinsfile} main   # RUN_JENKINSFILE: a broken copy (selftest_breaks.sh)
  [ -f "$J" ] || { fail_if "ci/jenkins/selftest.Jenkinsfile missing"; return; }
  main=$(awk '/^  post \{/{exit} !/^ *\/\//{print}' "$J")   # the run part, comments removed (a comment proves nothing)
  grep -qF "pollSCM('H/5 * * * *')" "$J"   || fail_if "every push must start it (pollSCM every 5 min – the fork cannot call Jenkins)"
  grep -A1 -xF "    cron('''TZ=Asia/Kolkata" "$J" | grep -xF "H 3 * * *''')" > /dev/null \
    || fail_if "the full tier must run every night at ~03:00 IST, after Helm-regression: TZ=Asia/Kolkata + H 3 * * * (without TZ it is the Jenkins server's clock)"
  [ "$(grep -vE '^ *//' "$J" | grep -c 'cron(')" = 1 ] || fail_if "exactly one nightly timer"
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
  [ "$mounts" = $' -v "$WORKSPACE":/workspace\n -v "$WORKSPACE":/workspace:ro' ] || fail_if "only the workspace may be mounted (shellcheck: read-only), found: $(tr '\n' ' ' <<<"$mounts")"
  # the H1 shellcheck gate
  local dig; dig=$(grep -oE "koalaman/shellcheck:v0\.10\.0@sha256:[0-9a-f]{64}" "$J" | sort -u)
  [ -n "$dig" ] && [ "$(grep -c . <<<"$dig")" = 1 ] || fail_if "shellcheck image must be koalaman/shellcheck:v0.10.0 pinned by ONE sha256 digest, found: '$dig'"
  grep -qF "SC_IMAGE=\${SHELLCHECK_IMAGE:-$dig}" "$REPO/ci/scripts/selftest.sh" || fail_if "the job's shellcheck digest must equal selftest.sh's default (repro lines)"
  grep -qF "SHELLCHECK_IMAGE = '$dig'" <<<"$main" || fail_if "SHELLCHECK_IMAGE must be set in environment {} (by name, not pasted)"
  local pull; pull=$(grep -nF 'docker image inspect "$SHELLCHECK_IMAGE" > /dev/null 2>&1 || docker pull -q "$SHELLCHECK_IMAGE"' <<<"$main" | cut -d: -f1)
  [ -n "$pull" ] && [ "$pull" -lt "$(grep -n 'int scRc' <<<"$main" | cut -d: -f1)" ] || fail_if "the shellcheck image must be downloaded before the check (download text in out.txt = false red)"
  local sc; sc=$(grep -A2 'int scRc = sh(returnStatus: true' <<<"$main" | tr -d '\n')
  [ -n "$sc" ] || fail_if "the shellcheck step must run (int scRc = sh(returnStatus: true …)) – its exit code is judged by selftest.sh"
  grep -qF 'git ls-files "ci/*.sh" > ci-results/shellcheck/files.txt' <<<"$sc" || fail_if "shellcheck must check every tracked ci/*.sh and write the list"
  grep -qF -- 'docker run --rm --network=none ' <<<"$sc" || fail_if "shellcheck must run with --network=none"
  grep -qF -- '-v "$WORKSPACE":/workspace:ro' <<<"$sc" || fail_if "shellcheck must mount the workspace read-only"
  grep -qF -- '"$SHELLCHECK_IMAGE"' <<<"$sc" || fail_if "shellcheck must use the pinned \$SHELLCHECK_IMAGE"
  grep -qF -- ' -S warning -f gcc $(cat ci-results/shellcheck/files.txt) > ci-results/shellcheck/out.txt 2>&1' <<<"$sc" || fail_if "shellcheck: -S warning, gcc format, every listed file, output (stdout+stderr) to ci-results/shellcheck/out.txt"
  grep -qF '"SHELLCHECK_RC=${scRc}"' <<<"$main" && grep -qF -- ' -e SHELLCHECK_RC -e SHELLCHECK_IMAGE' <<<"$main" || fail_if "the shellcheck exit code + image must reach selftest.sh by NAME"
  [ "$(grep -n 'int scRc' <<<"$main" | cut -d: -f1)" -gt "$(grep -n "git clean -ffdxq" <<<"$main" | cut -d: -f1)" ] 2>/dev/null || fail_if "shellcheck must run after git clean (else its files are wiped)"
  [ "$(grep -n 'int scRc' <<<"$main" | cut -d: -f1)" -lt "$(grep -n 'selftest.sh syntax && ci/scripts/selftest.sh run' <<<"$main" | cut -d: -f1)" ] 2>/dev/null || fail_if "shellcheck must run before selftest.sh (which judges it)"
  grep -qF "archiveArtifacts artifacts: 'ci-results/selftest/**, ci-results/shellcheck/**'" "$J" || fail_if "shellcheck output must be archived"
  grep -qF -- ' -e ONLY -e JOBS -e BASE_REF -e TOOL_IMAGE -e SHELLCHECK_RC' <<<"$main" || fail_if "values must reach docker by NAME, never pasted into the command"
  grep -qF 'withEnv(["TIER=${tier}", "ONLY=${only}", "JOBS=${jobs}", "BASE_REF=${base}", "TOOL_IMAGE=${image}", "SHELLCHECK_RC=${scRc}"])' "$J" || fail_if "validated values must be put in the environment"
  grep -qF "ci/scripts/selftest.sh syntax && ci/scripts/selftest.sh run" "$J" || fail_if "must run the syntax check, then the tier"
  grep -qF "sh 'git clean -ffdxq -e .cache/'" <<<"$main" || fail_if "clean workspace, but keep the schema cache .cache/"
  grep -qF -- '-e "K8S_VERSIONS=1.29.0 1.30.0 1.33.0"' <<<"$main" && grep -qF 'ci/scripts/validate-schemas.sh > /dev/null 2>&1' <<<"$main" \
    || fail_if "the schema cache must be warmed (1.29.0 1.30.0 1.33.0) before the tests"
  grep -qF "if (rc == 0) { currentBuild.result = 'SUCCESS' }" "$J" || fail_if "exit 0 -> SUCCESS"
  grep -qF "else if (rc == 1) { currentBuild.result = 'FAILURE' }" "$J" || fail_if "exit 1 -> FAILURE"
  grep -qF 'else { error("selftest.sh could not run' "$J" || fail_if "any other exit -> error (never green)"
  grep -qE '(^|[^a-zA-Z])retry *\(' "$J" && fail_if "no retry: a flaky test must stay visible"
  local creds; creds=$(grep -oE "[a-zA-Z]*[cC]redential(s)?Id: *[^,)]+" "$J" | sort -u)
  [ "$creds" = "tokenCredentialId: 'slack-integration-token'" ] || fail_if "the only credential allowed is slack-integration-token (inside slackSend), found: $creds"
  grep -q withCredentials "$J" && fail_if "no credential may reach a shell of this job"
  grep -qE "sendSlack|slackSend" <<<"$main" && fail_if "Slack only in post, never while the tests run"
  grep -qF "sendSlack('ci-results/selftest/slack.json')" "$J" || fail_if "the message must be sent"
  grep -qF "if (params.SLACK_NOTIFY != false && (key == '[full]' || changed || !finished)) {" "$J" || fail_if "Slack: every full run, a quick run only on change, always when it did not finish"
  grep -qF "readFile('ci-results/selftest/summary.txt').contains('SELFTEST: ')" "$J" || fail_if "finished = the verdict line is there"
  grep -qF -- '-e BUILD_URL -e JOB_RESULT -e WAS_RED -e ONLY -e TIER ' "$J" || fail_if "the values must reach selftest-message.sh by NAME"
  grep -qF '"JOB_RESULT=${currentBuild.currentResult}"' "$J" || fail_if "the message must know Jenkins' own result"
  [ "$(grep -oE "rm -rf ci-results/selftest'|git clean -ffdxq|ci/scripts/selftest-message.sh'|writeFile file: 'ci-results|^          sendSlack\('ci" "$J" | sed 's/^ *//' | paste -sd'|')" = "rm -rf ci-results/selftest'|git clean -ffdxq|ci/scripts/selftest-message.sh'|writeFile file: 'ci-results|sendSlack('ci" ] \
    || fail_if "order: old results removed first, message made (or the fallback text), then sent once"
  grep -qF "boolean changed = (prev == null) ? nowRed : ((prev.result != 'SUCCESS') != nowRed)" "$J" || fail_if "changed = red/green differs from the last build of the same tier (first build: only when red)"
  grep -qF "junit testResults: 'ci-results/selftest/junit.xml'" "$J" || fail_if "JUnit rows must be published"
  grep -qF "archiveArtifacts artifacts: 'ci-results/selftest/**" "$J" || fail_if "results must be archived"
  grep -qiE 'git push|--force' "$J" && fail_if "the selftest job must never push"
}
t "[jenkinsfile] Helm-selftest: push poll + nightly cron, auto tier, validated params by name, no kubeconfig / extra mounts, shellcheck gate (digest, no network, read-only, by name), 0/1/other -> green/red/error, Slack every full run / on change / not finished, JUnit + archive" \
  "grep -n 'pollSCM\|cron\|rc ==\|credentialsId\|-e \|network' ci/jenkins/selftest.Jenkinsfile" t_jenkinsfile

echo
echo "Selftest tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
