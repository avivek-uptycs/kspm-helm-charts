#!/usr/bin/env bash
# =============================================================================
# Proves the pr-watch tests can FAIL: breaks ci/scripts/pr-watch.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, ~2 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/pr-watch_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/pr-watch.sh; TESTS=ci/scripts/tests/pr-watch_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
brk() {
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

# ---- no duplicates, nothing lost
brk "started commit started again (state not checked)" "no duplicate" \
    'if [ "${SHA[$n]:-}" = "$sha" ]; then' 'if false; then'
brk "commit remembered before it was started (plan marks it)" "never marked" \
    $'  echo "START pr/$n $sha $from $title"\n' $'  echo "START pr/$n $sha $from $title"; SHA[$n]=$sha; KIND[$n]=started\n'
brk "mark does not save" "no duplicate" \
    $'  SHA[$2]=$3; KIND[$2]=started; save_state' $'  SHA[$2]=$3; KIND[$2]=started'
brk "older commit from GitHub's list started instead of the ref's newest" "older commit than refs/pull" \
    $'"# PR #$n: GitHub listed ${sha:0:7}, its ref is already at ${head:0:7} – the newer one is used"; sha=$head' $'"# PR #$n: GitHub listed ${sha:0:7}, its ref is already at ${head:0:7} – the newer one is used"'
brk "newest already started but started again (list behind the ref)" "the newest already started" \
    $'    [ "${SHA[$n]:-}" = "$sha" ] && { echo "# PR #$n @ ${sha:0:7}: ${KIND[$n]} before – nothing to do"; continue; }' '    true'
# ---- which PRs
brk "PRs into other base branches started" "another base branch" \
    'select(.base.ref == "main" and .state == "open")' 'select(.state == "open")'
brk "docs/tests-only PRs started" "only docs" \
    "| grep -Ev '^charts/[^/]+/(tests/|\.helmignore$)|\.md$' || true)" "|| true)"
brk "*.md under charts/ counted as a chart change" "only docs" \
    "(tests/|\.helmignore$)|\.md$'" "(tests/|\.helmignore$)'"
brk "nochart not remembered (looked at every time)" "remembered as nochart" \
    '    SHA[$n]=$sha; KIND[$n]=nochart; continue' '    continue'
brk "fork PR marked as branch" "fork" \
    'if [ "$repo" = "$REPO_SLUG" ]; then from=branch; else from=fork; fi' 'from=branch'
brk "MAX_START ignored" "MAX_START=2" \
    'if [ "$started" -ge "$MAX_START" ]; then' 'if false; then'
brk "MAX_START 0 accepted" "MAX_START=0" \
    '[[ "$MAX_START" =~ ^[1-9][0-9]?$ ]]' '[[ "$MAX_START" =~ ^[0-9]+$ ]]'
brk "compared with main's tip instead of the merge base (main's own changes counted)" "behind main" \
    'files=$(g diff --name-only "$base" "$head" -- charts/' 'files=$(g diff --name-only refs/pr-watch/main "$head" -- charts/'
# ---- closed PRs
brk "closed PRs never forgotten" "no longer open" \
    '[ -n "${OPEN[$n]:-}" ] || {' 'true || {'
# ---- errors: nothing started, state unchanged
brk "an error object / empty answer read as 'no open PRs' (forgets every PR)" "rate-limit object" \
    $'jq -e \'type == "array"\' > /dev/null 2>&1 <<<"$PULLS" \\\n  || die' $'true \\\n  || die'
brk "API failure ignored" "unreachable" \
    '|| die "could not list open PRs from $url' '|| true "could not list open PRs from $url'
brk "one missing PR ref stops every PR" "ref missing" \
    '|| { echo "# WARNING: PR #$n: refs/pull/$n/head could not be fetched' '|| { die "PR #$n: refs/pull/$n/head could not be fetched'
brk "broken state lines kept" "broken lines" \
    'if [[ "$n" =~ ^[1-9][0-9]*$ ]] && [[ "$s" =~ ^[0-9a-f]{40}$ ]] && [[ "$k" =~ ^(started|nochart)$ ]]; then' 'if [ -n "$n" ]; then'
brk "mark accepts a short commit" "mark with missing" \
    '[[ "$3" =~ ^[0-9a-f]{40}$ ]] || die "commit must be 40' '[[ "$3" =~ ^[0-9a-fA-F]+$ ]] || die "commit must be 40'
brk "mark accepts a leading zero" "mark with missing" \
    '[[ "$2" =~ ^[1-9][0-9]*$ ]] || die "PR number must be digits' '[[ "$2" =~ ^[0-9]+$ ]] || die "PR number must be digits'
brk "title tabs/newlines break the START line" "title with tab" \
    '(.title | gsub("[\t\r\n]"; " "))' '.title'

echo
echo "PR watch breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
