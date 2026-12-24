#!/usr/bin/env bash
# =============================================================================
# Proves the origin-gate tests can FAIL: breaks ci/scripts/origin-gate.sh on purpose, one break at a time (in a copy),
# and runs the tests that must notice it. Every break must be CAUGHT.
# Run (repo root, ~30 s): ci/scripts/tests/origin-gate_breaks.sh
# =============================================================================
set -uo pipefail
TESTS=ci/scripts/tests/origin-gate_test.sh SCRIPT=ci/scripts/origin-gate.sh
[ -f "$TESTS" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()
brk() {  # brk <what> <tests filter> <exact old text> <new text>
  local what=$1 filter=$2 old=$3 new=$4 src rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  [ "$n" = 1 ] || { echo "ERROR   break text found $n times: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text $n times)"); return; }
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$TMP/origin-gate.sh"; chmod +x "$TMP/origin-gate.sh"
  RUN_SCRIPT=$TMP/origin-gate.sh "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  grep -qE '^(PASS|FAIL)  ' "$TMP/out" || { echo "ERROR   no test matches '$filter': $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test)"); return; }
  if [ "$rc" = 0 ]; then echo "MISSED  $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -1 | sed 's/^FAIL  //' | cut -c1-80)"; CAUGHT=$((CAUGHT + 1)); fi
}
brk "fork allowed"                       "[refused] fork PR (origin" '  fork)     refuse' '  fork)     echo ALLOWED; exit 0; refuse'
brk "any origin word allowed"            "unknown origin word"       '  *)        refuse' '  *)        exit 0; refuse'
brk "first origin line wins"             "two origin lines"          "ORIGINS=\$(sed -nE 's/^  origin: +([a-z]+) .*/\\1/p' <<<\"\$S\")" "ORIGINS=\$(sed -nE 's/^  origin: +([a-z]+) .*/\\1/p' <<<\"\$S\" | head -1)"
brk "missing origin line allowed"        "without an origin line"    '  "")       refuse' '  "")       exit 0; refuse'
brk "missing summary allowed"            "no chart-under-test.txt"   '[ -f "$F" ] || refuse' '[ -f "$F" ] || exit 0; [ -f "$F" ] || refuse'
brk "summary of another PR accepted"     "ANOTHER PR"                'grep -qE "^  PR: +#${BASH_REMATCH[1]} " <<<"$S" || refuse' 'true || refuse'
brk "PR number prefix match (#610)"      "ANOTHER PR"                '"^  PR: +#${BASH_REMATCH[1]} "' '"^  PR: +#${BASH_REMATCH[1]}"'
brk "summary of another branch accepted" "another branch"            'grep -qF "  branch:  $CB @ " <<<"$S" || refuse' 'true || refuse'
brk "branch summary accepted for pr/N"   "BRANCH named pr/61"        'if [[ "$CB" =~ ^pr/([1-9][0-9]*)$ ]]; then' 'if [[ "$CB" =~ ^pr/([1-9][0-9]*)$ ]] && ! grep -q "branch:" <<<"$S"; then'
brk "loose origin format accepted"       "without its reason"        "'s/^  origin: +([a-z]+) .*/\\1/p'" "'s/^  origin: +([a-z]+).*/\\1/p'"
brk "unindented origin accepted"         "no indent"                 "'s/^  origin: +([a-z]+) .*/\\1/p'" "'s/^ *origin: +([a-z]+) .*/\\1/p'"
brk "own charts refused"                 "no CHART_BRANCH"           'if [ -z "$CB" ]; then echo "ALLOWED' 'if false; then echo "ALLOWED'
brk "refusal exits 0"                    "fork PR -> fresh-install"  'echo "REFUSED: $why"; exit 3' 'echo "REFUSED: $why"; exit 0'
brk "no reason file"                     "fork PR -> fresh-install"  'mkdir -p "$RD" && printf' 'mkdir -p "$RD" && true printf'
brk "reason file ignores RESULTS_DIR"    "RESULTS_DIR"               'RD=${RESULTS_DIR:-ci-results}' 'RD=ci-results'
brk "unreadable summary allowed"         "unreadable"                'S=$(cat "$F" 2>/dev/null) || refuse "$F cannot be read"' 'S=$(cat "$F" 2>/dev/null) || exit 0'
brk "unknown step accepted"              "usage"                     '^(fresh-install|upgrade|upgrade-matrix|cluster-features)$' '^[a-z-]+$'
brk "upgrade-matrix not a known step"     "upgrade-matrix"            '^(fresh-install|upgrade|upgrade-matrix|cluster-features)$' '^(fresh-install|upgrade|cluster-features)$'
brk "cluster-features not a known step"   "[cluster-features]"        '^(fresh-install|upgrade|upgrade-matrix|cluster-features)$' '^(fresh-install|upgrade|upgrade-matrix)$'
brk "two steps accepted"                 "usage"                     '[ $# -eq 1 ] && [[' '[ $# -ge 1 ] && [['
echo
echo "origin-gate breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
