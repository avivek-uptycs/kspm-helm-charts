#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/fresh-install.sh (E2 – fresh install on throwaway kind clusters)
#
# kind, docker and the tool image are replaced by ci/scripts/tests/fake-kind-cluster.sh (a fake cluster kept in files),
# so every situation can be forced in seconds: install fails, pods crash, CRDs missing, namespace stuck, bug #7 fixed,
# kind cannot create the cluster, a bad kind download, Jenkins "Abort" … The real charts of this repo are used.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/fresh-install_test.sh
# Run one test:  add a part of its name, e.g.  ... fresh-install_test.sh "[preflight]"
#
# Each test: name = situation -> what fresh-install.sh must do; on failure: what was wrong, Repro, output, calls.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/fresh-install.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
RUN=${RUN_SCRIPT:-"$REPO/ci/scripts/fresh-install.sh"}   # RUN_SCRIPT: a deliberately broken copy (fresh-install_breaks.sh)
FAKE=$REPO/ci/scripts/tests/fake-kind-cluster.sh
TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT
OSQ=uptycs/k8sosquery:5.23.1.31-Uptycs-202611250834

# ---------------------------------------------------------------- helpers ---
new_world() {
  W="$TMPROOT/w-$RANDOM$RANDOM"; mkdir -p "$W/res" "$W/bin"
  for who in kind docker tool; do printf '#!/usr/bin/env bash\nexec "%s" %s "$@"\n' "$FAKE" "$who" > "$W/bin/$who"; chmod +x "$W/bin/$who"; done
  export STUB=$W KIND="$W/bin/kind" DOCKER="$W/bin/docker" FRESH_TOOL_RUNNER="$W/bin/tool"
  export RESULTS_DIR="$W/res" FRESH_WORK="$W/work" KIND_CACHE_DIR="$W/cache" RUN_ID=t1
  export FRESH_WAIT_SECONDS=3 FRESH_SETTLE_SECONDS=0 FRESH_NS_WAIT_SECONDS=2 FRESH_POLL_SECONDS=0.1
  unset FRESH_K8S FRESH_HELM FRESH_KEEP BUILD_NUMBER KIND_URL KIND_SHA256 FRESH_OSQUERY_IMAGE FRESH_KUBEQUERY_IMAGE
}
frun()  { (cd "${RUN_DIR:-$REPO}" && "$RUN" "$@") > "$W/out" 2>&1; RC=$?; OUT=$(cat "$W/out"); }
calls() { cat "$W/calls.log" 2>/dev/null; }
J()     { echo "$W/res/junit-fresh-install.xml"; }
cases() {   # all cases: "<state> <classname> | <name>"
  [ -f "$(J)" ] || return 0
  yq -p xml -o json '.' "$(J)" | jq -r '.testsuites.testsuite.testcase // [] | if type == "array" then .[] else . end
    | (if has("failure") then "fail" elif has("skipped") then "skip" else "pass" end) + " " + ."+@classname" + " | " + ."+@name"'
}
case_state() { local s; s=$(cases | awk -v k="$1 | $2" 'substr($0, index($0, " ") + 1) == k { print $1; exit }'); echo "${s:-missing}"; }
case_msg()   { yq -p xml -o json '.' "$(J)" | jq -r --arg c "$1" --arg n "$2" '.testsuites.testsuite.testcase | if type == "array" then .[] else . end
                 | select(."+@classname" == $c and ."+@name" == $n) | (.failure."+@message" // .skipped."+@message" // "") + "\n" + (.failure."+content" // "")'; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_call()    { grep -qF -- "$1" <<<"$(calls)" || ERR+="  - calls should include: '$1'"$'\n'; }
want_no_call() { ! grep -qF -- "$1" <<<"$(calls)" || ERR+="  - calls must NOT include: '$1'"$'\n'; }
want_case()    { local s; s=$(case_state "$1" "$2"); [ "$s" = "$3" ] || ERR+="  - JUnit case '$1 | $2': expected $3, got $s"$'\n'; }
want_msg()     { grep -qF -- "$3" <<<"$(case_msg "$1" "$2")" || ERR+="  - JUnit case '$1 | $2' message should contain: $3"$'\n'; }
want_counts()  {   # want_counts <tests> <failures> <skipped>
  local got; got=$(yq -p xml -o json '.' "$(J)" 2>/dev/null | jq -r '.testsuites.testsuite | ."+@tests" + "/" + ."+@failures" + "/" + ."+@skipped"')
  [ "$got" = "$1/$2/$3" ] || ERR+="  - JUnit tests/failures/skipped: expected $1/$2/$3, got $got"$'\n'
}
want_no_clusters() { local left; left=$(ls "$W/c" 2>/dev/null); [ -z "$left" ] || ERR+="  - clusters left: $(echo $left)"$'\n'; }
want_no_work()     { [ ! -e "$W/work" ] || ERR+="  - work folder $W/work left behind"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; RUN_DIR=""
  new_world; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output:"; tail -15 <<<"$OUT" | sed 's/^/    | /'; echo "  Calls:"; calls | tail -15 | sed 's/^/    | /'
  fi
  rm -rf "$W"
}
C4=fresh.k8s1-30-helm4; C3=fresh.k8s1-30-helm3; S=fresh.setup
R="ci/scripts/fresh-install.sh"

# =================================================================== NORMAL ===

test_ok() {
  frun; want_rc 0
  want_counts 22 0 4
  want_case $S "preflight: Docker, tool image, kind, charts" pass; want_case $S "fake certificate made" pass
  local C c
  for C in $C4 $C3; do
    want_case "$C" "cluster created" pass
    for c in k8sosquery kubequery; do want_case "$C" "install $c" pass; want_case "$C" "$c: pods Running" pass; done
    want_case "$C" "kubequery: CRDs and ComplianceRules" pass; want_case "$C" "cluster health" pass; want_case "$C" "uninstall" pass
    want_case "$C" "known bug #7 k8sosquery: install into an existing namespace" skip
    want_case "$C" "known bug #7 kubequery: install into an existing namespace" skip
  done
  want_msg $C4 "known bug #7 k8sosquery: install into an existing namespace" "KNOWN BUG #7"
  want_call "kind create cluster --name helm-e2-t1-130-h4 --image kindest/node:v1.30.10@sha256:4de75d0e82481ea846c0ed1de86328d821c1e6a6a91ac37bf804e5313670e507"
  want_call "kind create cluster --name helm-e2-t1-130-h3"
  want_call "tool helm4 install kubequery charts/kubequery -n default"; want_call "tool helm install kubequery charts/kubequery -n default"
  want_call "kind delete cluster --name helm-e2-t1-130-h4"; want_call "kind delete cluster --name helm-e2-t1-130-h3"
  want_text "FRESH INSTALL: PASSED (4 known-bug checks skipped)"
  want_no_clusters; want_no_work
}
t "[normal] defaults: Kubernetes 1.30 x Helm 4 and 3 -> 2 NEW clusters, every check passes, bug #7 skipped as KNOWN BUG, clusters + work files deleted, exit 0" \
  "$R" test_ok

test_order() {
  frun; want_rc 0
  local got; got=$(calls | grep -E '^kind (create|delete)' | awk '{print $2, $5}' | paste -sd'|')
  [ "$got" = "create helm-e2-t1-130-h4|delete helm-e2-t1-130-h4|create helm-e2-t1-130-h3|delete helm-e2-t1-130-h3" ] \
    || fail_if "each cluster must be deleted before the next is made (only one at a time on the agent), got: $got"
  # helm 4 cluster sees only helm4, helm 3 cluster only helm
  awk '/^kind create/ {c=$5} /^tool helm4 install/ && c ~ /h3$/ {print "helm4 on " c} /^tool helm install/ && c ~ /h4$/ {print "helm on " c}' "$W/calls.log" \
    | grep -q . && fail_if "wrong Helm on a cluster: $(awk '/^kind create/ {c=$5} /^tool helm4? install/ {print c, $2}' "$W/calls.log" | paste -sd' ')"
}
t "[normal] one cluster at a time (created, used, deleted, then the next); Helm 4 cluster uses helm4 only, Helm 3 cluster helm only" "$R" test_order

test_full() {
  FRESH_K8S="1.29 1.30 1.33" FRESH_HELM=4 frun; want_rc 0
  want_counts 32 0 6
  want_call "--name helm-e2-t1-129-h4 --image kindest/node:v1.29.14@sha256:8703bd94ee24e51b778d5556ae310c6c0fa67d761fae6379c8e0bb480e6fea29"
  want_call "--name helm-e2-t1-130-h4 --image kindest/node:v1.30.10@sha256:4de75d0e82481ea846c0ed1de86328d821c1e6a6a91ac37bf804e5313670e507"
  want_call "--name helm-e2-t1-133-h4 --image kindest/node:v1.33.0@sha256:02f73d6ae3f11ad5d543f16736a2cb2a63a300ad60e81dac22099b0b04784a4e"
  want_case fresh.k8s1-33-helm4 "cluster created" pass; want_no_call "helm install"; want_no_clusters
}
t "[normal] FRESH_K8S='1.29 1.30 1.33' FRESH_HELM=4 -> 3 clusters with the pinned node images (digests), 32 cases" \
  "FRESH_K8S='1.29 1.30 1.33' FRESH_HELM=4 $R" test_full

test_fake_values() {
  FRESH_HELM=4 FRESH_KEEP=1 frun; want_rc 0
  want_call "tool helm4 install k8sosquery charts/k8sosquery -n default --set daemonset.containers.image_name=$OSQ"
  want_call "--set deployment.spec.containers.image_name=uptycs/uptycs-kubequery:5.2.6 --set deployment.spec.hostname=helm-e2 --set-file secrets.nginx_secret=$W/work/fake-ca.pem"
  grep -q "BEGIN CERTIFICATE" "$W/work/fake-ca.pem" 2>/dev/null || fail_if "fake-ca.pem must hold the PEM made by helm template"
  grep -q "^    " "$W/work/fake-ca.pem" && fail_if "fake-ca.pem lines must not keep the YAML indent"
  want_call "tool helm template $W/work/fakeca"
}
t "[normal] fake values: public images, hostname, fresh fake CA (helm genCA, no openssl) passed with --set-file" "$R (FRESH_KEEP=1 keeps .fresh-install/)" test_fake_values

test_images_env() {
  FRESH_HELM=4 FRESH_OSQUERY_IMAGE=my/osq:1 FRESH_KUBEQUERY_IMAGE=my/kq:2 frun; want_rc 0
  want_call "--set daemonset.containers.image_name=my/osq:1"; want_call "--set deployment.spec.containers.image_name=my/kq:2"
}
t "[normal] FRESH_OSQUERY_IMAGE / FRESH_KUBEQUERY_IMAGE override the images" "FRESH_OSQUERY_IMAGE=... $R" test_images_env

test_wait() {
  echo 5 > "$W/ready-after-kubequery"; FRESH_HELM=4 frun; want_rc 0
  want_case $C4 "kubequery: pods Running" pass
  [ "$(cat "$W/getpods-kubequery" 2>/dev/null || echo 0)" -ge 5 ] || fail_if "must poll until the pod is Running"
}
t "[edge] kubequery pod Running only after a few polls -> waits, passes" "$R" test_wait

test_keep() {
  FRESH_HELM=4 FRESH_KEEP=1 frun; want_rc 0
  [ -d "$W/c/helm-e2-t1-130-h4" ] || fail_if "FRESH_KEEP=1 must keep the cluster"
  [ -d "$W/work" ] || fail_if "FRESH_KEEP=1 must keep the work folder (kubeconfig)"
  want_no_call "kind delete"; want_text "kept cluster helm-e2-t1-130-h4"
}
t "[normal] FRESH_KEEP=1 -> clusters and kubeconfigs kept for debugging, log says how to delete" "FRESH_KEEP=1 $R" test_keep

test_run_id() {
  unset RUN_ID; BUILD_NUMBER=35 FRESH_HELM=4 frun; want_rc 0; want_call "--name helm-e2-b35-130-h4"
  RUN_ID='Jenkins/Job X#7_with-a-very-long-name' FRESH_HELM=4 frun; want_rc 0
  want_call "--name helm-e2-jenkins-job-x-7-with-130-h4"
}
t "[edge] cluster names: RUN_ID from BUILD_NUMBER (b35); odd RUN_ID made lower-case, safe, max 20 chars" "BUILD_NUMBER=35 $R" test_run_id

test_laptop_id() {
  unset RUN_ID; FRESH_HELM=4 frun; want_rc 0
  grep -qE '^kind create cluster --name helm-e2-l[0-9]+-130-h4 ' <<<"$(calls)" || fail_if "laptop run (no BUILD_NUMBER) must use l<pid> in the name"
}
t "[edge] no RUN_ID, no BUILD_NUMBER (laptop) -> helm-e2-l<pid>-..." "$R" test_laptop_id

# ================================================================ PREFLIGHT ===

pre_fail() {   # pre_fail <text in the report>
  want_rc 2; want_case $S "preflight: Docker, tool image, kind, charts" fail
  want_msg $S "preflight: Docker, tool image, kind, charts" "$1"; want_no_call "kind create"; want_text "no cluster was created"
}
test_pre_k8s()  { FRESH_K8S="1.30 1.31" frun; pre_fail "unknown Kubernetes version '1.31'"; }
t "[preflight] FRESH_K8S has an unknown version (1.31) -> exit 2, names it, no cluster" "FRESH_K8S=1.31 $R" test_pre_k8s
test_pre_helm() { FRESH_HELM="4 2" frun; pre_fail "unknown Helm version '2'"; }
t "[preflight] FRESH_HELM has an unknown version (2) -> exit 2, no cluster" "FRESH_HELM=2 $R" test_pre_helm
test_pre_empty() { FRESH_K8S=" " frun; pre_fail "FRESH_K8S is empty"; }
t "[preflight] FRESH_K8S is blank -> exit 2 (not a silent 'nothing tested' green run)" "FRESH_K8S=' ' $R" test_pre_empty
test_pre_hempty() { FRESH_HELM=" " frun; pre_fail "FRESH_HELM is empty"; }
t "[preflight] FRESH_HELM is blank -> exit 2" "FRESH_HELM=' ' $R" test_pre_hempty
test_pre_docker() { echo 1 > "$W/docker-info-rc"; frun; pre_fail "Docker is not reachable"; }
t "[preflight] Docker not reachable -> exit 2, says kind needs Docker" "docker info" test_pre_docker
test_pre_tool() { touch "$W/tool-missing-helm4"; frun; pre_fail "'helm4' does not run in the tool image"; }
t "[preflight] tool image without helm4 (1.0) -> exit 2, says use 1.1+" "docker run --rm <TOOL_IMAGE> helm4 version" test_pre_tool
test_pre_kubectl() { touch "$W/tool-missing-kubectl"; frun; pre_fail "'kubectl' does not run"; }
t "[preflight] tool image without kubectl -> exit 2" "docker run --rm <TOOL_IMAGE> kubectl version --client" test_pre_kubectl
test_pre_helm3() { touch "$W/tool-missing-helm"; frun; pre_fail "'helm' does not run"; }
t "[preflight] tool image without helm (3) -> exit 2" "docker run --rm <TOOL_IMAGE> helm version" test_pre_helm3
test_pre_root() { RUN_DIR=$W frun; pre_fail "charts/k8sosquery/Chart.yaml not found"; }
t "[preflight] not run from the repo root (no charts/) -> exit 2" "cd /tmp && $REPO/$R" test_pre_root
test_pre_kind_runs() { printf '#!/bin/sh\nexit 1\n' > "$W/bin/kind"; frun; pre_fail "does not run"; }
t "[preflight] KIND binary does not run -> exit 2" "KIND=<path> $R" test_pre_kind_runs
test_usage() { frun extra; want_rc 2; want_text "Usage"; want_no_call "kind create"; }
t "[usage] an argument given -> usage, exit 2, nothing created" "$R extra" test_usage

# ----------------------------------------------------------- kind download ---
fake_dl() {   # a fake "kind" binary to download, served as file://
  mkdir -p "$W/dl"; cp "$W/bin/kind" "$W/dl/kind-linux-amd64"; unset KIND
  export KIND_URL="file://$W/dl/kind-linux-amd64" KIND_SHA256; KIND_SHA256=$(sha256sum "$W/dl/kind-linux-amd64" | cut -d' ' -f1)
}
test_dl_ok() {
  fake_dl; FRESH_HELM=4 frun; want_rc 0
  [ -x "$W/cache/kind-v0.27.0" ] || fail_if "kind must be stored in KIND_CACHE_DIR as kind-v0.27.0, executable"
  want_call "kind create cluster"
}
t "[kind] KIND unset -> pinned kind downloaded once into the cache, sha256 checked, used" "$R (first run on an agent)" test_dl_ok
test_dl_cached() {
  fake_dl; FRESH_HELM=4 frun; want_rc 0
  rm "$W/dl/kind-linux-amd64"; FRESH_HELM=4 frun; want_rc 0      # no download possible now: the cache must be used
}
t "[kind] second run -> cached kind reused (no download)" "$R twice" test_dl_cached
test_dl_bad_sha() {
  fake_dl; KIND_SHA256=0000000000000000000000000000000000000000000000000000000000000000 frun
  pre_fail "sha256 is not 0000"; [ ! -e "$W/cache/kind-v0.27.0" ] || fail_if "a binary with the wrong sha256 must not be kept"
  ls "$W/cache"/*.part >/dev/null 2>&1 && fail_if "partial download left in the cache"
}
t "[kind] downloaded kind has the wrong sha256 (tampered/changed release) -> exit 2, nothing kept, no cluster" "$R" test_dl_bad_sha
test_dl_fail() { fake_dl; export KIND_URL="file://$W/dl/missing"; frun; pre_fail "download from file://$W/dl/missing failed"; }
t "[kind] download fails (no network) -> exit 2, names the URL" "$R" test_dl_fail
test_dl_corrupt_cache() {
  fake_dl; mkdir -p "$W/cache"; echo broken > "$W/cache/kind-v0.27.0"; chmod +x "$W/cache/kind-v0.27.0"
  FRESH_HELM=4 frun; want_rc 0
  cmp -s "$W/cache/kind-v0.27.0" "$W/dl/kind-linux-amd64" || fail_if "a cached kind with the wrong sha256 must be downloaded again"
}
t "[kind] cached kind changed/corrupt -> downloaded again, run passes" "$R" test_dl_corrupt_cache

# ================================================================== FAILURES ===

test_ca_fail() {
  touch "$W/no-ca"; frun; want_rc 1; want_case $S "fake certificate made" fail; want_no_call "kind create"
}
t "[fail] fake CA cannot be made -> fails, no cluster (kubequery would panic 'empty caCert')" "$R" test_ca_fail

test_kind_fail() {
  echo 1 > "$W/kind-create-rc"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "cluster created" fail; want_msg $C4 "cluster created" "agent problem, not the chart"
  want_case $C4 "install k8sosquery" skip; want_case $C4 "install kubequery" skip; want_no_call "helm4 install"
  want_call "kind delete cluster --name helm-e2-t1-130-h4"
}
t "[fail] kind cannot create the cluster -> 'cluster created' FAILS (agent problem), installs skipped, delete still tried, exit 1" "$R" test_kind_fail

test_kind_fail_next() {
  echo 1 > "$W/kind-create-rc"; frun; want_rc 1
  want_case $C3 "cluster created" fail
}
t "[fail] first cluster fails -> the next combination still runs (one build shows every problem)" "$R" test_kind_fail_next

test_wrong_version() {
  echo v1.29.14 > "$W/node-version"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "cluster created" fail; want_msg $C4 "cluster created" "v1.30.10"; want_no_call "helm4 install"
}
t "[fail] node reports another Kubernetes version -> 'cluster created' FAILS (would test the wrong version)" "$R" test_wrong_version

test_notready() { touch "$W/node-notready"; FRESH_HELM=4 frun; want_rc 1; want_case $C4 "cluster created" fail; want_msg $C4 "cluster created" "no Ready node"; }
t "[fail] node NotReady -> 'cluster created' FAILS" "$R" test_notready

test_install_fail() {
  touch "$W/install-fail-kubequery"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "install kubequery" fail; want_msg $C4 "install kubequery" "fake failure for kubequery"
  want_case $C4 "install k8sosquery" pass; want_case $C4 "k8sosquery: pods Running" pass
  want_case $C4 "kubequery: pods Running" skip; want_case $C4 "kubequery: CRDs and ComplianceRules" skip
  want_case $C4 "uninstall" pass; want_no_call "uninstall kubequery"; want_no_clusters
}
t "[fail] kubequery install fails -> FAILS with helm's error; its pods/CRD checks skipped; k8sosquery still checked and uninstalled" "$R" test_install_fail

test_crash() {
  echo "kubequery-x   0/1   CrashLoopBackOff   4   2m" > "$W/pods-kubequery"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "kubequery: pods Running" fail; want_msg $C4 "kubequery: pods Running" "0 of 1 pods Running"
  want_msg $C4 "kubequery: pods Running" "BackOff"
}
t "[fail] kubequery pod in CrashLoopBackOff -> FAILS, report shows the pod events" "$R" test_crash

test_not_ready() {
  echo "kubequery-x   0/1   Running   0   2m" > "$W/pods-kubequery"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "kubequery: pods Running" fail
}
t "[fail] pod Running but not ready (0/1) -> FAILS (Running alone is not enough)" "$R" test_not_ready

test_partial() {
  printf 'uptycs-osquery-a   1/1   Running   0   2m\nuptycs-osquery-b   0/1   Pending   0   2m\n' > "$W/pods-k8sosquery"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "k8sosquery: pods Running" fail; want_msg $C4 "k8sosquery: pods Running" "1 of 2 pods"
}
t "[fail] 1 of 2 osquery pods Pending -> FAILS (every pod must run)" "$R" test_partial

test_no_crds() {
  touch "$W/no-crds"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "kubequery: CRDs and ComplianceRules" fail; want_msg $C4 "kubequery: CRDs and ComplianceRules" "compliancerules.compliance.uptycs.io"
}
t "[fail] first install creates no CRDs -> FAILS, names the missing CRDs" "$R" test_no_crds

test_rules() {
  echo 18 > "$W/rules"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "kubequery: CRDs and ComplianceRules" fail; want_msg $C4 "kubequery: CRDs and ComplianceRules" "ComplianceRules 18 (chart renders 19)"
}
t "[fail] 18 ComplianceRules instead of the 19 in the chart -> FAILS with both numbers" "$R" test_rules

test_health_pod() {
  touch "$W/kube-system-bad"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "cluster health" fail; want_msg $C4 "cluster health" "agent problem, not the chart: 1 kube-system pods not Running"
}
t "[fail] a kube-system pod Pending -> 'cluster health' FAILS, says agent problem" "$R" test_health_pod

test_health_inotify() {
  echo "kubelet: failed to create fsnotify watcher: too many open files" > "$W/journal"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "cluster health" fail; want_msg $C4 "cluster health" "inotify limits on the agent"
  want_call "docker exec helm-e2-t1-130-h4-control-plane journalctl"
}
t "[fail] node journal has 'too many open files' -> 'cluster health' FAILS with the agent's inotify limits" "$R" test_health_inotify

test_uninstall_fail() { touch "$W/uninstall-fail"; FRESH_HELM=4 frun; want_rc 1; want_case $C4 "uninstall" fail; want_msg $C4 "uninstall" "fake failure"; want_no_clusters; }
t "[fail] helm uninstall fails -> 'uninstall' FAILS, cluster still deleted" "$R" test_uninstall_fail

test_ns_stuck() { touch "$W/ns-stuck"; FRESH_HELM=4 frun; want_rc 1; want_case $C4 "uninstall" fail; want_msg $C4 "uninstall" "namespaces still there 2 s after helm uninstall: uptycs kubequery"; }
t "[fail] namespaces stay after uninstall (stuck finalizer) -> 'uninstall' FAILS, names them" "$R" test_ns_stuck

test_crds_gone() { touch "$W/uninstall-crds"; FRESH_HELM=4 frun; want_rc 1; want_case $C4 "uninstall" fail; want_msg $C4 "uninstall" "CRDs deleted by the uninstall"; }
t "[fail] uninstall deletes the CRDs -> FAILS (customers' rules would be lost)" "$R" test_crds_gone

test_bug7_fixed() {
  touch "$W/bug7-fixed"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "known bug #7 k8sosquery: install into an existing namespace" fail
  want_msg $C4 "known bug #7 k8sosquery: install into an existing namespace" "bug #7 looks FIXED"
  want_text "FAILED – 2 check(s)"
}
t "[known-bug] bug #7 fixed (install works into an existing namespace) -> FAILS on purpose: make it a normal check, update DECISIONS" "$R" test_bug7_fixed

test_bug7_other() {
  touch "$W/bug7-other"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "known bug #7 kubequery: install into an existing namespace" fail
  want_msg $C4 "known bug #7 kubequery: install into an existing namespace" "not with the known bug #7 error"
}
t "[known-bug] install into an existing namespace fails with ANOTHER error -> FAILS (not hidden as the known bug)" "$R" test_bug7_other

test_bug7_cleanup() {
  FRESH_HELM=4 FRESH_KEEP=1 frun; want_rc 0
  ls "$W/c/helm-e2-t1-130-h4/ns" | grep -qE '^(uptycs|kubequery)$' && fail_if "bug #7 check must delete the namespaces it created"
  want_call "tool kubectl delete namespace uptycs --wait=false"
}
t "[known-bug] after the bug #7 check its namespaces are deleted again" "$R" test_bug7_cleanup

test_exit_worst() {
  touch "$W/install-fail-k8sosquery"; frun; want_rc 1
  want_case $C4 "install k8sosquery" fail; want_case $C3 "install k8sosquery" fail; want_case $C3 "install kubequery" pass
  # per cluster 2: the install, and the bug #7 check (its install fails too, but not with the bug #7 error)
  want_text "FRESH INSTALL: FAILED – 4 check(s)"
}
t "[fail] k8sosquery install fails in both Helm clusters -> every failure reported (4: install + bug #7 check per cluster), exit 1" "$R" test_exit_worst

# ===================================================================== ABORT ===

test_abort() {
  echo 2 > "$W/slow-helm4"; FRESH_HELM=4
  (cd "$REPO" && FRESH_HELM=4 "$RUN") > "$W/out" 2>&1 & local pid=$!
  local i; for i in $(seq 100); do grep -q "^kind create" "$W/calls.log" 2>/dev/null && break; sleep 0.1; done
  sleep 0.5; kill -TERM "$pid"
  for i in $(seq 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  kill -0 "$pid" 2>/dev/null && { kill -9 "$pid"; fail_if "run did not stop within 10 s of the abort"; }
  wait "$pid"; RC=$?; OUT=$(cat "$W/out")
  want_rc 1; want_text "ABORTED"; want_case $S "run finished" fail
  want_call "kind delete cluster --name helm-e2-t1-130-h4"; want_no_clusters; want_no_work
}
t "[abort] Jenkins Abort (TERM) during the installs -> this run's cluster deleted, work files removed, 'run finished' FAILS, exit 1" \
  "start $R, press Abort in Jenkins" test_abort

# ================================================================= SUMMARY ===
echo
echo "Fresh-install tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
