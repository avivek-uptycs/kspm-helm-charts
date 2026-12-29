#!/usr/bin/env bash
# =============================================================================
# Proves the regression tests can FAIL: breaks ci/scripts/regression.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, ~5 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/regression_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/regression.sh; TESTS=ci/scripts/tests/regression_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
# jbrk: the same for ci/jenkins/regression.Jenkinsfile (RUN_JENKINSFILE), with the Jenkinsfile test as the filter.
brk() {
  # shellcheck disable=SC2155  # basename cannot fail
  local what=$1 filter=$2 copy="$TMP/$(basename "$SCRIPT")"
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"
  chmod +x "$copy"
  env "$VAR=$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 300 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

jbrk() { local SCRIPT=ci/jenkins/regression.Jenkinsfile VAR=RUN_JENKINSFILE; brk "$1" "[jenkinsfile]" "$2" "$3"; }

# ---- the timer
jbrk "timer: no regression run" "  triggers { cron('''TZ=Asia/Kolkata
H 0 * * *''') }" "  // no timer"
jbrk "timer: on the server's clock" "cron('''TZ=Asia/Kolkata
H 0 * * *''')" "cron('H 0 * * *')"
jbrk "timer: another time zone" "TZ=Asia/Kolkata" "TZ=UTC"
jbrk "timer: another hour" "H 0 * * *''')" "H 9 * * *''')"
jbrk "timer: a second one" "H 0 * * *''') }" "H 0 * * *''')
    cron('H * * * *') }"
# ---- H4: the Upgrade matrix stage in ci/jenkins/regression.Jenkinsfile
jbrk "H4: matrix off by default" "booleanParam(name: 'UPGRADE_MATRIX', defaultValue: true," "booleanParam(name: 'UPGRADE_MATRIX', defaultValue: false,"
jbrk "H4: upgrades to the workspace charts, not tonight's main" '"UM_CHARTS_DIR=.regression-um/charts"' '"UM_CHARTS_DIR=charts"'
jbrk "every upgrade cluster downloads the images again" '"KIND_PRELOAD=1", ' ''
jbrk "H4: exit 3 not yellow" "else if (rc == 3) { unstable('Upgrade matrix" "else if (rc == 99) { unstable('Upgrade matrix"
jbrk "H4: exit 1 not red" "else if (rc == 1) { currentBuild.result = 'FAILURE'; echo 'Upgrade matrix" "else if (rc == 99) { currentBuild.result = 'FAILURE'; echo 'Upgrade matrix"
jbrk "last night's results kept" "sh 'rm -rf ci-results/regression'" "echo 'x'"
jbrk "upgrade test not reached = passed" "(env.UM_STATE ?: 'none')" "(env.UM_STATE ?: 'passed')"
jbrk "upgrade crash told as passed" "rc == 3 ? 'yellow' : 'error'" "rc == 3 ? 'yellow' : 'passed'"
jbrk "cut-off upgrade test not known" "env.UM_STATE = 'started'" ""
jbrk "Jenkins' result not given to the message" "-e JOB_RESULT -e UM_STATE" "-e UM_STATE"
jbrk "cluster state not given to the message" "-e FEATURES_STATE -e CASES_STATE -e MAIN_REPO -v" "-e CASES_STATE -e MAIN_REPO -v"
jbrk "message never sent" "        sendSlack(msg)" ""
jbrk "silent when the message cannot be made" "          writeFile file: msg" "          echo"
jbrk "another credential" "tokenCredentialId: 'slack-integration-token'" "tokenCredentialId: 'qa-cluster-kubeconfig'"
jbrk "H4: matrix note lost from the build title" "if (env.UM_NOTE) { currentBuild.description = (currentBuild.description ?: '') + env.UM_NOTE }" ""
jbrk "H4: left-over clusters removed without their volumes" '                    docker rm -f -v $left' '                    docker rm -f $left'
jbrk "H4: matrix before the checks (main not fetched yet)" "    stage('Upgrade matrix') {" "    stage('Upgrade matrixX') {"

# ---- the three steps on temporary clusters
jbrk "cluster: off by default" "booleanParam(name: 'PR_CASES', defaultValue: true," "booleanParam(name: 'PR_CASES', defaultValue: false,"
jbrk "cluster: stage not reached = passed" "(env.CL_FRESH ?: 'none')" "(env.CL_FRESH ?: 'passed')"
jbrk "cluster: cut off in the middle not known" "env.CL_FEATURES = 'started'; " ""
jbrk "cluster: runs another step" "clusterStep('pr-cases', 60)" "clusterStep('features', 60)"
jbrk "cluster: crash told as passed" "if (rc == 0) { return 'passed' }" "if (rc != 1 && rc != 3) { return 'passed' }"
jbrk "cluster: crash told as an ordinary failure" "return rc == 1 ? 'red' : 'error'" "return 'red'"
jbrk "cluster: gap not yellow" 'if (rc == 3) { unstable("${step}' 'if (rc == 99) { unstable("${step}'
jbrk "cluster: failure leaves the build green" "  currentBuild.result = 'FAILURE'
  echo(rc == 1" "  echo(rc == 1"
jbrk "cluster: removes other builds' clusters" 'CL_LEFT=helm-(e2|cf|sc)-n${env.BUILD_NUMBER}-' 'CL_LEFT=helm-'
jbrk "cluster: note lost from the build title" "if (env.CL_NOTE) { currentBuild.description = (currentBuild.description ?: '') + env.CL_NOTE }" ""

# ---- the answer (bisect)
brk "culprit = the last GREEN commit instead of the first red one" "PR #2 of 4" \
    'CULPRIT[$c]=${L[$hi]}; GOOD[$c]=$good; WHO[$c]=$(who "${L[$hi]}")' 'CULPRIT[$c]=${L[$lo]}; GOOD[$c]=$good; WHO[$c]=$(who "${L[$lo]}")'
brk "last green = tonight's main when the first merge broke it" "FIRST merge" \
    'good=$([ "$lo" = -1 ] && echo "$B" || echo "${L[$lo]}")' 'good=$([ "$lo" = -1 ] && echo "$T" || echo "${L[$lo]}")'
brk "bisect walks every commit, not main's first-parent merges" "first-parent" \
    'mapfile -t L < <(g rev-list --first-parent --reverse "$B..$T")' 'mapfile -t L < <(g rev-list --reverse "$B..$T")'
brk "probe result read the wrong way round" "PR #2 of 4" \
    'pass) lo=$mid ;; fail) hi=$mid ;;' 'pass) hi=$mid ;; fail) lo=$mid ;;'
brk "a probe that cannot run counted as green" "bisect probe cannot run" \
    '      *) if [ -n "$ERRRED" ]; then hi=$mid; else stop=' '      *) if [ -n "$ERRRED" ]; then hi=$mid; else lo=$mid; continue; stop='
brk "MAX_PROBES ignored" "MAX_PROBES reached" \
    'if [ "$n" -ge "$MAX_PROBES" ]; then' 'if false; then'
brk "probe count not reported" "MAX_PROBES reached" \
    '  PROBES[$c]=$n' '  PROBES[$c]=0'
# ---- classification
brk "no second run: flaky check bisected as BROKEN" "FLAKY" \
    $'  run_check "$T" "$c" fresh\n  if [ "$R" = pass ]' $'  run_check "$T" "$c"\n  if [ "$R" = pass ]'
brk "reruns served from the cache" "FLAKY" \
    'if [ -z "${3:-}" ] && [ -n "${RES[$key]:-}" ]; then R=${RES[$key]}; return; fi' 'if [ -n "${RES[$key]:-}" ]; then R=${RES[$key]}; return; fi'
brk "red on the suite's own main still blamed on a main PR" "our problem" \
    '    fail)  STATUS[$c]=SUITE;' '    fail_never)  STATUS[$c]=SUITE;'
brk "a check that cannot run counted as a failure (repeated, bisected as if red)" "NOR on the suite's own main" \
    'case "$rc" in 0) R=pass ;; 1) R=fail ;; *) R=error ;; esac' 'case "$rc" in 0) R=pass ;; *) R=fail ;; esac'
brk "snapshots / catalog never BEHIND (always BROKEN)" "BEHIND (suite behind main" \
    'if [ "$c" = snapshots ] || [ "$c" = catalog ]; then' 'if false; then'
brk "every red check BEHIND (unit too)" "PR #2 of 4" \
    'if [ "$c" = snapshots ] || [ "$c" = catalog ]; then' 'if true; then'
brk "YELLOW overrides RED" "worse one wins" \
    'FLAKY|BEHIND) [ "$RESULT" = GREEN ] && RESULT=YELLOW ;;' 'FLAKY|BEHIND) RESULT=YELLOW ;;'
brk "YELLOW exits 0 (Jenkins green)" "FLAKY" \
    'case "$RESULT" in GREEN) exit 0 ;; YELLOW) exit 3 ;; *) exit 1 ;; esac' 'case "$RESULT" in GREEN|YELLOW) exit 0 ;; *) exit 1 ;; esac'
brk "INFRA does not make the night RED" "NOR on the suite's own main" \
    'INFRA|SUITE|BROKEN|INCOMPLETE) RESULT=RED ;;' 'SUITE|BROKEN|INCOMPLETE) RESULT=RED ;;'
brk "cannot-run tonight never compared with the suite's main (always INFRA)" "a PR made it unrunnable" \
    'if [ "$B" = "$T" ] || [ "$R" != pass ]; then' 'if true; then'
brk "cannot-run blamed on a PR although the suite's main cannot run it either" "NOR on the suite's own main" \
    'if [ "$B" = "$T" ] || [ "$R" != pass ]; then' 'if [ "$B" = "$T" ]; then'
brk "unrunnable probe during a cannot-run bisect stops it" "a PR made it unrunnable" \
    '*) if [ -n "$ERRRED" ]; then hi=$mid; else' '*) if false; then hi=$mid; else'
brk "unrunnable probe counted red in a normal bisect" "bisect probe cannot run" \
    '*) if [ -n "$ERRRED" ]; then hi=$mid; else' '*) if true; then hi=$mid; else'
# ---- PR names
brk "merge subject not recognised" "PR #2 of 4" \
    '^Merge\ pull\ request\ \#([0-9]+)' '^Merge\ pull\ request\ ([0-9]+)'
brk "squash subject not recognised" "squash" \
    'elif [[ "$s" =~ \(\#([0-9]+)\)$ ]]; then' 'elif false; then'
# ---- what the checks get
brk "charts overlaid, not replaced (deleted files stay)" "deleted is gone" \
    "    find \"\$WT/charts/\$c\" -mindepth 1 -maxdepth 1 ! -name tests ! -name .helmignore -exec rm -rf {} + || return 1" "    true"
brk "our tests deleted with main's chart code" "all checks green" \
    '! -name tests ! -name .helmignore -exec rm -rf' '! -name .helmignore -exec rm -rf'
brk "refs/regression/probe not set (catalog checks the wrong main)" "every check gets" \
    $'    g update-ref refs/regression/probe "$sha"\n' $'\n'
brk "coverage gate off" "every check gets" \
    'MAIN_REF=refs/regression/probe COVERAGE_GATE=1 MUTATION=off' 'MAIN_REF=refs/regression/probe COVERAGE_GATE=0 MUTATION=off'
brk "mutation not switched off" "every check gets" \
    'COVERAGE_GATE=1 MUTATION=off' 'COVERAGE_GATE=1'
brk "checks run in the workspace (helm-automation's charts tested, not main's)" "every check gets" \
    '( cd "$WT" && env RESULTS_DIR' '( cd "$ROOT" && env RESULTS_DIR'
brk "chart missing on main silently skipped" "deletes chart b" \
    '    g cat-file -e "$sha:charts/$c/Chart.yaml" 2>/dev/null || return 1' '    g cat-file -e "$sha:charts/$c/Chart.yaml" 2>/dev/null || continue'
# ---- leftovers
brk "worktree not removed" "worktree removed" \
    '  g worktree remove --force "$WT" > /dev/null 2>&1; rm -rf "$WT"; g worktree prune > /dev/null 2>&1' '  :'
brk "refs/regression/probe not deleted" "refs/regression/probe deleted" \
    '  g update-ref -d refs/regression/probe > /dev/null 2>&1' '  :'
brk "old results not cleared" "a red night then a green night" \
    'rm -rf "$OUT"; mkdir -p "$OUT/runs"' 'mkdir -p "$OUT/runs"'
# ---- report
brk "result.json base wrong" "result.json" \
    '--arg base "$B"' '--arg base "$T"'
# ---- usage
brk "unknown check accepted" "usage errors" \
    'for c in "${CHECK_LIST[@]}"; do [[ "$ALLOWED" == *" $c "* ]] || die2' 'for c in "${CHECK_LIST[@]}"; do true || die2'
brk "MAX_PROBES not validated" "usage errors" \
    '[[ "$MAX_PROBES" =~ ^[1-9][0-9]?$ ]] || die2' 'true || die2'
brk "extra arguments accepted" "usage errors" \
    '[ "${1:-}" = run ] && [ $# = 1 ] || die2' '[ "${1:-}" = run ] || die2'
brk "no common history not noticed" "no common history" \
    'B=$(g merge-base HEAD "$T") || die2' 'B=$(g merge-base HEAD "$T" || echo "$T") || die2'

echo
echo "regression breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
