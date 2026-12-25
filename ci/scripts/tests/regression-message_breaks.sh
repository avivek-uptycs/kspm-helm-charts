#!/usr/bin/env bash
# =============================================================================
# Proves the regression-message tests can FAIL: breaks ci/scripts/regression-message.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, seconds):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/regression-message_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/regression-message.sh; TESTS=ci/scripts/tests/regression-message_test.sh; VAR=RUN_SCRIPT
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

brk "all good although Jenkins says red" "[never]" '  SUCCESS:0|UNSTABLE:1' '  *:0|UNSTABLE:1'
brk "a missing result not noticed" "[never]" '  worse 2; checks="*Checks: no result*' '  checks="*Checks: no result*'
brk "unknown status accepted" "[never]" ', "INCOMPLETE")))' ', "INCOMPLETE", "NEW")))'
brk "report without versions accepted" "[never]" 'else worse 2; up="*Upgrade test: no result* – the report' 'else up="*Upgrade test: no result* – the report'
brk "report not compared with the exit code" "[never]" 'passed:passed) if' 'passed:*) if'
brk "upgrade test not started accepted" "[never]" 'none:*) worse 2; up=' 'none:*) up='
brk "upgrade test cut off accepted" "[never]" '*) worse 2; up="*Upgrade test: no result* – $(stopped)"' '*) up="*Upgrade test: no result* – $(stopped)"'
brk "broken check only yellow" "[red]" 'BROKEN) worse 2;' 'BROKEN) worse 1;'
brk "passed count wrong" "[red]" 'PASSED=$((PASSED + 1)); continue' 'continue'
brk "cannot run told as fails" "[red] a PR made" '[ "$cannot" = no ] ||' 'true ||'
brk "a red upgrade test not red" "[red] upgrade" 'red:red) worse 2; up=' 'red:red) up='
brk "gaps shown as failures" "[red] upgrade" 'if [ "$kind" = FAIL ]; then' 'if true; then'
brk "gaps not counted next to failures" "[red] upgrade" 'echo ", $i not tested")*"' 'echo "")*"'
brk "too many lines" "[red] everything" 'head -6 <<<"$1"' 'cat <<<"$1"'
brk "yellow told as red" "[yellow]" 'BEHIND) worse 1;' 'BEHIND) worse 2;'
brk "PR number asked for a commit without one" "[yellow] a commit" '[ -z "$n" ] || do="QA: run' 'do="QA: run'
brk "upgrade gap called all good" "[yellow] upgrade" 'yellow:yellow) worse 1; up=' 'yellow:yellow) up='
brk "known issues hidden" "[good] known" '[ "${w:-0}" = 0 ] ||' 'true ||'
brk "switched-off test called passed" "[good] by hand" '*Upgrade test: switched off for this run*' '*Upgrade test: passed*'
brk "main commit not shown" "[good] all good" '[ -z "$MAIN" ] || text+=' 'true || text+='
brk "build link missing" "[good] all good" '[ -z "${BUILD_URL:-}" ] || text+=' 'true || text+='
brk "unfinished run called a problem found" "[stop]" '[ -n "$done_all" ] || head=' 'true || head='
brk "stopped by hand not said" "[stop]" 'if [ "$JOB" = ABORTED ]' 'if false'
brk "text not escaped" "[safe]" "sed 's/&/\\&amp;/g; s/</\\&lt;/g; s/>/\\&gt;/g'" 'cat'
brk "links to any site" "[safe]" '^(https://github\.com/' '^(https://[a-z.]+/'
brk "cluster: report not compared with the exit code" "[cluster][never]" 'passed:passed) clusters' 'passed:*) clusters'
brk "cluster: not started accepted" "[cluster][never]" 'none:*) worse 2; clusters' 'none:*) clusters'
brk "cluster: cut off accepted" "[cluster][never]" '    *) worse 2; clusters' '    *) clusters'
brk "cluster: missing step not called unfinished" "[cluster][never]" '|| CL_ENDED=""' '|| true'
brk "cluster: a report without one passed check is passed" "[cluster][never]" 'elif [ "$p" -gt 0 ]; then seen=passed' 'else seen=passed'
brk "cluster: failure only yellow" "[cluster][red]" 'red:red) worse 2; line' 'red:red) worse 1; line'
brk "cluster: gap called good" "[cluster][yellow]" 'yellow:yellow) worse 1; line' 'yellow:yellow) line'
brk "cluster: gaps not counted next to failures" "[cluster][red]" 'echo ", $i not tested")$sk" ;;
    yellow' 'echo "")$sk" ;;
    yellow'
brk "cluster: PR of a broken promise not named" "[cluster][red]" 'name="what PR #${BASH_REMATCH[1]} promised: ${BASH_REMATCH[2]}"' 'name="${BASH_REMATCH[2]}"'
brk "cluster: check name cut at its colon" "[cluster][red]" 'name=${name%%  >>  *}' 'name=${name%%: *}'
brk "cluster: too many lines" "[red] everything" '[ "$n" -le 2 ] ||' 'true ||'
brk "cluster: skipped checks hidden when green" "[cluster][skipped]" 'open question(s) noted")$sk)' 'open question(s) noted"))'
brk "cluster: skipped checks hidden next to failures" "[cluster][skipped]" 'echo ", $i not tested")$sk"' 'echo ", $i not tested")"'
brk "cluster: skipped checks hidden next to gaps" "[cluster][skipped]" 'could not be tested$sk"' 'could not be tested"'
brk "cluster: report without a skipped count trusted" "[cluster][skipped]" 'noted,\ ([0-9]+)\ skipped$ ]]' 'noted(,\ ([0-9]+)\ skipped)?$ ]]'
brk "cluster: text not escaped" "[cluster][yellow]" '◦ $(esc <<<"$line")' '◦ $line'
brk "cluster: switched off called passed" "[good] by hand" '$what: switched off for this run' '$what: passed'
brk "write error ignored" "[old]" 'echo "ERROR: cannot write in $OUT" >&2; exit 2;' 'exit 0;'

echo
echo "regression-message breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
