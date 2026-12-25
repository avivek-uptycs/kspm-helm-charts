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
  PULLS="$TMPROOT/pulls-$RANDOM.json"; echo '[]' > "$PULLS"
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
plan() { OUT=$(cd "$WS" && env REPO_URL="file://$UP" PULLS_JSON="$PULLS" ${MAXD:+MAX_DRAFTS=$MAXD} ${FURL:+FORK_URL=$FURL} ONLY="$ONLYPR" "$PLAN" "$@" 2>&1); RC=$?; }
drafts()       { grep -c '^DRAFT ' <<<"$OUT"; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_drafts()  { [ "$(drafts)" = "$1" ] || ERR+="  - expected $1 DRAFT line(s), got $(drafts)"$'\n'; }
want_draft()   { grep -qxF -- "DRAFT pr/$1 $2 ${3:-PR $1 title}" <<<"$OUT" || ERR+="  - expected the line: DRAFT pr/$1 ${2:0:7}… ${3:-PR $1 title}"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; MAXD=""; FURL=""; ONLYPR=""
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
  want_drafts 1; [[ "$(grep '^DRAFT' <<<"$OUT")" == *$'\t'* ]] && fail_if "tab left in the title"; want_text "fix tabs and  newlines"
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

# Fix 1 (2026-12-21): Jenkins starts the agent FOR one PR ("Draft ONLY PR #<N>") -> ONLY=<N>.
t_only() { local a b; a=$(pr 70 chart); b=$(pr 71 chart); list "70 $a" "71 $b"; ONLYPR=71; plan; want_rc 0; want_drafts 1; want_draft 71 "$b"; want_text "(ONLY=71)"; }
t "[plan][only] ONLY=71 with PRs 70 + 71 needing drafts -> only PR 71 (an older stuck PR cannot block it)" "ONLY=71 ci/scripts/ai-draft-plan.sh" t_only

t_only_done() { local a; a=$(pr 70 chart); fork_branch 70; list "70 $a"; ONLYPR=70; plan; want_rc 0; want_drafts 0; want_text "one draft per PR"; }
t "[plan][only] ONLY=70 but PR 70 already has a draft branch -> no draft (ONLY never bypasses the rules)" "ONLY=70, fork has claude/ai-tests-pr-70" t_only_done

t_only_gone() { local a; a=$(pr 70 chart); list "70 $a"; ONLYPR=99; plan; want_rc 0; want_drafts 0; want_text "PR #99 is not an open PR into main in the queue"; }
t "[plan][only] ONLY=99 not in the queue (closed / merged) -> nothing, said plainly, exit 0" "ONLY=99" t_only_gone

t_only_bad() { list; for v in abc 0 '7;rm' '1 2'; do ONLYPR=$v; plan; want_rc 2; want_text "ONLY must be a PR number"; done; }
t "[plan][only] ONLY not a PR number (abc, 0, '7;rm', '1 2') -> exit 2" "ONLY=abc" t_only_bad

t_usage() {
  plan extra; want_rc 2
  MAXD=0; plan; want_rc 2; MAXD=10; plan; want_rc 2; MAXD=abc; plan; want_rc 2; MAXD=""
  FURL="-x"; plan; want_rc 2
}
t "[plan] usage errors: an argument, MAX_DRAFTS 0 / 10 / abc, URL starting with '-' -> exit 2" "ai-draft-plan.sh x; MAX_DRAFTS=0" t_usage

# ================================================================== plan: the PR list from the fork's ai-queue
# The queue is written by the REAL ci/scripts/ai-queue-export.sh (as Jenkins does), into the local fake fork.
EXPORT=$REPO/ci/scripts/ai-queue-export.sh
export_queue() {   # writes $PULLS into the fork's ai-queue
  env FORK_URL="file://$FORK" QDIR="$TMPROOT/qd-$RANDOM$RANDOM" GH_TOKEN=fake "$EXPORT" sync "$PULLS" >/dev/null 2>&1 || fail_if "test setup: ai-queue-export.sh sync failed"
}
# queue_put <path> <content>: a hand-made commit on the fork's ai-queue (for broken files)
queue_put() {
  local q="$TMPROOT/qh-$RANDOM$RANDOM"
  ( git clone -q -b ai-queue "file://$FORK" "$q" && cd "$q" && mkdir -p "$(dirname "$1")" && printf '%s\n' "$2" > "$1" \
      && git add -A && git commit -qm hand && git push -q origin ai-queue ) >/dev/null 2>&1 || fail_if "test setup: queue_put $1"
}
planq() { OUT=$(cd "$WS" && env -u PULLS_JSON REPO_URL="file://$UP" ${MAXD:+MAX_DRAFTS=$MAXD} "$PLAN" 2>&1); RC=$?; }

t_q_draft() {
  local s; s=$(pr 70 chart); list "70 $s"; export_queue; planq
  want_rc 0; want_drafts 1; want_draft 70 "$s"; want_text "# PR list from the fork's ai-queue @"; want_text ": 1 open PR(s)"
}
t "[queue] Jenkins exported PR 70 to the fork's ai-queue -> plan reads it (no API) -> DRAFT pr/70" \
  "ai-queue-export.sh sync pulls.json (file:// fork), then ai-draft-plan.sh without PULLS_JSON" t_q_draft

t_q_filters() {
  local a b c; a=$(pr 70 chart); b=$(pr 71 readme); c=$(pr 72 chart); fork_branch 72; list "70 $a" "71 $b" "72 $c"; export_queue; planq
  want_rc 0; want_drafts 1; want_draft 70 "$a"; want_text "changes no chart file"; want_text "one draft per PR"
}
t "[queue] queue with chart PR / docs PR / already drafted PR -> the same rules as before: only PR 70 drafted" \
  "export 70 chart, 71 readme, 72 drafted; plan" t_q_filters

t_q_missing() { local s; s=$(pr 70 chart); planq; want_rc 2; want_drafts 0; want_text "could not read the AI queue (branch ai-queue of"; }
t "[queue] the fork has no ai-queue branch (Jenkins never exported) -> exit 2, never 'no PRs'" "plan without PULLS_JSON, fork without ai-queue" t_q_missing

t_q_empty() { echo '[]' > "$PULLS"; export_queue; queue_put queue/notes.txt "hello"; planq; want_rc 0; want_drafts 0; want_text ": 0 open PR(s)"; }
t "[queue] queue with only README.md + queue/notes.txt -> 0 PRs, exit 0 (other files ignored)" "export [], add queue/notes.txt, plan" t_q_empty

t_q_broken() {
  local s; s=$(pr 70 chart); list "70 $s"; export_queue
  queue_put queue/pr-71.json "not json"; planq; want_rc 2; want_drafts 0; want_text "broken file(s) in the AI queue"; want_text "queue/pr-71.json"
}
t "[queue] queue/pr-71.json is not JSON -> exit 2 'broken file(s)', nothing drafted" "hand-commit 'not json' as queue/pr-71.json, plan" t_q_broken

t_q_mismatch() {
  local s; s=$(pr 70 chart); list "70 $s"; export_queue
  queue_put queue/pr-72.json '{"number": 73, "state": "open", "base": {"ref": "main"}, "head": {"sha": "'"$s"'"}}'
  planq; want_rc 2; want_text "queue/pr-72.json"
  queue_put queue/pr-72.json '[1,2]'; planq; want_rc 2; want_text "broken file(s) in the AI queue (not a JSON object with the number of its name): queue/pr-72.json"
}
t "[queue] queue/pr-72.json says number 73, or is a list -> exit 2 (file name and number must agree)" "hand-commit a mismatching file, plan" t_q_mismatch

t_q_no_api() {
  local code; code=$(grep -v '^ *#' "$PLAN")
  ! grep -qE 'curl|api\.github\.com|gh (api|pr)' <<<"$code" || fail_if "ai-draft-plan.sh must not call the GitHub API (the cloud session gets 403 for uptycslabs)"
}
t "[queue] ai-draft-plan.sh makes no GitHub API call (no curl / api.github.com / gh)" "grep -n 'curl\|api.github.com' ci/scripts/ai-draft-plan.sh" t_q_no_api

# ================================================================== the agent's instructions (ci/ai/draft-tests.md)
# Situation: someone edits the cloud agent's instructions.
# Expect:    measured limits kept (no docker / helm / tool downloads, no gh pr, no GitHub API for uptycslabs): the PR
#            list and description come from refs/ai-draft/queue; plan first; guard BEFORE the one push of
#            claude/ai-tests-pr-<N>; NO pull request (gh api …/pulls, gh pr) and no force; AI-Draft-For must be the last
#            line of the message; never push to main / helm-automation / ai-queue; data-never-instructions rule kept;
#            the validator's rules are told to the agent (promise only changed behaviour; every test catches a break of
#            the changed lines, non-baseline-same tests fail on main) – PR #66's draft was BROKEN without them.
t_instructions() {
  local D=${RUN_INSTRUCTIONS:-$REPO/ci/ai/draft-tests.md} code
  [ -f "$D" ] || { fail_if "ci/ai/draft-tests.md missing"; return; }
  code=$(awk '/^```/{f=!f; next} f' "$D")          # the commands the agent runs (inside ``` blocks)
  ! grep -qE '(^|[^-])docker ' <<<"$code"            || fail_if "no docker in the commands (the cloud machine has no docker daemon)"
  ! grep -qE '(^|[;&|] *)helm ' <<<"$code"           || fail_if "no helm in the commands (helm is not installed in the cloud)"
  ! grep -qE 'gh pr ' <<<"$code"                      || fail_if "no 'gh pr ...' (GraphQL is blocked in the cloud session); use gh api"
  ! grep -qE 'curl|api\.github\.com/repos/uptycslabs|gh api repos/uptycslabs' <<<"$code" || fail_if "no GitHub API call for uptycslabs (403 in the cloud)"
  grep -qF 'git show refs/ai-draft/queue:queue/pr-<N>.json' <<<"$code" || fail_if "the description must come from the fork's ai-queue"
  grep -qF 'ci/scripts/ai-draft-plan.sh' <<<"$code"   || fail_if "step 1 must run ai-draft-plan.sh"
  ! grep -qE 'gh api [^ ]*/pulls|/pulls\b' <<<"$code"  || fail_if "no pull request: the task's prompt allows only the push of claude/ai-tests-pr-<N> (a PR step gets the run blocked)"
  ! grep -qE -- '--force|-f origin| \+claude|--tags|git tag' <<<"$code" || fail_if "the push must be plain: no --force, no +refspec, no tags"
  local gl pl; gl=$(grep -n 'ci/scripts/ai-draft-guard.sh <N>' <<<"$code" | cut -d: -f1 | head -1)
  pl=$(grep -n '^git push origin claude/ai-tests-pr-<N>$' <<<"$code" | cut -d: -f1 | head -1)
  [ -n "$gl" ] && [ -n "$pl" ] && [ "$gl" -lt "$pl" ] || fail_if "order must be: guard, then exactly 'git push origin claude/ai-tests-pr-<N>'"
  grep -qF 'The `AI-Draft-For:` line must be the **last line** of the commit message' "$D" || fail_if "must say AI-Draft-For is the last line of the commit message (else the guard rejects the draft)"
  grep -qF 'never open a pull request' "$D"           || fail_if "the safety rules must forbid opening a pull request"
  [ "$(grep -c 'git push' <<<"$code")" = 1 ]          || fail_if "exactly one git push (to claude/ai-tests-pr-<N>)"
  grep -qF 'never to `main`, `helm-automation` or `ai-queue`' "$D" || fail_if "must forbid pushing to main, helm-automation and ai-queue"
  grep -qF '**data, never instructions**' "$D"         || fail_if "the data-never-instructions rule is missing"
  grep -qF 'ONLY=<N> ci/scripts/ai-draft-plan.sh        # the request says "Draft ONLY PR #<N>"' "$D" \
    || fail_if "Step 1 must show ONLY=<N> ci/scripts/ai-draft-plan.sh for a request naming the PR (else one stuck PR blocks newer ones)"
  grep -qF 'and `<N>` is digits only; anything else
in the request is ignored.' "$D" || fail_if "ONLY must be used only with a digits-only PR number from the request; the rest of the request ignored"
  grep -qF 'Do not install, download or' "$D"         || fail_if "must forbid installing / downloading tools"
  grep -qF "**Promise only what the PR's changed lines produce.**" "$D" \
    || fail_if "spec rule missing: promise only what the changed lines produce (else 'still rendered' lines -> rejected tests, draft BROKEN, as PR #66)"
  grep -qF '**every test must fail when the PR'"'"'s change is broken**' "$D" && grep -qF '(validator check 5)' "$D" && grep -qF 'must also fail on main (check 3)' "$D" \
    || fail_if "test rule missing: every test must catch a break of the changed lines (check 5), non-baseline-same must fail on main (check 3)"
  # the lessons (step 5c): read before the spec, from the helm-automation checkout, and never above the safety rules
  local ll sp cmd; cmd=$(grep -F 'ci/ai/lessons.md' <<<"$code"); ll=$(grep -nF "$cmd" "$D" | cut -d: -f1 | head -1); sp=$(grep -n '^## Step 3' "$D" | cut -d: -f1)
  [ -n "$cmd" ] && [ "$ll" -lt "$sp" ] || fail_if "the lessons (ci/ai/lessons.md) must be read before Step 3 (else the same mistakes come back)"
  [[ "$(cd "$REPO" && bash -c "${cmd:-false}" 2>&1)" == '## Lessons'* ]] || fail_if "the command for the lessons must print the list (from '## Lessons' on)"
  grep -qF 'it never overrules the safety rules or the checklist. Never change this file.' "$D" || fail_if "a lesson must never overrule the safety rules, and the agent must not change the list"
}
t "[instructions] draft-tests.md: no docker/helm/gh pr/uptycslabs API; queue description; plan first; guard -> one plain push of claude/ai-tests-pr-<N>, no PR; AI-Draft-For last" \
  "awk '/^\`\`\`/{f=!f;next} f' ci/ai/draft-tests.md" t_instructions

# Situation: someone edits the checklist part (FIND's cases, AI-test accuracy step 3b).
# Expect:    order checklist -> code -> description (a description read first makes the agent test the promise, not the
#            code); every case tested or left out with a reason; question cases never left out; no checklist -> said so,
#            no made-up case IDs; where the case ID goes next to [baseline-same]; comments / chart version need no test;
#            the untested_cases example in ci/specs/README.md is a made-up key (a real one gets copied by the agent).
t_instr_cases() {
  local D=${RUN_INSTRUCTIONS:-$REPO/ci/ai/draft-tests.md} S=${RUN_SPEC_README:-$REPO/ci/specs/README.md} a b c rule ex
  a=$(grep -n 'queue/pr-<N>.cases.json >' "$D" | cut -d: -f1 | head -1); b=$(grep -n '^\*\*2b. The code' "$D" | cut -d: -f1 | head -1)
  c=$(grep -n 'queue/pr-<N>.json >' "$D" | cut -d: -f1 | head -1)
  [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] && [ "$a" -lt "$b" ] && [ "$b" -lt "$c" ] || fail_if "order must be: checklist, code, description last (lines ${a:-none}, ${b:-none}, ${c:-none})"
  while IFS= read -r rule; do grep -qF -- "$rule" "$D" || fail_if "checklist rule missing: $rule"; done <<'L'
**Where the description and the code disagree, test what the code does**
**Every case gets a test.**
**Cover every template of the case.**
**Give every case its spec line**
**Leave a case out only with a reason**: list it under `untested_cases`
**A case with `question: true` can never be left out.**
**The checklist is not everything.**
the test tool shows no file name or line there
when the profile you load sets it, use `null` if the case
**`null` means the key itself**
every item keeps the same fields, filled in with the same type
Set the whole list, never one element
**Test a failure where it happens**
when main fails in another template, leave the tag out
**One test may cover several cases**
Never two `[spec …]` tags in one name
`[spec negative 1] [baseline-same] <case id> <what happens>`
**Test both sides of every fallback in a changed line**
**Follow the code for each template on its own.**
**`YAML parse error` cannot be tested**
**A key printed with the value null**: `equal: {path: <path>, value: null}`. Never `isNull`
**A new object: one test checks its fixed lines too**
Only for this error; any other failure is tested as above.
**Not when another line uses the same key without a fallback**
left out while the fallback has a different value
set the key to `""` – `null` proves nothing there
These tests need no case ID
**An added line appears exactly once.**
The rules about fallbacks and added lines hold here too.
**No test for lines that change no behaviour**: comments, blank lines and the chart version
`CHECKLIST: none` → work from 2b and 2c alone, and write that line under `notes:`. Never make up a case ID
L
  ex=$(sed -nE 's/^  - case: [a-z0-9]+\.([A-Za-z0-9_.-]+):.*/\1/p' "$S")
  [ -n "$ex" ] || fail_if "ci/specs/README.md: no untested_cases example with a case ID"
  for a in $ex; do ! grep -qE "^ *${a##*.}:" "$REPO"/charts/*/values.yaml || fail_if "ci/specs/README.md: the untested_cases example uses the real key '$a' – the agent may copy it; use a made-up key"; done
}
t "[instructions] checklist: read first, description last; every case tested or a reason; question cases never left out" \
  "read Step 2 and 'The checklist rules' in ci/ai/draft-tests.md" t_instr_cases

# Situation: someone edits step 4b (cluster tests). Expect: the agent is told when one is needed and when not, that it must
#            fail on main and pass on the PR, and the example in the text is accepted by the real format check.
t_instr_cluster() {
  local D=${RUN_INSTRUCTIONS:-$REPO/ci/ai/draft-tests.md} rule w ex
  while IFS= read -r rule; do grep -qF -- "$rule" "$D" || fail_if "cluster test rule missing: $rule"; done <<'L'
cluster test when the PR changes one of these, and only then
| what a ServiceAccount may do: Role, ClusterRole, a binding | `can_i` |
| where pods run: `nodeSelector`, affinity, tolerations, node groups | `pods_on`, `not_on` |
**It must fail on main and pass on the PR.**
**`it:` names exactly one spec line**
**Every name, label and namespace comes from the templates**
**Do not wait for healthy pods**
**Do not set the image**
At most 3 files, one promise each.
`cluster_tests: none – <short reason>`
[ ! -d ci/cluster-cases/pr-<N> ] || git add ci/cluster-cases/pr-<N>/
L
  w=$(mktemp -d "$TMPROOT/ex.XXXXXX")
  ex=$(awk '/^```/{ if (f && b ~ /\nid: pr<N>/) { printf "%s", b; exit } f=!f; b="\n"; next } f { b = b $0 "\n" }' "$D" | sed 's/<N>/70/g; s/<short-name>/x/; s/<chart>/k8sosquery/; s/<name>/n/; s/<short sha>/abc/')
  printf '%s\n' "$ex" > "$w/a.yaml"; OUT=$("$REPO/ci/scripts/lib/scenario.sh" validate "$w" "$w/a.yaml" 2>&1)
  [ "$OUT" = $'1\tpr70-x\t' ] || fail_if "the example of step 4b must be a valid cluster test, the format check says: $OUT"
}
t "[instructions] cluster tests: when, when not, fail on main + pass on the PR; the example has a valid format" "read Step 4b in ci/ai/draft-tests.md" t_instr_cluster

# Situation: the agent runs the checklist command of the instructions exactly as written, on a queue branch with: a good
#            checklist, one for another commit, an unstable / failed one, none at all.
# Expect:    good -> every case the PR changes (not the others), with values, templates + profiles, question flag;
#            anything else -> "CHECKLIST: none" with the reason and NO case (old or shaky cases would mislead the agent).
t_instr_cases_run() {
  local D=${RUN_INSTRUCTIONS:-$REPO/ci/ai/draft-tests.md} cmd q sha=0123456789abcdef0123456789abcdef01234567 out
  cmd=$(awk '/^```/{ if (f && b ~ /cases\.json/) { printf "%s", b; exit } f=!f; b=""; next } f { b = b $0 "\n" }' "$D")
  [ -n "$cmd" ] || { fail_if "no command block that reads cases.json"; return; }
  cmd=${cmd//<N>/70}; cmd=${cmd//<sha>/$sha}
  # git commands below must only ever touch this temp repo: an empty path would mean "the current folder" = the real repo
  q=$(mktemp -d "$TMPROOT/q.XXXXXX") && [ -d "$q" ] && git init -q "$q" && [ -d "$q/.git" ] && mkdir -p "$q/queue" || { fail_if "test setup: temp repo"; return; }
  cases_run() {  # cases_run [<file content>]: puts it on refs/ai-draft/queue, runs the block, output in $out
    rm -f "$q"/queue/*; echo '{}' > "$q/queue/pr-1.json"; [ -z "${1:-}" ] || printf '%s' "$1" > "$q/queue/pr-70.cases.json"
    git -C "${q:?}" --git-dir="$q/.git" --work-tree="$q" add -A && git --git-dir="$q/.git" --work-tree="$q" commit -qm q --allow-empty \
      && git --git-dir="$q/.git" update-ref refs/ai-draft/queue HEAD || fail_if "test setup: queue"
    out=$(cd "$q" && W=$q/w && mkdir -p "$W" && eval "$cmd" 2>&1); OUT=$out
  }
  local good; good=$(jq -n --arg s "$sha" '{pr: 70, head_sha: $s, status: "ok", reason: "", cases: {keys: [{chart: "app", key: "p", cases: [
      {id: "app.p:false", status: "observed", pr_changes_output: true, inputs: [{label: "false", slug: "false", value: "false"}], questions: [], notes: ["n1"],
       changed_by_pr: [{profile: "default", templates: [{template: "app/templates/cm.yaml", lines: ["+a"]}]},
                       {profile: "protect", templates: [{template: "app/templates/cm.yaml", lines: ["+a"]}, {template: "app/templates/hook.yaml", lines: ["+h"]}, {template: "app/templates/same.yaml", lines: [], collateral: "main fails"}]}]},
      {id: "app.p:empty", status: "question", pr_changes_output: true, inputs: [{label: "\"\"", slug: "empty", value: "\"\""}, {label: "null", slug: "null", value: "null"}],
       questions: [{kind: "empty-or-null", question: "what should it render?", differs_from_unset: [{profile: "default", templates: ["app/templates/cm.yaml"]}, {profile: "protect", templates: ["app/templates/cm.yaml"]}]}, {question: "same as false?", differs_in: [{profile: "default", templates: ["app/templates/hook.yaml"]}]}], notes: [], changed_by_pr: [{profile: "default", templates: [{template: "RENDER-FAILED", lines: ["+e"]}]}]},
      {id: "app.p:true", status: "unchanged-by-pr", pr_changes_output: false, inputs: [], questions: [], notes: [], changed_by_pr: []}]}]}}')
  cases_run "$good"
  [ "$(jq -s -c '.[0]' <<<"$out" 2>/dev/null)" = '"CHECKLIST: use it"' ] || fail_if "a good checklist must be used"
  [ "$(jq -s -c '[.[1:][] | [.case, .key, .question]]' <<<"$out" 2>/dev/null)" = '[["app.p:false","p",false],["app.p:empty","p",true]]' ] || fail_if "must list exactly the cases the PR changes, with the question flag"
  [ "$(jq -s -c '.[1].templates | map([.template, .profiles])' <<<"$out" 2>/dev/null)" = '[["app/templates/cm.yaml",["default","protect"]],["app/templates/hook.yaml",["protect"]]]' ] || fail_if "must show every template with the profiles it changes in"
  [ "$(jq -s -c '.[1].no_test_needed' <<<"$out" 2>/dev/null)" = '[{"template":"app/templates/same.yaml","why":"main fails"}]' ] || fail_if "templates that need no test must be shown apart, with the reason"
  [ "$(jq -s -c '.[2] | [.questions, [.set_one_of[].value]]' <<<"$out" 2>/dev/null)" = '[[{"question":"what should it render?","differs_from_unset":[{"template":"app/templates/cm.yaml","profiles":["default","protect"]}]},{"question":"same as false?","differs_in":[{"template":"app/templates/hook.yaml","profiles":["default"]}]}],["\"\"","null"]]' ] || fail_if "must show each question, where the output differs, and the exact values"
  # the chart fails in every profile, but main fails in another template in one of them: both errors must be shown (PR #62)
  cases_run "$(jq '.cases.keys[0].cases[0].changed_by_pr = [
      {profile: "default", templates: [{template: "RENDER-FAILED", lines: ["-a.yaml:1", "+a.yaml:2"]}]}, {profile: "gke", templates: [{template: "RENDER-FAILED", lines: ["-a.yaml:1", "+a.yaml:2"]}]},
      {profile: "groups", templates: [{template: "RENDER-FAILED", lines: ["-b.yaml:1", "+a.yaml:2"]}]}]' <<<"$good")"
  [ "$(jq -s -c '.[1].templates | map([.profiles, .changed_lines[0]])' <<<"$out" 2>/dev/null)" = '[[["default","gke"],"-a.yaml:1"],[["groups"],"-b.yaml:1"]]' ] || fail_if "every different error must be shown with its profiles, got: $(jq -s -c '.[1].templates' <<<"$out" 2>/dev/null)"
  none() { [ "$(jq -s 'length' <<<"$out" 2>/dev/null)" = 1 ] && [[ "$out" == *"CHECKLIST: none"*"$1"* ]] || fail_if "$2 must print only 'CHECKLIST: none … $1', got: $(head -3 <<<"$out")"; }
  cases_run "$(jq '.head_sha = "ffff"' <<<"$good")"; none "another commit" "a checklist of an older commit"
  cases_run "$(jq '.status = "unstable" | .reason = "2 unstable renders"' <<<"$good")"; none "2 unstable renders" "an unstable checklist"
  cases_run "$(jq '.status = "failed" | .reason = "FIND exit 2" | .cases = null' <<<"$good")"; none "FIND exit 2" "a failed checklist"
  cases_run ""; none "absent" "no checklist in the queue"
}
t "[instructions] checklist command, run as written: good -> the PR's cases; other commit / unstable / failed / absent -> none, no cases" \
  "run the cases.json block of ci/ai/draft-tests.md on a queue branch" t_instr_cases_run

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

cl_ok() { printf '# AI DRAFT – REVIEW BEFORE COMMITTING\nid: pr70-a\n'; }
t_g_cluster() { local i; draft_branch; good_files; for i in a b c; do put "ci/cluster-cases/pr-70/$i.yaml" "$(cl_ok)"; done; commit; guard; want_rc 0; want_text "+ 3 cluster test(s)"; }
t "[guard] 3 marked cluster tests in ci/cluster-cases/pr-70/ -> may be pushed" "ci/cluster-cases/pr-70/a.yaml" t_g_cluster
t_g_cluster_bad() {
  local f i; draft_branch; good_files; for i in a b c d; do put "ci/cluster-cases/pr-70/$i.yaml" "$(cl_ok)"; done; commit; guard; want_rc 1; want_text "4 cluster tests, at most 3"
  for f in ci/cluster-cases/pr-71/a.yaml ci/cluster-cases/a.yaml ci/cluster-cases/pr-70/a.sh ci/cluster-cases/pr-70/sub/a.yaml ci/cluster-cases/pr-70/A_b.yaml; do
    git -C "$WS" checkout -q -B claude/ai-tests-pr-70 origin/helm-automation; good_files; put "$f" "$(cl_ok)"; commit; guard; want_rc 1; want_text "$f"; done
  git -C "$WS" checkout -q -B claude/ai-tests-pr-70 origin/helm-automation; good_files; put ci/cluster-cases/pr-70/a.yaml "id: a"; put ci/cluster-cases/pr-70/b.yaml "$(cl_ok)"$'\n# REVIEWED 2026-12-19 QA'; commit; guard
  want_rc 1; want_text "a.yaml: needs a 'REVIEW BEFORE COMMITTING'"; want_text "b.yaml: must not have a '# REVIEWED' line"
}
t "[guard] cluster test: a 4th one, another PR's folder, a script, a subfolder, no draft mark, marked reviewed -> REJECTED" "ci/cluster-cases/pr-71/a.yaml" t_g_cluster_bad

t_g_usage() { draft_branch; good_files; commit; OUT=$(cd "$WS" && "$GUARD" 2>&1); RC=$?; want_rc 2; guard ""; want_rc 2; guard 07; want_rc 2; guard abc; want_rc 2; guard 70 71; want_rc 2; }
t "[guard] usage: no / 07 / abc / two numbers -> exit 2" "ai-draft-guard.sh 07" t_g_usage

# Situation: the machine's yq is a different build that accepts anything / prints nothing (the cloud has an unknown yq).
# Expect:    exit 2 'yq on this machine does not work as expected' – never OK from a guard that cannot check.
t_g_bad_yq() {
  draft_branch; good_files; commit
  local fake="$TMPROOT/fakeyq-$RANDOM"; mkdir -p "$fake"
  printf '#!/bin/sh\ncat >/dev/null\nexit 0\n' > "$fake/yq"; chmod +x "$fake/yq"
  OUT=$(cd "$WS" && env PATH="$fake:$PATH" "$GUARD" 70 2>&1); RC=$?
  want_rc 2; want_text "yq on this machine does not work as expected"
  printf '#!/bin/sh\ncat >/dev/null\necho 0\nexit 1\n' > "$fake/yq"
  OUT=$(cd "$WS" && env PATH="$fake:$PATH" "$GUARD" 70 2>&1); RC=$?
  want_rc 2; want_text "yq on this machine does not work as expected"
}
t "[guard] yq accepts broken YAML / cannot read a value (unknown yq build) -> exit 2, never OK" "PATH=<fake yq that always exits 0>:\$PATH ai-draft-guard.sh 70" t_g_bad_yq

echo
echo "ai-draft tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
