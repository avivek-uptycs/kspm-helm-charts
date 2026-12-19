#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/pr-prove.sh (piece 8b) with stand-ins for validate-tests.sh and cluster-scenarios.sh that
# record how they are called. A small git repo plays the Jenkins workspace: refs/chart-under-test/main = main's code,
# charts/ = the PR's combined code (as use-chart-branch.sh leaves it).
# Checks: when there is nothing to prove / it cannot be proven (reason file + exit code, tool NOT called), that main's
# code (with OUR tests) and the PR's code reach the tool, reviewed tests and scenario files are found, origin is passed
# (missing = fork), and the tool's exit code is kept (a missing report is never 0).
#
# Run (from the repo root, inside the CI tool image, ~10 s):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/pr-prove_test.sh          # all;  add a part of a test name to run only those
# RUN_SCRIPT = a copy of pr-prove.sh to test instead (pr-prove_breaks.sh)
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/pr-prove.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/pr-prove.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-pr-prove.sh}")
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()

ws() {  # a workspace: main committed + refs/chart-under-test/main, then the PR's change in charts/
  W=$T/ws; mkdir -p "$W/charts/app/templates" "$W/charts/app/tests" "$W/ci/values-profiles"
  cd "$W" || exit 1
  git init -q . && git config user.email t@t && git config user.name t
  echo 'app: {default: values.yaml}' > ci/values-profiles/profiles.yaml
  printf 'apiVersion: v2\nname: app\nversion: 0.1.0\n' > charts/app/Chart.yaml
  echo 'kind: ConfigMap # MAIN' > charts/app/templates/a.yaml
  echo '# MAIN TEST (old)' > charts/app/tests/a_test.yaml
  git add -A && git commit -qm main && git update-ref refs/chart-under-test/main HEAD
  # HEAD = helm-automation, NOT main (as in Jenkins): its chart code differs, so "main side = HEAD" is caught
  echo 'kind: ConfigMap # HELM-AUTOMATION' > charts/app/templates/a.yaml; git commit -qam helm-automation
  echo 'kind: ConfigMap # PR' > charts/app/templates/a.yaml               # the PR's code
  echo '# OUR TEST (helm-automation)' > charts/app/tests/a_test.yaml       # our tests (same on both sides)
  mkdir -p charts/newchart; printf 'apiVersion: v2\nname: newchart\nversion: 0.1.0\n' > charts/newchart/Chart.yaml   # chart only on the PR
  mkdir -p ci-results
  printf 'Testing charts from: x\n  PR:      #61 (refs/pull/61/head) @ abc  "s"\n  main:    def\n  origin:  upstream (the PR'"'"'s branch is in uptycslabs/kspm-helm-charts)\n' > ci-results/chart-under-test.txt
  cd "$REPO" || exit 1
}
fake() {  # fake <name>: a stand-in that records its args, env and the dirs it got; FAKE_RC exit, FAKE_OUT=0 writes nothing
  cat > "$T/$1" <<'EOF'
#!/usr/bin/env bash
{ printf 'ARG %s\n' "$@"; echo "VALIDATE_OUT=${VALIDATE_OUT:-}"; echo "SCEN_ORIGIN=${SCEN_ORIGIN:-}"; echo "RESULTS_DIR=${RESULTS_DIR:-}"
  echo "MAIN_TEMPLATE=$(cat "$1/charts/app/templates/a.yaml" 2>/dev/null)"; echo "MAIN_TEST=$(cat "$1/charts/app/tests/a_test.yaml" 2>/dev/null)"
  echo "MAIN_NEWCHART=$([ -d "$1/charts/newchart" ] && echo yes || echo no)"
  echo "MAIN_PROFILES=$([ -f "$1/charts/app/tests/../../../ci/values-profiles/profiles.yaml" ] && echo reachable || echo missing)"
  echo "PR_TEMPLATE=$(cat "$2/charts/app/templates/a.yaml" 2>/dev/null)"; } > "$CALLS"
if [ "${FAKE_OUT:-1}" = 1 ]; then
  [ -z "${VALIDATE_OUT:-}" ] || echo '{"result":"PASS"}' > "$VALIDATE_OUT/report.json"
  [ -z "${SCEN_ORIGIN:-}" ] || echo "== Cluster scenarios (1, Kubernetes 1.30, origin $SCEN_ORIGIN)" > "$RESULTS_DIR/cluster-scenarios.txt"
fi
exit "${FAKE_RC:-0}"
EOF
  chmod +x "$T/$1"; }
run() {  # run <mode> [VAR=value...]
  local m=$1; shift
  OUT=$(cd "$W" && env CALLS="$T/calls" VALIDATE="$T/val" SCENARIOS="$T/scen" CHART_BRANCH=pr/61 SPEC_FILE= "$@" "$SCRIPT" "$m" 2>&1); RC=$?
  CALLED=$(cat "$T/calls" 2>/dev/null)
}
fail_if() { ERR+="  - $1"$'\n'; }
rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
called() { grep -qxF -- "$1" <<<"$CALLED" || fail_if "the tool must get: $1 ($2)"; }
notcalled() { [ -z "$CALLED" ] || fail_if "the tool must NOT run ($1)"; }
why() { local f=$W/ci-results/$1; grep -qF -- "$2" "$f" 2>/dev/null || fail_if "$1 must say: $2 (has: $(cat "$f" 2>/dev/null))"; }
spec() { mkdir -p "$W/ci/specs"; printf 'pr: %s\nexpected_behavior: {}\n' "$1" > "$W/ci/specs/pr-$1.yaml"; }
gentest() { mkdir -p "$W/ci/generated/pr-$1"; echo "suite: x" > "$W/ci/generated/pr-$1/$2_test.yaml"; }
scen() { mkdir -p "$W/ci/cluster-cases/pr-$1"; echo "id: sc-1" > "$W/ci/cluster-cases/pr-$1/$2.yaml"; }
t() {
  local name=$1 fn=$2
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; CALLED=""; T=$(mktemp -d); ws; fake val; fake scen
  "$fn"
  if [ -z "$ERR" ]; then echo "PASS  $name"; PASS=$((PASS + 1)); rm -rf "$T"
  else echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/pr-prove_test.sh '$name'"
    echo "  Output:"; tail -15 <<<"$OUT" | sed 's/^/    | /'; echo "  work dir kept: $T"; FAILN=$((FAILN + 1)); FAILED+=("$name"); fi
}

# ============================================================ validate ===
v_ok() { spec 61; gentest 61 app; run validate SPEC_FILE=ci/specs/pr-61.yaml; rc 0 "validator passed"
  called "ARG $W" "the PR's code = the workspace"; called "ARG ci/specs/pr-61.yaml" "the spec"; called "ARG app:ci/generated/pr-61/app_test.yaml" "the reviewed test, <chart>:<file>"
  called "VALIDATE_OUT=ci-results/validate" "report goes to ci-results/validate"
  called "MAIN_TEMPLATE=kind: ConfigMap # MAIN" "main side = main's chart code (refs/chart-under-test/main)"
  called "MAIN_TEST=# OUR TEST (helm-automation)" "main side keeps OUR tests (existing tests are the same on both sides)"
  called "MAIN_NEWCHART=no" "a chart main does not have is not invented on the main side"
  called "MAIN_PROFILES=reachable" "our tests read ../../../ci/values-profiles – main's side must reach them too (real PR 61: else 175 tests looked CHANGED)"
  called "PR_TEMPLATE=kind: ConfigMap # PR" "PR side = the PR's code"; [ ! -f "$W/ci-results/validate/skipped.txt" ] || fail_if "no skipped.txt when it ran"; }
t "[validate] spec + reviewed test -> validator gets main (with our tests) vs PR, spec, <chart>:<file>; exit 0" v_ok
v_rc() { spec 61; gentest 61 app; for r in 1 3 2; do run validate SPEC_FILE=ci/specs/pr-61.yaml FAKE_RC=$r; rc $r "the validator's exit code is kept"; done; }
t "[validate] validator exit 1 / 3 / 2 -> same exit code (red / yellow / yellow)" v_rc
v_norep() { spec 61; gentest 61 app; run validate SPEC_FILE=ci/specs/pr-61.yaml FAKE_OUT=0; rc 2 "exit 0 without a report is never green"; why validate/skipped.txt "validator wrote no report (exit 0)"; }
t "[validate] validator exits 0 but writes no report -> exit 2 + reason (never green)" v_norep
v_nocb() { run validate CHART_BRANCH=; rc 0 "nothing to prove"; notcalled "no PR"; why validate/skipped.txt "not a PR / branch build"; }
t "[validate] no CHART_BRANCH -> exit 0, not run, reason written" v_nocb
v_nochange() { printf 'ok    no chart file changed (only tests/docs) – no spec needed\nSTAGE spec: PASSED\n' > "$W/ci-results/spec.log"; run validate; rc 0 "nothing new"; notcalled "no chart change"; why validate/skipped.txt "changes no chart file"; }
t "[validate] PR changes no chart file (spec stage) -> exit 0, not run" v_nochange
v_nospec() { gentest 61 app; run validate; rc 3 "cannot prove"; notcalled "no spec"; why validate/skipped.txt "no spec for PR 61"; }
t "[validate] no SPEC_FILE -> exit 3 'no spec for PR 61', not run" v_nospec
v_specgone() { gentest 61 app; run validate SPEC_FILE=ci/specs/pr-61.yaml; rc 3 "cannot prove"; notcalled "spec missing"; why validate/skipped.txt "not found"; }
t "[validate] SPEC_FILE does not exist -> exit 3, not run" v_specgone
v_notests() { spec 61; run validate SPEC_FILE=ci/specs/pr-61.yaml; rc 3 "cannot prove"; notcalled "no tests"; why validate/skipped.txt "no reviewed tests for PR 61 yet"; why validate/skipped.txt "[spec <kind> <n>]"; }
t "[validate] no reviewed tests in ci/generated/pr-61/ -> exit 3 naming what to do, not run" v_notests
v_badchart() { spec 61; gentest 61 nochart; run validate SPEC_FILE=ci/specs/pr-61.yaml; rc 2 "setup error"; notcalled "bad file"; why validate/skipped.txt "unknown chart 'nochart'"; }
t "[validate] reviewed test for a chart that does not exist -> exit 2, not run" v_badchart
v_nomain() { spec 61; gentest 61 app; git -C "$W" update-ref -d refs/chart-under-test/main; run validate SPEC_FILE=ci/specs/pr-61.yaml; rc 2 "no main"; notcalled "no main"; why validate/skipped.txt "main's code not available"; }
t "[validate] refs/chart-under-test/main missing (Chart branch did not run) -> exit 2, not run" v_nomain
v_prfromspec() { spec 70; gentest 70 app; run validate CHART_BRANCH=feature-x SPEC_FILE=ci/specs/pr-70.yaml; rc 0 ok; called "ARG app:ci/generated/pr-70/app_test.yaml" "PR number from the spec"; }
t "[validate] branch build (not pr/N): PR number from the spec's pr: -> its reviewed tests" v_prfromspec
v_nonum() { run validate CHART_BRANCH=feature-x; rc 3 "cannot prove"; why validate/skipped.txt "PR number unknown"; }
t "[validate] branch build without spec -> exit 3 'PR number unknown'" v_nonum
v_old() { mkdir -p "$W/ci-results/validate"; echo '{"result":"PASS"}' > "$W/ci-results/validate/report.json"; run validate; rc 3 "no spec"; [ ! -f "$W/ci-results/validate/report.json" ] || fail_if "an old report.json must be removed (else a stale PASS)"; }
t "[validate] old validate/report.json from an earlier run is removed first (no stale PASS)" v_old

# =========================================================== scenarios ===
s_ok() { scen 61 sc-a; scen 61 sc-b; run scenarios; rc 0 ok; called "SCEN_ORIGIN=upstream" "origin from chart-under-test.txt"
  called "ARG ci/cluster-cases/pr-61/sc-a.yaml" "scenario a"; called "ARG ci/cluster-cases/pr-61/sc-b.yaml" "scenario b"
  called "MAIN_TEMPLATE=kind: ConfigMap # MAIN" "main side"; called "PR_TEMPLATE=kind: ConfigMap # PR" "PR side"; called "RESULTS_DIR=ci-results" "results dir"; }
t "[scenarios] scenario files -> runner gets main vs PR, every file, origin upstream; exit 0" s_ok
s_fork() { scen 61 sc-a; sed -i 's/origin:  upstream (.*/origin:  fork (the PR'"'"'s branch is in someone\/x)/' "$W/ci-results/chart-under-test.txt"; run scenarios; called "SCEN_ORIGIN=fork" "fork passed on"; }
t "[scenarios] origin fork -> SCEN_ORIGIN=fork (runner skips every scenario)" s_fork
s_noorigin() { scen 61 sc-a; sed -i '/origin:/d' "$W/ci-results/chart-under-test.txt"; run scenarios; called "SCEN_ORIGIN=fork" "no origin line = fork (fail closed)"; grep -qF "treated as fork" <<<"$OUT" || fail_if "must say it is treated as fork"; }
t "[scenarios] no origin line -> treated as fork (fail closed)" s_noorigin
s_noorigin2() { scen 61 sc-a; sed -i 's/origin:  upstream/origin:  maybe/' "$W/ci-results/chart-under-test.txt"; run scenarios; called "SCEN_ORIGIN=fork" "unknown word = fork"; }
t "[scenarios] unknown origin word -> fork" s_noorigin2
s_none() { run scenarios; rc 0 "nothing to run"; notcalled "no scenarios"; why cluster-scenarios-skipped.txt "no cluster scenarios for PR 61"; }
t "[scenarios] no ci/cluster-cases/pr-61/ -> exit 0, not run, reason written" s_none
s_rc() { scen 61 sc-a; for r in 1 3 2; do run scenarios FAKE_RC=$r; rc $r "runner's exit code kept"; done; }
t "[scenarios] runner exit 1 / 3 / 2 -> same exit code" s_rc
s_nosum() { scen 61 sc-a; run scenarios FAKE_OUT=0; rc 2 "never green without a summary"; why cluster-scenarios-skipped.txt "wrote no summary (exit 0)"; }
t "[scenarios] runner exits 0 without a summary -> exit 2 + reason" s_nosum
s_old() { echo "== Cluster scenarios (1, ...)" > "$W/ci-results/cluster-scenarios.txt"; run scenarios; [ ! -f "$W/ci-results/cluster-scenarios.txt" ] || fail_if "an old summary must be removed (else a stale PROVED)"; }
t "[scenarios] old cluster-scenarios.txt removed first (no stale PROVED)" s_old
s_nocb() { scen 61 sc-a; run scenarios CHART_BRANCH=; rc 0 ok; notcalled "no PR"; }
t "[scenarios] no CHART_BRANCH -> not run" s_nocb

# =============================================================== usage ===
u_mode() { run bogus; rc 2 "unknown mode"; grep -qF "Usage" <<<"$OUT" || fail_if "usage shown"; run ""; rc 2 "no mode"; }
t "[usage] unknown or missing mode -> exit 2 with usage" u_mode
u_root() { OUT=$(cd "$T" && "$SCRIPT" validate 2>&1); RC=$?; rc 2 "not a repo root"; }
t "[usage] not run from a repo root -> exit 2" u_root

echo
echo "pr-prove tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
