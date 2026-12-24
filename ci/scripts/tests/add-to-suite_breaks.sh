#!/usr/bin/env bash
# =============================================================================
# Proves the add-to-suite tests can FAIL: breaks ci/scripts/add-to-suite.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, ~6 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/add-to-suite_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/add-to-suite.sh; TESTS=ci/scripts/tests/add-to-suite_test.sh; VAR=RUN_SCRIPT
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

# ---- no duplicates, nothing lost

# ---- prepare: which merge, which PR
brk "a commit that is not on main accepted as the merge" "usage errors" \
    'g merge-base --is-ancestor "$MERGE" "$MAIN_REF" || die' 'true || die'
brk "another PR's merge commit accepted" "usage errors" \
    'is_merge "$subj" \' '[[ -n "$subj" ]] \'
brk "squash merge '(#N)' not recognised" "squash merge" \
    '|| "$1" =~ \(#$N\)$ ]]; }' ']]; }'
# ---- prepare: merge
brk "conflict not aborted (half-merged worktree left)" "merge conflict" \
    '    gw merge --abort > /dev/null 2>&1' '    true'
brk "catalog checked against main's newest commit instead of the merged one" "later merge" \
    'MAIN_IN=$(g merge-base "$MERGED" "$MAIN_REF")' 'MAIN_IN=$(g rev-parse "$MAIN_REF")'
brk "main's test file changes not reported" "main changed files under charts/*/tests" \
    "t=\$(grep -E '^charts/[^/]+/tests/' <<<\"\$brought\"" "t=\$(grep -E '^NEVER/' <<<\"\$brought\""
brk "main's CI file changes not reported" "main changed files outside charts" \
    "o=\$(grep -Ev '^(charts/|\\.github/|README\\.md\$|LICENSE\$)' <<<\"\$brought\" | grep . |" "o=\$(grep -Ev '.' <<<\"\$brought\" | grep . |"
brk "helm-automation chart drift not reported" "differ from main" \
    'd=$(g diff --name-only "$MAIN_IN" "$MERGED" -- charts | chart_files' 'd=$(true | chart_files'
# ---- prepare: snapshots
brk "snapshot update failure ignored" "snapshot update fails" \
    'qa "snapshots could not be updated' 'true "snapshots could not be updated'
brk "changed snapshot profiles not listed (wrong pathspec)" "main changed the output" \
    "status --porcelain -- 'charts/*/tests/snapshots/*'" "status --porcelain -- 'charts/*/tests/snapshots'"
# ---- prepare: tests
brk "draft (REVIEW BEFORE COMMITTING) counted as reviewed" "REVIEW BEFORE COMMITTING" \
    "if grep -q 'REVIEW BEFORE COMMITTING' \"\$f\" || ! grep -qE '^# REVIEWED ' \"\$f\"; then" "if ! grep -qE '^# REVIEWED ' \"\$f\"; then"
brk "file without a REVIEWED line counted as reviewed" "without a '# REVIEWED' line" \
    "if grep -q 'REVIEW BEFORE COMMITTING' \"\$f\" || ! grep -qE '^# REVIEWED ' \"\$f\"; then" "if grep -q 'REVIEW BEFORE COMMITTING' \"\$f\"; then"
brk "existing test file overwritten" "destination test file exists" \
    '      if [ -e "$WORK/$dest" ]; then qa' '      if false; then qa'
brk "test file copied instead of moved (also left in ci/generated)" "existing feature + reviewed" \
    '      gw mv "$GEN/$b" "$dest" || die' '      cp "$WORK/$GEN/$b" "$WORK/$dest" || die'
brk "unknown chart file name moved" "unknown files" \
    'if [[ "$b" != *_test.yaml ]] || ! [[ "$chart" =~ $CHARTS_RE ]]; then' 'if [[ "$b" != *_test.yaml ]]; then'
brk "catalog match not taken from the test names" "first test's name" \
    'else match=$(names_of "$f" | head -1); fi' 'else match="[gen pr-$N]"; fi'
brk "manifest test count wrong" "manifest.yaml says" \
    '      nt=$(names_of "$f" | grep -c .)' '      nt=1'
# ---- prepare: catalog
brk "PR added twice to prs" "not added twice" \
    '        for (i = 1; i <= n; i++) if (a[i] == pr) have = 1' '        have = 0'
brk "tests: [] not turned into a list" "tests: []" \
    '      inblk && /^    tests:[[:space:]]*\[\][[:space:]]*$/ { if (tl != "") { print "    tests:"; emit_tests(); next } }' '      inblk && /^NEVER/ { }'
brk "new feature written into an existing one (no draft)" "new feature" \
    '      if feature_exists "$fid"; then' '      if true; then'
brk "docs-only PR not put in not_features" "README-only" \
    '    if [ -z "$pr_charts" ]; then' '    if false; then'
brk "spec without tests not reported" "spec but no generated tests" \
    'qa "no reviewed tests for PR #$N' 'true "no reviewed tests for PR #$N'
brk "PR already in the catalog not recognised" "catalogued by hand" \
    '  ALREADY=no; in_catalog && ALREADY=yes' '  ALREADY=no'
# ---- check: no weakening
brk "renames of suite tests allowed" "renames an existing suite test" \
    '        if [[ "$a" =~ $GENRE ]] && [[ "$b" =~ ^charts/${BASH_REMATCH[1]}/tests/pr${N}_[a-z0-9-]+_test\.yaml$ ]]; then :' '        if true; then :'
brk "moved-and-changed test allowed" "moved test file changed" \
    $'      R*) weak "moved with changes:' $'      R*) true "moved with changes:'
brk "any added file allowed" "outside its allowed paths" \
    '      A)  [ "$a" = "ci/generated/pr-$N/manifest.yaml" ]' '      A)  true'
brk "any changed file allowed" "changes an existing test file" \
    '      M)  [ "$a" = "$CATALOG_REL" ]' '      M)  true'
brk "any deleted file allowed" "deletes a test file" \
    '      D)  [[ "$a" =~ ^charts/[^/]+/tests/snapshots/[^/]+\.yaml$ ]] || weak "deleted $a" ;;' '      D)  true ;;'
brk "catalog: removed PRs allowed" "loses a PR" \
    '(($f.prs // []) - ($g.prs // []) | select(length > 0) |' '(($f.prs // []) - ($g.prs // []) | select(false) |'
brk "catalog: changed tests entries allowed" "changes an existing tests entry" \
    '(($f.tests // []) - ($g.tests // []) | select(length > 0) |' '(($f.tests // []) - ($g.tests // []) | select(false) |'
brk "catalog: other fields changed allowed" "changes another field" \
    '| select(.key != "prs" and .key != "tests") | select($g[.key] != .value) |' '| select(false) |'
brk "catalog: other PRs added allowed" "adds another PR" \
    'select(length > 0 and . != [$PRN|tonumber])' 'select(false)'
brk "catalog: not_features changes allowed" "not_features entry" \
    '+ [ ($o.not_features // []) - ($n.not_features // []) | select(length > 0) |' '+ [ ($o.not_features // []) - ($n.not_features // []) | select(false) |'
brk "lost test names not reported" "deletes a test file" \
    '  [ -z "$missing" ] || weak "test names lost:' '  true || weak "test names lost:'
brk "stages run on a blocked branch" "changes an existing test file" \
    $'    if [ -s "$OUT/weak.txt" ]; then echo "$st: NOT RUN (blocked)" >> "$OUT/checks.txt"; continue; fi\n' ''
brk "check that changes the worktree not noticed" "leaves a file" \
    '    || weak "the checks changed the branch or left files behind' '    || true "the checks changed the branch or left files behind'
brk "coverage gate off on the bot branch" "all green, no QA reason" \
    'MAIN_REF="$MAIN_IN" COVERAGE_GATE=1 MUTATION=off' 'MAIN_REF="$MAIN_IN" COVERAGE_GATE=0 MUTATION=off'
brk "QA reasons ignored (bot merges unreviewed work)" "green but a QA reason" \
    'elif [ "$failed" = 1 ] || [ -s "$OUT/qa-reasons.txt" ]; then DECISION=needs-qa' 'elif [ "$failed" = 1 ]; then DECISION=needs-qa'
brk "failed stages ignored" "a stage fails" \
    'elif [ "$failed" = 1 ] || [ -s "$OUT/qa-reasons.txt" ]; then DECISION=needs-qa' 'elif [ -s "$OUT/qa-reasons.txt" ]; then DECISION=needs-qa'
brk "check runs on a branch that moved after prepare" "branch changed after prepare" \
    '  [ "$(gw rev-parse HEAD)" = "$BOT_COMMIT" ] || die "the branch moved since prepare' '  true || die "the branch moved since prepare'
brk "schema cache not shared (downloads again for every worktree)" "all green, no QA reason" \
    ' SCHEMA_CACHE="$ROOT/.cache/kubeconform" \' ' \'
# ---- publish
brk "any BASE_BRANCH accepted (bot could write to main / other branches of the fork)" "refuses any BASE_BRANCH" \
    '[ "$BASE_BRANCH" = helm-automation ] || [[ "$BASE_BRANCH" =~ ^e2e-[A-Za-z0-9._-]+$ ]] \' '[[ "$BASE_BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] \'
brk "e2e- without a name accepted" "refuses any BASE_BRANCH" \
    '[[ "$BASE_BRANCH" =~ ^e2e-[A-Za-z0-9._-]+$ ]] \' '[[ "$BASE_BRANCH" =~ ^e2e-[A-Za-z0-9._-]*$ ]] \'
brk "fast-forward always to helm-automation (ignores BASE_BRANCH)" "e2e base branch" \
    'if out=$(gp push "$FORK_URL" "$BOT_COMMIT:refs/heads/$BASE_BRANCH" 2>&1); then' 'if out=$(gp push "$FORK_URL" "$BOT_COMMIT:refs/heads/helm-automation" 2>&1); then'

brk "uptycslabs slug accepted" "refuses uptycslabs" \
    '[ "${owner,,}" != uptycslabs ] || die' 'true || die'
brk "uptycslabs URL accepted" "refuses uptycslabs" \
    'case "${FORK_URL,,}" in *uptycslabs*) die' 'case "${FORK_URL,,}" in *NEVER*) die'
brk "ssh / other URLs accepted" "refuses uptycslabs" \
    'case "$FORK_URL" in https://*|file://*) ;; *) die' 'case "$FORK_URL" in *) ;; NEVER) die'
brk "blocked branch published" "publish blocked" \
    '  automerge|needs-qa) ;;' '  automerge|needs-qa|blocked) ;;'
brk "unchecked branch published" "before check" \
    '  prepared) die "run check before publish" ;;' '  prepared) ;;'
brk "a commit other than the checked one published" "moved after check" \
    '[ "$tip" = "$BOT_COMMIT" ] || die' 'true || die'
brk "needs-qa PR not marked [needs QA]" "needs-qa -> branch" \
    '[ "$DECISION" = needs-qa ] && title="[needs QA] $title"' 'true'
brk "dry run pushes for real" "DRY_RUN=1" \
    'if [ "${DRY_RUN:-0}" = 1 ]; then' 'if false; then'
brk "missing token not stopped" "without GH_TOKEN" \
    '[ -n "${GH_TOKEN:-}" ] || die' 'true || die'
brk "token passed in curl's argv" "token never in argv" \
    $'           -H @<(printf \'Authorization: Bearer %s\\nAccept: application/vnd.github+json\\n\' "$GH_TOKEN") \\' $'           -H "Authorization: Bearer $GH_TOKEN" \\'
brk "token not sent at all" "token never in argv" \
    $'           -H @<(printf \'Authorization: Bearer %s\\nAccept: application/vnd.github+json\\n\' "$GH_TOKEN") \\' $'           -H @<(printf \'Accept: application/vnd.github+json\\n\') \\'
brk "existing PR not reused (duplicate PRs)" "open PR already" \
    'if [ -n "$num" ]; then' 'if false; then'
brk "automerge on a moved helm-automation" "moved meanwhile" \
    '  if [ "$remote" != "$BASE" ]; then' '  if false; then'
# both layers removed at once (moved-check + no force): the moved branch would be overwritten
OLD=$(cat <<'X'
  if [ "$remote" != "$BASE" ]; then
    echo "NOT MERGED: $BASE_BRANCH is at ${remote:0:7}, the branch was built and checked on ${BASE:0:7} – rerun Helm-add-to-suite for PR #$N"
    echo not-merged > "$OUT/published"; exit 0
  fi
  # fast-forward only (no --force): exactly the commit that was checked lands on helm-automation
  if out=$(gp push "$FORK_URL" "$BOT_COMMIT:refs/heads/$BASE_BRANCH" 2>&1); then
X
)
NEW=$(cat <<'X'
  if out=$(gp push --force "$FORK_URL" "$BOT_COMMIT:refs/heads/$BASE_BRANCH" 2>&1); then
X
)
brk "helm-automation force-pushed over a moved branch (moved-check and fast-forward-only both removed)" "moved meanwhile" "$OLD" "$NEW"
brk "needs-qa branch merged into helm-automation" "needs-qa -> branch" \
    'if [ "$DECISION" = automerge ]; then
  remote=' 'if true; then
  remote='
brk "automerge does not merge" "publish automerge" \
    '  if out=$(gp push "$FORK_URL" "$BOT_COMMIT:refs/heads/$BASE_BRANCH" 2>&1); then' '  if out=$(true); then'
brk "rerun cannot update the bot branch (no force on auto-tests/)" "after a rerun" \
    'if ! out=$(gp push --force-with-lease="refs/heads/$BRANCH:$old" "$FORK_URL"' 'if ! out=$(gp push "$FORK_URL"'
brk "catalog match by 'names_of | grep -qF' again (broken pipe under pipefail -> first test's full name)" "3002" \
    'if names_of "$f" | grep -F "[gen pr-$N]" >/dev/null; then' 'if names_of "$f" | grep -qF "[gen pr-$N]"; then'
brk "API failure ignored (merge without a PR)" "refuses the PR" \
    '  resp=$(api POST "/pulls" "$body") || { echo "ERROR: could not open the fork PR' '  resp=$(api POST "/pulls" "$body") || { true "ERROR: could not open the fork PR'

# ---- never twice (by hand and by the watcher)
brk "[twice] already-added check removed" "[twice] added by hand" \
    'if [ -n "$mf" ] && [ "$(yq' 'if false && [ "$(yq'
brk "[twice] new tests of an added PR skipped as already added" "[twice] PR was added" \
    '"ci/generated/pr-$N/")" != *_test.yaml* ]]; then' '"ci/generated/pr-$N/")" != NEVER ]]; then'
brk "[twice] same test under another name added again" "[twice] the same tests" \
    '      if [ -n "$dup" ]; then' '      if false; then'
brk "[twice] one duplicate among several not noticed" "[twice] only one" \
    '      if [ -n "$dup" ]; then' '      if [ "$(grep -c . <<<"$dup")" -gt 1 ]; then'
brk "[twice] waiting review pushed again" "[twice] fork PR already waits" \
    'if [ "$DECISION" = needs-qa ] && [ -n "$num" ] &&' 'if false &&'
brk "[twice] closed fork PR never opened again" "[twice] same content but" \
    'if [ "$DECISION" = needs-qa ] && [ -n "$num" ] &&' 'if [ "$DECISION" = needs-qa ] &&'
brk "[twice] QA's work on the bot branch overwritten" "[twice] QA pushed a fix" \
    'if [ "$(g log -1 --format=%ce "$old")" != "$BOT_EMAIL" ]; then' 'if false; then'
brk "[twice] push at the same moment overwritten" "[twice] somebody pushes" \
    'gp push --force-with-lease="refs/heads/$BRANCH:$old" "$FORK_URL"' 'gp push --force "$FORK_URL"'
# ---- find
brk "[find] PR 7 matches PR 70" "[find] merge commit" \
    '"Merge pull request #$N "* ||' '"Merge pull request #$N"* ||'
brk "[find] squash merge not found" "[find] merge commit" \
    '|| "$1" =~ \(#$N\)$ ]]; }' ']]; }'
brk "[find] not merged = success" "[find][neg]" \
    'nothing to add" >&2; exit 3' 'nothing to add" >&2; exit 0'
# ---- message
brk "[message] sent for an already added PR" "[twice] added by hand" \
    '    nothing:*) echo "no message: PR #$N was already added"; exit 0 ;;' ''
brk "[message] same review announced again" "[twice] fork PR already waits" \
    '    *:yes:waiting-already) echo "no message: PR #$N still waits for the same review"; exit 0 ;;' ''
brk "[message] practice run reported like a real one" "[message] practice" \
    '    automerge:no:*) text=' '    automerge:NEVER:*) text='
brk "[message] failed publish reported as added" "[message][neg]" \
    '    automerge:yes:merged) text=' '    automerge:yes:*) text='
brk "[message] not-merged reported as added" "[message] helm-automation moved" \
    '    automerge:yes:merged) text=' '    automerge:yes:*merged) text='
brk "[message] number of tests lost" "[message] saved" \
    'n_added=$((n_added + nt))' 'n_added=0'
brk "[message] @channel possible" "[message] text from files" \
    "s/</\\&lt;/g; " ""
brk "[message] reasons not cut" "[message] text from files" \
    '    head -5 <<<"$r"' '    head -50 <<<"$r"'
brk "[message] link of the review PR missing" "[message] needs QA" \
    'Next: QA reviews and merges the PR in our fork${url:+: $url}"' 'Next: QA reviews and merges the PR in our fork"'
brk "[message] sent for a PR that is not merged" "[message][neg]" \
    '[ "${JOB_RESULT:-}" != NOT_BUILT ] ||' 'true ||'

# ---- the Jenkins job (ci/jenkins/add-to-suite.Jenkinsfile), checked by the static [jenkinsfile] tests
jbrk() { local SCRIPT=ci/jenkins/add-to-suite.Jenkinsfile VAR=RUN_JENKINSFILE; brk "job: $1" "[jenkinsfile]" "$2" "$3"; }
jbrk "PUBLISH on by default" "booleanParam(name: 'PUBLISH', defaultValue: false," "booleanParam(name: 'PUBLISH', defaultValue: true,"
jbrk "MERGE_SHA not validated" 'if (sha && !(sha ==~ /[0-9a-f]{40}/)) {' 'if (false) {'
jbrk "found commit not validated" 'if (!(sha ==~ /[0-9a-f]{40}/)) { error("could not find' 'if (false) { error("could not find'
jbrk "PR not merged yet = red" "              currentBuild.result = 'NOT_BUILT'" ""
jbrk "earlier build's result kept" "sh 'rm -rf ci-results/add-to-suite'" "echo 'x'"
jbrk "practice run not told" "PUBLISHING=\${params.PUBLISH ? 'yes' : 'no'}" "PUBLISHING=yes"
jbrk "sent without a message file" "if (fileExists('ci-results/add-to-suite-slack.json')) { sendSlack" "if (true) { sendSlack"
jbrk "SLACK_NOTIFY ignored" "if (env.ATS_PR && params.SLACK_NOTIFY != false) {" "if (env.ATS_PR) {"
jbrk "token in post" 'sh "${dockerRun(false)} env JOB_RESULT' 'sh "${dockerRun(true)} env JOB_RESULT'

echo
echo "add-to-suite breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
