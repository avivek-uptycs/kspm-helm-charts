#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/test-report.sh – the per-build list of every test case (name in plain words, result, repro).
#
# Each test makes a fake workspace in a temp folder: ci-results/ with JUnit files (as the stages write them), maybe
# validate/report.json, report.txt, slack.json, and unit test files under charts/<chart>/tests/.
# Run (repo root, tool image – needs bash, yq, jq):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/test-report_test.sh
# One test: add a part of its name, e.g.  ... test-report_test.sh "unreadable"
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/test-report.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
SCRIPT=${RUN_SCRIPT:-$REPO/ci/scripts/test-report.sh}   # RUN_SCRIPT: a broken copy (test-report_breaks.sh)
PASS=0; FAILN=0; FAILED=()
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT

fail_if() { ERR+="  - $1"$'\n'; }
# put <path> <content>: a file in the fake workspace
put() { mkdir -p "$(dirname "$WS/$1")"; printf '%s\n' "$2" > "$WS/$1"; }
# junit <file> <testcase lines…>: a JUnit report as lib/junit.sh writes it
junit() { local f=$1; shift; put "ci-results/$f" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<testsuites>
  <testsuite name=\"x\" tests=\"$#\" failures=\"0\" errors=\"0\" skipped=\"0\">
$(printf '    %s\n' "$@")
  </testsuite>
</testsuites>"; }
tc()   { echo "<testcase classname=\"$1\" name=\"$2\"></testcase>"; }
tcf()  { echo "<testcase classname=\"$1\" name=\"$2\"><failure message=\"$3\">$4</failure></testcase>"; }
tcs()  { echo "<testcase classname=\"$1\" name=\"$2\"><skipped message=\"$3\"/></testcase>"; }
run() { OUT=$(cd "$WS" && env "$@" "$SCRIPT" 2>&1); RC=$?; TXT=$(cat "$WS/ci-results/test-cases.txt" 2>/dev/null); HTML=$(cat "$WS/ci-results/test-cases.html" 2>/dev/null); }
rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
has()  { grep -qF -- "$2" <<<"$1" || fail_if "$3 must contain: $2"; }
hasnt(){ ! grep -qF -- "$2" <<<"$1" || fail_if "$3 must NOT contain: $2"; }
txt()  { has "$TXT" "$1" "test-cases.txt ($2)"; }
html() { has "$HTML" "$1" "test-cases.html ($2)"; }
out()  { has "$OUT" "$1" "console output ($2)"; }
jsn()  { local v; v=$(jq -r "$1" "$WS/ci-results/test-cases.json" 2>/dev/null); [ "$v" = "$2" ] || fail_if "test-cases.json $1 must be '$2' ($3), got '$v'"; }
t() {
  local name=$1 fn=$2
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; TXT=""; HTML=""
  T=$(mktemp -d "$TMPROOT/t.XXXXXX"); WS=$T/ws; mkdir -p "$WS/ci-results"
  put ci-results/report.txt "PR #66 \"isolation\" @ 9249e0c        RESULT: INCOMPLETE"
  "$fn"
  if [ -z "$ERR" ]; then echo "PASS  $name"; PASS=$((PASS + 1))
  else
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/test-report_test.sh '$name'"
    echo "  Output (last 20 lines):"; tail -20 <<<"$OUT" | sed 's/^/    | /'; FAILN=$((FAILN + 1)); FAILED+=("$name")
  fi
}
# a unit test file as in charts/<chart>/tests/
unitfile() { put "charts/$1/tests/$2" "suite: \"$1 | $3\"
tests:
  - it: \"$4\"
    asserts: []
  - it: \"$5\"
    skip: {reason: \"$6\"}
    asserts: []"; }

# ---------------------------------------------------------------- normal ---
# Situation: a normal build – lint, unit (2 charts), snapshots, schemas all green, one known-bug skip.
# Expect: every test case once, totals right, header = report.txt's first line, exit 0.
n_all() {
  junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)" "$(tc lint.kubequery values.yaml)"
  junit junit-unit-kubequery.xml "$(tc 'unit.kubequery.Deployment basics' '[basics] default install -&gt; one replica')" \
    "$(tcs 'unit.kubequery.KNOWN BUGS' '[BUG] secrets must not be in the ConfigMap' "SKIPPED '[BUG] secrets must not be in the ConfigMap'")"
  junit junit-snapshots.xml "$(tc snapshots.k8sosquery gke)"
  junit junit-schemas.xml "$(tc schemas.k8s-1.29.0.kubequery agentless)"
  unitfile kubequery deployment_test.yaml "Deployment basics" "[basics] default install -> one replica" "[x] other" "y"
  unitfile kubequery known_bugs_test.yaml "KNOWN BUGS" "[ok] fine" "[BUG] secrets must not be in the ConfigMap" "KNOWN BUG #1 (security): audit secrets copied into ConfigMap flags"
  run; rc 0 "all results read"
  jsn .totals.all 6 "6 test cases"; jsn .totals.pass 5 "5 passed"; jsn .totals.skip 1 "1 skipped"; jsn .totals.fail 0 "none failed"
  txt 'HELM CHART TEST CASES – PR #66 "isolation" @ 9249e0c  RESULT: INCOMPLETE' "header = report.txt's verdict (spaces squeezed)"
  txt "The build RESULT above is decided by report.txt" "says who decides the result"
  txt "Totals: 6 test cases – 5 passed · 0 failed · 0 need a look · 1 skipped" "totals"
  [ "$(grep -c 'one replica' <<<"$TXT")" = 1 ] || fail_if "a passed test must be listed exactly once in the text"
  out "6 test cases: 5 passed · 0 failed · 0 need a look · 1 skipped" "console totals"
  out "Full list: ci-results/test-cases.txt · ci-results/test-cases.html" "console names both files"
  [ -s "$WS/ci-results/test-cases.html" ] || fail_if "test-cases.html must be written"
}
t "[normal] every test case listed once, totals and the build's verdict in the header" n_all
# Unit test names: written "situation -> expected"; the group is the suite title; repro = that test file.
n_unit() {
  junit junit-unit-k8sosquery.xml "$(tc 'unit.k8sosquery. fullnameOverride (names stay fixed)' '[name-override] nameOverride=myname -&gt; all names unchanged')"
  unitfile k8sosquery name_override_test.yaml "nameOverride / fullnameOverride (names stay fixed)" "[name-override] nameOverride=myname -> all names unchanged" "[b] x" "r"
  run; rc 0 "ok"
  txt "nameOverride=myname → all names unchanged" "'->' shown as an arrow"
  txt "-- k8sosquery › nameOverride / fullnameOverride (names stay fixed)" "group = the suite title from the test file (the JUnit class is mangled at '/')"
  txt '$T helm unittest -f "tests/name_override_test.yaml" charts/k8sosquery' "repro runs exactly that test file"
}
t "[normal] unit test: name with an arrow, grouped by its file's suite title, repro = its test file" n_unit
# A known-bug skip: the JUnit message only repeats the name; the reason is the skip: line of the test.
n_known() {
  junit junit-unit-kubequery.xml "$(tcs 'unit.kubequery.KNOWN BUGS' '[BUG] secrets must not be in the ConfigMap' "SKIPPED '[BUG] secrets must not be in the ConfigMap' ,")"
  unitfile kubequery known_bugs_test.yaml "KNOWN BUGS" "[ok] fine" "[BUG] secrets must not be in the ConfigMap" "KNOWN BUG #1 (security): audit secrets copied into ConfigMap flags"
  run; rc 0 "ok"
  txt "==== SKIPPED (1) – each with its reason" "skipped section"
  txt "why:   KNOWN BUG #1 (security): audit secrets copied into ConfigMap flags" "the real reason from the test file"
  hasnt "$TXT" "why:   SKIPPED '[BUG]" "test-cases.txt (the useless JUnit message must not be the reason)"
}
t "[normal] known-bug skip: reason taken from the test's skip: line, not the JUnit echo of its name" n_known
# Technical names become sentences.
n_words() {
  junit junit-schemas.xml "$(tc schemas.k8s-1.33.0.k8sosquery chart-defaults)" "$(tcs schemas.k8s-1.29.0.kubequery openshift 'known chart bug #9 (jira: none yet)')"
  junit junit-snapshots.xml "$(tc snapshots.kubequery protect-admission)"
  junit junit-lint.xml "$(tc lint.k8sosquery gke-values.yaml)"
  run; rc 0 "ok"
  txt 'k8sosquery, setup "chart-defaults": every object valid for Kubernetes 1.33.0' "schemas sentence with the full version"
  txt '-- Kubernetes 1.29.0      Repro: $T env K8S_VERSIONS=1.29.0 ci/scripts/validate-schemas.sh' "schemas repro per version (env inside the container)"
  txt "why:   known chart bug #9 (jira: none yet)" "schema skip reason"
  txt 'kubequery, setup "protect-admission": output same as the reviewed snapshot' "snapshot sentence"
  txt "k8sosquery with gke-values.yaml: helm lint --strict finds no problem" "lint sentence"
  txt '$T helm lint --strict charts/k8sosquery -f charts/k8sosquery/gke-values.yaml' "lint repro"
  txt "== 5. SCHEMAS – Will Kubernetes accept every object the chart makes?" "each group says the question it answers"
}
t "[normal] schemas / snapshots / lint names become plain sentences with their own repro" n_words
# Cluster tests: fresh install, upgrade matrix, QA cluster.
n_cluster() {
  junit junit-fresh-install.xml "$(tc fresh.k8s1-30-helm4 'install kubequery')" "$(tc fresh.k8s1-30-helm3 'uninstall')" \
    "$(tc fresh.k8s1-30-nodegroups 'node groups: never two osquery pods running on one node (every pod change watched)')" "$(tc fresh.setup 'run finished')"
  junit junit-upgrade-matrix.xml "$(tc upgrade.kubequery-1.2.9 'upgrade to this build (1.3.5)')" "$(tc upgrade.k8sosquery-1.5.0 'rollback to 1.5.0')"
  junit junit-cluster-features.xml "$(tc features.options 'osquery: own pull secret used')" "$(tcs features.namespace 'both charts in one namespace' 'OPEN: refused. Intended?')"
  junit junit-cluster-check.xml "$(tc cluster.check 'api: the cluster API answers')"
  junit junit-cluster-upgrade.xml "$(tc cluster.upgrade 'default/kubequery back at the baseline after the rollback')"
  junit junit-cluster-lock.xml "$(tc cluster.lock 'preflight: tools and kubeconfig')"
  run; rc 0 "ok"
  txt "-- Kubernetes 1.30 · Helm 4      Repro: FRESH_K8S=1.30 FRESH_HELM=4 FRESH_KEEP=1 ci/scripts/fresh-install.sh" "fresh install, Helm 4 sub-group + repro"
  txt "-- Kubernetes 1.30 · Helm 3" "Helm 3 sub-group"
  txt "-- Kubernetes 1.30 · node groups (3-node cluster, Helm 4)" "node-groups sub-group"
  txt "-- kubequery 1.2.9 → this build      Repro: KIND_KEEP=1 ci/scripts/upgrade-matrix.sh" "upgrade matrix sub-group"
  txt "-- k8sosquery 1.5.0 → this build" "second line"
  txt "-- customer options (scheduling, probes, labels, flags, Protect sidecar)      Repro: CF_GROUPS=options KIND_KEEP=1 ci/scripts/cluster-features.sh" "cluster features sub-group + repro"
  txt "OPEN: refused. Intended?" "an open question shows its text"; txt "== 13. CLUSTER FEATURES – Do the options customers use really work" "cluster features question"
  txt "-- health check (read-only)" "QA check"; txt "-- upgrade + always rollback" "QA upgrade"; txt "-- lock (one run at a time)" "QA lock"
  txt "ci/scripts/cluster-run.sh check upgrade" "QA upgrade repro includes the upgrade step"
  txt "== 11. FRESH INSTALL – Does the chart really install and work for a NEW customer" "fresh install question"
}
t "[normal] cluster tests: fresh install per Kubernetes/Helm, upgrade matrix per release, QA lock/check/upgrade" n_cluster
# QA agent checks (cluster-agents.sh): one sub-group per moment x question, in the QA cluster group; KNOWN = skipped
# with its reason; a failure keeps its own Repro; the existing QA sub-groups stay as they were.
n_agents() {
  junit junit-cluster-agents-k8sosquery-before.xml "$(tc cluster.agents.before.enrolled 'osquery: enrolled and sending data on every node')" \
    "$(tcs cluster.agents.before.config 'osquery: tags on every node = the chart&apos;s tags' 'KNOWN: FAIL – known QA problem QA-2')"
  junit junit-cluster-agents-kubequery-after-upgrade.xml "$(tc cluster.agents.after-upgrade.feature 'kubequery: image admission webhook served')" \
    "$(tcf cluster.agents.after-upgrade.enrolled 'kubequery: enrolled and sending data' 'no data accepted by Uptycs' 'Repro: kubectl logs -n kubequery kq-1 | grep code')"
  junit junit-cluster-agents-kubequery-after-rollback.xml "$(tc cluster.agents.after-rollback.config 'kubequery: flags file = the chart&apos;s ConfigMap')"
  junit junit-cluster-upgrade.xml "$(tc cluster.upgrade 'default/kubequery back at the baseline after the rollback')"
  run; rc 0 "report written"; jsn .totals.fail 1 "a failed agent check is a failed case"; jsn .totals.skip 1 "KNOWN = skipped"
  txt "-- agents now (before any upgrade) · enrolled at Uptycs" "before + enrolled sub-group"
  txt "-- agents now (before any upgrade) · chart settings delivered" "before + config sub-group"
  txt "-- agents after the upgrade · features active" "after-upgrade + feature sub-group"
  txt "-- agents after the rollback · chart settings delivered" "after-rollback sub-group"
  txt "KNOWN: FAIL – known QA problem QA-2" "KNOWN shown as skipped with its reason"
  txt "Repro: kubectl logs -n kubequery kq-1 | grep code" "a failed agent check keeps its own Repro"
  txt "-- upgrade + always rollback" "existing QA sub-group unchanged"
  txt "== 14. QA CLUSTER" "agent checks are in the QA cluster group"
}
t "[normal] QA agent checks -> sub-groups 'agents <moment> · <question>' in the QA cluster group, KNOWN skipped with reason, own Repro on failure" n_agents
# A failure: listed first with its reason, the detail and ITS OWN Repro line from the failure text.
n_fail() {
  junit junit-fresh-install.xml "$(tc fresh.k8s1-30-helm4 'install k8sosquery')" \
    "$(tcf fresh.k8s1-30-helm4 'kubequery: pods Running' 'pod kubequery-0 CrashLoopBackOff' 'last log: panic: x
Repro: FRESH_K8S=1.30 FRESH_HELM=4 FRESH_KEEP=1 ci/scripts/fresh-install.sh; kubectl --context kind-helm-fresh logs kubequery-0')"
  run; rc 0 "a failed test is reported, the report itself worked"
  jsn .totals.fail 1 "one failed"
  txt "==== FAILED (1) – start here" "failed section first"
  txt "FAIL  [Fresh install › Kubernetes 1.30 · Helm 4] kubequery: pods Running" "names group + test"
  txt "why:   pod kubequery-0 CrashLoopBackOff" "reason"; txt "| last log: panic: x" "detail shown"
  txt "Repro: FRESH_K8S=1.30 FRESH_HELM=4 FRESH_KEEP=1 ci/scripts/fresh-install.sh; kubectl --context kind-helm-fresh logs kubequery-0" "the failure's own repro (not the group's)"
  [ "$(awk '/==== FAILED/{f=NR} /==== EVERY TEST CASE/{e=NR} END{print (f && e && f < e) ? "ok" : "no"}' <<<"$TXT")" = ok ] || fail_if "FAILED must come before the full list"
  out "FAIL  [Fresh install › Kubernetes 1.30 · Helm 4] kubequery: pods Running" "console lists the failure"
  html "❌ FAIL" "html failure"; html "Failed (1) – start here" "html failed section"
}
t "[normal] a failed test: listed first with reason, detail and its own Repro (text, HTML, console)" n_fail
# Coverage: ~260 rows – summary per chart and measure in the text, the full list folded in the HTML.
n_cov() {
  local rows=(); for i in 1 2 3 4 5; do rows+=("$(tc coverage.keys.k8sosquery "key$i")"); done
  rows+=("$(tcs coverage.branches.k8sosquery '_helpers.tpl:14 if .Values.fullnameOverride' 'EXCEPTION intent-question: dead helper')")
  rows+=("$(tcf coverage.keys.kubequery 'webhook.port' 'no test sets it' 'add a test')")
  junit junit-coverage.xml "${rows[@]}"
  run; rc 0 "ok"
  txt "k8sosquery – settings (values keys): a test changes each one: 5 passed" "keys summary"
  txt "k8sosquery – template paths: a test takes every side of each if / with / range: 0 passed · 1 skipped" "branches summary"
  txt "FAIL  webhook.port – no test sets it" "a coverage gap is listed by name"
  hasnt "$TXT" "PASS  key3" "test-cases.txt (passed coverage rows are summarised, not listed)"
  txt "(every coverage row, with its reason: test-cases.html)" "points to the full list"
  hasnt "$TXT" "SKIP  [Coverage" "test-cases.txt top SKIPPED list (coverage exceptions stay in the Coverage summary)"
  html "key3" "html has every coverage row"; html "<details><summary>k8sosquery – settings" "folded"
}
t "[normal] coverage: summary per chart + gaps by name in the text, every row folded in the HTML" n_cov
# Snapshots changed on a PR / branch build: a reviewer decides (NEED A LOOK), not a failure; on our own branch: FAIL.
n_snap_branch() {
  junit junit-snapshots.xml "$(tcf snapshots.kubequery default 'chart output changed – see the diff' '+ --disable_uptycs_protect=true')"
  run CHART_BRANCH=pr/66; rc 0 "ok"
  jsn .totals.review 1 "need a look"; jsn .totals.fail 0 "not failed"
  txt "==== NEED A LOOK (1)" "section"; txt "output CHANGED by this branch – a reviewer decides" "plain reason"
  txt 'This build tested pr/66. Before any Repro, first run: $T ci/scripts/use-chart-branch.sh https://github.com/uptycslabs/kspm-helm-charts.git pr/66' "branch build: first step to reproduce"
  run; rc 0 "own branch"; jsn .totals.fail 1 "on helm-automation a changed snapshot is a failure"
  hasnt "$TXT" "This build tested" "test-cases.txt (no branch step without CHART_BRANCH)"
}
t "[normal] changed snapshot: NEED A LOOK on a PR build (with the first repro step), FAILED on our own branch" n_snap_branch
# The validator has no JUnit: its report.json gives one row per new test and per spec promise.
n_validate() {
  put ci-results/validate/report.json '{"pr":66,"errors":[],"result":"GAPS","tests":[
    {"chart":"kubequery","file":"kubequery_test.yaml","it":"[spec positive 1] Protect on -> networkpolicies","status":"accepted","baseline_same":false},
    {"chart":"kubequery","file":"kubequery_test.yaml","it":"[spec negative 2] no delete on pods","status":"rejected","check":3,"reason":"passes on main too"},
    {"chart":"kubequery","file":"kubequery_test.yaml","it":"[spec edge 9] same as old","status":"duplicate"}],
    "promises":[{"kind":"positive","n":1,"line":"Protect on -> rules","covered":true,"tests":["t1"]},
                {"kind":"edge","n":2,"line":"flag once","covered":false,"tests":[]}]}'
  run CHART_BRANCH=pr/66 SPEC_FILE=ci/specs/pr-66.yaml; rc 0 "ok"
  txt "PASS  [kubequery] [spec positive 1] Protect on -> networkpolicies" "accepted test"
  txt "rejected by check 3: passes on main too" "rejected with check + reason"
  txt "same meaning as an existing test – dropped" "duplicate"
  txt "LOOK  [New tests of this PR (validator) › spec promises] spec edge 2: flag once" "uncovered promise needs a look"
  txt '$T env CHART_BRANCH=pr/66 SPEC_FILE=ci/specs/pr-66.yaml VALIDATE_KEEP=1 ci/scripts/pr-prove.sh validate' "validator repro with this build's branch + spec"
}
t "[normal] validator: accepted / rejected / duplicate tests and uncovered spec promises, repro with the PR" n_validate
# Slack: the message gets a link to the HTML list.
n_slack() {
  junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"; put ci-results/slack.json '{"text":"PR #66 RESULT: INCOMPLETE"}'
  run BUILD_URL=http://jenkins/job/Helm-automation/71/; rc 0 "ok"
  [ "$(jq -r .text "$WS/ci-results/slack.json")" = "PR #66 RESULT: INCOMPLETE
<http://jenkins/job/Helm-automation/71/artifact/ci-results/test-cases.html|See all test cases>" ] || fail_if "slack.json text must end with the link line, got: $(cat "$WS/ci-results/slack.json")"
  txt "Build: http://jenkins/job/Helm-automation/71/" "build link in the text"
}
t "[normal] Slack message gets a 'See all test cases' link line; the text names the build" n_slack

# -------------------------------------------------------------- negative ---
# A broken result file: listed as a FAILED row (its tests are missing), other files still listed, exit 3.
g_broken() {
  junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"; put ci-results/junit-unit-kubequery.xml "<testsuites><testsuite><testcase"
  run; rc 3 "list incomplete"
  txt "result file junit-unit-kubequery.xml could NOT be read" "names the broken file"
  txt "its test cases are NOT in this list" "says what is missing"
  txt "k8sosquery with values.yaml" "the good file is still listed"
  txt "WARNING: some results could not be read or none were found – this list is INCOMPLETE" "warning in the header"
  out "the list is INCOMPLETE" "console warning"
}
t "[negative] unreadable JUnit file -> FAILED row naming it, others still listed, exit 3" g_broken
# No results at all (stages never ran): never an empty "all good" list.
g_none() {
  run; rc 3 "nothing found"
  txt "Totals: 0 test cases" "zero shown"; txt "this list is INCOMPLETE" "warned"
}
t "[negative] no result files at all -> 'INCOMPLETE' warning, exit 3 (never an empty all-good list)" g_none
# report.txt missing: no verdict to repeat – say so, never invent one.
g_noreport() {
  rm -f "$WS/ci-results/report.txt"; junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"
  run; rc 0 "list still made"
  txt "HELM CHART TEST CASES – (report.txt missing – the build has no verdict)" "no made-up verdict"
}
t "[negative] report.txt missing -> header says there is no verdict" g_noreport
# A JUnit file this script does not know: still listed by its raw names – never dropped.
g_unknown() {
  junit junit-newstage.xml "$(tc newstage.thing 'it works')" "$(tcf newstage.thing 'it breaks' 'boom' 'Repro: ./x.sh')"
  run; rc 0 "ok"
  txt "== 99. OTHER RESULTS" "other group"; txt "it works" "raw name kept"
  txt "FAIL  [Other results › junit-newstage.xml – newstage.thing] it breaks" "failure from an unknown file still in FAILED"
  txt "Repro: ./x.sh" "its own repro"
}
t "[negative] unknown JUnit file -> listed under 'Other results' by raw names, failures still first" g_unknown
# Names are data: HTML-escaped, never markup.
g_escape() {
  junit junit-lint.xml "$(tc lint.k8sosquery '&lt;script&gt;alert(1)&lt;/script&gt; &amp; &quot;q&quot;')"
  run; rc 0 "ok"
  hasnt "$HTML" "<script>alert(1)" "test-cases.html (a name must never become markup)"
  html "&lt;script&gt;alert(1)&lt;/script&gt; &amp;" "escaped name"
  hasnt "$HTML" "<script" "test-cases.html (no JavaScript at all)"
}
t "[negative] a test name with <script> and & -> escaped in the HTML, the page has no JavaScript" g_escape
# Last build's list must not survive a run that fails half-way (here: test-cases.json cannot be written).
g_stale() {
  put ci-results/test-cases.txt "OLD LIST"; put ci-results/test-cases.html "OLD"; mkdir -p "$WS/ci-results/test-cases.json"
  junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"
  run; rc 2 "could not write"
  [ ! -e "$WS/ci-results/test-cases.txt" ] && [ ! -e "$WS/ci-results/test-cases.html" ] \
    || fail_if "the old test-cases.txt/.html must be removed before writing – a failed run must not show last build's list"
  out "ERROR: could not write" "says the list was not written"
}
t "[negative] old test-cases files are removed first – a run that fails half-way leaves no old list" g_stale
# Usage: arguments are refused; a missing results folder is an error, nothing written.
g_usage() {
  OUT=$(cd "$WS" && "$SCRIPT" extra 2>&1); RC=$?; rc 2 "argument refused"; out "Usage" "usage shown"
  rm -rf "$WS/ci-results"; run; rc 2 "no results folder"; out "no results folder ci-results" "said"
}
t "[negative] an argument, or no results folder -> exit 2 with a clear message" g_usage
# Slack message unchanged when there is nothing to link to.
g_slack_none() {
  junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"; put ci-results/slack.json '{"text":"hello"}'
  run; rc 0 "ok"; [ "$(jq -r .text "$WS/ci-results/slack.json")" = hello ] || fail_if "without BUILD_URL slack.json must stay unchanged"
  rm -f "$WS/ci-results/slack.json"; run BUILD_URL=http://j/1/; rc 0 "ok"
  [ ! -e "$WS/ci-results/slack.json" ] || fail_if "no slack.json must be made up (Slack is pr-report.sh's decision)"
}
t "[negative] no BUILD_URL -> Slack message untouched; no slack.json -> none created" g_slack_none

# ------------------------------------------------------------------ edge ---
# A report with ONE testsuite and ONE testcase (yq gives objects, not lists).
e_single() {
  put ci-results/junit-lint.xml '<?xml version="1.0"?><testsuites><testsuite name="lint"><testcase classname="lint.kubequery" name="values.yaml"/></testsuite></testsuites>'
  run; rc 0 "ok"; jsn .totals.all 1 "one case"; txt "kubequery with values.yaml" "listed"
}
t "[edge] a JUnit file with exactly one test case is read" e_single
# helm-unittest writes several <testsuite> per file, with <error> for a broken test; an empty suite has no case.
e_multi() {
  put ci-results/junit-unit-k8sosquery.xml '<testsuites><testsuite name="a"><testcase classname="unit.k8sosquery.A" name="one"/></testsuite>
<testsuite name="b"><testcase classname="unit.k8sosquery.B" name="two"><error message="template not found">templates/x.yaml</error></testcase></testsuite>
<testsuite name="c"></testsuite></testsuites>'
  run; rc 0 "ok"; jsn .totals.all 2 "two cases"; jsn .totals.fail 1 "<error> counts as failed"
  txt "why:   template not found" "error message"
}
t "[edge] several testsuites, an <error> element (= failed) and an empty suite" e_multi
# A name with a line break stays on one line; a long failure is cut with a pointer to the log.
e_long() {
  local d=""; for i in $(seq 1 30); do d+="line $i"$'\n'; done
  junit junit-lint.xml "$(tcf lint.k8sosquery $'two\nlines' 'too long' "$d")"
  run; rc 0 "ok"
  txt "k8sosquery with two lines: helm lint" "line break in a name becomes a space"
  txt "| line 15" "first 15 detail lines"; hasnt "$TXT" "| line 16" "test-cases.txt (detail cut at 15 lines)"
  txt "| (… more in the stage log)" "says where the rest is"
}
t "[edge] a name with a line break stays on one line; a long failure is cut after 15 lines with a pointer" e_long
# A unit test whose file cannot be found (renamed / generated): the stage repro, never a wrong file.
e_nofile() {
  junit junit-unit-kubequery.xml "$(tc 'unit.kubequery.Gone' 'a test in no file')"
  run CHART_BRANCH=pr/66 SPEC_FILE=ci/specs/pr-66.yaml; rc 0 "ok"
  txt '$T env CHART_BRANCH=pr/66 SPEC_FILE=ci/specs/pr-66.yaml ci/scripts/pr-checks.sh unit' "falls back to the whole unit stage"
  txt "-- kubequery › Gone" "group from the JUnit class when no file"
}
t "[edge] unit test not found in any test file -> repro = the unit stage (with this build's branch + spec)" e_nofile
# The PR's generated tests (ci/generated/pr-N/<chart>_test.yaml) are run by the unit stage only.
e_generated() {
  junit junit-unit-kubequery.xml "$(tc 'unit.kubequery.pr-66' '[spec positive 1] networkpolicies')"
  put ci/generated/pr-66/kubequery_test.yaml 'suite: "kubequery | pr-66: network policy"
tests:
  - it: "[spec positive 1] networkpolicies"
    asserts: []'
  run CHART_BRANCH=pr/66 SPEC_FILE=ci/specs/pr-66.yaml; rc 0 "ok"
  txt "ci/scripts/pr-checks.sh unit   (generated tests: ci/generated/pr-66/kubequery_test.yaml)" "generated file named, stage repro"
  txt "-- kubequery › pr-66: network policy" "suite title"
}
t "[edge] the PR's generated tests -> repro via the unit stage, naming the generated file" e_generated
# Another results folder (RESULTS_DIR) is used for every input and output.
e_rd() {
  mkdir -p "$WS/out"; mv "$WS/ci-results/report.txt" "$WS/out/"
  put out/junit-lint.xml "$(cat <<'X'
<testsuites><testsuite><testcase classname="lint.k8sosquery" name="values.yaml"/></testsuite></testsuites>
X
)"
  run RESULTS_DIR=out; rc 0 "ok"
  [ -s "$WS/out/test-cases.txt" ] && [ ! -e "$WS/ci-results/test-cases.txt" ] || fail_if "outputs must go to RESULTS_DIR (out/)"
  grep -qF 'RESULT: INCOMPLETE' "$WS/out/test-cases.txt" || fail_if "header must come from out/report.txt"
}
t "[edge] RESULTS_DIR elsewhere -> read from and written to that folder" e_rd

echo
echo "test-report tests: $PASS passed, $FAILN failed"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
