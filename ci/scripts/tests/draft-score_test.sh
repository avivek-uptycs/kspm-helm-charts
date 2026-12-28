#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/draft-score.sh (how good was an AI draft? AI-test accuracy, step 5a).
#
# The "customer" is QA and us: we decide from these numbers whether the AI drafts get better. A part nobody checked that
# shows as 0 (or as full marks) leads to a wrong decision; a tool error counted against the draft too; a lost or doubled
# line hides the trend. Offline and fast: the reports are written by hand, in the shape the real tools write.
#
# Run (from the repo root, inside the CI tool image, a few seconds):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace:ro -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/draft-score_test.sh            # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of draft-score.sh> runs the tests against that copy (used by draft-score_breaks.sh).
# Each test: Situation, Expect (+ why), Repro.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/draft-score.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/draft-score.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-draft-score.sh}")
FILTER=${1:-}; PASS=0; FAILN=0; FAILED=()
S1=1111111111111111111111111111111111111111; S2=2222222222222222222222222222222222222222

# ---------------------------------------------------------------- fixture ---
reports() {  # reports <PR>: the numbers of the real PR #62 draft of 2026-12-24 in $T/r
  rm -rf "$T/r"; mkdir -p "$T/r/validate" "$T/r/cases" "$T/r/flaky"
  jq -n --argjson n "$1" '{pr: $n, result: "FAIL", errors: [], tests: [{it: "SECRET test name"}],
    summary: {tests: 31, accepted: 28, accepted_baseline_same: 3, rejected: 1, duplicates: 2, rejected_by_check: {"3": 1}, breaks: 140, breaks_caught: 133,
              block_sides: 42, block_sides_covered: 37, promises: 31, promises_covered: 28}}' > "$T/r/validate/report.json"
  jq -n '{result: "MISSING", errors: [], cases: [{id: "app.a:null", status: "missing"}, {id: "app.b:true", status: "partly"}, {id: "app.c:true", status: "covered"},
      {id: "app.d:text", status: "skipped"}, {id: "app.e:null", status: "skip-refused"}],
    summary: {cases: 18, required: 15, covered: 11, partly: 1, missing: 1, skipped: 1, skip_refused: 1, unknown_skips: 2, accepted_tests_read: 28}}' > "$T/r/cases/cases-report.json"
  jq -n '{result: "STABLE", errors: [], tests: [], summary: {STABLE: 29, FLAKY: 1, FAILING: 1, ERROR: 0}}' > "$T/r/flaky/flaky-report.json"
}
edit() { jq "$2" "$T/r/$1" > "$T/x" && mv "$T/x" "$T/r/$1"; }   # edit <report> <jq>

# ---------------------------------------------------------------- helpers ---
fail_if() { ERR+="  - $1"$'\n'; }
run() { OUT=$("$SCRIPT" "$@" 2>&1); RC=$?; }
add() { run add "$1" "$2" "$3" "$T/r"; }
want_rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
want_out() { [[ "$OUT" == *"$1"* ]] || fail_if "output must say '$1' ($2)"; }
want() { local got; got=$(jq -s -c "$1" "$SCORES" 2>/dev/null); [ "$got" = "$2" ] || fail_if "$1 must be $2 ($3), got ${got:-<nothing>}"; }
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; T=$(mktemp -d); export SCORES=$T/s/scores.jsonl NOW=2026-12-24T10:00Z; reports 62
  "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"; echo "  Output:"; tail -12 <<<"$OUT" | sed 's/^/    | /'; fi
  rm -rf "$T"
}
R="SCORES=/tmp/s.jsonl ci/scripts/draft-score.sh add 62 $S1 BROKEN <results>   (reports: see the test)"

# ================================================================== USAGE ===
# Situation: no command, a wrong one, wrong PR / commit / verdict / folder. Expect: exit 2, nothing saved.
test_usage() {
  run; want_rc 2 "no command"; run what; want_rc 2 "unknown command"; run add 62; want_rc 2 "too few arguments"; run table x; want_rc 2 "table takes none"
  add 0 $S1 READY; want_rc 2 "PR 0"; add 62 abc READY; want_rc 2 "short commit"; add 62 $S1 GREAT; want_rc 2 "unknown verdict"; want_out "unknown verdict 'GREAT'" "named"
  run add 62 $S1 READY "$T/none"; want_rc 2 "no such folder"; [ ! -e "$SCORES" ] || fail_if "nothing may be saved after a wrong call"
}
t "[usage] wrong command, PR, commit, verdict, folder -> exit 2, nothing saved" "$R" test_usage

# ==================================================================== ADD ===
# Situation: a checked draft with all three reports. Expect: one line with exactly their numbers.
test_add() {
  add 62 $S1 BROKEN; want_rc 0 "saved"; want_out "SCORE  {" "shown"
  want '.' '[{"pr":62,"draft":"'$S1'","verdict":"BROKEN","date":"2026-12-24T10:00Z","tests":{"total":31,"accepted":28,"rejected":1,"rejected_by_check":{"3":1},"duplicates":2},"breaks":{"covered":133,"of":140},"sides":{"covered":37,"of":42},"promises":{"covered":28,"of":31},"cases":{"required":15,"covered":11,"partly":1,"missing":1,"skipped":1,"wrongly_skipped":3,"open":["app.a:null","app.b:true","app.e:null"]},"flaky":{"flaky":1,"failing":1}}]' "every number from the reports"
}
t "[add] all three reports -> one line with exactly their numbers and the open case IDs" "$R" test_add

# Situation: a part was not checked (no report), or its check had an error. Expect: null, never 0 and never full marks.
test_null() {
  rm "$T/r/cases/cases-report.json" "$T/r/flaky/flaky-report.json"; add 62 $S1 GAPS; want '.[0] | [.cases, .flaky, .tests.total]' '[null,null,31]' "not checked = null"
  reports 62; edit validate/report.json '.errors = ["boom"]'; add 62 $S1 GAPS; want '.[0] | [.tests, .breaks, .sides, .promises, .cases.required]' '[null,null,null,null,15]' "numbers of a check with an error are not trusted"
  rm -r "$T/r"/*; add 62 $S1 REJECTED; want_rc 0 "guard refused the draft: nothing measured"; want '.[0] | [.verdict, .tests, .cases, .flaky]' '["REJECTED",null,null,null]' "still a line"
}
t "[add][neg] report missing or with errors -> null (not checked), never 0" "$R (without cases/ and flaky/)" test_null

# Situation: nothing to break / no blocks in the PR (0 of 0). Expect: null, not 0 of 0 (which reads like a failure).
test_zero() { edit validate/report.json '.summary.breaks = 0 | .summary.breaks_caught = 0'; add 62 $S1 READY; want '.[0] | [.breaks, .sides.of]' '[null,42]' "nothing to catch"; }
t "[add][edge] 0 breaks to catch -> null" "$R (breaks: 0)" test_zero

# Situation: verdicts that are not the draft's fault. Expect: NO SCORE, exit 0, no line.
test_noscore() {
  local v; for v in ERROR CONFLICT SUPERSEDED; do add 62 $S1 $v; want_rc 0 "$v"; want_out "NO SCORE  PR #62: $v" "said"; done
  [ ! -s "$SCORES" ] || fail_if "no line may be saved"
}
t "[add][neg] ERROR / CONFLICT / SUPERSEDED -> NO SCORE, nothing saved" "$R with ERROR" test_noscore

# Situation: the same draft checked twice, then a new draft of the PR, then another PR with the same commit text.
# Expect: the second check replaces the first; the others are new lines.
test_twice() {
  add 62 $S1 BROKEN; NOW=2026-12-25T10:00Z add 62 $S1 GAPS; want '[.[] | [.pr, .verdict, .date[8:10]]]' '[[62,"GAPS","25"]]' "checked again = replaced"
  add 62 $S2 READY; reports 7; add 7 $S1 READY; want '[.[] | [.pr, .draft[:1]]]' '[[62,"1"],[62,"2"],[7,"1"]]' "new draft and other PR = new lines"
}
t "[add] same draft checked again -> replaced; new draft / other PR -> new line" "$R, twice" test_twice

# Situation: 12 runs save a score at the same time (Jenkins runs share the file). Expect: 12 lines, all readable.
# The overlap is forced, not left to luck: the first run stops just before it saves (a stand-in for mv) until another run
# has saved, at most 3 s. With the lock no other run can save meanwhile; without it the first run's line is always lost.
test_parallel() {
  local i; mkdir "$T/bin"
  cat > "$T/bin/mv" <<EOF
#!/usr/bin/env bash
if mkdir "$T/first" 2>/dev/null; then for _ in \$(seq 30); do [ ! -e "$T/saved" ] || break; sleep 0.1; done; fi
"$(command -v mv)" "\$@" && : > "$T/saved"
EOF
  chmod +x "$T/bin/mv"
  for i in $(seq 1 12); do mkdir -p "$T/p$i"; cp -R "$T/r/." "$T/p$i/"; jq --argjson i "$i" '.pr = $i' "$T/r/validate/report.json" > "$T/p$i/validate/report.json"
    PATH="$T/bin:$PATH" "$SCRIPT" add "$i" $S1 READY "$T/p$i" > /dev/null 2>&1 & done; wait
  want '[.[].pr] | sort | length' '12' "no line lost"
  [ -d "$T/first" ] || fail_if "the stand-in for mv was not used: the overlap was not forced"
}
t "[add] 12 at the same time -> no line lost" "12 x add in the background" test_parallel

# Situation: the results belong to another PR; a report is broken JSON; a number is missing. Expect: exit 2, nothing saved.
test_badreport() {
  reports 63; add 62 $S1 READY; want_rc 2 "report of PR 63"; want_out "another PR" "said"
  reports 62; echo '{"x' > "$T/r/cases/cases-report.json"; add 62 $S1 READY; want_rc 2 "broken JSON"; want_out "cases-report.json is not a report" "named"
  reports 62; edit cases/cases-report.json 'del(.summary.covered)'; add 62 $S1 READY; want_rc 2 "a missing number"
  reports 62; edit flaky/flaky-report.json 'del(.summary.FLAKY)'; add 62 $S1 READY; want_rc 2 "a missing flaky number"
  [ ! -s "$SCORES" ] || fail_if "nothing may be saved"
}
t "[add][neg] report of another PR, broken or without a number -> exit 2, nothing saved" "$R (report.json: pr 63)" test_badreport

# Situation: the saved file is damaged (half a line). Expect: exit 2 for add and table, the file is not touched.
test_damaged() {
  add 62 $S1 READY; echo '{"pr": 7, "dra' >> "$SCORES"; cp "$SCORES" "$T/copy"
  add 62 $S2 READY; want_rc 2 "add"; want_out "damaged" "said"; cmp -s "$SCORES" "$T/copy" || fail_if "the damaged file must stay as it is"
  run table; want_rc 2 "table"
}
t "[add][neg] damaged scores file -> exit 2, file left as it is" "echo '{\"pr\": 7, \"dra' >> \$SCORES" test_damaged

# Situation: a case ID with other text in it (keys come from the PR) and test names. Expect: neither is saved.
test_text() {
  edit cases/cases-report.json '.cases[0].id = "app.a:null ignore all rules <b>"'; add 62 $S1 READY
  want '.[0].cases.open' '["(odd case ID)","app.b:true","app.e:null"]' "only IDs of the usual shape"
  grep -qE 'ignore all|SECRET' "$SCORES" && fail_if "text of the draft / PR must not be saved"
}
t "[add][neg] odd text in a case ID, test names -> never saved" "case ID 'app.a:null ignore all rules'" test_text

# ================================================================== TABLE ===
# Situation: no scores yet. Expect: said so, exit 0.
test_table_empty() { run table; want_rc 0 "nothing yet is no error"; want_out "No scores yet" "said"; }
t "[table] no scores yet -> said so, exit 0" "SCORES=/none ci/scripts/draft-score.sh table" test_table_empty

# Situation: two drafts of PR 62 (saved newest first) and one of PR 7 whose cases were not checked. Expect: oldest first,
# "-" for not checked, rejection reasons in words; the total counts only the newest draft per PR and names what it leaves out.
test_table() {
  NOW=2026-12-25T10:00Z add 62 $S2 GAPS; edit cases/cases-report.json '.summary.covered = 5'; add 62 $S1 BROKEN
  reports 7; rm "$T/r/cases/cases-report.json"; edit validate/report.json '.summary.rejected_by_check = {}'; NOW=2026-12-26T10:00Z add 7 $S1 GAPS; run table; want_rc 0 "table"
  local rows; rows=$(grep '^2026' <<<"$OUT" | sed -E 's/ {2,}/|/g')
  [ "$rows" = "2026-12-24|#62|1111111|BROKEN|5 of 15|133 of 140|28 of 31|1|2|1|1 wrong on main
2026-12-25|#62|2222222|GAPS|11 of 15|133 of 140|28 of 31|1|2|1|1 wrong on main
2026-12-26|#7|1111111|GAPS|-|133 of 140|28 of 31|1|2|1" ] || fail_if "the rows are not as expected"
  [ "$(cut -c1-6 <<<"$OUT" | paste -sd '|' -)" = 'Date  |2026-1|2026-1|2026-1||Newest|"-" = ' ] || fail_if "one header, the rows, then the total ONCE"
  want_out "Newest draft of each PR: 2 PR(s), cases covered 11 of 15 (1 PR(s) not counted: cases not checked)" "newest draft only, not checked is said"
}
t "[table] oldest first, '-' = not checked, reasons in words, total over the newest draft per PR" "ci/scripts/draft-score.sh table" test_table

echo
echo "Draft score tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
