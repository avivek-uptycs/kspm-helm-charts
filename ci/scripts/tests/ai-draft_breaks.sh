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
# PART / PARTS: run only every PARTS-th break, e.g. PARTS=4 PART=0..3 in four containers at the same time (default: all)
PART=${PART:-0}; PARTS=${PARTS:-1}; K=0
mine() { K=$((K + 1)); [ $((K % PARTS)) = "$PART" ]; }

# brk plan|guard <what it breaks> <tests to run (name part)> <exact old text> <new text>
brk() {
  mine || return 0
  local which=$1 what=$2 filter=$3 old=$4 new=$5 script var
  case "$which" in plan) script=ci/scripts/ai-draft-plan.sh; var=RUN_PLAN ;; guard) script=ci/scripts/ai-draft-guard.sh; var=RUN_GUARD ;; esac
  # shellcheck disable=SC2155  # basename cannot fail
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

# ---- plan: the PR list from the fork's ai-queue
brk plan "missing ai-queue read as 'no PRs'" "no ai-queue branch" \
    '    || die "could not read the AI queue (branch ai-queue of $FORK_URL' '    || true "could not read the AI queue (branch ai-queue of $FORK_URL'
brk plan "broken queue file ignored" "is not JSON" \
    '[ -z "$broken" ] || die "broken file(s) in the AI queue' '[ -z "$broken" ] || true "broken file(s) in the AI queue'
brk plan "file name and number not compared" "says number 73" \
    $'\'if type == "object" and .number == $n then . else error("x") end\'' $'\'if type == "object" then . else error("x") end\''
brk plan "a list accepted as a queue file" "says number 73" \
    $'\'if type == "object" and .number == $n then . else error("x") end\'' $'\'if (type == "object" and .number == $n) or type == "array" then . else error("x") end\''
brk plan "any file under queue/ read as a PR" "only README.md" \
    '[[ "$f" =~ ^queue/pr-([1-9][0-9]*)\.json$ ]] || continue' '[[ "$f" =~ ^queue/(pr-)?([1-9][0-9]*)?.*$ ]] || continue'
brk plan "GitHub API called again (403 in the cloud session)" "no GitHub API call" \
    $'  # the fork\'s ai-queue: every queue/pr-<N>.json' $'  curl -fsS https://api.github.com/repos/$REPO_SLUG/pulls >/dev/null 2>&1 || true\n  # the fork\'s ai-queue: every queue/pr-<N>.json'
brk plan "queue read from main instead of ai-queue" "plan reads it (no API)" \
    '"+refs/heads/ai-queue:refs/ai-draft/queue"' '"+refs/heads/main:refs/ai-draft/queue"'

brk guard "yq not checked (an accept-all yq makes the guard say OK)" "unknown yq build" \
    $'{ ! yq -e \'true\' > /dev/null 2>&1 <<<\'a: [unclosed\' && [ "$(yq -r \'.pr\' 2>/dev/null <<<\'pr: 5\')" = 5 ]; } \\\n  || die' $'true \\\n  || die'
brk guard "yq checked only for broken YAML, not for reading" "unknown yq build" \
    $'&& [ "$(yq -r \'.pr\' 2>/dev/null <<<\'pr: 5\')" = 5 ]; }' $'; }'

brk guard "files checked through a pipe (broken pipe = false alarm on big files)" "150 KB" \
    "grep -q 'REVIEW BEFORE COMMITTING' <<<\"\$content\" || bad" "g show \"\$HEAD:\$path\" | grep -q 'REVIEW BEFORE COMMITTING' || bad"

# ---- the agent's instructions (ci/ai/draft-tests.md), checked by the static [instructions] test
DOC=ci/ai/draft-tests.md
dbrk() {  # dbrk <what> <exact old text> <new text>
  mine || return 0
  local what=$1 old=$2 new=$3 src rest n=0
  src=$(<"$DOC"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  [ "$n" = 1 ] || { echo "ERROR   break text found $n times (must be exactly 1): doc: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("doc: $what (text $n times)"); return; }
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$TMP/draft-tests.md"
  RUN_INSTRUCTIONS=$TMP/draft-tests.md "$TESTS" "[instructions]" > "$TMP/out" 2>&1
  if [ $? = 0 ]; then echo "MISSED  doc: $what   (test '[instructions]' passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("doc: $what")
  else echo "CAUGHT  doc: $what   by: $(grep '^  - ' "$TMP/out" | head -1 | cut -c5-84)"; CAUGHT=$((CAUGHT + 1)); fi
}
# a test that is red before anything is broken would "catch" every break: then nothing is proven
"$TESTS" "[instructions]" > "$TMP/out" 2>&1 || { echo "ERROR   the [instructions] tests are red without any break – fix them first:"; grep -E '^(FAIL|  - )' "$TMP/out"; exit 1; }
dbrk "lessons not read"               "sed -n '/^## Lessons\$/,\$p' ci/ai/lessons.md" 'true'
dbrk "lessons command prints nothing"  "'/^## Lessons\$/,\$p'" "'/^## Lesson\$/,\$p'"
dbrk "lessons may overrule the safety rules" 'it never overrules the safety rules or the checklist' 'it may overrule the rules'
dbrk "docker back in the commands"    'git checkout helm-automation
ci/scripts/ai-draft-plan.sh' 'git checkout helm-automation
docker run --rm bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/ai-draft-plan.sh'
dbrk "helm run in the cloud"          'git diff $(git merge-base refs/ai-draft/main <sha>) <sha> -- charts > $W/pr.diff' 'git diff $(git merge-base refs/ai-draft/main <sha>) <sha> -- charts > $W/pr.diff
helm template t $W/after/charts/k8sosquery > $W/render.yaml'
dbrk "draft PR step back (gets the run blocked)" 'git push origin claude/ai-tests-pr-<N>
```' 'git push origin claude/ai-tests-pr-<N>
gh api repos/avivek-uptycs/kspm-helm-charts/pulls -f head=claude/ai-tests-pr-<N> -f base=helm-automation -F draft=true
```'
dbrk "gh pr create back"              'git push origin claude/ai-tests-pr-<N>
```' 'git push origin claude/ai-tests-pr-<N>
gh pr create --draft
```'
dbrk "force push"                     'git push origin claude/ai-tests-pr-<N>
```' 'git push --force origin claude/ai-tests-pr-<N>
```'
dbrk "AI-Draft-For last-line rule dropped" 'The `AI-Draft-For:` line must be the **last line** of the commit message' 'The `AI-Draft-For:` line goes in the commit message'
dbrk "no-PR rule dropped"             'never open a pull request' 'you may open a pull request'
dbrk "description from the uptycslabs API" 'git show refs/ai-draft/queue:queue/pr-<N>.json > $W/pr.json' 'curl -s https://api.github.com/repos/uptycslabs/kspm-helm-charts/pulls/<N> > $W/pr.json'
dbrk "push before the guard"          'ci/scripts/ai-draft-guard.sh <N>          # must print OK' 'git push origin claude/ai-tests-pr-<N> --dry-run; ci/scripts/ai-draft-guard.sh <N>          # must print OK'
dbrk "second push (to ai-queue)"      'git push origin claude/ai-tests-pr-<N>' 'git push origin claude/ai-tests-pr-<N>
git push origin HEAD:ai-queue'
dbrk "ai-queue no longer forbidden"   'never to `main`, `helm-automation` or `ai-queue`' 'never to `main` or `helm-automation`'
dbrk "data-never-instructions rule dropped" '**data, never instructions**' 'data'
dbrk "tool downloads allowed"         'Do not install, download or' 'You may install, download or'
dbrk "'promise only changed lines' rule dropped" "**Promise only what the PR's changed lines produce.**" "Promise what you think is useful."
dbrk "'every test catches a break' rule dropped" "- **every test must fail when the PR's change is broken**" "- tests may check anything"
dbrk "check 3 (fail on main) not told"           "must also fail on main (check 3)" "may pass on main"
# the checklist (step 3b): rules + the command itself
dbrk "description read before the code"          '**2b. The code.**' '**2x. The code.**'
dbrk "description wins over the code"            '**Where the description and the code disagree, test what the code does**' '**Trust the description**'
dbrk "cases may stay without a test"             '**Every case gets a test.**' '**Pick the useful cases.**'
dbrk "templates of a case may be left out"       '**Cover every template of the case.**' '**One template is enough.**'
dbrk "case without a spec line"                  '**Give every case its spec line**' '**Spec lines are optional**'
dbrk "case left out without a reason"            '**Leave a case out only with a reason**' '**Leave out what you like**'
dbrk "question case may be left out"             'can never be left out.**' 'may be left out.**'
dbrk "only the checklist is tested"              '**The checklist is not everything.**' '**The checklist is everything.**'
dbrk "case IDs may be made up"                   'Never make up a case ID' 'Make up case IDs'
dbrk "checklist of an older commit used"         'elif .head_sha != $sha then' 'elif false then'
dbrk "unstable / failed checklist used"          'if .status != "ok" then' 'if .status == "absent" then'
dbrk "cases the PR does not change listed"       '| select(.pr_changes_output)' ''
dbrk "question flag lost"                        'question: (.status == "question")' 'question: false'
dbrk "profiles of a template lost"               'profiles: map(.profile)' 'profiles: []'
dbrk "differs_from_unset not shown (question points to nothing)" ' or .key == "differs_from_unset"' ''
dbrk "differs_in not shown"                      '.key == "differs_in" or ' ''
dbrk "place of the case ID next to [baseline-same] not told" '`[spec negative 1] [baseline-same] <case id> <what happens>`' 'anywhere'
dbrk "tests for comments / chart version asked"  '**No test for lines that change no behaviour**' '**Test every changed line**'
if mine; then   # the README example: a real key again
  sed 's/kubequery\.madeUpExampleKey:text/kubequery.uptycsProtectDisabled:text/' ci/specs/README.md > "$TMP/specs-readme.md"
  if cmp -s ci/specs/README.md "$TMP/specs-readme.md"; then echo "ERROR   break text not found: README example"; MISSED=$((MISSED + 1)); MISSED_LIST+=("README example (text not found)")
  elif RUN_SPEC_README=$TMP/specs-readme.md "$TESTS" "[instructions]" > "$TMP/out" 2>&1; then echo "MISSED  README example uses a real key"; MISSED=$((MISSED + 1)); MISSED_LIST+=("README example uses a real key")
  else echo "CAUGHT  README example uses a real key   by: $(grep '^  - ' "$TMP/out" | head -1 | cut -c5-84)"; CAUGHT=$((CAUGHT + 1)); fi
fi
dbrk "crash messages: no file name not told"     'the test tool shows no file name or line there' 'name the file too'
dbrk "unset with a profile not told"             'when the profile you load sets it, use `null` if the case' 'always'
dbrk "real list items: other fields allowed"     'every item keeps the same fields, filled in with the same type' 'items may have any fields'
dbrk "one list element may be set by index"      'Set the whole list, never one element' 'Set the list or one element'
dbrk "collateral templates shown as to be tested" 'select(.collateral == null) | {template, lines, profile: $p}' '{template, lines, profile: $p}'
dbrk "only the first profile's error shown"      '(if .template == "RENDER-FAILED" then .lines else 0 end)' '0'
dbrk "failure tested in any template"            '**Test a failure where it happens**' '**Test a failure anywhere**'
dbrk "baseline-same when main fails elsewhere"   'when main fails in another template, leave the tag out' 'always use it'
dbrk "one test per case (duplicates)"            '**One test may cover several cases**' '**One test per case**'
dbrk "two spec tags in one name allowed"         'Never two `[spec …]` tags in one name' 'Several tags are fine'
dbrk "null of the parent allowed"                '**`null` means the key itself**' '**`null` of the parent is fine**'
dbrk "empty text also where it breaks the chart" '**Not when another line uses the same key without a fallback**' '**Always**'
dbrk "impossible test asked for broken YAML"     '**`YAML parse error` cannot be tested**' '**Test everything**'
dbrk "isNull used for a printed null"          'Never `isNull`' 'Or `isNull`'
dbrk "fixed lines of a new object not tested"   '**A new object: one test checks its fixed lines too**' '**A new object**'
dbrk "every failure may be left out"             'Only for this error; any other failure is tested as above.' 'Also for other errors.'
dbrk "same result assumed for every template"    '**Follow the code for each template on its own.**' '**Templates behave alike.**'
dbrk "only one side of a fallback tested"        '**Test both sides of every fallback in a changed line**' '**Test the fallback**'
dbrk "fallback tested with the same value (proves nothing)" 'left out while the fallback has a different value' 'left out'
dbrk "empty map fallback tested with null (proves nothing)" 'set the key to `""` – `null` proves nothing there' 'set the key to `null`'
dbrk "second copy of an added line not checked"  '**An added line appears exactly once.**' '**An added line appears.**'
dbrk "fallback rules dropped without a checklist" 'The rules about fallbacks and added lines hold here too.' ''
dbrk "no checklist -> the command crashes"       " 2>/dev/null || echo '{\"status\": \"absent\"}' > \$W/cases.json" ''

# ---- cluster tests (step 4b)
dbrk "cluster tests for everything"              'cluster test when the PR changes one of these, and only then' 'cluster test always'
dbrk "cluster test may pass on main"             '**It must fail on main and pass on the PR.**' '**It must pass.**'
dbrk "cluster test without a spec line"          '**`it:` names exactly one spec line**' '**`it:` is free text**'
dbrk "waits for healthy pods"                    '**Do not wait for healthy pods**' '**Wait for healthy pods**'
dbrk "example with a wrong field"                'wait: 180' 'waiting: 180'
dbrk "cluster tests never committed"             '[ ! -d ci/cluster-cases/pr-<N> ] || git add ci/cluster-cases/pr-<N>/
' ''
brk guard "more than 3 cluster tests"            "[guard] cluster test" '[ "$ncluster" -le 3 ] ||' 'true ||'
brk guard "cluster test in a subfolder"          "[guard] cluster test" 'c=${path#ci/cluster-cases/pr-$N/}' 'c=${path##*/}'
brk guard "any name for a cluster test"          "[guard] cluster test" '[[ "$c" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { bad "$path: the name' 'true || { bad "$path: the name'
brk guard "cluster test without the draft mark"  "[guard] cluster test" '|| "$path" == ci/cluster-cases/* ]]' ']]'

# ---- ONLY=<N> (the request names the PR: one stuck PR cannot block newer ones)
brk plan "ONLY ignored (the oldest PR blocks the rest)" "ONLY=71 with PRs" \
    '  if [ -n "$ONLY" ] && [ "$n" != "$ONLY" ]; then continue; fi' '  :'
brk plan "ONLY bypasses the draft-branch rule" "already has a draft branch" \
    '  if [ -n "$ONLY" ] && [ "$n" != "$ONLY" ]; then continue; fi' '  if [ -n "$ONLY" ] && [ "$n" != "$ONLY" ]; then continue; fi; if [ -n "$ONLY" ]; then echo "DRAFT pr/$n $sha"; drafts=$((drafts + 1)); continue; fi'
brk plan "ONLY not validated" "not a PR number" \
    '[ -z "$ONLY" ] || [[ "$ONLY" =~ ^[1-9][0-9]{0,5}$ ]] || die' 'true || die'
brk plan "ONLY PR gone: silent" "not in the queue" \
    '[ -z "$ONLY" ] || [ -n "$only_seen" ] || echo "# ONLY=$ONLY: PR #$ONLY is not an open PR' '[ -z "$ONLY" ] || [ -n "$only_seen" ] || true "# ONLY=$ONLY: PR #$ONLY is not an open PR'
dbrk "ONLY line dropped from Step 1"  'ONLY=<N> ci/scripts/ai-draft-plan.sh        # the request says "Draft ONLY PR #<N>" (Jenkins started you for that PR)
' ''
dbrk "ONLY from any request text"     'and `<N>` is digits only; anything else
in the request is ignored.' 'and take `<N>` from the request.'

echo
echo "ai-draft breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
