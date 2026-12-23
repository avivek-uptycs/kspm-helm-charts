#!/usr/bin/env bash
# =============================================================================
# Proves the flaky-check tests can FAIL: breaks ci/scripts/flaky-check.sh on purpose, one rule at a time (in a copy –
# the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT – a rule no
# test guards could silently call a flaky test STABLE.
#
# Run (from the repo root, ~1 min; BREAK_JOBS at the same time, default 4):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/flaky-check_breaks.sh
# =============================================================================
# shellcheck disable=SC2016  # the break texts are literal script text, never expanded
set -uo pipefail
TESTS=ci/scripts/tests/flaky-check_test.sh
SCRIPT=ci/scripts/flaky-check.sh
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
JOBS=${BREAK_JOBS:-4}; N=0
shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once (plain text, no regex).
brk() {
  N=$((N + 1)); local d; d=$TMP/$(printf %03d $N); mkdir "$d"
  while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n; done
  one "$d" "$@" > "$d/result" 2>&1 &
}
one() {
  local d=$1 what=$2 filter=$3 old=$4 new=$5 src rest n=0 rc
  src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  [ "$n" = 1 ] || { echo "ERROR   break text found $n times (must be exactly 1): $what"; return; }
  printf '%s\n' "${src/"$old"/"$new"}" > "$d/flaky-check.sh"; chmod +x "$d/flaky-check.sh"
  bash -n "$d/flaky-check.sh" 2>/dev/null || { echo "ERROR   the break is not valid bash: $what"; return; }
  RUN_SCRIPT=$d/flaky-check.sh TEST_JOBS=2 timeout 300 "$TESTS" "$filter" > "$d/out" 2>&1; rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$d/out"; then echo "ERROR   no test gave a result for '$filter': $what"
  elif [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$d/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; fi
}

# ---- how it runs
brk "a fresh copy per run (snapshots of random values always pass)" "[real] exact random" \
    '    one "$T/alone" "$c" "$r" "${fargs[@]}"' '    rm -rf "$T/alone/charts/$c/tests/__snapshot__"; one "$T/alone" "$c" "$r" "${fargs[@]}"'
brk "no pause between the runs" "[decide] green in every" 'sleep "$GAP.1"' 'true'
brk "one run less than asked" "[report] FLAKY_RUNS=5" 'r <= RUNS; r++' 'r < RUNS; r++'
brk "FLAKY_RUNS ignored" "[report] FLAKY_RUNS=5" 'RUNS=${FLAKY_RUNS:-3}' 'RUNS=3'
brk "full suite never run" "[decide] different answer only" 'one "$T/full" "$c" full &' 'cp "$T/none" "$T/res.$c.full" 2>/dev/null &'
brk "only the first chart is checked" "[report] two charts" 'for c in "${CHARTS[@]+"${CHARTS[@]}"}"; do' 'for c in "${CHARTS[@]:0:1}"; do'
brk "runs in the PR code itself (writes snapshots there)" "[real] hostname" \
    'cp -R "$AFTER/charts/$c" "$T/alone/charts/$c" &&' 'ln -s "$AFTER/charts/$c" "$T/alone/charts/$c" &&'
brk "a blind setting (1 run) accepted" "[usage][neg] settings" '^([2-9]|10)$' '^([1-9]|10)$'
brk "a blind setting (no pause) accepted" "[usage][neg] settings" '^([1-9]|[1-5][0-9]|60)$' '^([0-9]|[1-5][0-9]|60)$'
# ---- the answer per test
brk "mixed answers called STABLE" "[decide] red in only one" 'index("fail")) then "FLAKY"' 'index("fail")) then "STABLE"'
brk "only the runs alone are compared (full suite ignored)" "[decide] different answer only" \
    '| ([$all[].res] | unique) as $u' '| ([$all[] | select(.run != "full") | .res] | unique) as $u'
brk "steady red called FLAKY" "[decide][neg] red in every" '$u == ["fail"] then "FAILING"' '$u == ["fail"] then "FLAKY"'
brk "not run counted as green" "[error][neg] skipped" '($r.res // "notrun")' '($r.res // "pass")'
brk "skipped counted as green" "[error][neg] skipped" 'st = "notrun"; m = "skipped"' 'st = "pass"; m = "skipped"'
brk "a flaky test hidden when it also misses a run" "[error] a flaky test" '(if ($u | index("pass")) and ($u | index("fail")) then' '(if ($all | length) == 0 then'
brk "tests with the same name mixed up" "[report] two tests with the same" 'select(.id == $t.id and .run == $n)' 'select((.id | split(".")[0]) == ($t.id | split(".")[0]) and .run == $n)'
brk "\"depends on the other tests\" not said" "[decide] different answer only" '(if $alone == ["pass"] then' '(if false then'
# ---- errors
brk "time limit not reported" "[error][neg] a run hangs" '    124|143) echo' '    999) echo'
brk "helm crash without a red test ignored" "[error] helm fails" '[ "$run" != full ] && !' 'false && !'
brk "an old red test in the full suite counts as an error" "[error] helm fails" '[ "$run" != full ] && !' '!'
brk "a missing test file ignored" "[usage][neg] one missing" 'ERRORS+=("test file $src not found"); continue' 'continue'
brk "chart name with ../ accepted" "[usage][neg] wrong" '[[ $c =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]' '[ -n "$c" ]'
# ---- report and exit codes
brk "FLAKY exits 0" "[decide] red in only one" 'FLAKY) exit 1;;' 'FLAKY) exit 0;;'
brk "FAILING exits 0" "[decide][neg] red in every" 'FAILING) exit 3;;' 'FAILING) exit 0;;'
brk "tests not measured do not make the total ERROR" "[error][neg] skipped" 'if .errors != [] or .summary.ERROR > 0' 'if .errors != []'
brk "errors do not make the total ERROR" "[error] helm fails" 'if .errors != [] or .summary.ERROR > 0' 'if .summary.ERROR > 0'
brk "failing hides flaky in the total" "[decide] a flaky and a failing" 'elif .summary.FLAKY > 0 then "FLAKY"' 'elif .summary.FLAKY > 0 and .summary.FAILING == 0 then "FLAKY"'
brk "first red message not readable (XML left in)" "[report] a flaky test" 'gsub("&lt;"; "<") |' '.  |'

wait
cat "$TMP"/*/result
C=$(cat "$TMP"/*/result | grep -c '^CAUGHT')
echo
echo "Flaky-check breaks: $C caught, $((N - C)) missed, $N total"
[ "$C" = "$N" ] || { cat "$TMP"/*/result | grep -v '^CAUGHT' | sed 's/^/  /'; exit 1; }
