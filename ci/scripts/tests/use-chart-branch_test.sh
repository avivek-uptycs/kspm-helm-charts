#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/use-chart-branch.sh (C2 – test a developer branch with our tests)
#
# Every situation a developer branch can be in, and what the pipeline must do. The tests never touch
# GitHub: they build a local fake "uptycslabs" repo (bare git repo, main = this checkout incl. your
# uncommitted changes), push crafted developer branches to it, and run the script in a fresh clone
# (= the Jenkins workspace). Your working copy is never touched.
#
# Run (from the repo root; run ci/scripts/validate-schemas.sh once first so the schema cache is warm):
#   docker run --rm --network=host -u $(id -u):$(id -g) -v $PWD:/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/use-chart-branch_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... use-chart-branch_test.sh "conflict"
#
# Each test: Situation = state of the developer branch, Expect = what the pipeline must do + why,
#            Repro = how to see it by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/use-chart-branch.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
SCRIPT=${RUN_SCRIPT:-ci/scripts/use-chart-branch.sh}   # RUN_SCRIPT: a broken copy (use-chart-branch_breaks.sh)
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT

# git identity/config for the fake developers (separate HOME, your git config is not used)
export HOME="$TMPROOT/home"; mkdir -p "$HOME"
git config --global user.name "Fake Developer"; git config --global user.email dev@example.com
git config --global safe.directory '*';         git config --global init.defaultBranch main
git config --global advice.detachedHead false

# Pristine fake upstream: main = this checkout (committed + uncommitted), like uptycslabs main + our CI.
SRC="$TMPROOT/src"; mkdir -p "$SRC"
tar -C "$REPO" --exclude=./.debug --exclude=./ci-results --exclude=./.cache -cf - . | tar -C "$SRC" -xf -
( cd "$SRC" && git add -A && { git diff --cached --quiet || git commit -qm "test base (incl. uncommitted changes)"; } )
git clone -q --bare "$SRC" "$TMPROOT/upstream0.git"
git -C "$TMPROOT/upstream0.git" update-ref refs/heads/main "$(git -C "$SRC" rev-parse HEAD)"
git -C "$TMPROOT/upstream0.git" symbolic-ref HEAD refs/heads/main   # like GitHub: default branch main

# ---------------------------------------------------------------- helpers ---
new_world() {   # fresh fake upstream + fresh Jenkins workspace (clone of main = "helm-automation")
  UP="$TMPROOT/up-$RANDOM$RANDOM.git"; cp -r "$TMPROOT/upstream0.git" "$UP"
  WS="$TMPROOT/ws-$RANDOM$RANDOM"; git clone -q --branch main "file://$UP" "$WS"
  [ -d "$REPO/.cache" ] && cp -r "$REPO/.cache" "$WS/"
  DEV="$TMPROOT/dev-$RANDOM$RANDOM"; git clone -q "file://$UP" "$DEV"
}
# dev_branch <name> <start-ref> <function>: developer creates a branch from <start-ref>, runs <function>
# inside their clone, commits and pushes it to the fake upstream.
dev_branch() {
  ( cd "$DEV" && git fetch -q origin && git checkout -q -B "$1" "origin/$2" && "$3" && git add -A && git commit -qm "dev: $1" && git push -q -f origin "$1" ) \
    || fail_if "test setup: could not create branch $1"
}
# advance_main <function>: someone merges another change to main after the developer branched off.
advance_main() {
  ( cd "$DEV" && git fetch -q origin && git checkout -q -B main origin/main && "$1" && git add -A && git commit -qm "main moved on" && git push -q origin main ) \
    || fail_if "test setup: could not advance main"
}
# dev_pr <N> <start-ref> <function>: like dev_branch, but the commit is pushed ONLY as refs/pull/<N>/head – what
# GitHub makes for a PR. No branch with that code exists in the repo (like a PR from a fork).
dev_pr() {
  ( cd "$DEV" && git fetch -q origin && git checkout -q -B "local-pr-$1" "origin/$2" && "$3" && git add -A && git commit -qm "dev: PR $1" \
      && git push -q -f origin "HEAD:refs/pull/$1/head" ) || fail_if "test setup: could not create PR $1"
}
run_script() { OUT=$(cd "$WS" && "$SCRIPT" "$@" 2>&1); RC=$?; }
run_script_expect() { local e=$1; shift; OUT=$(cd "$WS" && EXPECT_SHA=$e "$SCRIPT" "$@" 2>&1); RC=$?; }   # as started by the PR watcher
want_rc()        { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()      { grep -qF -- "$1" <<<"$OUT" || ERR+="  - message should contain: $1"$'\n'; }
want_no_text()   { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - message must NOT contain: $1"$'\n'; }
want_file()      { [ -e "$WS/$1" ] || ERR+="  - workspace should have $1"$'\n'; }
want_no_file()   { [ ! -e "$WS/$1" ] || ERR+="  - workspace must NOT have $1"$'\n'; }
want_in_file()   { grep -qF -- "$2" "$WS/$1" 2>/dev/null || ERR+="  - $1 should contain: $2"$'\n'; }
want_ws_unchanged() { local c; c=$(git -C "$WS" status --porcelain -- charts)
                      [ -z "$c" ] || ERR+="  - workspace charts/ must be unchanged, but: $(echo $c)"$'\n'; }
want_our_tests() {   # our tests/ folders are exactly the committed ones from helm-automation (no change, nothing extra)
  local c; c=$(git -C "$WS" status --porcelain --untracked-files=all -- charts/k8sosquery/tests charts/kubequery/tests)
  [ -z "$c" ] || fail_if "charts/*/tests differ from helm-automation: $(echo $c)"
}
fail_if()        { ERR+="  - $1"$'\n'; }
pr_check()       { OUT2=$(cd "$WS" && K8S_VERSIONS=1.33.0 ci/scripts/pr-checks.sh "$1" 2>&1); RC2=$?; }
spec_check()     { OUT2=$(cd "$WS" && env "$@" ci/scripts/pr-checks.sh spec 2>&1); RC2=$?; }   # spec_check VAR=value ...
want2()          { grep -qF -- "$1" <<<"$OUT2" || ERR+="  - spec stage output should contain: $1"$'\n'; }
no_want2()       { ! grep -qF -- "$1" <<<"$OUT2" || ERR+="  - spec stage output must NOT contain: $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; OUT2=""
  new_world; "$fn"
  if [ -z "$ERR" ]; then
    PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output of the script (last 20 lines):"; tail -20 <<<"$OUT" | sed 's/^/    | /'
    [ -n "$OUT2" ] && { echo "  Output of pr-checks (last 10 lines):"; tail -10 <<<"$OUT2" | sed 's/^/    | /'; }
  fi
  rm -rf "$UP" "$WS" "$DEV"
}
U() { echo "file://$UP"; }

# small chart edits the fake developers make (run inside their clone)
grace_30()       { sed -i 's/terminationGracePeriodSeconds: 10/terminationGracePeriodSeconds: 30/' charts/kubequery/templates/deployment.yaml; }
grace_60()       { sed -i 's/terminationGracePeriodSeconds: 10/terminationGracePeriodSeconds: 60/' charts/kubequery/templates/deployment.yaml; }
k8s_desc()       { sed -i 's/^description:.*/description: changed on main/' charts/k8sosquery/Chart.yaml; }
add_template()   { printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: dev-new\ndata:\n  a: "1"\n' > charts/kubequery/templates/dev-new.yaml; }
del_template()   { git rm -q charts/kubequery/templates/nginx-secret.yaml; }
doc_only()       { printf '# kubequery\nnotes\n' > charts/kubequery/README.md; }   # docs only – changes nothing installed
both_charts()    { grace_30 && k8s_desc; }
new_chart()      { mkdir -p charts/newchart/templates; printf 'apiVersion: v2\nname: newchart\nversion: 0.1.0\n' > charts/newchart/Chart.yaml; }
del_chart()      { git rm -rq charts/kubequery; }
touch_tests()    { echo "# developer edit" >> charts/k8sosquery/tests/daemonset_test.yaml; }
touch_readme()   { echo "dev note" >> README.md; }
readme_main()    { echo "main note" >> README.md; }
bump_version()   { sed -i 's/^version: .*/version: 9.9.9/' charts/k8sosquery/Chart.yaml; }
touch_helmignore() { echo "*.bak" >> charts/k8sosquery/.helmignore; }
break_label()    { sed -i 's/app: kubequery/app: kq/' charts/kubequery/templates/deployment.yaml; }
break_syntax()   { sed -i '1s/^/{{ if }}\n/' charts/kubequery/templates/serviceaccount.yaml; }
noop()           { echo x > /dev/null; git commit -q --allow-empty -m empty; }

# ======================================================== BRANCH vs MAIN ===

# Situation: CHART_BRANCH=main (nothing to compare, e.g. nightly check of main).
# Expect:    works; says up to date and no chart file differs.
test_branch_is_main() {
  run_script "$(U)" main
  want_rc 0; want_text "branch is up to date with main"; want_text "(none – same chart code as helm-automation)"; want_our_tests
}
t "[branch] CHART_BRANCH=main -> exit 0, 'up to date', no chart differences" \
  "ci/scripts/use-chart-branch.sh <repo> main" test_branch_is_main

# Situation: developer branch made from the latest main, changes the kubequery shutdown grace period.
# Expect:    exit 0; the workspace now has the developer's chart code, our tests untouched,
#            the changed file is listed and the summary file is written for Jenkins.
test_branch_ahead() {
  dev_branch grace main grace_30
  run_script "$(U)" grace
  want_rc 0; want_text "branch is up to date with main"
  want_text " M charts/kubequery/templates/deployment.yaml"
  want_in_file charts/kubequery/templates/deployment.yaml "terminationGracePeriodSeconds: 30"
  want_our_tests
  grep -q "branch:  grace @ " "$WS/ci-results/chart-under-test.txt" 2>/dev/null || fail_if "ci-results/chart-under-test.txt missing or without branch/commit"
}
t "[branch] up-to-date branch changes kubequery grace period 10->30 -> exit 0, change in workspace + listed, our tests kept" \
  "create a branch from main changing terminationGracePeriodSeconds, run the script with it" test_branch_ahead

# Situation: developer branched off, then someone else merged an unrelated change to main.
# Expect:    exit 0; tested COMBINED with latest main: both changes are in the workspace;
#            the note says how far behind the branch is.
test_branch_behind_clean() {
  dev_branch grace main grace_30
  advance_main k8s_desc
  run_script "$(U)" grace
  want_rc 0; want_text "NOTE: the branch is 1 commit(s) behind main; it merges cleanly"
  want_in_file charts/kubequery/templates/deployment.yaml "terminationGracePeriodSeconds: 30"
  want_in_file charts/k8sosquery/Chart.yaml "description: changed on main"
}
t "[branch] branch 1 commit behind main, no conflict -> exit 0, tested together with latest main (both changes present)" \
  "branch from main, then push another change to main, run the script with the branch" test_branch_behind_clean

# Situation: developer did not pull latest main, and main changed the SAME line differently.
# Expect:    exit 1 (build fails), says the branch has not pulled latest main, names the file,
#            gives the git commands, and does NOT change the workspace (nothing tested).
test_branch_conflict() {
  dev_branch grace main grace_30
  advance_main grace_60
  run_script "$(U)" grace
  want_rc 1; want_text "FAILED: branch 'grace' has NOT pulled the latest changes from main."
  want_text "1 commit(s) behind main and conflicts with main in:"
  want_text "charts/kubequery/templates/deployment.yaml"
  want_text "git checkout grace && git pull origin main"; want_text "Nothing was tested"
  want_ws_unchanged
  grep -q "has NOT pulled" "$WS/ci-results/chart-under-test.txt" 2>/dev/null || fail_if "conflict not written to ci-results/chart-under-test.txt"
}
t "[branch][conflict] branch and main change the same line -> exit 1 'has NOT pulled the latest changes from main', file named, workspace unchanged" \
  "branch sets grace 30, main sets grace 60, run the script with the branch" test_branch_conflict

# Situation: conflict only in README.md (outside charts).
# Expect:    still exit 1 – the PR cannot be merged as it is, so the developer must update it first.
test_conflict_outside_charts() {
  dev_branch docs main touch_readme
  advance_main readme_main
  run_script "$(U)" docs
  want_rc 1; want_text "has NOT pulled the latest changes from main"; want_text "README.md"; want_ws_unchanged
}
t "[branch][conflict] conflict only in README.md -> exit 1, README.md named (PR cannot be merged as is)" \
  "branch and main both append to README.md, run the script with the branch" test_conflict_outside_charts

# Situation: branch was already merged into main (main has it + one more commit), helm-automation not updated.
# Expect:    exit 0; note that helm-automation is behind main (snapshots may show already-merged changes).
test_branch_already_merged() {
  dev_branch grace main grace_30
  ( cd "$DEV" && git checkout -q -B main origin/main && git merge -q --no-edit grace && git push -q origin main )
  advance_main k8s_desc
  run_script "$(U)" grace
  want_rc 0; want_text "NOTE: the branch is 1 commit(s) behind main"
  want_text "NOTE: helm-automation is behind main"; want_text "git merge origin/main && ci/scripts/check-snapshots.sh --update"
}
t "[branch] branch already merged to main, helm-automation not updated -> exit 0 + note 'helm-automation is behind main'" \
  "merge a branch into main, run the script with that branch on an old helm-automation checkout" test_branch_already_merged

# ===================================================== WHAT THE BRANCH CHANGES ===

test_adds_template() {
  dev_branch newtpl main add_template
  run_script "$(U)" newtpl
  want_rc 0; want_file charts/kubequery/templates/dev-new.yaml; want_text "charts/kubequery/templates/dev-new.yaml"
}
t "[change] branch adds kubequery template dev-new.yaml -> file in workspace and listed" \
  "branch adds charts/kubequery/templates/dev-new.yaml" test_adds_template

test_deletes_template() {
  dev_branch deltpl main del_template
  run_script "$(U)" deltpl
  want_rc 0; want_no_file charts/kubequery/templates/nginx-secret.yaml
  want_text " D charts/kubequery/templates/nginx-secret.yaml"
}
t "[change] branch deletes kubequery nginx-secret.yaml -> file gone from workspace, listed as D" \
  "branch deletes charts/kubequery/templates/nginx-secret.yaml" test_deletes_template

# Situation: branch adds a third chart we have no profiles/tests for.
# Expect:    warning that it is NOT tested (so nobody assumes it was), our two charts still tested.
test_new_chart() {
  dev_branch newchart main new_chart
  run_script "$(U)" newchart
  want_rc 0; want_text "WARNING: charts/newchart exists on the branch but has no values profiles – NOT tested."
}
t "[change] branch adds charts/newchart without profiles -> exit 0 + WARNING 'NOT tested'" \
  "branch adds charts/newchart/Chart.yaml" test_new_chart

# Situation: branch deletes the kubequery chart.
# Expect:    exit 2 – our kubequery tests cannot run; say so instead of reporting kubequery as passed.
test_deletes_chart() {
  dev_branch delchart main del_chart
  run_script "$(U)" delchart
  want_rc 2; want_text "charts/kubequery/Chart.yaml not found on delchart + main"; want_ws_unchanged
}
t "[change] branch deletes the whole kubequery chart -> exit 2 'Chart.yaml not found', workspace unchanged" \
  "branch runs git rm -r charts/kubequery" test_deletes_chart

# Situation: developer edits a test file of ours on their branch (e.g. to make it pass).
# Expect:    ignored with a WARNING; our tests from helm-automation are used unchanged.
test_branch_changes_tests() {
  dev_branch tests main touch_tests
  run_script "$(U)" tests
  want_rc 0; want_text "WARNING: the branch changes files under charts/<chart>/tests/ – IGNORED"
  want_text "charts/k8sosquery/tests/daemonset_test.yaml"; want_our_tests
}
t "[change] branch edits charts/k8sosquery/tests/daemonset_test.yaml -> IGNORED with WARNING, our tests kept" \
  "branch appends a line to charts/k8sosquery/tests/daemonset_test.yaml" test_branch_changes_tests

test_only_non_chart_files() {
  dev_branch docs main touch_readme
  run_script "$(U)" docs
  want_rc 0; want_text "(none – same chart code as helm-automation)"
}
t "[change] branch changes only README.md -> exit 0, 'none – same chart code'" \
  "branch appends to README.md" test_only_non_chart_files

test_only_version_bump() {
  dev_branch bump main bump_version
  run_script "$(U)" bump
  want_rc 0; want_text " M charts/k8sosquery/Chart.yaml"; want_in_file charts/k8sosquery/Chart.yaml "version: 9.9.9"
}
t "[change] branch bumps only k8sosquery Chart.yaml version -> exit 0, Chart.yaml listed and replaced" \
  "branch sets version: 9.9.9 in charts/k8sosquery/Chart.yaml" test_only_version_bump

# Situation: branch changes .helmignore. Ours is kept on purpose (it keeps tests/ out of the package).
test_branch_changes_helmignore() {
  dev_branch hi main touch_helmignore
  run_script "$(U)" hi
  want_rc 0; want_no_text ".helmignore"
  grep -q '^tests/' "$WS/charts/k8sosquery/.helmignore" || fail_if "our .helmignore (with tests/) was replaced"
}
t "[change] branch edits k8sosquery .helmignore -> ours kept (still ignores tests/), not listed" \
  "branch appends *.bak to charts/k8sosquery/.helmignore" test_branch_changes_helmignore

# ================================================================= BAD INPUT ===

test_branch_missing() {
  run_script "$(U)" does-not-exist
  want_rc 2; want_text "could not fetch branch 'does-not-exist'"; want_text "Check the branch name (case matters)"; want_ws_unchanged
}
t "[input] branch does-not-exist -> exit 2 'could not fetch branch', hint about the name" \
  "ci/scripts/use-chart-branch.sh <repo> does-not-exist" test_branch_missing

test_branch_case() {
  dev_branch Feature-X main grace_30
  run_script "$(U)" feature-x
  want_rc 2; want_text "could not fetch branch 'feature-x'"
}
t "[input] branch is Feature-X but typed feature-x -> exit 2 (names are case sensitive)" \
  "push branch Feature-X, run the script with feature-x" test_branch_case

test_branch_with_slash() {
  dev_branch feature/grace main grace_30
  run_script "$(U)" feature/grace
  want_rc 0; want_in_file charts/kubequery/templates/deployment.yaml "terminationGracePeriodSeconds: 30"
}
t "[input] branch name with slash feature/grace -> works" \
  "push branch feature/grace, run the script with it" test_branch_with_slash

# Situation: someone types a branch name with spaces or shell characters into the Jenkins field.
# Expect:    exit 2 'not a valid branch name'; nothing is executed (no file 'pwned' appears).
test_branch_injection() {
  local bname
  for bname in "bad name" 'x;touch pwned' '$(touch pwned)' '--upload-pack=touch pwned' '-x' 'a..b'; do
    run_script "$(U)" "$bname"
    [ "$RC" = 2 ] || fail_if "name [$bname]: expected exit 2, got $RC"
    grep -qF "is not a valid branch name" <<<"$OUT" || fail_if "name [$bname]: no 'not a valid branch name' message"
  done
  [ ! -e "$WS/pwned" ] && [ ! -e pwned ] || fail_if "a command from the branch name was executed (file pwned exists)"
}
t "[input][security] branch names with spaces, ';', \$( ), --upload-pack, leading -, '..' -> exit 2 'not a valid branch name', nothing executed" \
  "ci/scripts/use-chart-branch.sh <repo> 'x;touch pwned'" test_branch_injection

test_wrong_repo() {
  run_script "file://$TMPROOT/no-such-repo.git" main
  want_rc 2; want_text "could not fetch branch 'main'"; want_text "repo URL is right"
}
t "[input] wrong repo URL -> exit 2 'could not fetch', hint to check the URL" \
  "ci/scripts/use-chart-branch.sh https://github.com/wrong/repo.git main" test_wrong_repo

test_repo_without_main() {
  dev_branch grace main grace_30
  git -C "$UP" symbolic-ref HEAD refs/heads/grace; git -C "$UP" update-ref -d refs/heads/main
  run_script "$(U)" grace
  want_rc 2; want_text "could not fetch branch 'main'"
}
t "[input] repo has no main branch -> exit 2 'could not fetch branch main'" \
  "use a fork that has no main branch" test_repo_without_main

test_usage() {
  run_script;                 want_rc 2; want_text "Usage:"
  run_script "$(U)";          want_rc 2; want_text "Usage:"
  run_script "$(U)" "";       want_rc 2; want_text "Usage:"
  run_script "" main;         want_rc 2; want_text "Usage:"
  run_script "$(U)" main x;   want_rc 2; want_text "Usage:"
}
t "[input][usage] no args / one arg / empty branch / empty repo / three args -> exit 2 with usage" \
  "ci/scripts/use-chart-branch.sh" test_usage

test_wrong_folder() {
  OUT=$(cd "$WS/ci" && ../$SCRIPT "$(U)" main 2>&1); RC=$?
  want_rc 2; want_text "run from the repo root"
}
t "[input][usage] started from ci/ -> exit 2 'run from the repo root'" \
  "cd ci && ../ci/scripts/use-chart-branch.sh <repo> main" test_wrong_folder

# =========================================================== WORKSPACE REUSE ===

# Situation: Jenkins reuses the workspace: build 1 tests a branch that ADDS a template, build 2 another branch.
# Expect:    build 2 does not see build 1's extra template (even without git clean), our tests intact.
test_workspace_reuse() {
  dev_branch first main add_template
  dev_branch second main grace_30
  run_script "$(U)" first;  want_rc 0; want_file charts/kubequery/templates/dev-new.yaml
  run_script "$(U)" second; want_rc 0
  want_no_file charts/kubequery/templates/dev-new.yaml
  want_in_file charts/kubequery/templates/deployment.yaml "terminationGracePeriodSeconds: 30"
  want_our_tests
}
t "[workspace] branch 'first' adds a template, then branch 'second' in the same workspace -> no leftover from 'first'" \
  "run the script twice in one checkout with two different branches" test_workspace_reuse

# ================================================== END TO END (with pr-checks) ===

# Situation: branch breaks something our unit tests protect (Deployment label renamed).
# Expect:    the branch step passes, then the unit stage FAILS – a real regression is caught.
test_e2e_regression() {
  dev_branch label main break_label
  run_script "$(U)" label; want_rc 0
  pr_check unit
  [ "$RC2" = 1 ] || fail_if "unit stage should FAIL for a renamed Deployment label, got exit $RC2"
  grep -qF "STAGE unit: FAILED" <<<"$OUT2" || fail_if "no 'STAGE unit: FAILED'"
}
t "[e2e] branch renames kubequery label app: kubequery -> kq -> unit stage FAILED (regression caught)" \
  "branch with the label change, run the script, then ci/scripts/pr-checks.sh unit" test_e2e_regression

# Situation: branch adds a NEW feature – a new resource (ConfigMap dev-new) no existing test knows about yet.
# Expect:    unit, lint, schemas PASS; only snapshots differ (Jenkins shows UNSTABLE: reviewer approves the new
#            output, QA adds tests for it from the PR's spec).
test_e2e_new_feature() {
  dev_branch newfeature main add_template
  run_script "$(U)" newfeature; want_rc 0
  for s in lint unit schemas; do pr_check $s; [ "$RC2" = 0 ] || fail_if "$s should PASS for a new feature, got exit $RC2"; done
  pr_check snapshots
  [ "$RC2" = 1 ] || fail_if "snapshots should differ (exit 1), got $RC2"
  grep -qF "dev-new" <<<"$OUT2" || fail_if "snapshot diff should show the new ConfigMap dev-new"
}
t "[e2e] branch adds a new resource (new feature) -> lint/unit/schemas PASS, only snapshots differ (review in Jenkins)" \
  "branch adding templates/dev-new.yaml, run the script, then ci/scripts/pr-checks.sh all" test_e2e_new_feature

# Situation: branch makes an intended change to EXISTING behaviour (kubequery grace period 10 -> 30).
# Expect:    unit FAILS naming the guarding test "[basics] pod stop -> terminationGracePeriodSeconds 10" (every
#            rendered value has a unit test – 100% coverage goal), snapshots differ too. QA checks the PR's spec:
#            intended -> update the test with the reason; not intended -> regression, PR goes back.
test_e2e_intended_change() {
  dev_branch grace main grace_30
  run_script "$(U)" grace; want_rc 0
  for s in lint schemas; do pr_check $s; [ "$RC2" = 0 ] || fail_if "$s should PASS, got exit $RC2"; done
  pr_check unit
  [ "$RC2" = 1 ] || fail_if "unit should FAIL (the grace period is guarded by a unit test), got $RC2"
  grep -qF "terminationGracePeriodSeconds 10" <<<"$OUT2" || fail_if "unit output should name the test '[basics] pod stop -> terminationGracePeriodSeconds 10'"
  pr_check snapshots
  [ "$RC2" = 1 ] || fail_if "snapshots should differ (exit 1), got $RC2"
  grep -qF "terminationGracePeriodSeconds" <<<"$OUT2" || fail_if "snapshot diff should show terminationGracePeriodSeconds"
}
t "[e2e] branch changes existing value grace 10->30 -> unit FAILS naming the guarding test, snapshots differ, lint/schemas PASS" \
  "branch with the grace change, run the script, then ci/scripts/pr-checks.sh all" test_e2e_intended_change

# ================================================ D6: a chart change needs a spec ===

# Situation: branch changes a kubequery template (grace 10 -> 30); Jenkins runs with CHART_BRANCH and NO SPEC_FILE.
# Expect:    Spec stage INCOMPLETE (exit 3, Jenkins yellow) naming the chart and the changed file, saying it is not a
#            failure of the change and not a full pass, how to fix it; JUnit lists it as skipped with the reason, never
#            as passed or failed (D6, changed from FAILED on 2026-12-17).
test_d6_no_spec() {
  dev_branch grace main grace_30
  run_script "$(U)" grace; want_rc 0
  spec_check CHART_BRANCH=grace
  [ "$RC2" = 3 ] || fail_if "spec stage should be INCOMPLETE (exit 3) for a chart change without a spec, got $RC2"
  want2 "chart branch grace changes: kubequery"; want2 "  charts/kubequery/templates/deployment.yaml"
  want2 "INCOMPLETE  the branch changes charts/ (kubequery) but SPEC_FILE is empty – its NEW behaviour is not tested yet"
  want2 "This is NOT a failure of the change"; want2 "It is also NOT a full pass"
  want2 "fix: write ci/specs/pr-<PR number>.yaml"
  want2 "STAGE spec: INCOMPLETE – the change's new behaviour is not tested yet (no spec)"
  no_want2 "STAGE spec: FAILED"; no_want2 "STAGE spec: PASSED"
  grep -qF 'name="chart change has a spec"><skipped message="INCOMPLETE: the change to charts/ (kubequery) has no spec' "$WS/ci-results/junit-spec.xml" 2>/dev/null \
    || fail_if "junit-spec.xml must list 'chart change has a spec' as skipped with the INCOMPLETE reason (not a failure, not a pass)"
  grep -qF '<failure' "$WS/ci-results/junit-spec.xml" 2>/dev/null && fail_if "junit-spec.xml must not count a missing spec as a failure"
}
t "[d6] branch changes a kubequery template, no SPEC_FILE -> spec stage INCOMPLETE (exit 3, JUnit skipped, not failed) naming the file" \
  "branch with grace 10->30, run the script, then CHART_BRANCH=grace ci/scripts/pr-checks.sh spec" test_d6_no_spec

# Situation: branch changes only docs (charts/kubequery/README.md); no SPEC_FILE.
# Expect:    PASSED, "no spec needed" – *.md changes nothing that is installed. Also: no CHART_BRANCH and no SPEC_FILE
#            -> nothing to check (as before D6).
test_d6_docs_only() {
  dev_branch docs main doc_only
  run_script "$(U)" docs; want_rc 0
  want_file charts/kubequery/README.md
  spec_check CHART_BRANCH=docs
  [ "$RC2" = 0 ] || fail_if "a docs-only branch needs no spec, got exit $RC2"
  want2 "chart branch docs changes: no chart file"; want2 "no chart file changed (only tests/docs) – no spec needed"
  spec_check
  [ "$RC2" = 0 ] || fail_if "no CHART_BRANCH, no SPEC_FILE must pass, got $RC2"; want2 "SPEC_FILE not set – no PR spec to check"
}
t "[d6] docs-only branch (README.md) without spec -> PASSED, no spec needed; no branch + no spec -> nothing to check" \
  "branch adding charts/kubequery/README.md, run the script, then CHART_BRANCH=docs ci/scripts/pr-checks.sh spec" test_d6_docs_only

# Situation: branch changes kubequery; the spec (pr-21) says charts: [kubequery] – then a copy of it says [k8sosquery].
# Expect:    [kubequery] -> the new check "charts: match the charts the branch changes (kubequery)" is ok and the spec
#            PASSES; [k8sosquery] -> FAILED twice over: kubequery changed but not listed, k8sosquery listed but unchanged.
test_d6_spec_charts_match() {
  dev_branch grace main grace_30
  run_script "$(U)" grace; want_rc 0
  spec_check CHART_BRANCH=grace SPEC_FILE=ci/specs/pr-21.yaml
  [ "$RC2" = 0 ] || fail_if "spec pr-21 (charts: [kubequery]) for a kubequery branch should PASS, got $RC2"
  want2 "ok    charts: match the charts the branch changes (kubequery)"
  (cd "$WS" && yq -i '.charts = ["k8sosquery"]' ci/specs/pr-21.yaml)
  spec_check CHART_BRANCH=grace SPEC_FILE=ci/specs/pr-21.yaml
  [ "$RC2" = 1 ] || fail_if "spec listing k8sosquery for a kubequery branch should FAIL, got $RC2"
  want2 "FAIL  charts: match the charts the branch changes (kubequery)"
  want2 "the branch changes charts/kubequery (charts/kubequery/templates/deployment.yaml ...) but charts: [k8sosquery] does not list kubequery – add it"
  want2 "charts: lists k8sosquery, but the branch changes nothing in charts/k8sosquery – remove it"
}
t "[d6] spec charts: [kubequery] for a kubequery branch -> ok; [k8sosquery] -> FAILED (missing + not changed)" \
  "CHART_BRANCH=grace SPEC_FILE=ci/specs/pr-21.yaml ci/scripts/pr-checks.sh spec (then charts: [k8sosquery])" test_d6_spec_charts_match

# Situation: branch adds a NEW template file (git does not track it in the workspace) and changes k8sosquery's
#            Chart.yaml – both charts; no spec. Then without CHART_BRANCH, only SPEC_FILE (no branch: no match check).
# Expect:    both charts named, the new file listed (git diff alone would miss it); FAILED without a spec.
#            SPEC_FILE alone: the old D3 check, no "charts: match" line.
test_d6_new_file_both_charts() {
  dev_branch two main both_charts
  ( cd "$DEV" && git checkout -q two && add_template && git add -A && git commit -qm "dev: new template" && git push -q -f origin two ) || fail_if "setup"
  run_script "$(U)" two; want_rc 0
  spec_check CHART_BRANCH=two
  [ "$RC2" = 3 ] || fail_if "two charts changed, no spec -> INCOMPLETE (exit 3), got $RC2"
  want2 "chart branch two changes: k8sosquery kubequery"
  want2 "  charts/kubequery/templates/dev-new.yaml"; want2 "  charts/k8sosquery/Chart.yaml"
  spec_check SPEC_FILE=ci/specs/pr-21.yaml
  [ "$RC2" = 0 ] || fail_if "SPEC_FILE alone (no branch) should pass the D3 checks, got $RC2"
  no_want2 "charts: match"
}
t "[d6] branch adds an untracked template + changes the other chart -> both charts and the new file named; SPEC_FILE alone = no match check" \
  "branch with grace + k8sosquery Chart.yaml + templates/dev-new.yaml, CHART_BRANCH=two ci/scripts/pr-checks.sh spec" test_d6_new_file_both_charts

# Situation: CHART_BRANCH set, but the Chart branch stage did not run (no refs/chart-under-test/main).
# Expect:    exit 2 with the reason – never "no chart file changed" when the change could not be measured.
test_d6_missing_ref() {
  spec_check CHART_BRANCH=grace
  [ "$RC2" = 2 ] || fail_if "missing refs/chart-under-test/main must be exit 2, got $RC2"
  want2 "ERROR: refs/chart-under-test/main is missing"; no_want2 "no spec needed"
}
t "[d6] CHART_BRANCH without the Chart branch step (no main ref) -> exit 2, never 'no spec needed'" \
  "CHART_BRANCH=grace ci/scripts/pr-checks.sh spec in a fresh workspace" test_d6_missing_ref

# Situation: branch has a template syntax error.
# Expect:    lint FAILS (and nothing reports PASSED for lint).
test_e2e_syntax_error() {
  dev_branch syntax main break_syntax
  run_script "$(U)" syntax; want_rc 0
  pr_check lint
  [ "$RC2" = 1 ] || fail_if "lint should FAIL for a template syntax error, got exit $RC2"
}
t "[e2e] branch with template syntax error in kubequery serviceaccount.yaml -> lint stage FAILED" \
  "branch adds '{{ if }}' to charts/kubequery/templates/serviceaccount.yaml, run the script, then pr-checks.sh lint" test_e2e_syntax_error

# ======================================================== PULL REQUESTS (P1) ===
# CHART_BRANCH=pr/<N> = the PR's newest commit, read from refs/pull/<N>/head (GitHub keeps it for open, closed and
# merged PRs, also from forks). In these tests the PR's code exists ONLY under refs/pull/<N>/head.

# Situation: PR #7 (made from the latest main, e.g. from a fork) changes the kubequery grace period.
# Expect:    exit 0; the PR's chart code is in the workspace, our tests kept; the summary names PR #7, its ref and commit.
test_pr_ok() {
  dev_pr 7 main grace_30
  run_script "$(U)" pr/7
  want_rc 0; want_text "Fetching PR #7 and main from"
  want_text "PR:      #7 (refs/pull/7/head) @ $(git -C "$UP" rev-parse refs/pull/7/head)"
  want_text " M charts/kubequery/templates/deployment.yaml"; want_text "branch is up to date with main"
  want_in_file charts/kubequery/templates/deployment.yaml "terminationGracePeriodSeconds: 30"
  want_in_file ci-results/chart-under-test.txt "PR:      #7 (refs/pull/7/head) @ "
  want_no_text "branch:  pr/7"
  want_our_tests
}
t "[pr] CHART_BRANCH=pr/7, PR code only under refs/pull/7/head (like a fork PR) -> exit 0, PR's chart code tested, summary 'PR: #7 (refs/pull/7/head) @ <commit>'" \
  "push a commit to refs/pull/7/head of a repo, run: ci/scripts/use-chart-branch.sh <repo> pr/7" test_pr_ok

# Situation: PR #7 is 1 commit behind main, no conflict.
# Expect:    exit 0; tested combined with latest main (both changes in the workspace).
test_pr_behind_clean() {
  dev_pr 7 main grace_30
  advance_main k8s_desc
  run_script "$(U)" pr/7
  want_rc 0; want_text "NOTE: the branch is 1 commit(s) behind main; it merges cleanly"
  want_in_file charts/kubequery/templates/deployment.yaml "terminationGracePeriodSeconds: 30"
  want_in_file charts/k8sosquery/Chart.yaml "description: changed on main"
}
t "[pr] PR 1 commit behind main, no conflict -> exit 0, tested together with latest main" \
  "PR from main, then push another change to main, run the script with pr/<N>" test_pr_behind_clean

# Situation: PR #7 and main change the same line.
# Expect:    exit 1, 'PR #7 has NOT pulled the latest changes from main', the file named, git help without a made-up
#            branch name (the PR's branch is not known from refs/pull), workspace unchanged, written to the summary.
test_pr_conflict() {
  dev_pr 7 main grace_30
  advance_main grace_60
  run_script "$(U)" pr/7
  want_rc 1; want_text "FAILED: PR #7 has NOT pulled the latest changes from main."
  want_text "charts/kubequery/templates/deployment.yaml"
  want_text "git checkout <the PR's branch> && git pull origin main"; want_no_text "git checkout pr/7"
  want_text "Nothing was tested"; want_ws_unchanged
  grep -q "PR #7 has NOT pulled" "$WS/ci-results/chart-under-test.txt" 2>/dev/null || fail_if "conflict not written to ci-results/chart-under-test.txt"
}
t "[pr][conflict] PR and main change the same line -> exit 1 'PR #7 has NOT pulled the latest changes from main', file named, workspace unchanged" \
  "PR sets grace 30, main sets grace 60, run the script with pr/<N>" test_pr_conflict

# Situation: CHART_BRANCH=pr/999, no such PR.
# Expect:    exit 2, says which PR and ref could not be fetched and to check the number; workspace unchanged.
test_pr_missing() {
  run_script "$(U)" pr/999
  want_rc 2; want_text "ERROR: could not fetch PR #999 (refs/pull/999/head)"; want_text "Check the PR number"
  want_ws_unchanged
}
t "[pr] pr/999 does not exist -> exit 2 'could not fetch PR #999 (refs/pull/999/head)', check the number, workspace unchanged" \
  "ci/scripts/use-chart-branch.sh <repo> pr/999" test_pr_missing

# Situation: PR number written wrongly: pr/0 or pr/007.
# Expect:    exit 2 'not a PR number' before anything is fetched (pr/007 must not silently mean PR #7).
test_pr_bad_number() {
  dev_pr 7 main grace_30
  local n
  for n in pr/0 pr/007; do
    run_script "$(U)" "$n"
    want_rc 2; want_text "ERROR: '$n' is not a PR number"; want_no_text "Fetching"
  done
  want_ws_unchanged
}
t "[pr] pr/0 and pr/007 -> exit 2 'is not a PR number', nothing fetched (no silent PR #7)" \
  "ci/scripts/use-chart-branch.sh <repo> pr/007" test_pr_bad_number

# Situation: names that only look like a PR: pr/abc and pr/7/x are branches (git allows them).
# Expect:    they are fetched as branches – a real branch pr/abc is tested as a branch, not as a PR.
test_pr_lookalike_branch() {
  dev_branch pr/abc main grace_30
  run_script "$(U)" pr/abc
  want_rc 0; want_text "branch:  pr/abc @ "; want_no_text "PR:"
  run_script "$(U)" pr/7/x
  want_rc 2; want_text "could not fetch branch 'pr/7/x'"
}
t "[pr] pr/abc and pr/7/x are branch names, not PRs -> fetched as branches" \
  "create branch pr/abc, run the script with pr/abc" test_pr_lookalike_branch

# Situation: the repo has a branch named pr/7 AND a PR #7.
# Expect:    exit 2 'ambiguous' – never guess which one was meant; nothing tested.
test_pr_ambiguous() {
  dev_pr 7 main grace_30
  dev_branch pr/7 main k8s_desc
  run_script "$(U)" pr/7
  want_rc 2; want_text "ERROR: 'pr/7' is ambiguous"; want_no_text "Fetching"; want_ws_unchanged
}
t "[pr] branch named pr/7 and PR #7 both exist -> exit 2 'ambiguous', nothing tested" \
  "create branch pr/7 and refs/pull/7/head, run the script with pr/7" test_pr_ambiguous

# Situation: PR changes a template, no SPEC_FILE (today's state until specs are drafted automatically).
# Expect:    the D6 spec stage works the same with a PR: INCOMPLETE (exit 3), names the PR's changed chart file.
test_pr_d6() {
  dev_pr 7 main grace_30
  run_script "$(U)" pr/7; want_rc 0
  spec_check CHART_BRANCH=pr/7
  [ "$RC2" = 3 ] || fail_if "spec stage should be INCOMPLETE (exit 3) for a PR changing charts without a spec, got $RC2"
  want2 "chart branch pr/7 changes: kubequery"; want2 "  charts/kubequery/templates/deployment.yaml"
  want2 "STAGE spec: INCOMPLETE"
}
t "[pr][d6] PR changes a kubequery template, no SPEC_FILE -> spec stage INCOMPLETE naming the file" \
  "run the script with pr/<N>, then CHART_BRANCH=pr/<N> ci/scripts/pr-checks.sh spec" test_pr_d6

# ================================================ SUPERSEDED (P2: EXPECT_SHA from the PR watcher) ===

# Situation: the watcher started this run for PR #7 at its newest commit, and the PR is still there.
# Expect:    tested normally (exit 0).
test_expect_sha_same() {
  dev_pr 7 main grace_30
  run_script_expect "$(git -C "$UP" rev-parse refs/pull/7/head)" "$(U)" pr/7
  want_rc 0; want_no_text "SUPERSEDED"
  want_in_file charts/kubequery/templates/deployment.yaml "terminationGracePeriodSeconds: 30"
}
t "[superseded] EXPECT_SHA = PR #7's current commit -> exit 0, tested" \
  "EXPECT_SHA=<refs/pull/7/head> ci/scripts/use-chart-branch.sh <repo> pr/7" test_expect_sha_same

# Situation: run started for PR #7 at commit A; the developer pushed commit B before the run fetched the PR.
# Expect:    exit 4 'SUPERSEDED' naming both commits, says the newer run tests it, nothing tested (workspace
#            unchanged), the reason in the summary file.
test_expect_sha_moved() {
  dev_pr 7 main grace_30
  local old; old=$(git -C "$UP" rev-parse refs/pull/7/head)
  dev_pr 7 main grace_60
  local new; new=$(git -C "$UP" rev-parse refs/pull/7/head)
  run_script_expect "$old" "$(U)" pr/7
  want_rc 4; want_text "SUPERSEDED: PR #7 has moved on – this run was started for ${old:0:7}, it is now at ${new:0:7}"
  want_text "Nothing was tested in this run."; want_ws_unchanged
  want_in_file ci-results/chart-under-test.txt "SUPERSEDED: PR #7 has moved on"
}
t "[superseded] EXPECT_SHA = an older commit of PR #7 -> exit 4 'SUPERSEDED', both commits named, nothing tested" \
  "push two commits to refs/pull/7/head, EXPECT_SHA=<first> ci/scripts/use-chart-branch.sh <repo> pr/7" test_expect_sha_moved

# Situation: EXPECT_SHA is not a full commit id (short, upper case, text).
# Expect:    exit 2 before anything is fetched – a short id could match the wrong commit.
test_expect_sha_bad() {
  dev_pr 7 main grace_30
  local e
  for e in abc1234 "$(git -C "$UP" rev-parse refs/pull/7/head | tr a-f A-F)" "not-a-sha"; do
    run_script_expect "$e" "$(U)" pr/7
    want_rc 2; want_text "ERROR: EXPECT_SHA must be a full 40-character lowercase commit id"; want_no_text "Fetching"
  done
  want_ws_unchanged
}
t "[superseded] EXPECT_SHA short / upper case / text -> exit 2 before fetching" \
  "EXPECT_SHA=abc1234 ci/scripts/use-chart-branch.sh <repo> pr/7" test_expect_sha_bad

# ================================================================ JENKINSFILE ===

test_jenkinsfile() {
  J="$REPO/Jenkinsfile"
  grep -q "git clean -ffdxq -e .cache/" "$J"                       || fail_if "workspace not cleaned at build start"
  grep -q 'use-chart-branch.sh "\\$CHART_REPO" "\\$CHART_BRANCH"' "$J" || fail_if "Chart branch stage does not call use-chart-branch.sh with quoted params"
  grep -q 'catchError(' <<<"$(sed -n "/stage('Chart branch')/,/^    }/p" "$J")" && fail_if "Chart branch stage must NOT use catchError (a conflict must stop the build)"
  grep -q "prCheck('snapshots', env.CHART_BRANCH ? 'UNSTABLE' : 'FAILURE')" "$J" || fail_if "snapshots not UNSTABLE for developer branches"
  grep -q "ci-results/\*.txt" "$J"                                 || fail_if "chart-under-test.txt not archived"
  grep -qF 'cb ==~ /pr\/[0-9]+/ ? "charts: PR #${cb.substring(3)}"' "$J" || fail_if "build title does not say 'charts: PR #<N>' for pr/<N>"
  grep -qF "ci-results/chart-under-test.txt | head -1''').trim()" "$J" || fail_if "build title does not get the tested commit from chart-under-test.txt"
  grep -qF 'currentBuild.description += " @ ${sha}"' "$J"           || fail_if "tested commit not added to the build title"
  grep -qF 'or a pull request as pr/<number>' "$J"                  || fail_if "CHART_BRANCH help does not mention pr/<number>"
  grep -qF "string(name: 'PR_SHA', defaultValue: ''," "$J"           || fail_if "no PR_SHA parameter (set by the PR watcher)"
  grep -qF "PR_SHA          = \"\${(params.PR_SHA ?: '').trim()}\"" "$J" || fail_if "PR_SHA not trimmed into the environment"
  local cb; cb=$(sed -n "/stage('Chart branch')/,/^    }/p" "$J")
  grep -qF -- '-e EXPECT_SHA="\$PR_SHA"' <<<"$cb"                   || fail_if "PR_SHA not passed to use-chart-branch.sh as EXPECT_SHA"
  grep -qF 'if (rc == 4) {' <<<"$cb"                               || fail_if "exit 4 (superseded) not handled"
  grep -qF "currentBuild.result = 'NOT_BUILT'" <<<"$cb"            || fail_if "a superseded run must be NOT_BUILT (grey), not red"
  grep -qF "error('SUPERSEDED: " <<<"$cb"                          || fail_if "a superseded run must stop (no stage may test the old commit)"
  grep -qF "' – superseded by a newer commit, not tested'" <<<"$cb" || fail_if "superseded not in the build title"
  grep -qF '} else if (rc != 0) {' <<<"$cb"                        || fail_if "other exit codes of use-chart-branch.sh must still stop the build"
}
t "[jenkinsfile] workspace cleaned, branch stage stops build on conflict, snapshots UNSTABLE for branches, summary archived" \
  "grep -n 'git clean\\|use-chart-branch\\|UNSTABLE\\|ci-results' Jenkinsfile" test_jenkinsfile

# ================================================================== ORIGIN ===
# Piece 8b: cluster scenarios run PR code only when it PROVABLY comes from uptycslabs/kspm-helm-charts. Anything not
# proven is "fork" (fail closed). The repos here are file:// URLs: REPO_SLUG says which GitHub repo they stand for;
# GITHUB_API=file://<dir> serves a fake API answer (curl reads file:// URLs).
api_pr() {  # api_pr <N> <head repo full_name or ""> <head sha>  -> fake GitHub answer for pulls/<N>
  mkdir -p "$TMPROOT/api/repos/uptycslabs/kspm-helm-charts/pulls"
  jq -n --arg r "$2" --arg s "$3" '{head: {sha: $s, repo: (if $r == "" then null else {full_name: $r} end)}}' \
    > "$TMPROOT/api/repos/uptycslabs/kspm-helm-charts/pulls/$1"; }
run_origin() { OUT=$(cd "$WS" && REPO_SLUG=${SLUGV-uptycslabs/kspm-helm-charts} GITHUB_API="file://$TMPROOT/api" "$SCRIPT" "$@" 2>&1); RC=$?; }
o_branch() { dev_branch feat main grace_30; SLUGV=Uptycslabs/KSPM-helm-charts run_origin "$(U)" feat; want_rc 0
  want_in_file ci-results/chart-under-test.txt "origin:  upstream (branch of uptycslabs/kspm-helm-charts)"; }
t "[origin] branch of uptycslabs/kspm-helm-charts (name case ignored) -> origin: upstream" "REPO_SLUG=uptycslabs/kspm-helm-charts ci/scripts/use-chart-branch.sh <repo> feat" o_branch
o_pr_up() { dev_pr 7 main grace_30; api_pr 7 uptycslabs/kspm-helm-charts "$(git -C "$UP" rev-parse refs/pull/7/head)"; run_origin "$(U)" pr/7; want_rc 0
  want_in_file ci-results/chart-under-test.txt "origin:  upstream (the PR's branch is in uptycslabs/kspm-helm-charts)"; }
t "[origin] PR whose branch is in uptycslabs, same head commit -> origin: upstream" "fake API pulls/7 head.repo = uptycslabs/kspm-helm-charts" o_pr_up
o_pr_fork() { dev_pr 7 main grace_30; api_pr 7 someone/kspm-helm-charts "$(git -C "$UP" rev-parse refs/pull/7/head)"; run_origin "$(U)" pr/7; want_rc 0
  want_in_file ci-results/chart-under-test.txt "origin:  fork (the PR's branch is in someone/kspm-helm-charts)"; }
t "[origin] PR from a fork -> origin: fork, still tested (render checks run)" "fake API pulls/7 head.repo = someone/kspm-helm-charts" o_pr_fork
o_pr_deleted() { dev_pr 7 main grace_30; api_pr 7 "" "$(git -C "$UP" rev-parse refs/pull/7/head)"; run_origin "$(U)" pr/7
  want_in_file ci-results/chart-under-test.txt "origin:  fork (the PR's head repo is unknown (deleted fork?))"; }
t "[origin] PR whose fork was deleted (head.repo null) -> origin: fork" "fake API head.repo null" o_pr_deleted
o_pr_noapi() { rm -rf "$TMPROOT/api"; dev_pr 7 main grace_30; run_origin "$(U)" pr/7; want_rc 0
  want_in_file ci-results/chart-under-test.txt "origin:  fork (GitHub API did not answer – cannot prove the PR's branch is in uptycslabs/kspm-helm-charts)"; }
t "[origin] GitHub API down / rate-limited -> origin: fork (fail closed), the run still goes on" "no fake API answer" o_pr_noapi
o_pr_moved() { dev_pr 7 main grace_30; api_pr 7 uptycslabs/kspm-helm-charts 1111111111111111111111111111111111111111; run_origin "$(U)" pr/7
  want_in_file ci-results/chart-under-test.txt "origin:  fork (GitHub's head commit 1111111 is not the fetched"; }
t "[origin] API head commit differs from the fetched one (PR moved) -> origin: fork" "fake API head.sha differs" o_pr_moved
o_other() { dev_branch feat main grace_30; SLUGV=someone/kspm-helm-charts run_origin "$(U)" feat
  want_in_file ci-results/chart-under-test.txt "origin:  fork (repo $(U) is not uptycslabs/kspm-helm-charts)"; }
t "[origin] CHART_REPO is another repo (a developer fork) -> origin: fork" "REPO_SLUG=someone/kspm-helm-charts" o_other
o_plain() { dev_branch feat main grace_30; run_script "$(U)" feat; want_in_file ci-results/chart-under-test.txt "origin:  fork (repo $(U) is not uptycslabs"; }
t "[origin] file:// repo with no slug -> origin: fork (a URL that is not GitHub is never upstream)" "ci/scripts/use-chart-branch.sh file://... feat" o_plain

# ================================================================= SUMMARY ===
echo
echo "Chart-branch tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
