#!/usr/bin/env bash
# =============================================================================
# Proves the selftest-message tests can FAIL: breaks ci/scripts/selftest-message.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, seconds):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/selftest-message_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/selftest-message.sh; TESTS=ci/scripts/tests/selftest-message_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
brk() {
  # shellcheck disable=SC2155  # basename cannot fail
  local what=$1 filter=$2 copy="$TMP/$(basename "$SCRIPT")"
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"
  chmod +x "$copy"
  env "$VAR=$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 300 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

brk "works although Jenkins says red" "[never]" ' && [ "$JOB" = SUCCESS ]' ''
brk "works although the verdict is red" "[never]" '"SELFTEST: GREEN – $ok file(s)' '"SELFTEST: "*" – $ok file(s)'
brk "works without the script check" "[never]" ' && [ "$sc" = GREEN ]' ''
brk "file count not compared" "[never]" '"SELFTEST: GREEN – $ok file(s), $n tests/breaks"*' '"SELFTEST: "*'
brk "red file next to a green verdict ignored" "[never]" 'if [ -z "$problems" ] &&' 'if true &&'
brk "missing verdict line accepted" "[stop]" '^SELFTEST:\ (GREEN|RED)\ –\  ]]' '(GREEN|RED) ]]'
brk "stopped by hand not said" "[stop]" '[ "$JOB" != ABORTED ] ||' 'true ||'
brk "failed files not counted" "[red] failed" 'bad=$((bad + 1)); ' ''
brk "unnoticed breaks told as tests" "[red] failed" '[[ "$f" != *_breaks.sh ]] ||' 'true ||'
brk "timeout not explained" "[red] every" '"$r" == TIMEOUT*' '"$r" == NOPE*'
brk "script check problem hidden" "[red] every" '[ "$v" = RED ] || {' '{'
brk "too many problems" "[red] many" 'head -8 <<<' 'cat <<<'
brk "slow files left out not told" "[good] quick" '[ "${later:-0}" = 0 ] ||' 'true ||'
brk "breaks claimed in a quick run" "[good] quick" '[ "${TIER:-}" != full ] || what=' 'what='
brk "always says again" "[good] full" '[ "${WAS_RED:-}" != yes ] ||' ''
brk "build link missing" "[good] full" '[ -z "${BUILD_URL:-}" ] || text+=' 'true || text+='
brk "text not escaped" "[safe]" "sed 's/&/\\&amp;/g; s/</\\&lt;/g; s/>/\\&gt;/g'" 'cat'
brk "write error ignored" "[old]" 'echo "ERROR: cannot write in $OUT" >&2; exit 2;' 'exit 0;'

echo
echo "selftest-message breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
