#!/usr/bin/env bash
# =============================================================================
# Proves the case-check tests can FAIL: breaks ci/scripts/check-cases.sh on purpose, one rule at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT – a rule that no
# test guards could silently count a test for a case it does not exercise, or let a case go untested.
#
# Run (from the repo root, ~5 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/check-cases_breaks.sh
# =============================================================================
# shellcheck disable=SC2016  # the break texts are literal script text, never expanded
set -uo pipefail
TESTS=ci/scripts/tests/check-cases_test.sh
SCRIPT=ci/scripts/check-cases.sh
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()
# PART / PARTS: run only every PARTS-th break, e.g. PARTS=4 PART=0..3 in four containers at the same time (default: all)
PART=${PART:-0}; PARTS=${PARTS:-1}; K=0
mine() { K=$((K + 1)); [ $((K % PARTS)) = "$PART" ]; }

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once (plain text, no regex).
brk() {
  mine || return 0
  local what=$1 filter=$2 old=$3 new=$4 copy="$TMP/check-cases.sh" src rest n=0
  src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"; chmod +x "$copy"
  RUN_SCRIPT=$copy timeout 600 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- which tests count
brk "rejected / duplicate tests counted as accepted" "[cover][neg] only a rejected" \
    'map(select(.status == "accepted") | {file, it})' 'map({file, it})'
brk "skipped helm tests counted" "[cover][neg] skipped" \
    '[$ms[0][] | select(.skip | not) |' '[$ms[0][] |'
brk "tests of another chart counted" "[cover][neg] skipped" \
    'select(.chart == $c) | . as $t' '. as $t'
# ---- which value a test sets
brk "null parent (a: null) counted for a.b: null" "[values] not set" \
    'then {"__null_parent__": true}' 'then null'
brk "null parent (a: null) counted as a.b unset" "[values] not set" \
    'select(($v | has($pp)) and $v[$pp] == null)]' 'select(false)]'
brk "map value not rebuilt from flat labels.x entries" "[values] map" \
    'then reduce ([to_entries[] | select(.key | startswith($k + "."))][]) as $e' 'then {"__unset__": true} | reduce ([][]) as $e'
brk "text \"false\" counted as plain text (would mix kinds)" "[values][neg] text" \
    'elif . == "false" then "text-false"' 'elif . == "false" then "false"'
brk "only exact values match (made-up inputs never matched by kind)" "[values] real values" \
    'map(select(.slug == $kd or (' 'map(select((.slug == $kd and .value == $v) or ('
# ---- real list items
brk "real-item cases matched only by the very value" "[items] test covers" \
    'and (.value as $o | $v | sameshape($fields; $o))' 'and false'
brk "any list counts for a real-item case" "[items][neg] text item" \
    'and shape($f) == ($o | shape($f))' 'and true'
brk "one item counts for several" "[items][neg] text item" \
    'and (length == 1) == ($o | length == 1)' 'and true'
brk "empty / null field counts as filled in" "[items][neg] text item" \
    'if . == null or . == "" or . == {} or . == [] then "empty"' 'if false then "empty"'
brk "field type ignored (a list for a map)" "[items][neg] text item" \
    '[$x, ($i[$x] | fieldkind)]' '[$x, ($i[$x] | fieldkind | if . == "empty" then . else "filled" end)]'
brk "element set by index counted as unset" "[items][neg] a.b[0]" \
    'elif any(keys[]; startswith($k + "[")) then {"__by_index__": true}' ''
# ---- templates and case status
brk "templates ignored (one template covers the whole case)" "[cover] test renders 1" \
    '(.templates | length) == 0 or $n == "*"' 'true or $n == "*"'
brk "render-error case needs a template that does not exist" "[cover] render-error" \
    'if . == "RENDER-FAILED" then "*"' 'if . == "RENDER-FAILED" then "RENDER-FAILED"'
brk "cases the PR does not change required anyway" "[cover][neg] case the PR" \
    'if (.required | not) then "not-required"' 'if false then "not-required"'
brk "collateral templates ask for tests" "[cover] collateral" \
    'select(.collateral == null) | .template | select(. != "CHART-ABSENT")' '.template | select(. != "CHART-ABSENT")'
brk "collateral in one profile hides a real change in another" "[cover] collateral" \
    '"RENDER-FAILED" then "*" else tplname end] | unique) as $need' '"RENDER-FAILED" then "*" else tplname end] | unique | . - [$case.changed_by_pr[].templates[] | select(.collateral != null) | .template | tplname]) as $need'
# ---- skips
brk "question case may be skipped" "[skip][neg] question" \
    'elif .skip_reason != null and .question then "skip-refused"' 'elif false then "skip-refused"'
brk "unknown skip IDs ignored" "[skip][neg] untested_cases names" \
    'select(. as $s | $ids | index($s) | not)' 'select(false)'
brk "no warning for a skipped case that is covered" "[skip] skipped case that is covered" \
    'select(.status == "covered" and .skip_reason != null)' 'select(false)'
# ---- trust and exit codes
brk "unstable FIND run trusted" "[usage] unstable" \
    "[ \"\$(jq '.unstable // [] | length' \"\$CJ\")\" = 0 ] ||" 'true ||'
brk "validator errors ignored" "[usage] unstable" \
    "[ \"\$(jq -r '.errors // [] | length' \"\$RJ\")\" = 0 ] ||" 'true ||'
brk "MISSING exits 0 (looks like PASS)" "[cover] test renders 1" \
    'MISSING) exit 3;;' 'MISSING) exit 0;;'

echo
echo "Case-check breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
