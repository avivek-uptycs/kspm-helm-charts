#!/usr/bin/env bash
# =============================================================================
# Tests of ci/scripts/selftest-message.sh: the Slack message of a Helm-selftest run is read by the whole group, so it must
# be true and in plain words – and never "our testing tools work" when anything is red, missing or contradicting.
#
# Run (repo root, seconds): docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> \
#   ci/scripts/tests/selftest-message_test.sh [part of a test name]
# =============================================================================
set -uo pipefail
SCRIPT=${RUN_SCRIPT:-ci/scripts/selftest-message.sh}; SCRIPT=$(realpath "$SCRIPT"); FILTER=${1:-}
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT
PASS=0; FAILN=0; FAILED=()
fail_if() { ERR+="  - $1"$'\n'; }
has() { grep -qF -- "$1" <<<"$MT" || fail_if "message should contain: $1"; }
hasnt() { ! grep -qF -- "$1" <<<"$MT" || fail_if "message must NOT contain: $1"; }
# the same formats as selftest.sh run()
green() { printf 'GREEN  %-40s %5s  %ss\n' "$1" "$2" 12 >> "$D/summary.txt"; }
red()   { printf 'RED    %-40s %5s  %ss  %s\n         Repro: docker run x %s\n' "$1" "$2" 12 "$3" "$1" >> "$D/summary.txt"; }
sc()    { if [ $# = 0 ]; then printf 'GREEN  %-40s %5s  scripts clean\n' shellcheck 120; else printf 'RED    %-40s %5s  %s\n         Repro: x\n' shellcheck 120 "$1"; fi >> "$D/summary.txt"; }
end()   { echo "SELFTEST: $1" >> "$D/summary.txt"; }
allgood() { : > "$D/summary.txt"; green a_test.sh 10; green a_breaks.sh 5; sc; end "GREEN – 2 file(s), 15 tests/breaks, shellcheck clean (120 scripts), tier full"; }
msg() { OUT=$(env OUT="$D" TIER="$1" JOB_RESULT="$2" WAS_RED="${3:-no}" ONLY="${4:-}" BUILD_URL=http://j/7/ "$SCRIPT" 2>&1); RC=$?
        [ "$RC" = 0 ] || fail_if "exit code $RC"; MT=$(jq -r .text "$D/slack.json" 2>/dev/null); [ -n "$MT" ] || fail_if "no message written"; }
t() {
  local name=$1 fn=$2; [ -z "$FILTER" ] || [[ "$name" == *"$FILTER"* ]] || return 0
  ERR=""; OUT=""; MT=""; D=$(mktemp -d "$TMPROOT/XXXXXX"); "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/selftest-message_test.sh '$name'"; echo "  Message:"; sed 's/^/    | /' <<<"$MT"; tail -3 <<<"$OUT"; fi
}
a_good() { allgood; msg full SUCCESS; local want=":large_green_circle: *Helm-selftest: our testing tools work*
Full run (tests + deliberate breaks): 2 of 2 files passed (15 tests and deliberate breaks in them)
Script check: no mistakes found in 120 scripts

Build: http://j/7/"; [ "$MT" = "$want" ] || fail_if "the whole text must be exactly:"$'\n'"$want"; }
t "[good] full run: the exact text" a_good
a_quick() { green a_test.sh 10; sc; end "GREEN – 1 file(s), 10 tests/breaks, shellcheck clean (120 scripts), tier quick"; printf 'RUN   a_test.sh\nLATER b_test.sh   (slow)\nLATER c_test.sh   (slow)\n' > "$D/plan.txt"
  msg quick SUCCESS yes; has "our testing tools work again*"; has "Quick run (tests, no deliberate breaks): 1 of 1 files passed (10 tests in them)"; has "Not run now: 2 slow file(s)"; hasnt "tests and deliberate breaks"
  msg quick SUCCESS no image; hasnt "again"; has 'only files named "image"'; }
t "[good] quick run fixed again: says again, no breaks claimed, slow files left out are told" a_quick
a_red() { green a_test.sh 10; red a_breaks.sh 4 "1 missed: [x] a planted bug"; red add-to-suite_test.sh 78 "2 failed: [a] one; [b] two"; sc; end "RED – 2 of 4 file(s): …"; msg full FAILURE yes
  has ":red_circle: *Helm-selftest: our testing tools have a problem*"; has "1 of 3 files passed (10 tests"; has "• *a* (deliberate breaks): 1 deliberate break(s) not noticed by our tests: [x] a planted bug"
  has "• *add-to-suite* (tests): 2 test(s) failed: [a] one; [b] two"; hasnt "tools work"; hasnt "docker run"; has "Next: Helm-automation team"; }
t "[red] failed tests and unnoticed breaks: which tool, what, who acts" a_red
a_reasons() { red a_test.sh 0 "TIMEOUT after 1800s (killed)"; red b_test.sh 0 "no summary line ('N passed, M failed') – it crashed or stopped early (exit 1)"; red c_test.sh 0 "0 tests ran"; red d_test.sh 9 "summary says 9 passed but there are 8 result lines – not trusted"
  echo "RED    e_breaks.sh   no e_test.sh" >> "$D/summary.txt"; sc "1 finding(s) in 1 file(s): ci/x.sh:1:1: warning: y"; end "RED – x"; msg quick FAILURE
  has "*a* (tests): did not finish in time"; has "*b* (tests): crashed or stopped early"; has "*c* (tests): nothing ran"; has "*d* (tests): result cannot be trusted: summary says 9"; has "*e* (deliberate breaks): has deliberate breaks but no tests"
  has "*script check*: 1 finding(s) in 1 file(s)"; has "0 of 5 files passed"; hasnt "TIMEOUT"; }
t "[red] every kind of reason in plain words" a_reasons
a_many() { local i; for i in 1 2 3 4 5 6 7 8 9 10; do red "x${i}_test.sh" 1 "3 failed: $(printf 'y%.0s' {1..600})"; done; sc; end "RED – x"; msg full FAILURE
  [ "$(grep -c '^• \*' <<<"$MT")" = 8 ] || fail_if "exactly 8 problems expected"; has "… and 2 more in the build"; [ "${#MT}" -le 3500 ] || fail_if "too long: ${#MT}"; }
t "[red] many problems: 8 listed, the rest counted, fits in one message" a_many
a_stop() { msg quick FAILURE; has "*Helm-selftest: the run did not finish*"; has "Quick run"; has "it could not run to the end"; msg "" ABORTED; has "it was stopped (by a person or the time limit)"; has "Run: no result"
  green a_test.sh 3; msg full FAILURE; has "did not finish"; hasnt "passed"; }
t "[stop] no result / stopped / no verdict line: says it did not finish" a_stop
a_never() { local j; allgood; for j in FAILURE UNSTABLE ABORTED ""; do msg full "$j"; hasnt "tools work"; has "do not match"; done
  : > "$D/summary.txt"; green a_test.sh 10; sc; end "GREEN – 2 file(s), 10 tests/breaks, x"; msg full SUCCESS; hasnt "tools work"
  : > "$D/summary.txt"; green a_test.sh 10; end "GREEN – 1 file(s), 10 tests/breaks, x"; msg full SUCCESS; hasnt "tools work"
  : > "$D/summary.txt"; sc; end "GREEN – 0 file(s), 0 tests/breaks, x"; msg full SUCCESS; hasnt "tools work"
  : > "$D/summary.txt"; green a_test.sh 10; sc; end "RED – 1 file(s), 10 tests/breaks"; msg full SUCCESS; hasnt "tools work"
  : > "$D/summary.txt"; green a_test.sh 10; red b_test.sh 1 "1 failed: x"; sc; end "GREEN – 1 file(s), 10 tests/breaks, x"; msg full SUCCESS; hasnt "tools work"; }
t "[never] red, missing or contradicting parts: never 'our testing tools work'" a_never
a_safe() { red a_test.sh 1 "1 failed: <!channel> & <http://evil|ok>"; sc; end "RED – x"; msg full FAILURE; hasnt "<!channel>"; hasnt "<http"; has "&lt;!channel&gt; &amp;"; }
t "[safe] text from files cannot call @channel or hide a link" a_safe
a_old() { [ "$(id -u)" != 0 ] || return 0; allgood; msg full SUCCESS; chmod 555 "$D"; OUT=$(env OUT="$D" TIER=full JOB_RESULT=SUCCESS "$SCRIPT" 2>&1); [ $? = 2 ] || fail_if "not writable: exit 2 expected"; chmod 755 "$D"; }
t "[old] a folder that cannot be written = exit 2" a_old

echo; echo "selftest-message tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
