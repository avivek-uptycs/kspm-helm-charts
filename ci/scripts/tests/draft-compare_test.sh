#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/draft-compare.sh (what did QA do with Claude's draft? AI-test accuracy, step 5b).
#
# The "customer" is the next AI draft: lessons are made from this comparison. A test QA had to add that is not reported is
# a lesson lost; a test called CHANGED only because it was renamed or reordered teaches nonsense; a draft compared with
# itself (nobody reviewed it) would look perfect. Tests are compared by what they do, never by name.
#
# Offline and fast: small suites written by hand (chart app). Plus the REAL PR #66 (Claude's draft commit from git + the
# approved tests in this repo; skipped when the commit is missing).
#
# Run (from the repo root, inside the CI tool image, a few seconds):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace:ro -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/draft-compare_test.sh            # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of draft-compare.sh> runs the tests against that copy (used by draft-compare_breaks.sh).
# Each test: Situation, Expect (+ why), Repro.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/draft-compare.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/draft-compare.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-draft-compare.sh}")
export COMPARE_LIB=$REPO/ci/scripts/lib
FILTER=${1:-}; PASS=0; FAILN=0; SKIPN=0; FAILED=()

# ---------------------------------------------------------------- fixture ---
suite() {  # suite <file> <header line> <test (YAML flow map)>...
  local f=$1 h=$2; shift 2; mkdir -p "$(dirname "$f")"
  { echo "$h"; printf 'suite: s\ntemplates: [templates/cm.yaml]\ntests:\n'; [ $# = 0 ] || printf '  - %s\n' "$@"; } > "$f"
}
draft() { suite "$T/d/ci/generated/pr-5/app_test.yaml" "# AI DRAFT – REVIEW BEFORE COMMITTING" "$@"; }
appr() { suite "$T/a/ci/generated/pr-5/app_test.yaml" "# REVIEWED 2026-12-24 qa" "$@"; }
T1='{it: one, set: {p: true}, asserts: [{equal: {path: data.x, value: "1"}}, {exists: {path: data.y}}]}'
T2='{it: two, set: {p: false}, asserts: [{notExists: {path: data.x}}]}'

# ---------------------------------------------------------------- helpers ---
fail_if() { ERR+="  - $1"$'\n'; }
run() { OUT=$(COMPARE_OUT="$T/out" "$SCRIPT" "${1:-5}" "${2:-$T/d}" "${3:-$T/a}" 2>&1); RC=$?; J=$(cat "$T/out/compare-report.json" 2>/dev/null || echo '{}'); }
want_rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
want_out() { [[ "$OUT" == *"$1"* ]] || fail_if "output must say '$1' ($2)"; }
want() { local got; got=$(jq -c "$1" <<<"$J" 2>/dev/null); [ "$got" = "$2" ] || fail_if "$1 must be $2 ($3), got ${got:-<no json>}"; }
ST='[.tests[] | [.test, .status]]'
one() { appr "$1"; run; want '[.tests[] | [.status, .differs, .settings]]' "$2" "$3"; }   # draft = T1, approved = <test>
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; SKIP=""; J='{}'; T=$(mktemp -d); mkdir -p "$T/d" "$T/a/charts/app/tests"
  "$fn"
  if [ -n "$SKIP" ]; then SKIPN=$((SKIPN + 1)); echo "SKIP  $name ($SKIP)"
  elif [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"; echo "  Output:"; tail -15 <<<"$OUT" | sed 's/^/    | /'; fi
  rm -rf "$T"
}
R="ci/scripts/draft-compare.sh 5 <draft dir> <approved dir>   (suites: see the test)"

# ================================================================== USAGE ===
# Situation: wrong arguments, missing folders, no draft tests, a suite that cannot be read. Expect: exit 2, named.
test_usage() {
  OUT=$("$SCRIPT" 5 "$T/d" 2>&1); [ $? = 2 ] || fail_if "2 arguments must exit 2"
  run x; want_rc 2 "no PR number"; run 5 "$T/none"; want_rc 2 "no draft folder"; run 5 "$T/d" "$T/none"; want_rc 2 "no approved folder"
  appr "$T1"; run; want_rc 2 "no draft tests"; want_out "no draft tests" "said"
  draft; run; want_rc 2 "a draft without a test"; want_out "cannot read the tests" "said"
  draft "$T1"; echo '  - {it: "x' >> "$T/a/ci/generated/pr-5/app_test.yaml"; run; want_rc 2 "broken YAML"; want_out "a/ci/generated/pr-5/app_test.yaml" "named"
}
t "[usage] wrong arguments, no draft, suite without tests or broken -> exit 2" "$R" test_usage

# Situation: nothing approved yet; or the approved file is still the unreviewed draft. Expect: exit 3 and no report –
# the draft compared with itself would be "all kept".
test_not_approved() {
  draft "$T1"; run; want_rc 3 "no approved tests"; want_out "NOT APPROVED YET" "said"
  cp -R "$T/d/ci" "$T/a/"; run; want_rc 3 "not reviewed"; want_out "has no '# REVIEWED' line" "why"; 
  sed -i '1a # REVIEWED 2026-12-24 qa' "$T/a/ci/generated/pr-5/app_test.yaml"; run; want_rc 3 "half reviewed: approved-tests.sh does not count it either"; want_out "still marked REVIEW BEFORE COMMITTING" "why"
  [ ! -e "$T/out" ] || fail_if "no report may be written"
}
t "[usage][neg] not approved, or no '# REVIEWED' line -> exit 3, no report" "$R (approved = the draft itself)" test_not_approved

# =================================================================== KEPT ===
# Situation: QA renamed a test, changed the order, wrote settings as a.b instead of nested, moved values into a values file.
# Expect: all KEPT (they do the same); the new name is shown; nothing CHANGED.
test_kept() {
  draft "$T1" "$T2" '{it: three, set: {a: {b: 1}}, asserts: [{exists: {path: z}}]}'
  echo 'p: false' > "$T/a/charts/app/tests/v.yaml"
  appr '{it: two better, values: [v.yaml], asserts: [{notExists: {path: data.x}}]}' '{it: three, set: {a.b: 1}, asserts: [{exists: {path: z}}]}' \
       '{it: one, set: {p: true}, asserts: [{exists: {path: data.y}}, {equal: {path: data.x, value: "1"}}]}'
  run; want_rc 0 "compared"; want "$ST" '[["one","KEPT"],["two","KEPT"],["three","KEPT"]]' "same meaning"
  want '[.tests[].renamed_to]' '[null,"two better",null]' "new name shown"; want '.summary' '{"draft":3,"approved":3,"kept":3,"renamed":1,"changed":0,"deleted":0,"added":0,"changed_parts":{}}' "summary"
}
t "[kept] renamed, reordered, other spelling, values file -> KEPT" "$R" test_kept

# ================================================================ CHANGED ===
# Situation: QA changed one thing of a test at a time. Expect: CHANGED with exactly that thing named.
test_changed() {
  draft "$T1"
  one '{it: one, set: {p: true}, asserts: [{equal: {path: data.x, value: "2"}}, {exists: {path: data.y}}]}' '[["CHANGED",["expected value"],[]]]' "another expected value"
  one '{it: one, set: {p: true, q: 1}, asserts: [{equal: {path: data.x, value: "1"}}, {exists: {path: data.y}}]}' '[["CHANGED",["settings"],["q"]]]' "a setting more"
  one '{it: one, set: {p: "true"}, asserts: [{equal: {path: data.x, value: "1"}}, {exists: {path: data.y}}]}' '[["CHANGED",["settings"],["p"]]]' "text instead of true"
  one '{it: one, set: {p: true, q: null}, asserts: [{equal: {path: data.x, value: "1"}}, {exists: {path: data.y}}]}' '[["CHANGED",["settings"],["q"]]]' "null is not the same as not set"
  one '{it: one, set: {p: true}, asserts: [{equal: {path: data.x, value: "1"}}]}' '[["CHANGED",["checks removed"],[]]]' "a check less"
  one '{it: one, set: {p: true}, asserts: [{equal: {path: data.x, value: "1"}}, {exists: {path: data.y}}, {exists: {path: data.w}}]}' '[["CHANGED",["checks added"],[]]]' "a check more"
  one '{it: one, template: templates/b.yaml, set: {p: true}, asserts: [{equal: {path: data.x, value: "1"}, template: templates/cm.yaml}, {exists: {path: data.y}, template: templates/cm.yaml}]}' '[["CHANGED",["templates"],[]]]' "another template"
  one '{it: one, release: {namespace: x}, set: {p: true}, asserts: [{equal: {path: data.x, value: "1"}}, {exists: {path: data.y}}]}' '[["CHANGED",["environment"],[]]]' "another namespace"
  one '{it: one, skip: {reason: later}, set: {p: true}, asserts: [{equal: {path: data.x, value: "1"}}, {exists: {path: data.y}}]}' '[["CHANGED",["skip"],[]]]' "switched off by QA"
  want '.summary.changed_parts' '{"skip":1}' "counted"; want_out "differs: skip" "shown"
}
t "[changed] one thing changed at a time -> CHANGED, exactly that thing named" "$R" test_changed

# Situation: QA renamed AND changed a test; two drafts could fit. Expect: the partner is found by its settings, the one with
# the most equal checks; an equal test is never used up as the partner of a changed one.
test_partner() {
  draft '{it: a, set: {p: 1}, asserts: [{exists: {path: x}}]}' '{it: b, set: {p: 1}, asserts: [{exists: {path: x}}, {exists: {path: y}}]}' '{it: c, set: {p: 1}, asserts: [{exists: {path: k}}]}'
  appr '{it: B, set: {p: 1}, asserts: [{exists: {path: x}}, {exists: {path: y}}, {exists: {path: z}}]}' '{it: C, set: {p: 1}, asserts: [{exists: {path: k}}]}'
  run; want '[.tests[] | [.test, .status, (.approved_test // .renamed_to)]]' '[["a","CHANGED","B"],["b","DELETED",null],["c","KEPT","C"]]' "c is kept first, one partner each"
  draft '{it: b, set: {p: 1}, asserts: [{exists: {path: x}}, {exists: {path: y}}]}'
  appr '{it: A2, set: {p: 1}, asserts: [{exists: {path: x}}]}' '{it: B2, set: {p: 1}, asserts: [{exists: {path: x}}, {exists: {path: y}}, {exists: {path: z}}]}'
  run; want '[.tests[] | [.test, .status, .approved_test]]' '[["b","CHANGED","B2"],["A2","ADDED",null]]' "most equal checks wins"
  draft "$T1"; appr '{it: other name, set: {p: true}, template: templates/b.yaml, asserts: [{exists: {path: q}}]}'
  run; want '[.tests[] | .status]' '["CHANGED"]' "same settings, other template: still its partner"
  appr '{it: other, set: {p: true}, template: templates/b.yaml, asserts: [{exists: {path: q}}]}' '{it: same place, set: {p: true}, asserts: [{exists: {path: q}}]}'
  run; want '[.tests[] | [.status, .approved_test]]' '[["CHANGED","same place"],["ADDED",null]]' "same settings AND template before same settings only"
}
t "[changed][edge] renamed + changed, several candidates -> best partner by settings and checks" "$R" test_partner

# ======================================================== DELETED / ADDED ===
# Situation: QA deleted a test and wrote two new ones; one of them does what a draft test does, but for another chart.
# Expect: DELETED / ADDED; ADDED says what the draft missed (settings + templates); charts are never mixed.
test_added() {
  draft "$T1" "$T2"; appr "$T1" '{it: new, set: {z.y: ""}, asserts: [{exists: {path: q}}]}'
  suite "$T/a/ci/generated/pr-5/web_test.yaml" "# REVIEWED 2026-12-24 qa" "$T2"
  run; want "$ST" '[["one","KEPT"],["two","DELETED"],["new","ADDED"],["two","ADDED"]]' "chart web is not chart app"
  want '[.tests[] | select(.test == "new") | .settings, .templates]' '[["z.y"],["cm.yaml"]]' "what was missed"
  want '[.tests[] | select(.status == "ADDED") | .news]' '[[{"key":"z.y","kind":"empty"},{"key":"p","kind":"default"}],[{"key":"p","kind":"boolean"}]]' "only what is new for the draft of that chart"
  want_out "the draft missed it: z.y (empty), p (default) on cm.yaml" "shown"
  want_out "draft 2 test(s): kept 1 (renamed 0), changed 0, deleted 1 – QA added 2, approved 3" "last line"
  rm "$T/a/ci/generated/pr-5/web_test.yaml"; appr "$T1" "$T2" '{it: new, set: {p: true, z: 1}, asserts: [{exists: {path: q}}]}'
  run; want '[.tests[] | select(.status == "ADDED") | .news]' '[[{"key":"z","kind":"number"}]]' "p: true was in the draft already: only z is new"
  # base settings (a profile the added test does not load) are the same in every draft test: not "left at the default"
  draft '{it: one, set: {p: true, base: 1}, asserts: [{exists: {path: x}}]}' '{it: two, set: {p: false, base: 1}, asserts: [{exists: {path: x}}]}'
  appr '{it: new, set: {z: 1}, asserts: [{exists: {path: q}}]}'
  run; want '[.tests[] | select(.status == "ADDED") | .news]' '[[{"key":"z","kind":"number"},{"key":"p","kind":"default"}]]' "only p was tried with several values: base is no news"
}
t "[added] deleted and new tests, another chart -> DELETED / ADDED with settings + templates" "$R" test_added

# Situation: the draft has the same test twice, QA kept one. Expect: one KEPT, one DELETED (not both kept).
test_double() { draft "$T1" "${T1/it: one/it: again}"; appr "$T1"; run; want "$ST" '[["one","KEPT"],["again","DELETED"]]' "one approved test covers one draft test"; }
t "[added][edge] same draft test twice, one approved -> one KEPT, one DELETED" "$R" test_double

# Situation: the approved tests were already moved into the suite (charts/app/tests/pr5_x_test.yaml), the old file is still
# there; PR 55 has a file too. Expect: the suite's file is used, once; PR 55 is not PR 5.
test_moved() {
  draft "$T1"; appr "$T2"; suite "$T/a/charts/app/tests/pr5_x_test.yaml" "# REVIEWED 2026-12-24 qa" "$T1"
  suite "$T/a/charts/app/tests/pr55_x_test.yaml" "# REVIEWED 2026-12-24 qa" "$T2"
  run; want_rc 0 "compared"; want "$ST" '[["one","KEPT"]]' "only the file in the suite counts"
  local id; id=$(jq -r .approved_id <<<"$J"); [[ "$id" =~ ^[0-9a-f]{40}$ ]] || fail_if "approved_id expected, got $id"
  rm "$T/a/charts/app/tests/pr5_x_test.yaml"; appr "$T1"; run; want .approved_id "\"$id\"" "same content before the move: same id"
  appr "$T1" "$T2"; run; [ "$(jq -r .approved_id <<<"$J")" != "$id" ] || fail_if "edited tests must get another id"
}
t "[added] tests already moved into the suite -> found there; pr55 is not pr5" "charts/app/tests/pr5_x_test.yaml" test_moved

# ============================================================= REAL PR 66 ===
# Situation: the real AI draft of PR #66 (commit 0d25d8a) and what QA approved. Expect: 8 kept, 4 added: the placeholder and
# the text "false" on both templates – what QA found missing by hand on 2026-12-21.
test_real() {
  local c=0d25d8a098a48600899588d169528cc155b52382
  git -c safe.directory='*' -C "$REPO" cat-file -e "$c^{commit}" 2>/dev/null || { SKIP="commit $c missing – git fetch fork claude/ai-tests-pr-66"; return; }
  git -c safe.directory='*' -C "$REPO" archive "$c" ci/generated/pr-66 | tar -x -C "$T/d"; run 66 "$T/d" "$REPO"
  want '.summary | [.draft, .kept, .changed, .deleted, .added]' '[8,8,0,0,4]' "QA kept all 8 and added 4"
  want '[.tests[] | select(.status == "ADDED") | [.templates[0], .news]]' '[["configmap.yaml",[{"key":"uptycsProtectDisabled","kind":"default"}]],["clusterrole.yaml",[{"key":"uptycsProtectDisabled","kind":"default"}]],["configmap.yaml",[{"key":"uptycsProtectDisabled","kind":"text"}]],["clusterrole.yaml",[{"key":"uptycsProtectDisabled","kind":"text"}]]]' "placeholder (not set) and text false"
}
t "[pr66-real] real draft of PR #66 vs the approved tests -> 8 kept, 4 added" "git archive 0d25d8a ci/generated/pr-66 | tar -x -C d; ci/scripts/draft-compare.sh 66 d ." test_real

echo
echo "Draft compare tests: $PASS passed, $FAILN failed, $SKIPN skipped, $((PASS + FAILN + SKIPN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
