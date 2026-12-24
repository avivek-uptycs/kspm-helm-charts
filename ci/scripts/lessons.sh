#!/usr/bin/env bash
# =============================================================================
# lessons.sh – what should the next AI draft do better? (AI-test accuracy, step 5c.) Turns the numbers of one PR into
# suggested lessons, and checks the list of lessons the agent reads (ci/ai/lessons.md). It never writes that list:
# a person picks the lines and commits them.
#
# Usage (repo root, in the CI tool image):
#   ci/scripts/lessons.sh suggest <N>    lessons from PR N's newest score in $SCORES (draft-score.sh) and from $COMPARE
#   ci/scripts/lessons.sh check          is $LESSONS in order?
# Env: SCORES (default .cache/ai-draft-check/scores.jsonl) · COMPARE (compare-report.json of draft-compare.sh; optional)
#      LESSONS (default ci/ai/lessons.md)
#
# suggest prints per lesson:  SUGGEST "- PR #<N>: ..." (ready to copy)  or  KNOWN (the list has it already; when another PR
#   taught it: "seen again"; a draft written after the lesson was added proves that it does not help).
#   The sentences are fixed and written here. From the PR only the NAME of a setting is used, and only when it looks like one
#   (letters, digits, . _ -): text of a PR must never become an instruction for the agent.
# Exit: 0 done / list in order · 1 check: list not in order · 2 usage, nothing known about PR N, unreadable input.
# Needs: bash, jq (the CI tool image).
# =============================================================================
set -uo pipefail
MAX=20; MAXLEN=200
die() { echo "ERROR: $*" >&2; exit 2; }
usage() { sed -n '/^# Usage/,/^#      LESSONS/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
command -v jq > /dev/null || die "jq not found – run inside the CI tool image"
SCORES=${SCORES:-.cache/ai-draft-check/scores.jsonl}; COMPARE=${COMPARE:-}; LESSONS=${LESSONS:-ci/ai/lessons.md}

# same <lesson>: what makes two lessons the same: not the PR, the example, capitals or the full stop
same() { sed -E 's/^- PR #[0-9]+: //; s/, for example `[^`]*`//; s/[[:space:].]+$//' <<<"$1" | tr '[:upper:]' '[:lower:]'; }
list() { awk 'f && NF; /^## Lessons$/ {f = 1}' "$LESSONS"; }

check() {
  [ $# = 0 ] || usage
  [ -f "$LESSONS" ] || die "$LESSONS not found"
  local l k n=0 bad=0; declare -A seen=()
  no() { echo "WRONG  $1"; bad=1; }
  [ "$(grep -c '^## Lessons$' "$LESSONS")" = 1 ] || no "exactly one line '## Lessons' expected"
  grep -qE '^[[:space:]]*- PR #' <(sed '/^## Lessons$/,$d' "$LESSONS") && no "a lesson stands above '## Lessons'"
  while IFS= read -r l; do
    [[ "$l" =~ ^-\ PR\ #[1-9][0-9]*:\ [^[:space:]] ]] || { no "not '- PR #<N>: <what to do>': ${l:0:80}"; continue; }
    n=$((n + 1)); [ ${#l} -le $MAXLEN ] || no "longer than $MAXLEN characters: ${l:0:80}…"
    k=$(same "$l"); [ -z "${seen[$k]:-}" ] || no "twice: ${l:0:80}"; seen[$k]=1
  done < <(list)
  [ $n -le $MAX ] || no "$n lessons, at most $MAX – a long list is not read; delete the ones that are now a check in code"
  [ $bad = 0 ] && echo "OK  $LESSONS: $n lesson(s)"; return $bad
}

suggest() {
  [ $# = 1 ] || usage
  local n=$1 score=null cmp=null out l why k old have
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || die "PR number expected, got '$n'"
  [ -f "$LESSONS" ] || die "$LESSONS not found"
  if [ -s "$SCORES" ]; then
    score=$(jq -c -s --argjson n "$n" '[.[] | select(.pr == $n)] | sort_by(.date) | last' "$SCORES" 2>/dev/null) || die "$SCORES is damaged"; fi
  if [ -n "$COMPARE" ]; then
    cmp=$(jq -c . "$COMPARE" 2>/dev/null) && [ -n "$cmp" ] || die "cannot read $COMPARE"
    jq -e --argjson n "$n" '.pr == $n and (.tests | type == "array")' > /dev/null 2>&1 <<<"$cmp" || die "$COMPARE is not the comparison of PR #$n"; fi
  [ "$score$cmp" != nullnull ] || die "nothing known about PR #$n (no score in $SCORES, no COMPARE)"
  out=$(printf '%s\n%s\n' "$score" "$cmp" | jq -r -s '
    def eg: [.[] | select(type == "string" and length <= 80 and test("^[A-Za-z0-9_][A-Za-z0-9_.-]*\\z"))] | unique | if . == [] then "" else ", for example `\(.[0])`" end;
    def value: "Work out the expected value from the template of the PR, with exactly the values and the profile of the test";
    def on($n; $lesson; $why): if ($n // 0) > 0 then [$lesson, "\($n) \($why)"] else empty end;
    .[0] as $s | (.[1].tests // []) as $t | ($s.tests.rejected_by_check // {}) as $r
    | def diff($p): [$t[] | select(.status == "CHANGED" and (.differs | index([$p]) != null))];
      def new($k): [$t[] | select(.status == "ADDED") | .news[]? | select(.kind == $k) | .key];
      def tests($k): [$t[] | select(.status == "ADDED" and any(.news[]?; .kind == $k))] | length;
    [ on($r["1"]; "Follow the test format: only templates that exist, exactly one `[spec <kind> <n>]` tag per test, no skipped test"; "test(s) rejected: format"),
      on($r["2"]; value; "test(s) rejected: wrong on the PR code"),
      on($r["3"]; "Use `[baseline-same]` only when main renders the same with the same values, profile and template; else leave it out"; "test(s) rejected: wrong on main"),
      on($r["5"]; "Check what the changed template lines render, not the output next to them"; "test(s) rejected: no break caught"),
      on($s.tests.duplicates; "Cases with the same values and templates belong into one test that names all their case IDs, not into several"; "duplicate test(s)"),
      on($s.cases.missing; "Before the push, go through the checklist case by case: each needs a test or a reason to leave it out"; "case(s) without a test"),
      on($s.cases.partly; "Test every template a case names, not only the first one"; "case(s) only partly tested"),
      on($s.cases.wrongly_skipped; "Leave a case out only with its exact case ID and a real reason, and never a case marked as a question"; "case(s) wrongly left out"),
      on($s.flaky.flaky; "Never check random or time-based output such as generated passwords, certificates or dates"; "flaky test(s)"),
      on(diff("expected value") | length; value; "expected value(s) corrected by QA"),
      on(diff("settings") | length; "Set exactly the values the case asks for, with the right type" + (diff("settings") | map(.settings[]?) | eg); "test(s) with settings corrected by QA"),
      on(diff("templates") | length; "Name the template in which the change really shows"; "test(s) with templates corrected by QA"),
      on(diff("checks added") | length; "Check everything the change does in a template, not only one value"; "test(s) got more checks from QA"),
      on(diff("checks removed") | length; "Leave out checks that do not belong to the spec line of the test"; "test(s) lost checks"),
      on(diff("environment") | length; "Set release, namespace, capabilities and document only as the template needs them"; "test(s) with another environment"),
      on([$t[] | select(.status == "DELETED")] | length; "Write no test that only repeats another one or checks what the PR does not change"; "test(s) deleted by QA"),
      ( {default: "left at the chart default", text: "given as text (in quotes)", empty: "given as empty text", "null": "set to null", boolean: "set to true and to false",
         number: "given as a number", list: "with a filled list", map: "with a filled map", "empty list": "with an empty list", "empty map": "with an empty map"}
        | to_entries[] | .key as $k | on(tests($k); "Also test a setting \(.value)" + (new($k) | eg); "added test(s) with it, the draft had none")),
      on([$t[] | select(.status == "ADDED" and (.news // []) == [])] | length; "Also test combinations of settings and other templates, not only one setting at a time"; "added test(s) with settings the draft knew") ]
    | group_by(.[0]) | map([.[0][0], (map(.[1]) | join("; "))]) | .[] | @tsv') || die "cannot read the numbers of PR #$n"
  if [ -z "$out" ]; then echo "NOTHING TO LEARN  PR #$n: no mistakes known"; return 0; fi
  have=$(list | grep -c .); local new=0
  while IFS=$'\t' read -r l why; do
    k=$(same "- PR #$n: $l"); old=""
    while IFS= read -r o; do [ "$(same "$o")" = "$k" ] && old=$o; done < <(list)
    if [ -z "$old" ]; then new=$((new + 1)); echo "SUGGEST  - PR #$n: $l"
    elif [[ "$old" == "- PR #$n: "* ]]; then echo "KNOWN    $old"
    else echo "KNOWN    $old"; echo "         seen again in PR #$n. If that draft was written after this lesson was added, the lesson does not help: make it a check in code"; fi
    echo "         why: $why"
  done <<<"$out"
  echo; echo "$new new lesson(s) suggested; $LESSONS has $have of $MAX. Copy only the lines that help EVERY future PR, then commit."
  [ $((have + new)) -le $MAX ] || echo "Not all of them fit: delete old lessons first."
}

[ $# -ge 1 ] || usage
cmd=$1; shift
case $cmd in suggest) suggest "$@" ;; check) check "$@" ;; *) usage ;; esac
