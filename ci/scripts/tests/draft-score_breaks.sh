#!/usr/bin/env bash
# =============================================================================
# Proves the draft-score tests can FAIL: breaks ci/scripts/draft-score.sh on purpose, one rule at a time (in a copy –
# the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT – a rule no
# test guards could silently show a wrong score.
#
# Run (from the repo root, ~1 min; BREAK_JOBS at the same time, default 4):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/draft-score_breaks.sh
# =============================================================================
# shellcheck disable=SC2016  # the break texts are literal script text, never expanded
set -uo pipefail
TESTS=ci/scripts/tests/draft-score_test.sh
SCRIPT=ci/scripts/draft-score.sh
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
  printf '%s\n' "${src/"$old"/"$new"}" > "$d/draft-score.sh"; chmod +x "$d/draft-score.sh"
  bash -n "$d/draft-score.sh" 2>/dev/null || { echo "ERROR   the break is not valid bash: $what"; return; }
  RUN_SCRIPT=$d/draft-score.sh timeout 300 "$TESTS" "$filter" > "$d/out" 2>&1; rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$d/out"; then echo "ERROR   no test gave a result for '$filter': $what"
  elif [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$d/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; fi
}

# ---- what is saved
brk "numbers of a check with an error trusted" "[add][neg] report missing" 'if . == null or .errors > 0 then null' 'if . == null then null'
brk "0 of 0 saved as a number" "[add][edge]" 'if $b == 0 then null else' 'if false then null else'
brk "tool ERROR counted as a score" "[add][neg] ERROR" 'READY|GAPS|BROKEN|REJECTED) ;;' 'READY|GAPS|BROKEN|REJECTED|ERROR) ;;'
brk "wrongly skipped cases not counted" "[add] all three" '(.skip_refused + .unknown_skips)' '0'
brk "partly covered cases not listed as open" "[add] all three" 'IN("missing", "partly", "skip-refused")' 'IN("missing", "skip-refused")'
brk "report of another PR accepted" "[add][neg] report of another" 'if .[0] != null and .[0].pr != $n then' 'if false then'
brk "missing numbers accepted" "[add][neg] report of another" 'all(type == "number" and . >= 0)' 'all(true)'
brk "broken report accepted" "[add][neg] report of another" '|| die "$d/$f is not a report"' '|| continue'
brk "odd text in a case ID saved" "[add][neg] odd text" 'then . else "(odd case ID)" end' 'then . else . end'
brk "commit not checked" "[usage]" '[[ "$sha" =~ ^[0-9a-f]{40}$ ]]' 'true'
# ---- the file
brk "same draft saved twice" "[add] same draft" "'select((.pr == \$n and .draft == \$s) | not)'" "'.'"
brk "new draft replaces the PR's older one (no trend)" "[add] same draft" '(.pr == $n and .draft == $s)' '(.pr == $n)'
brk "no lock (lines lost when runs overlap)" "[add] 12 at" 'flock -w 60 9 ||' 'true ||'
brk "damaged file read anyway" "[add][neg] damaged" 'valid || die "$SCORES is damaged – not changed; look at it by hand"' 'true'
# ---- the table
brk "not checked shown as 0" "[table] oldest" '(.cases | if . == null then "-"' '(.cases | if . == null then "0 of 0"'
brk "total printed after every row" "[table] oldest" '| join("") | sub(" +$"; "")),' '| join("") | sub(" +$"; "") | ., "Newest"),'
brk "table not sorted by date" "[table] oldest" 'sort_by(.date, .pr) as $s' '. as $s'
brk "total counts every draft of a PR" "[table] oldest" 'group_by(.pr) | map(last)' 'map(.)'
brk "PRs left out of the total not said" "[table] oldest" 'if ($c | length) < ($l | length) then' 'if false then'

wait; cat "$TMP"/*/result
C=$(cat "$TMP"/*/result | grep -c '^CAUGHT'); echo
echo "Draft score breaks: $C caught, $((N - C)) missed, $N total"
[ "$C" = "$N" ]
