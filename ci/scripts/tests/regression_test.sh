#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/regression.sh (Phase F – regression run of the latest main with our suite + which PR broke it)
#
# Never touches GitHub: a small local fake "uptycslabs" repo (bare git repo) whose main gets "Merge pull request #N"
# merges; the workspace is a clone with a helm-automation branch (our suite = charts/<chart>/tests/) on top of main.
# The checks are a fake pr-checks.sh (CHECK_CMD): a stage FAILS when main's chart template has the line BREAK-<stage>,
# cannot run (exit 2) with INFRA-<stage>, fails once then passes with FLAKY-<stage>, and fails whenever OUR suite file
# has SUITE-BAD-<stage>. It logs the environment it got, so the tests see what regression.sh passes to the real checks.
#
# Run (repo root, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/regression_test.sh
# One test: add a part of its name, e.g.  ... regression_test.sh "flaky"
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/regression.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
SCRIPT=${RUN_SCRIPT:-$REPO/ci/scripts/regression.sh}   # RUN_SCRIPT: a broken copy (regression_breaks.sh)
PASS=0; FAILN=0; FAILED=()
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT
export HOME="$TMPROOT/home"; mkdir -p "$HOME"
git config --global user.name "Fake Developer"; git config --global user.email dev@example.com
git config --global safe.directory '*'; git config --global init.defaultBranch main
git config --global advice.detachedHead false

FAKE="$TMPROOT/fake-checks.sh"
cat > "$FAKE" <<'EOF'
#!/usr/bin/env bash
# fake pr-checks.sh <stage> (runs in regression.sh's worktree)
st=$1 tpl=charts/a/templates/t.yaml
echo "stage=$st probe=$(git rev-parse refs/regression/probe 2>/dev/null) gate=${COVERAGE_GATE:-} mutation=${MUTATION:-} cache=${SCHEMA_CACHE:-} pwd=$PWD results=${RESULTS_DIR:-} suite=$(cat charts/a/tests/x_test.yaml 2>/dev/null | head -1)" >> "$FAKE_LOG"
[ -f charts/a/tests/x_test.yaml ] || { echo "our suite file is missing"; exit 1; }
[ -e charts/a/templates/old.yaml ] && ! git cat-file -e refs/regression/probe:charts/a/templates/old.yaml 2>/dev/null \
  && { echo "STALE file left from an older main"; exit 1; }
grep -q "SUITE-BAD-$st" charts/a/tests/x_test.yaml && { echo "suite broken"; exit 1; }
grep -q "SUITE-INFRA-$st" charts/a/tests/x_test.yaml && { echo "our tool crashed"; exit 2; }
grep -q "INFRA-$st" "$tpl" && { echo "tool crashed"; exit 2; }
if grep -q "FLAKY-$st" "$tpl"; then
  n=$(cat "$FAKE_DIR/flaky-$st" 2>/dev/null || echo 0); echo $((n + 1)) > "$FAKE_DIR/flaky-$st"
  [ "$n" = 0 ] && { echo "flaky failure"; exit 1; }
fi
grep -q "BREAK-$st" "$tpl" && { echo "$st failed"; exit 1; }
echo "$st ok"
EOF
chmod +x "$FAKE"

# new_world: main = base (charts a + b), helm-automation = main + our suite. MAIN_LIST[i] = sha of the i-th merge.
new_world() {
  UP="$TMPROOT/up-$RANDOM$RANDOM.git"; git init -q --bare "$UP"
  DEV="$TMPROOT/dev-$RANDOM$RANDOM"; git init -q "$DEV"
  ( cd "$DEV" && mkdir -p charts/a/templates charts/b ci/scripts && echo "name: a" > charts/a/Chart.yaml \
      && echo "base" > charts/a/templates/t.yaml && echo "old" > charts/a/templates/old.yaml && echo "name: b" > charts/b/Chart.yaml \
      && echo "real checks live here" > ci/scripts/pr-checks.sh && printf 'ci-results/\n.cache/\n' > .gitignore \
      && git add -A && git commit -qm "base" && git push -q "file://$UP" HEAD:refs/heads/main ) || fail_if "test setup: base repo"
  BASE=$(git -C "$DEV" rev-parse HEAD)
  WS="$TMPROOT/ws-$RANDOM$RANDOM"; git clone -q "file://$UP" "$WS"
  ( cd "$WS" && git checkout -q -b helm-automation && mkdir -p charts/a/tests && echo "suite v1" > charts/a/tests/x_test.yaml \
      && git add -A && git commit -qm "our suite" ) || fail_if "test setup: suite"
  FAKE_DIR="$TMPROOT/fd-$RANDOM$RANDOM"; mkdir -p "$FAKE_DIR"; FAKE_LOG="$FAKE_DIR/log"; : > "$FAKE_LOG"
  M=()
}
# merge <N> <change>: a PR branch changes main's template, then "Merge pull request #N" (no fast-forward) lands on main.
#   change: "+TEXT" appends a line · "-TEXT" deletes lines with TEXT · "rm:<path>" deletes a file · "noop" a harmless line
merge() {
  local n=$1 ch=$2 subj=${3:-"Merge pull request #$1 from dev/b$1"}
  ( cd "$DEV" && git checkout -q -b "b$n" main && apply "$ch" && git add -A && git commit -qm "PR $n work" \
      && git checkout -q main && git merge -q --no-ff -m "$subj" "b$n" && git push -q "file://$UP" main ) >/dev/null 2>&1 \
      || { fail_if "test setup: merge $n"; return; }
  M+=("$(git -C "$DEV" rev-parse main)")
}
# push_direct <change> <subject>: a commit straight on main (no merge)
push_direct() {
  ( cd "$DEV" && apply "$1" && git add -A && git commit -qm "$2" && git push -q "file://$UP" main ) >/dev/null 2>&1 || fail_if "test setup: direct push"
  M+=("$(git -C "$DEV" rev-parse main)")
}
apply() {
  case "$1" in
    +*) echo "${1#+}" >> charts/a/templates/t.yaml ;;
    -*) grep -v -- "${1#-}" charts/a/templates/t.yaml > t.tmp; mv t.tmp charts/a/templates/t.yaml ;;
    rm:*) rm -rf "${1#rm:}" ;;
    noop) echo "harmless $RANDOM" >> charts/a/templates/t.yaml ;;
  esac
}
# merge main into helm-automation (the suite is brought up to date with main as it is now)
sync_suite() { ( cd "$WS" && git fetch -q origin main && git merge -q --no-edit origin/main ) >/dev/null 2>&1 || fail_if "test setup: sync suite"; }
suite_edit() { ( cd "$WS" && echo "$1" >> charts/a/tests/x_test.yaml && git commit -qam "suite change" ) || fail_if "test setup: suite edit"; }
fetch_main() { git -C "$WS" fetch -q "file://$UP" +refs/heads/main:refs/regression/main || fail_if "test setup: fetch main"; }

run() {
  [ -n "${NOFETCH:-}" ] || fetch_main
  OUT=$(cd "$WS" && env CHECK_CMD="$FAKE" FAKE_LOG="$FAKE_LOG" FAKE_DIR="$FAKE_DIR" ${CHECKS:+CHECKS="$CHECKS"} \
        ${MAXP:+MAX_PROBES=$MAXP} ${BURL:+BUILD_URL=$BURL} "$SCRIPT" "$@" 2>&1); RC=$?
  RD="$WS/ci-results/regression"
}
jget()         { jq -r "$1" "$RD/result.json" 2>/dev/null; }
status_of()    { jget ".checks[] | select(.check == \"$1\") | .status"; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_status()  { local s; s=$(status_of "$1"); [ "$s" = "$2" ] || ERR+="  - check $1: expected $2, got '${s}'"$'\n'; }
want_result()  { local r; r=$(cat "$RD/result.txt" 2>/dev/null); [ "$r" = "$1" ] || ERR+="  - result.txt: expected $1, got '$r'"$'\n'
                 [ "$(jget .result)" = "$1" ] || ERR+="  - result.json .result: expected $1, got '$(jget .result)'"$'\n'; }
want_culprit() { local c; c=$(jget ".checks[] | select(.check == \"$1\") | .culprit"); [ "$c" = "$2" ] || ERR+="  - $1 culprit: expected ${2:0:7}, got '${c:0:7}'"$'\n'; }
want_green()   { local c; c=$(jget ".checks[] | select(.check == \"$1\") | .last_green"); [ "$c" = "$2" ] || ERR+="  - $1 last green: expected ${2:0:7}, got '${c:0:7}'"$'\n'; }
want_who()     { local c; c=$(jget ".checks[] | select(.check == \"$1\") | .who"); [ "$c" = "$2" ] || ERR+="  - $1 who: expected '$2', got '$c'"$'\n'; }
runs_of()      { grep -c "^stage=$1 " "$FAKE_LOG"; }
want_runs()    { local n; n=$(runs_of "$1"); [ "$n" = "$2" ] || ERR+="  - $1 should have run $2 time(s), ran $n"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }
ONLY_UNIT="unit"

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; CHECKS=""; MAXP=""; BURL=""; NOFETCH=""
  new_world; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
       echo "  Output (last 15 lines):"; tail -15 <<<"$OUT" | sed 's/^/    | /'; fi
  rm -rf "$UP" "$WS" "$DEV" "$FAKE_DIR"
}

# ------------------------------------------------------------------ results
t_green() {
  merge 1 noop; merge 2 noop; merge 3 noop; run run
  want_rc 0; want_result GREEN
  for c in lint unit snapshots schemas catalog coverage; do want_status $c PASS; want_runs $c 1; done
  want_text "3 merge(s) on main since then"
}
t "all checks green on tonight's main -> GREEN, exit 0, every check run once" "3 harmless merges; regression.sh run" t_green

t_broken_middle() {
  merge 1 noop; merge 2 +BREAK-unit; merge 3 noop; merge 4 noop; run run
  want_rc 1; want_result RED; want_status unit BROKEN; want_culprit unit "${M[1]}"; want_green unit "${M[0]}"; want_who unit "PR #2"
  want_status lint PASS; want_text "PR #2"; want_text "unit       BROKEN"
}
t "PR #2 of 4 breaks unit -> BROKEN, culprit = merge #2, last green = merge #1, the summary names PR #2, exit 1" "merges 1 ok, 2 BREAK-unit, 3, 4 ok" t_broken_middle

t_broken_first() {
  merge 1 +BREAK-unit; merge 2 noop; merge 3 noop; CHECKS=$ONLY_UNIT; run run
  want_rc 1; want_status unit BROKEN; want_culprit unit "${M[0]}"; want_green unit "$BASE"; want_who unit "PR #1"
}
t "the FIRST merge after the suite's main breaks it -> culprit merge #1, last green = the suite's main (B)" "merge 1 BREAK-unit, 2, 3" t_broken_first

t_broken_last() {
  merge 1 noop; merge 2 noop; merge 3 +BREAK-unit; CHECKS=$ONLY_UNIT; run run
  want_rc 1; want_culprit unit "${M[2]}"; want_green unit "${M[1]}"; want_who unit "PR #3"
}
t "the LAST merge (tonight's main itself) breaks it -> culprit = main tip" "merges 1, 2 ok, 3 BREAK-unit" t_broken_last

t_single() {
  merge 1 +BREAK-unit; CHECKS=$ONLY_UNIT; run run
  want_rc 1; want_culprit unit "${M[0]}"; want_green unit "$BASE"
  local p; p=$(jget '.checks[0].probes'); [ "$p" = 0 ] || fail_if "one merge since B: no bisect probe needed, got $p"
  want_runs unit 3   # T, T again (flaky check), B
}
t "only one merge since the suite's main -> that merge, no bisect probe (T, T again, B = 3 runs)" "merge 1 BREAK-unit" t_single

t_many() {
  local i; for i in $(seq 1 20); do if [ "$i" = 13 ]; then merge "$i" +BREAK-lint; else merge "$i" noop; fi; done
  CHECKS=lint; run run
  want_culprit lint "${M[12]}"; want_green lint "${M[11]}"; want_who lint "PR #13"
  local p; p=$(jget '.checks[0].probes'); [ "$p" -le 5 ] || fail_if "20 merges need at most 5 probes (binary search), used $p"
}
t "20 merges, #13 breaks lint -> PR #13 in at most 5 probes (binary search, not one by one)" "20 merges, #13 BREAK-lint" t_many

t_two_culprits() {
  merge 1 noop; merge 2 +BREAK-unit; merge 3 noop; merge 4 +BREAK-schemas; merge 5 noop; CHECKS="unit schemas lint"; run run
  want_rc 1; want_who unit "PR #2"; want_who schemas "PR #4"; want_status lint PASS
  want_text "PR #2"; want_text "PR #4"
}
t "two checks broken by two different PRs -> each check names its own PR, the summary lists both" "2 BREAK-unit, 4 BREAK-schemas" t_two_culprits

t_behind_snapshots() {
  merge 1 noop; merge 2 +BREAK-snapshots; merge 3 noop; run run
  want_rc 3; want_result YELLOW; want_status snapshots BEHIND; want_who snapshots "PR #2"
  want_text "add PR #2 to the suite"; want_no_text "BROKEN"
}
t "snapshots red since PR #2 -> BEHIND (suite behind main, add PR #2), YELLOW, exit 3 – not BROKEN" "2 BREAK-snapshots" t_behind_snapshots

t_behind_catalog() {
  merge 1 +BREAK-catalog; merge 2 noop; CHECKS=catalog; run run
  want_rc 3; want_status catalog BEHIND; want_who catalog "PR #1"
}
t "catalog red since PR #1 (PR not in the catalog yet) -> BEHIND, exit 3" "1 BREAK-catalog" t_behind_catalog

t_behind_and_broken() {
  # unit (RED) is checked BEFORE snapshots (YELLOW): the later yellow must not turn the night back to yellow
  merge 1 +BREAK-snapshots; merge 2 +BREAK-unit; CHECKS="unit snapshots"; run run
  want_rc 1; want_result RED; want_status snapshots BEHIND; want_status unit BROKEN
}
t "BEHIND and BROKEN in the same night -> RED (the worse one wins)" "1 BREAK-snapshots, 2 BREAK-unit" t_behind_and_broken

t_flaky() {
  merge 1 noop; merge 2 +FLAKY-unit; CHECKS=$ONLY_UNIT; run run
  want_rc 3; want_result YELLOW; want_status unit FLAKY; want_runs unit 2; want_text "FLAKY"
}
t "red, then green when repeated -> FLAKY, YELLOW, exit 3, not bisected (2 runs only)" "2 FLAKY-unit" t_flaky

t_suite() {
  merge 1 noop; merge 2 noop; suite_edit "SUITE-BAD-unit"; CHECKS=$ONLY_UNIT; run run
  want_rc 1; want_status unit SUITE; want_runs unit 3; want_text "a problem in our suite"
  local c; c=$(jget '.checks[0].culprit'); [ -z "$c" ] || fail_if "SUITE must not name a culprit on main, got $c"
}
t "red on tonight's main AND on the suite's own main -> SUITE (our problem, no PR blamed), not bisected" "suite file SUITE-BAD-unit" t_suite

t_up_to_date_red() {
  merge 1 noop; sync_suite; suite_edit "SUITE-BAD-unit"; CHECKS=$ONLY_UNIT; run run
  want_rc 1; want_status unit SUITE; want_runs unit 2; want_text "nothing newer than what helm-automation merged"
}
t "main has nothing newer than helm-automation and a check is red -> SUITE without a base run" "sync, SUITE-BAD-unit" t_up_to_date_red

t_up_to_date_green() {
  merge 1 noop; sync_suite; run run
  want_rc 0; want_result GREEN
}
t "main has nothing newer than helm-automation, all green -> GREEN" "sync suite to main" t_up_to_date_green

t_infra() {
  merge 1 noop; merge 2 noop; suite_edit "SUITE-INFRA-unit"; CHECKS="unit lint"; run run
  want_rc 1; want_result RED; want_status unit INFRA; want_runs unit 2; want_status lint PASS; want_text "could not run"
  local c; c=$(jget '.checks[0].culprit'); [ -z "$c" ] || fail_if "INFRA must not blame a PR, got ${c:0:7}"
}
t "check cannot run tonight NOR on the suite's own main -> INFRA (our tool), RED, no PR blamed, not bisected (2 runs)" "suite SUITE-INFRA-unit" t_infra

t_cannot_run_since_pr() {
  merge 1 noop; merge 2 +INFRA-unit; merge 3 noop; merge 4 noop; CHECKS=$ONLY_UNIT; run run
  want_rc 1; want_status unit BROKEN; want_who unit "PR #2"; want_culprit unit "${M[1]}"; want_green unit "${M[0]}"
  want_text "cannot run at all"
}
t "check cannot run tonight but runs on the suite's main -> a PR made it unrunnable: BROKEN by PR #2 (e.g. chart no longer renders)" \
  "2 INFRA-unit (real case: coverage cannot measure a chart that does not render)" t_cannot_run_since_pr

t_probe_infra() {
  # 6 merges: the first probe lands on merge #3 (index 2 of 6), which cannot run
  merge 1 noop; merge 2 noop; merge 3 +INFRA-unit; merge 4 -INFRA-unit; merge 5 +BREAK-unit; merge 6 noop; CHECKS=$ONLY_UNIT; run run
  want_rc 1; want_status unit INCOMPLETE; want_text "could not run at"
  local c; c=$(jget '.checks[0].culprit'); [ -z "$c" ] || fail_if "INCOMPLETE must not name a culprit, got ${c:0:7}"
}
t "a bisect probe cannot run -> INCOMPLETE (range given, no culprit guessed), RED" "3 INFRA-unit (first probe), 4 fixes it, 5 BREAK-unit" t_probe_infra

t_max_probes() {
  local i; for i in $(seq 1 8); do if [ "$i" = 6 ]; then merge "$i" +BREAK-unit; else merge "$i" noop; fi; done
  MAXP=1; CHECKS=$ONLY_UNIT; run run
  want_rc 1; want_status unit INCOMPLETE; want_text "MAX_PROBES (1) reached"
  local p; p=$(jget '.checks[0].probes'); [ "$p" = 1 ] || fail_if "MAX_PROBES=1: exactly 1 probe, got $p"
}
t "MAX_PROBES reached before the culprit is found -> INCOMPLETE, exactly MAX_PROBES probes" "8 merges, MAX_PROBES=1" t_max_probes


# ------------------------------------------------------------------ PR numbers
t_direct_push() {
  merge 1 noop; push_direct +BREAK-unit "hotfix straight on main"; CHECKS=$ONLY_UNIT; run run
  want_who unit "commit ${M[1]:0:7} (no PR number)"
}
t "culprit is a direct push (no merge subject) -> 'commit <sha> (no PR number)'" "direct push BREAK-unit" t_direct_push

t_squash() {
  merge 1 noop; push_direct +BREAK-unit "Add priority class (#77)"; CHECKS=$ONLY_UNIT; run run
  want_who unit "PR #77"
}
t "squash merge subject '... (#77)' -> PR #77" "direct commit 'Add priority class (#77)'" t_squash

t_first_parent() {
  # PR 2's branch has 3 commits: the 2nd breaks unit. Bisect must name the MERGE (#2), never a commit inside the branch.
  merge 1 noop
  ( cd "$DEV" && git checkout -q -b b2 main && echo a >> charts/a/templates/t.yaml && git commit -qam "w1" \
      && echo BREAK-unit >> charts/a/templates/t.yaml && git commit -qam "w2" && echo c >> charts/a/templates/t.yaml && git commit -qam "w3" \
      && git checkout -q main && git merge -q --no-ff -m "Merge pull request #2 from dev/b2" b2 && git push -q "file://$UP" main ) >/dev/null 2>&1
  M+=("$(git -C "$DEV" rev-parse main)"); merge 3 noop; CHECKS=$ONLY_UNIT; run run
  want_culprit unit "${M[1]}"; want_who unit "PR #2"
  grep -q "probe=$(git -C "$DEV" rev-parse b2~1) " "$FAKE_LOG" && fail_if "a commit inside the PR branch was probed (must walk first-parent only)"
}
t "bisect walks main's first-parent history: names merge #2, never a commit inside PR 2's branch" "PR 2 with 3 commits, 2nd breaks" t_first_parent

# ------------------------------------------------------------------ what the checks get / what is left behind
t_env() {
  merge 1 +BREAK-unit; merge 2 noop; CHECKS=$ONLY_UNIT; run run
  local l; l=$(grep "^stage=unit " "$FAKE_LOG" | head -1)
  [[ "$l" == *"probe=${M[1]} "* ]] || fail_if "first run must probe tonight's main ${M[1]:0:7} via refs/regression/probe: $l"
  [[ "$l" == *"gate=1 "* ]]        || fail_if "COVERAGE_GATE=1 not passed: $l"
  [[ "$l" == *"mutation=off "* ]]  || fail_if "MUTATION=off not passed: $l"
  [[ "$l" == *"cache=$WS/.cache/kubeconform "* ]] || fail_if "SCHEMA_CACHE not the workspace cache: $l"
  [[ "$l" == *"pwd=$WS/.cache/regression/wt "* ]]    || fail_if "checks must run in the worktree, not the workspace: $l"
  [[ "$l" == *"suite=suite v1"* ]] || fail_if "our suite file must be in place: $l"
  [[ "$l" == *"results=$WS/ci-results/regression/runs/"* ]] || fail_if "each run needs its own RESULTS_DIR under runs/: $l"
  grep -q "^stage=unit probe=$BASE " "$FAKE_LOG" || fail_if "the base run must probe the suite's main $BASE"
}
t "every check gets: refs/regression/probe = the commit under test, gate on, mutation off, shared schema cache, worktree, our tests" "BREAK-unit; read the fake's log" t_env

t_stale_files() {
  merge 1 rm:charts/a/templates/old.yaml; merge 2 noop; CHECKS=$ONLY_UNIT; run run
  want_rc 0; want_status unit PASS
}
t "a file main deleted is gone from the worktree too (charts replaced, not overlaid)" "merge 1 deletes templates/old.yaml" t_stale_files

t_chart_missing() {
  merge 1 noop; merge 2 rm:charts/b; CHECKS=$ONLY_UNIT; run run
  want_rc 1; want_status unit BROKEN; want_who unit "PR #2"; want_text "cannot run at all"
}
t "PR #2 deletes chart b from main -> BROKEN by PR #2 (our suite cannot test it any more), never PASS" "merge 2 deletes charts/b" t_chart_missing

t_clean() {
  merge 1 +BREAK-unit; merge 2 noop; CHECKS=$ONLY_UNIT; run run
  local st wl; st=$(git -C "$WS" status --porcelain); wl=$(git -C "$WS" worktree list | wc -l)
  [ -z "$st" ] || fail_if "the workspace must be unchanged, git status: $st"
  [ "$wl" = 1 ] || fail_if "the worktree must be removed at the end ($wl worktrees)"
  ! git -C "$WS" rev-parse -q --verify refs/regression/probe >/dev/null || fail_if "refs/regression/probe must be deleted"
  [ "$(git -C "$WS" rev-parse HEAD)" = "$(git -C "$WS" rev-parse helm-automation)" ] || fail_if "HEAD moved"
}
t "afterwards: workspace unchanged, worktree removed, refs/regression/probe deleted, HEAD not moved" "regression.sh run; git status; git worktree list" t_clean

t_stale_worktree() {
  merge 1 noop; mkdir -p "$WS/.cache/regression"; git -C "$WS" worktree add -q --detach "$WS/.cache/regression/wt" HEAD
  echo junk > "$WS/.cache/regression/wt/charts/a/templates/old.yaml.junk"; CHECKS=$ONLY_UNIT; run run
  want_rc 0; want_status unit PASS
  [ ! -e "$WS/.cache/regression/wt" ] || fail_if "worktree left behind"
}
t "a worktree left by a crashed earlier run is replaced, not reused" "leftover .cache/regression/wt" t_stale_worktree

t_twice() {
  merge 1 noop; merge 2 +BREAK-unit; CHECKS=$ONLY_UNIT; run run; local a; a=$(jget .checks[0].culprit)
  : > "$FAKE_LOG"; run run; want_rc 1; want_culprit unit "$a"
  # shellcheck disable=SC2010  # our own log names (no spaces)
  [ "$(ls "$RD/runs" | grep -c '\.log$')" = "$(runs_of unit)" ] || fail_if "old run logs must be cleared (OUT rewritten each night)"
}
t "running twice gives the same answer, results folder rewritten (no stale logs)" "regression.sh run; regression.sh run" t_twice

# ------------------------------------------------------------------ report files
t_result_json() {
  merge 1 noop; merge 2 +BREAK-unit; CHECKS="unit lint"; run run
  [ "$(jget .schema)" = 1 ] || fail_if "result.json schema must be 1"
  [ "$(jget .main)" = "${M[1]}" ] || fail_if "result.json .main = tonight's main"
  [ "$(jget .base)" = "$BASE" ] || fail_if "result.json .base = the suite's main"
  [ "$(jget .suite)" = "$(git -C "$WS" rev-parse HEAD)" ] || fail_if "result.json .suite = HEAD"
  [ "$(jget '.checks | length')" = 2 ] || fail_if "one entry per check"
  [ "$(jget .runs)" = "$(wc -l < "$FAKE_LOG" | tr -d ' ')" ] || fail_if "result.json .runs must count every check run"
}
t "result.json (schema 1): result, main, base, suite, runs, one entry per check with status / culprit / who / last_green / probes" "cat ci-results/regression/result.json" t_result_json

t_title_quotes() {
  merge 1 noop; push_direct +BREAK-unit 'fix "quotes" & `ticks` $(x) (#9)'; CHECKS=$ONLY_UNIT; run run
  jq -e . "$RD/result.json" >/dev/null 2>&1 || fail_if "result.json must be valid JSON whatever the PR title"
  grep -qF '"quotes" & `ticks` $(x)' <<<"$(jget '.checks[0].detail')" || fail_if "the PR title must be in the detail"
}
t "PR title with quotes, backticks, \$( ) -> kept as text, result.json still valid JSON" "subject with quotes" t_title_quotes

# ------------------------------------------------------------------ usage
t_usage() {
  merge 1 noop; fetch_main; NOFETCH=1
  run;               want_rc 2; want_text "usage"
  run run extra;     want_rc 2
  run bisect;        want_rc 2
  CHECKS="unit mutation"; run run; want_rc 2; want_text "unknown check 'mutation'"
  CHECKS="unit;rm";       run run; want_rc 2
  CHECKS=""; MAXP=0;   run run; want_rc 2; want_text "MAX_PROBES"
  MAXP=abc;            run run; want_rc 2
  MAXP=100;            run run; want_rc 2
  [ ! -s "$FAKE_LOG" ] || fail_if "no check may run on a usage error"
}
t "usage errors (no / extra / unknown command, unknown check, MAX_PROBES 0 / abc / 100) -> exit 2, nothing run" "regression.sh; CHECKS=mutation ...; MAX_PROBES=0 ..." t_usage

t_no_main() {
  merge 1 noop; NOFETCH=1; run run
  want_rc 2; want_text "fetch it first"; [ ! -s "$FAKE_LOG" ] || fail_if "nothing may run without main"
}
t "main not fetched -> exit 2 'fetch it first', nothing run" "regression.sh run without refs/regression/main" t_no_main

t_no_history() {
  local other="$TMPROOT/other-$RANDOM"; git init -q "$other"; ( cd "$other" && echo x > f && git add f && git commit -qm unrelated ) >/dev/null
  git -C "$WS" fetch -q "$other" +HEAD:refs/regression/main; NOFETCH=1; run run
  want_rc 2; want_text "no common history"; rm -rf "$other"
}
t "main with no common history (wrong repo) -> exit 2, nothing run" "MAIN_REF = an unrelated repo" t_no_history

t_old_results() {
  merge 1 +BREAK-unit; CHECKS="unit lint"; run run
  [ "$RC" = 1 ] || fail_if "test setup: first night should be red"
  touch "$RD/slack.json"
  CHECKS=lint; run run
  [ ! -e "$RD/slack.json" ] || fail_if "last night's message must be gone"; want_rc 0; want_result GREEN
  # shellcheck disable=SC2010  # our own log names (no spaces)
  grep -q -- '-unit-' <<<"$(ls "$RD/runs")" && fail_if "logs of last night's unit runs must be gone"
}
t "a red night then a green night -> old slack.json and old run logs gone (results folder rewritten)" "night 1 red, night 2 CHECKS=lint" t_old_results

# ------------------------------------------------------------------ Jenkins job (static)
# Situation: someone edits ci/jenkins/regression.Jenkinsfile.
t_jenkinsfile() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/regression.Jenkinsfile}"   # RUN_JENKINSFILE: a broken copy (regression_breaks.sh)
  [ -f "$J" ] || { fail_if "ci/jenkins/regression.Jenkinsfile missing"; return; }
  grep -A1 -F "triggers { cron('''TZ=Asia/Kolkata" "$J" | grep -xF "H 0 * * *''') }" > /dev/null \
    || fail_if "must run once a night at ~00:00 IST, so it ends before Helm-selftest (03:00): TZ=Asia/Kolkata + H 0 * * * (without TZ it is the Jenkins server's clock)"
  [ "$(grep -vE '^ *//' "$J" | grep -c 'cron(')" = 1 ] || fail_if "exactly one timer"
  grep -qF "disableConcurrentBuilds()" "$J"       || fail_if "one regression at a time"
  grep -qF "+refs/heads/\${branch}:refs/regression/main" "$J" || fail_if "main must be fetched into refs/regression/main"
  grep -qF -- "-e MAIN_REF=refs/regression/main" "$J" || fail_if "regression.sh must get MAIN_REF=refs/regression/main"
  grep -qF 'ci/scripts/regression.sh run' "$J"        || fail_if "must run ci/scripts/regression.sh run"
  grep -qF "if (!(checks ==~ /(lint|unit|snapshots|schemas|catalog|coverage)( (lint|unit|snapshots|schemas|catalog|coverage))*/))" "$J" || fail_if "CHECKS must be validated word by word"
  grep -qF "if (!(probes ==~ /[1-9][0-9]?/))" "$J"  || fail_if "MAX_PROBES must be validated (1-99)"
  grep -qF "if (!(branch ==~ /[A-Za-z0-9][A-Za-z0-9._\/-]*/))" "$J" || fail_if "MAIN_BRANCH must be validated"
  grep -qF "if (!(repo ==~ /https:\/\/[A-Za-z0-9.\/_-]+/))" "$J" || fail_if "MAIN_REPO must be an https URL"
  grep -qF ' -e CHECKS -e MAX_PROBES -e K8S_VERSIONS ' "$J" || fail_if "values must reach docker by NAME (-e CHECKS), never pasted into the command"
  grep -qF 'withEnv(["CHECKS=${checks}", "MAX_PROBES=${probes}", "K8S_VERSIONS=${k8s}"])' "$J" || fail_if "validated values must be put in the environment"
  grep -qF "if (rc == 0) { currentBuild.result = 'SUCCESS' }" "$J"   || fail_if "exit 0 -> SUCCESS"
  grep -qF "else if (rc == 3) { currentBuild.result = 'UNSTABLE' }" "$J" || fail_if "exit 3 -> UNSTABLE"
  grep -qF "else if (rc == 1) { currentBuild.result = 'FAILURE' }" "$J"  || fail_if "exit 1 -> FAILURE"
  grep -qF 'else { error("regression.sh could not run' "$J"             || fail_if "any other exit -> error (never green)"
  local creds; creds=$(grep -oE "[a-zA-Z]*[cC]redential(s)?Id: *[^,)]+" "$J" | sort -u)
  [ "$creds" = "tokenCredentialId: 'slack-integration-token'" ] || fail_if "the only credential allowed is slack-integration-token (inside slackSend), found: $creds"
  grep -q withCredentials "$J" && fail_if "no credential may reach a shell of this job"
  awk '/^  post \{/{p=1} !p' "$J" | grep -E "sendSlack|slackSend" > /dev/null && fail_if "Slack only in post, never while main's charts run"
  grep -qF "archiveArtifacts artifacts: 'ci-results/regression/**'" "$J" || fail_if "results must be archived"
  grep -qiE 'git push|--force' "$J" && fail_if "the regression job must never push"
  # H4: upgrade matrix after the checks, tonight's main as the target, on the agent, never touching the workspace charts
  grep -qF "booleanParam(name: 'UPGRADE_MATRIX', defaultValue: true," "$J" || fail_if "UPGRADE_MATRIX must be on by default (the regression cron uses the defaults)"
  local um; um=$(sed -n "/stage('Upgrade matrix')/,/stage('Fresh install')/p" "$J")
  [ -n "$um" ] || fail_if "no stage 'Upgrade matrix'"
  [ "$(grep -oE "stage\('(Regression|Upgrade matrix)'\)" "$J" | paste -sd' ')" = "stage('Regression') stage('Upgrade matrix')" ] || fail_if "Upgrade matrix must come after Regression (main is fetched there)"
  grep -qF "when { expression { return params.UPGRADE_MATRIX != false } }" <<<"$um" || fail_if "the stage must run unless UPGRADE_MATRIX is unticked (empty params on a new job = on)"
  grep -qF "archive refs/regression/main charts | tar -x -C .regression-um" <<<"$um" || fail_if "tonight's main charts must be unpacked into .regression-um (workspace charts untouched)"
  grep -qF '"UM_CHARTS_DIR=.regression-um/charts"' <<<"$um" || fail_if "the matrix must upgrade TO tonight's main (UM_CHARTS_DIR=.regression-um/charts)"
  grep -qF '"RESULTS_DIR=ci-results/regression/upgrade-matrix"' <<<"$um" || fail_if "results under ci-results/regression/upgrade-matrix (archived)"
  grep -qF '"KIND_PRELOAD=1"' <<<"$um" || fail_if "images must be downloaded once, not by every cluster (Docker Hub limit, build #15)"
  grep -qF "rc = sh(returnStatus: true, script: 'ci/scripts/upgrade-matrix.sh')" <<<"$um" || fail_if "upgrade-matrix.sh must run on the agent itself (Docker for kind), not in docker run"
  grep -qF "else if (rc == 3) { unstable(" <<<"$um" || fail_if "exit 3 -> UNSTABLE"
  grep -qF "else if (rc == 1) { currentBuild.result = 'FAILURE'" <<<"$um" || fail_if "exit 1 -> FAILURE"
  grep -qF 'else { error("upgrade-matrix.sh could not run' <<<"$um" || fail_if "any other exit -> error (never green)"
  grep -qF '"UM_PREFIX=helm-um-n${env.BUILD_NUMBER}-"' <<<"$um" && grep -qF 'docker rm -f -v $left' <<<"$um" || fail_if "finally must remove only this build's clusters (helm-um-n<build>-) WITH their volumes"
  grep -q "UM_SLACK" "$J" && fail_if "one message per run: the upgrade test must not make its own"
  grep -qF "env.UM_STATE = rc == 0 ? 'passed' : rc == 1 ? 'red' : rc == 3 ? 'yellow' : 'error'" <<<"$um" || fail_if "the message must know how the upgrade test ended"
  grep -qF "env.UM_STATE = 'started'" <<<"$um" || fail_if "an upgrade test cut off in the middle must be known as started"
  grep -qF "\"UM_STATE=\${params.UPGRADE_MATRIX == false ? 'off' : (env.UM_STATE ?: 'none')}\"" "$J" || fail_if "stage not reached = none, never passed"
  grep -qF '"JOB_RESULT=${currentBuild.currentResult}"' "$J" || fail_if "the message must know Jenkins' own result"
  grep -qF -- '-e BUILD_URL -e JOB_RESULT -e UM_STATE -e FRESH_STATE -e FEATURES_STATE -e CASES_STATE -e MAIN_REPO ' "$J" || fail_if "the values must reach regression-message.sh"
  [ "$(grep -oE "rm -rf ci-results/regression'|fetch --quiet --no-tags|ci/scripts/regression-message.sh'|writeFile file: msg|^        sendSlack\(msg\)" "$J" | sed 's/^ *//' | paste -sd'|')" = "rm -rf ci-results/regression'|fetch --quiet --no-tags|ci/scripts/regression-message.sh'|writeFile file: msg|sendSlack(msg)" ] \
    || fail_if "order: old results removed, main fetched, message made (or the fallback text), message sent once"
  grep -qF "if (env.UM_NOTE) { currentBuild.description = (currentBuild.description ?: '') + env.UM_NOTE }" "$J" || fail_if "post must keep the upgrade matrix note in the build title"
  grep -q withCredentials <<<"$um" && fail_if "no credential in the Upgrade matrix stage"
  # the three steps on temporary clusters: on by default, after the upgrade matrix, each with its own state for the message
  [ "$(grep -oE "stage\('[^']+'\)" "$J" | paste -sd' ')" = "stage('Regression') stage('Upgrade matrix') stage('Fresh install') stage('Cluster features') stage('PR cluster cases')" ] || fail_if "stages, in this order: Regression, Upgrade matrix, Fresh install, Cluster features, PR cluster cases"
  local p v s x cs; cs=$(sed -n '/^String clusterStep(/,/^}/p' "$J")
  while read -r p v s x; do
    grep -qF "booleanParam(name: '$p', defaultValue: true," "$J" || fail_if "$p must be on by default"
    grep -qF "when { expression { return params.$p != false } }" "$J" || fail_if "$p: the stage must run unless it is unticked"
    grep -qE "steps \{ script \{ env\.$v = 'started'; env\.$v = clusterStep\('$x', [0-9]+\) \} \}" "$J" || fail_if "$p: must run '$x'; cut off in the middle = started"
    grep -qF "\"$s=\${params.$p == false ? 'off' : (env.$v ?: 'none')}\"" "$J" || fail_if "$p: stage not reached = none, never passed"
  done <<<"FRESH_INSTALL CL_FRESH FRESH_STATE fresh-install
CLUSTER_FEATURES CL_FEATURES FEATURES_STATE features
PR_CASES CL_CASES CASES_STATE pr-cases"
  grep -qF 'rc = sh(returnStatus: true, script: "ci/scripts/regression-clusters.sh ${step}")' <<<"$cs" || fail_if "clusterStep: must run regression-clusters.sh on the agent itself"
  grep -qF 'int rc = 2' <<<"$cs" && grep -qF "if (rc == 0) { return 'passed' }" <<<"$cs" || fail_if "clusterStep: only exit 0 is passed"
  grep -qF '"MAIN_REF=refs/regression/main"' <<<"$cs" || fail_if "clusterStep: must test tonight's main"
  grep -qE "if \(rc == 3\) \{ unstable\(.*return 'yellow' \}" <<<"$cs" || fail_if "clusterStep: exit 3 -> UNSTABLE, yellow"
  grep -qF "return rc == 1 ? 'red' : 'error'" <<<"$(grep -A2 -F "currentBuild.result = 'FAILURE'" <<<"$cs")" || fail_if "clusterStep: exit 1 = red, anything else = error, both FAILURE"
  grep -qE 'catchError|catch \(' <<<"$cs" && fail_if "clusterStep: an abort or the time limit must not be swallowed"
  grep -qF '"RUN_ID=n${env.BUILD_NUMBER}"' <<<"$cs" && grep -qF '"CL_LEFT=helm-(e2|cf|sc)-n${env.BUILD_NUMBER}-"' <<<"$cs" && grep -qF 'docker rm -f -v $left' <<<"$cs" || fail_if "clusterStep: finally must remove only this build's clusters WITH their volumes"
  grep -qF "if (env.CL_NOTE) { currentBuild.description = (currentBuild.description ?: '') + env.CL_NOTE }" "$J" || fail_if "post must keep the cluster notes in the build title"
}
t "[jenkinsfile] Helm-regression: regression cron, one at a time, validated params passed by name, exit 0/3/1 -> green/yellow/red, Slack credential only in post, archived, never pushes; H4 upgrade matrix after it on tonight's main" \
  "grep -n 'cron\|rc ==\|credentialsId\|-e ' ci/jenkins/regression.Jenkinsfile" t_jenkinsfile

echo
echo "regression tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
