#!/usr/bin/env bash
# =============================================================================
# draft-learn.sh – what Jenkins (Helm-AI-draft-check) runs so that the AI drafts get better (AI-test accuracy, step 5d).
# It only calls the tools of steps 5a-5c and remembers what is done. It never changes a verdict, never writes
# ci/ai/lessons.md, needs no network and no credential.
#
# Usage (repo root = a fresh checkout of helm-automation, in the CI tool image):
#   ci/scripts/draft-learn.sh score    after ai-draft-check.sh: save the score of every draft of verdicts.txt
#       (draft-score.sh) and a copy of its tests, so that a draft branch deleted later is no problem
#   ci/scripts/draft-learn.sh learn    for the newest draft of every PR: did QA approve its tests (draft-compare.sh)?
#       yes -> comparison + suggested lessons (lessons.sh), once per approved content; no -> looked at again next time
# Env: LEARN_DIR (default .cache/ai-learn; the job: the shared memory folder outside the workspace) with
#        ai-draft-scores.jsonl · ai-drafts/pr-<N>-<draft commit>/ · ai-learned.txt ("<N> <draft commit> <approved id> <date>")
#      RESULTS_DIR (default ci-results): ai-draft-check/verdicts.txt is read;
#        written: ai-draft-check/scores.txt (the table) · draft-learn/pr-<N>/{compare-report.json,.txt,lessons.txt} ·
#        draft-learn/<score|learn>-note.txt (a few words for the build title; also when something failed)
#      NOW (tests: the date) · SCORE_TOOL / COMPARE_TOOL / LESSONS_TOOL (tests: stand-ins)
# Exit: 0 done / nothing to do · 2 something could not be saved or compared (the others are done; it is tried again).
# Needs: bash, git, jq, yq, flock (the CI tool image).
# =============================================================================
set -uo pipefail
die() { echo "ERROR: $*" >&2; exit 2; }
usage() { sed -n '/^# Usage/,/^# Env/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
[ $# = 1 ] || usage
case $1 in score|learn) CMD=$1 ;; *) usage ;; esac
REPO=$(pwd); HERE=$(cd "$(dirname "$0")" && pwd)
abs() { case $1 in /*) echo "$1" ;; *) echo "$REPO/$1" ;; esac; }
DIR=$(abs "${LEARN_DIR:-.cache/ai-learn}"); RD=$(abs "${RESULTS_DIR:-ci-results}")
SCORE_TOOL=${SCORE_TOOL:-$HERE/draft-score.sh}; COMPARE_TOOL=${COMPARE_TOOL:-$HERE/draft-compare.sh}; LESSONS_TOOL=${LESSONS_TOOL:-$HERE/lessons.sh}
export SCORES=$DIR/ai-draft-scores.jsonl
COPIES=$DIR/ai-drafts; LEARNED=$DIR/ai-learned.txt; OUT=$RD/draft-learn; NOTE=$OUT/$CMD-note.txt
NOW=${NOW:-$(date -u +%Y-%m-%dT%H:%MZ)}; export NOW
mkdir -p "$DIR" "$COPIES" "$OUT" || die "cannot write $DIR or $OUT"
notes=(); bad=0
fail() { echo "ERROR: PR #$1: $2" >&2; notes+=("PR #$1: $3"); bad=1; }
finish() { local IFS=';'; [ ${#notes[@]} = 0 ] && : > "$NOTE" || sed 's/;/, /g' <<<"${notes[*]}" | cut -c1-200 > "$NOTE"; cat "$NOTE"; exit $((bad * 2)); }

# keep <N> <sha>: the draft's test files (our guard allowed them) -> $COPIES/pr-<N>-<sha>, complete or not at all
keep() {
  local to=$COPIES/pr-$1-$2 t
  [ ! -d "$to" ] || return 0
  t=$(mktemp -d "$COPIES/.new.XXXXXX") || return 1
  if git -c safe.directory='*' archive "$2" "ci/generated/pr-$1" | tar -x -C "$t" && ls "$t/ci/generated/pr-$1/"*_test.yaml > /dev/null 2>&1 && mv -T "$t" "$to" 2>/dev/null; then return 0; fi
  rm -rf "$t"; [ -d "$to" ]      # another run may have been quicker
}

score() {
  local n sha v o c many
  [ -s "$RD/ai-draft-check/verdicts.txt" ] || { echo "no draft was checked: nothing to score"; finish; }
  many=$(grep -c . "$RD/ai-draft-check/verdicts.txt")
  while read -r n sha v; do
    [[ "$n $sha $v" =~ ^[1-9][0-9]{0,5}\ [0-9a-f]{40}\ [A-Z]+$ ]] || { fail "?" "unexpected line in verdicts.txt" "score NOT saved"; continue; }
    o=$("$SCORE_TOOL" add "$n" "$sha" "$v" "$RD/ai-draft-check/pr-$n" 2>&1) || { fail "$n" "$o" "score NOT saved"; continue; }
    echo "$o"; [[ "$o" == "SCORE  "* ]] || continue
    case $v in READY|GAPS|BROKEN) keep "$n" "$sha" || fail "$n" "could not keep a copy of draft ${sha:0:7}" "draft NOT kept for the comparison with QA" ;; esac
    c=$(sed 's/^SCORE  //' <<<"$o" | jq -r 'if .cases == null then "cases not checked" else "cases \(.cases.covered) of \(.cases.required)" end') || c="cases ?"
    [ "$many" = 1 ] && notes+=("$c") || notes+=("PR #$n $c")
  done < "$RD/ai-draft-check/verdicts.txt"
  "$SCORE_TOOL" table > "$RD/ai-draft-check/scores.txt" 2>&1 || { bad=1; notes+=("score table NOT made"); }
  cat "$RD/ai-draft-check/scores.txt"; finish
}

remember() {   # remember <N> <sha> <id>: one line per PR
  ( flock -w 60 9 || exit 1; : >> "$LEARNED"
    { awk -v n="$1" '$1 != n' "$LEARNED"; echo "$1 $2 $3 $NOW"; } > "$LEARNED.tmp" && mv -f "$LEARNED.tmp" "$LEARNED" ) 9> "$LEARNED.lock"
}
learn() {
  local n sha d rc id k list
  [ -s "$SCORES" ] || { echo "no scores yet: nothing to learn"; finish; }
  list=$(jq -r -s '[.[] | select(.verdict | IN("READY", "GAPS", "BROKEN"))] | sort_by(.date) | group_by(.pr) | map(last) | .[] | "\(.pr) \(.draft)"' "$SCORES") \
    || { fail "?" "$SCORES cannot be read" "scores cannot be read"; finish; }
  while read -r n sha; do
    [ -n "$n" ] || continue
    d=$COPIES/pr-$n-$sha
    [ -d "$d" ] || { echo "PR #$n: no copy of draft ${sha:0:7}: cannot be compared"; continue; }
    rm -rf "${OUT:?}/pr-$n"
    COMPARE_OUT=$OUT/pr-$n "$COMPARE_TOOL" "$n" "$d" "$REPO" > "$OUT/compare.log" 2>&1; rc=$?
    if [ $rc = 3 ]; then tail -1 "$OUT/compare.log"; continue; fi
    id=$(jq -r '.approved_id // ""' "$OUT/pr-$n/compare-report.json" 2>/dev/null)
    if [ $rc != 0 ] || ! [[ "$id" =~ ^[0-9a-f]{40}$ ]]; then rm -rf "${OUT:?}/pr-$n"; fail "$n" "$(tail -1 "$OUT/compare.log")" "comparison with QA NOT made"; continue; fi
    if grep -q "^$n $sha $id " "$LEARNED" 2>/dev/null; then rm -rf "${OUT:?}/pr-$n"; echo "PR #$n: already compared"; continue; fi
    cat "$OUT/compare.log"
    if ! COMPARE=$OUT/pr-$n/compare-report.json "$LESSONS_TOOL" suggest "$n" > "$OUT/pr-$n/lessons.txt" 2>&1; then
      fail "$n" "$(tail -1 "$OUT/pr-$n/lessons.txt")" "lessons NOT suggested"; continue; fi
    cat "$OUT/pr-$n/lessons.txt"
    remember "$n" "$sha" "$id" || { fail "$n" "cannot write $LEARNED" "comparison NOT remembered"; continue; }
    k=$(grep -c '^SUGGEST  ' "$OUT/pr-$n/lessons.txt")
    notes+=("PR #$n compared with QA: $k lesson(s) suggested")
  done <<<"$list"
  rm -f "$OUT/compare.log"; finish
}
$CMD
