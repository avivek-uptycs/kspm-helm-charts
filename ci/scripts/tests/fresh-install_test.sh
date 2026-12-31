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
  export FRESH_WAIT_SECONDS=3 FRESH_SETTLE_SECONDS=0 FRESH_NS_WAIT_SECONDS=2 FRESH_POLL_SECONDS=0.1 FRESH_NG_WAIT_SECONDS=1 FRESH_NG_HOLD_SECONDS=0 FRESH_NG_CTL_AGE_SECONDS=0 FRESH_NG_CTL_WAIT_SECONDS=1 FRESH_TAGS_WAIT_SECONDS=1
  unset FRESH_K8S FRESH_HELM FRESH_KEEP FRESH_NODEGROUPS FRESH_PRELOAD_IMAGES KIND_PRELOAD BUILD_NUMBER KIND_URL KIND_SHA256 FRESH_OSQUERY_IMAGE FRESH_KUBEQUERY_IMAGE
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
# want_no_install <text>: no REAL helm install/upgrade contains it (C1b renders and dry-runs every case first – those don't count)
want_no_install() { ! grep -qF -- "$1" <<<"$(grep -E '^tool helm4? (install|upgrade) ' <<<"$(calls)" | grep -v -- '--dry-run=server')" || ERR+="  - no real install/upgrade may include: '$1'"$'\n'; }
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
P1="protect: install with Protect and both admission controllers"
P2="protect: webhooks, Services, TLS Secret and Gatekeeper CRD created"
P3="protect: cluster not blocked while the webhooks cannot answer"
P4="known bug #14: helm upgrade keeps the chart's own Gatekeeper CRD"
P5="protect: uninstall removes webhooks, Services and namespace"
P6="protect: customer's own Gatekeeper CRD kept on install and upgrade"
B1="behaviour: osquery got the chart's CA, enroll secret, flags and tags on the node"
B2="known bug #16: the proxy setting reaches osquery"
B3="behaviour: osqueryd runs with every file it is given"
B4="behaviour: kubequery uses the chart's CA"
B5="behaviour: kubequery may read everything, write only its own objects, delete nothing"
B6="known bug #15: image tag without a version -> the CA reaches the node"
B7="behaviour: tags added with helm upgrade reach the node"
B8="behaviour: tags removed with helm upgrade are removed from the node"
CN=fresh.k8s1-30-nodegroups
G0="node groups: 3-node cluster created (node-type medium, xlarge)"
G1="node groups: install k8sosquery with two node groups"
G2="node groups: one osquery pod per node, from its group's DaemonSet, with the group's resources"
G3="node groups: each node gets its group's tags"
G4A="node groups: a node that changes group is handed to the new group's DaemonSet (old pod deleted, one new pod made for that node)"
G4="node groups: a node that changes group gets the new group's pod (Kubernetes moves it, no upgrade)"
G5="update strategy RollingUpdate: helm upgrade replaces every osquery pod"
G6="update strategy OnDelete: helm upgrade keeps the pods, a deleted pod comes back new"
G7="node groups: upgrade to disableDefault with a catch-all group, and back"
G8="node groups: never two osquery pods running on one node (every pod change watched)"
NGC=("$G0" "$G1" "$G2" "$G3" "$G4A" "$G4" "$G5" "$G6" "$G7" "$G8")
PSET="--set uptycsProtectDisabled=false --set admissionControllerParameters.disable_image_admission_controller=false --set admissionControllerParameters.disable_gatekeeper_controller=false"
R="ci/scripts/fresh-install.sh"

# =================================================================== NORMAL ===

test_ok() {
  frun; want_rc 0
  want_counts 62 0 10
  for c in "${NGC[@]}"; do want_case "$CN" "$c" pass; done
  want_case $S "preflight: Docker, tool image, kind, charts" pass; want_case $S "fake certificate made" pass
  local C c
  for C in $C4 $C3; do
    want_case "$C" "$P1" pass; want_case "$C" "$P2" pass; want_case "$C" "$P3" pass; want_case "$C" "$P4" skip
    want_case "$C" "$P5" pass; want_case "$C" "$P6" pass
    want_case "$C" "cluster created" pass
    for c in k8sosquery kubequery; do want_case "$C" "install $c" pass; want_case "$C" "$c: pods Running" pass; done
    want_case "$C" "kubequery: CRDs and ComplianceRules" pass; want_case "$C" "cluster health" pass; want_case "$C" "uninstall" pass
    want_case "$C" "known bug #7 k8sosquery: install into an existing namespace" skip
    want_case "$C" "known bug #7 kubequery: install into an existing namespace" skip
    want_case "$C" "$B1" pass; want_case "$C" "$B2" skip; want_case "$C" "$B3" pass
    want_case "$C" "$B4" pass; want_case "$C" "$B5" pass; want_case "$C" "$B6" skip
    want_case "$C" "$B7" pass; want_case "$C" "$B8" pass
  done
  want_msg $C4 "$B2" "KNOWN BUG #16"; want_msg $C4 "$B6" "KNOWN BUG #15"
  want_msg $C4 "known bug #7 k8sosquery: install into an existing namespace" "KNOWN BUG #7"
  want_call "kind create cluster --name helm-e2-t1-130-h4 --image kindest/node:v1.30.10@sha256:4de75d0e82481ea846c0ed1de86328d821c1e6a6a91ac37bf804e5313670e507"
  want_call "kind create cluster --name helm-e2-t1-130-h3"
  want_call "tool helm4 install kubequery charts/kubequery -n default"; want_call "tool helm install kubequery charts/kubequery -n default"
  want_call "kind delete cluster --name helm-e2-t1-130-h4"; want_call "kind delete cluster --name helm-e2-t1-130-h3"
  want_msg $C4 "$P4" "KNOWN BUG #14"
  want_text "FRESH INSTALL: PASSED (10 known-bug checks skipped)"
  want_no_clusters; want_no_work
}
t "[normal] defaults: Kubernetes 1.30 x Helm 4 and 3 -> 2 NEW clusters, every check passes, Protect + behaviour checks pass, bugs #7 #14 #15 #16 skipped as KNOWN BUG, clusters + work files deleted, exit 0" \
  "$R" test_ok

test_order() {
  frun; want_rc 0
  local got; got=$(calls | grep -E '^kind (create|delete)' | awk '{print $2, $5}' | paste -sd'|')
  [ "$got" = "create helm-e2-t1-130-h4|delete helm-e2-t1-130-h4|create helm-e2-t1-130-h3|delete helm-e2-t1-130-h3|create helm-e2-t1-130-ng|delete helm-e2-t1-130-ng" ] \
    || fail_if "each cluster must be deleted before the next is made (only one at a time on the agent), got: $got"
  # helm 4 cluster sees only helm4, helm 3 cluster only helm
  # (no "awk | grep -q": with pipefail an early grep exit makes the pipeline fail and hides the finding)
  local wrong; wrong=$(awk '/^kind create/ {c=$5} /^tool helm4 (install|upgrade)/ && c ~ /h3$/ {print "helm4 on " c} /^tool helm (install|upgrade)/ && c ~ /h4$/ {print "helm on " c}' "$W/calls.log")
  [ -z "$wrong" ] || fail_if "wrong Helm on a cluster: $(printf '%s' "$wrong" | sort -u | paste -sd' ')"
}
t "[normal] one cluster at a time (created, used, deleted, then the next); Helm 4 cluster uses helm4 only, Helm 3 cluster helm only" "$R" test_order

test_full() {
  FRESH_K8S="1.29 1.30 1.33" FRESH_HELM=4 frun; want_rc 0
  want_counts 106 0 15
  want_call "--name helm-e2-t1-129-h4 --image kindest/node:v1.29.14@sha256:8703bd94ee24e51b778d5556ae310c6c0fa67d761fae6379c8e0bb480e6fea29"
  want_call "--name helm-e2-t1-130-h4 --image kindest/node:v1.30.10@sha256:4de75d0e82481ea846c0ed1de86328d821c1e6a6a91ac37bf804e5313670e507"
  want_call "--name helm-e2-t1-133-h4 --image kindest/node:v1.33.0@sha256:02f73d6ae3f11ad5d543f16736a2cb2a63a300ad60e81dac22099b0b04784a4e"
  want_case fresh.k8s1-33-helm4 "cluster created" pass; want_no_call "helm install"; want_no_clusters
}
t "[normal] FRESH_K8S='1.29 1.30 1.33' FRESH_HELM=4 -> 3 clusters with the pinned node images (digests), 68 cases" \
  "FRESH_K8S='1.29 1.30 1.33' FRESH_HELM=4 $R" test_full

test_fake_values() {
  FRESH_HELM=4 FRESH_KEEP=1 frun; want_rc 0
  want_call "tool helm4 install k8sosquery charts/k8sosquery -n default --set daemonset.containers.image_name=$OSQ --set-file secrets.nginx_secret=$W/work/fake-ca.pem --set configmap.data.tags=helm-e2/fresh\\,team/qa --set configmap.data.local_proxy=helm-e2-proxy.invalid:3128"
  want_call "--set deployment.spec.containers.image_name=uptycs/uptycs-kubequery:5.2.6 --set deployment.spec.hostname=helm-e2 --set-file secrets.nginx_secret=$W/work/fake-ca.pem"
  grep -q "BEGIN CERTIFICATE" "$W/work/fake-ca.pem" 2>/dev/null || fail_if "fake-ca.pem must hold the PEM made by helm template"
  grep -q "^    " "$W/work/fake-ca.pem" && fail_if "fake-ca.pem lines must not keep the YAML indent"
  want_call "tool helm template $W/work/fakeca"
}
t "[normal] fake values: public images, hostname, fresh fake CA (helm genCA, no openssl) passed with --set-file to both charts, osquery tags + proxy" "$R (FRESH_KEEP=1 keeps .fresh-install/)" test_fake_values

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

test_uninstall_fail() { touch "$W/uninstall-fail"; FRESH_HELM=4 frun; want_rc 1; want_case $C4 "uninstall" fail; want_msg $C4 "uninstall" "fake failure"; want_no_clusters
  want_case $C4 "$B6" skip; want_no_install "helm-e2-unversioned"; }
t "[fail] helm uninstall fails -> 'uninstall' FAILS, cluster still deleted, #15 skipped (osquery still installed)" "$R" test_uninstall_fail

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
  grep -qE '^(uptycs|kubequery)$' <<<"$(ls "$W/c/helm-e2-t1-130-h4/ns")" && fail_if "bug #7 check must delete the namespaces it created"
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

# ========================================================= PROTECT (E4) ===
# Fake cluster: the Protect install creates webhooks/Services/Secret and the Gatekeeper CRD (owner kubequery) unless
# it is already there; helm upgrade deletes the chart's own CRD and its ConstraintTemplates (bug #14) unless switched.

test_p_flow() {
  FRESH_HELM=4 frun; want_rc 0
  want_call "tool helm4 install kubequery charts/kubequery -n default --set deployment.spec.containers.image_name=uptycs/uptycs-kubequery:5.2.6 --set deployment.spec.hostname=helm-e2 --set-file secrets.nginx_secret=$W/work/fake-ca.pem $PSET"
  want_call "tool kubectl get validatingwebhookconfiguration kubequery-webhook -o jsonpath={.webhooks[*].failurePolicy}"
  want_call "tool kubectl get validatingwebhookconfiguration kubequery-webhook-gatekeeper"
  want_call "tool kubectl -n kubequery get service kubequery-webhook-gatekeeper"; want_call "tool kubectl -n kubequery get secret webhook-server-tls"
  want_call "tool kubectl -n helm-e4-probe run helm-e4-probe --image=registry.k8s.io/pause:3.10 --restart=Never"
  want_call "tool kubectl delete namespace helm-e4-probe --wait=false"
  want_call "tool kubectl apply -f $W/work/ct.yaml"; want_call "tool helm4 upgrade kubequery charts/kubequery -n default --reuse-values"
  want_call "tool helm template x charts/kubequery"; want_call "tool kubectl apply -f $W/work/gk-crd.yaml"
  # order: main uninstall -> Protect block -> bug #7; the Protect install only after namespace kubequery is gone
  # the ConstraintTemplate exists BEFORE each upgrade (else bug #14 would not show that customer policies are lost)
  local got; got=$(grep -v -- '--dry-run=server' "$W/calls.log" | grep -E "^tool helm4 (install|uninstall|upgrade) kubequery|^tool kubectl create namespace kubequery|^tool kubectl apply -f .*/(ct|gk-crd)\.yaml" \
    | sed -E 's/^tool (helm4|kubectl) //; s/ charts.*| -n default.*//; s#apply -f .*/#apply #' | paste -sd'|')
  [ "$got" = "install kubequery|uninstall kubequery|install kubequery|apply ct.yaml|upgrade kubequery|uninstall kubequery|apply gk-crd.yaml|apply ct.yaml|install kubequery|upgrade kubequery|uninstall kubequery|create namespace kubequery|install kubequery" ] \
    || fail_if "order must be: install, uninstall, Protect install, ConstraintTemplate, upgrade, uninstall, customer CRD + ConstraintTemplate, install, upgrade, uninstall, bug #7 – got: $got"
  grep -q "fake Protect\|INSTALLATION FAILED" "$W/out" && fail_if "no install may fail in the normal flow"
}
t "[protect] normal flow: Protect install with both admission controllers, webhooks + policy + Services + Secret checked, probe pod, ConstraintTemplate, upgrade, uninstall, customer-CRD round, then bug #7" "$R" test_p_flow

test_p_install_fail() {
  touch "$W/protect-install-fail"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P1" fail; want_msg $C4 "$P1" "fake Protect failure"
  for p in "$P2" "$P3" "$P4" "$P5" "$P6"; do want_case $C4 "$p" skip; done
  want_case $C4 "known bug #7 kubequery: install into an existing namespace" skip; want_no_call "helm4 upgrade kubequery"
}
t "[protect] install with Protect fails -> FAILS with helm's error, the other Protect checks skipped, bug #7 still checked" "$R" test_p_install_fail

test_p_webhook_missing() {
  touch "$W/webhook-missing-kubequery-webhook-gatekeeper"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P2" fail; want_msg $C4 "$P2" "ValidatingWebhookConfiguration/kubequery-webhook-gatekeeper"
  want_case $C4 "$P3" pass
}
t "[protect] Gatekeeper webhook not created -> 'webhooks …' FAILS, names it" "$R" test_p_webhook_missing

test_p_policy() {
  echo Fail > "$W/webhook-policy"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P2" fail; want_msg $C4 "$P2" "kubequery-webhook (failurePolicy 'Fail')"; want_msg $C4 "$P2" "would block the customer's cluster"
}
t "[protect] webhooks with failurePolicy Fail -> FAILS (kubequery down would block every customer deployment)" "$R" test_p_policy

test_p_no_crd() {
  touch "$W/no-gk-crd"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P2" fail; want_msg $C4 "$P2" "CRD/constrainttemplates.templates.gatekeeper.sh (owned by release kubequery; got 'absent')"
  want_case $C4 "$P4" fail; want_msg $C4 "$P4" "could not create a ConstraintTemplate"
}
t "[protect] Gatekeeper CRD not created -> 'webhooks …' FAILS, bug #14 check FAILS (not hidden as the known bug)" "$R" test_p_no_crd

test_p_blocked() {
  touch "$W/cluster-blocked"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P3" fail; want_msg $C4 "$P3" "REJECTED"; want_msg $C4 "$P3" "no endpoints available"
  want_call "tool kubectl delete namespace helm-e4-probe --wait=false"
}
t "[protect] normal pod rejected while the webhooks cannot answer -> FAILS with the API error, probe namespace still removed" "$R" test_p_blocked

test_p_bug14_fixed() {
  touch "$W/bug14-fixed"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P4" fail; want_msg $C4 "$P4" "bug #14 looks FIXED"; want_case $C4 "$P6" pass
}
t "[known-bug] bug #14 fixed (CRD + ConstraintTemplate survive the upgrade) -> FAILS on purpose: make it a normal check, update DECISIONS" "$R" test_p_bug14_fixed

test_p_bug14_other() {
  touch "$W/bug14-other"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P4" fail; want_msg $C4 "$P4" "neither the known bug #14 nor fixed"; want_msg $C4 "$P4" "ConstraintTemplate LOST"
}
t "[known-bug] upgrade keeps the CRD but loses the ConstraintTemplate -> FAILS (another bug, not hidden as #14)" "$R" test_p_bug14_other

test_p_upgrade_fail() {
  touch "$W/upgrade-fail"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P4" fail; want_msg $C4 "$P4" "upgrade (same chart, same values) failed"; want_msg $C4 "$P4" "fake upgrade failure"
  want_case $C4 "$P5" pass; want_case $C4 "$P6" fail; want_msg $C4 "$P6" "upgrade with the customer's Gatekeeper CRD failed"
}
t "[protect] helm upgrade fails -> bug #14 check and customer-CRD check FAIL with helm's error, uninstall still checked" "$R" test_p_upgrade_fail

test_p_webhook_left() {
  touch "$W/webhook-left"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P5" fail; want_msg $C4 "$P5" "ValidatingWebhookConfiguration/kubequery-webhook"; want_msg $C4 "$P5" "leftover webhook"
  want_case $C4 "$P6" skip
}
t "[protect] uninstall leaves the webhooks -> FAILS (they keep intercepting the customer's objects), customer-CRD check skipped" "$R" test_p_webhook_left

test_p_taken() {
  touch "$W/customer-crd-taken"; FRESH_HELM=4 frun; want_rc 1          # with bug #14 the next upgrade then deletes it
  want_case $C4 "$P6" fail; want_msg $C4 "$P6" "customer's CRD is DELETED"
  touch "$W/bug14-fixed"; FRESH_HELM=4 frun; want_rc 1                  # without bug #14 it stays taken over
  want_case $C4 "$P6" fail; want_msg $C4 "$P6" "owned by 'kubequery'"; want_msg $C4 "$P6" "must never take over"
}
t "[protect] install takes over the customer's Gatekeeper CRD -> FAILS: 'DELETED' (bug #14 upgrade) or 'owned by kubequery' (an uninstall would delete the customer's Gatekeeper)" "$R" test_p_taken

test_p_deleted() {
  touch "$W/customer-crd-deleted"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P6" fail; want_msg $C4 "$P6" "customer's CRD is DELETED"; want_msg $C4 "$P6" "ConstraintTemplate LOST"
}
t "[protect] upgrade deletes the customer's Gatekeeper CRD -> FAILS, says CRD deleted and template lost" "$R" test_p_deleted

test_p_ct_fail() {
  touch "$W/ct-apply-fail"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P4" fail; want_msg $C4 "$P4" "could not create a ConstraintTemplate"
  want_case $C4 "$P6" fail; want_msg $C4 "$P6" "could not set up the customer's Gatekeeper CRD"
}
t "[protect] ConstraintTemplate cannot be created -> both CRD checks FAIL with the error (no false known bug)" "$R" test_p_ct_fail

test_p_crd_left() {
  touch "$W/bug14-fixed" "$W/gk-crd-kept"; FRESH_HELM=4 frun
  want_call "tool kubectl delete crd constrainttemplates.templates.gatekeeper.sh --wait=true"; want_case $C4 "$P6" pass
}
t "[edge] chart's own Gatekeeper CRD still there after the uninstall (a fix with 'keep') -> deleted before the customer-CRD round, which passes" "$R" test_p_crd_left

test_p_skip_uninstall() {
  touch "$W/uninstall-fail"; FRESH_HELM=4 frun; want_rc 1
  for p in "$P1" "$P2" "$P3" "$P4" "$P5" "$P6"; do want_case $C4 "$p" skip; done
  want_msg $C4 "$P1" "not installed and uninstalled cleanly"; grep -q "uptycsProtectDisabled=false" <<<"$(grep -v '^tool helm template ' <<<"$(calls)")" && fail_if "no Protect install (not even its dry-run) on an unclean cluster"
}
t "[protect] first uninstall failed -> every Protect check skipped (no Protect install on an unclean cluster)" "$R" test_p_skip_uninstall

test_p_skip_kq() {
  touch "$W/install-fail-kubequery"; FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$P1" skip; want_case $C4 "$P6" skip
}
t "[protect] kubequery install failed earlier -> Protect checks skipped" "$R" test_p_skip_kq

test_p_ns_slow() {
  echo 4 > "$W/ns-slow"; FRESH_HELM=4 frun; want_rc 0
  want_case $C4 "uninstall" pass; want_case $C4 "$P1" pass; want_case $C4 "$P5" pass; want_case $C4 "$P6" pass
  grep -q "being terminated" "$W/out" && fail_if "an install ran while namespace kubequery was still Terminating"
}
t "[edge] namespace kubequery Terminating for a while after each uninstall -> every next install waits until it is gone, all pass" "$R" test_p_ns_slow

# ================================================================ BEHAVIOUR (step 15) ===
# Each situation: one switch in the fake cluster; Helm 4 only (one cluster) to keep it short.
beh() { FRESH_HELM=4 frun; }
test_b_flow() {
  beh; want_rc 0
  want_call "docker exec helm-e2-t1-130-h4-control-plane cat /opt/uptycs/osquery/etc/ca.crt"
  want_call "tool kubectl -n uptycs get secret nginx-secret -o jsonpath={.data.ca\.crt}"
  want_call "docker exec helm-e2-t1-130-h4-control-plane ps -eo args"
  want_call "docker exec helm-e2-t1-130-h4-control-plane test -s /opt/uptycs/osquery/etc/ca.crt"
  want_call "tool kubectl -n kubequery exec deploy/kubequery -- cat /opt/uptycs/etc/nginx/ca.crt"
  want_call "tool kubectl create -f $W/work/sar.json -o jsonpath={.status.allowed}"
  want_call "docker exec helm-e2-t1-130-h4-control-plane rm -rf /opt/uptycs/osquery"
  want_call "docker exec helm-e2-t1-130-h4-control-plane ctr -n k8s.io images tag --force docker.io/$OSQ docker.io/uptycs/k8sosquery:helm-e2-unversioned"
  want_call "--set daemonset.containers.image_name=uptycs/k8sosquery:helm-e2-unversioned"
  # order: behaviour while running, before the uninstall; #15 after the uninstall and before Protect; node wiped first
  local got; got=$(grep -v -e '^tool helm template ' -e '--dry-run=server' "$W/calls.log" | grep -nE "ps -eo args|^tool helm4 uninstall k8sosquery|rm -rf /opt/uptycs/osquery|helm-e2-unversioned$|uptycsProtectDisabled=false" | head -7 | sed -E 's/^[0-9]+://; s/^(docker exec [^ ]+ |tool )//' | cut -c1-40 | paste -sd'|')
  [ "$got" = "ps -eo args|helm4 uninstall k8sosquery -n default|rm -rf /opt/uptycs/osquery|ctr -n k8s.io images tag --force docker.|helm4 install k8sosquery charts/k8sosque|helm4 uninstall k8sosquery -n default|helm4 install kubequery charts/kubequery" ] \
    || fail_if "order must be: osqueryd checked while running, uninstall, node wiped, unversioned tag, unversioned install, its uninstall, then Protect – got: $got"
}
t "[behaviour] normal flow: node files read and compared with the cluster's Secret/ConfigMap, osqueryd + files, kubequery CA + can-i, then (after uninstall) node wiped, unversioned tag, #15 check, then Protect" "FRESH_HELM=4 $R" test_b_flow

test_b_ca_wrong() { touch "$W/node-ca-wrong"; beh; want_rc 1; want_case $C4 "$B1" fail; want_msg $C4 "$B1" "ca.crt DIFFERENT on the node"; }
t "[behaviour] node ca.crt differs from the chart's nginx-secret -> FAILS, says DIFFERENT" "$R" test_b_ca_wrong
test_b_flags() { touch "$W/node-flags-missing"; beh; want_rc 1; want_case $C4 "$B1" fail; want_msg $C4 "$B1" "osquery.flags MISSING on the node"; want_msg $C4 "$B1" "osquery start script:"; }
t "[behaviour] osquery.flags not copied to the node -> FAILS, says MISSING, shows the start script log" "$R" test_b_flags
test_b_tags() { touch "$W/tags-lost"; beh; want_rc 1; want_case $C4 "$B1" fail; want_msg $C4 "$B1" "tags on the node '' (want: helm-e2=fresh team=qa)"; }
t "[behaviour] tags do not reach the node -> FAILS with both values" "$R" test_b_tags
test_b_swdir() { touch "$W/no-swdir"; beh; want_rc 1; want_case $C4 "$B1" fail; want_case $C4 "$B2" fail; want_case $C4 "$B3" fail; want_case $C4 "$B6" fail; want_msg $C4 "$B1" "SOFTWARE_DIR"; }
t "[behaviour] DaemonSet has no SOFTWARE_DIR -> the 3 osquery checks and #15 FAIL (folder unknown), nothing guessed" "$R" test_b_swdir
test_b16_fixed() { touch "$W/bug16-fixed"; beh; want_rc 1; want_case $C4 "$B2" fail; want_msg $C4 "$B2" "bug #16 looks FIXED"; want_case $C4 "$B1" pass; }
t "[known-bug] bug #16 fixed (osquery uses the proxy) -> FAILS on purpose: make it a normal check, update DECISIONS + pr-18 test" "$R" test_b16_fixed
test_b16_other() { touch "$W/proxy-other"; beh; want_rc 1; want_case $C4 "$B2" fail; want_msg $C4 "$B2" "neither the known bug #16 nor fixed"; }
t "[known-bug] osquery uses ANOTHER proxy than the one set -> FAILS (not hidden as #16)" "$R" test_b16_other
test_b_ca_empty() { touch "$W/osq-ca-empty"; beh; want_rc 1; want_case $C4 "$B1" fail; want_msg $C4 "$B1" "holds no certificate"; }
t "[behaviour] chart's CA empty (and so the node's) -> FAILS: empty = empty is not a match" "$R" test_b_ca_empty
test_b16_nocm() { touch "$W/proxy-not-in-cm"; beh; want_rc 1; want_case $C4 "$B2" fail; want_msg $C4 "$B2" "neither the known bug #16 nor fixed"; }
t "[known-bug] proxy empty on the node because the chart did not deliver it at all -> FAILS (not the #16 signature)" "$R" test_b16_nocm
test_b16_both() { touch "$W/proxy-both"; beh; want_rc 1; want_case $C4 "$B2" fail; want_msg $C4 "$B2" "neither the known bug #16 nor fixed"; }
t "[known-bug] ConfigMap holds the proxy as osquery.proxy too, but osquery still has none -> FAILS (another problem, not #16)" "$R" test_b16_both
test_b_osqd_gone() { touch "$W/osqueryd-gone"; beh; want_rc 1; want_case $C4 "$B3" fail; want_msg $C4 "$B3" "no osqueryd process"; }
t "[behaviour] no osqueryd process on the node (pod Running anyway) -> FAILS" "$R" test_b_osqd_gone
test_b_certs_flag() { touch "$W/osqueryd-no-certs"; beh; want_rc 1; want_case $C4 "$B3" fail; want_msg $C4 "$B3" "--tls_server_certs not given"; }
t "[behaviour] osqueryd started without --tls_server_certs -> FAILS" "$R" test_b_certs_flag
test_b_restarts() { touch "$W/restarts"; beh; want_rc 1; want_case $C4 "$B3" fail; want_msg $C4 "$B3" "container restarts: '3'"; }
t "[behaviour] osquery container restarted (crash between polls) -> FAILS with the count" "$R" test_b_restarts
test_b_file_gone() {   # the file osqueryd names is missing: ca.crt not copied (what bug #15 does) on the normal tag
  touch "$W/node-ca-wrong"; beh; want_case $C4 "$B3" pass   # wrong content but present: B3 checks presence only
  rm -f "$W/node-ca-wrong"; touch "$W/bug15-fixed" "$W/unversioned-fail"; beh; want_case $C4 "$B6" fail; want_msg $C4 "$B6" "install with the unversioned tag failed"
}
t "[behaviour] B3 checks presence (wrong content is B1's job); unversioned install fails -> #15 FAILS with helm's error" "$R" test_b_file_gone
test_b_kq_ca() { touch "$W/kq-ca-baked"; beh; want_rc 1; want_case $C4 "$B4" fail; want_msg $C4 "$B4" "not the chart's nginx-secret"; }
t "[behaviour] kubequery uses its image's own CA, not the chart's -> FAILS" "$R" test_b_kq_ca
test_b_kq_tls() { touch "$W/kq-no-tls"; beh; want_rc 1; want_case $C4 "$B4" fail; want_msg $C4 "$B4" "name no --tls_server_certs"; }
t "[behaviour] kubequery flags without --tls_server_certs -> FAILS" "$R" test_b_kq_tls
test_b_rbac() {
  printf '%s\n' "delete - pods default" "list - pods -" > "$W/rbac-flip"; beh; want_rc 1; want_case $C4 "$B5" fail
  want_msg $C4 "$B5" "delete - pods default (verb group resource namespace): want no, got 'yes'"
  want_msg $C4 "$B5" "list - pods - (verb group resource namespace): want yes, got 'no'"
}
t "[behaviour] kubequery may delete pods and may not list pods -> FAILS, names both rights" "$R" test_b_rbac
test_b15_fixed() { touch "$W/bug15-fixed"; beh; want_rc 1; want_case $C4 "$B6" fail; want_msg $C4 "$B6" "bug #15 looks FIXED"; }
t "[known-bug] bug #15 fixed (CA reaches the node with an unversioned tag) -> FAILS on purpose: make it a normal check, update DECISIONS + Q8" "$R" test_b15_fixed
test_b15_other() { touch "$W/bug15-other"; beh; want_rc 1; want_case $C4 "$B6" fail; want_msg $C4 "$B6" "neither the known bug #15 nor fixed"; }
t "[known-bug] unversioned: CA missing but WITHOUT the known copy error -> FAILS (not hidden as #15)" "$R" test_b15_other
# Regression (2026-12-21): "osq_logs | grep -qF" under pipefail – grep -q stops at the copy error, kubectl logs gets a
# broken pipe, the elif is false and #15 would FAIL as "neither known nor fixed". A log bigger than the pipe buffer makes
# that certain with the old code.
test_b15_long() { touch "$W/bug15-long-log"; beh; want_rc 0; want_case $C4 "$B6" skip; want_msg $C4 "$B6" "KNOWN BUG #15"; }
t "[known-bug] unversioned: copy error followed by ~200 KB of log -> still skipped as KNOWN BUG #15 (no broken-pipe race)" "$R" test_b15_long
test_b15_tag() { touch "$W/ctr-tag-fail"; beh; want_rc 1; want_case $C4 "$B6" fail; want_msg $C4 "$B6" "could not give the osquery image a tag"; want_no_install "image_name=uptycs/k8sosquery:helm-e2-unversioned"; }
t "[behaviour] image cannot be re-tagged on the node -> #15 FAILS, no install tried" "$R" test_b15_tag
test_b15_notrunning() { touch "$W/unversioned-notrunning"; FRESH_WAIT_SECONDS=1 beh; want_rc 1; want_case $C4 "$B6" fail; want_msg $C4 "$B6" "not Running"; }
t "[behaviour] unversioned osquery pod never runs -> #15 FAILS (no false known bug)" "$R" test_b15_notrunning
test_b_skip() {
  touch "$W/install-fail-k8sosquery"; beh; want_rc 1
  want_case $C4 "$B1" skip; want_case $C4 "$B2" skip; want_case $C4 "$B3" skip; want_case $C4 "$B6" skip; want_case $C4 "$B4" pass
}
t "[behaviour] k8sosquery install fails -> its behaviour checks and #15 skipped, kubequery's still run" "$R" test_b_skip
test_b_notrunning() {
  printf 'uptycs-osquery-x   0/1   ImagePullBackOff   0   4m\n' > "$W/pods-k8sosquery"; FRESH_WAIT_SECONDS=1 FRESH_SETTLE_SECONDS=0 beh; want_rc 1
  want_case $C4 "k8sosquery: pods Running" fail; want_case $C4 "uninstall" pass
  want_case $C4 "$B1" skip; want_case $C4 "$B6" skip; want_msg $C4 "$B6" "was not running"; want_no_install "helm-e2-unversioned"
}
t "[behaviour] osquery pod never runs (e.g. image cannot be pulled) but uninstall is clean -> behaviour checks AND #15 skipped, not a false failure" "$R" test_b_notrunning
test_b_ref() {
  FRESH_OSQUERY_IMAGE=myreg.local:5000/team/osq:5.23.1.31 beh
  want_call "ctr -n k8s.io images tag --force myreg.local:5000/team/osq:5.23.1.31 myreg.local:5000/team/osq:helm-e2-unversioned"
  want_call "--set daemonset.containers.image_name=myreg.local:5000/team/osq:helm-e2-unversioned"
}
t "[edge] FRESH_OSQUERY_IMAGE from a registry with a port -> re-tagged under its own name (no docker.io/), port kept" "FRESH_OSQUERY_IMAGE=... $R" test_b_ref

# ============================================================ NODE GROUPS (step 15 piece 2) ===
NGR="FRESH_HELM=4 FRESH_KEEP=1 ci/scripts/fresh-install.sh   (look at cluster helm-e2-…-ng: kubectl -n uptycs get pods -o wide)"
ng_rest_skip() {   # ng_rest_skip <first case index> <reason part>: every node-group case from there on is skipped
  local i; for i in $(seq "$1" 8); do want_case $CN "${NGC[$i]}" skip; want_msg $CN "${NGC[$i]}" "$2"; done
}

test_ng_flow() {
  FRESH_HELM=4 frun; want_rc 0
  for c in "${NGC[@]}"; do want_case $CN "$c" pass; done
  want_call "kind create cluster --name helm-e2-t1-130-ng --image kindest/node:v1.30.10@sha256:4de75d0e82481ea846c0ed1de86328d821c1e6a6a91ac37bf804e5313670e507 --config $W/work/kind-ng.yaml"
  want_call "tool kubectl -n uptycs get pods --watch --output-watch-events -o jsonpath={.type}|{.object.metadata.name}|{.object.spec.nodeName}|{.object.status.phase}|{.object.metadata.deletionTimestamp}"
  want_call "docker rm -f helm-e2-t1-130-ng-watch"; want_call "kind delete cluster --name helm-e2-t1-130-ng"
  # the steps, in order: install, relabel x3, RollingUpdate, OnDelete (switch, upgrade, delete a pod), disableDefault on/off
  local got; got=$(calls | grep -v -- '--dry-run=server' | sed -n 's/^tool helm4 \(install\|upgrade\) k8sosquery charts\/k8sosquery -n default -f [^ ]*ng-values.yaml .*/\1/p; s/^tool kubectl label node helm-e2-t1-130-ng-worker \([^ ]*\).*/label \1/p; s/^tool kubectl -n uptycs delete pod\/\(uptycs-osquery-[a-z]*\)-.*/delete \1/p; s/^docker rm -f .*-watch$/watch stopped/p' | paste -sd',')
  [ "$got" = "install,label node-type=large,label node-type-,label node-type=medium,upgrade,upgrade,upgrade,delete uptycs-osquery-large,upgrade,upgrade,watch stopped" ] \
    || fail_if "node-group steps in the wrong order: $got"
  [ -z "$(calls | awk '/^kind create cluster --name helm-e2-t1-130-ng/ {ng=1} ng && /^tool helm (install|upgrade)/')" ] || fail_if "the node-group cluster must use helm4 only"
  want_no_clusters; want_no_work
}
t "[nodegroups] normal flow: 3-node cluster with labels, watch started, install, placement + resources, tags, relabel x3, RollingUpdate, OnDelete + delete a pod, disableDefault on/off, watch stopped, cluster deleted" "$NGR" test_ng_flow

test_ng_values() {
  FRESH_HELM=4 FRESH_KEEP=1 frun; want_rc 0
  local k=$W/work/kind-ng.yaml v=$W/work/ng-values.yaml
  grep -q "labels: {node-type: medium}" "$k" && grep -q "labels: {node-type: xlarge}" "$k" && [ "$(grep -c 'role: worker' "$k")" = 2 ] \
    || fail_if "kind config must have 2 workers labelled node-type medium and xlarge: $(cat "$k" 2>/dev/null | paste -sd' ')"
  for want in "image_name: $OSQ" 'helm-e2/rev: "5"' "nodeSelector: {node-type: medium}" "nodeSelector: {node-type: [large, xlarge]}" \
      "resources: {limits: {cpu: 500m, memory: 500Mi}}" "resources: {limits: {cpu: 900m, memory: 900Mi}}" "configmap: {tags: team/large-nodes}" \
      'tags: "helm-e2/fresh,team/qa"' "disableDefault: false" "type: RollingUpdate, rollingUpdate: {maxUnavailable: 1}"; do
    grep -qF -- "$want" "$v" || fail_if "last node-group values must contain: $want"
  done
  ! grep -q catchall "$v" || fail_if "last values (disableDefault back off) must not have the catch-all group"
  # the values really render with the chart (the fake does not render)
  local r; r=$(helm template k8sosquery charts/k8sosquery -f "$v" 2>&1) || fail_if "chart does not render the node-group values: $(tail -3 <<<"$r")"
  grep -q "name: uptycs-osquery-large" <<<"$r" && grep -q "name: uptycs-osquery-medium" <<<"$r" || fail_if "rendered chart lacks the group DaemonSets"
  local ng_values_catch; ng_values_catch=$(cd "$REPO" && bash -c 'source <(sed -n "/^ng_values() {/,/^}/p" ci/scripts/fresh-install.sh); OSQ_IMAGE=i TAGS_FAKE=a/b NG_TAGS_LARGE=t/l; ng_values 4 OnDelete true 1')
  r=$(helm template k8sosquery charts/k8sosquery -f <(echo "$ng_values_catch") 2>&1) || fail_if "chart does not render disableDefault + catch-all + OnDelete: $(tail -3 <<<"$r")"
  local dss; dss=$(awk '/^kind: DaemonSet/ {d=1} d && /^  name:/ {print $2; d=0}' <<<"$r" | sort | paste -sd' ')
  [ "$dss" = "uptycs-osquery-catchall uptycs-osquery-large uptycs-osquery-medium" ] && grep -q "type: OnDelete" <<<"$r" \
    || fail_if "disableDefault + catch-all must render the DaemonSets catchall, large, medium (no default one), strategy OnDelete; got: $dss"
}
t "[nodegroups] fake values: 2 labelled workers, groups medium (value) + large ([large, xlarge], own tags), resources, rev annotation, strategies – and they really render with the chart" "$NGR" test_ng_values

test_ng_helm3() {
  FRESH_HELM=3 frun; want_rc 0
  for c in "${NGC[@]}"; do want_case $CN "$c" pass; done
  want_call "tool helm install k8sosquery charts/k8sosquery -n default -f"; want_no_call "helm4 install"; want_no_call "helm4 upgrade"
}
t "[nodegroups] FRESH_HELM=3 -> the node-group cluster uses helm (no Helm 4 asked for)" "$NGR" test_ng_helm3

test_ng_off() {
  FRESH_NODEGROUPS=0 frun; want_rc 0; want_counts 62 0 20
  for c in "${NGC[@]}"; do want_case $CN "$c" skip; want_msg $CN "$c" "turned off (FRESH_NODEGROUPS=0)"; done
  want_no_call "helm-e2-t1-130-ng"
}
t "[nodegroups] FRESH_NODEGROUPS=0 -> no node-group cluster, its 10 checks reported as skipped (turned off)" "FRESH_NODEGROUPS=0 $R" test_ng_off

test_ng_versions() {
  FRESH_K8S="1.29 1.33" FRESH_HELM=4 frun; want_rc 0
  for c in "${NGC[@]}"; do want_case fresh.k8s1-29-nodegroups "$c" pass; want_case fresh.k8s1-33-nodegroups "$c" pass; done
  want_call "kind create cluster --name helm-e2-t1-129-ng --image kindest/node:v1.29"; want_call "kind create cluster --name helm-e2-t1-133-ng --image kindest/node:v1.33"
}
t "[nodegroups] two Kubernetes versions -> one node-group cluster per version" "$NGR" test_ng_versions

test_ng_kind_fail() {
  touch "$W/ng-kind-fail"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G0" fail; want_msg $CN "$G0" "agent problem, not the chart"; ng_rest_skip 1 "no cluster"; want_case $CN "$G8" skip
  want_call "kind delete cluster --name helm-e2-t1-130-ng"; want_no_call "get pods --watch"; want_no_clusters
}
t "[nodegroups] kind cannot make the 3-node cluster -> FAILS (agent problem), the other 8 skipped, delete still tried" "$NGR" test_ng_kind_fail

test_ng_node_missing() {
  touch "$W/ng-node-missing"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G0" fail; want_msg $CN "$G0" "got 'control-plane= worker=medium'"; want_case $CN "$G1" skip
}
t "[nodegroups] a worker is missing -> 'cluster created' FAILS with the nodes seen, nothing installed" "$NGR" test_ng_node_missing

ng_node_checks() { calls | grep -c "^tool kubectl get nodes -L node-type --no-headers"; }
test_ng_workers_late() {
  echo 3 > "$W/ng-workers-ready-after"; FRESH_NG_WAIT_SECONDS=5 FRESH_HELM=4 frun; want_rc 0
  for c in "${NGC[@]}"; do want_case $CN "$c" pass; done
  [ "$(ng_node_checks)" = 4 ] || fail_if "must check the nodes until the workers are Ready (3 NotReady + 1 Ready = 4 checks), got $(ng_node_checks)"
}
t "[nodegroups] workers NotReady for the first 3 checks (kind --wait only waits for the control-plane, Jenkins #48) -> waits, 'cluster created' PASSES, full flow runs" "$NGR" test_ng_workers_late

test_ng_workers_never() {
  # limit 3 s: SECONDS counts whole seconds, so a 1 s limit can end after one check on a busy machine (flaky)
  touch "$W/ng-workers-notready"; FRESH_NG_WAIT_SECONDS=3 FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G0" fail; want_msg $CN "$G0" "within 3 s"; want_msg $CN "$G0" "got 'control-plane='"
  want_msg $CN "$G0" "NotReady"; ng_rest_skip 1 "no cluster"; want_no_call "-f $W/work/ng-values.yaml"
  [ "$(ng_node_checks)" -ge 2 ] || fail_if "must check the nodes more than once before giving up, got $(ng_node_checks)"
  want_call "kind delete cluster --name helm-e2-t1-130-ng"
}
t "[nodegroups] workers never turn Ready -> 'cluster created' FAILS after FRESH_NG_WAIT_SECONDS with the node list, the other 8 skipped, nothing installed" "$NGR" test_ng_workers_never

test_ng_nodes_ready_at_once() {
  # 3 s, not 1 s: on a busy machine a 1 s limit can end before a second check, and needless waiting stays unnoticed
  FRESH_NG_WAIT_SECONDS=3 FRESH_HELM=4 frun; want_rc 0; want_case $CN "$G0" pass
  [ "$(ng_node_checks)" = 1 ] || fail_if "nodes Ready at the first check -> exactly 1 check, no waiting, got $(ng_node_checks)"
}
t "[nodegroups] all 3 nodes Ready at the first check -> one node check, no extra wait" "$NGR" test_ng_nodes_ready_at_once

test_ng_wrong_version() {
  echo v1.29.14 > "$W/node-version"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G0" fail; want_msg $CN "$G0" "v1.30.10"; want_no_call "-f $W/work/ng-values.yaml"
}
t "[nodegroups] nodes report another Kubernetes version -> 'cluster created' FAILS, nothing installed" "$NGR" test_ng_wrong_version

test_ng_install_fail() {
  touch "$W/ng-install-fail"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G1" fail; want_msg $CN "$G1" "fake node-group failure"; ng_rest_skip 2 "install failed"
  want_case $CN "$G8" skip; want_call "docker rm -f helm-e2-t1-130-ng-watch"; want_no_clusters
}
t "[nodegroups] node-group install fails -> FAILS with helm's error, the rest skipped, watch stopped, cluster deleted" "$NGR" test_ng_install_fail

test_ng_wrong_ds() {
  touch "$W/ng-wrong-ds"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G2" fail; want_msg $CN "$G2" "not every node got exactly one osquery pod from its group's DaemonSet"
  want_msg $CN "$G2" "worker2|uptycs-osquery|"
  want_case $CN "$G3" skip; want_case $CN "$G4A" skip; want_case $CN "$G4" skip; ng_rest_skip 6 "earlier node-group check failed"; want_case $CN "$G8" pass
}
t "[nodegroups] a group node runs the DEFAULT DaemonSet's pod -> placement FAILS (pods shown), later steps skipped, watch still judged" "$NGR" test_ng_wrong_ds

test_ng_two() {
  touch "$W/ng-two"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G2" fail; want_case $CN "$G8" fail; want_msg $CN "$G8" "helm-e2-t1-130-ng-worker2:"
}
t "[nodegroups] a node runs two osquery pods -> placement FAILS and the watch FAILS naming the node" "$NGR" test_ng_two

test_ng_real_tool() {
  unset FRESH_TOOL_RUNNER; FRESH_HELM=4 frun; want_rc 0
  for c in "${NGC[@]}"; do want_case $CN "$c" pass; done
  want_call "docker run --rm --network=host --name helm-e2-t1-130-ng-watch -u"
  [ "$(calls | grep -c '^docker run .*--name ')" = 1 ] || fail_if "only the pod watch may run as a named container, got: $(calls | grep '^docker run .*--name ' | cut -c1-80 | paste -sd'|')"
}
t "[nodegroups] real tool path (docker run): the pod watch is the one named container (docker rm -f <name> stops it), node groups pass" "$NGR" test_ng_real_tool

test_ng_state() {
  local st; for st in "Pending||true" "Running|2026-12-15T10:00:00Z|true" "Running||false"; do
    new_world; echo "$st" > "$W/ng-pod-state"; FRESH_HELM=4 frun; want_rc 1
    [ "$(case_state $CN "$G2")" = fail ] || fail_if "worker2's pod '$st' (phase|deleting|ready): placement must FAIL, got $(case_state $CN "$G2")"
    want_msg $CN "$G2" "worker2|uptycs-osquery-large|"
  done
}
t "[nodegroups] a pod Pending / being deleted / not ready -> not settled, placement FAILS (only Running + not deleting + ready counts)" "$NGR" test_ng_state

test_ng_diag() {
  echo "Running|2026-12-15T13:12:32Z|false" > "$W/ng-pod-state"; touch "$W/ng-proc-stuck"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G2" fail
  local m; for m in "diagnostics:" "-- events in uptycs (last 15):" "FailedKillPod  pod/uptycs-osquery-medium-x" \
      "-- node worker2: osquery containers (crictl ps -a):" "5m  Running  uptycs-osquery" \
      "-- node worker2: osquery processes (STAT D = stuck in the kernel, a kill cannot stop it):" "   4242 Dl        05:00 fuse_wait" \
      "-- node worker2: kubelet (last kill/error lines):" "KillContainer from runtime service failed" \
      "helm-e2-t1-130-ng-worker2 cpu=1.5% mem=300MiB" "MemAvailable: 5000000 kB"; do want_msg $CN "$G2" "$m"; done
  want_text "fuse_wait"   # on the console too, not only on the Test Result page
  want_call "docker exec helm-e2-t1-130-ng-worker2 crictl ps -a --name osquery"
  want_call "docker stats --no-stream --format {{.Name}} cpu={{.CPUPerc}} mem={{.MemUsage}} helm-e2-t1-130-ng-control-plane helm-e2-t1-130-ng-worker helm-e2-t1-130-ng-worker2"
  want_call "tool kubectl -n uptycs get events --sort-by=.lastTimestamp --request-timeout=30s"
  # only the node whose pod did not settle: the settled nodes are not examined
  want_no_call "docker exec helm-e2-t1-130-ng-worker crictl"; want_no_call "docker exec helm-e2-t1-130-ng-control-plane crictl"
  grep -qF -- "-- node worker:" <<<"$(case_msg $CN "$G2")" && fail_if "settled node worker must not get a node section"
  grep -qF "/sbin/init" <<<"$(case_msg $CN "$G2")" && fail_if "the process list must show only osquery processes (and the header), not /sbin/init"
  grep -qx 1 <<<"$(grep -c "^docker exec helm-e2-t1-130-ng-worker2 journalctl -u kubelet --no-pager -n 400$" <<<"$(calls)")" \
    || fail_if "the kubelet log of worker2 must be read exactly once"
  # being deleted but still ready (the #46 pod before it turned not ready): examined too
  new_world; echo "Running|2026-12-15T13:12:32Z|true" > "$W/ng-pod-state"; FRESH_HELM=4 frun; want_rc 1
  want_msg $CN "$G2" "-- node worker2: osquery containers (crictl ps -a):"
}
t "[nodegroups] pods do not settle -> the failure shows events, the stuck node's containers, processes (STAT D), kubelet errors, node CPU/memory" "$NGR" test_ng_diag

test_ng_diag_healthy() {
  echo "Running|2026-12-15T13:12:32Z|false" > "$W/ng-pod-state"; FRESH_HELM=4 frun; want_rc 1
  want_msg $CN "$G2" "   4242 Sl        05:00 futex_wait_queue"; want_msg $CN "$G2" "5m  Exited  uptycs-osquery"
  grep -qF "KillContainer" <<<"$(case_msg $CN "$G2")" && fail_if "no kubelet error line expected when nothing is stuck"
  want_msg $CN "$G2" "(no process left in the pod cgroups)"; want_msg $CN "$G2" "p1  5m  NotReady"; want_msg $CN "$G2" "cgroup2fs"
  grep -qF 'StopPodSandbox for \"p1\" failed' <<<"$(case_msg $CN "$G2")" && fail_if "no containerd error line expected when nothing is stuck"
}
t "[nodegroups] pods do not settle, nothing stuck -> diagnostics show the processes as they are (no false D, no false kubelet error)" "$NGR" test_ng_diag_healthy

test_ng_diag_nonode() {
  touch "$W/ng-relabel-stuck"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G4A" fail; want_msg $CN "$G4A" "diagnostics:"; want_msg $CN "$G4A" "-- kind nodes (docker stats):"; want_case $CN "$G4" skip
  want_no_call "crictl"; grep -qF -- "-- node " <<<"$(case_msg $CN "$G4A")" && fail_if "all pods settled (wrong group only): no node section expected"
  ng_rest_skip 6 "earlier node-group check failed"
}
t "[nodegroups] wrong group but every pod Running + ready -> diagnostics with events and node CPU/memory, no node examined" "$NGR" test_ng_diag_nonode

test_ng_diag_broken() {
  echo "Running|2026-12-15T13:12:32Z|false" > "$W/ng-pod-state"; touch "$W/ng-proc-stuck"
  touch "$W/ng-diag-broken"
  FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G2" fail; want_msg $CN "$G2" "worker2|uptycs-osquery-large|"; want_msg $CN "$G2" "Error response from daemon: container is not running"
  want_case $CN "$G3" skip; want_case $CN "$G8" pass
  local n; n=$(grep -c "Error response from daemon: container is not running" <<<"$(case_msg $CN "$G2")")
  [ "$n" = 10 ] || fail_if "each of the 10 failing diagnostics must show its error (crictl ps, ps, kubelet, crictl pods, containerd, cgroup processes, new processes, stats, host, cgroup version), seen $n"
}
t "[nodegroups] the diagnostics themselves fail (node gone) -> the error is shown, the check still FAILS with the pod list, the run goes on" "$NGR" test_ng_diag_broken

test_ng_diag_hang() {
  echo "Running|2026-12-15T13:12:32Z|false" > "$W/ng-pod-state"; touch "$W/ng-diag-hang"
  FRESH_NG_DIAG_SECONDS=1 FRESH_HELM=4 frun; want_rc 1
  want_msg $CN "$G2" "(no answer within 1 s: exec helm-e2-t1-130-ng-worker2 crictl)"
  want_msg $CN "$G2" "   4242 Sl        05:00 futex_wait_queue"   # the next diagnostics still run
  grep -qF "abc123" <<<"$(case_msg $CN "$G2")" && fail_if "crictl's late answer must not be shown (it was stopped at the limit)"
}
t "[nodegroups] a diagnostic hangs -> stopped at FRESH_NG_DIAG_SECONDS, '(no answer within …)' shown, the other diagnostics still run" "$NGR" test_ng_diag_hang

test_ng_diag_sandbox() {
  echo "Running|2026-12-16T06:44:28Z|false" > "$W/ng-pod-state"; touch "$W/ng-sandbox-stuck"; echo tmpfs > "$W/ng-cgroup"
  FRESH_HELM=4 frun; want_rc 1; want_case $CN "$G2" fail
  local m msg uid; msg=$(case_msg $CN "$G2")
  for m in "-- pods: start and delete times (how long a pod ran before it was killed):" "2026-12-16T06:43:50Z" "2026-12-16T06:44:28Z" \
      "-- node worker2: pod sandboxes (crictl pods;" "p1  5m  Ready" \
      "-- node worker2: containerd (last stop/kill/error lines):" 'StopPodSandbox for \"p1\" failed' "context deadline exceeded" \
      "-- node worker2: processes still in the stuck pods' cgroups (pid, state, kernel wait, command):" "812 D (disk sleep) cgroup_freeze /pause" \
      "-- kind node cgroup version (cgroup2fs = v2, tmpfs = v1):" "tmpfs"; do want_msg $CN "$G2" "$m"; done
  want_call "tool kubectl -n uptycs get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName,STARTED:.status.startTime,DELETING:.metadata.deletionTimestamp"
  want_call "docker exec helm-e2-t1-130-ng-worker2 crictl pods --namespace uptycs"
  want_call "docker exec helm-e2-t1-130-ng-worker2 journalctl -u containerd --no-pager -n 400"
  want_call "docker exec helm-e2-t1-130-ng-control-plane stat -fc %T /sys/fs/cgroup"
  # the version line itself (the header names both values): the line under the header is the node's answer
  [ "$(awk '/^-- kind node cgroup version/ { getline; print; exit }' <<<"$msg")" = tmpfs ] \
    || fail_if "the line under the cgroup version header must be the node's answer 'tmpfs', got: $(awk '/^-- kind node cgroup version/ { getline; print; exit }' <<<"$msg")"
  # 2 calls on the node-group cluster: the run's own cgroup check after the cluster is up + this diagnostic (the normal
  # cluster reads it once more, for the tags upgrade checks)
  [ "$(calls | grep -c "ng-control-plane stat -fc %T /sys/fs/cgroup")" = 2 ] || fail_if "want 2 cgroup reads on the node-group cluster (run check + diagnostic), got $(calls | grep -c "ng-control-plane stat -fc %T /sys/fs/cgroup")"
  # the cgroup search names exactly the stuck pod's uid, in both spellings (cgroupfs: dashes, systemd: underscores)
  uid=$(sed -n 's/^worker2|uptycs-osquery-large|\([^|]*\)|.*/\1/p' <<<"$msg" | head -1)
  [ -n "$uid" ] || fail_if "worker2's pod uid not found in the pod list"
  want_call "docker exec helm-e2-t1-130-ng-worker2 sh -c find /sys/fs/cgroup \\(  -path '*pod$uid*' -o -path '*pod${uid//-/_}*' \\) -name cgroup.procs"
  [ "$(calls | grep -c "name cgroup.procs 2>/dev/null | xargs")" = 1 ] || fail_if "only the one unsettled pod's cgroups are searched, got $(calls | grep -c "name cgroup.procs 2>/dev/null | xargs") searches"
  want_no_call "docker exec helm-e2-t1-130-ng-worker crictl pods"; want_no_call "docker exec helm-e2-t1-130-ng-worker journalctl -u containerd"
  want_msg $CN "$G2" "-- node worker2: processes started since the stuck pod's sandbox (pid, state, kernel wait, age, cgroup, command – a leftover outside the pod?):"
  want_msg $CN "$G2" "(the pod's /pause: pid 812, started 60 s ago)"; want_msg $CN "$G2" "812 S do_sys_pause 60s pod_x/cri-containerd-abc /pause"
  [ "$(wc -l < "$W/newproc-args")" = 1 ] || fail_if "the new-process listing runs once (one stuck node)"
  [ "$(cat "$W/newproc-args")" = "$uid" ] || fail_if "the new-process listing gets the stuck pod's uid as its only argument, got: $(cat "$W/newproc-args")"
}
t "[nodegroups] pod sandbox cannot be stopped (Jenkins #50/#52) -> failure shows pod start/delete times, sandboxes, containerd errors, processes left in the pod cgroup (state D), cgroup version" "$NGR" test_ng_diag_sandbox

test_ng_diag_bad_uid() {
  echo "Running|2026-12-16T06:44:28Z|false" > "$W/ng-pod-state"; echo "x';touch /hacked;'" > "$W/ng-bad-uid"
  FRESH_HELM=4 frun; want_rc 1; want_case $CN "$G2" fail
  want_msg $CN "$G2" "(no pod uid known)"; want_no_call "cgroup.procs"; want_no_call "hacked"; want_no_call "ps -eo pid=,ppid="
  want_msg $CN "$G2" "-- node worker2: containerd (last stop/kill/error lines):"   # the other diagnostics still run
}
t "[nodegroups] a pod uid that is not a uuid (shell characters) -> never put into the node's shell command, '(no pod uid known)', other diagnostics still run" "$NGR" test_ng_diag_bad_uid

test_ng_diag_newproc() {
  echo "Running|2026-12-16T06:44:28Z|false" > "$W/ng-pod-state"; touch "$W/ng-sandbox-stuck"
  { echo "(the pod's /pause: pid 812, started 60 s ago)"; echo "800 Sl futex_wait_queue 60s /system.slice/containerd.service containerd-shim-runc-v2 -id abc"
    echo "812 S do_sys_pause 60s pod_x/cri-containerd-abc /pause"; echo "4711 S do_wait 58s /system.slice/containerd.service /opt/uptycs/osquery/bin/osqueryd --leftover"
    for i in $(seq 1 30); do echo "$((5000 + i)) S - 1s - /bin/true $i"; done; } > "$W/ng-newproc"
  FRESH_HELM=4 frun; want_rc 1; want_case $CN "$G2" fail
  want_msg $CN "$G2" "4711 S do_wait 58s /system.slice/containerd.service /opt/uptycs/osquery/bin/osqueryd --leftover"
  want_msg $CN "$G2" "(the pod's /pause: pid 812, started 60 s ago)"; want_msg $CN "$G2" "5022 S - 1s - /bin/true 22"
  want_msg $CN "$G2" "(8 more lines not shown)"
  grep -qF "/bin/true 23" <<<"$(case_msg $CN "$G2")" && fail_if "at most 26 lines of the listing (its header + 25), the rest counted"
}
t "[nodegroups] a process left outside the stuck pod (e.g. by osquery's start script) -> listed with its cgroup; a long listing shows header + 25 lines and '(N more lines not shown)'" "$NGR" test_ng_diag_newproc

test_ng_deleted_running() {
  touch "$W/ng-deleted-running"; FRESH_HELM=4 frun; want_rc 0; want_case $CN "$G8" pass
}
t "[nodegroups] the old pod disappears while still Running (force delete), then the new one runs -> no overlap, passes" "$NGR" test_ng_deleted_running

test_ng_res() {
  touch "$W/ng-res-wrong"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G2" fail; want_msg $CN "$G2" "group medium: pod limits '900m/900Mi', want 500m/500Mi"; want_case $CN "$G3" skip
}
t "[nodegroups] a group's pod has another group's cpu/memory -> FAILS naming the group" "$NGR" test_ng_res

test_ng_tags() {
  touch "$W/ng-tags-shared"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G3" fail; want_msg $CN "$G3" "worker2: 'helm-e2=fresh team=qa', want 'team=large-nodes'"
  want_case $CN "$G4" pass; want_case $CN "$G7" pass
}
t "[nodegroups] group large's node gets the shared tags -> tags FAIL, the other steps still run" "$NGR" test_ng_tags

test_ng_relabel() {
  touch "$W/ng-relabel-stuck"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G4A" fail; want_msg $CN "$G4A" "worker labelled node-type=large: want its old pod deleted and one pod of uptycs-osquery-large made for it"
  grep -qE "within 1 s \(labelled at [0-2][0-9]:[0-5][0-9]:[0-5][0-9] UTC\)" <<<"$(case_msg $CN "$G4A")" \
    || fail_if "the failure must say when the node was relabelled (HH:MM:SS UTC), to compare with the pods' start times"
  want_case $CN "$G4" skip; want_msg $CN "$G4" "the node was not handed to the new group's DaemonSet"
  grep -qF "control experiment" <<<"$(case_msg $CN "$G4A")" && fail_if "no control experiment when the handover itself fails (a chart / Kubernetes problem, not a stuck pod)"
  ng_rest_skip 6 "earlier node-group check failed"; want_no_call "label node helm-e2-t1-130-ng-worker node-type-"
}
t "[nodegroups] a relabelled node keeps its old group's pod (no new pod made) -> handover FAILS at the first relabel, the swap check and later steps skipped" "$NGR" test_ng_relabel

relabels() { calls | sed -n 's/^tool kubectl label node helm-e2-t1-130-ng-worker \(node-type[^ ]*\).*/\1/p' | paste -sd,; }
V1WHY="kind on a cgroup v1 host cannot remove a pod osquery ran in (containerd StopPodSandbox hangs, Jenkins #46-#55); a real cgroup v1 node removes it in 11-13 s (QA cluster 2026-12-17)"
test_ng_v1_agent() {
  echo tmpfs > "$W/ng-cgroup"; touch "$W/ng-remove-hangs"; FRESH_HELM=4 frun; want_rc 0
  want_case $CN "$G4A" pass; want_case $CN "$G4" skip; want_msg $CN "$G4" "$V1WHY"
  local i; for i in 6 7 8; do want_case $CN "${NGC[$i]}" skip; want_msg $CN "${NGC[$i]}" "a pod stays stuck on worker: $V1WHY"; done
  want_case $CN "$G8" pass
  [ "$(relabels)" = "node-type=large,node-type-" ] || fail_if "cgroup v1: only the relabels to large and to none (medium again: its old pod is still being deleted), got $(relabels)"
  want_no_call "helm-e2-control"; want_no_call "upgrade k8sosquery"
  want_text "kind nodes' cgroup: tmpfs (v1: the pod swap after a relabel is not waited for)"
}
t "[nodegroups] cgroup v1 host where kind cannot remove the old pod (Jenkins agent) -> handover checked (2 relabels) and PASSES, the swap SKIPPED with the reason, later steps skipped, no control experiment, run green" "$NGR" test_ng_v1_agent

test_ng_v1_clean() {
  echo tmpfs > "$W/ng-cgroup"; FRESH_HELM=4 frun; want_rc 0
  want_case $CN "$G4A" pass; want_case $CN "$G4" skip; want_msg $CN "$G4" "$V1WHY"
  [ "$(relabels)" = "node-type=large,node-type-" ] || fail_if "cgroup v1: 2 relabels, got $(relabels)"
}
t "[nodegroups] cgroup v1 host where pods do go -> still only the handover is checked (the swap is never waited for on v1)" "$NGR" test_ng_v1_clean

test_ng_v1_relabel_broken() {
  echo tmpfs > "$W/ng-cgroup"; touch "$W/ng-relabel-stuck"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G4A" fail; want_msg $CN "$G4A" "want its old pod deleted and one pod of uptycs-osquery-large made for it"
  want_case $CN "$G4" skip; want_msg $CN "$G4" "the node was not handed to the new group's DaemonSet"
}
t "[nodegroups] cgroup v1 host and the node is NOT handed to the new group -> still FAILS (the v1 skip never hides a chart problem)" "$NGR" test_ng_v1_relabel_broken

test_ng_cgroup_unknown() {
  echo overlay > "$W/ng-cgroup"; FRESH_HELM=4 frun; want_rc 0
  want_case $CN "$G4A" pass; want_case $CN "$G4" pass
  [ "$(relabels)" = "node-type=large,node-type-,node-type=medium" ] || fail_if "not tmpfs = the full check (3 relabels), got $(relabels)"
  new_world; echo overlay > "$W/ng-cgroup"; touch "$W/ng-remove-hangs"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G4A" pass; want_case $CN "$G4" fail; want_msg $CN "$G4" "control experiment"
}
t "[nodegroups] node cgroup not 'tmpfs' (unknown answer) -> the full check: a hanging pod swap FAILS (a doubt never hides a failure)" "$NGR" test_ng_cgroup_unknown

test_ng_handoff_two() {
  echo tmpfs > "$W/ng-cgroup"; touch "$W/ng-remove-hangs" "$W/ng-old-kept"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G4A" fail; want_msg $CN "$G4A" "worker|uptycs-osquery-medium|"; want_msg $CN "$G4A" "|uptycs-osquery-large|"
  new_world; echo tmpfs > "$W/ng-cgroup"; touch "$W/ng-remove-hangs" "$W/ng-new-other-node"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G4A" fail; want_msg $CN "$G4A" "Pending"
}
t "[nodegroups] handover: the old pod is not deleted (two live pods for the node) / the new pod is made for another node -> FAILS" "$NGR" test_ng_handoff_two

CTL_ON="tool kubectl label node helm-e2-t1-130-ng-worker2 helm-e2-control="   # + variant + " --overwrite"
CTL_V0="v0 plain: image pause, hostPID, hostNetwork, grace 30 s"
CTL_V1="v1 + hostIPC"
CTL_V2="v2 + privileged, osquery's mounts (node / read-only at /host, hostPath /opt/uptycs/osquery, secret + configmap), cpu/memory limits"
CTL_V3="v3 + the osquery image (its start script replaced by a sleep loop)"
ctl_labels() { calls | sed -n 's/^tool kubectl label node helm-e2-t1-130-ng-worker2 helm-e2-control\([=-]\)\([a-z0-9]*\).*/\1\2/p' | paste -sd,; }
test_ng_ctl_removed() {
  touch "$W/ng-remove-hangs"; FRESH_NG_CTL_AGE_SECONDS=2 FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G4A" pass; want_case $CN "$G4" fail
  local msg m n; msg=$(case_msg $CN "$G4")
  want_msg $CN "$G4" "control experiment – pods on worker2, each removed 2 s after it is ready the same way (label taken away); each adds one part of the osquery pod, stop at the first NOT removed:"
  for m in "$CTL_V0" "$CTL_V1" "$CTL_V2" "$CTL_V3"; do want_msg $CN "$G4" "  $m: removed "; done
  want_msg $CN "$G4" "RESULT: all removed, the last with the osquery pod's spec and image -> the hang needs osquery running (the image's start script / osqueryd), not the pod spec or the image"
  n=$(grep -cE "it had been ready [23] s\)" <<<"$msg")
  [ "$n" = 4 ] || fail_if "each of the 4 control pods must be removed FRESH_NG_CTL_AGE_SECONDS (2) after it was ready, as the osquery pod was; seen $n"
  [ "$(ctl_labels)" = "=v0,-,=v1,-,=v2,-,=v3,-" ] || fail_if "worker2 must get v0..v3 one after the other, each label taken away before the next: got $(ctl_labels)"
  want_call "tool kubectl apply -f $W/work/ctl.yaml"; want_call "tool kubectl -n helm-e2-control get pods -l app=ctl-v3 --request-timeout=30s"
  # order: the failed relabel, then the control manifest, then the first control pod
  local l1 l2 l3
  l1=$(calls | grep -nF "node-type=large" | head -1 | cut -d: -f1); l2=$(calls | grep -nF "apply -f $W/work/ctl.yaml" | cut -d: -f1)
  l3=$(calls | grep -nF "${CTL_ON}v0 --overwrite" | cut -d: -f1)
  [ -n "$l1" ] && [ -n "$l3" ] && [ "$l1" -lt "$l2" ] && [ "$l2" -lt "$l3" ] || fail_if "order must be: relabel worker ($l1) < apply control ($l2) < label worker2 v0 ($l3)"
  grep -qF ": NOT removed within" <<<"$msg" && fail_if "no variant is stuck: none may say 'NOT removed'"
  ng_rest_skip 6 "earlier node-group check failed"
}
t "[nodegroups] relabel step fails -> control experiment: v0 plain .. v3 osquery spec + image placed on worker2 one after the other, each removed FRESH_NG_CTL_AGE_SECONDS after ready; all gone -> 'the hang needs osquery running'" "$NGR" test_ng_ctl_removed

test_ng_ctl_stuck() {
  touch "$W/ng-remove-hangs" "$W/ng-ctl-stuck"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G4" fail
  want_msg $CN "$G4" "  $CTL_V0: NOT removed within 1 s (still: ctl-v0-x7k2p|Running|false|2026-12-16T08:56:10Z)"
  want_msg $CN "$G4" "RESULT: the plain pod is NOT removed either -> the sandbox hang happens WITHOUT osquery: the agent's runtime"
  want_msg $CN "$G4" "FailedKillPod  pod/ctl-v0-x7k2p"
  grep -qF "$CTL_V0: removed" <<<"$(case_msg $CN "$G4")" && fail_if "a control pod that is still there must not be reported as removed"
  [ "$(ctl_labels)" = "=v0,-" ] || fail_if "stop at the first pod NOT removed: only v0 placed, got $(ctl_labels)"
  ng_rest_skip 6 "earlier node-group check failed"
}
t "[nodegroups] v0, the plain control pod, is not removed either -> 'NOT removed … the hang happens WITHOUT osquery: the agent's runtime', its FailedKillPod event shown, v1..v3 not run" "$NGR" test_ng_ctl_stuck

test_ng_ctl_first_stuck() {
  touch "$W/ng-remove-hangs"; echo v2 > "$W/ng-ctl-stuck"; FRESH_HELM=4 frun; want_rc 1
  want_msg $CN "$G4" "  $CTL_V0: removed "; want_msg $CN "$G4" "  $CTL_V1: removed "
  want_msg $CN "$G4" "  $CTL_V2: NOT removed within 1 s (still: ctl-v2-x7k2p|Running|false|"
  want_msg $CN "$G4" "RESULT: v2 is the first NOT removed -> the hang comes with what it adds: privileged, osquery's mounts (node / read-only at /host, hostPath /opt/uptycs/osquery, secret + configmap), cpu/memory limits"
  want_msg $CN "$G4" "FailedKillPod  pod/ctl-v2-x7k2p"
  grep -qE "pod/ctl-v[01]-" <<<"$(case_msg $CN "$G4")" && fail_if "only the stuck variant's events are shown (not v0's or v1's Killing event)"
  [ "$(ctl_labels)" = "=v0,-,=v1,-,=v2,-" ] || fail_if "stop at v2: v3 never placed, got $(ctl_labels)"
  grep -qF "RESULT: all removed" <<<"$(case_msg $CN "$G4")" && fail_if "a stuck variant must not end in 'all removed'"
  new_world; touch "$W/ng-remove-hangs"; echo v3 > "$W/ng-ctl-stuck"; FRESH_HELM=4 frun; want_rc 1
  want_msg $CN "$G4" "  $CTL_V2: removed "; want_msg $CN "$G4" "  $CTL_V3: NOT removed within 1 s"
  want_msg $CN "$G4" "RESULT: v3 is the first NOT removed -> the hang comes with what it adds: the osquery image (its start script replaced by a sleep loop)"
  [ "$(ctl_labels)" = "=v0,-,=v1,-,=v2,-,=v3,-" ] || fail_if "all 4 placed when only v3 sticks, got $(ctl_labels)"
}
t "[nodegroups] a later control variant (v2, then v3) is not removed -> the earlier ones removed, RESULT names the first stuck variant and what it adds, later variants not run" "$NGR" test_ng_ctl_first_stuck

test_ng_ctl_slow() {
  touch "$W/ng-remove-hangs"; echo 3 > "$W/ng-ctl-gone-after"; FRESH_NG_CTL_WAIT_SECONDS=5 FRESH_HELM=4 frun; want_rc 1
  want_msg $CN "$G4" "RESULT: all removed"; grep -qF ": NOT removed within" <<<"$(case_msg $CN "$G4")" && fail_if "a pod that goes away a few reads later is removed, not 'NOT removed'"
  local v n
  for v in v0 v1 v2 v3; do
    n=$(calls | grep -c "^tool kubectl -n helm-e2-control get pods -l app=ctl-$v ")
    [ "$n" -ge 5 ] || fail_if "must keep reading control pod $v until it is gone (ready read + 3 while deleting + gone = 5+), got $n"
  done
}
t "[nodegroups] control pods go away a few reads after their label is removed -> each waited for, 'RESULT: all removed'" "$NGR" test_ng_ctl_slow

test_ng_ctl_cannot_run() {
  touch "$W/ng-remove-hangs" "$W/ng-ctl-apply-fail"; FRESH_HELM=4 frun; want_rc 1
  want_msg $CN "$G4" "could not run: kubectl apply failed: error: fake apply failure (control)"; want_no_call "$CTL_ON"
  grep -qF "RESULT:" <<<"$(case_msg $CN "$G4")" && fail_if "no RESULT when the control experiment could not run"
  new_world; touch "$W/ng-remove-hangs" "$W/ng-ctl-notready"; FRESH_HELM=4 frun; want_rc 1
  want_msg $CN "$G4" "  $CTL_V0: could not run: not Running + ready within 1 s (ctl-v0-x7k2p|Pending||)"
  want_msg $CN "$G4" "RESULT: incomplete – stopped at v0, the variants after it not run"
  [ "$(ctl_labels)" = "=v0,-" ] || fail_if "a pod that never got ready: its label taken away again, no later variant, got $(ctl_labels)"
  new_world; touch "$W/ng-remove-hangs"; echo v3 > "$W/ng-ctl-notready"; FRESH_HELM=4 frun; want_rc 1
  want_msg $CN "$G4" "  $CTL_V2: removed "; want_msg $CN "$G4" "  $CTL_V3: could not run: not Running + ready within 1 s"
  want_msg $CN "$G4" "RESULT: incomplete – stopped at v3"
  grep -qF "RESULT: all removed" <<<"$(case_msg $CN "$G4")" && fail_if "v3 never ran: must not end in 'all removed'"
  new_world; touch "$W/ng-remove-hangs"; echo v1 > "$W/ng-ctl-unreadable"; FRESH_HELM=4 frun; want_rc 1
  want_msg $CN "$G4" "  $CTL_V1: could not tell: the control pod could not be read (Unable to connect to the server: EOF)"
  want_msg $CN "$G4" "RESULT: incomplete – stopped at v1"
  grep -qF "$CTL_V1: removed" <<<"$(case_msg $CN "$G4")" && fail_if "an unreadable pod list must not count as 'removed'"
}
t "[nodegroups] control experiment cannot run (apply fails / v0 or v3 never ready / v1 unreadable) -> said so, 'RESULT: incomplete', never a false 'removed', no later variant" "$NGR" test_ng_ctl_cannot_run

test_ng_ctl_manifest() {
  touch "$W/ng-remove-hangs"; FRESH_HELM=4 FRESH_OSQUERY_IMAGE=my/osq:9 frun; want_rc 1
  want_msg $CN "$G4" "RESULT: all removed"   # the fake applies the manifest only when every variant is as designed, v3 with my/osq:9
  grep -qF 'image: "my/osq:9"' "$W/ctl-applied.yaml" || fail_if "v3 must use the run's osquery image (FRESH_OSQUERY_IMAGE)"
  [ "$(grep -c "^kind: DaemonSet" "$W/ctl-applied.yaml")" = 4 ] || fail_if "exactly 4 control DaemonSets (v0..v3)"
}
t "[nodegroups] control manifest: 4 DaemonSets, each = the one before + one part of the osquery pod, v3 with the run's osquery image (FRESH_OSQUERY_IMAGE)" "$NGR" test_ng_ctl_manifest

test_ng_ctl_only_on_relabel_fail() {
  FRESH_HELM=4 frun; want_rc 0; want_no_call "ctl.yaml"; want_no_call "helm-e2-control"
  new_world; touch "$W/ng-wrong-ds"; FRESH_HELM=4 frun; want_rc 1; want_case $CN "$G4" skip; want_no_call "ctl.yaml"
}
t "[nodegroups] relabel passes, or is skipped -> no control experiment (it only explains a failed relabel)" "$NGR" test_ng_ctl_only_on_relabel_fail

test_ng_rolling() {
  touch "$W/ng-rolling-keeps"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G5" fail; want_msg $CN "$G5" "not every pod was replaced by the new version (rev 2)"; ng_rest_skip 7 "earlier node-group check failed"
}
t "[nodegroups] RollingUpdate replaces nothing -> FAILS, later steps skipped" "$NGR" test_ng_rolling

test_ng_ondelete() {
  touch "$W/ng-ondelete-replaces"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G6" fail; want_msg $CN "$G6" "pods were replaced although the strategy is OnDelete"; ng_rest_skip 8 "earlier node-group check failed"
  want_no_call "delete pod/"
}
t "[nodegroups] OnDelete still replaces the pods on upgrade -> FAILS before any pod is deleted" "$NGR" test_ng_ondelete

test_ng_norecreate() {
  touch "$W/ng-no-recreate"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G6" fail; want_msg $CN "$G6" "after deleting pod/uptycs-osquery-large-"; want_msg $CN "$G6" "want a new pod of rev 3 on worker2 only"
}
t "[nodegroups] OnDelete: the deleted pod does not come back -> FAILS naming the pod" "$NGR" test_ng_norecreate

test_ng_upgrade_fail() {
  touch "$W/ng-upgrade-fail"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G5" fail; want_msg $CN "$G5" "upgrade failed"; ng_rest_skip 7 "earlier node-group check failed"
}
t "[nodegroups] node-group upgrade fails -> RollingUpdate FAILS with helm's error, later steps skipped" "$NGR" test_ng_upgrade_fail

test_ng_default_left() {
  touch "$W/ng-default-left"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G7" fail; want_msg $CN "$G7" "the default DaemonSet uptycs-osquery is still there"
}
t "[nodegroups] disableDefault leaves the default DaemonSet -> FAILS" "$NGR" test_ng_default_left

test_ng_catchall_left() {
  touch "$W/ng-catchall-left"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G7" fail; want_msg $CN "$G7" "the catch-all DaemonSet is still there"
}
t "[nodegroups] disableDefault off again leaves the catch-all DaemonSet -> FAILS" "$NGR" test_ng_catchall_left

test_ng_overlap() {
  touch "$W/ng-overlap"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G8" fail; want_msg $CN "$G8" "a node had two osquery pods running at once"; want_msg $CN "$G8" "helm-e2-t1-130-ng-worker:"
  want_case $CN "$G7" pass
}
t "[nodegroups] a new pod runs before the old one stopped -> watch FAILS naming node and pods (end state alone looks fine)" "$NGR" test_ng_overlap

test_ng_overlap_term() {
  touch "$W/ng-overlap-terminating"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G8" fail; want_msg $CN "$G8" "two osquery pods running at once"
}
t "[nodegroups] the old pod is being deleted but still Running when the new one runs -> still an overlap, FAILS" "$NGR" test_ng_overlap_term

test_ng_stopped_late() {
  touch "$W/ng-stopped-late"; FRESH_HELM=4 frun; want_rc 0; want_case $CN "$G8" pass
}
t "[nodegroups] the old pod has stopped (Succeeded) but is not deleted yet when the new one runs -> no overlap, passes" "$NGR" test_ng_stopped_late

test_ng_watch_garbage() {
  touch "$W/ng-watch-garbage"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G8" fail; want_msg $CN "$G8" "not a pod change"; want_msg $CN "$G8" "error: watch closed by the server"
}
t "[nodegroups] the watch prints an error line -> FAILS (a broken watch must not pass as 'no overlap')" "$NGR" test_ng_watch_garbage

test_ng_watch_dead() {
  touch "$W/ng-watch-dead"; FRESH_HELM=4 frun; want_rc 1
  want_case $CN "$G8" fail; want_msg $CN "$G8" "saw no pod being replaced"
}
t "[nodegroups] the watch saw nothing -> FAILS (it did not run the whole time)" "$NGR" test_ng_watch_dead

# ===================================================================== ABORT ===

test_abort() {
  echo 2 > "$W/slow-helm4"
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

test_abort_ng() {
  touch "$W/ng-slow"
  (cd "$REPO" && FRESH_HELM=4 "$RUN") > "$W/out" 2>&1 & local pid=$!
  local i; for i in $(seq 200); do grep -q "get pods --watch" "$W/calls.log" 2>/dev/null && break; sleep 0.1; done
  sleep 0.5; kill -TERM "$pid"
  for i in $(seq 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  kill -0 "$pid" 2>/dev/null && { kill -9 "$pid"; fail_if "run did not stop within 10 s of the abort"; }
  wait "$pid"; RC=$?; OUT=$(cat "$W/out")
  want_rc 1; want_text "ABORTED"; want_call "docker rm -f helm-e2-t1-130-ng-watch"
  want_call "kind delete cluster --name helm-e2-t1-130-ng"; want_no_clusters; want_no_work
}
t "[abort] Abort while the node-group pod watch runs -> watch container removed, cluster deleted, work files removed" \
  "start $R, press Abort in Jenkins during the node groups" test_abort_ng


# ============================================================= C1b: IMAGES ===
IMG="images allowed (ci/cluster/image-allowlist.yaml)"; IMG2="images allowed at every install (server dry-run)"
RF() { echo "$W/res/fresh-install-refused.txt"; }
real_calls() { calls | grep -E '^tool helm4? (install|upgrade) ' | grep -v -- '--dry-run=server'; }
# Situation: normal run. Expect: both image cases pass; EVERY real install / upgrade comes right after a server dry-run
# with exactly the same arguments (+ --hide-secret) and an image-gate.sh check of it – nothing unchecked runs.
test_img_every() {
  frun; want_rc 0; want_case $S "$IMG" pass; want_case $S "$IMG2" pass; [ ! -f "$(RF)" ] || fail_if "nothing may be refused"
  local bad n
  n=$(real_calls | grep -c .); [ "$n" -gt 10 ] || fail_if "expected the real installs/upgrades of a full run (>10), got $n"
  bad=$(calls | awk '/^tool helm4? (install|upgrade) / { if ($0 ~ / --dry-run=server --hide-secret$/) { dry = $0; sub(/ --dry-run=server --hide-secret$/, "", dry); gate = 0; next }
                                                         if (!(gate && $0 == dry)) print; dry = ""; gate = 0; next }
                     /image-gate\.sh check / { if (dry != "") gate = 1; next }')
  [ -z "$bad" ] || fail_if "install/upgrade WITHOUT an identical server dry-run + image check right before it: $(head -3 <<<"$bad")"
  want_call "tool helm template k8sosquery charts/k8sosquery -n default"; want_text "allowed  docker.io/uptycs/k8sosquery:1"
}
t "[C1b] normal run -> both image cases pass; every real install/upgrade right after an identical server dry-run (--hide-secret) + image check" \
  "ci/scripts/fresh-install.sh" test_img_every
test_img_allowed_extra() { echo uptycs/sidecar:2 > "$W/render-image-kubequery"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 0; want_text "allowed  docker.io/uptycs/sidecar:2"; }
t "[C1b] chart adds an image under docker.io/uptycs/ -> allowed, run passes" "-" test_img_allowed_extra

# Situation: the chart under test renders an image not in the allow-list. Expect: refused BEFORE any cluster: no kind
# create, no install, exit 3, reason in fresh-install-refused.txt and the skipped JUnit case, work files removed.
test_img_preflight_refused() {
  echo evil.io/x/miner:1 > "$W/render-image-k8sosquery"; frun; want_rc 3
  want_no_call "kind create"; [ -z "$(calls | grep -E '^tool helm4? (install|upgrade) ')" ] || fail_if "nothing may be installed (not even a dry-run)"
  want_case $S "$IMG" skip; want_msg $S "$IMG" "REFUSED – no cluster made, nothing installed: evil.io/x/miner:1 (not in ci/cluster/image-allowlist.yaml)"
  [ "$(cat "$(RF)" 2>/dev/null)" = "image check REFUSED the fresh install (before any cluster): evil.io/x/miner:1 (not in ci/cluster/image-allowlist.yaml)" ] \
    || fail_if "fresh-install-refused.txt must name the image, got: $(cat "$(RF)" 2>/dev/null)"
  want_text "FRESH INSTALL: REFUSED"; want_no_clusters; want_no_work
  want_case $S "$IMG2" missing; ! grep -qF "fresh install: Kubernetes" <<<"$OUT" || fail_if "the run must end right there (it went on to the clusters loop)"
}
t "[C1b][neg] chart renders a not-allowed image -> refused before any cluster: no cluster, nothing installed, exit 3, reason file + JUnit" \
  "helm template k8sosquery charts/k8sosquery > m.yaml; ci/scripts/image-gate.sh check m.yaml" test_img_preflight_refused
test_img_preflight_ng() { mkdir -p "$W"; FRESH_HELM=4 frun; local first; first=$(calls | grep -n 'kind create' | head -1 | cut -d: -f1)
  local last_tpl; last_tpl=$(calls | grep -n 'tool helm template k8sosquery charts/k8sosquery -n default -f ' | tail -1 | cut -d: -f1)
  [ "$(calls | grep -c 'tool helm template k8sosquery charts/k8sosquery -n default -f ')" = 3 ] || fail_if "the 3 node-group value sets must be rendered before any cluster"
  [ -n "$first" ] && [ -n "$last_tpl" ] && [ "$last_tpl" -lt "$first" ] || fail_if "all renders must come before the first kind create"; }
t "[C1b] before any cluster: plain, Protect, unversioned tag and the 3 node-group value sets are rendered and checked" "-" test_img_preflight_ng

# Situation: an image only the live render shows (as a lookup would add it) – helm template is clean. Expect: the
# server dry-run before the install catches it: that install never runs, the run stops (cluster deleted, no 2nd one),
# exit 3, reason names the call.
test_img_dry_refused() {
  echo evil.io/x/lookup:1 > "$W/dry-image-kubequery"; frun; want_rc 3
  want_case $S "$IMG" pass; want_case $S "$IMG2" skip; want_msg $S "$IMG2" "helm4 install kubequery"
  [ -z "$(real_calls | grep ' kubequery ')" ] || fail_if "kubequery must never be really installed: $(real_calls | grep ' kubequery ' | head -2)"
  grep -qF "image check REFUSED the fresh install (helm4 install kubequery): evil.io/x/lookup:1" "$(RF)" 2>/dev/null || fail_if "reason file must name the call and image"
  [ "$(calls | grep -c '^kind create')" = 1 ] || fail_if "the run must stop: no second cluster, got $(calls | grep -c '^kind create')"
  want_text "REFUSED by the image check – this cluster's checks stop"; want_text "FRESH INSTALL: REFUSED"; want_no_clusters; want_no_work
}
t "[C1b][neg] image only in the live render (lookup) -> caught by the server dry-run: not installed, run stops, exit 3" \
  "helm4 install kubequery charts/kubequery ... --dry-run=server --hide-secret > d.txt; ci/scripts/image-gate.sh check d.txt --helm-output" test_img_dry_refused
test_img_dry_fail() { touch "$W/dryrun-fail-k8sosquery"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 1
  want_case "$C4" "install k8sosquery" fail; want_msg "$C4" "install k8sosquery" "server dry-run before the image check failed – nothing was installed"
  [ -z "$(real_calls | grep ' k8sosquery ')" ] || fail_if "k8sosquery must not be installed unchecked"; }
t "[C1b][fail closed] server dry-run fails -> that install fails with the dry-run error, nothing installed unchecked" "-" test_img_dry_fail
test_img_dry_garbage() { touch "$W/dryrun-garbage-kubequery"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 1
  want_case "$C4" "install kubequery" fail; want_msg "$C4" "install kubequery" "image check could not run (exit 2) – nothing was installed"
  [ -z "$(real_calls | grep ' kubequery ')" ] || fail_if "kubequery must not be installed when its images cannot be checked"; [ ! -f "$(RF)" ] || fail_if "an error is not a refusal"; }
t "[C1b][fail closed] the image check cannot read the dry-run at an install -> that install fails, nothing installed, red" "-" test_img_dry_garbage
test_img_render_fail() { touch "$W/render-fail"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 0; want_case $S "$IMG" pass
  want_text "images: not checked before the clusters – a chart does not render"; want_case $S "$IMG2" pass; }
t "[C1b][edge] helm template fails before the clusters -> said, run goes on, every install still checked (dry-run)" "-" test_img_render_fail
test_img_gate_error() { printf 'allowed: [docker.io/uptycs]\n' > "$W/a.yaml"; IMAGE_ALLOWLIST=$W/a.yaml frun; want_rc 2
  want_no_call "kind create"; want_case $S "$IMG" fail; want_msg $S "$IMG" "the image check could not run (exit 2)"; [ ! -f "$(RF)" ] || fail_if "an error is not a refusal"; }
t "[C1b][error] broken allow-list -> the check cannot run: exit 2, no cluster, red (not a refusal)" "-" test_img_gate_error
test_img_stale() { echo "old refusal" > "$(RF)"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 0; [ ! -f "$(RF)" ] || fail_if "a refusal file from before must be removed (this run's verdict only)"; }
t "[C1b][edge] fresh-install-refused.txt left from before -> removed, run passes" "-" test_img_stale

# ==================================================================== TAGS ===
# B7/B8: tags changed with helm upgrade (QA keeps tags the chart no longer sends: QA-2). The fake: by default the
# upgrade restarts osquery and the start script follows the ConfigMap; switches tags-no-restart / tags-stale /
# tags-cm-stuck build the failures.
NT() { cat "$W/c/helm-e2-t1-130-h4/nodefs/opt/uptycs/osquery/etc/uptycs_tags" 2>/dev/null; }

# Situation: a working chart + image. Expect: both PASS; the upgrades keep the release's values (--reuse-values) and
# change only the tags (added = replaced by helm-e2/added, then removed = empty); no manual restart; the node ends with
# NO tags file.
test_tags_ok() {
  FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 0
  want_case $C4 "$B7" pass; want_case $C4 "$B8" pass
  want_call "tool helm4 upgrade k8sosquery charts/k8sosquery -n default --reuse-values --set configmap.data.tags=helm-e2/added"
  grep -qE '^tool helm4 upgrade k8sosquery charts/k8sosquery -n default --reuse-values --set configmap.data.tags=$' <<<"$(calls)" \
    || fail_if "the 'removed' upgrade must set configmap.data.tags to empty (and nothing else)"
  want_no_call "rollout restart"
  want_text "behaviour: tags added with helm upgrade reach the node: node tags 'helm-e2=added' within 1s (the upgrade restarted osquery)"
}
t "[tags] working chart + image -> tags added and removed with helm upgrade --reuse-values reach the node, no manual restart, PASS" \
  "FRESH_K8S=1.30 FRESH_HELM=4 FRESH_KEEP=1 $R; cat <osquery dir>/etc/uptycs_tags on the kind node" test_tags_ok

# Situation: the upgrade does not restart osquery (no checksum of the ConfigMap on the pods – the chart today), the
# image itself is fine. Expect: both FAIL "helm upgrade does not change the node's tags ... only a manual restart",
# with "restarted by the upgrade: no"; the manual restart was done once per check.
test_tags_no_restart() {
  touch "$W/tags-no-restart"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 1
  want_case $C4 "$B7" fail; want_case $C4 "$B8" fail
  want_msg $C4 "$B8" "helm upgrade does not change the node's tags: osquery is not restarted when only the tags change"
  want_msg $C4 "$B8" "osquery pods restarted by the upgrade: no"
  [ "$(calls | grep -c '^tool kubectl -n uptycs rollout restart daemonset -l app.kubernetes.io/name=uptycs-osquery$')" = 2 ] \
    || fail_if "one manual restart per check (2), to tell the cause"
  [ -z "$(NT)" ] || fail_if "after the manual restart the fake node must have no tags (test setup)"
}
t "[tags] upgrade does not restart osquery, a manual restart helps -> both FAIL 'helm upgrade does not change the node's tags' (cause named)" \
  "kubectl -n uptycs get pods -o jsonpath='{.items[*].metadata.uid}' before/after the upgrade" test_tags_no_restart

# Situation: the image keeps an existing tags file (what QA shows: QA-2). Expect: both FAIL "even after a restart", the
# removal names "remove the tags file when the chart sends no tags", the details show the left-over tags.
test_tags_stale() {
  touch "$W/tags-stale"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 1
  want_case $C4 "$B7" fail; want_msg $C4 "$B7" "even after a restart – the image's start script does not write the new tags"
  want_case $C4 "$B8" fail; want_msg $C4 "$B8" "the node keeps tags 'helm-e2=fresh team=qa' even after a restart – the image's start script does not remove the tags file when the chart sends no tags"
  want_msg $C4 "$B8" "osquery pods restarted by the upgrade: yes"
}
t "[tags] image keeps the old tags file (QA-2) -> both FAIL 'even after a restart', the left-over tags named" "cat uptycs_tags on the node" test_tags_stale

# Situation: the chart does not pass the change to its ConfigMap. Expect: FAIL naming the ConfigMap (the node is not
# looked at: the chart is already wrong).
test_tags_cm() {
  touch "$W/tags-cm-stuck"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 1
  want_case $C4 "$B8" fail; want_msg $C4 "$B8" "after the upgrade the chart's ConfigMap holds tags 'helm-e2/fresh,team/qa' (set: 'none')"
  want_no_call "rollout restart"
}
t "[tags] ConfigMap keeps the old tags after the upgrade -> FAIL naming the ConfigMap, no restart tried" "kubectl -n uptycs get configmap uptycs-config -o yaml" test_tags_cm

# Situation: the helm upgrade itself fails. Expect: both FAIL with helm's error.
test_tags_upgrade_fails() {
  touch "$W/upgrade-fail"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 1
  want_case $C4 "$B7" fail; want_msg $C4 "$B7" "helm4 upgrade with tags 'helm-e2/added' failed"; want_msg $C4 "$B8" "helm4 upgrade with tags 'none' failed"
}
t "[tags] helm upgrade fails -> both FAIL with helm's error" "-" test_tags_upgrade_fails

# Situation: the install's tags never reached the node (B1 fails). Expect: B7/B8 skipped (their start state is wrong).
test_tags_after_b1() {
  touch "$W/tags-lost"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 1
  want_case $C4 "$B1" fail; want_case $C4 "$B7" skip; want_case $C4 "$B8" skip; want_no_call "configmap.data.tags=helm-e2/added"
}
t "[tags] install's tags not on the node (first behaviour check fails) -> tags upgrade checks skipped, not run" "-" test_tags_after_b1

# Situation: cgroup v1 host (the Jenkins agent): kind cannot remove an osquery pod, a restart would hang. Expect: both
# SKIPPED with the reason, no tags upgrade made; cgroup2fs or no answer = the full check.
test_tags_cgroup_v1() {
  echo tmpfs > "$W/ng-cgroup"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 0
  want_case $C4 "$B7" skip; want_msg $C4 "$B7" "kind on a cgroup v1 host cannot remove a pod osquery ran in"; want_no_call "configmap.data.tags=helm-e2/added"
  new_world; echo "" > "$W/ng-cgroup"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_case $C4 "$B7" pass
}
t "[tags] cgroup v1 host -> both SKIPPED with the reason (no upgrade made); unknown cgroup -> full check" "stat -fc %T /sys/fs/cgroup on the kind node" test_tags_cgroup_v1

# ---------------------------------------------------------- image pre-load ---
PP="images pulled on this machine (FRESH_PRELOAD_IMAGES=1)"; PL="images pre-loaded into the cluster (FRESH_PRELOAD_IMAGES=1)"
KQI=uptycs/uptycs-kubequery:5.2.6; PAUSE=registry.k8s.io/pause:3.10
# line number of the first call matching an extended regex (0 = none)
first_call() { calls | awk -v re="$1" '$0 ~ re { print NR; f = 1; exit } END { if (!f) print 0 }'; }

# Situation: default run (FRESH_PRELOAD_IMAGES not set). Expect: nothing pulled or loaded, no pre-load case at all.
test_preload_off() {
  FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 0
  want_no_call "docker pull"; want_no_call "docker save"; want_case $S "$PP" missing; want_case $C4 "$PL" missing
}
t "[preload] off by default -> no docker pull, no image copied, no new cases (report unchanged)" "-" test_preload_off

# Situation: FRESH_PRELOAD_IMAGES=1, all 3 clusters. Expect: the 3 images pulled ONCE on this machine, AFTER the image
# check and BEFORE the first cluster; each cluster gets them right after it is created, before anything is installed.
test_preload_ok() {
  FRESH_PRELOAD_IMAGES=1 frun; want_rc 0; want_counts 66 0 10
  want_case $S "$PP" pass
  local C; for C in $C4 $C3 $CN; do want_case "$C" "$PL" pass; done
  local i; for i in "$OSQ" "$KQI" "$PAUSE"; do
    [ "$(calls | grep -cxF "docker pull -q $i")" = 1 ] || fail_if "'$i' must be pulled exactly once, calls: $(calls | grep -c 'docker pull')"
  done
  local gate pull create; gate=$(first_call 'image-gate\.sh check '); pull=$(first_call '^docker pull '); create=$(first_call '^kind create ')
  [ "$gate" -gt 0 ] && [ "$pull" -gt "$gate" ] && [ "$create" -gt "$pull" ] || fail_if "order must be image check ($gate) < pull ($pull) < first cluster ($create)"
  local n; for n in helm-e2-t1-130-h4 helm-e2-t1-130-h3 helm-e2-t1-130-ng; do
    local node nodes=control-plane; [ "$n" != helm-e2-t1-130-ng ] || nodes="control-plane worker worker2"
    for node in $nodes; do want_call "docker exec -i $n-$node ctr --namespace=k8s.io images import"; want_call "docker exec $n-$node crictl inspecti -q $OSQ"; done
    local cr ld; cr=$(first_call "^kind create cluster --name $n "); ld=$(first_call "^docker exec $n-control-plane crictl inspecti ")
    [ "$ld" -gt "$cr" ] || fail_if "$n: load ($ld) must come after its create ($cr)"
    # the next real install/upgrade after the create must come after the load
    local inst; inst=$(calls | awk -v c="$cr" 'NR > c && /^tool helm4? (install|upgrade) / && !/--dry-run=server/ { print NR; exit }')
    [ -z "$inst" ] || [ "$inst" -gt "$ld" ] || fail_if "$n: install ($inst) before the images were loaded ($ld)"
  done
  want_call "docker save $OSQ $KQI $PAUSE"; want_no_call "kind load"
}
t "[preload] FRESH_PRELOAD_IMAGES=1 -> 3 images pulled once after the image check, loaded into every cluster before any install, PASS" \
  "FRESH_PRELOAD_IMAGES=1 ci/scripts/fresh-install.sh" test_preload_ok

# Situation: osquery's and the pause image are already on this machine. Expect: only the missing one is pulled (Docker Hub limits
# downloads, also for an image that did not change), all three are copied, PASS.
test_preload_have() {
  printf '%s\n' "$OSQ" "$PAUSE" > "$W/have-image"; FRESH_PRELOAD_IMAGES=1 FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 0
  want_no_call "docker pull -q $OSQ"; want_no_call "docker pull -q $PAUSE"; want_call "docker pull -q $KQI"; want_call "docker save $OSQ $KQI $PAUSE"
  want_case $S "$PP" pass; want_case $C4 "$PL" pass
}
t "[preload] an image that is already on this machine is not downloaded again" "docker image inspect $OSQ" test_preload_have

# Situation: this machine cannot pull the osquery image. Expect: the pull case FAILS naming the image and the error,
# no cluster gets a load (each says why), the run goes on (the clusters may still download it), exit 1.
test_preload_pull_fail() {
  echo "$OSQ" > "$W/pull-fail"; FRESH_PRELOAD_IMAGES=1 FRESH_HELM=4 frun; want_rc 1
  want_case $S "$PP" fail; want_msg $S "$PP" "$OSQ: Error response from daemon"; want_msg $S "$PP" "lookup registry-1.docker.io"
  want_case $C4 "$PL" skip; want_msg $C4 "$PL" "the images were not pulled on this machine"; want_case $CN "$PL" skip
  want_no_call "docker save"; want_case $C4 "install k8sosquery" pass; want_no_clusters
}
t "[preload][neg] docker pull fails -> pull case FAILS with image + error, loads skipped with the reason, the run goes on, exit 1" \
  "docker pull $OSQ" test_preload_pull_fail

# Situation: the images cannot be copied into a node (import fails, or docker save itself fails). Expect: that cluster's
# case FAILS with node, error and a repro; the cluster's checks go on.
test_preload_load_fail() {
  local x
  for x in load-fail save-fail; do
    new_world; echo helm-e2-t1-130-h4-control-plane > "$W/$x"; FRESH_PRELOAD_IMAGES=1 FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 1
    want_case $S "$PP" pass; want_case $C4 "$PL" fail; want_msg $C4 "$PL" "could not copy the images into every node"
    want_msg $C4 "$PL" "helm-e2-t1-130-h4-control-plane: import failed: "; want_msg $C4 "$PL" "Repro: docker save $OSQ $KQI $PAUSE | docker exec -i <node> ctr "
    want_msg $C4 "$PL" "$([ $x = load-fail ] && echo "fake import failure" || echo "fake save failure")"
    want_case $C4 "install kubequery" pass; want_case $C4 "uninstall" pass; want_no_clusters
  done
}
t "[preload][neg] import into the node (or docker save) fails -> that cluster's case FAILS with node, error + repro, its checks still run, exit 1" \
  "docker save <images> | docker exec -i <node> ctr --namespace=k8s.io images import -" test_preload_load_fail

# Situation: only ONE node of the 3-node cluster cannot take the images. Expect: that cluster's case FAILS naming that
# node only; the other nodes still get the images; the normal cluster passes.
test_preload_one_node() {
  echo helm-e2-t1-130-ng-worker > "$W/load-fail"; FRESH_PRELOAD_IMAGES=1 FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$PL" pass; want_case $CN "$PL" fail; want_msg $CN "$PL" "helm-e2-t1-130-ng-worker: import failed"
  ! grep -qE 'ng-(control-plane|worker2): ' <<<"$(case_msg $CN "$PL")" || fail_if "nodes that got the images must not be named"
  want_call "docker exec helm-e2-t1-130-ng-worker2 crictl inspecti -q $PAUSE"
}
t "[preload][neg] one of 3 nodes cannot take the images -> case FAILS naming only that node, the others are loaded" "-" test_preload_one_node

# Situation: the import ends with 0 but an image is not on the node (seen: only part of a multi-platform image on this
# machine). Expect: FAILS naming node + image – never a green "pre-loaded".
test_preload_partial() {
  echo "$KQI" > "$W/load-partial"; FRESH_PRELOAD_IMAGES=1 FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 1
  want_case $C4 "$PL" fail; want_msg $C4 "$PL" "helm-e2-t1-130-h4-control-plane: $KQI is not on the node after the import"
  ! grep -qF "$OSQ is not on the node" <<<"$(case_msg $C4 "$PL")" || fail_if "the osquery image is there, must not be named"
}
t "[preload][neg] import says OK but an image is missing on the node -> case FAILS naming node and image" \
  "docker exec <node> crictl inspecti -q $KQI" test_preload_partial

# Situation: kind lists no nodes. Expect: FAILS (nothing was copied), never green.
test_preload_no_nodes() {
  touch "$W/no-nodes"; FRESH_PRELOAD_IMAGES=1 FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 1
  want_case $C4 "$PL" fail; want_msg $C4 "$PL" "kind lists no nodes for cluster helm-e2-t1-130-h4"; want_no_call "docker save"
}
t "[preload][edge] kind lists no nodes -> case FAILS, not green" "kind get nodes --name <cluster>" test_preload_no_nodes

# Situation: the cluster cannot be created. Expect: its pre-load case skipped "no cluster", nothing loaded.
test_preload_no_cluster() {
  echo 1 > "$W/kind-create-rc"; FRESH_PRELOAD_IMAGES=1 FRESH_HELM=4 frun; want_rc 1
  want_case $C4 "$PL" skip; want_msg $C4 "$PL" "no cluster"; want_case $CN "$PL" skip; want_no_call "docker save"
}
t "[preload][edge] cluster not created -> pre-load skipped 'no cluster' (normal and node-group cluster)" "-" test_preload_no_cluster

# Situation: the image check refuses an image. Expect: NOTHING pulled (an unchecked image never reaches this machine).
# A chart that does not render (no check before the clusters) -> not pulled either, said why; loads skipped.
test_preload_unchecked() {
  echo evil.io/x/miner:1 > "$W/render-image-k8sosquery"; FRESH_PRELOAD_IMAGES=1 frun; want_rc 3; want_no_call "docker pull"
  new_world; touch "$W/render-fail"; FRESH_PRELOAD_IMAGES=1 FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 0
  want_no_call "docker pull"; want_case $S "$PP" skip; want_msg $S "$PP" "were not checked before the clusters"; want_case $C4 "$PL" skip
}
t "[preload][neg] image check refused, or could not check before the clusters -> nothing pulled" "-" test_preload_unchecked

# Situation: a wrong value. Expect: preflight fails, exit 2, no cluster.
test_preload_bad() {
  FRESH_PRELOAD_IMAGES=yes frun; want_rc 2; want_text "FRESH_PRELOAD_IMAGES must be 0 or 1 (got 'yes')"; want_no_call "kind create"
}
t "[preload][neg] FRESH_PRELOAD_IMAGES=yes -> preflight fails, exit 2, no cluster" "-" test_preload_bad

# ---- KIND_PRELOAD=1 (Jenkins): an image that cannot be had = "could not be tested" (exit 3), never a failed chart
NT() { cat "$W/res/fresh-install-not-tested.txt" 2>/dev/null; }
NODE130=kindest/node:v1.30.10@sha256:4de75d0e82481ea846c0ed1de86328d821c1e6a6a91ac37bf804e5313670e507
export KIND_PULL_WAIT=0
test_np_ok() {
  KIND_PRELOAD=1 frun; want_rc 0; want_case $S "$PP" pass; local C; for C in $C4 $C3 $CN; do want_case "$C" "$PL" pass; done
  want_call "docker pull -q $NODE130"; want_call "docker save $OSQ $KQI $PAUSE"; [ -z "$(NT)" ] || fail_if "no reason file in a good run"
}
t "[not-tested] KIND_PRELOAD=1, images can be had -> copied into every cluster, all checks run, exit 0" "KIND_PRELOAD=1 ci/scripts/fresh-install.sh" test_np_ok
test_np_limit() {
  local i; for i in "$OSQ" "$KQI" "$NODE130"; do
    new_world; echo "$i" > "$W/pull-limit"; KIND_PRELOAD=1 frun; want_rc 3; want_no_call "kind create"; want_no_clusters
    [ "$(calls | grep -cxF "docker pull -q $i")" = 2 ] || fail_if "$i: exactly two tries"
    [ "$(NT)" = "fresh install could not be tested (not the chart): image $i could not be downloaded: Docker Hub's download limit is reached (429 Too Many Requests)" ] || fail_if "reason file: $(NT)"
    want_case $S "$PP" skip; want_msg $S "$PP" "INCOMPLETE: image $i"; want_text "FRESH INSTALL: NOT TESTED"; ! grep -qF "FRESH INSTALL: PASSED" <<<"$OUT" || fail_if "never PASSED"; done
}
t "[not-tested][neg] Docker Hub's limit (chart image or node image) -> two tries, no cluster, exit 3, reason file in plain words" "docker pull $OSQ" test_np_limit
test_np_other() { echo "$OSQ" > "$W/pull-fail"; KIND_PRELOAD=1 frun; want_rc 3; grep -qF "lookup registry-1.docker.io" <<<"$(NT)" || fail_if "the real error must be named: $(NT)"
  grep -qF "limit" <<<"$(NT)" && fail_if "not a limit"; }
t "[not-tested][neg] another download error -> exit 3 naming the real error, not the limit" "docker pull $OSQ" test_np_other
test_np_once() { echo "$KQI" > "$W/pull-once"; KIND_PRELOAD=1 FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 0; want_case $S "$PP" pass; want_case $C4 "$PL" pass; }
t "[not-tested][edge] the first try fails, the second works -> tested as usual" "-" test_np_once
test_np_copy() { echo helm-e2-t1-130-h4-control-plane > "$W/load-fail"; KIND_PRELOAD=1 FRESH_HELM="4 3" frun; want_rc 3
  grep -qF "the images could not be copied into the cluster: helm-e2-t1-130-h4-control-plane: import failed" <<<"$(NT)" || fail_if "reason: $(NT)"
  want_case $C4 "$PL" skip; want_case $C4 "install k8sosquery" skip; want_no_call "kind create cluster --name helm-e2-t1-130-h3"; want_no_call "kind create cluster --name helm-e2-t1-130-ng"; want_no_clusters
  new_world; echo helm-e2-t1-130-ng-worker > "$W/load-fail"; KIND_PRELOAD=1 FRESH_HELM=4 frun; want_rc 3; want_case $C4 "install k8sosquery" pass; want_case $CN "$PL" skip; want_no_clusters; }
t "[not-tested][neg] the images cannot be copied into a cluster (normal, node groups) -> the run stops, exit 3, clusters deleted" "-" test_np_copy
test_np_realfail() { echo helm-e2-t1-130-ng-worker > "$W/load-fail"; touch "$W/install-fail-k8sosquery"; KIND_PRELOAD=1 FRESH_HELM=4 frun; want_rc 1; want_text "FRESH INSTALL: FAILED"
  [ -n "$(NT)" ] || fail_if "the missing part must be named too"; }
t "[not-tested][neg] a chart failure before it -> still red, exit 1" "-" test_np_realfail
test_np_stale() { mkdir -p "$W/res"; echo old > "$W/res/fresh-install-not-tested.txt"; FRESH_HELM=4 FRESH_NODEGROUPS=0 frun; want_rc 0; [ -z "$(NT)" ] || fail_if "an old reason file must be removed"
  echo evil.io/x/miner:1 > "$W/render-image-k8sosquery"; KIND_PRELOAD=1 frun; want_rc 3; want_no_call "docker pull"; [ -z "$(NT)" ] || fail_if "a refused image is not a download problem"; }
t "[not-tested][edge] an old reason file is removed; a refused image stays 'refused' and nothing is downloaded" "-" test_np_stale

# ================================================================= SUMMARY ===
echo
echo "Fresh-install tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
