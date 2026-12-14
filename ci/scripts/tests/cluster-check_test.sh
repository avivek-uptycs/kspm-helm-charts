#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/cluster-check.sh (E1 – read-only smoke check of the QA cluster before any cluster test)
#
# No cluster needed: ci/scripts/tests/fake-cluster.sh plays kubectl / helm4 / helm (3) against a copy of
# ci/scripts/tests/fixtures/qa-cluster (the real QA cluster as surveyed 2026-12-11). Each test changes that copy to
# build one situation, runs the check, and looks at exit code, output, JUnit report and baseline file.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/cluster-check_test.sh
# Run one test:  add a part of its name, e.g.  ... cluster-check_test.sh "[pods]"
# Against the REAL cluster (read-only) the check itself is the test:  LOCK_HOLDER=me ci/scripts/cluster-run.sh check
#
# Each test: Situation = what is on the cluster, Expect = what the check must say + why, Repro = how to see it by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/cluster-check.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
CHECK=${CHECK_SCRIPT:-"$REPO/ci/scripts/cluster-check.sh"}   # CHECK_SCRIPT: a deliberately broken copy (cluster-check_breaks.sh)
FAKE="$REPO/ci/scripts/tests/fake-cluster.sh"
FIXTURE="$REPO/ci/scripts/tests/fixtures/qa-cluster"
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT

# ---------------------------------------------------------------- helpers ---
new_world() {
  W="$TMPROOT/w-$RANDOM$RANDOM"; mkdir -p "$W/bin" "$W/res"; cp -r "$FIXTURE" "$W/api"
  for t in kubectl helm4 helm3; do printf '#!/bin/sh\nexec "%s" %s "$@"\n' "$FAKE" "$t" > "$W/bin/$t"; chmod +x "$W/bin/$t"; done
  export FAKE_CLUSTER_DIR="$W/api" KUBECTL="$W/bin/kubectl" HELM4="$W/bin/helm4" HELM3="$W/bin/helm3" \
         RESULTS_DIR="$W/res" CALL_TIMEOUT=10
  unset CHECK_RELEASES JUNIT_FILE BASELINE_FILE
}
# edit <file in the fake cluster> <jq filter> [jq args...]: change the cluster
edit() { local f="$W/api/$1" e=$2; shift 2; jq "$@" "$e" "$f" > "$f.new" && mv "$f.new" "$f" || fail_if "test bug: jq edit of $f failed"; }
check() { OUT=$("$CHECK" "$@" 2>&1); RC=$?; }
JUNIT() { echo "$W/res/junit-cluster-check.xml"; }
BASE()  { echo "$W/res/cluster/baseline.json"; }
base()  { jq -r "$1" "$(BASE)" 2>/dev/null; }
# case_state <test name part>: pass|fail|skip|missing in the JUnit report (yq reads the XML)
case_state() {
  [ -f "$(JUNIT)" ] || { echo missing; return; }
  yq -p xml -o json '.' "$(JUNIT)" | jq -r --arg n "$1" '
    [.testsuites.testsuite.testcase | if type == "array" then .[] else . end | select(."+@name" | contains($n))] as $c
    | if ($c | length) == 0 then "missing"
      elif ($c | map(has("failure")) | any) then "fail" elif ($c | map(has("skipped")) | any) then "skip" else "pass" end'
}
counts() { yq -p xml -o json '.' "$(JUNIT)" | jq -r '.testsuites.testsuite | "\(."+@tests") \(."+@failures") \(."+@skipped")"'; }

want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_case()    { local s; s=$(case_state "$1"); [ "$s" = "$2" ] || ERR+="  - JUnit case '$1': expected $2, got $s"$'\n'; }
want_base()    { local v; v=$(base "$1"); [ "$v" = "$2" ] || ERR+="  - baseline $1: expected '$2', got '$v'"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""
  new_world; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Last output of the check:"; tail -25 <<<"$OUT" | sed 's/^/    | /'
  fi
  rm -rf "$W"
}

ALL11=("api: the cluster API answers" "nodes: every node is Ready" "rights: this account may do everything"
  "default/k8sosquery: release deployed (helm 4)" "default/k8sosquery: helm 3 sees the same release"
  "default/k8sosquery: workloads fully rolled out" "default/k8sosquery: pods running and ready"
  "default/kubequery: release deployed (helm 4)" "default/kubequery: helm 3 sees the same release"
  "default/kubequery: workloads fully rolled out" "default/kubequery: pods running and ready")

# ================================================================== HEALTHY ===

# Situation: the QA cluster exactly as it is today. Expect: every check passes, exit 0.
test_healthy() {
  check; want_rc 0; want_text "all passed"
  local c; for c in "${ALL11[@]}"; do want_case "$c" pass; done
  [ "$(counts)" = "11 0 0" ] || fail_if "JUnit counts (tests failures skipped): expected '11 0 0', got '$(counts)'"
}
t "[healthy] QA cluster as it is today -> all 11 checks pass, exit 0, JUnit 11/0/0" "ci/scripts/cluster-run.sh check" test_healthy

# Situation: healthy cluster. Expect: the baseline holds what later steps compare against – revision, history (with the
# failed kubequery upgrade and its reason), images + digests, Protect state, nodes; numbers as numbers.
test_baseline() {
  check; want_rc 0
  want_base .server_version v1.30.5
  want_base '[.nodes[] | "\(.name):\(.arch):\(.ready)"] | join(",")' "kube-masternode-qa:amd64:True,kube-workernode-qa:amd64:True"
  want_base '[.releases[] | "\(.namespace)/\(.name)"] | join(",")' "default/k8sosquery,default/kubequery"
  want_base '.releases[1].helm4.revision' 3
  want_base '.releases[1].helm4.revision | type' number
  want_base '.releases[1].helm3.revision | type' number
  want_base '.releases[1].helm4.chart' kubequery-1.3.5
  want_base '[.releases[1].history[] | "\(.revision):\(.status)"] | join(",")' "1:superseded,2:failed,3:deployed"
  want_base '.releases[1].history[1].description | contains("conflicts with \"kubectl-client-side-apply\"")' true
  want_base '.releases[0].workloads[0] | "\(.kind) \(.namespace)/\(.name) \(.ready)"' "DaemonSet uptycs/uptycs-osquery 2/2"
  want_base '[.releases[0].pods[].name] | join(",")' "uptycs-osquery-7665r,uptycs-osquery-gbgsp"
  want_base '.releases[0].pods[0].containers[0].image' docker.io/bparekhuptycs/kspm:5.23.1.26-k8sosquery-Uptycs-Protect
  want_base '.releases[0].pods[0].containers[0].imageID' docker.io/bparekhuptycs/kspm@sha256:a004a8295b8bf9facb00310fda41787bbf68c06ce7b6382c8371f20d6aefecd4
  want_base '.releases[1].pods[0].containers[0].imageID | test("@sha256:dfdb48")' true
  want_base '.releases[0].protect' true
  want_base '.releases[1].protect' false
  want_text "Uptycs-Protect image: true"; want_text "Uptycs-Protect image: false"
  want_text "rev 2 failed kubequery-1.3.5"
}
t "[baseline] healthy cluster -> baseline.json has server, nodes+arch, revisions (numbers), history with the failed upgrade's reason, workloads, pods, images + digests, Protect true/false" \
  "ci/scripts/cluster-run.sh check; jq . ci-results/cluster/baseline.json" test_baseline

# Situation: any run. Expect: only reading calls (the fake refuses everything else with exit 99), no Secret / values read,
# each list done once (calls cost ~1 s each on the real link).
test_read_only() {
  check; want_rc 0
  local log="$W/api/calls.log" bad
  bad=$(grep -vE '^kubectl (--request-timeout=[0-9]+s )?(version -o json|get nodes -o json|auth can-i \* \* --all-namespaces|get daemonsets,deployments,statefulsets -A -o json|get pods -n [a-z-]+ -l [^ ]+ -o json)$|^helm4 list -A -o json$|^helm3 list -A -a -o json$|^helm4 history [a-z0-9-]+ -n [a-z0-9-]+ -o json$' "$log")
  [ -z "$bad" ] || fail_if "calls that are not plain reads: $(paste -sd'|' <<<"$bad")"
  ! grep -qiE 'secret|values|get all' "$log" || fail_if "the check must never read Secrets or values"
  [ "$(grep -c 'list -A' "$log")" = 2 ] || fail_if "helm list must run once per Helm version, got $(grep -c 'list -A' "$log")"
  [ "$(grep -c 'get daemonsets' "$log")" = 1 ] || fail_if "workloads must be listed once"
  grep -q 'kubectl --request-timeout=10s version' "$log" || fail_if "kubectl calls must carry --request-timeout=CALL_TIMEOUT"
}
t "[read-only] any run -> only read calls (version/nodes/can-i/workloads/pods/helm list+history), no Secrets or values, each list once, request timeout set" \
  "cat \$FAKE_CLUSTER_DIR/calls.log after a test run" test_read_only

# Situation: only one release asked for. Expect: only its checks (3 + 4), the other release not looked at.
test_one_release() {
  CHECK_RELEASES=default/kubequery check; want_rc 0
  [ "$(counts)" = "7 0 0" ] || fail_if "JUnit counts: expected '7 0 0', got '$(counts)'"
  want_case "default/k8sosquery" missing
  want_base '[.releases[].name] | join(",")' kubequery
}
t "[releases] CHECK_RELEASES=default/kubequery -> only kubequery checked (7 checks), k8sosquery not in report or baseline" \
  "CHECK_RELEASES=default/kubequery ci/scripts/cluster-check.sh" test_one_release

# ====================================================================== API ===

# Situation: API server unreachable. Expect: exit 3 (not 1: it is not a chart problem), one failure, everything else
# SKIPPED (not failed – no false chart failures), no helm call, report still written.
test_api_down() {
  touch "$W/api/down"; check; want_rc 3
  want_text "cannot talk to the cluster API"; want_text "not a chart problem"; want_text "i/o timeout"
  want_case "api: the cluster API answers" fail
  local c; for c in "${ALL11[@]:1}"; do want_case "$c" skip; done
  [ "$(counts)" = "11 1 10" ] || fail_if "JUnit counts: expected '11 1 10', got '$(counts)'"
  ! grep -q '^helm' "$W/api/calls.log" || fail_if "no helm call should be made when the API is down"
  [ ! -f "$(BASE)" ] || fail_if "no baseline must be written when nothing could be read"
}
t "[api] API server unreachable -> exit 3, api FAILS with the error, other 10 SKIPPED, no helm calls, no baseline" \
  "KUBECONFIG=<wrong server> ci/scripts/cluster-check.sh" test_api_down

# Situation: API accepts the connection but never answers. Expect: the check gives up after CALL_TIMEOUT, not hours.
test_api_hang() {
  touch "$W/api/hang"
  local s=$SECONDS; CALL_TIMEOUT=2 check; local took=$((SECONDS - s))
  want_rc 3; want_text "no answer within 2 s"
  [ "$took" -le 8 ] || fail_if "took $took s – every call must stop after CALL_TIMEOUT (2 s)"
}
t "[api] API never answers -> gives up after CALL_TIMEOUT (2 s here), exit 3, 'no answer within 2 s'" \
  "CALL_TIMEOUT=2 ci/scripts/cluster-check.sh against a blackholed server" test_api_hang

# Situation: version answers, but without serverVersion (garbage). Expect: treated as API not usable.
test_api_garbage() {
  echo '{"clientVersion":{}}' > "$W/api/version.json"; check; want_rc 3; want_case "api: the cluster API answers" fail
}
t "[api] 'kubectl version' answers without a server version -> exit 3 (API not usable)" "kubectl version -o json" test_api_garbage

# ==================================================================== NODES ===

test_node_not_ready() {
  edit nodes.json '.items[1].status.conditions[1].status = "False"'; check; want_rc 1
  want_case "nodes: every node is Ready" fail; want_text "kube-workernode-qa (Ready=False)"
  want_case "default/kubequery: pods running and ready" pass
}
t "[nodes] worker node NotReady -> nodes check FAILS naming the node, exit 1, other checks still run" \
  "kubectl get nodes" test_node_not_ready

test_node_no_condition() {
  edit nodes.json '.items[0].status.conditions = []'; check; want_rc 1; want_text "kube-masternode-qa (Ready=Unknown)"
}
t "[nodes] node without a Ready condition (just joined / kubelet dead) -> FAILS as Ready=Unknown" "kubectl get nodes" test_node_no_condition

test_no_nodes() { edit nodes.json '.items = []'; check; want_rc 1; want_text "the cluster has no nodes"; }
t "[nodes] no nodes at all -> FAILS 'the cluster has no nodes'" "kubectl get nodes" test_no_nodes

# =================================================================== RIGHTS ===

test_rights_no() {
  echo no > "$W/api/cani"; check; want_rc 1
  want_case "rights: this account may do everything" fail; want_text "answered: no"; want_text "access.yaml"
}
t "[rights] account is not cluster-admin -> rights FAILS, points to ci/cluster/access.yaml, exit 1" \
  "kubectl auth can-i '*' '*' --all-namespaces" test_rights_no

# ================================================================== RELEASE ===

test_release_missing() {
  edit helm-list.json 'map(select(.name != "kubequery"))'; check; want_rc 1
  want_case "default/kubequery: release deployed" fail; want_text "release kubequery is not installed in namespace default"
  want_case "default/k8sosquery: release deployed" pass
}
t "[deployed] kubequery not installed -> its release check FAILS 'not installed', k8sosquery still passes" \
  "helm4 list -A" test_release_missing

test_release_other_ns() {
  edit helm-list.json 'map(if .name == "kubequery" then .namespace = "kubequery" else . end)'; check; want_rc 1
  want_text "release kubequery is not installed in namespace default"
}
t "[deployed] kubequery installed in ANOTHER namespace -> FAILS (namespace + name must both match)" "helm4 list -A" test_release_other_ns

test_release_failed() {
  edit helm-list.json 'map(if .name == "kubequery" then .status = "failed" else . end)'; check; want_rc 1
  want_text "has status 'failed' (revision 3), expected 'deployed'"; want_text "helm4 history kubequery -n default"
}
t "[deployed] last kubequery revision 'failed' -> FAILS with status + revision + how to look (helm4 history)" \
  "helm4 list -A; helm4 history kubequery -n default" test_release_failed

test_release_pending() {
  edit helm-list.json 'map(if .name == "k8sosquery" then .status = "pending-upgrade" else . end)'; check; want_rc 1
  want_text "has status 'pending-upgrade'"; want_no_text "not installed"
}
t "[deployed] k8sosquery stuck in 'pending-upgrade' (interrupted upgrade) -> FAILS naming that status (not 'not installed')" \
  "helm4 list -A" test_release_pending

test_helm4_list_fails() {
  echo "Error: query: failed to query with labels: secrets is forbidden" > "$W/api/fail-helm4-list"; check; want_rc 1
  want_case "default/k8sosquery: release deployed" fail; want_text "helm4 list failed"; want_text "secrets is forbidden"
}
t "[deployed] helm4 list fails -> release checks FAIL showing helm's error" "helm4 list -A" test_helm4_list_fails

test_history_fails() {
  echo "Error: boom" > "$W/api/fail-helm4-history"; check; want_rc 0
  want_base '.releases[0].history' null
}
t "[deployed] helm4 history fails -> release still checked (passes), history recorded as null" "helm4 history kubequery -n default" test_history_fails

# =================================================================== HELM 3 ===

test_helm3_differs() {
  jq 'map(if .name == "kubequery" then .revision = "2" | .status = "failed" else . end)' "$W/api/helm-list.json" > "$W/api/helm3-list.json"
  check; want_rc 1
  want_case "default/kubequery: helm 3 sees the same release" fail; want_case "default/k8sosquery: helm 3 sees the same release" pass
  want_text "Helm 3 and Helm 4 see release default/kubequery differently"
  want_text 'helm 4: [{"revision":"3","status":"deployed","chart":"kubequery-1.3.5"}]'
  want_text 'helm 3: [{"revision":"2","status":"failed","chart":"kubequery-1.3.5"}]'
}
t "[helm3-view] Helm 3 sees an older revision than Helm 4 -> FAILS showing both views side by side" \
  "helm4 list -A; helm list -A -a" test_helm3_differs

test_helm3_pending() {   # Helm 3 hides pending-* without -a: both views must still agree
  edit helm-list.json 'map(if .name == "kubequery" then .status = "pending-upgrade" else . end)'; check
  want_case "default/kubequery: helm 3 sees the same release" pass
  want_base '.releases[1].helm3.status' pending-upgrade
}
t "[helm3-view] release 'pending-upgrade' (Helm 3 hides it unless -a) -> Helm 3 view still matches (the check uses -a)" \
  "helm list -A  vs  helm list -A -a" test_helm3_pending

test_helm3_fails() {
  echo "Error: helm3 broken" > "$W/api/fail-helm3-list"; check; want_rc 1
  want_case "default/kubequery: helm 3 sees the same release" fail; want_text "helm (3) list failed"
}
t "[helm3-view] helm (3) list fails -> FAILS showing the error" "helm list -A -a" test_helm3_fails

# ================================================================ WORKLOADS ===

test_no_workload() {
  edit workloads.json '.items |= map(select(.metadata.name != "kubequery"))'; check; want_rc 1
  want_case "default/kubequery: workloads fully rolled out" fail; want_text "no DaemonSet/Deployment/StatefulSet belongs to release default/kubequery"
  want_case "default/kubequery: pods running and ready" skip
}
t "[rolled-out] kubequery Deployment deleted by hand -> FAILS 'no workload belongs to release', pods check SKIPPED" \
  "kubectl get deployments -A" test_no_workload

test_ds_partly_ready() {
  edit workloads.json '(.items[] | select(.metadata.name == "uptycs-osquery") | .status) |= (.numberReady = 1 | .numberAvailable = 1)'
  check; want_rc 1
  want_text "DaemonSet uptycs/uptycs-osquery: wanted 2, ready 1, updated 2, available 1"
}
t "[rolled-out] DaemonSet ready 1 of 2 -> FAILS with wanted/ready/updated/available numbers" \
  "kubectl -n uptycs get daemonset uptycs-osquery" test_ds_partly_ready

test_ready_only_behind() {
  edit workloads.json '(.items[] | select(.metadata.name == "uptycs-osquery") | .status.numberReady) = 1'; check; want_rc 1
  want_text "wanted 2, ready 1, updated 2, available 2"
}
t "[rolled-out] DaemonSet: only 'ready' behind (1 of 2; a readiness probe is failing now) -> FAILS" \
  "kubectl -n uptycs get daemonset uptycs-osquery" test_ready_only_behind

test_available_only_behind() {
  edit workloads.json '(.items[] | select(.metadata.name == "kubequery") | .status.availableReplicas) = 0'; check; want_rc 1
  want_text "wanted 1, ready 1, updated 1, available 0"
}
t "[rolled-out] Deployment: only 'available' behind (ready, but not for minReadySeconds yet) -> FAILS" \
  "kubectl -n kubequery get deployment kubequery" test_available_only_behind

test_rollout_in_progress() {
  edit workloads.json '(.items[] | select(.metadata.name == "kubequery") | .metadata.generation) = 4'; check; want_rc 1
  want_text "generation 4 seen 3"
}
t "[rolled-out] Deployment changed but controller not caught up (generation 4, observed 3) -> FAILS (rollout in progress)" \
  "kubectl -n kubequery get deployment kubequery -o jsonpath='{.metadata.generation} {.status.observedGeneration}'" test_rollout_in_progress

test_deploy_not_updated() {
  edit workloads.json '(.items[] | select(.metadata.name == "kubequery") | .status.updatedReplicas) = 0'; check; want_rc 1
  want_text "Deployment kubequery/kubequery: wanted 1, ready 1, updated 0"
}
t "[rolled-out] Deployment pod still from the old template (updated 0 of 1) -> FAILS" "kubectl -n kubequery get deployment" test_deploy_not_updated

test_ds_nowhere() {
  edit workloads.json '(.items[] | select(.metadata.name == "uptycs-osquery") | .status) |= (.desiredNumberScheduled = 0 | .numberReady = 0 | .updatedNumberScheduled = 0 | .numberAvailable = 0)'
  check; want_rc 1; want_text "runs NOWHERE (0 wanted)"
}
t "[rolled-out] DaemonSet scheduled on 0 nodes (nodeSelector matches nothing) -> FAILS 'runs NOWHERE'" \
  "kubectl -n uptycs get daemonset" test_ds_nowhere

test_deploy_scaled_to_zero() {
  edit workloads.json '(.items[] | select(.metadata.name == "kubequery")) |= (.spec.replicas = 0 | .status = {observedGeneration:3})'
  check; want_rc 1; want_text "wanted 0"; want_text "runs NOWHERE"
}
t "[rolled-out] Deployment scaled to 0 -> FAILS 'runs NOWHERE'" "kubectl -n kubequery get deployment" test_deploy_scaled_to_zero

test_other_release_ignored() {
  # broken cilium (another release) and a workload named like ours but owned by a release in ANOTHER namespace
  edit workloads.json '(.items[] | select(.metadata.name == "cilium") | .status.numberReady) = 0
    | .items += [.items[2] | .metadata.namespace = "other" | .metadata.annotations["meta.helm.sh/release-namespace"] = "other" | .status.readyReplicas = 0]'
  check; want_rc 0
  want_base '[.releases[1].workloads[] | "\(.namespace)/\(.name)"] | join(",")' "kubequery/kubequery"
}
t "[rolled-out] unhealthy workloads of OTHER releases (cilium; a kubequery of release other/kubequery) -> ignored, exit 0" \
  "kubectl get deploy -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,REL:.metadata.annotations" test_other_release_ignored

test_statefulset() {
  edit workloads.json '.items += [{kind:"StatefulSet", metadata:{namespace:"kubequery", name:"kq-db", generation:1,
      annotations:{"meta.helm.sh/release-name":"kubequery","meta.helm.sh/release-namespace":"default"}},
      spec:{replicas:2, selector:{matchLabels:{app:"kq-db"}}}, status:{observedGeneration:1, readyReplicas:1, updatedReplicas:2}}]'
  check; want_rc 1; want_text "StatefulSet kubequery/kq-db: wanted 2, ready 1"
}
t "[rolled-out] release also owns a StatefulSet with 1 of 2 ready -> FAILS (StatefulSets are checked too)" \
  "kubectl get statefulsets -A" test_statefulset

# ===================================================================== PODS ===

pod_edit() { edit pods.json "(.items[] | select(.metadata.name == \"$1\")) |= ($2)"; }

test_image_pull() {
  pod_edit uptycs-osquery-gbgsp '.status.phase = "Pending" | .status.containerStatuses[0] |= (.ready = false | .imageID = "" | .state = {waiting:{reason:"ImagePullBackOff"}})'
  check; want_rc 1; want_text "uptycs/uptycs-osquery-gbgsp: phase Pending"
  pod_edit uptycs-osquery-gbgsp '.status.phase = "Running"'; check; want_rc 1
  want_text "container uptycs-osquery has no image digest (image not pulled) – ImagePullBackOff"
  want_text "an IMAGE problem"
}
t "[pods] k8sosquery pod in ImagePullBackOff -> FAILS 'no image digest (image not pulled) – ImagePullBackOff', says it is an IMAGE problem" \
  "kubectl -n uptycs get pods; kubectl -n uptycs describe pod <pod>" test_image_pull

test_crashloop() {
  pod_edit kubequery-56896477bd-6xlnl '.status.containerStatuses[0] |= (.ready = false | .restartCount = 7 | .state = {waiting:{reason:"CrashLoopBackOff"}})'
  check; want_rc 1; want_text "container uptycs-kubequery not ready – CrashLoopBackOff"
  want_base '.releases[1].pods[0].containers[0].restarts' 7
}
t "[pods] kubequery container in CrashLoopBackOff -> FAILS 'not ready – CrashLoopBackOff', restarts recorded" \
  "kubectl -n kubequery get pods" test_crashloop

test_terminating() {
  pod_edit uptycs-osquery-7665r '.metadata.deletionTimestamp = "2026-12-11T10:00:00Z"'; check; want_rc 1
  want_text "uptycs/uptycs-osquery-7665r: is being deleted"
}
t "[pods] pod being deleted -> FAILS 'is being deleted (a rollout is in progress)'" "kubectl -n uptycs get pods" test_terminating

test_container_not_started() {
  pod_edit kubequery-56896477bd-6xlnl '.spec.containers += [{name:"sidecar", image:"x"}]'; check; want_rc 1
  want_text "only 1 of 2 containers have started"
}
t "[pods] pod declares 2 containers but only 1 has a status -> FAILS 'only 1 of 2 containers have started'" \
  "kubectl -n kubequery get pod <pod> -o jsonpath='{.status.containerStatuses[*].name}'" test_container_not_started

test_no_pods() {
  edit pods.json '.items |= map(select(.metadata.namespace != "kubequery"))'; check; want_rc 1
  want_text "kubequery/Deployment/kubequery: no pod found with labels app=kubequery"
}
t "[pods] workload exists but has no pod -> FAILS 'no pod found with labels app=kubequery'" "kubectl -n kubequery get pods -l app=kubequery" test_no_pods

test_selector_exact() {
  # an unhealthy pod in the same namespace WITHOUT the workload's labels, and one in another namespace WITH them
  edit pods.json '.items += [(.items[1] | .metadata.name = "unrelated" | .metadata.labels = {app:"other"} | .status.phase = "Failed"),
                             (.items[1] | .metadata.namespace = "elsewhere" | .metadata.name = "foreign" | .status.phase = "Failed")]'
  check; want_rc 0
  want_base '[.releases[0].pods[].name] | join(",")' "uptycs-osquery-7665r,uptycs-osquery-gbgsp"
}
t "[pods] failed pods that are NOT the workload's (other labels / other namespace) -> ignored (selected by namespace + labels)" \
  "kubectl -n uptycs get pods -l app.kubernetes.io/name=uptycs-osquery" test_selector_exact

test_multi_label_selector() {
  edit workloads.json '(.items[] | select(.metadata.name == "kubequery") | .spec.selector.matchLabels) = {app:"kubequery", tier:"agent"}'
  check; want_rc 1; want_text "no pod found with labels app=kubequery,tier=agent"
  pod_edit kubequery-56896477bd-6xlnl '.metadata.labels.tier = "agent"'; check; want_rc 0
}
t "[pods] selector with 2 labels -> a pod needs BOTH (missing one = no pod found; both = pass)" \
  "kubectl -n kubequery get pods -l app=kubequery,tier=agent" test_multi_label_selector

test_match_expressions() {
  edit workloads.json '(.items[] | select(.metadata.name == "kubequery") | .spec.selector) = {matchExpressions:[{key:"app", operator:"In", values:["kubequery"]}]}'
  check; want_rc 1; want_text "its selector is not a plain label list (matchExpressions)"
  # labels AND expressions: selecting by the labels alone would take too many pods -> must be refused as well
  edit workloads.json '(.items[] | select(.metadata.name == "kubequery") | .spec.selector.matchLabels) = {app:"kubequery"}'
  check; want_rc 1; want_text "its selector is not a plain label list (matchExpressions)"
}
t "[pods] selector with matchExpressions (alone, or next to matchLabels) -> FAILS clearly ('not a plain label list'), never selects by labels only" \
  "kubectl -n kubequery get deployment kubequery -o jsonpath='{.spec.selector}'" test_match_expressions

test_pod_list_fails() {
  echo "Error from server (Forbidden): pods is forbidden" > "$W/api/fail-kubectl-get-pods"; check; want_rc 1
  want_case "default/kubequery: pods running and ready" fail; want_text "cannot list its pods (exit 1): Error from server (Forbidden)"
  want_case "default/kubequery: workloads fully rolled out" pass
}
t "[pods] pod list call fails for a workload -> pods check FAILS (does not pass on missing data)" \
  "kubectl -n kubequery get pods -l <selector>" test_pod_list_fails

test_protect_off() {
  edit pods.json '(.items[] | select(.metadata.namespace == "uptycs") | .status.containerStatuses[0].image) = "docker.io/uptycs/k8sosquery:5.23.1.26-Uptycs-20261201"'
  check; want_rc 0; want_base '.releases[0].protect' false; want_text "Uptycs-Protect image: false"
}
t "[pods] k8sosquery runs a normal (non-Protect) image -> passes, baseline protect=false" \
  "kubectl -n uptycs get pods -o jsonpath='{..image}'" test_protect_off

test_arch_suffix_tag() {
  edit pods.json '(.items[] | select(.metadata.namespace == "uptycs") | .status.containerStatuses[0].image) = "docker.io/uptycs/k8sosquery:5.23.1.26-Uptycs-Protect-20261201-x86_64"'
  check; want_rc 0; want_base '.releases[0].protect' true
  want_base '.releases[0].pods[0].containers[0].image' docker.io/uptycs/k8sosquery:5.23.1.26-Uptycs-Protect-20261201-x86_64
}
t "[pods] Protect image with an arch suffix (-x86_64) -> passes, protect=true, full tag recorded" \
  "kubectl -n uptycs get pods -o jsonpath='{..image}'" test_arch_suffix_tag

# ==================================================================== USAGE ===

test_usage() {
  check extra; want_rc 2
  CHECK_RELEASES="kubequery" check; want_rc 2; want_text "is not <namespace>/<release>"
  CHECK_RELEASES="default/Kube_query" check; want_rc 2
  CHECK_RELEASES=" " check; want_rc 2; want_text "CHECK_RELEASES is empty"
  CALL_TIMEOUT=0 check; want_rc 2; CALL_TIMEOUT=abc check; want_rc 2; want_text "CALL_TIMEOUT"
  [ ! -s "$W/api/calls.log" ] || fail_if "a usage error must not call the cluster"
}
t "[usage] argument given, release without namespace, invalid name, empty list, bad CALL_TIMEOUT -> exit 2, no cluster call" \
  "CHECK_RELEASES=kubequery ci/scripts/cluster-check.sh" test_usage

test_paths() {
  JUNIT_FILE="$W/x/j.xml" BASELINE_FILE="$W/y/b.json" check; want_rc 0
  [ -f "$W/x/j.xml" ] && [ -f "$W/y/b.json" ] || fail_if "JUNIT_FILE / BASELINE_FILE (folders created) not honoured"
}
t "[usage] JUNIT_FILE / BASELINE_FILE in new folders -> written there" "JUNIT_FILE=... BASELINE_FILE=... ci/scripts/cluster-check.sh" test_paths

# ================================================================= SUMMARY ===
echo
echo "Cluster-check tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
