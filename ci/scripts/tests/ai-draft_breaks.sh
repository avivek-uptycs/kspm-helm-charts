#!/usr/bin/env bash
# =============================================================================
# Proves the ai-draft tests can FAIL: breaks ci/scripts/ai-draft-plan.sh or ci/scripts/ai-draft-guard.sh on purpose, one
# break at a time (in a copy – the real scripts are never touched), and runs the tests that must notice it.
# Every break must be CAUGHT.
#
# Run (from the repo root, ~5 min; needs yq -> tool image):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/ai-draft_breaks.sh
# =============================================================================
set -uo pipefail
TESTS=ci/scripts/tests/ai-draft_test.sh
[ -f "$TESTS" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk plan|guard <what it breaks> <tests to run (name part)> <exact old text> <new text>
brk() {
  local which=$1 what=$2 filter=$3 old=$4 new=$5 script var
  case "$which" in plan) script=ci/scripts/ai-draft-plan.sh; var=RUN_PLAN ;; guard) script=ci/scripts/ai-draft-guard.sh; var=RUN_GUARD ;; esac
  local copy="$TMP/$(basename "$script")" src rest n=0; src=$(<"$script"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"; chmod +x "$copy"
  env "$var=$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] || { echo "CAUGHT  $what   by: tests did not finish within 300 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---------------------------------------------------------------- plan
brk plan "QA's spec on helm-automation ignored (draft over QA's work)" "QA already wrote" \
    'if g cat-file -e "$BASE:ci/specs/pr-$n.yaml" 2>/dev/null ||' 'if false ||'
brk plan "QA's ci/generated/pr-N ignored" "QA already has ci/generated" \
    '|| [ -n "$(g ls-tree --name-only "$BASE" "ci/generated/pr-$n/" 2>/dev/null)" ]; then' '; then'
brk plan "redraft on every new PR commit (draft branch ignored)" "one draft per PR" \
    'if [ -n "${DRAFTED[$n]:-}" ]; then' 'if false; then'
brk plan "any draft branch blocks every PR" "another PR's draft branch" \
    '[[ "$ref" =~ ^refs/heads/claude/ai-tests-pr-([1-9][0-9]*)$ ]] && DRAFTED[${BASH_REMATCH[1]}]=1' '[[ "$ref" =~ ^refs/heads/claude/ai-tests-pr-([1-9][0-9]*)$ ]] && DRAFTED[$n]=1; DRAFTED[70]=1'
brk plan "fork branch list error read as 'no drafts'" "branch list cannot be read" \
    "FORK_HEADS=\$(g ls-remote --heads -- \"\$FORK_URL\" 'claude/ai-tests-pr-*' 2>&1) \\" "FORK_HEADS=\$(g ls-remote --heads -- \"\$FORK_URL\" 'claude/ai-tests-pr-*' 2>&1 || true) \\"
brk plan "PRs without chart changes drafted" "only charts/<c>/tests/" \
    'if [ -z "$changed" ]; then echo' 'if false; then echo'
brk plan "tests-only PRs counted as chart changes" "only charts/<c>/tests/" \
    "-- charts ':(exclude)charts/*/tests/*' ':(exclude)charts/*/.helmignore' ':(exclude)*.md'" "-- charts ':(exclude)charts/*/.helmignore' ':(exclude)*.md'"
brk plan "README/NOTES.md counted as chart changes" "only charts/<c>/tests/" \
    "':(exclude)charts/*/.helmignore' ':(exclude)*.md'" "':(exclude)charts/*/.helmignore'"
brk plan "MAX_DRAFTS ignored" "MAX_DRAFTS=1" \
    'if [ "$drafts" -ge "$MAX_DRAFTS" ]; then waiting' 'if false; then waiting'
brk plan "limit checked before the chart check (non-chart PR takes the slot)" "MAX_DRAFTS=1" \
    'if [ -z "$changed" ]; then echo "# PR #$n @ ${sha:0:7}: changes no chart file – no draft"; continue; fi' 'if [ -z "$changed" ]; then echo "# PR #$n @ ${sha:0:7}: changes no chart file – no draft"; drafts=$((drafts + 1)); continue; fi'
brk plan "PRs not in number order (newest first)" "lowest PR number" \
    '| sort_by(.number) | .[]' '| sort_by(.number) | reverse | .[]'
brk plan "PRs into other branches drafted" "another branch" \
    'select(.base.ref == "main" and .state == "open")' 'select(.state == "open")'
brk plan "closed PRs drafted" "not open" \
    'select(.base.ref == "main" and .state == "open")' 'select(.base.ref == "main")'
brk plan "GitHub error object read as 'no PRs'" "error object" \
    "jq -e 'type == \"array\"' > /dev/null 2>&1 <<<\"\$PULLS\" || die" "true || die"
brk plan "listed (older) sha drafted instead of the PR's newest" "newer commit" \
    '[ "$head" = "$sha" ] || {' 'true || {'
brk plan "one missing PR ref stops the whole run (other PRs never drafted)" "ref missing" \
    'echo "# WARNING: PR #$n: refs/pull/$n/head could not be fetched – tried again next run"; continue' 'echo "# WARNING: PR #$n: refs/pull/$n/head could not be fetched – tried again next run"; exit 2'
brk plan "strange numbers / commits accepted" "strange PR number" \
    'if ! [[ "$n" =~ ^[1-9][0-9]*$ ]] || ! [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then' 'if false; then'
brk plan "tabs / newlines kept in the title" "title with tabs" \
    '((.title // "") | gsub("[\t\r\n]"; " "))' '(.title // "")'
brk plan "MAX_DRAFTS not validated" "usage errors" \
    '[[ "$MAX_DRAFTS" =~ ^[1-9]$ ]] || die' 'true || die'
# (not a break: a URL starting with '-' is also stopped by the '--' before it in every git call – defence in depth)
brk plan "arguments accepted" "usage errors" \
    '[ $# -eq 0 ] || die "usage' 'true || die "usage'
# ---------------------------------------------------------------- guard
brk guard "branch name not checked" "wrong branch name" \
    '[ "$branch" = "claude/ai-tests-pr-$N" ] || bad' 'true || bad'
brk guard "several commits accepted" "two commits" \
    '[ "$(g rev-list --count "$BASE..$HEAD")" = 1 ] || bad' 'true || bad'
brk guard "draft not on helm-automation accepted" "built on main" \
    '[ "$(g rev-parse -q --verify "$HEAD^" 2>/dev/null)" = "$BASE" ] || bad' 'true || bad'
brk guard "trailer for another PR accepted" "trailer missing" \
    'if [[ "$trailer" =~ ^pr/$N\ ([0-9a-f]{40})$ ]]; then' 'if [[ "$trailer" =~ ^pr/[0-9]+\ ([0-9a-f]{40})$ ]]; then'
brk guard "modified / deleted files accepted" "existing file changed" \
    '[ "$st" = A ] || { bad' 'true || { bad'
brk guard "deletions accepted" "existing file deleted" \
    '[ "$st" = A ] || { bad' '[ "$st" = A ] || [ "$st" = D ] || { bad'
brk guard "any path accepted" "any other file" \
    '*) bad "$path: not allowed' '*) true "$path: not allowed'
# (not a break: another PR's paths widened here are still rejected by the chart-name check – defence in depth)
brk guard "unknown chart accepted" "chart that does not exist" \
    'if [[ "$c" =~ ^[a-z0-9][a-z0-9-]*$ ]] && g cat-file -e "$BASE:charts/$c/Chart.yaml" 2>/dev/null; then' 'if true; then'
brk guard "executable / symlink accepted" "executable file" \
    '[ "$mode" = 100644 ] || bad' 'true || bad'
brk guard "size not checked" "over 200 KB" \
    '[ "$size" -le 204800 ] || bad' 'true || bad'
brk guard "YAML not checked" "invalid YAML" \
    "yq -e 'true' > /dev/null 2>&1 <<<\"\$content\" || bad" "true || bad"
brk guard "test file without the draft marker accepted" "without 'REVIEW BEFORE" \
    "grep -q 'REVIEW BEFORE COMMITTING' <<<\"\$content\" || bad" "true || bad"
brk guard "'# REVIEWED' accepted (could reach the suite unreviewed)" "claiming '# REVIEWED'" \
    "grep -qE '^[[:space:]]*#[[:space:]]*REVIEWED' <<<\"\$content\" && bad" "grep -qE '^#REVIEWED' <<<\"\$content\" && bad"
brk guard "spec without marker accepted" "FIRST line" \
    '[[ "$first" == "# AI DRAFT – REVIEW BEFORE COMMITTING"* ]] || bad' 'true || bad'
brk guard "spec not required" "spec or ai-draft.yaml missing" \
    '[ -n "$seen_spec" ] || bad' 'true || bad'
brk guard "ai-draft.yaml not required" "spec or ai-draft.yaml missing" \
    '[ -n "$seen_meta" ] || bad' 'true || bad'
brk guard "ai-draft.yaml pr not checked" "ai-draft.yaml for another PR" \
    '[ "$mp" = "$N" ] || bad' 'true || bad'
brk guard "ai-draft.yaml pr_head not checked" "ai-draft.yaml for another PR" \
    '[ "$mh" = "$PRHEAD" ] || bad' 'true || bad'
brk guard "rejection exits 0 (draft pushed anyway)" "any other file" \
    'printf '"'"'  - %s\n'"'"' "${R[@]}"; exit 1' 'printf '"'"'  - %s\n'"'"' "${R[@]}"; exit 0'
brk guard "leading zero accepted" "usage" \
    '[ $# -eq 1 ] && [[ "$1" =~ ^[1-9][0-9]*$ ]] || die' '[ $# -eq 1 ] && [[ "$1" =~ ^[0-9]+$ ]] || die'

brk guard "files checked through a pipe (broken pipe = false alarm on big files)" "150 KB" \
    "grep -q 'REVIEW BEFORE COMMITTING' <<<\"\$content\" || bad" "g show \"\$HEAD:\$path\" | grep -q 'REVIEW BEFORE COMMITTING' || bad"

echo
echo "ai-draft breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
