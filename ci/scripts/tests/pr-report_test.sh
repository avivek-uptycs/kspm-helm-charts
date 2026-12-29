#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/pr-report.sh (piece 8) with FAKE runs: each test writes a
# made-up ci-results/ folder (stage logs, JUnit reports, validator / AI / scenario results) and checks the one
# result, the exit code, the report lines and the Slack message.
# Covers every row of plan section 5, the four results, "a real failure wins", "never a false PASS" (missing,
# empty, unreadable or contradicting inputs), "the Jenkins result can only get worse", Slack rules + escaping.
#
# Run (from the repo root, inside the CI tool image, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/pr-report_test.sh          # all;  add a part of a test name to run only those
# RUN_SCRIPT = a copy of pr-report.sh to test instead (pr-report_breaks.sh)
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/pr-report.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/pr-report.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-pr-report.sh}")
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
SHA=3f2a1bc9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f4a3

# ---------------------------------------------------------------- fixture ---
# jx <file> <classname> <case>...   case = "pass:<name>" | "fail:<name>:<message>" | "skip:<name>"
jx() {
  local f=$1 cl=$2 c body="" n=0 nf=0; shift 2
  for c in "$@"; do n=$((n + 1))
    case $c in
      pass:*) body+="<testcase classname=\"$cl\" name=\"${c#pass:}\"></testcase>" ;;
      skip:*) body+="<testcase classname=\"$cl\" name=\"${c#skip:}\"><skipped message=\"known bug\"/></testcase>" ;;
      fail:*) nf=$((nf + 1)); local r=${c#fail:}; body+="<testcase classname=\"$cl\" name=\"${r%%:*}\"><failure message=\"${r#*:}\">${r#*:}
Repro: helm unittest charts/x</failure></testcase>" ;;
    esac
  done
  printf '<testsuites><testsuite name="%s" tests="%s" failures="%s">%s</testsuite></testsuites>\n' "$cl" "$n" "$nf" "$body" > "$f"
}
stage() {  # stage <name> <STAGE line rest> [junit cases...]
  local s=$1 st=$2; shift 2
  printf 'output of %s\nSTAGE %s: %s\n  Repro: docker run ... pr-checks.sh %s\n' "$s" "$s" "$st" "$s" > "$R/$s.log"
  [ $# -eq 0 ] || jx "$R/junit-$s.xml" "$s" "$@"
}
good_main() {  # every stage of a helm-automation build passed
  for s in lint schemas catalog coverage mutation; do stage "$s" PASSED "pass:$s ok"; done
  stage unit PASSED; rm -f "$R/junit-unit.xml"
  jx "$R/junit-unit-k8sosquery.xml" unit.k8s "pass:a" "pass:b" "skip:known bug 1"
  jx "$R/junit-unit-kubequery.xml" unit.kq "pass:c"
  stage snapshots PASSED "pass:default" "pass:gke"
}
good_pr() {  # a PR build that proved everything
  good_main; CB=pr/61
  printf 'Testing charts from: https://github.com/uptycslabs/kspm-helm-charts.git\n  PR:      #61 (refs/pull/61/head) @ %s  "k8sosquery: command/args override"\n  main:    abc\n' "$SHA" > "$R/chart-under-test.txt"
  stage spec PASSED "pass:spec ok"
  mkdir -p "$R/validate" "$R/ai"
  cat > "$R/validate/report.json" <<'EOF'
{"pr":61,"result":"PASS","errors":[],"tests":[{"chart":"k8sosquery","file":"t/pr61_test.yaml","it":"[gen pr-61 sc-01] command set","status":"accepted","check":null,"reason":null}],
 "mutations":[],"blocks":[],"promises":[],"existing":[],
 "summary":{"tests":1,"accepted":1,"rejected":0,"duplicates":0,"breaks":2,"breaks_caught":2,"breaks_no_output_change":0,"block_sides":2,"block_sides_covered":2,"promises":1,"promises_covered":1}}
EOF
  cat > "$R/ai/result.json" <<EOF
{"schema":1,"pr":61,"commit":"$SHA","model":"claude-pinned","rounds":1,"status":"done",
 "rows":[{"id":"sc-01","type":"positive","level":"render","scenario":"command set","status":"written"},
         {"id":"sc-12","type":"cluster","level":"cluster","scenario":"runs with the command","status":"written"}],
 "description_mismatch":[],"behaviour_changes":[]}
EOF
  printf '== Cluster scenarios (1, Kubernetes 1.30, origin upstream)\n  PROVED          sc-12 runs with the command (sc-command.yaml)\n      passes on the PR, fails on main\n-- summary\n  PROVED: 1\n' > "$R/cluster-scenarios.txt"
}
ai() { jq -c "$1" "$R/ai/result.json" > "$R/ai/r" && mv "$R/ai/r" "$R/ai/result.json"; }
val() { jq -c "$1" "$R/validate/report.json" > "$R/validate/r" && mv "$R/validate/r" "$R/validate/report.json"; }

fail_if() { ERR+="  - $1"$'\n'; }
run() {
  OUT=$(cd "$T" && RESULTS_DIR="$R" CHART_BRANCH="$CB" SPEC_FILE="$SF" JENKINS_RESULT="$JR" FRESH_INSTALL_TESTS="$FI" \
        CLUSTER_TESTS="$CT" UPGRADE_TESTS="$UT" UPGRADE_MATRIX="$UM" CLUSTER_FEATURES="$CFE" SLACK_NOTIFY="$SN" BUILD_URL="https://jenkins/job/x/9/" "$SCRIPT" 2>&1); RC=$?
  REP=$(cat "$R/report.txt" 2>/dev/null)
}
rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
result() { local r; r=$(cat "$R/report-result.txt" 2>/dev/null); [ "$r" = "$1" ] || fail_if "result must be '$1' ($2), got '$r'"
  grep -qF "RESULT: $1" <<<"$(head -1 <<<"$REP")" || fail_if "first report line must say RESULT: $1"
  [ "$(jq -r .result "$R/report.json" 2>/dev/null)" = "$1" ] || fail_if "report.json result must be $1"; }
has() { grep -qF -- "$1" <<<"$REP" || fail_if "report must contain: $1 ($2)"; }
hasnt() { ! grep -qF -- "$1" <<<"$REP" || fail_if "report must NOT contain: $1 ($2)"; }
# in_sec <failures|incomplete|limitations> <text>: the reason is listed under THAT heading (report.json), not just somewhere
in_sec() { jq -e --arg t "$2" --arg k "$1" '.[$k] | any(contains($t))' "$R/report.json" >/dev/null 2>&1 || fail_if "'$2' must be listed under $1"; }
slack() { [ -f "$R/slack.json" ] || fail_if "a Slack message must be written ($1)"; }
noslack() { [ ! -f "$R/slack.json" ] || fail_if "no Slack message may be written ($1)"; }
t() {
  local name=$1 fn=$2
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; REP=""; CB=""; SF=""; JR=""; FI=""; CT=""; UT=""; UM=""; CFE=""; SN=""
  T=$(mktemp -d); R=$T/ci-results; mkdir -p "$R"
  "$fn"
  if [ -z "$ERR" ]; then echo "PASS  $name"; PASS=$((PASS + 1)); rm -rf "$T"
  else
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/pr-report_test.sh '$name'"
    echo "  Output (last 30 lines):"; tail -30 <<<"$OUT" | sed 's/^/    | /'; echo "  work dir kept: $T"
    FAILN=$((FAILN + 1)); FAILED+=("$name")
  fi
}

# ======================================================= the four results ===
r_pass_main() { good_main; JR=SUCCESS; run; rc 0 PASS; result PASS "every stage passed"; has "existing tests  3 passed, 0 failed (1 known-bug skips)" "unit numbers from both charts"
  has "new tests       none (no chart change)" "nothing new on helm-automation"; noslack "helm-automation PASS is not sent"; }
t "[result] helm-automation build, every stage passed -> PASS (exit 0), no Slack" r_pass_main
r_pass_pr() { good_pr; JR=SUCCESS; run; rc 0 PASS; result PASS "everything proved"; slack "PR builds are always sent"
  has 'PR #61 "k8sosquery: command/args override" @ 3f2a1bc' "title: PR, subject, short commit"; has "sc-12 runs with the command (sc-command.yaml) PROVED" "scenario named"
  has "positive 1/1" "scenario rows per type"; has "block sides 2/2 covered" "changed code numbers"; has "model claude-pinned, 1 round(s), done" "AI line"
  has "build           https://jenkins/job/x/9/" "link to the build"; }
t "[result] PR build, validator PASS, plan done, scenario PROVED -> PASS (exit 0), Slack" r_pass_pr
r_fail() { good_main; stage unit FAILED "pass:a" "fail:[sched] tolerations kept:expected 1 toleration, got 0"; run; rc 1 FAIL; result FAIL "a unit test failed"
  has "unit: [sched] tolerations kept – expected 1 toleration, got 0 | Repro: helm unittest charts/x" "names the test and the repro"; slack "helm-automation FAIL is sent"; }
t "[result] a failing unit test -> FAIL (exit 1) naming test + repro; helm-automation FAIL is sent to Slack" r_fail
r_inc() { good_main; rm "$R/schemas.log"; run; rc 3 INCOMPLETE; result INCOMPLETE "a stage did not finish"; has "stage schemas: did not finish" "names the stage"; noslack "helm-automation INCOMPLETE is not sent"; }
t "[result] a stage log missing (timeout / abort) -> INCOMPLETE (exit 3)" r_inc
r_lim() { good_pr; stage snapshots "OUTPUT CHANGED by branch 'pr/61' – review" "pass:k8sosquery/gke" "fail:default:chart output changed"; jx "$R/junit-snapshots.xml" snapshots.k8sosquery "pass:gke" "fail:default:chart output changed"; run
  rc 4 PWL; result "PASS WITH LIMITATIONS" "snapshot output changed (decision 1)"; has "chart output changed in 1 profile(s) – review the diff: k8sosquery/default" "names the changed snapshot"; }
t "[result] snapshot output changed on a PR -> PASS WITH LIMITATIONS (exit 4) naming the profiles" r_lim
r_order() { good_pr; stage lint FAILED "fail:lint x:bad"; rm "$R/schemas.log"; stage snapshots "OUTPUT CHANGED by branch" "fail:default:changed"; run
  rc 1 "FAIL wins"; result FAIL "a real failure wins"; has "failures (1)" "failure listed"; has "incomplete (1)" "incomplete still listed"; has "limitations (1)" "limitation still listed"; }
t "[result] FAIL + INCOMPLETE + limitation together -> FAIL, every reason listed" r_order
r_order2() { good_pr; rm "$R/schemas.log"; stage snapshots "OUTPUT CHANGED by branch" "fail:default:changed"; run; rc 3 "INCOMPLETE beats limitations"; result INCOMPLETE "no verdict"; }
t "[result] INCOMPLETE + limitation -> INCOMPLETE" r_order2

# ============================================================ section 5 rows ===
s5_1() { good_pr; stage unit FAILED "fail:[kubequery.scheduling] tolerations:moved by mistake"; run; result FAIL "existing test broken"; has "[kubequery.scheduling] tolerations – moved by mistake" "names it"; has "Repro:" "repro command"; }
t "[section 5] PR moved tolerations by mistake: existing test fails -> FAIL, names test + repro" s5_1
s5_2() { good_pr; val '.result = "FAIL" | .summary.rejected = 1 | .tests[0].status = "rejected" | .tests[0].check = 2 | .tests[0].reason = "fails on the PR"'; run
  result FAIL "sc-01 fails on the PR"; has "new test rejected (check 2): pr61_test.yaml: [gen pr-61 sc-01] command set – fails on the PR" "names the test and why"
  in_sec failures "new test rejected (check 2)"; }
t "[section 5] template typo: sc-01 fails on the PR (validator check 2) -> FAIL" s5_2
s5_3() { good_pr; ai '.description_mismatch = [{"claim":"pins to labelled nodes","finding":"ignored on OpenShift"}]'; run; result FAIL "code != description"
  has "code does not do what the description says: pins to labelled nodes – ignored on OpenShift" "names claim + finding"; }
t "[section 5] code contradicts the description -> FAIL (possible PR bug)" s5_3
s5_4() { good_pr; ai '.status = "limit_reached" | .limit = "cost" | .rows += [{"id":"sc-07","type":"edge","level":"render","scenario":"number-like value","status":"not_written"}]'; run
  rc 3 INCOMPLETE; result INCOMPLETE "AI limit"; has "AI: cost limit reached" "limit named"; in_sec incomplete "AI: cost limit reached"; has "scenario sc-07 not written: number-like value" "open row named"; }
t "[section 5] AI cost limit reached with sc-07 open -> INCOMPLETE, sc-07 listed" s5_4
s5_5() { good_pr; printf '== Cluster scenarios (1, Kubernetes 1.30, origin upstream)\n  INCOMPLETE      sc-12 runs (sc.yaml)\n      kind cluster could not be created\n-- summary\n' > "$R/cluster-scenarios.txt"; run
  result INCOMPLETE "kind failed"; has "cluster scenario sc-12 runs (sc.yaml): no verdict – kind cluster could not be created" "reason shown"; has "existing tests  3 passed" "render results still shown"; }
t "[section 5] kind cluster fails to start -> INCOMPLETE, render results still shown" s5_5
s5_6() { good_pr; printf '== Cluster scenarios (1, Kubernetes 1.30, origin fork)\n  SKIPPED         sc-12 runs (sc.yaml)\n      fork PR: cluster scenarios run only for uptycslabs branches\n-- summary\n' > "$R/cluster-scenarios.txt"; run
  rc 4 PWL; result "PASS WITH LIMITATIONS" "fork PR"; has "cluster scenario sc-12 runs (sc.yaml) not run: fork PR" "named"; }
t "[section 5] PR from a fork: sc-12 skipped on purpose -> PASS WITH LIMITATIONS naming it" s5_6
s5_7() { good_pr; ai '.rows += [{"id":"sc-13","type":"compatibility","level":"cluster","scenario":"Autopilot accepts the pod","status":"not_checkable","reason":"needs a real GKE Autopilot cluster"}]'; run
  result "PASS WITH LIMITATIONS" "not checkable here"; has "scenario sc-13 not checkable here: needs a real GKE Autopilot cluster" "named"; }
t "[section 5] feature needs a real GKE Autopilot cluster -> PASS WITH LIMITATIONS" s5_7
s5_8() { good_pr; ai '.behaviour_changes = [{"test":"kubequery.scheduling","declared":true,"note":"default changed on purpose"}]'; run
  result "PASS WITH LIMITATIONS" "declared change"; has "existing test kubequery.scheduling changed on purpose" "named"; }
t "[section 5] behaviour changed on purpose and the description says so -> PASS WITH LIMITATIONS" s5_8
s5_9() { good_pr; ai '.behaviour_changes = [{"test":"kubequery.scheduling","declared":false}]'; run
  result FAIL "undeclared change"; has "this PR changes existing behaviour (not said in the description): kubequery.scheduling" "named"; }
t "[section 5] behaviour changed but the description does not say so -> FAIL" s5_9
s5_10() { good_pr; ai '.rows = [{"id":"sc-01","type":"positive","level":"render","scenario":"bug fixed","status":"written"}]'; rm "$R/cluster-scenarios.txt"; run
  rc 0 PASS; result PASS "bug fix proved by render tests only"; has "cluster         not run" "honest"; hasnt "PROVED" "nothing claimed"; }
t "[section 5] bug-fix PR with no new key and no cluster row -> normal result (PASS)" s5_10
s5_11() { good_pr; run; local a=$REP; run; [ "$a" = "$REP" ] || fail_if "same inputs must give the same report"; result PASS "same commit twice"; }
t "[section 5] same commit processed twice -> same report" s5_11

# =============================================== decision 2: proof required ===
d2_noval() { good_pr; rm -r "$R/validate" "$R/ai" "$R/cluster-scenarios.txt"; run; rc 3 INCOMPLETE; result INCOMPLETE "not proven"
  has "new behaviour not proven: validator did not run in this build (Validate stage missing, aborted or timed out)" "the reason"; has "new tests       not run: validator did not run" "section honest"; has "AI              not used (no ai/result.json – optional, C2)" "AI section"; slack "PR builds are always sent"
  [ "$(jq '.incomplete | length' "$R/report.json")" = 1 ] || fail_if "exactly ONE incomplete reason (validator not run) – a missing AI plan is not a second one (C2)"; }
t "[proof] PR changes charts, validator not run -> INCOMPLETE (decision 2)" d2_noval
d2_skipwhy() { good_pr; rm -r "$R/validate" "$R/ai"; mkdir -p "$R/validate"; echo "no reviewed tests for PR 61 yet: review the draft" > "$R/validate/skipped.txt"; run
  result INCOMPLETE "skipped is not proven"; in_sec incomplete "new behaviour not proven: no reviewed tests for PR 61 yet"; }
t "[8b] validator skipped with a reason (validate/skipped.txt) -> INCOMPLETE showing that reason" d2_skipwhy
d2_scenwhy() { good_pr; rm "$R/cluster-scenarios.txt"; echo "no cluster scenarios for PR 61 (ci/cluster-cases/pr-61/)" > "$R/cluster-scenarios-skipped.txt"; run
  result INCOMPLETE "plan has a cluster row"; in_sec incomplete "but none ran – no cluster scenarios for PR 61"; has "cluster         not run: no cluster scenarios for PR 61" "reason in the cluster line"; }
t "[8b] scenarios skipped with a reason while the plan has a cluster row -> INCOMPLETE showing that reason" d2_scenwhy
d2_origin() { good_pr; sed -i 's/^  main:    abc/  main:    abc\n  origin:  fork (the PR'"'"'s branch is in someone\/x)/' "$R/chart-under-test.txt"; run; has "origin fork (the PR's branch is in someone/x)" "origin shown"; }
t "[8b] origin line of chart-under-test.txt shown in the cluster line" d2_origin
# ---- C2 (2026-12-20): validator PASS proves a chart PR; the AI plan is optional (checked if there, "not used" if not)
c2_noai() { good_pr; rm -r "$R/ai" "$R/cluster-scenarios.txt"; run; rc 0 PASS; result PASS "validator PASS is the proof (C2)"
  has "AI              not used (no ai/result.json – optional, C2)" "AI section says not used"; hasnt "no scenario plan" "old rule gone"
  hasnt "not proven" "nothing unproven"; has "scenarios       not planned (no AI plan)" "scenarios line honest"; slack "PR builds are always sent"
  grep -qF ':large_green_circle:' "$R/slack.json" || fail_if "Slack icon must be green for PASS"; }
t "[C2] chart PR: validator PASS, no AI plan, no cluster scenarios -> PASS (exit 0), AI 'not used'" c2_noai
c2_noai_dir() { good_pr; rm -r "$R/cluster-scenarios.txt"; rm "$R/ai/result.json"; run; rc 0 PASS; result PASS "empty ai/ folder = no plan"; has "not used (no ai/result.json" "said"; }
t "[C2][edge] ai/ folder there but no result.json -> same as no plan: PASS" c2_noai_dir
c2_noai_scen() { good_pr; rm -r "$R/ai"; run; rc 0 PASS; result PASS "scenario proved, no plan"; has "sc-12 runs with the command (sc-command.yaml) PROVED" "scenario still shown"; }
t "[C2] no AI plan, cluster scenario PROVED -> PASS (scenarios still counted)" c2_noai_scen
c2_noai_scenskip() { good_pr; rm -r "$R/ai" "$R/cluster-scenarios.txt"; echo "no cluster scenarios for PR 61 (ci/cluster-cases/pr-61/)" > "$R/cluster-scenarios-skipped.txt"; run
  rc 0 PASS; result PASS "no plan = no cluster row required"; has "cluster         not run: no cluster scenarios for PR 61" "reason shown"; }
t "[C2] no AI plan, no cluster scenarios (skipped with reason) -> PASS, reason in the cluster line" c2_noai_scenskip
c2_noai_scenfail() { good_pr; rm -r "$R/ai"; printf '== Cluster scenarios (1, Kubernetes 1.30, origin upstream)
  FAILS ON PR     sc-12 x (s.yaml)
      why
-- summary
' > "$R/cluster-scenarios.txt"; run
  rc 1 FAIL; result FAIL "scenario failure still wins"; in_sec failures "cluster scenario sc-12 x (s.yaml): FAILS ON PR"; }
t "[C2][neg] no AI plan, cluster scenario FAILS ON PR -> FAIL" c2_noai_scenfail
c2_noai_valfail() { good_pr; rm -r "$R/ai"; val '.result = "FAIL" | .tests[0].status = "rejected" | .tests[0].check = 3 | .tests[0].reason = "passes on main"'; run
  rc 1 FAIL; result FAIL "validator FAIL"; in_sec failures "new test rejected (check 3)"; }
t "[C2][neg] no AI plan, validator FAIL -> FAIL" c2_noai_valfail
c2_noai_gaps() { good_pr; rm -r "$R/ai"; val '.result = "GAPS" | .blocks = [{"status":"NOT COVERED","chart":"kubequery","file":"deployment.yaml","line":40,"condition":"if .Values.x","side":"false"}]'; run
  rc 3 INCOMPLETE; result INCOMPLETE "gaps"; in_sec incomplete "gap: no test takes kubequery deployment.yaml:40"
  [ "$(jq '.incomplete | length' "$R/report.json")" = 1 ] || fail_if "only the gap is a reason, not the missing AI plan"; }
t "[C2][neg] no AI plan, validator GAPS -> INCOMPLETE naming only the gap" c2_noai_gaps
c2_noai_otherpr() { good_pr; rm -r "$R/ai"; val '.pr = 62'; run; result INCOMPLETE "wrong PR"; in_sec incomplete "validator: report is for PR 62, this build tests PR #61"; }
t "[C2][neg] no AI plan, validator report for another PR -> INCOMPLETE" c2_noai_otherpr
c2_noai_nospec() { good_pr; rm -r "$R/ai"; stage spec "INCOMPLETE – the change's new behaviour is not tested yet (no spec)" "pass:x"; run
  result INCOMPLETE "spec still required"; in_sec incomplete "spec: no spec"; }
t "[C2][neg] validator PASS, no AI plan, but spec stage INCOMPLETE -> INCOMPLETE" c2_noai_nospec
c2_noai_changed() { good_pr; rm -r "$R/ai" "$R/cluster-scenarios.txt"; val '.existing = [{"cases":[{"result":"CHANGED","file":"b_test.yaml","it":"y"}]}]'; run
  rc 4 PWL; result "PASS WITH LIMITATIONS" "existing test changed"; in_sec limitations "existing test changed: b_test.yaml: y"; }
t "[C2] no AI plan, validator PASS with an existing test changed -> PASS WITH LIMITATIONS naming it" c2_noai_changed
c2_ai_error() { good_pr; ai '.status = "error" | .error = "timeout"'; run; rc 3 INCOMPLETE; result INCOMPLETE "AI there = checked"; in_sec incomplete "AI: error – timeout"; }
t "[C2][neg] AI plan there with status error, validator PASS -> INCOMPLETE (checked if present)" c2_ai_error
c2_ai_empty() { good_pr; : > "$R/ai/result.json"; run; result INCOMPLETE "empty file is not 'not used'"; in_sec incomplete "does not follow schema 1"; }
t "[C2][edge] ai/result.json there but empty -> INCOMPLETE (present = checked, never 'not used')" c2_ai_empty
c2_main() { good_main; run; rc 0 PASS; has "AI              not needed (no chart change)" "helm-automation build"; }
t "[C2] helm-automation build -> AI 'not needed (no chart change)'" c2_main
d2_nochange() { good_pr; rm -r "$R/validate" "$R/ai" "$R/cluster-scenarios.txt"; printf 'ok    no chart file changed (only tests/docs) – no spec needed\nSTAGE spec: PASSED\n' > "$R/spec.log"; run
  rc 0 PASS; result PASS "nothing to prove"; has "none (no chart change)" "said"; }
t "[proof] PR changes only tests/docs (spec: no chart file changed) -> PASS without validator" d2_nochange
d2_nospec() { good_pr; rm -r "$R/validate" "$R/ai"; stage spec "INCOMPLETE – the change's new behaviour is not tested yet (no spec)" "pass:x"; run; result INCOMPLETE "no spec"; has "spec: no spec" "named"; in_sec incomplete "spec: no spec"; }
t "[proof] PR #66 case: no spec -> INCOMPLETE" d2_nospec
d2_gaps() { good_pr; val '.result = "GAPS" | .mutations = [{"status":"SURVIVED","chart":"k8sosquery","file":"daemonset.yaml","line":12,"kind":"cond-true","change":"if -> true"}] | .promises = [{"covered":false,"kind":"positive","n":2,"line":"two labels"}]'; run
  result INCOMPLETE "gaps"; has "gap: break survived – k8sosquery daemonset.yaml:12 cond-true: if -> true" "break named"; has "gap: promise without a test – [spec positive 2] two labels" "promise named"; }
t "[proof] validator GAPS -> INCOMPLETE naming each gap" d2_gaps
d2_weak() { good_pr; val '.result = "FAIL" | .existing = [{"cases":[{"result":"WEAKENED","file":"a_test.yaml","it":"x","issues":["assert removed"]}]}]'; run
  result FAIL "weakened"; has "existing test weakened: a_test.yaml: x – assert removed" "named"; }
t "[proof] validator: existing test weakened -> FAIL" d2_weak
d2_planclus() { good_pr; rm "$R/cluster-scenarios.txt"; run; result INCOMPLETE "planned cluster row did not run"; has "the plan has 1 cluster scenario(s), but none ran" "said"; }
t "[proof] plan has a cluster row but no scenario ran -> INCOMPLETE" d2_planclus
d2_scenfail() { for st in "FAILS ON PR" "PASSES ON MAIN" "DIFFERS ON MAIN" "INVALID"; do
    good_pr; printf '== Cluster scenarios (1, Kubernetes 1.30, origin upstream)\n  %-15s sc-12 x (s.yaml)\n      why\n-- summary\n' "$st" > "$R/cluster-scenarios.txt"; run
    [ "$(cat "$R/report-result.txt")" = FAIL ] || fail_if "scenario $st must be FAIL"; done; }
t "[proof] scenario FAILS ON PR / PASSES ON MAIN / DIFFERS ON MAIN / INVALID -> FAIL" d2_scenfail

# ======================================== never a false PASS (bad inputs) ===
b_empty() { run; rc 3 INCOMPLETE; result INCOMPLETE "nothing ran"; has "no result files" "said"; }
t "[no false PASS] empty results folder -> INCOMPLETE" b_empty
b_noline() { good_main; echo "output, then killed" > "$R/unit.log"; run; result INCOMPLETE "no STAGE line"; has "stage unit: did not finish" "named"; }
t "[no false PASS] stage log without a STAGE line (killed) -> INCOMPLETE" b_noline
b_nojunit() { good_main; rm "$R/junit-lint.xml"; run; result INCOMPLETE "no proof"; has "stage lint: log says PASSED but it wrote no JUnit report" "said"; }
t "[no false PASS] stage PASSED without a JUnit report -> INCOMPLETE" b_nojunit
b_badxml() { good_main; echo '<testsuites><testsuite' > "$R/junit-lint.xml"; run; result INCOMPLETE "unreadable"; has "unreadable JUnit report: junit-lint.xml" "named"; }
t "[no false PASS] malformed JUnit XML -> INCOMPLETE" b_badxml
b_emptyxml() { good_main; : > "$R/junit-lint.xml"; run; result INCOMPLETE "empty"; }
t "[no false PASS] empty JUnit file -> INCOMPLETE" b_emptyxml
b_nocase() { good_main; echo '<testsuites><testsuite name="x" tests="0"></testsuite></testsuites>' > "$R/junit-lint.xml"; run; result INCOMPLETE "no test case = nothing proven"; }
t "[no false PASS] JUnit report with zero test cases -> INCOMPLETE" b_nocase
b_contra() { good_main; jx "$R/junit-lint.xml" lint "fail:x:bad"; run; result INCOMPLETE "log and report disagree"; has "log says PASSED but its JUnit report has 1 failure(s)" "said"; }
t "[no false PASS] log PASSED but JUnit has a failure -> INCOMPLETE (results disagree)" b_contra
b_unknown() { good_main; stage lint "MAYBE" "pass:x"; run; result INCOMPLETE "unknown word"; }
t "[no false PASS] unknown STAGE result word -> INCOMPLETE" b_unknown
b_badval() { good_pr; echo '{not json' > "$R/validate/report.json"; run; result INCOMPLETE "bad validator json"; has "not a valid validator report" "said"; }
t "[no false PASS] malformed validator report.json -> INCOMPLETE" b_badval
b_valerr() { good_pr; val '.result = "ERROR" | .errors = ["helm crashed"]'; run; result INCOMPLETE "validator error"; has "validator: ERROR – helm crashed" "said"; }
t "[no false PASS] validator ERROR -> INCOMPLETE" b_valerr
b_valpr() { good_pr; val '.pr = 62'; run; result INCOMPLETE "wrong PR"; has "report is for PR 62" "said"; }
t "[no false PASS] validator report for another PR -> INCOMPLETE" b_valpr
b_aischema() { for f in '.schema = 2' '.status = "great"' '.rows[0].level = "moon"' 'del(.rows)' '.rows[0].status = "ok"'; do
    good_pr; ai "$f"; run; [ "$(cat "$R/report-result.txt")" = INCOMPLETE ] || fail_if "AI result with $f must be INCOMPLETE"; done
  has "does not follow schema 1" "said"; }
t "[no false PASS] AI result not schema 1 (version, status, level, rows, row status) -> INCOMPLETE" b_aischema
b_aibroken() { good_pr; echo 'nope' > "$R/ai/result.json"; run; result INCOMPLETE "unreadable AI"; }
t "[no false PASS] AI result not JSON -> INCOMPLETE" b_aibroken
b_aistale() { good_pr; ai '.commit = "0000000000000000000000000000000000000000"'; run; result INCOMPLETE "stale AI result"; has "(stale)" "said"; }
t "[no false PASS] AI result for another commit -> INCOMPLETE" b_aistale
b_aierr() { good_pr; ai '.status = "error" | .error = "timeout"'; run; result INCOMPLETE "AI error"; has "AI: error – timeout" "said"; }
t "[no false PASS] AI status error -> INCOMPLETE" b_aierr
b_notwritten() { good_pr; ai '.rows += [{"id":"sc-05","type":"edge","level":"render","scenario":"empty","status":"not_written"}]'; run; result INCOMPLETE "row open although done"; }
t "[no false PASS] AI done but a row not written -> INCOMPLETE" b_notwritten
b_scencount() { good_pr; printf '== Cluster scenarios (2, Kubernetes 1.30, origin upstream)\n  PROVED          sc-12 x (s.yaml)\n      ok\n-- summary\n' > "$R/cluster-scenarios.txt"; run; result INCOMPLETE "count mismatch"; has "expected 2 scenario(s), found 1" "said"; }
t "[no false PASS] scenario summary count does not match -> INCOMPLETE" b_scencount
b_scenjunk() { good_pr; echo "garbage" > "$R/cluster-scenarios.txt"; run; result INCOMPLETE "unreadable"; }
t "[no false PASS] scenario summary unreadable -> INCOMPLETE" b_scenjunk
b_cut() { good_pr; rm "$R/chart-under-test.txt"; run; result INCOMPLETE "code under test unknown"; has "chart-under-test.txt missing" "said"; }
t "[no false PASS] PR build without chart-under-test.txt -> INCOMPLETE" b_cut
b_fresh() { good_main; FI=true; run; result INCOMPLETE "asked, no result"; has "fresh install: asked for, but no result" "said"
  jx "$R/junit-fresh-install.xml" fresh "pass:a" "fail:fresh.install:pod not ready"; run; result FAIL "fresh failed"; has "fresh install: fresh.install – pod not ready" "named"
  jx "$R/junit-fresh-install.xml" fresh "pass:a" "skip:bug 7"; run; result PASS "fresh passed"; }
t "[no false PASS] FRESH_INSTALL_TESTS: missing -> INCOMPLETE, failure -> FAIL, pass -> PASS" b_fresh
b_cluster() { good_main; CT=true; run; result INCOMPLETE "asked, no result"; jx "$R/junit-cluster-lock.xml" lock "pass:a"; run; result PASS "QA cluster passed"; }
t "[no false PASS] CLUSTER_TESTS: missing -> INCOMPLETE, pass -> PASS" b_cluster
# H4: upgrade-matrix.txt as ci/scripts/upgrade-matrix.sh writes it (an INCOMPLETE check is only a skipped JUnit case)
umtxt() {  # umtxt <F> <I> <W> <line>...: the report file
  local nf=$1 ni=$2 nw=$3; shift 3
  { echo "== Upgrade matrix (released versions from https://x, Kubernetes 1.30, Helm 4)"; echo "  k8sosquery: this build 1.6.0; from 1.5.0"
    printf '%s\n' "$@"; echo "-- $nf failed, $ni could not be checked, $nw warning(s) / known bug(s)"; } > "$R/upgrade-matrix.txt"
}
PL="  PASS        upgrade.k8sosquery-1.5.0 | install 1.5.0"
h4_missing() { good_main; UM=true; run; result INCOMPLETE "asked, no result"; has "upgrade matrix: asked for, but no result" "said"
  UM=""; run; result PASS "not asked -> not looked at"; }
t "[H4] UPGRADE_MATRIX asked but no upgrade-matrix.txt -> INCOMPLETE; not asked -> ignored" h4_missing
h4_pass() { good_main; UM=true; umtxt 0 0 1 "$PL" "  WARNING     upgrade.kubequery-1.2.0 | CRDs up to date: WARNING: old CRDs"; run
  result PASS "all checks passed, a warning is not a failure"; has "upgrade matrix: passed (1 checks, 1 warning(s)" "stage line"; }
t "[H4] all upgrade checks passed (a CRD warning shown, not counted) -> PASS" h4_pass
h4_fail() { good_main; UM=true; umtxt 1 0 0 "$PL" "  FAIL        upgrade.k8sosquery-1.5.0 | upgrade to this build (1.6.0): helm4 upgrade failed: immutable field"; run
  rc 1 FAIL; result FAIL "an upgrade break"; in_sec failures "upgrade matrix: k8sosquery-1.5.0 | upgrade to this build (1.6.0): helm4 upgrade failed: immutable field"
  has "upgrade matrix: 1 FAILED, 1 passed" "stage line"; }
t "[H4] an upgrade check FAILED -> FAIL naming chart, released version and reason" h4_fail
h4_inc() { good_main; UM=true; umtxt 0 1 0 "$PL" "  INCOMPLETE  upgrade.k8sosquery-1.4.0 | install 1.4.0: the released k8sosquery 1.4.0 does not install"
  jx "$R/junit-upgrade-matrix.xml" upgrade-matrix "pass:a" "skip:INCOMPLETE: x"; run
  rc 3 INCOMPLETE; result INCOMPLETE "a check that could not run is never PASS (even though its JUnit case is only 'skipped')"
  in_sec incomplete "upgrade matrix: k8sosquery-1.4.0 | install 1.4.0: the released k8sosquery 1.4.0 does not install – not checked"; }
t "[H4] a check could not run (INCOMPLETE line) -> INCOMPLETE, although JUnit shows it only as skipped" h4_inc
h4_setup() { good_main; UM=true; umtxt 0 1 0 "  INCOMPLETE  upgrade.setup | released versions from the Helm repo: could not download"; run
  result INCOMPLETE "no release list = nothing checked"; in_sec incomplete "upgrade matrix: setup | released versions from the Helm repo"; }
t "[H4] Helm repo index not readable (only the setup line) -> INCOMPLETE" h4_setup
h4_junk() { good_main; UM=true
  echo "garbage" > "$R/upgrade-matrix.txt"; run; result INCOMPLETE "no summary"; has "upgrade-matrix.txt unreadable" "said"
  umtxt 1 0 0 "$PL"; run; result INCOMPLETE "summary says 1 failed, no FAIL line (cut file)"
  umtxt 0 0 0; run; result INCOMPLETE "no check at all is never PASS"; }
t "[H4] upgrade-matrix.txt garbage / summary not matching its lines / no check at all -> INCOMPLETE (never PASS)" h4_junk
h4_refused() { good_main; UM=true; printf '%s\n' "upgrade-matrix refused: pr/70 is not proven to come from uptycslabs – fork / unproven code never runs on a real cluster" > "$R/upgrade-matrix-refused.txt"; umtxt 0 0 0 "$PL"; run
  result INCOMPLETE "refused (fork code)"; has "upgrade matrix: REFUSED" "stage line"; has "the asked-for test did not run" "says so"; }
t "[H4][C1] upgrade matrix REFUSED (fork code) -> INCOMPLETE with the reason, a stray result file never makes it PASS" h4_refused
# cluster-features.txt as ci/scripts/cluster-features.sh writes it (an INCOMPLETE or OPEN check is only a skipped JUnit case)
cftxt() {  # cftxt <summary> <line>...
  local s=$1; shift; { echo "== Customer options on real clusters (Kubernetes 1.30, Helm 4)"; [ $# = 0 ] || printf '%s\n' "$@"; echo "-- $s"; } > "$R/cluster-features.txt"; }
CP="  PASS        namespace | kubequery: runs"
cf_missing() { good_main; CFE=true; run; result INCOMPLETE "asked, no result"; has "cluster features: asked for, but no result" "said"; CFE=""; cftxt "0 passed, 1 failed, 0 open question(s), 0 skipped, 0 could not be checked" "  FAIL        options | x: y"; run; result PASS "not asked -> not looked at"; }
t "[features] CLUSTER_FEATURES asked but no cluster-features.txt -> INCOMPLETE; not asked -> ignored" cf_missing
cf_pass() { good_main; CFE=true; cftxt "1 passed, 0 failed, 1 open question(s), 1 skipped, 0 could not be checked" "$CP" "  OPEN        namespace | both charts: refused. Intended?" "  SKIP        options | pod replaced: cgroup v1"; run
  result PASS "an open question or a skip is not a failure"; has "cluster features: passed (1 checks, 1 skipped, 1 open question(s) for the chart owners" "stage line shows them"; }
t "[features] all passed, an open question and a skip shown -> PASS" cf_pass
cf_fail() { good_main; CFE=true; cftxt "1 passed, 1 failed, 0 open question(s), 0 skipped, 0 could not be checked" "$CP" "  FAIL        options | osquery: pull secret used: not in the pod"; run
  rc 1 FAIL; result FAIL "a check failed"; in_sec failures "cluster features: options | osquery: pull secret used: not in the pod"; has "cluster features: 1 FAILED, 1 passed" "stage line"; }
t "[features] a check FAILED -> FAIL naming the check and the reason" cf_fail
cf_inc() { good_main; CFE=true; cftxt "1 passed, 0 failed, 0 open question(s), 0 skipped, 1 could not be checked" "$CP" "  INCOMPLETE  failures | cluster made: no space"; run
  rc 3 INCOMPLETE; in_sec incomplete "cluster features: failures | cluster made: no space – not checked"; }
t "[features] a group could not run -> INCOMPLETE" cf_inc
cf_junk() { good_main; CFE=true; echo garbage > "$R/cluster-features.txt"; run; result INCOMPLETE "no summary"; has "cluster-features.txt unreadable" "said"
  cftxt "2 passed, 0 failed, 0 open question(s), 0 skipped, 0 could not be checked" "$CP"; run; result INCOMPLETE "summary says 2, one line (cut file)"
  cftxt "0 passed, 0 failed, 0 open question(s), 0 skipped, 0 could not be checked"; run; result INCOMPLETE "no check at all is never PASS"; }
t "[features] garbage / summary not matching its lines / no check at all -> INCOMPLETE (never PASS)" cf_junk
cf_refused() { good_main; CFE=true; printf 'INCOMPLETE  images allowed: kubequery: evil/x:1 not in the list\n' > "$R/cluster-features.txt"; run
  result INCOMPLETE "image refused"; has "nothing was installed – images allowed: kubequery: evil/x:1 not in the list" "the reason"
  cftxt "1 passed, 0 failed, 0 open question(s), 0 skipped, 0 could not be checked" "$CP"; echo "cluster-features refused: pr/70 is not proven" > "$R/cluster-features-refused.txt"; run
  result INCOMPLETE "fork code refused"; has "cluster features: REFUSED" "a stray result file never makes it PASS"; }
t "[features] image not allowed, or fork code REFUSED -> INCOMPLETE with the reason" cf_refused
# C1 (origin-gate.sh): a refused step never looks passed and never looks like "did not finish" – its reason is shown.
REFUSAL="fresh-install refused: pr/70 is not proven to come from uptycslabs (the PR's branch is in someone/x) – fork / unproven code never runs on a real cluster (only uptycslabs branches and PRs)"
c1_fresh() { good_main; FI=true; printf '%s\n' "$REFUSAL" > "$R/fresh-install-refused.txt"; run
  result INCOMPLETE "the asked-for fresh install did not run"; has "pr/70 is not proven to come from uptycslabs" "the reason is shown"
  has "the asked-for test did not run" "says the test did not run"; hasnt "fresh install: asked for, but no result" "not the generic 'did not finish'"
  has "fresh install: REFUSED" "stage line says REFUSED"
  jx "$R/junit-fresh-install.xml" fresh "pass:a"; run; result INCOMPLETE "a stray junit never turns a refusal into PASS"; }
t "[C1] fresh install REFUSED (fork code) -> INCOMPLETE with the reason, never PASS" c1_fresh
c1_upgrade() { good_main; UT=true; jx "$R/junit-cluster-check.xml" check "pass:api" "pass:nodes"
  run; result PASS "control: check passed, upgrade not refused (it ran in another file) -> PASS"
  printf '%s\n' "${REFUSAL/fresh-install/upgrade}" > "$R/upgrade-refused.txt"; run
  result INCOMPLETE "check passed but the asked-for upgrade was refused"; has "upgrade refused: pr/70 is not proven" "reason shown"
  has "QA cluster upgrade: REFUSED" "stage line"; has "QA cluster: passed" "the read-only check still counts"
  jx "$R/junit-cluster-check.xml" check "fail:cluster.check:api down"; run; result FAIL "a real check failure still wins over INCOMPLETE"; }
t "[C1] UPGRADE_TESTS refused, read-only check passed -> INCOMPLETE (not PASS); a check failure still FAIL" c1_upgrade
# C1b: the image check refused (written by fresh-install.sh / cluster-upgrade.sh) – INCOMPLETE naming the image
IMGREF="image check REFUSED the fresh install (helm4 install kubequery): evil.io/x/lookup:1 (not in ci/cluster/image-allowlist.yaml)"
c1b_fresh() { good_main; FI=true; printf '%s\n' "$IMGREF" > "$R/fresh-install-refused.txt"
  jx "$R/junit-fresh-install.xml" fresh "pass:cluster created" "fail:install kubequery:REFUSED: image(s) not allowed"; run
  rc 3 INCOMPLETE; result INCOMPLETE "image refused = no verdict"; in_sec incomplete "evil.io/x/lookup:1 (not in ci/cluster/image-allowlist.yaml) – the asked-for test did not run"
  has "fresh install: REFUSED (image not allowed, C1b)" "stage line names the image check"; hasnt "not proven uptycslabs code" "not the origin wording"
  [ "$(jq '.failures | length' "$R/report.json")" = 0 ] || fail_if "the refused install's red JUnit case must not turn it into FAIL"; }
t "[C1b] fresh install refused by the image check -> INCOMPLETE naming the image, stage line 'image not allowed', not FAIL" c1b_fresh
nt_fresh() { good_main; FI=true; echo "fresh install could not be tested (not the chart): image uptycs/x:1 could not be downloaded: Docker Hub's download limit is reached (429 Too Many Requests)" > "$R/fresh-install-not-tested.txt"
  jx "$R/junit-fresh-install.xml" fresh "skip:images pulled"; run; rc 3 INCOMPLETE; result INCOMPLETE "no image = no verdict"
  in_sec incomplete "Docker Hub's download limit is reached"; has "fresh install: could not be tested (images)" "stage line"; hasnt "REFUSED" "nothing was refused"; hasnt "fresh install: passed" "never passed"
  jx "$R/junit-fresh-install.xml" fresh "fail:fresh.install:pod not ready"; run; result FAIL "a real failure before it still counts"; has "pod not ready" "named"
  FI=false; run; result PASS "file of a test nobody asked for"; }
t "[images] fresh install without images -> INCOMPLETE with the reason, not 'refused', not passed; a real failure stays FAIL" nt_fresh
c1b_upgrade() { good_main; UT=true; jx "$R/junit-cluster-check.xml" check "pass:api"
  jx "$R/junit-cluster-upgrade.xml" upgrade "pass:default/kubequery: upgrade" "skip:default/k8sosquery: images allowed"
  printf 'image check REFUSED the QA upgrade of default/k8sosquery (not upgraded): nginx (not in ci/cluster/image-allowlist.yaml)\n' > "$R/upgrade-refused.txt"; run
  result INCOMPLETE "one release not upgraded"; in_sec incomplete "QA upgrade of default/k8sosquery (not upgraded): nginx"
  has "QA cluster upgrade: REFUSED (image not allowed, C1b)" "stage line"; has "QA cluster: passed" "the other release's results still count"; }
t "[C1b] QA upgrade: one release refused by the image check, the other tested -> INCOMPLETE naming it" c1b_upgrade
c1_notasked() { good_main; printf '%s\n' "$REFUSAL" > "$R/fresh-install-refused.txt"; printf '%s\n' "${REFUSAL/fresh-install/upgrade}" > "$R/upgrade-refused.txt"
  run; result PASS "refusal files of steps nobody asked for are ignored"; hasnt "REFUSED" "not mentioned"; }
t "[C1] refusal files but FRESH_INSTALL_TESTS / UPGRADE_TESTS not asked -> ignored (PASS)" c1_notasked
c1_clean() { good_main; FI=true; printf 'x\x07\x1b[31mred\n%s\n' "$(head -c 3000 /dev/zero | tr '\0' a)" > "$R/fresh-install-refused.txt"; run
  result INCOMPLETE "refused"; ! grep -q $'\x1b' "$R/report.txt" || fail_if "control characters from the reason file reached the report"
  [ "$(grep -o 'aaaa*' "$R/report.txt" | awk '{print length}' | sort -n | tail -1)" -le 400 ] || fail_if "the reason must be cut to 400 bytes"; }
t "[C1] refusal reason with control characters / 3000 bytes -> cleaned and cut to 400 bytes" c1_clean
b_conflict() { good_pr; echo "CONFLICT with main: charts/k8sosquery/values.yaml" >> "$R/chart-under-test.txt"; run; result FAIL "conflict"; has "conflicts with main" "said"; }
t "[result] PR conflicts with main -> FAIL" b_conflict
b_catalog() { good_pr; stage catalog "FAILED – the feature catalog on helm-automation needs updating; NOT caused by branch" "fail:x:y"; run; result "PASS WITH LIMITATIONS" "ours"; has "catalog: the feature catalog on helm-automation needs updating" "said"; }
t "[result] catalog needs updating on a PR (not its fault) -> PASS WITH LIMITATIONS" b_catalog
b_catmain() { good_main; stage catalog "FAILED – the feature catalog on helm-automation needs updating" "fail:x:y"; run; result FAIL "on helm-automation it is our failure"; }
t "[result] catalog stale on helm-automation itself -> FAIL" b_catmain
b_snapmain() { good_main; stage snapshots "OUTPUT CHANGED" "fail:default:x"; run; result FAIL "output changed on helm-automation"; }
t "[result] snapshot change on helm-automation itself -> FAIL" b_snapmain
b_snapnoj() { good_pr; stage snapshots "OUTPUT CHANGED by branch"; rm -f "$R/junit-snapshots.xml"; run; result INCOMPLETE "changed profiles unknown"; }
t "[no false PASS] snapshots changed but no JUnit (profiles unknown) -> INCOMPLETE" b_snapnoj
b_gen() { good_pr; mkdir -p "$R/generated"; : > "$R/generated/NEEDS_REVIEW"; run; result "PASS WITH LIMITATIONS" "drafts"; has "draft tests were generated" "said"; }
t "[result] draft tests waiting for review -> PASS WITH LIMITATIONS" b_gen
b_many() { good_main; local c=(); for i in $(seq 1 55); do c+=("fail:test $i:broken"); done; stage unit FAILED "${c[@]}"; run
  result FAIL "many"; has "unit: +45 more failing – see the Test Result page" "cut after 10"; [ "$(grep -c '^    - unit: test' <<<"$REP")" = 10 ] || fail_if "exactly 10 failing tests listed"; }
t "[result] 55 failing tests -> first 10 listed + '+45 more'" b_many

# ================================================== Jenkins result only worse ===
j_fail() { good_main; JR=FAILURE; run; rc 1 FAIL; result FAIL "Jenkins FAILURE is never improved"; has "Jenkins marked the build FAILURE" "said"; }
t "[jenkins] files all clean but Jenkins says FAILURE -> FAIL (report never improves a result)" j_fail
j_unst() { good_main; JR=UNSTABLE; run; result INCOMPLETE "unexplained yellow is not green"; }
t "[jenkins] files all clean but Jenkins says UNSTABLE -> INCOMPLETE, never PASS" j_unst
j_unst2() { good_pr; stage snapshots "OUTPUT CHANGED by branch" "fail:default:x"; JR=UNSTABLE; run; result "PASS WITH LIMITATIONS" "yellow explained by the snapshot"; }
t "[jenkins] UNSTABLE explained by a limitation -> PASS WITH LIMITATIONS" j_unst2
j_abort() { good_main; JR=ABORTED; run; result INCOMPLETE "aborted"; }
t "[jenkins] ABORTED -> INCOMPLETE" j_abort
j_odd() { good_main; JR=WHATEVER; run; result INCOMPLETE "unknown"; }
t "[jenkins] unknown Jenkins result -> INCOMPLETE" j_odd
j_nb() { good_pr; JR=NOT_BUILT; run; rc 5 superseded; [ ! -f "$R/report.txt" ] || fail_if "no report for a superseded build"; noslack "superseded"; }
t "[jenkins] NOT_BUILT (superseded) -> exit 5, no report, no Slack" j_nb
j_old() { good_main; JR=SUCCESS; for f in report.txt report.json slack.json; do echo old > "$R/$f"; done; run; result PASS "fresh"; noslack "old slack.json removed"; }
t "[jenkins] old report files from an earlier run are replaced, old slack.json removed" j_old

# =========================================================== Slack payload ===
# The message is for the whole team: line 1 what happened, line 2 result + link, then what a person must do, then numbers.
stext() { jq -r .text "$R/slack.json" 2>/dev/null; }
shas() { grep -qF -- "$1" <<<"$(stext)" || fail_if "Slack message must contain: $1 ($2); it is: $(stext)"; }
shasnt() { ! grep -qF -- "$1" <<<"$(stext)" || fail_if "Slack message must NOT contain: $1 ($2)"; }
s_exact() { good_pr; rm "$R/cluster-scenarios.txt"; rm -r "$R/ai"
  jx "$R/junit-snapshots.xml" snapshots.kubequery "fail:default:diff" "fail:openshift:diff" "pass:gke"; stage snapshots "OUTPUT CHANGED by branch 'pr/61'"
  JR=UNSTABLE; run; rc 4 PWL
  local want; want=$(printf '%s\n' ':large_yellow_circle: *PR #61 "k8sosquery: command/args override"* – nothing failed, but a person must look' \
    'PASS WITH LIMITATIONS · commit 3f2a1bc · <https://jenkins/job/x/9/|Open the build>' \
    ':eyes: *Please look* (1)' '• Chart output changed in 2 kubequery setups. Please confirm it is intended.' \
    ':white_check_mark: Existing tests: 3 passed, 0 failed' \
    ':white_check_mark: New tests: 1 accepted, 0 rejected · they caught 2 of 2 deliberate breaks' ':white_circle: Not tested on a cluster')
  [ "$(stext)" = "$want" ] || fail_if "the whole message must be exactly:
$want
--- but is:
$(stext)"; }
t "[slack] PR with changed chart output (like PR #66) -> the exact short message: what happened, what to do, numbers" s_exact
s_pass() { good_pr; run; [ "$(stext | head -1)" = ':large_green_circle: *PR #61 "k8sosquery: command/args override"* – everything passed' ] || fail_if "first line for PASS, got: $(stext | head -1)"
  shasnt "Please look" "nothing to do"; shasnt "Failed" "nothing failed"; shas "Cluster tests run: PR scenarios" "the scenario really ran"; }
t "[slack] PASS -> green first line 'everything passed', nothing to do listed" s_pass
s_fail() { good_main; stage unit FAILED "fail:tolerations kept:expected 1, got 0"; run
  [ "$(stext | head -1)" = ':red_circle: *helm-automation* – FAILED' ] || fail_if "first line for FAIL, got: $(stext | head -1)"
  shas ":x: *Failed* (1)" "heading"; shas "• unit: tolerations kept – expected 1, got 0" "names the test and why"; shasnt "Repro" "the command stays in the build"
  has "Repro: helm unittest" "the full report keeps the command"; shas ":x: Existing tests: 3 passed, 1 failed" "red number line"; shasnt "New " "no PR = no line about new tests"; }
t "[slack] failing test on helm-automation -> red, names the test, no Repro command, no 'New tests' line" s_fail
s_inc() { good_pr; rm -r "$R/validate"; run; [[ "$(stext | head -1)" == ':large_yellow_circle: '*' – not finished, no verdict yet' ]] || fail_if "first line for INCOMPLETE, got: $(stext | head -1)"
  shas ":warning: *Could not be checked* (1)" "heading"; shas ":white_circle: New behaviour: not tested" "never looks tested"; shasnt "New tests" "no made-up numbers"; }
t "[slack][neg] validator did not run -> 'no verdict yet' and 'New behaviour: not tested', never a check mark" s_inc
s_valfail() { good_pr; val '.result = "FAIL" | .summary.accepted = 0 | .summary.rejected = 1 | .tests[0].status = "rejected" | .tests[0].check = 3 | .tests[0].reason = "passes on main"'; run
  shas ":x: New tests: 0 accepted, 1 rejected" "red number line"; }
t "[slack][neg] a new test rejected -> red cross at 'New tests'" s_valfail
s_gaps() { good_pr; val '.result = "GAPS" | .summary.breaks_caught = 1 | .mutations = [{"status":"SURVIVED","chart":"k","file":"d.yaml","line":1,"kind":"c","change":"x"}]'; run
  shas ":warning: New tests: 1 accepted, 0 rejected · they caught 1 of 2 deliberate breaks" "warning, not a check mark"; }
t "[slack][neg] a deliberate break not caught -> warning at 'New tests', real numbers" s_gaps
s_nounit() { good_pr; rm "$R"/junit-unit*.xml; run; shas ":white_circle: Existing tests: no results" "0 tests is not a pass"; shasnt "Existing tests: 0 passed" "not shown as numbers"; }
t "[slack][neg] no unit test results -> 'no results', never '0 failed' with a check mark" s_nounit
s_cluster() { good_pr; FI=true; CT=true; UM=true; jx "$R/junit-fresh-install.xml" fresh "pass:a"; jx "$R/junit-cluster-check.xml" cluster "pass:a"
  printf '  PASS upgrade.kq-1 | x\n-- 0 failed, 0 could not be checked, 0 warning(s)\n' > "$R/upgrade-matrix.txt"; run
  shas "Cluster tests run: PR scenarios, fresh install, QA cluster, upgrade from older versions" "every cluster test that ran"; }
t "[slack] cluster tests ran -> each one named" s_cluster
s_feat() { good_pr; CFE=true; cftxt "1 passed, 0 failed, 0 open question(s), 0 skipped, 0 could not be checked" "$CP"; run; shas "customer options" "named"
  echo "refused: fork" > "$R/cluster-features-refused.txt"; run; shasnt "customer options" "refused = did not run"; }
t "[slack][features] customer options ran -> named; refused -> not named" s_feat
s_nocluster() { good_pr; rm "$R/cluster-scenarios.txt"; ai '.rows |= .[:1]'; jx "$R/junit-fresh-install.xml" fresh "pass:a"; jx "$R/junit-cluster-check.xml" cluster "pass:a"; echo x > "$R/upgrade-matrix.txt"; run
  shas "Not tested on a cluster" "files of tests nobody asked for do not count"
  FI=true; UM=true; echo "refused: fork" > "$R/fresh-install-refused.txt"; echo "refused: fork" > "$R/upgrade-matrix-refused.txt"; run; shas "Not tested on a cluster" "refused tests did not run"
  rm "$R/fresh-install-refused.txt"; echo "no image" > "$R/fresh-install-not-tested.txt"; run; shas "Not tested on a cluster" "no image = did not run"; }
t "[slack][neg] cluster tests not asked for or refused (left-over files there) -> 'Not tested on a cluster'" s_nocluster
s_two() { good_pr; jx "$R/junit-snapshots-a.xml" snapshots.kubequery "fail:default:d"; jx "$R/junit-snapshots-b.xml" snapshots.k8sosquery "fail:gke:d" "fail:default:d"
  rm "$R/junit-snapshots.xml"; printf "STAGE snapshots: OUTPUT CHANGED\n" > "$R/snapshots.log"; run; shas "Chart output changed in 2 k8sosquery setups and 1 kubequery setup. " "both charts, right plural"; }
t "[slack][edge] output changed in both charts -> counted per chart, 'setup' / 'setups'" s_two
s_escape() { good_pr; sed -i 's/"k8sosquery: command\/args override"/"<!channel> @channel <http:\/\/evil|click> \& `more`"/' "$R/chart-under-test.txt"; run
  slack "PR"; jq -e . "$R/slack.json" >/dev/null || fail_if "slack.json must be valid JSON"
  ! grep -qE '<!channel>|<http://evil|@channel|`' <<<"$(stext)" || fail_if "Slack text must not contain <!channel>, @channel, <http://evil or a backtick (would ping everyone / hide a link): $(stext)"
  shas '&lt;!channel&gt; ' "escaped title"; shas "&lt;http://evil|click&gt; &amp; 'more'" "escaped title"; }
t "[slack][neg] hostile PR title (<!channel>, @channel, hidden link, &, backticks) is made safe, payload is valid JSON" s_escape
s_escape_test() { good_main; stage unit FAILED "fail:bad &lt;!here&gt; @here name:m"; run
  ! grep -qE '<!here>|@here' <<<"$(stext)" || fail_if "a test name must not ping people: $(stext)"; shas "&lt;!here&gt;" "escaped test name"; }
t "[slack][neg] hostile test name in a failure line is made safe too" s_escape_test
s_long() { good_main; local c=(); for i in $(seq 1 10); do c+=("fail:$(printf 'x%.0s' $(seq 1 400)) $i:m"); done; stage unit FAILED "${c[@]}"; run
  slack "FAIL"; local n; n=$(jq -r '.text | length' "$R/slack.json"); [ "$n" -le 2800 ] || fail_if "Slack text must be at most 2800 characters, got $n"
  shas ":x: *Failed* (10)" "the real number"; shas "… +5 more in the build" "the cut must be said"; shas "xxx…" "a cut line says so"; }
t "[slack][edge] ten very long failures -> five short lines, '+5 more in the build'" s_long
s_amp() { good_main; local c=() a; a=$(printf '&amp;%.0s' $(seq 1 400)); for i in $(seq 1 10); do c+=("fail:$a $i:m"); done; stage unit FAILED "${c[@]}"; run
  local n; n=$(jq -r '.text | length' "$R/slack.json"); [ "$n" -le 2800 ] || fail_if "at most 2800 characters also when every character is escaped, got $n"
  ! grep -q '&' <<<"$(stext | sed 's/&amp;//g; s/&lt;//g; s/&gt;//g')" || fail_if "an escaped character was cut in half"; shas "more in the build" "the cut must be said"; }
t "[slack][edge] lines full of & (5x longer when escaped) -> still <= 2800 characters, no half '&amp;'" s_amp
s_off() { good_pr; SN=false; run; noslack "SLACK_NOTIFY=false"; result PASS "result unchanged"; }
t "[slack] SLACK_NOTIFY=false -> no message, same result" s_off
s_branch() { good_pr; CB=my-branch; sed -i 's/  PR:      #61 (refs\/pull\/61\/head)/  branch:  my-branch/' "$R/chart-under-test.txt"; val '.pr = 61'; run; slack "developer branch builds are sent too"; has "branch my-branch" "title"; shas "*branch my-branch " "title"; }
t "[slack] developer branch (not pr/N) build -> message written" s_branch

# ================================================================= usage ===
u_args() { OUT=$("$SCRIPT" extra 2>&1); RC=$?; rc 2 usage; grep -q Usage <<<"$OUT" || fail_if "usage text"; }
t "[usage] pr-report.sh with an argument -> exit 2 with usage" u_args

echo
echo "Report tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
