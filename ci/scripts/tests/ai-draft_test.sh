#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/ai-draft-plan.sh (which PRs need an AI draft) and ci/scripts/ai-draft-guard.sh (the last check
# before the cloud agent pushes a draft). Piece 7 via the scheduled Claude cloud agent – ci/ai/README.md.
#
# Never touches GitHub: a local bare "uptycslabs" repo (main + refs/pull/<N>/head), a local bare fork (helm-automation +
# claude/ai-tests-pr-<N> branches), and the PR list GitHub would return as a JSON file (PULLS_JSON).
#
# Run (repo root, ~1 min; needs yq -> tool image):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/ai-draft_test.sh
# One test: add a part of its name, e.g.  ... ai-draft_test.sh "guard"
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/ai-draft-plan.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PLAN=${RUN_PLAN:-$REPO/ci/scripts/ai-draft-plan.sh}     # RUN_PLAN / RUN_GUARD: broken copies (ai-draft_breaks.sh)
GUARD=${RUN_GUARD:-$REPO/ci/scripts/ai-draft-guard.sh}
PASS=0; FAILN=0; FAILED=()
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT
export HOME="$TMPROOT/home"; mkdir -p "$HOME"
git config --global user.name "Fake Developer"; git config --global user.email dev@example.com
git config --global safe.directory '*'; git config --global init.defaultBranch main
git config --global advice.detachedHead false

# new_world: UP = "uptycslabs" (main with charts a + kubequery-like b), FORK = our fork (helm-automation = main + suite),
# WS = a clone of the fork (origin = FORK) on helm-automation – what the cloud agent works in.
new_world() {
  UP="$TMPROOT/up-$RANDOM$RANDOM.git"; FORK="$TMPROOT/fork-$RANDOM$RANDOM.git"; git init -q --bare "$UP"; git init -q --bare "$FORK"
  DEV="$TMPROOT/dev-$RANDOM$RANDOM"; git init -q "$DEV"
  ( cd "$DEV" && mkdir -p charts/k8sosquery/templates charts/kubequery/templates && echo "name: k8sosquery" > charts/k8sosquery/Chart.yaml \
      && echo "name: kubequery" > charts/kubequery/Chart.yaml && echo "a: 1" > charts/k8sosquery/templates/ds.yaml \
      && echo "b: 1" > charts/kubequery/templates/dep.yaml && echo readme > README.md \
      && git add -A && git commit -qm base && git push -q "file://$UP" HEAD:refs/heads/main \
      && git checkout -q -b helm-automation && mkdir -p ci/specs && echo "pr: 1" > ci/specs/pr-1.yaml && git add -A && git commit -qm suite \
      && git push -q "file://$FORK" main helm-automation ) >/dev/null 2>&1 || fail_if "test setup: base repos"
  WS="$TMPROOT/ws-$RANDOM$RANDOM"; git clone -q -b helm-automation "file://$FORK" "$WS" 2>/dev/null
  PULLS="$TMPROOT/pulls-$RANDOM.json"; echo '[]' > "$PULLS"; PRS=()
}
# pr <N> <what>: a PR branch (from main) pushed to refs/pull/<N>/head of UP. what: chart | tests | readme | helmignore. Prints sha.
pr() {
  local n=$1 what=$2
  ( cd "$DEV" && git checkout -q -B "p$n" main && case "$what" in
      chart) echo "a: $RANDOM" >> charts/k8sosquery/templates/ds.yaml ;;
      tests) mkdir -p charts/k8sosquery/tests && echo "t: $RANDOM" > charts/k8sosquery/tests/x_test.yaml ;;
      readme) echo "more $RANDOM" >> README.md; echo "doc $RANDOM" > charts/k8sosquery/NOTES.md ;;
      helmignore) echo "*.bak" >> charts/k8sosquery/.helmignore ;;
    esac && git add -A && git commit -qm "pr $n" && git push -q -f "file://$UP" "HEAD:refs/pull/$n/head" ) >/dev/null 2>&1 \
    || { fail_if "test setup: pr $n"; return; }
  git -C "$DEV" rev-parse HEAD
}
# list "<N> <sha> [base] [state] [title]" ...: the open-PR JSON GitHub would return
list() {
  local e out="[" sep="" n sha base st title
  for e in "$@"; do read -r n sha base st title <<<"$e"
    out+="$sep$(jq -n --argjson n "$n" --arg s "$sha" --arg b "${base:-main}" --arg st "${st:-open}" --arg t "${title:-PR $n title}" \
      '{number: $n, state: $st, title: $t, base: {ref: $b}, head: {sha: $s}}')"; sep=","
  done; echo "$out]" > "$PULLS"
}
fork_branch() { git -C "$DEV" push -q -f "file://$FORK" "main:refs/heads/claude/ai-tests-pr-$1" 2>/dev/null || fail_if "test setup: fork branch $1"; }
qa_file() { ( cd "$WS" && mkdir -p "$(dirname "$1")" && echo "x: 1" > "$1" && git add -A && git commit -qm qa ) >/dev/null || fail_if "test setup: qa file"; }
plan() { OUT=$(cd "$WS" && env REPO_URL="file://$UP" PULLS_JSON="$PULLS" ${MAXD:+MAX_DRAFTS=$MAXD} ${FURL:+FORK_URL=$FURL} "$PLAN" "$@" 2>&1); RC=$?; }
drafts()       { grep -c '^DRAFT ' <<<"$OUT"; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_drafts()  { [ "$(drafts)" = "$1" ] || ERR+="  - expected $1 DRAFT line(s), got $(drafts)"$'\n'; }
want_draft()   { grep -qxF -- "DRAFT pr/$1 $2 ${3:-PR $1 title}" <<<"$OUT" || ERR+="  - expected the line: DRAFT pr/$1 ${2:0:7}… ${3:-PR $1 title}"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; MAXD=""; FURL=""
  new_world; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
       echo "  Output (last 15 lines):"; tail -15 <<<"$OUT" | sed 's/^/    | /'; fi
  rm -rf "$UP" "$FORK" "$WS" "$DEV" "$PULLS"
}

# ================================================================== plan
t_none() { plan; want_rc 0; want_drafts 0; want_text "0 PR(s) to draft now"; }
t "[plan] no open PRs -> nothing to draft, exit 0" "PULLS_JSON=[]" t_none

t_chart_pr() { local s; s=$(pr 70 chart); list "70 $s"; plan; want_rc 0; want_drafts 1; want_draft 70 "$s"; }
t "[plan] open PR changing a chart template -> DRAFT pr/70 <head sha> <title>" "PR 70 changes templates/ds.yaml" t_chart_pr

t_no_chart() {
  local a b c; a=$(pr 71 tests); b=$(pr 72 readme); c=$(pr 73 helmignore); list "71 $a" "72 $b" "73 $c"; plan
  want_rc 0; want_drafts 0; want_text "PR #71 @"; want_text "changes no chart file"
}
t "[plan] PRs changing only charts/<c>/tests/, *.md or .helmignore -> no draft" "PRs 71 tests, 72 readme, 73 helmignore" t_no_chart

t_qa_spec() { local s; s=$(pr 70 chart); qa_file ci/specs/pr-70.yaml; list "70 $s"; plan; want_drafts 0; want_text "QA already has"; }
t "[plan] QA already wrote ci/specs/pr-70.yaml on helm-automation -> no draft" "commit ci/specs/pr-70.yaml" t_qa_spec

t_qa_gen() { local s; s=$(pr 70 chart); qa_file ci/generated/pr-70/kubequery_test.yaml; list "70 $s"; plan; want_drafts 0; want_text "QA already has"; }
t "[plan] QA already has ci/generated/pr-70/ on helm-automation -> no draft" "commit ci/generated/pr-70/x" t_qa_gen

t_once() { local s; s=$(pr 70 chart); fork_branch 70; s=$(pr 70 chart); list "70 $s"; plan; want_drafts 0; want_text "one draft per PR"; }
t "[plan] one draft per PR: branch claude/ai-tests-pr-70 exists -> a new PR commit does NOT redraft" "fork has claude/ai-tests-pr-70; PR pushed again" t_once

t_redraft() { local s; s=$(pr 70 chart); fork_branch 71; list "70 $s"; plan; want_drafts 1; want_draft 70 "$s"; }
t "[plan] another PR's draft branch does not block this one (branch deleted = new draft)" "fork has claude/ai-tests-pr-71 only" t_redraft

t_max() {
  local a b c d; a=$(pr 75 chart); b=$(pr 72 readme); c=$(pr 73 chart); d=$(pr 74 chart); list "75 $a" "74 $d" "73 $c" "72 $b"; plan
  want_drafts 1; want_draft 73 "$c"; want_text "PR #74 waits for the next run"; want_text "1 PR(s) to draft now, 2 waiting"
}
t "[plan] MAX_DRAFTS=1: lowest PR number needing a draft first; a PR without chart changes does not take the slot" "PRs 72 readme, 73-75 chart, listed out of order" t_max

t_max2() { local a b c; a=$(pr 80 chart); b=$(pr 81 chart); c=$(pr 82 chart); list "80 $a" "81 $b" "82 $c"; MAXD=2; plan; want_drafts 2; want_draft 80 "$a"; want_draft 81 "$b"; }
t "[plan] MAX_DRAFTS=2 -> two drafts" "MAX_DRAFTS=2, 3 PRs" t_max2

t_other_base() { local a b; a=$(pr 70 chart); b=$(pr 71 chart); list "70 $a release" "71 $b main closed"; plan; want_drafts 0; }
t "[plan] PR into another branch, or not open -> ignored" "base release / state closed" t_other_base

t_newer_ref() {
  local old new; old=$(pr 70 chart); new=$(pr 70 chart); list "70 $old"; plan
  want_drafts 1; want_draft 70 "$new"; want_text "the newer one is used"
}
t "[plan] GitHub lists an older head than the PR ref -> the newer commit is drafted" "list old sha, ref moved" t_newer_ref

t_missing_ref() { local s; s=$(pr 71 chart); list "70 $(printf 'a%.0s' {1..40})" "71 $s"; plan; want_rc 0; want_drafts 1; want_draft 71 "$s"; want_text "could not be fetched"; }
t "[plan] PR ref missing (just closed) -> warning, skipped, the NEXT PR is still drafted, exit 0" "PR 70 listed without refs/pull/70/head, PR 71 ok" t_missing_ref

t_strange() { local s; s=$(pr 70 chart); list "70 abc" "0 $s"; plan; want_rc 0; want_drafts 0; want_text "strange number"; }
t "[plan] strange PR number / head commit in the list -> skipped with a warning" "sha abc, number 0" t_strange

t_title() {
  local s; s=$(pr 70 chart)
  jq -n --arg s "$s" '[{number: 70, state: "open", title: "fix\ttabs\nand\r\nnewlines", base: {ref: "main"}, head: {sha: $s}}]' > "$PULLS"; plan
  want_drafts 1; grep '^DRAFT' <<<"$OUT" | grep -q $'\t' && fail_if "tab left in the title"; want_text "fix tabs and  newlines"
}
t "[plan] title with tabs / newlines -> one DRAFT line" "title with \\t \\n" t_title

t_api_error() {
  local s; s=$(pr 70 chart); echo '{"message": "API rate limit exceeded"}' > "$PULLS"; plan; want_rc 2; want_drafts 0
  echo '{}' > "$PULLS"; plan; want_rc 2; want_drafts 0
  echo 'not json' > "$PULLS"; plan; want_rc 2; want_drafts 0
}
t "[plan] GitHub answers an error object / {} / not JSON -> exit 2, never 'no PRs'" "PULLS_JSON = rate-limit object" t_api_error

t_fork_unreachable() { local s; s=$(pr 70 chart); list "70 $s"; FURL="file://$TMPROOT/nope.git"; plan; want_rc 2; want_drafts 0; want_text "draft branches"; }
t "[plan] the fork's branch list cannot be read -> exit 2 (never assumes 'no drafts yet')" "FORK_URL unreachable" t_fork_unreachable

t_usage() {
  plan extra; want_rc 2
  MAXD=0; plan; want_rc 2; MAXD=10; plan; want_rc 2; MAXD=abc; plan; want_rc 2; MAXD=""
  FURL="-x"; plan; want_rc 2
}
t "[plan] usage errors: an argument, MAX_DRAFTS 0 / 10 / abc, URL starting with '-' -> exit 2" "ai-draft-plan.sh x; MAX_DRAFTS=0" t_usage

# ================================================================== guard
SHA70=0123456789abcdef0123456789abcdef01234567
# draft [branch]: start the draft branch from helm-automation in WS
draft_branch() { git -C "$WS" checkout -q -b "${1:-claude/ai-tests-pr-70}" origin/helm-automation; }
spec_ok()  { printf '# AI DRAFT – REVIEW BEFORE COMMITTING (cloud agent, PR #70)\npr: 70\ntitle: "x"\n'; }
test_ok()  { printf '# GENERATED DRAFT\n# REVIEW BEFORE COMMITTING\nsuite: "s"\ntests: []\n'; }
meta_ok()  { printf 'pr: 70\npr_head: %s\nmodel: claude-sonnet-5-5\n' "${1:-$SHA70}"; }
put() { mkdir -p "$WS/$(dirname "$1")"; printf '%s\n' "$2" > "$WS/$1"; }
good_files() {
  put ci/specs/pr-70.yaml "$(spec_ok)"; put ci/generated/pr-70/ai-draft.yaml "$(meta_ok)"
  put ci/generated/pr-70/k8sosquery_test.yaml "$(test_ok)"
}
commit() { ( cd "$WS" && git add -A && git commit -qm "AI draft for PR #70" -m "AI-Draft-For: ${1:-pr/70 $SHA70}" ) >/dev/null 2>&1 || fail_if "test setup: commit"; }
guard() { [ $# -eq 0 ] && set -- 70; OUT=$(cd "$WS" && "$GUARD" "$@" 2>&1); RC=$?; }   # no argument = PR 70

t_g_ok() { draft_branch; good_files; commit; guard; want_rc 0; want_text "OK – draft for PR #70 may be pushed: spec + 1 test file(s)"; }
t "[guard] spec + ai-draft.yaml + test file, all marked draft, one commit on helm-automation -> may be pushed" "a good draft" t_g_ok

t_g_big_ok() {
  draft_branch; good_files; { test_ok; head -c 150000 /dev/zero | tr '\0' 'a' | fold -w 100 | sed 's/^/# /'; } > "$WS/ci/generated/pr-70/k8sosquery_test.yaml"
  commit; guard; want_rc 0
}
t "[guard] a good 150 KB test file (marker on top) -> may be pushed (no false alarm on big files)" "150 KB test file" t_g_big_ok

t_g_spec_only() { draft_branch; put ci/specs/pr-70.yaml "$(spec_ok)"; put ci/generated/pr-70/ai-draft.yaml "$(meta_ok)"; commit; guard; want_rc 0; }
t "[guard] spec + ai-draft.yaml without tests (nothing testable) -> may be pushed" "no test files" t_g_spec_only

t_g_branch() { draft_branch claude/other; good_files; commit; guard; want_rc 1; want_text "must be claude/ai-tests-pr-70"; }
t "[guard] wrong branch name -> REJECTED" "branch claude/other" t_g_branch

t_g_two() { draft_branch; good_files; commit; echo "y: 2" >> "$WS/ci/specs/pr-70.yaml"; commit; guard; want_rc 1; want_text "exactly 1 commit"; }
t "[guard] two commits -> REJECTED" "2 commits" t_g_two

t_g_not_on_base() {
  git -C "$WS" checkout -q -b claude/ai-tests-pr-70 origin/main; good_files; commit; guard; want_rc 1; want_text "directly on"
}
t "[guard] draft built on main, not helm-automation -> REJECTED" "branch from origin/main" t_g_not_on_base

t_g_trailer() {
  draft_branch; good_files; commit "pr/71 $SHA70"; guard; want_rc 1; want_text "trailer"
  git -C "$WS" reset -q --soft HEAD^; commit "pr/70 abc123"; guard; want_rc 1
  git -C "$WS" reset -q --soft HEAD^; ( cd "$WS" && git commit -qm "no trailer" ); guard; want_rc 1
}
t "[guard] trailer missing / for another PR / short commit -> REJECTED" "AI-Draft-For: pr/71 …" t_g_trailer

t_g_extra() { draft_branch; good_files; put Jenkinsfile "x"; put ci/scripts/evil.sh "x"; commit; guard; want_rc 1; want_text "Jenkinsfile: not allowed"; want_text "evil.sh: not allowed"; }
t "[guard] any other file (Jenkinsfile, a script) -> REJECTED, each listed" "adds Jenkinsfile + ci/scripts/evil.sh" t_g_extra

t_g_modify() { draft_branch; good_files; echo "pr: 2" > "$WS/ci/specs/pr-1.yaml"; commit; guard; want_rc 1; want_text "may only ADD"; }
t "[guard] an existing file changed -> REJECTED" "modifies ci/specs/pr-1.yaml" t_g_modify

t_g_delete() { draft_branch; good_files; git -C "$WS" rm -q ci/specs/pr-1.yaml; commit; guard; want_rc 1; want_text "may only ADD"; }
t "[guard] an existing file deleted -> REJECTED" "deletes ci/specs/pr-1.yaml" t_g_delete

t_g_other_pr_path() { draft_branch; good_files; put ci/specs/pr-71.yaml "x: 1"; put ci/generated/pr-71/k8sosquery_test.yaml "$(test_ok)"; commit; guard; want_rc 1; want_text "pr-71"; }
t "[guard] files for ANOTHER PR -> REJECTED" "adds ci/specs/pr-71.yaml" t_g_other_pr_path

t_g_chart() { draft_branch; good_files; put ci/generated/pr-70/nochart_test.yaml "$(test_ok)"; put "ci/generated/pr-70/../pr-70/x_test.yaml" "$(test_ok)"; commit; guard; want_rc 1; want_text "not a chart"; }
t "[guard] test file for a chart that does not exist -> REJECTED" "ci/generated/pr-70/nochart_test.yaml" t_g_chart

t_g_marker() {
  draft_branch; good_files; put ci/generated/pr-70/kubequery_test.yaml $'suite: "s"\ntests: []'; commit; guard; want_rc 1; want_text "needs a 'REVIEW BEFORE COMMITTING'"
}
t "[guard] test file without 'REVIEW BEFORE COMMITTING' -> REJECTED" "kubequery_test.yaml without the marker" t_g_marker

t_g_reviewed() {
  draft_branch; good_files; put ci/generated/pr-70/kubequery_test.yaml "$(test_ok)"$'\n'"  # REVIEWED 2026-12-19 QA"; commit; guard
  want_rc 1; want_text "must not have a '# REVIEWED' line"
}
t "[guard] test file claiming '# REVIEWED' (only QA may add it) -> REJECTED" "'  # REVIEWED' line" t_g_reviewed

t_g_spec_marker() { draft_branch; good_files; put ci/specs/pr-70.yaml $'pr: 70\n# AI DRAFT – REVIEW BEFORE COMMITTING'; commit; guard; want_rc 1; want_text "first line"; }
t "[guard] spec whose FIRST line is not the AI DRAFT marker -> REJECTED" "marker on line 2" t_g_spec_marker

t_g_missing() {
  draft_branch; put ci/generated/pr-70/k8sosquery_test.yaml "$(test_ok)"; commit; guard
  want_rc 1; want_text "ci/specs/pr-70.yaml missing"; want_text "ai-draft.yaml missing"
}
t "[guard] spec or ai-draft.yaml missing -> REJECTED, both listed" "only a test file" t_g_missing

t_g_meta() {
  draft_branch; good_files; put ci/generated/pr-70/ai-draft.yaml "$(meta_ok 1111111111111111111111111111111111111111)"; commit; guard; want_rc 1; want_text "pr_head must be"
  git -C "$WS" reset -q --soft HEAD^; put ci/generated/pr-70/ai-draft.yaml $'pr: 71\npr_head: '"$SHA70"; commit; guard; want_rc 1; want_text "pr must be 70"
}
t "[guard] ai-draft.yaml for another PR / another head commit than the trailer -> REJECTED" "pr: 71 / pr_head 111…" t_g_meta

t_g_mode() {
  draft_branch; good_files; chmod +x "$WS/ci/generated/pr-70/k8sosquery_test.yaml"; commit; guard; want_rc 1; want_text "non-executable"
  git -C "$WS" reset -q --hard HEAD^; good_files; rm "$WS/ci/generated/pr-70/k8sosquery_test.yaml"
  ln -s ../../../Jenkinsfile "$WS/ci/generated/pr-70/k8sosquery_test.yaml"; commit; guard; want_rc 1
}
t "[guard] executable file / symlink -> REJECTED" "chmod +x; ln -s" t_g_mode

t_g_size() { draft_branch; good_files; { test_ok; head -c 210000 /dev/zero | tr '\0' 'a' | fold -w 100 | sed 's/^/# /'; } > "$WS/ci/generated/pr-70/k8sosquery_test.yaml"; commit; guard; want_rc 1; want_text "at most 200 KB"; }
t "[guard] file over 200 KB -> REJECTED" "210 KB test file" t_g_size

t_g_yaml() { draft_branch; good_files; put ci/generated/pr-70/kubequery_test.yaml $'# REVIEW BEFORE COMMITTING\nsuite: [unclosed'; commit; guard; want_rc 1; want_text "not valid YAML"; }
t "[guard] invalid YAML -> REJECTED" "suite: [unclosed" t_g_yaml

t_g_usage() { draft_branch; good_files; commit; OUT=$(cd "$WS" && "$GUARD" 2>&1); RC=$?; want_rc 2; guard ""; want_rc 2; guard 07; want_rc 2; guard abc; want_rc 2; guard 70 71; want_rc 2; }
t "[guard] usage: no / 07 / abc / two numbers -> exit 2" "ai-draft-guard.sh 07" t_g_usage

echo
echo "ai-draft tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
