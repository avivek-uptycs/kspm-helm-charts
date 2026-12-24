#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/draft-learn.sh (what Jenkins runs to score drafts and learn from QA; AI-test accuracy, step 5d).
#
# The "customer" is QA: a late approval must not be forgotten, the same lessons must not be shown every evening, and a
# problem here must be said (build title) but never hide that other drafts were handled.
#
# The real draft-score.sh, draft-compare.sh and lessons.sh run, on a small git repo; one test uses the REAL PR #66 (draft
# commit from git + the approved tests of this repo; skipped when the commit is missing).
#
# Run (from the repo root, inside the CI tool image, a few seconds):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace:ro -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/draft-learn_test.sh            # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of draft-learn.sh> runs the tests against that copy (used by draft-learn_breaks.sh).
# Each test: Situation, Expect (+ why), Repro.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/draft-learn.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/draft-learn.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-draft-learn.sh}")
FILTER=${1:-}; PASS=0; FAILN=0; SKIPN=0; FAILED=()
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_NOSYSTEM=1
export SCORE_TOOL=$REPO/ci/scripts/draft-score.sh COMPARE_TOOL=$REPO/ci/scripts/draft-compare.sh LESSONS_TOOL=$REPO/ci/scripts/lessons.sh

# ---------------------------------------------------------------- fixture ---
T1='{it: one, set: {p: true}, asserts: [{exists: {path: x}}]}'; T2='{it: two, set: {p: "true"}, asserts: [{exists: {path: x}}]}'
suite() { local f=$1 h=$2; shift 2; mkdir -p "$(dirname "$f")"; { echo "$h"; printf 'suite: s\ntemplates: [templates/cm.yaml]\ntests:\n'; printf '  - %s\n' "$@"; } > "$f"; }
draft() {  # draft <PR> <test>...: a draft commit (on no branch, as after its branch was deleted) -> SHA
  local n=$1; shift; suite "$T/w/ci/generated/pr-$n/app_test.yaml" "# AI DRAFT – REVIEW BEFORE COMMITTING" "$@"
  ( cd "$T/w" && git add -A && git commit -qm "draft $n" ); SHA=$(git -C "$T/w" rev-parse HEAD); git -C "$T/w" reset -q --hard HEAD~1; }
approve() { local n=$1; shift; suite "$T/w/ci/generated/pr-$n/app_test.yaml" "# REVIEWED 2026-12-24 qa" "$@"; }
checked() {  # checked <PR> <sha> <verdict>: what ai-draft-check.sh leaves behind
  local d=$T/w/ci-results/ai-draft-check; mkdir -p "$d/pr-$1/cases"; echo "$1 $2 $3" >> "$d/verdicts.txt"
  jq -n '{errors: [], cases: [], summary: {required: 7, covered: 5, partly: 0, missing: 2, skipped: 0, skip_refused: 0, unknown_skips: 0}}' > "$d/pr-$1/cases/cases-report.json"; }

# ---------------------------------------------------------------- helpers ---
fail_if() { ERR+="  - $1"$'\n'; }
run() { OUT=$(cd "$T/w" && "$SCRIPT" "$@" 2>&1); RC=$?; NOTE=$(cat "$T/w/ci-results/draft-learn/${1:-x}-note.txt" 2>/dev/null); }
want_rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
want_out() { [[ "$OUT" == *"$1"* ]] || fail_if "output must say '$1' ($2)"; }
want_note() { [ "$NOTE" = "$1" ] || fail_if "title note must be '$1' ($2), got '$NOTE'"; }
lines() { local n; n=$(grep -c . "$T/m/$1" 2>/dev/null); [ "${n:-0}" = "$2" ] || fail_if "$1 must have $2 line(s) ($3), got ${n:-0}"; }
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; NOTE=""; SKIP=""; T=$(mktemp -d); export LEARN_DIR=$T/m NOW=2026-12-24T10:00Z HOME=$T; unset RESULTS_DIR
  mkdir -p "$T/w/ci/ai" "$T/w/charts/app/tests"; printf '# L\n\n## Lessons\n\n' > "$T/w/ci/ai/lessons.md"; echo ci-results/ > "$T/w/.gitignore"
  ( cd "$T/w" && git init -q . && git add -A && git commit -qm base )
  "$fn"
  if [ -n "$SKIP" ]; then SKIPN=$((SKIPN + 1)); echo "SKIP  $name ($SKIP)"
  elif [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"; echo "  Output:"; tail -15 <<<"$OUT" | sed 's/^/    | /'; fi
  rm -rf "$T"
}
R="ci/scripts/draft-learn.sh score; ci/scripts/draft-learn.sh learn   (files: see the test)"

# ================================================================== SCORE ===
# Situation: wrong arguments; a run that checked nothing (every evening). Expect: exit 2; nothing to do, empty title note.
test_nothing() {
  run; want_rc 2 "no command"; run what; want_rc 2 "unknown command"
  run score; want_rc 0 "no verdicts.txt"; want_note "" "nothing to add"; run learn; want_rc 0 "no scores"; want_note "" "nothing to add"
}
t "[score] wrong command -> exit 2; nothing checked, no scores yet -> exit 0, no note" "$R" test_nothing

# Situation: one draft checked. Expect: score saved, table written, tests of the draft kept, the cases in the title.
test_score() {
  draft 5 "$T1"; checked 5 "$SHA" GAPS; run score; want_rc 0 "saved"; want_note "cases 5 of 7" "one draft: no PR number needed"
  lines ai-draft-scores.jsonl 1 "saved"; [ -f "$T/m/ai-drafts/pr-5-$SHA/ci/generated/pr-5/app_test.yaml" ] || fail_if "the draft's tests must be kept"
  grep -q '#5 ' "$T/w/ci-results/ai-draft-check/scores.txt" || fail_if "scores.txt must hold the table"
  run score; want_rc 0 "checked again"; lines ai-draft-scores.jsonl 1 "replaced, not doubled"
}
t "[score] draft checked -> score, table, copy of its tests, cases in the title" "$R" test_score

# Situation: four drafts in one run: GAPS, one refused by the guard, one ERROR, one whose report is broken. Expect: the
# refused one is scored but not kept (its files were not allowed), ERROR has no score, the broken one is said; exit 2.
test_several() {
  draft 5 "$T1"; checked 5 "$SHA" GAPS; draft 6 "$T1"; checked 6 "$SHA" REJECTED; rm -r "$T/w/ci-results/ai-draft-check/pr-6/cases"; checked 7 "$SHA" ERROR
  checked 8 "$SHA" READY; echo '{' > "$T/w/ci-results/ai-draft-check/pr-8/cases/cases-report.json"; draft 9 "$T1"; checked 9 "$SHA" READY
  run score; want_rc 2 "one failed"; want_note "PR #5 cases 5 of 7, PR #6 cases not checked, PR #8: score NOT saved, PR #9 cases 5 of 7" "every draft said, also after the broken one"
  lines ai-draft-scores.jsonl 3 "5, 6 and 9"; ls -d "$T/m/ai-drafts/pr-6-"* > /dev/null 2>&1 && fail_if "files of a refused draft must not be kept"
  echo 'x; rm -rf / READY' > "$T/w/ci-results/ai-draft-check/verdicts.txt"; run score; want_rc 2 "odd line refused"
}
t "[score][neg] refused draft not kept, ERROR no score, broken report said, the others done" "$R" test_several

# Situation: the commit is not there (cannot be copied). Expect: said, exit 2, no half copy.
test_nocopy() {
  checked 5 "$(printf '1%.0s' $(seq 1 40))" READY; run score; want_rc 2 "no copy"; want_note "PR #5: draft NOT kept for the comparison with QA, cases 5 of 7" "said"
  [ -z "$(ls -A "$T/m/ai-drafts")" ] || fail_if "no half copy may stay"
}
t "[score][neg] draft cannot be copied -> said, no half copy" "$R" test_nocopy

# ================================================================== LEARN ===
# Situation: not approved; approved days later, when the draft commit is gone; the evening after; QA edits the tests.
# Expect: waits; then comparison + lessons once; nothing the next evening; again after the edit.
test_learn() {
  draft 5 "$T1"; checked 5 "$SHA" READY; run score; run learn; want_rc 0 "not approved is no problem"; want_out "NOT APPROVED YET" "said"; want_note "" "no noise"; lines ai-learned.txt 0 "nothing learned"
  git -C "$T/w" reflog expire --expire=now --all; git -C "$T/w" gc -q --prune=now; approve 5 "$T1" "$T2"; run learn; want_rc 0 "approved"
  want_note "PR #5 compared with QA: 2 lesson(s) suggested" "in the title"; want_out "given as text (in quotes)" "QA's added test"; want_out "case by case" "from the score"
  for f in compare-report.json compare-report.txt lessons.txt; do [ -s "$T/w/ci-results/draft-learn/pr-5/$f" ] || fail_if "$f must be kept with the build"; done
  run learn; want_rc 0 "next evening"; want_out "already compared" "said"; want_note "" "not shown twice"; [ ! -e "$T/w/ci-results/draft-learn/pr-5" ] || fail_if "no old results"
  approve 5 "$T1"; run learn; want_note "PR #5 compared with QA: 1 lesson(s) suggested" "QA edited the tests"; lines ai-learned.txt 1 "one line per PR"
  [ "$(tail -1 "$T/w/ci/ai/lessons.md")" = "" ] || fail_if "the list of lessons must never be written"
}
t "[learn] late approval, draft commit gone -> compared once; again only after an edit; list never written" "$R" test_learn

# Situation: a PR with an older and a newer draft; a second PR whose approved file is broken, a third one is fine.
# Expect: the newest draft counts; the broken one is said (exit 2, not remembered), the third is still done.
test_learn_several() {
  draft 5 "$T2"; checked 5 "$SHA" GAPS; NOW=2026-12-23T10:00Z run score; rm "$T/w/ci-results/ai-draft-check/verdicts.txt"
  draft 5 "$T1"; checked 5 "$SHA" READY; draft 6 "$T1"; checked 6 "$SHA" READY; draft 7 "$T1"; checked 7 "$SHA" BROKEN; run score
  approve 5 "$T1"; approve 6 '{it: "x'; approve 7 "$T1"; run learn; want_rc 2 "PR 6 failed"
  want_note "PR #5 compared with QA: 1 lesson(s) suggested, PR #6: comparison with QA NOT made, PR #7 compared with QA: 1 lesson(s) suggested" "all said"
  grep -q "^5 $(jq -r -s 'map(select(.pr == 5)) | last.draft' "$T/m/ai-draft-scores.jsonl") " "$T/m/ai-learned.txt" || fail_if "the newest draft of PR 5 must be compared"
  jq -e '.summary.kept == 1' "$T/w/ci-results/draft-learn/pr-5/compare-report.json" > /dev/null || fail_if "newest draft = kept"
  approve 6 "$T1"; run learn; want_rc 0 "tried again"; want_note "PR #6 compared with QA: 1 lesson(s) suggested" "only PR 6"
}
t "[learn] newest draft counts; one broken comparison said and tried again, the others done" "$R" test_learn_several

# Situation: damaged memory. Expect: exit 2 and said, files untouched.
test_damaged() {
  mkdir -p "$T/m"; echo '{"pr": 5' > "$T/m/ai-draft-scores.jsonl"; run learn; want_rc 2 "damaged"; want_note "PR #?: scores cannot be read" "said"
  draft 5 "$T1"; checked 5 "$SHA" READY; run score; want_rc 2 "score"; [ "$(cat "$T/m/ai-draft-scores.jsonl")" = '{"pr": 5' ] || fail_if "left as it is"
}
t "[learn][neg] damaged scores -> exit 2, said, left as they are" "$R" test_damaged

# ============================================================= REAL PR 66 ===
# Situation: the whole chain with the real draft of PR #66 and the tests QA approved. Expect: 8 kept, 4 added, and what QA found
# by hand (text "false", placeholder left) is suggested, or KNOWN once the list has it.
test_real() {
  local c=0d25d8a098a48600899588d169528cc155b52382 k
  git -c safe.directory='*' -C "$REPO" cat-file -e "$c^{commit}" 2>/dev/null || { SKIP="commit $c missing – git fetch fork claude/ai-tests-pr-66"; return; }
  export RESULTS_DIR=$T/r; mkdir -p "$T/r/ai-draft-check/pr-66"; echo "66 $c GAPS" > "$T/r/ai-draft-check/verdicts.txt"
  OUT=$("$SCRIPT" score 2>&1); RC=$?; want_rc 0 "score"; OUT=$("$SCRIPT" learn 2>&1); RC=$?; want_rc 0 "learn"
  want_out "kept 8 (renamed 0), changed 0, deleted 0 – QA added 4" "comparison"
  k=$(grep -cE '^(SUGGEST|KNOWN) .*(given as text|left at the chart default)' <<<"$OUT"); [ "$k" = 2 ] || fail_if "both of QA's findings expected as lessons, got $k"
}
t "[pr66-real] real draft of PR #66 -> score -> approved -> compared -> QA's two findings as lessons" "verdicts.txt: 66 0d25d8a… GAPS; draft-learn.sh score; learn" test_real

echo
echo "Draft learn tests: $PASS passed, $FAILN failed, $SKIPN skipped, $((PASS + FAILN + SKIPN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
