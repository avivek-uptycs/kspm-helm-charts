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
export TEST_REPORT_LIB=${TEST_REPORT_LIB:-$REPO/ci/scripts/lib}   # a broken copy of the page template (test-report_breaks.sh)
SCRIPT=${RUN_SCRIPT:-$REPO/ci/scripts/test-report.sh}   # RUN_SCRIPT: a broken copy (test-report_breaks.sh)
PASS=0; FAILN=0; FAILED=()
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT

# shellcheck source=ci/scripts/lib/parts.sh
. "$REPO/ci/scripts/lib/parts.sh"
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
run() { OUT=$(cd "$WS" && env "$@" "$SCRIPT" 2>&1); RC=$?; TXT=$(cat "$WS/ci-results/test-cases.txt" 2>/dev/null); HTML=$(sed "/<style>/,/<\/style>/d" "$WS/ci-results/test-cases.html" 2>/dev/null); CSS=$(cat "$WS/ci-results/test-cases.css" 2>/dev/null); }   # HTML: without the style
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
  mine || return 0
  ERR=""; OUT=""; RC=""; TXT=""; HTML=""; CSS=""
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
  txt "OPEN: refused. Intended?" "an open question shows its text"; txt "== 13. FEATURE TESTS – Do the options customers use really work" "cluster features question"
  txt "-- health check (read-only)" "QA check"; txt "-- upgrade + always rollback" "QA upgrade"; txt "-- lock (one run at a time)" "QA lock"
  txt "ci/scripts/cluster-run.sh check upgrade" "QA upgrade repro includes the upgrade step"
  txt "== 11. INSTALL TESTS – Does the chart really install and work for a NEW customer" "fresh install question"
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
  txt "FAIL  [Install Tests › Kubernetes 1.30 · Helm 4] kubequery: pods Running" "names group + test"
  txt "why:   pod kubequery-0 CrashLoopBackOff" "reason"; txt "| last log: panic: x" "detail shown"
  txt "Repro: FRESH_K8S=1.30 FRESH_HELM=4 FRESH_KEEP=1 ci/scripts/fresh-install.sh; kubectl --context kind-helm-fresh logs kubequery-0" "the failure's own repro (not the group's)"
  [ "$(awk '/==== FAILED/{f=NR} /==== EVERY TEST CASE/{e=NR} END{print (f && e && f < e) ? "ok" : "no"}' <<<"$TXT")" = ok ] || fail_if "FAILED must come before the full list"
  out "FAIL  [Install Tests › Kubernetes 1.30 · Helm 4] kubequery: pods Running" "console lists the failure"
  html "✕ Failed" "html failure"; html '<section class="panel" id="look"><h1>Needs attention</h1>' "html section with the failures"
  html "1 of 2 test cases failed." "the summary of the tab says how many failed"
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
  html "key3" "html has every coverage row"; html '<details class="sub"><summary>k8sosquery – settings' "folded"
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

# ---- the page (test-cases.html + test-cases.css)
# Every tab leads to a panel, the open tab is marked, the style is in its own file (Jenkins blocks styles in the page).
n_page() {
  junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"; junit junit-schemas.xml "$(tc schemas.k8s-1.29.0.kubequery default)" "$(tc schemas.k8s-1.33.0.kubequery default)"
  put ci-results/report.json '{"commit":"","failures":[],"incomplete":[],"limitations":[],"stages":[]}'
  run BUILD_URL=http://jenkins/job/Helm-automation/71/ GIT_COMMIT=0123456789abcdef; rc 0 "ok"
  html "<b>Helm Automation Test Report</b>" "heading"; html "Helm-automation build #71" "build number"; html "<code>0123456</code>" "short commit"
  grep -qE '[0-9]{2} [A-Z][a-z]{2} 20[0-9]{2}, [0-9]{2}:[0-9]{2} IST' <<<"$HTML" || fail_if "the page must show date and time (IST)"
  html '<link rel="stylesheet" href="test-cases.css">' "style file linked"; has "$CSS" ".panel:target" "test-cases.css (tabs)"
  has "$CSS" 'body:has(#g2:target) nav a[href="#g2"]' "test-cases.css (open tab marked)"; has "$CSS" 'nav a[href="#k1-33"]' "test-cases.css (version tab marked)"
  grep -qF ".panel:target" "$WS/ci-results/test-cases.html" || fail_if "the page must also hold a copy of the style (a downloaded page has no css file)"
  local i; for i in $(grep -oE 'href="#[^"]+"' <<<"$HTML" | sort -u | sed 's/href="#//; s/"//'); do grep -qF "id=\"$i\"" <<<"$HTML" || fail_if "link #$i leads nowhere"; done
  ! grep -qE ' style="' <<<"$HTML" || fail_if "no style=\"\" attribute (Jenkins blocks it)"
}
t "[normal] page: heading, build number, commit, date; every tab leads somewhere; style in test-cases.css and in the page" n_page
# What we tested: PR number + GitHub link in the top bar (it stays on every tab), box on the Overview.
bar() { sed -n '/<header/,/<\/header>/p' <<<"$HTML"; }
PRSPEC='# PR #66 "CON-7: isolate <pods>"
pr: 66
jira: CON-7  # key
title: "Protect on -> pods can be isolated"
charts: [kubequery]'
prbuild() { junit junit-lint.xml "$(tc lint.kubequery values.yaml)"; put ci-results/report.json '{"commit":"9249e0c1111111111111111111111111111111aa","failures":[],"incomplete":[],"limitations":[],"stages":[]}'; }
n_pr() {
  prbuild; put ci/specs/pr-66.yaml "$PRSPEC"; run CHART_BRANCH=pr/66 GIT_COMMIT=0123456789abcdef; rc 0 "ok"
  has "$(bar)" 'href="https://github.com/uptycslabs/kspm-helm-charts/pull/66" target="_blank" rel="noopener">PR #66</a>' "top bar"
  html "What we tested" "box"; html "#66 CON-7: isolate &lt;pods&gt;</a>" "PR name, escaped"; html 'href="https://uptycsjira.atlassian.net/browse/CON-7"' "Jira link"
  html "Protect on -&gt; pods can be isolated" "promise"; html "<dt>Charts changed</dt><dd>kubequery</dd>" "charts"
  html 'kspm-helm-charts/commit/9249e0c1111111111111111111111111111111aa"' "commit link"
}
n_nopr() {
  junit junit-lint.xml "$(tc lint.kubequery values.yaml)"; run A=b; rc 0 "ok"
  has "$(bar)" "helm-automation branch (no PR)" "top bar"; hasnt "$HTML" "What we tested" "page without a PR"; hasnt "$HTML" "/pull/" "page without a PR"; jsn .pr null "no PR"
  run CHART_BRANCH=feature/x; has "$(bar)" "Branch feature/x (no PR)" "top bar, other branch"; hasnt "$HTML" "/pull/" "other branch"
}
e_nospec() {
  prbuild; run CHART_BRANCH=pr/66; rc 0 "ok"; html "this PR has no spec file (ci/specs/pr-66.yaml)" "no spec"; html "/pull/66" "link stays"; hasnt "$HTML" "<dt>Jira</dt>" "no spec"
  put ci/specs/pr-66.yaml "${PRSPEC/pr: 66/pr: 65}"; run CHART_BRANCH=pr/66; html "spec file of this PR could not be read" "spec of another PR"; hasnt "$HTML" "pods can be isolated" "spec of another PR"
  put ci/specs/pr-66.yaml "a: [broken"; run CHART_BRANCH=pr/66; rc 0 "ok"; html "spec file of this PR could not be read" "broken spec"; html "/pull/66" "link stays, broken spec"
}
e_links() {
  prbuild; put ci/specs/pr-66.yaml "${PRSPEC/CON-7  # key/none}"
  run CHART_BRANCH=pr/66 CHART_REPO=https://github.com/me/my.charts; html "<dt>Jira</dt><dd>no ticket</dd>" "jira: none"; hasnt "$HTML" "/browse/" "jira: none"; html 'https://github.com/me/my.charts/pull/66"' "PR in a fork"
  run CHART_BRANCH=pr/66 CHART_REPO=https://user:SECRET@github.com/me/c.git; html 'https://github.com/me/c/pull/66"' "repo with a login"; hasnt "$(bar)" "SECRET" "top bar"
  run CHART_BRANCH=pr/66 CHART_REPO=/tmp/local.git; has "$(bar)" "PR #66" "top bar, not GitHub"; hasnt "$HTML" "/pull/66" "not GitHub"
}
t "[normal] page: PR number links to GitHub on every tab; box with PR, Jira, promise, charts, commit" n_pr
t "[normal] page: build without a PR says so, no PR link" n_nopr
t "[edge] page: PR without a spec, with a broken one, or another PR's -> says so, link stays" e_nospec
t "[edge] page: PR links – no Jira ticket, fork, repo with a login, not GitHub" e_links
# Seen in Jenkins #78: the Generate step was listed under "Other results". It belongs to the PR spec.
n_generate() {
  junit junit-spec.xml "$(tc spec.pr-66 'spec is complete')"; junit junit-generate.xml "$(tc generate.pr-66 'reviewed tests committed in ci/generated/pr-66/')"
  run CHART_BRANCH=pr/66 SPEC_FILE=ci/specs/pr-66.yaml; rc 0 "ok"
  jsn '[.rows[].group] | unique | join(",")' "PR spec" "both in PR spec"; txt "-- test drafts from the spec" "own part"
  txt "SPEC_FILE=ci/specs/pr-66.yaml ci/scripts/pr-checks.sh generate" "repro"; hasnt "$HTML" "Other results" "test-cases.html"
}
t "[normal] page: Generate step listed under PR spec, not under Other results" n_generate
# Every test tab opens with a summary: what, how, why, tested on, result.
n_about() {
  junit junit-fresh-install.xml "$(tc fresh.k8s1-30-helm4 'install kubequery')" "$(tc fresh.k8s1-30-helm3 'install kubequery')"
  run; rc 0 "ok"
  html "<b>A new customer can install both charts.</b>" "what it checks"; html "<dt>How</dt>" "how"; html "<dt>Why it matters</dt>" "why"
  html "<dt>Tested on</dt><dd>Kubernetes 1.30 · Helm 4, Kubernetes 1.30 · Helm 3</dd>" "tested on"; html "Everything that ran passed." "result"
  html '<th class="vc">Kubernetes 1.30 · Helm 4</th><th class="vc">Kubernetes 1.30 · Helm 3</th>' "one column per version"
  [ "$(grep -o '<td>install kubequery</td>' <<<"$HTML" | wc -l)" -ge 1 ] || fail_if "the same check is one row"
}
t "[normal] page: a test tab opens with a summary; the same check side by side per version" n_about
# The Kubernetes version of cluster tests is what the script recorded, never a guess.
n_k8s() {
  junit junit-upgrade-matrix.xml "$(tc upgrade.kubequery-1.2.9 'upgrade to this build (1.3.5)')"
  sed -i 's#<testcase#<properties><property name="kubernetes" value="1.33"/></properties>\n    <testcase#' "$WS/ci-results/junit-upgrade-matrix.xml"
  run; rc 0 "ok"; jsn '.rows[0].k8s' 1.33 "version from the JUnit property"; html 'id="k1-33"' "tab for that version"; hasnt "$HTML" "1.30" "test-cases.html (no other version)"
  junit junit-upgrade-matrix.xml "$(tc upgrade.kubequery-1.2.9 'upgrade to this build (1.3.5)')"
  run; rc 0 "ok"; jsn '.rows[0].k8s' "" "not recorded"; hasnt "$HTML" "Kubernetes 1." "test-cases.html (version not recorded = none shown)"; hasnt "$HTML" "Kubernetes null" "test-cases.html"
}
t "[normal] page: Kubernetes version of a cluster test = what the script recorded; not recorded = not shown" n_k8s
# Who wrote the new tests: AI file, a test a person added, approval; the validator's proof per test.
n_ai() {
  put ci/generated/pr-66/kubequery_test.yaml '# REVIEWED 2026-12-21 Asha R – AI draft
suite: "kubequery | pr-66"
tests:
  - it: "[spec positive 1] rule is there"
    asserts: []
  # added by: Ben
  - it: "[spec edge 2] flag once"
    asserts: []'
  put ci-results/validate/report.json '{"pr":66,"tests":[
    {"chart":"kubequery","file":"kubequery_test.yaml","it":"[spec positive 1] rule is there","status":"accepted","baseline_same":false,"on_pr":"pass","on_main":"fail"},
    {"chart":"kubequery","file":"kubequery_test.yaml","it":"[spec edge 2] flag once","status":"rejected","check":3,"reason":"passes on main too","on_pr":"pass","on_main":"pass"}]}'
  run CHART_BRANCH=pr/66; rc 0 "ok"
  jsn '[.ai.tests[].by] | join(",")' "AI,Ben" "AI wrote the file, Ben added one test"; jsn .ai.approved_by "Asha R, 2026-12-21" "who approved"
  jsn '[.ai.tests[] | "\(.kind) \(.on_pr) \(.off_pr) \(.status)"] | join(", ")' "positive true true PASS, edge true false FAIL" "proof per test"
  html '<span class="pill ai">AI</span>' "AI mark"; html "<td>Ben</td>" "person"; html "passes on main too" "why rejected"
}
t "[normal] page: AI test cases – who wrote each test, who approved, proved with and without the change" n_ai
# PASS WITH LIMITATIONS: the reason, and the changed lines once for all setups with the same change.
n_why() {
  put ci-results/report.txt 'PR #66 "x" @ 9249e0c   RESULT: PASS WITH LIMITATIONS'
  put ci-results/report.json '{"commit":"9249e0c","limitations":["snapshots: chart output changed in 2 profile(s) – review the diff: kubequery/default, kubequery/gke"]}'
  local d; d=$'rules\n  + one list entry added:\n    - networkpolicies'; for i in $(seq 1 20); do d+=$'\n'"    - line$i"; done
  junit junit-snapshots.xml "$(tcf snapshots.kubequery default 'chart output changed – see the diff' "$d")" "$(tcf snapshots.kubequery gke 'chart output changed – see the diff' "$d")"
  run CHART_BRANCH=pr/66; rc 0 "ok"
  html "Why it is not a full pass" "reason box"; html "The chart output changed in 2 kubequery setups. A person must confirm it is intended." "reason in plain words"
  html "The same change is in 2 customer setups" "same change shown once"; html '<span class="add">    - line20</span>' "whole change, more than 15 lines"
  hasnt "$TXT" "line20" "test-cases.txt (stays short)"; hasnt "$HTML" "did not finish" "test-cases.html (a finished build)"
}
t "[normal] page: why it is not a full pass, and what changed (all lines, once per change)" n_why

# -------------------------------------------------------------- negative ---
# An unfinished build says so on every tab; an INCOMPLETE that did finish does not claim it stopped.
g_unfinished() {
  put ci-results/report.json '{"incomplete":["stage unit: did not finish (no line in unit.log)"],"stages":["lint: passed (1 passed, 0 skipped)","unit: did not finish"]}'
  junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"; run; rc 0 "ok"
  html "This build did not finish." "banner"; html "1 step did not finish:</b> Unit Tests" "which step"; hasnt "$HTML" "Everything passed" "test-cases.html"
  put ci-results/report.json "{\"incomplete\":[\"spec: no spec – the change's new behaviour is not tested yet | Repro: x\"]}"
  run; rc 0 "ok"; html "This build is incomplete." "banner"; hasnt "$HTML" "did not finish" "test-cases.html (the build did finish)"
  html "new behaviour is not tested yet</li>" "the reason, without the Repro"
}
t "[negative] page: unfinished build -> banner on every tab and what is missing; no spec -> 'incomplete', not 'did not finish'" g_unfinished
# FAIL without a failed test case (branch conflict): the page still says why.
g_failwhy() {
  put ci-results/report.txt "PR #5   RESULT: FAIL"; put ci-results/report.json '{"failures":["chart branch: conflicts with main – charts/x"]}'
  junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"; run; rc 0 "ok"; html "Why it failed" "box"; html "conflicts with main" "reason"; hasnt "$HTML" "Every test that ran passed" "test-cases.html"
}
t "[negative] page: FAIL without a failed test case -> the reason from report.json is shown" g_failwhy
# Nobody marked who wrote the tests: say so, never guess. A person added something to an AI file without marking it: say that.
g_nomark() {
  local v='{"pr":7,"tests":[{"chart":"kubequery","file":"kubequery_test.yaml","it":"a","status":"accepted"}]}'
  put ci-results/validate/report.json "$v"
  put ci/generated/pr-7/kubequery_test.yaml $'# our tests\nsuite: x\ntests:\n  - it: "a"\n    asserts: []'
  run CHART_BRANCH=pr/7; jsn '.ai.tests[0].by' "not recorded" "no mark"; jsn .ai.approved_by "" "not approved"; html "nobody yet" "approval missing"
  put ci/generated/pr-7/kubequery_test.yaml $'# REVIEWED 2026-12-21 Asha – AI draft (cloud agent), + edge 3\nsuite: x\ntests:\n  - it: "a"\n    asserts: []'
  run CHART_BRANCH=pr/7; jsn '.ai.tests[0].by' "AI, file changed in review" "changed without a mark"
  html "<b>0</b><span>written by AI</span>" "not counted as pure AI"; html "<b>1</b><span>in an AI file that a person changed</span>" "own number"
  rm -r "$WS/ci-results/validate"; junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"; run CHART_BRANCH=pr/7; html "the check that proves them did not run" "new tests, but not checked"
}
t "[negative] page: no mark who wrote a test -> 'not recorded'; AI file changed without a mark -> says so; tests not checked -> says so" g_nomark
# The page template is missing: exit 2, no half page.
g_nolib() {
  junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"; run TEST_REPORT_LIB="$WS/none"; rc 2 "not written"
  out "ERROR: could not write" "said"; [ ! -e "$WS/ci-results/test-cases.html" ] && [ ! -e "$WS/ci-results/test-cases.css" ] || fail_if "no half page may be left"
}
t "[negative] page template missing -> exit 2, no half page left" g_nolib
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
  put ci-results/test-cases.txt "OLD LIST"; put ci-results/test-cases.html "OLD"; put ci-results/test-cases.css "OLD"; mkdir -p "$WS/ci-results/test-cases.json"
  junit junit-lint.xml "$(tc lint.k8sosquery values.yaml)"
  run; rc 2 "could not write"
  [ ! -e "$WS/ci-results/test-cases.txt" ] && [ ! -e "$WS/ci-results/test-cases.html" ] && [ ! -e "$WS/ci-results/test-cases.css" ] \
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
  txt "| line 15" "first 15 detail lines"; hasnt "$TXT" "| line 16" "test-cases.txt (detail cut at 15 lines)"; hasnt "$HTML" "line 16" "test-cases.html (detail cut at 15 lines)"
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

echo; parts_line
echo "test-report tests: $PASS passed, $FAILN failed"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
