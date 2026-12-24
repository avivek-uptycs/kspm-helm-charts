#!/usr/bin/env bash
# =============================================================================
# Proves the draft-learn tests can FAIL: breaks ci/scripts/draft-learn.sh on purpose, one rule at a time (in a copy –
# the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT – a rule no
# test guards could silently forget or repeat a lesson.
#
# Run (from the repo root, ~1 min; BREAK_JOBS at the same time, default 4):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/draft-learn_breaks.sh
# =============================================================================
# shellcheck disable=SC2016  # the break texts are literal script text, never expanded
set -uo pipefail
TESTS=ci/scripts/tests/draft-learn_test.sh
SCRIPT=ci/scripts/draft-learn.sh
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
  printf '%s\n' "${src/"$old"/"$new"}" > "$d/draft-learn.sh"; chmod +x "$d/draft-learn.sh"
  bash -n "$d/draft-learn.sh" 2>/dev/null || { echo "ERROR   the break is not valid bash: $what"; return; }
  RUN_SCRIPT=$d/draft-learn.sh timeout 300 "$TESTS" "$filter" > "$d/out" 2>&1; rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$d/out"; then echo "ERROR   no test gave a result for '$filter': $what"
  elif [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$d/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; fi
}

# ---- score
brk "tests of a refused draft kept" "[score][neg] refused" 'case $v in READY|GAPS|BROKEN) keep' 'case $v in *) keep'
brk "draft not kept" "[score] draft checked" 'READY|GAPS|BROKEN) keep "$n" "$sha" ||' 'READY|GAPS|BROKEN) true ||'
brk "half copy left behind" "[score][neg] draft cannot" 'rm -rf "$t"; [ -d "$to" ]' '[ -d "$to" ]'
brk "one broken report stops the others" "[score][neg] refused" '"$o" "score NOT saved"; continue; }' '"$o" "score NOT saved"; break; }'
brk "failure not in the exit code" "[score][neg] refused" 'exit $((bad * 2))' 'exit 0'
brk "failure not in the title" "[score][neg] refused" 'notes+=("PR #$1: $3"); bad=1' 'bad=1'
brk "odd line of verdicts.txt used" "[score][neg] refused" '|| { fail "?" "unexpected line in verdicts.txt" "score NOT saved"; continue; }' '|| continue'
brk "no table" "[score] draft checked" '"$SCORE_TOOL" table >' 'true >'
# ---- learn
brk "compared again every evening" "[learn] late" 'if grep -q "^$n $sha $id " "$LEARNED" 2>/dev/null; then' 'if false; then'
brk "edited tests not compared again" "[learn] late" '"^$n $sha $id "' '"^$n $sha "'
brk "not approved = an error" "[learn] late" 'if [ $rc = 3 ]; then tail -1 "$OUT/compare.log"; continue; fi' ''
brk "oldest draft compared" "[learn] newest" 'group_by(.pr) | map(last)' 'group_by(.pr) | map(first)'
brk "failed comparison remembered / hidden" "[learn] newest" '"comparison with QA NOT made"; continue; fi' '"comparison with QA NOT made"; break; fi'
brk "old results shown again" "[learn] late" 'rm -rf "${OUT:?}/pr-$n"; echo "PR #$n: already compared"' 'echo "PR #$n: already compared"'
brk "one line per run instead of per PR" "[learn] late" "awk -v n=\"\$1\" '\$1 != n' \"\$LEARNED\"" 'cat "$LEARNED"'
brk "comparison not used for the lessons" "[pr66-real]" 'COMPARE=$OUT/pr-$n/compare-report.json "$LESSONS_TOOL"' '"$LESSONS_TOOL"'
brk "damaged scores = nothing to learn" "[learn][neg]" '|| { fail "?" "$SCORES cannot be read" "scores cannot be read"; finish; }' '|| finish'

wait; cat "$TMP"/*/result
C=$(cat "$TMP"/*/result | grep -c '^CAUGHT'); echo
echo "Draft learn breaks: $C caught, $((N - C)) missed, $N total"
[ "$C" = "$N" ]
