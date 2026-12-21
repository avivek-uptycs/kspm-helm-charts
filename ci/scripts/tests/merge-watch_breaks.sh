#!/usr/bin/env bash
# =============================================================================
# Proves the merge-watch tests can FAIL: breaks ci/scripts/merge-watch.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/merge-watch_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/merge-watch.sh; TESTS=ci/scripts/tests/merge-watch_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/lib"; cp ci/scripts/lib/github-list.sh "$TMP/lib/"   # the broken copy sources lib/ next to itself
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

# ---- no duplicates, nothing lost

# ---- first run
brk "first run starts every old merge (no baseline)" "merges the catalog lists" \
    'if [ "$FIRST_RUN" = yes ]; then' 'if false; then'
brk "first run writes no state (every run is a first run)" "first run with no merged PRs" \
    $'save_state\necho "# $started run(s) to start"' $'echo "# $started run(s) to start"'
brk "state written before a failed first run (baseline skipped)" "first run with an API error" \
    'mkdir -p "$(dirname "$STATE")"' 'mkdir -p "$(dirname "$STATE")"; touch "$STATE"'
# ---- no duplicates, nothing lost
brk "handled merge started again (state not checked)" "no duplicate" \
    'if [ -n "${SHA[$n]:-}" ]; then echo' 'if false; then echo'
brk "merge remembered before it was started (plan marks it)" "nothing lost" \
    $'    echo "MERGED pr/$n $sha $title"\n' $'    echo "MERGED pr/$n $sha $title"; SHA[$n]=$sha; KIND[$n]=started\n'
brk "mark does not save" "no duplicate" \
    $'  SHA[$2]=$3; KIND[$2]=started; save_state' $'  SHA[$2]=$3; KIND[$2]=started'
brk "mark loses the other PRs" "mark keeps the other" \
    $'  load_state > /dev/null\n  SHA[$2]=$3' $'  SHA[$2]=$3'
# ---- which PRs
brk "closed-not-merged PRs started" "closed but not merged" \
    'select(.base.ref == "main" and (.merged_at // "") != "")' 'select(.base.ref == "main")'
brk "PRs merged into other branches started" "another branch than main" \
    'select(.base.ref == "main" and (.merged_at // "") != "")' 'select((.merged_at // "") != "")'
brk "merge commit not on main started anyway" "not on main yet" \
    'if ! g merge-base --is-ancestor "$sha" refs/merge-watch/main 2>/dev/null; then' 'if false; then'
brk "PR without merge commit started" "merge_commit_sha null" \
    '[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "# WARNING: PR #$n is merged' 'true || { echo "# WARNING: PR #$n is merged'
brk "newest merge first (catalog grows out of order)" "oldest merge first" \
    '| sort_by(.merged_at) |' '| sort_by(.merged_at) | reverse |'
brk "MAX_START ignored" "MAX_START" \
    'if [ "$started" -ge "$MAX_START" ]; then' 'if false; then'
brk "MAX_START 0 accepted" "usage errors" \
    '[[ "$MAX_START" =~ ^[1-9][0-9]?$ ]]' '[[ "$MAX_START" =~ ^[0-9]+$ ]]'
brk "title tabs/newlines break the MERGED line" "title with tab" \
    '(.title // "" | gsub("[\t\r\n]"; " "))' '(.title // "")'
# ---- errors: nothing started, state unchanged
brk "an error object read as 'nothing merged'" "rate limit" \
    $'jq -e \'type == "array"\' > /dev/null 2>&1 <<<"$PULLS" \\\n  || die' $'true \\\n  || die'
brk "main fetch failure ignored" "cannot be fetched" \
    '|| die "could not fetch main from $REPO_URL' '|| true "could not fetch main from $REPO_URL'
brk "broken state lines kept" "broken state line" \
    'if [[ "$n" =~ ^[1-9][0-9]*$ ]] && [[ "$s" =~ ^[0-9a-f]{40}$ ]] && [[ "$k" =~ ^(started|baseline)$ ]]; then' 'if [ -n "$n" ]; then'
brk "mark accepts an upper-case / short sha" "usage errors" \
    '[[ "$3" =~ ^[0-9a-f]{40}$ ]] || die "merge commit must be 40' '[[ "$3" =~ ^[0-9a-fA-F]+$ ]] || die "merge commit must be 40'
brk "mark accepts a leading zero" "usage errors" \
    '[[ "$2" =~ ^[1-9][0-9]*$ ]] || die "PR number must be digits' '[[ "$2" =~ ^[0-9]+$ ]] || die "PR number must be digits'
brk "REPO_URL starting with - accepted" "usage errors" \
    $'case "$REPO_URL" in -*) die' $'case "$REPO_URL" in -NEVER) die'
# ---- H2: no state file -> memory rebuilt from the catalog
brk "[H2] no state: every merged PR baseline again (the old silent loss)" "PR 70 merged meanwhile" \
    'if grep -qxF -- "$n" <<<"$IN_CAT"; then SHA[$n]=$sha' 'if true; then SHA[$n]=$sha'
brk "[H2] no state: catalog ignored the other way (nothing baseline, every merge restarted)" "merges the catalog lists" \
    'if grep -qxF -- "$n" <<<"$IN_CAT"; then SHA[$n]=$sha' 'if false; then SHA[$n]=$sha'
brk "[H2] not_features not read (docs-only PRs restarted)" "not_features count as handled" \
    " && yq -r '(.not_features // [])[].pr' \"\$CATALOG\"; }" "; }"
brk "[H2] missing catalog not refused by its own check" "no state and no catalog" \
    '[ -f "$CATALOG" ] || die "no state file and no catalog' 'true || die "no state file and no catalog'
brk "[H2] unreadable catalog ignored" "broken catalog YAML" \
    '    || die "no state file and the catalog $CATALOG cannot be read' '    || true "no state file and the catalog $CATALOG cannot be read'
brk "[H2] catalog with no PR accepted (every merge started)" "lists no PR" \
    '[ -n "$IN_CAT" ] || die' 'true || die'
brk "[H2] non-number catalog entry accepted" "not a number" \
    '[ -z "$bad" ] || die' 'true || die'
brk "[H2] rebuild is silent (no WARNING line)" "PR 70 merged meanwhile" \
    'echo "# WARNING: no state file – memory rebuilt' 'echo "# no state file – memory rebuilt'
brk "[H2] catalog read even when the state file exists (a broken catalog stops normal runs)" "state file present" \
    $'if [ "$FIRST_RUN" = yes ]; then\n  [ -f "$CATALOG" ]' $'if true; then\n  [ -f "$CATALOG" ]'
brk "[H2] 'no bad entry' grep exit kills the script under set -e" "first run with no merged PRs" \
    "{ grep -vE '^[1-9][0-9]*\$' <<<\"\$IN_CAT\" || true; }" "grep -vE '^[1-9][0-9]*\$' <<<\"\$IN_CAT\""

# ---- reading GitHub through lib/github-list.sh (token on stdin, plain reasons)
brk "closed PRs read with plain curl again (no token, no plain reason)" "[github]" \
    'gh_list "$url" "closed PRs"     # sets PULLS; exits 2 with a plain reason (limit used up / network / ...)' 'PULLS=$(curl -fsS --max-time 30 -H '"'"'Accept: application/vnd.github+json'"'"' "$url" 2>&1) || die "could not list closed PRs from $url"'

echo
echo "merge watch breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
