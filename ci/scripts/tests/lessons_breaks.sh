#!/usr/bin/env bash
# =============================================================================
# Proves the lessons tests can FAIL: breaks ci/scripts/lessons.sh on purpose, one rule at a time (in a copy –
# the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT – a rule no
# test guards could silently teach the next draft something wrong.
#
# Run (from the repo root, ~1 min; BREAK_JOBS at the same time, default 4):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/lessons_breaks.sh
# =============================================================================
# shellcheck disable=SC2016  # the break texts are literal script text, never expanded
set -uo pipefail
TESTS=ci/scripts/tests/lessons_test.sh
SCRIPT=ci/scripts/lessons.sh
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
  printf '%s\n' "${src/"$old"/"$new"}" > "$d/lessons.sh"; chmod +x "$d/lessons.sh"
  bash -n "$d/lessons.sh" 2>/dev/null || { echo "ERROR   the break is not valid bash: $what"; return; }
  RUN_SCRIPT=$d/lessons.sh timeout 300 "$TESTS" "$filter" > "$d/out" 2>&1; rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$d/out"; then echo "ERROR   no test gave a result for '$filter': $what"
  elif [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$d/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; fi
}

# ---- the list
brk "too many lessons accepted" "[check][neg]" '[ $n -le $MAX ] || no' 'true || no'
brk "20 lessons refused" "[check] empty" '[ $n -le $MAX ] || no' '[ $n -lt $MAX ] || no'
brk "line that is no lesson accepted" "[check][neg]" '|| { no "not '"'- PR #<N>: <what to do>'"': ${l:0:80}"; continue; }' '|| continue'
brk "same lesson twice accepted" "[check][neg]" '[ -z "${seen[$k]:-}" ] ||' 'true ||'
brk "other example = other lesson" "[check][neg]" 's/, for example `[^`]*`//; ' ''
brk "too long lesson accepted" "[check][neg]" '[ ${#l} -le $MAXLEN ] ||' 'true ||'
brk "lesson above the heading not noticed" "[check][neg]" "no \"a lesson stands above '## Lessons'\"" 'true'
# ---- the suggestions
brk "text of the PR gets into a lesson" "[suggest][neg] orders" 'and length <= 80 and test("^[A-Za-z0-9_][A-Za-z0-9_.-]*\\z")' ''
brk "name with a second line accepted" "[suggest][neg] orders" '[A-Za-z0-9_.-]*\\z")' '[A-Za-z0-9_.-]*")'
brk "comparison of another PR used" "[suggest][neg] wrong" "'.pr == \$n and (.tests" "'(.tests"
brk "unknown PR = nothing to learn" "[suggest][neg] wrong" '[ "$score$cmp" != nullnull ] ||' 'true ||'
brk "older draft used instead of the newest" "[suggest] same mistake" 'sort_by(.date) | last' 'sort_by(.date) | first'
brk "score of another PR used" "[suggest] same mistake" 'select(.pr == $n)] | sort_by' 'select(true)] | sort_by'
brk "wrong on main not taught" "[suggest] every mistake" 'on($r["3"];' 'on(0;'
brk "same lesson twice for two reasons" "[suggest] same mistake" 'group_by(.[0]) | map(' 'map([.]) | map('
brk "settings QA had to add not taught" "[suggest] every correction" 'on(tests($k);' 'on(0;'
brk "deleted tests not taught" "[suggest] every correction" 'on([$t[] | select(.status == "DELETED")] | length;' 'on(0;'
brk "known lesson suggested again" "[suggest] lesson in the list" '[ "$(same "$o")" = "$k" ] && old=$o' 'true'
brk "lesson that did not help not noticed" "[suggest] lesson in the list" 'elif [[ "$old" == "- PR #$n: "* ]]' 'elif true'
brk "full list not said" "[suggest] lesson in the list" '[ $((have + new)) -le $MAX ] ||' 'true ||'
brk "settings counted as tests" "[suggest] every correction" 'def tests($k): [$t[] | select(.status == "ADDED" and any(.news[]?; .kind == $k))] | length;' 'def tests($k): new($k) | length;'

wait; cat "$TMP"/*/result
C=$(cat "$TMP"/*/result | grep -c '^CAUGHT'); echo
echo "Lessons breaks: $C caught, $((N - C)) missed, $N total"
[ "$C" = "$N" ]
