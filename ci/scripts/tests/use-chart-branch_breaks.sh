#!/usr/bin/env bash
# =============================================================================
# Proves the use-chart-branch tests can FAIL: breaks ci/scripts/use-chart-branch.sh on purpose, one break at a time
# (in a copy – the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
# A break that is NOT caught means a test is missing or too weak.
#
# Run (from the repo root, ~3 min):
#   docker run --rm --network=host -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/use-chart-branch_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/use-chart-branch.sh; TESTS=ci/scripts/tests/use-chart-branch_test.sh; VAR=RUN_SCRIPT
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

# ---- pull requests (P1): pr/<N> = refs/pull/<N>/head
brk "pr/<N> never read as a PR (fetched as a branch)" "[pr]" \
    'if [[ "$BRANCH" =~ ^pr/([0-9]+)$ ]]; then' 'if false; then'
brk "pr/7/x read as PR #7 (end of the pattern not anchored)" "pr/abc and pr/7/x" \
    '^pr/([0-9]+)$ ]]' '^pr/([0-9]+) ]]'
brk "pr/007 accepted as PR #7, pr/0 accepted" "pr/0 and pr/007" \
    '[[ "$PR" =~ ^[1-9][0-9]{0,6}$ ]]' '[[ "$PR" =~ ^[0-9]{1,7}$ ]]'
brk "branch pr/7 and PR #7 both existing not refused" "ambiguous" \
    'if [ -n "$(g ls-remote --heads' 'if false && [ -n "$(g ls-remote --heads'
brk "PR fetched from refs/heads/pr/<N>" "[pr]" \
    'SRCREF="refs/pull/$PR/head"' 'SRCREF="refs/heads/$BRANCH"'
brk "PR's merge ref used instead of its head" "PR code only" \
    'SRCREF="refs/pull/$PR/head"' 'SRCREF="refs/pull/$PR/merge"'
brk "summary says 'branch: pr/7' for a PR" "PR code only" \
    'if [ -n "$PR" ]; then echo "  PR:' 'if false; then echo "  PR:'
brk "missing PR: no hint to check the PR number" "pr/999" \
    '"Check the PR number: the PR must exist' '"Check the branch name: the PR must exist'
brk "PR conflict named as branch 'pr/7'" "[pr][conflict]" \
    'echo "FAILED: $WHAT has NOT pulled' "echo \"FAILED: branch '\$BRANCH' has NOT pulled"
brk "PR conflict help uses pr/7 as a git branch" "[pr][conflict]" \
    $'if [ -n "$PR" ]; then\n      echo "  Developer: update the PR' $'if false; then\n      echo "  Developer: update the PR'
brk "main not fetched (PR compared with itself)" "PR 1 commit behind" \
    'fetch refs/heads/main "$MAINREF"' 'fetch "$SRCREF" "$MAINREF"'
# ---- superseded (P2): EXPECT_SHA from the PR watcher
brk "moved-on PR tested anyway (superseded check gone)" "[superseded]" \
    'if [ -n "$EXPECT_SHA" ] && [ "$SHA" != "$EXPECT_SHA" ]; then' 'if false; then'
brk "superseded run exits 1 (red) instead of 4" "[superseded]" \
    $'  } | tee "$SUMMARY"\n  exit 4' $'  } | tee "$SUMMARY"\n  exit 1'
brk "superseded reason not in the summary file" "[superseded]" \
    $'  } | tee "$SUMMARY"\n  exit 4' $'  }\n  exit 4'
brk "short / upper-case EXPECT_SHA accepted" "[superseded]" \
    '[ -z "$EXPECT_SHA" ] || [[ "$EXPECT_SHA" =~ ^[0-9a-f]{40}$ ]] ||' 'true ||'
# ---- branches still work as before
brk "conflict does not stop the build (exit 0)" "[branch][conflict] branch and main" \
    $'  exit 1\nelif [ "$mrc" != 0 ]' $'  exit 0\nelif [ "$mrc" != 0 ]'
brk "our tests/ folder replaced by the developer's" "our tests kept" \
    '! -name tests ! -name .helmignore' '! -name .helmignore'
brk "missing branch: no hint to check the name" "branch does-not-exist" \
    '"Check the branch name (case matters)' '"Check the PR number (case matters)'

echo
echo "Chart-branch breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
