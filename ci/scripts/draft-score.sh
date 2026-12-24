#!/usr/bin/env bash
# =============================================================================
# draft-score.sh – how good was an AI draft? (AI-test accuracy, step 5a.) One line per checked draft, made only from the
# numbers ai-draft-check.sh already wrote, so we can see whether drafts get better. It NEVER changes a verdict.
#
# Usage (repo root, in the CI tool image):
#   ci/scripts/draft-score.sh add <N> <draft commit, 40 hex> <verdict> <results>   save the score of PR N's draft in $SCORES;
#       <results> = ci-results/ai-draft-check/pr-<N> (validate/report.json, cases/cases-report.json, flaky/flaky-report.json)
#   ci/scripts/draft-score.sh table        print $SCORES as a table (oldest first) + the total over the newest draft per PR
# Env: SCORES (default .cache/ai-draft-check/scores.jsonl) · NOW (tests: the date to write)
#
# What is saved: pr, draft, verdict, date, tests {total, accepted, rejected, rejected_by_check, duplicates}, breaks / block
#   sides / promises {covered, of}, cases {required, covered, partly, missing, skipped, wrongly_skipped, open: [case IDs]},
#   flaky {flaky, failing}.
#   - a part that was not checked, or whose check had an error, is null ("not checked"), never 0
#   - ERROR, CONFLICT and SUPERSEDED get no score: they say nothing about the draft ("NO SCORE", exit 0)
#   - the same draft commit checked again replaces its line; another commit of the same PR is a new line
#   - only numbers, our own words and case IDs of the usual shape are saved, never test names or other text of the draft / PR
# Exit: 0 done · 2 usage, unreadable results or a damaged $SCORES (which is then left as it is).
# Needs: bash, jq, flock (the CI tool image).
# =============================================================================
set -uo pipefail
die() { echo "ERROR: $*" >&2; exit 2; }
usage() { sed -n '/^# Usage/,/^# Env/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
for t in jq flock; do command -v $t > /dev/null || die "$t not found – run inside the CI tool image"; done
SCORES=${SCORES:-.cache/ai-draft-check/scores.jsonl}

# valid: every line of $SCORES is a score (a half-written or hand-edited file must not be read as "few drafts")
valid() { jq -e -n -R '[inputs | (try fromjson catch null) | (type == "object" and (.pr | type == "number") and (.draft | type == "string") and (.date | type == "string"))] | all' "$SCORES" > /dev/null 2>&1; }

add() {
  [ $# = 4 ] || usage
  local n=$1 sha=$2 verdict=$3 d=$4 f line
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || die "PR number expected, got '$n'"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "40-hex draft commit expected, got '$sha'"
  case $verdict in
    READY|GAPS|BROKEN|REJECTED) ;;
    ERROR|CONFLICT|SUPERSEDED) echo "NO SCORE  PR #$n: $verdict says nothing about the draft"; return 0 ;;
    *) die "unknown verdict '$verdict'" ;;
  esac
  [ -d "$d" ] || die "results folder $d not found"
  local parts=()
  for f in validate/report.json cases/cases-report.json flaky/flaky-report.json; do
    if [ -f "$d/$f" ]; then
      jq -e '(.summary | type == "object") and (.errors | type == "array")' "$d/$f" > /dev/null 2>&1 || die "$d/$f is not a report"
      parts+=("$(jq -c . "$d/$f" | jq -c '{pr, errors: (.errors | length), summary, cases: [.cases[]? | {id, status}]}')")
    else parts+=(null); fi
  done
  line=$(printf '%s\n' "${parts[@]}" | jq -c -s --argjson n "$n" --arg sha "$sha" --arg v "$verdict" --arg now "${NOW:-$(date -u +%Y-%m-%dT%H:%MZ)}" '
    def usable: if . == null or .errors > 0 then null else . end;
    def of($a; $b): if $b == 0 then null else {covered: $a, of: $b} end;
    if .[0] != null and .[0].pr != $n then error("report of another PR") else . end
    | (.[0] | usable) as $t | (.[1] | usable) as $c | (.[2] | usable) as $f
    | {pr: $n, draft: $sha, verdict: $v, date: $now,
       tests: (if $t == null then null else ($t.summary | {total: .tests, accepted, rejected, rejected_by_check, duplicates}) end),
       breaks: (if $t == null then null else ($t.summary | of(.breaks_caught; .breaks)) end),
       sides: (if $t == null then null else ($t.summary | of(.block_sides_covered; .block_sides)) end),
       promises: (if $t == null then null else ($t.summary | of(.promises_covered; .promises)) end),
       cases: (if $c == null then null else ($c.summary | {required, covered, partly, missing, skipped, wrongly_skipped: (.skip_refused + .unknown_skips)})
         + {open: [$c.cases[] | select(.status | IN("missing", "partly", "skip-refused")) | .id
                   | if test("^[a-z0-9-]+\\.[A-Za-z0-9_.-]+:[a-z0-9-]+$") then . else "(odd case ID)" end]} end),
       flaky: (if $f == null then null else ($f.summary | {flaky: .FLAKY, failing: .FAILING}) end)}
    | if ([.tests, .cases, .flaky | select(. != null) | to_entries[] | select(.key | IN("open", "rejected_by_check") | not) | .value]
          | all(type == "number" and . >= 0)) then . else error("numbers missing in a report") end' 2>&1) \
    || die "PR #$n: score not made: $(head -1 <<<"$line")"
  mkdir -p "$(dirname "$SCORES")" && : >> "$SCORES" || die "cannot write $SCORES"
  ( flock -w 60 9 || die "$SCORES is locked for more than 60 s"
    valid || die "$SCORES is damaged – not changed; look at it by hand"
    { jq -c --argjson n "$n" --arg s "$sha" 'select((.pr == $n and .draft == $s) | not)' "$SCORES" && printf '%s\n' "$line"; } > "$SCORES.tmp" \
      && mv -f "$SCORES.tmp" "$SCORES" || die "cannot write $SCORES" ) 9> "$SCORES.lock" || exit 2
  echo "SCORE  $line"
}

table() {
  [ $# = 0 ] || usage
  if [ ! -s "$SCORES" ]; then echo "No scores yet ($SCORES)"; return 0; fi
  valid || die "$SCORES is damaged – look at it by hand"
  jq -r -s '
    def frac: if . == null then "-" else "\(.covered) of \(.of)" end;
    def why: {"1": "format", "2": "fails on the PR", "3": "wrong on main", "5": "catches no break"}[.] // "check \(.)";
    def pad($n): . + (" " * ([$n - length, 1] | max));
    sort_by(.date, .pr) as $s
    | ((["Date", "PR", "Draft", "Result", "Cases", "Breaks", "Accepted", "Rejected", "Duplicates", "Flaky", "Why rejected"],
       ($s[] | [.date[:10], "#\(.pr)", .draft[:7], .verdict,
          (.cases | if . == null then "-" else "\(.covered) of \(.required)" end), (.breaks | frac),
          (.tests | if . == null then "-" else "\(.accepted) of \(.total)" end),
          (.tests.rejected // "-" | tostring), (.tests.duplicates // "-" | tostring), (.flaky.flaky // "-" | tostring),
          (.tests.rejected_by_check // {} | to_entries | map("\(.value) \(.key | why)") | join(", "))]))
      | [(.[0] | pad(12)), (.[1] | pad(7)), (.[2] | pad(9)), (.[3] | pad(10)), (.[4] | pad(10)), (.[5] | pad(12)), (.[6] | pad(10)),
         (.[7] | pad(10)), (.[8] | pad(12)), (.[9] | pad(7)), .[10]] | join("") | sub(" +$"; "")),
    "",
    ($s | group_by(.pr) | map(last)) as $l | [$l[] | select(.cases != null)] as $c
    | "Newest draft of each PR: \($l | length) PR(s), cases covered \([$c[].cases.covered] | add // 0) of \([$c[].cases.required] | add // 0)"
      + (if ($c | length) < ($l | length) then " (\(($l | length) - ($c | length)) PR(s) not counted: cases not checked)" else "" end),
    "\"-\" = not checked. The checklist can grow between two drafts, so compare \"x of y\", not only x."' "$SCORES" || die "cannot read $SCORES"
}

[ $# -ge 1 ] || usage
cmd=$1; shift
case $cmd in add) add "$@" ;; table) table "$@" ;; *) usage ;; esac
