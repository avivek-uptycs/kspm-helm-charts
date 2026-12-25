#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/cluster-upgrade.sh (E3 – upgrade the installed releases, check, always roll back)
#
# No cluster needed: ci/scripts/tests/fake-upgrade.sh plays the CHANGING calls (helm4 upgrade / rollback, kubectl
# apply --dry-run=server, kubectl diff) and hands every read to fake-cluster.sh, which plays the QA cluster as surveyed
# 2026-12-11 (fixtures/qa-cluster: k8sosquery revision 2, kubequery revision 3). The real cluster-check.sh runs inside.
# Each test changes the fake cluster to build one situation, runs the script, and looks at exit code, output,
# the JUnit report and the calls it made.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/cluster-upgrade_test.sh
# Run one test:  add a part of its name, e.g.  ... cluster-upgrade_test.sh "[rollback]"
# Against a real cluster: LOCK_HOLDER=me ci/scripts/cluster-run.sh check upgrade  (proven on kind 2026-12-14, see DECISIONS)
#
# Each test: Situation = what is on the cluster, Expect = what the script must do + why, Repro = how to see it by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/cluster-upgrade.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
UP=${UPGRADE_SCRIPT:-"$REPO/ci/scripts/cluster-upgrade.sh"}   # UPGRADE_SCRIPT: a deliberately broken copy (cluster-upgrade_breaks.sh)
FAKE="$REPO/ci/scripts/tests/fake-upgrade.sh"
TMPROOT=$(mktemp -d); trap 'pkill -f "$TMPROOT" 2>/dev/null; rm -rf "$TMPROOT"' EXIT
RULE=compliance-rule-automount-service-account-token

# ---------------------------------------------------------------- helpers ---
new_world() {
  W="$TMPROOT/w-$RANDOM$RANDOM"; mkdir -p "$W/bin" "$W/res"
  cp -r "$REPO/ci/scripts/tests/fixtures/qa-cluster" "$W/api"; cp "$REPO"/ci/scripts/tests/fixtures/upgrade/*.yaml "$W/api/"
  cp "$W/api/pods.json" "$W/api/pods.orig.json"
  for t in kubectl helm4 helm3; do printf '#!/bin/sh\nexec "%s" %s "$@"\n' "$FAKE" "$t" > "$W/bin/$t"; chmod +x "$W/bin/$t"; done
  # stand-in for cluster-agents.sh (tested on its own in cluster-agents_test.sh): writes down each call – phase, release,
  # window start, baseline, the helm history at that moment (to see WHEN it ran) – and ends with the exit code in
  # $W/api/agents-<release>-<phase>.rc (default 0). Like the real one it writes the results file of the phase.
  cat > "$W/bin/agents" <<'STUB'
#!/usr/bin/env bash
n=${AGENT_RELEASES#*/}; rc=$(cat "$FAKE_CLUSTER_DIR/agents-$n-$1.rc" 2>/dev/null || echo 0)
last=$(jq -r '.[-1] | "\(.revision):\(.status)"' "$FAKE_CLUSTER_DIR/history-default-$n.json" 2>/dev/null)
echo "$1 $AGENT_RELEASES since=${AGENT_SINCE:-} base=${AGENT_BASELINE:+$(basename "$AGENT_BASELINE")} helm=$last junit=$(basename "$JUNIT_FILE")" >> "$FAKE_CLUSTER_DIR/agents.log"
mkdir -p "$(dirname "$AGENT_RESULTS")"; echo '{"phase":"'"$1"'","checks":[]}' > "$AGENT_RESULTS"
case $rc in
  0) echo "PASS      osquery: enrolled and sending data on every node – fake"; echo "== Agent checks ($1): nothing failed (1 PASS)" ;;
  1) echo "FAIL      osquery: enrolled and sending data on every node"; echo "  not shown within 300s that every agent is enrolled"; echo "== Agent checks ($1): 1 check(s) FAILED / BLOCKED – details above" ;;
  *) echo "ERROR: fake internal error" ;;
esac
[ -f "$FAKE_CLUSTER_DIR/agents-hang-$1" ] && sleep 600
exit "$rc"
STUB
  chmod +x "$W/bin/agents"
  export FAKE_CLUSTER_DIR="$W/api" FAKE_CLUSTER="$REPO/ci/scripts/tests/fake-cluster.sh" \
         KUBECTL="$W/bin/kubectl" HELM4="$W/bin/helm4" HELM3="$W/bin/helm3" \
         RESULTS_DIR="$W/res" CALL_TIMEOUT=10 UPGRADE_WAIT_SECONDS=1 UPGRADE_POLL_SECONDS=0 CLUSTER_AGENTS="$W/bin/agents"
  unset UPGRADE_RELEASES CHARTS_DIR UPGRADE_TIMEOUT CLUSTER_CHECK UPGRADE_AGENT_CHECKS
}
on()     { echo "${2:-x}" > "$W/api/$1"; }                 # on <switch file> [content]
up()     { OUT=$("$UP" "$@" 2>&1); RC=$?; }
calls()  { cat "$W/api/calls.log" 2>/dev/null; }
changing() { calls | grep -E '^helm4 (upgrade|rollback)' | grep -v -- '--dry-run=server'; }
J()      { echo "$W/res/junit-cluster-upgrade.xml"; }
case_state() {
  [ -f "$(J)" ] || { echo missing; return; }
  yq -p xml -o json '.' "$(J)" | jq -r --arg n "$1" '
    [.testsuites.testsuite.testcase | if type == "array" then .[] else . end | select(."+@name" | contains($n))] as $c
    | if ($c | length) == 0 then "missing"
      elif ($c | map(has("failure")) | any) then "fail" elif ($c | map(has("skipped")) | any) then "skip" else "pass" end'
}
counts() { yq -p xml -o json '.' "$(J)" | jq -r '.testsuites.testsuite | "\(."+@tests") \(."+@failures") \(."+@skipped")"'; }
want_rc()       { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()     { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text()  { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_case()     { local s; s=$(case_state "$1"); [ "$s" = "$2" ] || ERR+="  - JUnit case '$1': expected $2, got $s"$'\n'; }
# want_junit <text>: in the JUnit report, read as plain text (the XML stores ' " < > & escaped)
junit_text()    { sed -e "s/&apos;/'/g" -e 's/&quot;/"/g' -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g' "$(J)" 2>/dev/null; }
want_junit()    { grep -qF -- "$1" <<<"$(junit_text)" || ERR+="  - JUnit report should contain: $1"$'\n'; }
want_call()     { grep -qE -- "$1" <<<"$(calls)" || ERR+="  - calls should include (regex): $1"$'\n'; }
want_no_call()  { ! grep -qE -- "$1" <<<"$(calls)" || ERR+="  - calls must NOT include (regex): $1"$'\n'; }
want_counts()   { [ "$(counts)" = "$1" ] || ERR+="  - JUnit counts (tests failures skipped): expected '$1', got '$(counts)'"$'\n'; }
hist()          { jq -r '[.[] | "\(.revision):\(.status):\(.chart)"] | join(",")' "$W/api/history-default-$1.json"; }
fail_if()       { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""
  new_world; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Last output:"; tail -25 <<<"$OUT" | sed 's/^/    | /'
  fi
  pkill -f "$W/" 2>/dev/null; rm -rf "$W"
}
K="default/k8sosquery:"; Q="default/kubequery:"

# ================================================================== NORMAL ===

# Situation: the QA cluster today, the agent has not changed any rule, the CRDs match. Expect: both releases upgraded,
# checked, rolled back, back at the baseline; 14 JUnit cases pass (6 k8sosquery, 8 kubequery incl. bug #12 + CRDs).
test_ok() {
  up; want_rc 0; want_text "UPGRADE TEST: PASSED"
  for c in "baseline: healthy before the upgrade" "target chart renders with the release's values" "upgrade to k8sosquery-1.5.0 (helm 4)" \
           "healthy after the upgrade" "rollback to revision 2" "back at the baseline after the rollback"; do want_case "$K $c" pass; done
  for c in "baseline: healthy before the upgrade" "target chart renders" "known bug #12: Helm 4 upgrade without --force-conflicts" \
           "CRDs in crds/ match the cluster" "upgrade to kubequery-1.3.5 (helm 4)" "healthy after the upgrade" "rollback to revision 3" \
           "back at the baseline after the rollback"; do want_case "$Q $c" pass; done
  want_counts "22 0 0"; want_case "$K images allowed" pass; want_case "$Q images allowed" pass
  [ "$(hist k8sosquery)" = "1:superseded:k8sosquery-1.5.0,2:superseded:k8sosquery-1.5.0,3:superseded:k8sosquery-1.5.0,4:deployed:k8sosquery-1.5.0" ] \
    || fail_if "k8sosquery history: expected an upgrade (3) and a rollback (4) on top of 2, got $(hist k8sosquery)"
  jq -e '.[-1].description == "Rollback to 3"' "$W/api/history-default-kubequery.json" >/dev/null || fail_if "kubequery must be rolled back to revision 3"
}
t "[normal] healthy cluster, no rule conflict, CRDs equal -> both releases upgraded, checked, rolled back to their baseline revision; 16 cases pass, exit 0" \
  "LOCK_HOLDER=me ci/scripts/cluster-run.sh check upgrade" test_ok

# Expect: exactly the safe flags – values reused with the new chart's defaults, --wait, no --force-conflicts while no
# rule conflicts; render is a dry-run with Secrets hidden; rollback forced; ComplianceRules only SERVER dry-run applied
# as "helm"; CRDs only diffed. Never reads values, Secrets or manifests.
test_flags() {
  up; want_rc 0
  want_call '^helm4 upgrade k8sosquery charts/k8sosquery -n default --reset-then-reuse-values --dry-run=server --hide-secret$'
  want_call '^helm4 upgrade k8sosquery charts/k8sosquery -n default --reset-then-reuse-values --wait --timeout 300s$'
  want_call '^helm4 rollback k8sosquery 2 -n default --wait --timeout 300s --force-conflicts$'
  want_call '^helm4 rollback kubequery 3 -n default --wait --timeout 300s --force-conflicts$'
  want_call "^kubectl apply --server-side --field-manager=helm --dry-run=server -f .*/rules/1.yaml$"
  [ "$(calls | grep -c '^kubectl apply')" = 2 ] || fail_if "expected one server dry-run per ComplianceRule (2 in the render), got $(calls | grep -c '^kubectl apply')"
  [ "$(calls | grep -c '^kubectl diff --server-side --field-manager=helm --force-conflicts -f charts/kubequery/crds/')" = 2 ] \
    || fail_if "expected one kubectl diff per file in charts/kubequery/crds/ (2)"
  want_no_call '(get|describe) secrets?|get values|get manifest|helm4 get|helm3 (upgrade|rollback|install)|uninstall|delete'
  want_no_call '^helm4 upgrade .*--force-conflicts'
  [ -z "$(calls | grep '^kubectl apply' | grep -v -- '--dry-run=server')" ] || fail_if "a kubectl apply without --dry-run=server would change the cluster"
}
t "[normal][safety] flags: --reset-then-reuse-values + --wait, no --force-conflicts without conflict, render = --dry-run=server --hide-secret, rollback --force-conflicts to the baseline revision, rules only server-dry-run as helm, CRDs only diffed, never values/Secrets/manifests" \
  "ci/scripts/cluster-run.sh check upgrade; read the 'helm4 upgrade/rollback' lines" test_flags

# Expect: one release at a time – kubequery is not touched until k8sosquery is back at its baseline.
test_order() {
  up; want_rc 0
  local seq; seq=$(calls | grep -E '^helm4 (upgrade|rollback)' | sed -E 's/^helm4 (upgrade|rollback) ([a-z0-9]+).*(dry-run).*/\1-dry \2/; s/^helm4 (upgrade|rollback) ([a-z0-9]+).*/\1 \2/' | paste -sd'|')
  [ "$seq" = "upgrade-dry k8sosquery|upgrade k8sosquery|rollback k8sosquery|upgrade-dry kubequery|upgrade kubequery|rollback kubequery" ] \
    || fail_if "order: expected k8sosquery render, upgrade, rollback, THEN kubequery; got $seq"
}
t "[normal] order: k8sosquery render -> upgrade -> rollback, only then kubequery (never two releases away from their baseline)" "-" test_order

# Expect: evidence for every phase (baseline, after upgrade, after rollback) as JSON + log in RESULTS_DIR/cluster/.
test_evidence() {
  up; want_rc 0
  local p r
  for r in k8sosquery kubequery; do for p in before after-upgrade after-rollback; do
    [ -s "$W/res/cluster/upgrade-$r-$p.json" ] || fail_if "evidence missing: upgrade-$r-$p.json"
    [ -s "$W/res/cluster/upgrade-$r-$p.log" ] || fail_if "evidence missing: upgrade-$r-$p.log"
  done; done
  [ "$(jq -r .releases[0].helm4.revision "$W/res/cluster/upgrade-k8sosquery-after-upgrade.json")" = 3 ] || fail_if "after-upgrade evidence must show revision 3"
  [ "$(jq -r .releases[0].helm4.revision "$W/res/cluster/upgrade-k8sosquery-after-rollback.json")" = 4 ] || fail_if "after-rollback evidence must show revision 4"
  [ -f "$W/res/junit-cluster-check.xml" ] && fail_if "the inner checks must not write junit-cluster-check.xml (it belongs to step check)"
  return 0
}
t "[normal] evidence: baseline / after-upgrade / after-rollback JSON + log per release in ci-results/cluster/; inner checks write no JUnit of their own" "ls ci-results/cluster/" test_evidence

# Expect: nothing secret ever reaches the console, the JUnit report or the evidence: helm's normal output is dropped,
# the rendered manifest (has a ConfigMap with an enroll secret) stays in memory, NOTES are not shown.
test_secrets() {
  on conflict-$RULE; up; want_rc 0
  ! grep -rq "SECRET-IN" "$W/res" || fail_if "secret text reached a result file: $(grep -rl SECRET-IN "$W/res")"
  want_no_text "SECRET-IN"
  [ "$(find "$W/res" -name '*.yaml' | wc -l)" = 0 ] || fail_if "no rendered object may be left in the results"
}
t "[normal][safety] Secrets: helm stdout, rendered manifest and NOTES never reach console, JUnit or evidence; no rendered file left" "-" test_secrets

test_single() {
  UPGRADE_RELEASES=default/kubequery up; want_rc 0
  want_no_call '^helm4 (upgrade|rollback) k8sosquery'; want_case "$K" missing; want_case "$Q back at the baseline" pass
}
t "[normal] UPGRADE_RELEASES=default/kubequery -> only kubequery touched" "UPGRADE_RELEASES=default/kubequery ci/scripts/cluster-run.sh check upgrade" test_single

# ============================================================== BUG #12 ===

# Situation: the agent re-applied rule N032 with its own text (the QA cluster today). Expect: known-bug SKIP naming the
# rule, the fields and the owner; the upgrade then uses --force-conflicts and passes; exit 0 (a known bug is not red).
test_bug12() {
  on conflict-$RULE; up; want_rc 0
  want_case "$Q known bug #12" skip
  want_junit "KNOWN BUG #12: 1 of 2 ComplianceRule(s) conflict"
  want_junit "$RULE (.reason .spec.rego owned by kubectl-client-side-apply)"
  want_call '^helm4 upgrade kubequery charts/kubequery -n default --reset-then-reuse-values --wait --timeout 300s --force-conflicts$'
  want_no_call '^helm4 upgrade k8sosquery .*--force-conflicts'
  want_case "$Q upgrade to kubequery-1.3.5" pass; want_case "$Q back at the baseline" pass
}
t "[bug12] agent re-applied N032 (QA cluster today) -> known-bug SKIP naming rule, fields, owner; kubequery upgrade WITH --force-conflicts (k8sosquery without); exit 0" \
  "kubectl get compliancerule $RULE --show-managed-fields -o yaml" test_bug12

# Situation: render without ComplianceRules (k8sosquery). Expect: no bug #12 case for it at all.
# The NOTES text of the fake contains "kind: ComplianceRule" – it must not count as an object.
test_bug12_none() {
  up; want_rc 0; want_case "$K known bug #12" missing; want_text "2 ComplianceRules: no field conflict"
}
t "[bug12][edge] chart without ComplianceRules -> no bug #12 case; text after NOTES: is not read as objects" "-" test_bug12_none

# Situation: a server dry-run fails for another reason than a field conflict. Expect: red #12 case with the error,
# upgrade still runs (without --force-conflicts), rollback, exit 1.
test_bug12_error() {
  on apply-error-$RULE 'Error from server (Invalid): ComplianceRule is invalid: spec.rego: Required value'
  up; want_rc 1; want_case "$Q known bug #12" fail; want_junit "spec.rego: Required value"
  want_no_call '^helm4 upgrade kubequery .*--force-conflicts'; want_case "$Q back at the baseline" pass
}
t "[bug12][fail] server dry-run error that is not a conflict -> #12 case FAILS with the error, upgrade without force, rolled back, exit 1" "-" test_bug12_error

# Situation: no conflict seen in the dry-run, but the real upgrade conflicts (agent re-applied in between).
# Expect: upgrade red with the conflict text, rollback (forced) brings it back, exit 1.
test_bug12_race() {
  on needs-force-kubequery; up; want_rc 1
  want_case "$Q known bug #12" pass; want_case "$Q upgrade to" fail; want_junit 'conflicts with "kubectl-client-side-apply"'
  want_case "$Q rollback to revision 3" pass; want_case "$Q back at the baseline" pass
}
t "[bug12][edge] no conflict in the dry-run but the real upgrade conflicts -> upgrade FAILS with the conflict, forced rollback brings it back, exit 1" "-" test_bug12_race

# ================================================================= CRDS ===

test_crd_diff() {
  on crd-diff-compliance_rule_crd.yaml; up; want_rc 0
  want_case "$Q CRDs in crds/ match the cluster" skip
  want_junit "WARNING: a CRD in charts/kubequery/crds/ differs from the cluster – helm upgrade does NOT apply it"
  want_text "--- compliance_rule_crd.yaml:"; want_text "standards like NSA (changed)"
}
t "[crds] a crds/ file differs from the cluster -> WARNING (skipped case, not red) + the diff shown; exit 0" \
  "kubectl diff --server-side --field-manager=helm --force-conflicts -f charts/kubequery/crds/" test_crd_diff

test_crd_error() {
  on crd-error; up; want_rc 1; want_case "$Q CRDs in crds/" fail; want_junit "could not compare crds/ with the cluster"
  want_case "$Q back at the baseline" pass
}
t "[crds][fail] kubectl diff errors -> CRD case FAILS, the release is still upgraded and rolled back, exit 1" "-" test_crd_error

test_crd_none() { up; want_rc 0; want_case "$K CRDs" missing; }
t "[crds][edge] chart without crds/ (k8sosquery) -> no CRD case" "-" test_crd_none

# ============================================================ BASELINE ===

# Situation: a kubequery pod is not ready BEFORE the test. Expect: kubequery not touched at all (an old problem would
# be blamed on the chart); k8sosquery still tested; exit 1.
test_unhealthy_before() {
  jq '(.items[] | select(.metadata.namespace == "kubequery") | .status.containerStatuses[0].ready) = false' "$W/api/pods.json" > "$W/p" && mv "$W/p" "$W/api/pods.json"
  up; want_rc 1
  want_case "$Q baseline: healthy before the upgrade" fail; want_junit "is not healthy BEFORE the upgrade – not touched"
  want_no_call '^helm4 (upgrade|rollback) kubequery'; want_case "$K back at the baseline" pass
}
t "[baseline] kubequery pod not ready before -> kubequery NOT touched (no upgrade/rollback), k8sosquery still tested, exit 1" \
  "CHECK_RELEASES=default/kubequery ci/scripts/cluster-check.sh" test_unhealthy_before

test_api_down() {
  on down; up; want_rc 3
  want_case "$K baseline" fail; want_junit "cannot talk to the cluster API – nothing was changed"
  want_case "$Q not tested" skip; [ -z "$(changing)" ] || fail_if "nothing may be changed when the API is down"
}
t "[baseline] API unreachable -> first release FAILS (nothing changed), the rest not tested, exit 3" "kubectl version" test_api_down

test_missing_chart() {
  mkdir -p "$W/charts"; CHARTS_DIR="$W/charts" up; want_rc 2
  want_junit "no chart $W/charts/k8sosquery/Chart.yaml in this workspace"; want_junit "no chart $W/charts/kubequery/Chart.yaml"
  [ -z "$(calls)" ] || fail_if "without a chart nothing may be called, not even the cluster check: $(calls | head -2)"
}
t "[baseline][preflight] chart folder missing in the workspace -> FAIL for each release, nothing called at all, exit 2" "ls charts/" test_missing_chart

test_wrong_chart() {
  mkdir -p "$W/charts"; cp -r "$REPO/charts/k8sosquery" "$W/charts/"; cp -r "$REPO/charts/k8sosquery" "$W/charts/kubequery"
  CHARTS_DIR="$W/charts" up; want_rc 1
  want_junit "release default/kubequery runs chart 'kubequery-1.3.5', but $W/charts/kubequery is chart 'k8sosquery-1.5.0' – not touched"
  want_no_call '^helm4 (upgrade|rollback) kubequery'
}
t "[baseline] chart folder holds another chart than the release runs -> that release NOT touched, exit 1" "yq .name charts/kubequery/Chart.yaml" test_wrong_chart

# ============================================================== RENDER ===

test_render_fails() {
  on fail-render-k8sosquery 'Error: UPGRADE FAILED: template: k8sosquery/templates/configmap.yaml:37:10: nil pointer; key QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVphYmNkZWZnaGlqa2xtbm9wcXJzdHV2d3h5eg=='
  up; want_rc 1
  want_case "$K target chart renders" fail; want_junit "does not render for this release (exit 1) – NOT upgraded"
  want_junit "nil pointer"; want_junit "<redacted>"; want_no_text "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVphYmNk"
  want_no_call '^helm4 upgrade k8sosquery .*--wait|^helm4 rollback k8sosquery'; want_case "$Q back at the baseline" pass
  want_case "$K images allowed" missing   # nothing after a failed render runs for that release (not even the image check)
}
t "[render] target chart does not render -> FAIL with the error (key-like text <redacted>), k8sosquery NOT upgraded or rolled back, kubequery still tested, exit 1" \
  "helm4 upgrade k8sosquery charts/k8sosquery -n default --reset-then-reuse-values --dry-run=server --hide-secret > /dev/null" test_render_fails

# =============================================================== IMAGES (C1b) ===
# rimg <release> <image>: the render of <release> also has a Deployment with this image (doc appended to the fake's render)
rimg() { printf -- '---\napiVersion: apps/v1\nkind: Deployment\nmetadata: {name: c1b, namespace: x}\nspec: {template: {spec: {containers: [{name: c, image: "%s"}]}}}\n' "$2" >> "$W/api/render-$1.yaml"; }
RUNNING_OSQ=docker.io/bparekhuptycs/kspm:5.23.1.26-k8sosquery-Uptycs-Protect   # what the QA cluster runs (fixture 2026-12-11)
REFUSED_FILE() { echo "$W/res/upgrade-refused.txt"; }

# Situation: the render keeps the image the QA release already runs (not under docker.io/uptycs/). Expect: allowed as
# "already running" – the QA cluster's own registry must not block every upgrade.
test_img_running() {
  rimg k8sosquery "$RUNNING_OSQ"; up; want_rc 0; want_text "UPGRADE TEST: PASSED"; want_case "$K images allowed" pass
  want_text "running  $RUNNING_OSQ  (already runs in this release)"; [ ! -f "$(REFUSED_FILE)" ] || fail_if "nothing may be refused"
}
t "[images] render keeps the image the release already runs (QA registry) -> allowed as 'running', upgraded, exit 0" \
  "helm4 upgrade k8sosquery charts/k8sosquery -n default --reset-then-reuse-values --dry-run=server --hide-secret > r.txt; ci/scripts/image-gate.sh check r.txt --helm-output" test_img_running
test_img_uptycs() { rimg kubequery uptycs/new-sidecar:1; up; want_rc 0; want_case "$Q images allowed" pass; want_text "allowed  docker.io/uptycs/new-sidecar:1"; }
t "[images] render adds an image under docker.io/uptycs/ -> allowed by the allow-list, upgraded" "-" test_img_uptycs

# Situation: the chart under test adds an image that is neither allowed nor running. Expect: k8sosquery NOT upgraded and
# not rolled back (never touched), the case skipped with the image named, the reason in ci-results/upgrade-refused.txt
# (report: INCOMPLETE), kubequery still upgraded and rolled back, exit 0 (nothing failed, nothing to repair).
test_img_refused() {
  rimg k8sosquery evil.io/x/miner:1; up; want_rc 0
  want_case "$K images allowed" skip; want_junit "REFUSED – default/k8sosquery was NOT upgraded: image(s) not allowed: evil.io/x/miner:1"
  want_no_call '^helm4 upgrade k8sosquery .*--wait|^helm4 rollback k8sosquery'; want_case "$K upgrade to" missing
  want_call '^helm4 upgrade kubequery .*--wait'; want_case "$Q back at the baseline" pass
  want_text "UPGRADE TEST: INCOMPLETE – NOT upgraded (image not allowed): default/k8sosquery"; want_no_text "UPGRADE TEST: PASSED"
  [ "$(cat "$(REFUSED_FILE)" 2>/dev/null)" = "image check REFUSED the QA upgrade of default/k8sosquery (not upgraded): evil.io/x/miner:1 (not in ci/cluster/image-allowlist.yaml)" ] \
    || fail_if "upgrade-refused.txt must name the release and the image, got: $(cat "$(REFUSED_FILE)" 2>/dev/null)"
  [ "$(hist k8sosquery)" = "1:superseded:k8sosquery-1.5.0,2:deployed:k8sosquery-1.5.0" ] || fail_if "k8sosquery history must be untouched, got $(hist k8sosquery)"
}
t "[images][neg] render adds a not-allowed image -> that release NOT upgraded (skip, named), upgrade-refused.txt, other release still tested, INCOMPLETE line, exit 0" \
  "helm4 upgrade k8sosquery charts/k8sosquery -n default --reset-then-reuse-values --dry-run=server --hide-secret > r.txt; ci/scripts/image-gate.sh check r.txt --helm-output" test_img_refused
test_img_newtag() { rimg k8sosquery "${RUNNING_OSQ%:*}:9.9.9"; up; want_case "$K images allowed" skip; want_junit "docker.io/bparekhuptycs/kspm:9.9.9"; want_no_call '^helm4 upgrade k8sosquery .*--wait'; }
t "[images][neg] a NEW tag of the running image (not on the allow-list) -> refused, not upgraded" "-" test_img_newtag
test_img_hook() { printf -- '---\napiVersion: batch/v1\nkind: Job\nmetadata: {name: pre, annotations: {helm.sh/hook: pre-upgrade}}\nspec: {template: {spec: {containers: [{name: h, image: "evil.io/x/hook:1"}]}}}\n' > "$W/api/hooks-kubequery.yaml"
  up; want_case "$Q images allowed" skip; want_junit "evil.io/x/hook:1"; want_no_call '^helm4 upgrade kubequery .*--wait'; }
t "[images][neg] a not-allowed image in a hook Job (HOOKS: section of the dry-run) -> refused" "-" test_img_hook
test_img_both() { rimg k8sosquery nginx; rimg kubequery nginx; up; want_rc 0
  [ -z "$(changing)" ] || fail_if "nothing may be upgraded or rolled back: $(changing)"
  [ "$(grep -c . "$(REFUSED_FILE)" 2>/dev/null)" = 2 ] || fail_if "upgrade-refused.txt must have one line per release"
  want_text "NOT upgraded (image not allowed): default/k8sosquery default/kubequery"; want_counts "8 0 2"; }
t "[images][neg] both releases refused -> nothing changed on the cluster, one line each in upgrade-refused.txt" "-" test_img_both
test_img_error() { printf 'allowed: [docker.io/uptycs]\n' > "$W/bad-allow.yaml"; export IMAGE_ALLOWLIST=$W/bad-allow.yaml; up; unset IMAGE_ALLOWLIST
  want_rc 1; want_case "$K images allowed" fail; want_junit "the image check could not run (exit 2) – default/k8sosquery NOT upgraded"
  [ -z "$(changing)" ] || fail_if "nothing may be upgraded when the check cannot run: $(changing)"; [ ! -f "$(REFUSED_FILE)" ] || fail_if "an error is not a refusal"; }
t "[images][error] the image check cannot run (broken allow-list) -> FAIL, nothing upgraded, exit 1 (fail closed)" \
  "IMAGE_ALLOWLIST=<file> ci/scripts/image-gate.sh check r.txt --helm-output" test_img_error
test_img_secret() { rimg k8sosquery nginx; up
  ! grep -rq "SECRET-IN" "$W/res" || fail_if "secret text reached a result file"; want_no_text "SECRET-IN"
  want_no_call 'get manifest|helm4 get'; }
t "[images][safety] image check reads no manifest/Secret from the cluster, shows no render text" "-" test_img_secret

# ============================================================= UPGRADE ===

test_upgrade_fails() {
  on fail-upgrade-kubequery 'Error: UPGRADE FAILED: resource Deployment/kubequery/kubequery not ready. status: InProgress'
  up; want_rc 1
  want_case "$Q upgrade to kubequery-1.3.5" fail; want_junit "helm4 upgrade failed (exit 1) – rolling back"; want_junit "not ready. status: InProgress"
  want_case "$Q healthy after the upgrade" skip; want_case "$Q rollback to revision 3" pass; want_case "$Q back at the baseline" pass
  want_text "every touched release is back at its baseline"
}
t "[upgrade] helm4 upgrade fails -> FAIL with the error, 'after' skipped, rollback to 3 STILL runs, back at baseline, exit 1" "-" test_upgrade_fails

test_unhealthy_after() {
  on upgrade-unhealthy-k8sosquery; up; want_rc 1
  want_case "$K healthy after the upgrade" fail; want_junit "not healthy within 1 s after the upgrade"; want_junit "CrashLoopBackOff"
  want_case "$K rollback to revision 2" pass; want_case "$K back at the baseline" pass; want_case "$Q back at the baseline" pass
}
t "[upgrade] pods crash after the upgrade -> 'healthy after' FAILS (why: CrashLoopBackOff), rollback brings them back, next release still tested, exit 1" "-" test_unhealthy_after

test_slow_rollout() {
  on upgrade-unhealthy-k8sosquery; on heal-after 2; UPGRADE_WAIT_SECONDS=30 up; want_rc 0
  want_case "$K healthy after the upgrade" pass
  [ "$(grep -c 'not running\|not ready' "$W/res/cluster/upgrade-k8sosquery-after-upgrade.log")" = 0 ] || fail_if "the last after-upgrade check must be the passing one"
}
t "[upgrade][edge] rollout still in progress at first -> the check is repeated until the pods are ready, then PASS" "-" test_slow_rollout

test_image_changed() {
  on upgrade-image-k8sosquery; up; want_rc 1
  want_case "$K healthy after the upgrade" fail; want_junit "containers that ran before are gone or run another image now"
  want_junit "before: DaemonSet/uptycs-osquery uptycs-osquery docker.io/bparekhuptycs/kspm:5.23.1.26-k8sosquery-Uptycs-Protect"
  want_junit "now:    DaemonSet/uptycs-osquery uptycs-osquery docker.io/other/image:9.9"
  want_case "$K back at the baseline" pass
}
t "[upgrade] the chart changed the image (values say otherwise) -> 'healthy after' FAILS with before/now image lines, rolled back, exit 1" "-" test_image_changed

test_upgrade_noop() {
  on upgrade-noop-kubequery; up; want_rc 1
  want_case "$Q healthy after the upgrade" fail
  want_junit "latest revision 3 is 'deployed' with chart 'kubequery-1.3.5' – expected a revision above 3, deployed, chart kubequery-1.3.5"
  want_case "$Q back at the baseline" pass
}
t "[upgrade] helm says the upgrade worked but no new revision exists -> 'healthy after' FAILS (revision not above the baseline), exit 1" "helm4 history kubequery -n default" test_upgrade_noop

test_sidecar() {
  on upgrade-sidecar-k8sosquery; up; want_rc 0
  want_case "$K healthy after the upgrade" pass; want_text "new containers after the upgrade: DaemonSet/uptycs-osquery sidecar docker.io/uptycs/sidecar:1"
}
t "[upgrade][edge] the branch adds a container -> PASS (old containers unchanged), the new container is named" "-" test_sidecar

# ============================================================ ROLLBACK ===

test_rollback_fails() {
  on fail-rollback-k8sosquery 'Error: conflict occurred while applying object'
  up; want_rc 4
  want_case "$K rollback to revision 2" fail; want_junit "helm4 rollback FAILED (exit 1) – release default/k8sosquery is NOT back at its baseline"
  want_junit "Repair:  helm4 rollback k8sosquery 2 -n default --wait --force-conflicts"
  want_case "$K back at the baseline" skip; want_case "$Q not tested" skip
  want_no_call '^helm4 (upgrade|rollback) kubequery'; want_text "a release is NOT back at its baseline: a human must check"
}
t "[rollback] rollback fails -> FAIL with the repair command (baseline revision 2), kubequery NOT touched, exit 4 (runner marks the lock BROKEN)" \
  "helm4 history k8sosquery -n default" test_rollback_fails

test_not_back_unhealthy() {
  on rollback-unhealthy-k8sosquery; up; want_rc 4
  want_case "$K back at the baseline after the rollback" fail; want_junit "not healthy within 1 s after the rollback"
  want_case "$Q not tested" skip; want_no_call '^helm4 (upgrade|rollback) kubequery'
}
t "[rollback] pods not healthy after the rollback -> 'back' FAILS, kubequery NOT touched, exit 4" "-" test_not_back_unhealthy

test_not_back_digest() {
  on rollback-digest-k8sosquery; up; want_rc 4
  want_case "$K back at the baseline" fail; want_junit "containers / images / digests differ from the baseline"
  want_junit "before: DaemonSet/uptycs-osquery uptycs-osquery docker.io/bparekhuptycs/kspm:5.23.1.26-k8sosquery-Uptycs-Protect docker.io/bparekhuptycs/kspm@sha256:a004a8"
  want_junit "now:    DaemonSet/uptycs-osquery uptycs-osquery docker.io/bparekhuptycs/kspm:5.23.1.26-k8sosquery-Uptycs-Protect docker.io/bparekhuptycs/kspm@sha256:1111"
}
t "[rollback] same image tag but another digest after the rollback -> 'back' FAILS with before/now digests, exit 4" "-" test_not_back_digest

test_not_back_chart() {
  on rollback-chart-kubequery kubequery-1.3.6; up; want_rc 4
  want_case "$Q back at the baseline" fail; want_junit "with chart 'kubequery-1.3.6' – expected a revision above 3, deployed, chart kubequery-1.3.5"
}
t "[rollback] latest revision after the rollback shows another chart -> 'back' FAILS, exit 4" "-" test_not_back_chart

# ============================================================== AGENTS ===
# The read-only agent checks (cluster-agents.sh, here a stand-in that writes down each call) run per release at 3 points:
# before (after the baseline), after-upgrade (before the rollback), after-rollback (after "back at the baseline").
alog() { cat "$W/api/agents.log" 2>/dev/null; }
ag_case() { want_case "$1: agents $2: enrolled at Uptycs" "$3"; }

# Situation: normal run. Expect: 6 agent calls in this order, each at the right moment (helm history then):
# before = baseline revision, after-upgrade = the upgrade's revision (rollback not yet done), after-rollback = the
# rollback's revision; the later two get the window start (upgrade / rollback start) and the "before" results as baseline.
test_agents_order() {
  up; want_rc 0
  local got; got=$(alog | sed -E 's/since=[0-9T:-]+Z/since=SET/' | awk '{print $1, $2, $3, $4, $5}')
  local want="before default/k8sosquery since= base= helm=2:deployed
after-upgrade default/k8sosquery since=SET base=agents-k8sosquery-before.json helm=3:deployed
after-rollback default/k8sosquery since=SET base=agents-k8sosquery-before.json helm=4:deployed
before default/kubequery since= base= helm=3:deployed
after-upgrade default/kubequery since=SET base=agents-kubequery-before.json helm=4:deployed
after-rollback default/kubequery since=SET base=agents-kubequery-before.json helm=5:deployed"
  [ "$got" = "$want" ] || fail_if "agent calls (phase release since base helm-revision-then):"$'\n'"$(diff <(echo "$want") <(echo "$got") | sed 's/^/      /')"
  grep -q 'junit=junit-cluster-agents-kubequery-after-rollback.xml' <<<"$(alog)" || fail_if "each phase must write its own JUnit file junit-cluster-agents-<release>-<phase>.xml"
  for r in "$K" "$Q"; do for ph in before after-upgrade after-rollback; do ag_case "${r%:}" $ph pass; done; done
}
t "[agents] normal run -> per release: before (baseline rev), after-upgrade (upgraded rev, before rollback), after-rollback (rolled-back rev); window start + 'before' baseline passed on" \
  "ci/scripts/cluster-run.sh check upgrade; ls ci-results/junit-cluster-agents-*" test_agents_order

# Situation: an agent check fails AFTER THE UPGRADE (e.g. the new chart breaks enrollment). Expect: FAIL, but the
# rollback STILL runs and the release is back at its baseline; kubequery still tested; exit 1 (not 4: nothing to
# repair, the lock is not marked BROKEN).
test_agents_fail_after_upgrade() {
  on agents-k8sosquery-after-upgrade.rc 1; up; want_rc 1
  ag_case default/k8sosquery after-upgrade fail; want_junit "1 check(s) FAILED / BLOCKED"; want_junit "not shown within 300s"
  want_call '^helm4 rollback k8sosquery 2 '; want_case "$K back at the baseline after the rollback" pass
  ag_case default/k8sosquery after-rollback pass; want_call '^helm4 upgrade kubequery .*--wait'; want_case "$Q back at the baseline" pass
  want_text "UPGRADE TEST: FAILED – see the FAIL lines above; every touched release is back at its baseline"
}
t "[agents] agent check fails after the upgrade -> FAIL, rollback still runs, back at baseline, kubequery still tested, exit 1 (lock not BROKEN)" \
  "AGENT_RELEASES=default/k8sosquery ci/scripts/cluster-agents.sh after-upgrade" test_agents_fail_after_upgrade

# Situation: an agent check fails BEFORE the upgrade (the cluster is healthy, but e.g. an agent does not send data).
# Expect: reported (red), but the upgrade still runs – the "before" results become the baseline, so the same problem
# is KNOWN afterwards instead of blamed on the chart.
test_agents_fail_before() {
  on agents-k8sosquery-before.rc 1; up; want_rc 1
  ag_case default/k8sosquery before fail; want_call '^helm4 upgrade k8sosquery .*--wait'; want_call '^helm4 rollback k8sosquery 2 '
  grep -q '^after-upgrade default/k8sosquery since=[0-9T:-]*Z base=agents-k8sosquery-before.json' <<<"$(alog)" \
    || fail_if "after-upgrade must get the 'before' results as baseline"
}
t "[agents] agent check fails before the upgrade -> reported red, upgrade still runs, 'before' is the baseline of the later checks" \
  "AGENT_RELEASES=default/k8sosquery ci/scripts/cluster-agents.sh before" test_agents_fail_before

# Situation: the agent check cannot run (internal error 2, API down 3). Expect: FAIL "could not run – nothing proven"
# (never a pass), the rollback still runs, exit 1.
test_agents_cannot_run() {
  on agents-k8sosquery-after-upgrade.rc 3; on agents-kubequery-before.rc 2; up; want_rc 1
  ag_case default/k8sosquery after-upgrade fail; want_junit "the agent checks could not run (exit 3) – nothing about the agents is proven"
  ag_case default/kubequery before fail; want_call '^helm4 rollback k8sosquery 2 '; want_call '^helm4 rollback kubequery 3 '
}
t "[agents] agent check cannot run (exit 2 / 3) -> FAIL 'nothing proven' (never a pass), rollback still runs, exit 1" "-" test_agents_cannot_run

# Situation: the helm upgrade fails. Expect: no after-upgrade agent check (skipped: nothing new to check), rollback,
# then after-rollback runs.
test_agents_upgrade_fails() {
  on fail-upgrade-k8sosquery 'Error: timed out'; up; want_rc 1
  ag_case default/k8sosquery after-upgrade skip; ag_case default/k8sosquery after-rollback pass
  ! grep -q '^after-upgrade default/k8sosquery' <<<"$(alog)" || fail_if "no after-upgrade agent check when the upgrade failed"
}
t "[agents] helm upgrade fails -> after-upgrade agent check skipped, rollback, after-rollback checked" "-" test_agents_upgrade_fails

# Situation: the rollback fails / the release is not back. Expect: after-rollback agent check skipped (a human must
# look at the release first), exit 4 as before.
test_agents_not_back() {
  on fail-rollback-k8sosquery 'Error: x'; up; want_rc 4; ag_case default/k8sosquery after-rollback skip
  new_world; on rollback-unhealthy-k8sosquery; up; want_rc 4; ag_case default/k8sosquery after-rollback skip
  ! grep -q '^after-rollback' <<<"$(alog)" || fail_if "no after-rollback agent check when the release is not back"
}
t "[agents] rollback fails / not back at baseline -> after-rollback agent check skipped, exit 4 unchanged" "-" test_agents_not_back

# Situation: UPGRADE_AGENT_CHECKS=0 / a bad value. Expect: no agent call, the 6 cases skipped with the reason / exit 2.
test_agents_off() {
  UPGRADE_AGENT_CHECKS=0 up; want_rc 0; [ -z "$(alog)" ] || fail_if "UPGRADE_AGENT_CHECKS=0 must not call the agent checks"
  ag_case default/k8sosquery before skip; want_junit "switched off (UPGRADE_AGENT_CHECKS=0)"; want_counts "22 0 6"
  new_world; UPGRADE_AGENT_CHECKS=yes up; want_rc 2; want_text "UPGRADE_AGENT_CHECKS must be 0 or 1"
}
t "[agents] UPGRADE_AGENT_CHECKS=0 -> no agent call, 6 cases skipped with the reason; bad value -> exit 2" "UPGRADE_AGENT_CHECKS=0 ..." test_agents_off

# Situation: Abort (TERM) while an agent check waits after the upgrade. Expect: stops at once, the JUnit names the
# phase, exit 1 (the runner then marks the lock BROKEN: the release is still upgraded, not rolled back).
test_agents_abort() {
  on agents-hang-after-upgrade
  "$UP" > "$W/out" 2>&1 & local pid=$!
  for _ in $(seq 100); do grep -q '^after-upgrade default/k8sosquery' "$W/api/agents.log" 2>/dev/null && break; sleep 0.1; done
  local t0=$SECONDS; kill -TERM $pid
  for _ in $(seq 50); do kill -0 $pid 2>/dev/null || break; sleep 0.1; done
  kill -0 $pid 2>/dev/null && { kill -9 $pid; fail_if "did not stop within 5 s of TERM"; }
  wait $pid; RC=$?; OUT=$(cat "$W/out")
  want_rc 1; [ $((SECONDS - t0)) -le 3 ] || fail_if "abort took $((SECONDS - t0)) s"
  want_junit "run aborted during: default/k8sosquery agent checks after-upgrade"; want_call "^helm4 upgrade k8sosquery .*--wait"
}
t "[agents][abort] TERM while an agent check waits -> stops within 3 s, JUnit names the phase, exit 1 (runner marks BROKEN)" \
  "press Abort during 'step upgrade'" test_agents_abort

# =============================================================== ABORT ===

test_abort() {
  on upgrade-hang
  "$UP" > "$W/out" 2>&1 & local pid=$!
  for _ in $(seq 100); do grep -q '^helm4 upgrade k8sosquery .*--wait' "$W/api/calls.log" 2>/dev/null && break; sleep 0.1; done
  local t0=$SECONDS; kill -TERM $pid
  for _ in $(seq 50); do kill -0 $pid 2>/dev/null || break; sleep 0.1; done
  kill -0 $pid 2>/dev/null && { kill -9 $pid; fail_if "did not stop within 5 s of TERM"; }
  wait $pid; RC=$?; OUT=$(cat "$W/out")
  want_rc 1; [ $((SECONDS - t0)) -le 3 ] || fail_if "abort took $((SECONDS - t0)) s – helm --wait can take 5 min, TERM must be handled at once"
  want_case "run finished" fail; want_junit "run aborted during: default/k8sosquery upgrade"
  want_junit "helm4 rollback <release> <baseline revision>"
  # busybox "timeout" keeps a watcher process that only sleeps until its time is up (gone with the container);
  # what must be gone is helm itself (the fake's helm became "sleep 60")
  sleep 0.3; local left; left=$(pgrep -fa "$W/|^sleep 60$" | grep -v ' timeout [0-9]' || true)
  [ -z "$left" ] || fail_if "processes left running: $left"
}
t "[abort] TERM during helm upgrade -> stops within 3 s, helm child killed, JUnit says where it stopped + repair command, exit 1 (runner marks BROKEN)" \
  "press Abort during 'step upgrade'" test_abort

# =============================================================== USAGE ===

test_usage() {
  up extra; want_rc 2; want_text "Run it through cluster-run.sh"
  UPGRADE_TIMEOUT=0 up; want_rc 2; want_text "TIMEOUT must be a whole number > 0"
  UPGRADE_WAIT_SECONDS=abc up; want_rc 2
  UPGRADE_POLL_SECONDS=-1 up; want_rc 2
  UPGRADE_RELEASES=" " up; want_rc 2; want_text "UPGRADE_RELEASES is empty"
  UPGRADE_RELEASES="kubequery" up; want_rc 2; want_text "is not <namespace>/<release>"
  UPGRADE_RELEASES="default/Kubequery" up; want_rc 2
  [ -z "$(calls)" ] || fail_if "a usage error must not call anything: $(calls | head -3)"
}
t "[usage] argument, bad numbers, empty or malformed UPGRADE_RELEASES -> exit 2, nothing called" "ci/scripts/cluster-upgrade.sh extra" test_usage

# =============================================================================
echo
echo "Cluster-upgrade tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
