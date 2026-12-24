#!/usr/bin/env bash
# =============================================================================
# Proves the draft-compare tests can FAIL: breaks ci/scripts/draft-compare.sh on purpose, one rule at a time (in a copy –
# the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT – a rule no
# test guards could silently lose or invent a lesson.
#
# Run (from the repo root, ~1 min; BREAK_JOBS at the same time, default 4):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/draft-compare_breaks.sh
# =============================================================================
# shellcheck disable=SC2016  # the break texts are literal script text, never expanded
set -uo pipefail
TESTS=ci/scripts/tests/draft-compare_test.sh
SCRIPT=ci/scripts/draft-compare.sh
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
  printf '%s\n' "${src/"$old"/"$new"}" > "$d/draft-compare.sh"; chmod +x "$d/draft-compare.sh"
  bash -n "$d/draft-compare.sh" 2>/dev/null || { echo "ERROR   the break is not valid bash: $what"; return; }
  RUN_SCRIPT=$d/draft-compare.sh timeout 300 "$TESTS" "$filter" > "$d/out" 2>&1; rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$d/out"; then echo "ERROR   no test gave a result for '$filter': $what"
  elif [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$d/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; fi
}

# ---- which files
brk "unreviewed draft compared with itself" "[usage][neg]" "grep -q '^# REVIEWED' \"\${e#*|}\" ||" 'true ||'
brk "half-reviewed file counted as approved" "[usage][neg]" "! grep -q 'REVIEW BEFORE COMMITTING' \"\${e#*|}\" ||" 'true ||'
brk "edited tests keep their id" "[added] tests already" 'sha1sum < "${e#*|}"; done' 'echo x; done'
brk "suite without tests accepted" "[usage] wrong" 'type == "array" and length > 0' 'type == "array"'
brk "moved tests in the suite not found" "[added] tests already" 'for f in "$A"/charts/*/tests/pr"$N"_*_test.yaml' 'for f in "$A"/charts/*/tests/none"$N"_*_test.yaml'
brk "pr55 taken for pr5" "[added] tests already" 'tests/pr"$N"_*_test.yaml' 'tests/pr"$N"*_test.yaml'
brk "old file counted next to the moved one" "[added] tests already" '*"$A/charts/$c/tests/"*) ;;' '*"/nowhere/"*) ;;'
# ---- partners
brk "renamed test not recognised as kept" "[kept]" 'and .[0].skip == .[1].skip)' 'and .[0].skip == .[1].skip and false)'
brk "charts mixed" "[added] deleted" 'select(.partner == null and .chart == $x.chart)' 'select(.partner == null)'
brk "one approved test used for two drafts" "[added][edge]" '| .a[$hit.j].partner = $i end' 'end'
brk "first partner instead of the best" "[changed][edge]" 'sort_by(-.n, .j) | first' 'sort_by(.j) | first'
brk "changed + renamed test shown as deleted and added" "[changed][edge]" '| pair("inputs"; .[0].inputs == .[1].inputs)' ''
brk "other template: partner lost" "[changed][edge]" '| pair("settings"; .[0].inputs.values == .[1].inputs.values)' ''
brk "same name no longer a partner (settings changed)" "[changed] one thing" '| pair("name"; .[0].it == .[1].it)' ''
# ---- what differs
brk "null setting taken for not set" "[changed] one thing" 'select(($p | has($k))' 'select(false and ($p | has($k))'
brk "changed value reported as checks added" "[changed] one thing" 'def target: [.type, .not, .template, .documentIndex, .documentSelector,' 'def target: [.params, .type, .not, .template, .documentIndex, .documentSelector,'
brk "switched off test counted as kept" "[changed] one thing" 'and .[0].skip == .[1].skip and .[0].it' 'and .[0].it'
brk "environment change not named" "[changed] one thing" 'if ($x | env) != ($y | env)' 'if false'
brk "added tests not reported" "[added] deleted" '(.a[] | select(.partner == null)' '(.a[] | select(false)'
brk "settings the draft had already called new" "[added] deleted" 'select(all($dv[]; (has($k) | not) or .[$k] != $v[$k]))' 'select(true)'
brk "setting left at the default not noticed" "[added] deleted" 'select(all($dv[]; has($k)) and ([' 'select(false and (['
brk "base settings of a profile called left at the default" "[added] deleted" 'and ([$dv[][$k]] | unique | length) > 1' ''

wait; cat "$TMP"/*/result
C=$(cat "$TMP"/*/result | grep -c '^CAUGHT'); echo
echo "Draft compare breaks: $C caught, $((N - C)) missed, $N total"
[ "$C" = "$N" ]
