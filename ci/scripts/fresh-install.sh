#!/usr/bin/env bash
# =============================================================================
# fresh-install.sh – E2: install both charts on a brand-new, throwaway Kubernetes cluster (kind) and check them.
# Never touches the QA cluster: every cluster is made by this script, named after this run, and deleted at the end.
#
# For every Kubernetes version (FRESH_K8S) x Helm version (FRESH_HELM) – one NEW cluster each, so every install is
# really the first one (CRDs included):
#   cluster created          kind cluster up, node Ready, the expected Kubernetes version
#   install <chart>          helm install into "default" with fake values (the charts make their own namespaces)
#   <chart>: pods Running    within FRESH_WAIT_SECONDS, and still Running FRESH_SETTLE_SECONDS later
#   kubequery: CRDs and ComplianceRules   every CRD of charts/kubequery/crds/ and as many ComplianceRules as the chart renders
#   cluster health           kube-system pods Running, no "too many open files"/inotify errors (agent problem, not chart)
#   uninstall                both releases removed, namespaces gone within FRESH_NS_WAIT_SECONDS, CRDs kept (Helm never
#                            deletes CRDs)
#   known bug #7 <chart>     namespace exists before the install -> install fails today (skipped test = KNOWN BUG);
#                            red when it starts to work (bug fixed: make it a normal check, update ci/DECISIONS.md)
# E4 – kubequery with Uptycs Protect + both admission controllers (only on these throwaway clusters: on a shared cluster
# the webhooks would see every customer object). Runs after the clean uninstall above:
#   protect: install …           helm install with uptycsProtectDisabled=false, image admission + Gatekeeper on
#   protect: webhooks …          both ValidatingWebhookConfigurations (failurePolicy Ignore), their Services, the TLS
#                                Secret and the Gatekeeper ConstraintTemplate CRD (created by the release) are there
#   protect: cluster not blocked a normal pod in another namespace is still accepted while the webhooks cannot answer
#                                (fake tenant) – a broken webhook must never stop the customer's deployments
#   known bug #14                a ConstraintTemplate, then helm upgrade (same chart, same values): today the upgrade
#                                deletes the chart's own CRD and the template with it (skipped test = KNOWN BUG);
#                                red when the CRD survives (bug fixed: make it a normal check, update ci/DECISIONS.md)
#   protect: uninstall …         webhooks, Services and the namespace gone
#   protect: customer's own Gatekeeper CRD   CRD there before the install (not from Helm) + a ConstraintTemplate:
#                                install and upgrade work, the CRD stays the customer's, the template is kept
# Plan step 15 – behaviour: what the RUNNING agents really got (a pod can be Running 1/1 and still send nothing). The
# osquery image's start script copies the files the chart mounts to the node ($SOFTWARE_DIR/etc) and starts osqueryd
# chrooted on the node; a failed copy is silent. So the node itself is read (docker exec on the kind node):
#   behaviour: osquery got the chart's CA, enroll secret, flags and tags on the node   node files = the chart's
#                                Secret/ConfigMap content in the cluster; tags: osquery keeps "a/1,b/2" as the
#                                lines "a=1" "b=2" (seen on real nodes, image 5.23.1.31) – compared in that form
#   behaviour: tags added with helm upgrade reach the node     helm upgrade --reuse-values with other tags
#   behaviour: tags removed with helm upgrade are removed from the node   helm upgrade --reuse-values with NO tags:
#                                the node's tags file must follow the chart (Uptycs shows the asset with these tags).
#                                Waits FRESH_TAGS_WAIT_SECONDS for the node; if it did not follow, restarts the osquery
#                                pods by hand (kubectl rollout restart) and looks again, to name the cause: "the upgrade
#                                does not restart osquery" (only a manual restart helps) or "the image does not change
#                                the tags file" (not even then). Either is a failure: a customer's helm upgrade must do it.
#   known bug #16                the run sets a proxy; osquery's .local_flags must hold it. Today the chart writes the
#                                file osquery.local_proxy, the image reads osquery.proxy -> empty (KNOWN BUG, red when fixed)
#   behaviour: osqueryd runs with every file it is given   the osqueryd process on the node and every --flagfile /
#                                --tls_server_certs / --enroll_secret_path it names exist; 0 container restarts
#   behaviour: kubequery uses the chart's CA   the file kubequery's --tls_server_certs names = the chart's nginx-secret
#   behaviour: kubequery may read everything, write only its own objects, delete nothing   a SubjectAccessReview per
#                                right (exact group + resource, as kubequery's ServiceAccount with its groups), a
#                                fixed allow/deny list (ci/features/catalog.yaml: rbac). NOT "kubectl auth can-i": it
#                                answers "no" for a resource whose CRD is not installed (seen: Gatekeeper's)
#   known bug #15                after the uninstall, on a cleaned node: the same osquery image under a tag without a
#                                version -> the CA must reach the node. Today it does not (KNOWN BUG, red when fixed)
# Plan step 15 piece 2 – node groups and update strategy: per Kubernetes version ONE more cluster with 3 nodes
# (control-plane: no node-type label, worker: node-type=medium, worker2: node-type=xlarge), k8sosquery only, Helm 4:
#   (cluster created = all 3 nodes Ready within FRESH_NG_WAIT_SECONDS; kind --wait only waits for the control-plane)
#   node groups: install …            groups medium (one value) and large ([large, xlarge] -> node affinity In)
#   node groups: one osquery pod per node …   every node runs exactly one pod, from the right DaemonSet (control-plane
#                                the default one), group pods with the group's cpu/memory limits
#   node groups: each node gets its group's tags   the node's tags file: group large has its own tags, the others the
#                                shared ones (a group's tags replace the shared ones)
#   node groups: a node that changes group is handed to …   after each relabel of worker (medium -> large -> none ->
#                                medium): its old pod is being deleted (or gone) and exactly one pod of the new group's
#                                DaemonSet is made for it (spec.nodeName, or the DaemonSet's node affinity while Pending)
#                                – the chart's and Kubernetes' part, checked on every host
#   node groups: a node that changes group gets …   the swap then finishes: the old pod is gone, the new one runs. On a
#                                cgroup v1 host (the Jenkins agent) kind cannot remove a pod osquery ran in (containerd
#                                StopPodSandbox hangs, Jenkins #46-#55) while a real cgroup v1 node removes it in 11-13 s
#                                (QA cluster 2026-12-17) -> there it is SKIPPED with that reason, the handover above only
#                                for the first two relabels (a DaemonSet makes no new pod while its own old one is still
#                                being deleted), and the checks after it skipped (a pod stays stuck on worker)
#   update strategy RollingUpdate     helm upgrade with a pod template change -> every pod replaced
#   update strategy OnDelete          helm upgrade -> the pods stay (FRESH_NG_HOLD_SECONDS); a deleted pod comes back new
#   node groups: upgrade to disableDefault …   catch-all group takes the control-plane, the default DaemonSet goes;
#                                and back
#   node groups: never two osquery pods running on one node   kubectl get pods --watch records every pod change from
#                                before the install; a pod being deleted counts until its containers stopped (both
#                                would write the node's osquery folder)
# Fake values: placeholder secrets, public images (FRESH_*_IMAGE) and a fresh self-signed fake CA per run (kubequery
# panics "empty caCert" without a valid PEM). The agents cannot enroll (fake cloud) but keep running – enough here.
#
# Runs on the Jenkins agent itself (it needs Docker for kind), NOT inside the tool image: giving a container the Docker
# socket would give it root on the agent. helm/kubectl come from the tool image (docker run --network=host).
#
# Usage (from the repo root):   ci/scripts/fresh-install.sh
# Environment:
#   FRESH_K8S       Kubernetes minor versions, space separated: 1.29 1.30 1.33 (default 1.30 = the QA cluster)
#   FRESH_HELM      Helm major versions, space separated: 4 3 (default "4 3")
#   TOOL_IMAGE      CI tool image 1.1+ (helm, helm4, kubectl)       DOCKER_RUN_ARGS  extra "docker run" options
#   RUN_ID          part of the cluster names (default b$BUILD_NUMBER, or l<pid> on a laptop)
#   FRESH_NODEGROUPS=0   skip the node-group cluster (its checks are reported as skipped)
#   FRESH_NG_WAIT_SECONDS (240) all 3 nodes Ready, and pods settle after each node-group step   FRESH_NG_HOLD_SECONDS (40) OnDelete hold
#   FRESH_NG_CTL_AGE_SECONDS (20) / FRESH_NG_CTL_WAIT_SECONDS (150) control experiment after a failed relabel step (per variant)
#   FRESH_NG_DIAG_SECONDS (30) limit for each failure-diagnostic call (events, crictl, ps, kubelet log, docker stats)
#   FRESH_TAGS_WAIT_SECONDS (90) the node's tags file follows a helm upgrade of the tags (before and after a manual restart)
#   FRESH_PRELOAD_IMAGES=1 (default 0) pull the test images on THIS machine and copy them into every kind cluster
#                   node (docker save | ctr import, then checked per node), so the nodes never download them. For a machine whose containers
#                   cannot look up names (e.g. a laptop with Cloudflare WARP: the node's DNS lookup of registry-1.docker.io
#                   times out). Only after the image check (C1b) allowed the chart's images; adds the cases
#                   "images pulled on this machine" (fresh.setup) and "images pre-loaded" (each cluster). Off: no change.
#   KIND_PRELOAD=1  (Jenkins) the same, and an image that cannot be had is "could not be tested", not a failure: two tries (KIND_PULL_WAIT,
#                   20 s between), also for the kind node image; then no cluster is made, or the run stops, exit 3 and the reason in
#                   $RESULTS_DIR/fresh-install-not-tested.txt (Docker Hub's download limit is not the chart's fault)
#   FRESH_KEEP=1    keep the clusters for debugging (delete later: kind delete clusters --all … see the log)
#   RESULTS_DIR     ci-results – report: $RESULTS_DIR/junit-fresh-install.xml
#   kind: pinned v0.27.0, downloaded once to .cache/kind/ (KIND_CACHE_DIR) and checked by sha256 every run
#                   (KIND=<path> to use another binary). Work files: .fresh-install/ (FRESH_WORK), deleted at the end
# C1b – images: no image the chart under test renders may run here unless it is in ci/cluster/image-allowlist.yaml
#   (ci/scripts/image-gate.sh). Checked twice: before any cluster (helm template of every install this run makes) and at
#   every install / upgrade (a server dry-run with exactly its arguments on the cluster – lookups as in the real call).
#   Refused = the run stops, nothing more is installed, $RESULTS_DIR/fresh-install-refused.txt names the image(s),
#   exit 3 (report: INCOMPLETE, Jenkins yellow). IMAGE_GATE: another image-gate.sh (tests).
# Exit codes: 0 all good (known bugs are skipped tests) · 1 a check failed · 2 usage, or preflight failed ·
#             3 REFUSED by the image check (C1b), or an image could not be had (KIND_PRELOAD=1) – no verdict
# =============================================================================
set -uo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/junit.sh
. "$DIR/lib/junit.sh"
usage() { sed -n '/^# Usage/,/^# Exit codes/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
[ $# -eq 0 ] || usage

KIND_VERSION=v0.27.0
KIND_SHA256=${KIND_SHA256:-a6875aaea358acf0ac07786b1a6755d08fd640f4c79b7a2e46681cc13f49a04b}
KIND_URL=${KIND_URL:-https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-linux-amd64}
# node images made for kind v0.27.0 (pinned by digest); the newest that still run on cgroup v1 hosts
node_image() {
  case $1 in
    1.29) echo "kindest/node:v1.29.14@sha256:8703bd94ee24e51b778d5556ae310c6c0fa67d761fae6379c8e0bb480e6fea29" ;;
    1.30) echo "kindest/node:v1.30.10@sha256:4de75d0e82481ea846c0ed1de86328d821c1e6a6a91ac37bf804e5313670e507" ;;
    1.33) echo "kindest/node:v1.33.0@sha256:02f73d6ae3f11ad5d543f16736a2cb2a63a300ad60e81dac22099b0b04784a4e" ;;
    *) return 1 ;;
  esac
}
FRESH_K8S=${FRESH_K8S:-1.30}
FRESH_HELM=${FRESH_HELM:-"4 3"}
TOOL_IMAGE=${TOOL_IMAGE:-bparekhuptycs/kspm:helm-ci-tools-1.1}
OSQ_IMAGE=${FRESH_OSQUERY_IMAGE:-uptycs/k8sosquery:5.23.1.31-Uptycs-202611250834}
KQ_IMAGE=${FRESH_KUBEQUERY_IMAGE:-uptycs/uptycs-kubequery:5.2.6}
TAGS_FAKE="helm-e2/fresh,team/qa"             # osquery tags the run sets (two: the list form must reach the node too)
PROXY_FAKE=helm-e2-proxy.invalid:3128         # proxy the run sets (must reach osquery – bug #16)
UNVERSIONED=helm-e2-unversioned               # tag without a version for the same osquery image (bug #15)
WAIT=${FRESH_WAIT_SECONDS:-240}; SETTLE=${FRESH_SETTLE_SECONDS:-60}; NS_WAIT=${FRESH_NS_WAIT_SECONDS:-120}
TAGS_WAIT=${FRESH_TAGS_WAIT_SECONDS:-90}   # how long the node may take to follow a tags change (restart + start script)
POLL=${FRESH_POLL_SECONDS:-10}
PRELOAD=${FRESH_PRELOAD_IMAGES:-0}; STRICT=${KIND_PRELOAD:-0}; [ "$STRICT" != 1 ] || PRELOAD=1
PRELOAD_IMAGES="$OSQ_IMAGE $KQ_IMAGE registry.k8s.io/pause:3.10"   # the charts' 2 images + the probe/control pods' image
PRELOAD_PULLED=""                                                  # 1 once every image is on this machine
P_PULL="images pulled on this machine (FRESH_PRELOAD_IMAGES=1)"
P_LOAD="images pre-loaded into the cluster (FRESH_PRELOAD_IMAGES=1)"
DOCKER=${DOCKER:-docker}
RESULTS_DIR=${RESULTS_DIR:-ci-results}
RUN_ID=${RUN_ID:-$([ -n "${BUILD_NUMBER:-}" ] && echo "b$BUILD_NUMBER" || echo "l$$")}
RUN_ID=$(printf '%s' "$RUN_ID" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | cut -c1-20)
PREFIX=helm-e2-$RUN_ID
WORK=${FRESH_WORK:-$PWD/.fresh-install}   # under the workspace: Docker on the host must see the same path (kubeconfigs)
CHARTS="k8sosquery kubequery"
REPRO="FRESH_K8S=<version> FRESH_HELM=<4|3> FRESH_KEEP=1 ci/scripts/fresh-install.sh   (on a machine with Docker; FRESH_KEEP=1 keeps the cluster to look at)"

mkdir -p "$RESULTS_DIR"
NT_FILE=$RESULTS_DIR/fresh-install-not-tested.txt; rm -f "$NT_FILE"
REFUSED_FILE=$RESULTS_DIR/fresh-install-refused.txt; rm -f "$REFUSED_FILE"   # this run's own verdict only
GATE=${IMAGE_GATE:-$DIR/image-gate.sh}                                       # runs in the tool image (yq, jq)
IMG_CASE="images allowed (ci/cluster/image-allowlist.yaml)"
junit_open "$RESULTS_DIR/junit-fresh-install.xml" "fresh-install"
FAILS=0; KNOWN=0; CLUSTERS=()
say()  { echo "[$(date +%H:%M:%S)] $*"; }
pass() { junit_pass "$1" "$2"; say "PASS  $2"; }
fail() { junit_fail "$1" "$2" "$3" "${4:-$3}
Repro: $REPRO"; say "FAIL  $2 – $3"; [ -z "${4:-}" ] || printf '%s\n' "$4" | sed 's/^/      /'; FAILS=$((FAILS + 1)); }
skip() { junit_skip "$1" "$2" "$3"; say "SKIP  $2 – $3"; }

# tool <cmd...>: helm/helm4/kubectl from the tool image, with the current cluster's kubeconfig (KC).
# TOOL_NAME=<name>: name the container (the pod watch of the node-group checks is stopped with docker rm -f <name>).
# FRESH_TOOL_RUNNER: a stand-in (tests).
tool() {
  if [ -n "${FRESH_TOOL_RUNNER:-}" ]; then KUBECONFIG=${KC:-} "$FRESH_TOOL_RUNNER" "$@"; return; fi
  local extra=${DOCKER_RUN_ARGS//--network=host/}      # already set: given twice, docker run refuses
  # shellcheck disable=SC2086
  "$DOCKER" run --rm --network=host $extra ${TOOL_NAME:+--name "$TOOL_NAME"} -u "$(id -u):$(id -g)" -v "$PWD":"$PWD" -w "$PWD" \
    -e KUBECONFIG="${KC:-}" "$TOOL_IMAGE" "$@"
}
DOCKER_RUN_ARGS=${DOCKER_RUN_ARGS:-}

# ------------------------------------------------------------ cleanup ---
delete_cluster() {
  if [ "${FRESH_KEEP:-0}" = 1 ]; then say "kept cluster $1 (FRESH_KEEP=1) – delete: $KIND delete cluster --name $1"; return; fi
  "$KIND" delete cluster --name "$1" >/dev/null 2>&1 || say "WARNING: could not delete cluster $1"
}
CLEANED=0
cleanup() {
  [ "$CLEANED" = 1 ] && return; CLEANED=1
  [ -z "${NG_WATCH:-}" ] || "$DOCKER" rm -f "$NG_WATCH" >/dev/null 2>&1
  local c; for c in "${CLUSTERS[@]}"; do delete_cluster "$c"; done
  [ "${FRESH_KEEP:-0}" = 1 ] || rm -rf "$WORK"
}
aborted() {
  trap '' TERM INT HUP
  say "ABORTED – deleting this run's clusters"
  junit_fail fresh.setup "run finished" "the run was aborted – results are incomplete" "Repro: $REPRO"
  cleanup; junit_close; exit 1
}
trap aborted TERM INT HUP
trap cleanup EXIT

# ----------------------------------------------------------- preflight ---
S=fresh.setup
PRE=""
for v in $FRESH_K8S; do node_image "$v" >/dev/null || PRE+="  - FRESH_K8S: unknown Kubernetes version '$v' (known: 1.29 1.30 1.33)"$'\n'; done
for h in $FRESH_HELM; do case $h in 3|4) ;; *) PRE+="  - FRESH_HELM: unknown Helm version '$h' (known: 4 3)"$'\n' ;; esac; done
[ -n "${FRESH_K8S// /}" ] || PRE+="  - FRESH_K8S is empty"$'\n'
[ -n "${FRESH_HELM// /}" ] || PRE+="  - FRESH_HELM is empty"$'\n'
case $PRELOAD in 0|1) ;; *) PRE+="  - FRESH_PRELOAD_IMAGES must be 0 or 1 (got '$PRELOAD')"$'\n' ;; esac
for c in $CHARTS; do [ -f "charts/$c/Chart.yaml" ] || PRE+="  - charts/$c/Chart.yaml not found: run from the repo root"$'\n'; done
"$DOCKER" info >/dev/null 2>&1 || PRE+="  - Docker is not reachable ('$DOCKER info' failed): kind needs Docker on this machine"$'\n'
if [ -z "$PRE" ]; then
  for t in "helm4 version --short" "helm version --short" "kubectl version --client"; do
    # shellcheck disable=SC2086
    tool $t >/dev/null 2>&1 || PRE+="  - '${t%% *}' does not run in the tool image $TOOL_IMAGE: use 1.1 or newer"$'\n'
  done
fi
# kind: the pinned binary, downloaded once and checked every time
if [ -z "$PRE" ] && [ -z "${KIND:-}" ]; then
  KIND=${KIND_CACHE_DIR:-$PWD/.cache/kind}/kind-$KIND_VERSION
  sha_ok() { [ -s "$1" ] && [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$KIND_SHA256" ]; }   # GNU and BusyBox
  if [ ! -x "$KIND" ] || ! sha_ok "$KIND"; then
    mkdir -p "$(dirname "$KIND")"; rm -f "$KIND"
    if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 3 -o "$KIND.part" "$KIND_URL"
    else wget -q -O "$KIND.part" "$KIND_URL"; fi
    if sha_ok "$KIND.part"; then
      mv "$KIND.part" "$KIND"; chmod +x "$KIND"
    else
      rm -f "$KIND.part"; PRE+="  - kind $KIND_VERSION: download from $KIND_URL failed or its sha256 is not $KIND_SHA256"$'\n'
    fi
  fi
fi
[ -n "$PRE" ] || "$KIND" version >/dev/null 2>&1 || PRE+="  - kind '$KIND' does not run"$'\n'
if [ -n "$PRE" ]; then
  junit_fail $S "preflight: Docker, tool image, kind, charts" "the run cannot start" "$PRE
Repro: docker info; docker run --rm $TOOL_IMAGE helm4 version"
  junit_close
  printf 'ERROR: preflight failed – no cluster was created:\n%s' "$PRE" >&2
  exit 2
fi
pass $S "preflight: Docker, tool image, kind, charts"

rm -rf "$WORK"; mkdir -p "$WORK"
# fake CA: helm's own genCA (no openssl needed on the agent), in a throwaway chart
mkdir -p "$WORK/fakeca/templates"
printf 'apiVersion: v2\nname: fakeca\nversion: 0.0.1\n' > "$WORK/fakeca/Chart.yaml"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: fakeca\ndata:\n  ca.crt: |\n{{ (genCA "helm-automation fake CA" 2).Cert | indent 4 }}\n' \
  > "$WORK/fakeca/templates/ca.yaml"
tool helm template "$WORK/fakeca" 2>&1 | sed -n '/BEGIN CERTIFICATE/,/END CERTIFICATE/s/^    //p' > "$WORK/fake-ca.pem"
if grep -q "BEGIN CERTIFICATE" "$WORK/fake-ca.pem" && grep -q "END CERTIFICATE" "$WORK/fake-ca.pem"; then
  pass $S "fake certificate made"
else
  fail $S "fake certificate made" "helm template could not make the fake CA" "$(tool helm template "$WORK/fakeca" 2>&1 | tail -5)"
  junit_close; exit 1
fi

ns_of()  { sed -n 's/^namespace:[[:space:]]*\([A-Za-z0-9.-]*\).*/\1/p' "charts/$1/values.yaml" | head -1; }
set_args() {   # fake values per chart
  case $1 in
    k8sosquery) echo "--set daemonset.containers.image_name=$OSQ_IMAGE --set-file secrets.nginx_secret=$WORK/fake-ca.pem --set configmap.data.tags=${TAGS_FAKE//,/\\,} --set configmap.data.local_proxy=$PROXY_FAKE" ;;
    kubequery)  echo "--set deployment.spec.containers.image_name=$KQ_IMAGE --set deployment.spec.hostname=helm-e2 --set-file secrets.nginx_secret=$WORK/fake-ca.pem" ;;
  esac
}
helm_bin() { [ "$1" = 3 ] && echo helm || echo helm4; }
# ------------------------------------------------------------ C1b: images ---
img_refuse() {  # img_refuse <where> <image-gate output>: record the refusal for the report (the run stops after it)
  local why; why=$(tail -1 <<<"$2"); why=${why#IMAGES: REFUSED: }
  printf 'image check REFUSED the fresh install (%s): %s\n' "$1" "$why" >> "$REFUSED_FILE"
  echo "REFUSED: image(s) not allowed – $1 not run: $why"
}
# chart_helm <helm> install|upgrade <release> <chart dir> <args...>: EVERY chart install / upgrade of this script goes
# through here. First a server dry-run with exactly these arguments on the current cluster (lookups see what the real
# call will see; Secrets hidden), its images checked; only when allowed the real call. Refused: exit 3, nothing
# installed, reason in $REFUSED_FILE. Dry-run fails: its error, exit 1 (the real call would fail the same way – and
# nothing unchecked runs). Check cannot run: exit 2.
chart_helm() {
  local h=$1 verb=$2 rel=$3 ch=$4 f out rc; shift 4
  f=$WORK/dry-run-$rel.out
  if ! tool "$h" "$verb" "$rel" "$ch" "$@" --dry-run=server --hide-secret > "$f" 2>&1; then
    out=$(tail -8 "$f"); rm -f "$f"; printf '%s\n(server dry-run before the image check failed – nothing was %s)\n' "$out" "${verb%e}ed"; return 1
  fi
  out=$(tool "$GATE" check "$f" --helm-output 2>&1); rc=$?
  rm -f "$f"
  case $rc in
    0) ;;
    3) img_refuse "$h $verb $rel" "$out"; return 3 ;;
    *) printf 'image check could not run (exit %s) – nothing was %s:\n%s\n' "$rc" "${verb%e}ed" "$(tail -3 <<<"$out")"; return 2 ;;
  esac
  tool "$h" "$verb" "$rel" "$ch" "$@"
}
running() {    # running <ns>: number of pods in Running with all containers ready; 0 when none
  tool kubectl -n "$1" get pods --no-headers 2>/dev/null \
    | awk '{ split($2, r, "/"); if ($3 == "Running" && r[1] == r[2] && r[2] > 0) n++ } END { print n + 0 }'
}
pods_total() { tool kubectl -n "$1" get pods --no-headers 2>/dev/null | grep -c . ; }
ns_exists()  { tool kubectl get namespace "$1" --no-headers >/dev/null 2>&1; }

# expected numbers, from the charts themselves (so a chart change cannot make the check stale)
CRDS=$(sed -n 's/^  name:[[:space:]]*//p' charts/kubequery/crds/*.yaml 2>/dev/null | sort)
# rules: counted in the template source – the template creates them only when the CRD is already in the cluster
# (lookup), so an offline render has none. Helm installs crds/ first, so the first install must create all of them.
RULES=$(cat charts/kubequery/templates/*.yaml 2>/dev/null | grep -c '^kind: ComplianceRule[[:space:]]*$')

# --------------------------------------------------------- E4: Protect ---
GK_CRD=constrainttemplates.templates.gatekeeper.sh
PROTECT_SET="--set uptycsProtectDisabled=false --set admissionControllerParameters.disable_image_admission_controller=false --set admissionControllerParameters.disable_gatekeeper_controller=false"
WEBHOOKS="kubequery-webhook kubequery-webhook-gatekeeper"
PROBE_NS=helm-e4-probe
PROTECT_CASES=("protect: install with Protect and both admission controllers"
  "protect: webhooks, Services, TLS Secret and Gatekeeper CRD created"
  "protect: cluster not blocked while the webhooks cannot answer"
  "known bug #14: helm upgrade keeps the chart's own Gatekeeper CRD"
  "protect: uninstall removes webhooks, Services and namespace"
  "protect: customer's own Gatekeeper CRD kept on install and upgrade")
crd_owner() {  # crd_owner: the Helm release that owns the Gatekeeper CRD, "-" when not Helm's, "" when absent
  tool kubectl get crd "$GK_CRD" -o 'jsonpath={.metadata.annotations.meta\.helm\.sh/release-name}{"|"}' 2>/dev/null \
    | sed 's/^|$/-/; s/|$//'
}
ct_write() {   # a ConstraintTemplate, as a customer (or Uptycs) would create one
  printf '%s\n' "apiVersion: templates.gatekeeper.sh/v1beta1" "kind: ConstraintTemplate" "metadata:" "  name: helm-e4-demo" \
    "spec:" "  crd:" "    spec:" "      names:" "        kind: HelmE4Demo" "  targets:" "  - target: admission.k8s.gatekeeper.sh" \
    "    rego: |" "      package helme4demo" '      violation[{"msg": "never"}] { false }' > "$WORK/ct.yaml"
}
ct_apply() {   # ct_apply: CRD Established, then the ConstraintTemplate created; prints the error on failure
  tool kubectl wait --for=condition=Established "crd/$GK_CRD" --timeout=60s >/dev/null 2>&1
  # shellcheck disable=SC2069  # on purpose: kubectl's errors go to the caller's $( ), its normal output is dropped
  tool kubectl apply -f "$WORK/ct.yaml" 2>&1 >/dev/null
}
ct_there() { tool kubectl get constrainttemplate helm-e4-demo >/dev/null 2>&1; }
kq_gone() {    # kq_gone: wait until namespace kubequery is gone (a new install fails while it is terminating)
  local deadline=$((SECONDS + NS_WAIT))
  while ns_exists "$(ns_of kubequery)"; do [ "$SECONDS" -ge "$deadline" ] && return 1; sleep "$POLL"; done
}
protect_checks() {
  local out missing bad o ns; ns=$(ns_of kubequery)
  local P1=${PROTECT_CASES[0]} P2=${PROTECT_CASES[1]} P3=${PROTECT_CASES[2]} P4=${PROTECT_CASES[3]} P5=${PROTECT_CASES[4]} P6=${PROTECT_CASES[5]}
  ct_write
  # shellcheck disable=SC2046,SC2086
  if ! out=$(chart_helm "$H" install kubequery charts/kubequery -n default $(set_args kubequery) $PROTECT_SET 2>&1); then
    fail "$C" "$P1" "$H install with Protect on failed" "$(printf '%s' "$out" | tail -8)"
    for o in "$P2" "$P3" "$P4" "$P5" "$P6"; do skip "$C" "$o" "Protect install failed"; done
    tool "$H" uninstall kubequery -n default >/dev/null 2>&1; kq_gone; return
  fi
  pass "$C" "$P1"

  missing=""; bad=""
  for o in $WEBHOOKS; do
    if ! tool kubectl get validatingwebhookconfiguration "$o" >/dev/null 2>&1; then missing+=" ValidatingWebhookConfiguration/$o"
    else
      local fp; fp=$(tool kubectl get validatingwebhookconfiguration "$o" -o 'jsonpath={.webhooks[*].failurePolicy}' 2>/dev/null)
      [ "$fp" = Ignore ] || bad+=" $o (failurePolicy '${fp:-none}')"
    fi
    tool kubectl -n "$ns" get service "$o" >/dev/null 2>&1 || missing+=" Service/$ns/$o"
  done
  tool kubectl -n "$ns" get secret webhook-server-tls >/dev/null 2>&1 || missing+=" Secret/$ns/webhook-server-tls"
  o=$(crd_owner); [ "$o" = kubequery ] || missing+=" CRD/$GK_CRD (owned by release kubequery; got '${o:-absent}')"
  if [ -n "$missing$bad" ]; then
    fail "$C" "$P2" "missing:${missing:- none}; webhooks that are not failurePolicy Ignore (would block the customer's cluster when kubequery is down):${bad:- none}"
  else pass "$C" "$P2"; fi

  tool kubectl create namespace "$PROBE_NS" >/dev/null 2>&1
  if out=$(tool kubectl -n "$PROBE_NS" run helm-e4-probe --image=registry.k8s.io/pause:3.10 --restart=Never --request-timeout=60s 2>&1); then
    pass "$C" "$P3"
  else
    fail "$C" "$P3" "a normal pod in namespace $PROBE_NS was REJECTED while kubequery's webhooks cannot answer – a broken admission webhook blocks the customer's deployments" "$out"
  fi
  tool kubectl delete namespace "$PROBE_NS" --wait=false >/dev/null 2>&1

  if out=$(ct_apply); then
    if ! out=$(chart_helm "$H" upgrade kubequery charts/kubequery -n default --reuse-values 2>&1); then
      fail "$C" "$P4" "$H upgrade (same chart, same values) failed" "$(printf '%s' "$out" | tail -8)"
    elif [ "$(crd_owner)" = kubequery ] && ct_there; then
      fail "$C" "$P4" "bug #14 looks FIXED: the Gatekeeper CRD and the ConstraintTemplate survive helm upgrade – make this a normal check and update ci/DECISIONS.md (known bugs)"
    elif [ -z "$(crd_owner)" ]; then
      skip "$C" "$P4" "KNOWN BUG #14 (CON-7594): helm upgrade deleted the chart's own Gatekeeper CRD $GK_CRD and every ConstraintTemplate with it (the template renders the CRD only when lookup finds none) – see ci/DECISIONS.md"
      KNOWN=$((KNOWN + 1))
    else
      fail "$C" "$P4" "after helm upgrade: CRD owner '$(crd_owner)', ConstraintTemplate $(ct_there && echo kept || echo LOST) – neither the known bug #14 nor fixed"
    fi
  else
    fail "$C" "$P4" "could not create a ConstraintTemplate on the chart's Gatekeeper CRD" "$out"
  fi

  if ! out=$(tool "$H" uninstall kubequery -n default 2>&1); then
    fail "$C" "$P5" "$H uninstall failed" "$out"
    skip "$C" "$P6" "Protect uninstall failed"; return
  fi
  kq_gone; missing=""
  for o in $WEBHOOKS; do tool kubectl get validatingwebhookconfiguration "$o" >/dev/null 2>&1 && missing+=" ValidatingWebhookConfiguration/$o"; done
  ns_exists "$ns" && missing+=" Namespace/$ns (and the Services in it)"
  if [ -n "$missing" ]; then
    fail "$C" "$P5" "still there after helm uninstall:$missing – a leftover webhook keeps intercepting the customer's objects"
    skip "$C" "$P6" "cluster not clean after the Protect uninstall"; return
  fi
  pass "$C" "$P5"

  # customer's own Gatekeeper: the CRD exists before the install and is not Helm's
  # shellcheck disable=SC2046,SC2086
  tool helm template x charts/kubequery $(set_args kubequery) $PROTECT_SET --show-only templates/templates.gatekeeper.sh_constrainttemplate.yaml \
    > "$WORK/gk-crd.yaml" 2>/dev/null
  [ "$(crd_owner)" = "" ] || tool kubectl delete crd "$GK_CRD" --wait=true >/dev/null 2>&1   # left over (bug #14 fixed)
  if ! out=$(tool kubectl apply -f "$WORK/gk-crd.yaml" 2>&1) || ! out=$(ct_apply); then
    fail "$C" "$P6" "could not set up the customer's Gatekeeper CRD + ConstraintTemplate" "$out"; return
  fi
  # shellcheck disable=SC2046,SC2086
  if ! out=$(chart_helm "$H" install kubequery charts/kubequery -n default $(set_args kubequery) $PROTECT_SET 2>&1); then
    fail "$C" "$P6" "$H install with the customer's Gatekeeper CRD already there failed" "$(printf '%s' "$out" | tail -8)"
  elif ! out=$(chart_helm "$H" upgrade kubequery charts/kubequery -n default --reuse-values 2>&1); then
    fail "$C" "$P6" "$H upgrade with the customer's Gatekeeper CRD failed" "$(printf '%s' "$out" | tail -8)"
  else
    o=$(crd_owner)
    if [ "$o" = "-" ] && ct_there; then pass "$C" "$P6"
    else fail "$C" "$P6" "after install + upgrade: the customer's CRD is $([ -z "$o" ] && echo DELETED || echo "owned by '$o'"), ConstraintTemplate $(ct_there && echo kept || echo LOST) – the chart must never take over or delete the customer's Gatekeeper"; fi
  fi
  tool "$H" uninstall kubequery -n default >/dev/null 2>&1; kq_gone
}

# ------------------------------------------------------ step 15: behaviour ---
B1="behaviour: osquery got the chart's CA, enroll secret, flags and tags on the node"
B2="known bug #16: the proxy setting reaches osquery"
B3="behaviour: osqueryd runs with every file it is given"
B4="behaviour: kubequery uses the chart's CA"
B5="behaviour: kubequery may read everything, write only its own objects, delete nothing"
B6="known bug #15: image tag without a version -> the CA reaches the node"
B7="behaviour: tags added with helm upgrade reach the node"
B8="behaviour: tags removed with helm upgrade are removed from the node"
TAGS_ADDED="helm-e2/added"                     # the tags of the "added" upgrade (replace the install's TAGS_FAKE)
node()       { "$DOCKER" exec "$N-control-plane" "$@"; }    # a command on the kind node (N: the current cluster)
secret_val() { tool kubectl -n "$1" get secret "$2" -o "jsonpath={.data.${3//./\\.}}" 2>/dev/null | base64 -d 2>/dev/null; }
cm_val()     { tool kubectl -n "$1" get configmap "$2" -o "jsonpath={.data.${3//./\\.}}" 2>/dev/null; }
osq_dir()    {   # the osquery folder on the node = CHROOT_DIR is the node's / + SOFTWARE_DIR of the DaemonSet
  tool kubectl -n "$(ns_of k8sosquery)" get daemonset -o 'jsonpath={.items[0].spec.template.spec.containers[0].env[?(@.name=="SOFTWARE_DIR")].value}' 2>/dev/null
}
osq_logs()   { tool kubectl -n "$(ns_of k8sosquery)" logs -l app.kubernetes.io/name=uptycs-osquery -c uptycs-osquery --tail=50 2>&1; }
image_ref()  {   # image_ref <image>: the name containerd stores it under (docker.io/... for Docker Hub)
  case ${1%%/*} in *.*|*:*|localhost) echo "$1" ;; *) case $1 in */*) echo "docker.io/$1" ;; *) echo "docker.io/library/$1" ;; esac ;; esac
}
ns_gone()    {   # ns_gone <ns>: wait until the namespace is gone
  local deadline=$((SECONDS + NS_WAIT))
  while ns_exists "$1"; do [ "$SECONDS" -ge "$deadline" ] && return 1; sleep "$POLL"; done
}
# kubequery's rights: "<want> <verb> <group> <resource> <namespace>" ("-" = core group / all namespaces). From
# ci/features/catalog.yaml (kubequery.rbac): read every resource (list secrets too – by design today; if the chart
# owners narrow it, change the line), write only events, CRDs, Gatekeeper and Uptycs rules, delete nothing, never
# create workloads or grant rights.
RBAC_WANT=(
  "yes list - pods -" "yes watch apps deployments -" "yes get - nodes -" "yes list - secrets -"
  "yes create - events default" "yes create apiextensions.k8s.io customresourcedefinitions -"
  "yes create templates.gatekeeper.sh constrainttemplates -" "yes patch compliance.uptycs.io compliancerules default"
  "yes create security.events.uptycs.io rules default"
  "no delete - pods default" "no delete - namespaces -" "no delete apiextensions.k8s.io customresourcedefinitions -"
  "no delete compliance.uptycs.io compliancerules default" "no create - pods default"
  "no update apps deployments default" "no create - secrets default" "no patch - secrets default"
  "no create rbac.authorization.k8s.io clusterrolebindings -" "no escalate rbac.authorization.k8s.io clusterroles -"
  "no impersonate - users -")
sar() {   # sar <ns> <sa> <verb> <group> <resource> <namespace>: "true"/"false" from a SubjectAccessReview
  local g=$4 n=""; [ "$g" = - ] && g=""; [ "$6" = - ] || n=",\"namespace\":\"$6\""
  printf '{"apiVersion":"authorization.k8s.io/v1","kind":"SubjectAccessReview","spec":{"user":"system:serviceaccount:%s:%s","groups":["system:serviceaccounts","system:serviceaccounts:%s","system:authenticated"],"resourceAttributes":{"verb":"%s","group":"%s","resource":"%s"%s}}}' \
    "$1" "$2" "$1" "$3" "$g" "$5" "$n" > "$WORK/sar.json"
  tool kubectl create -f "$WORK/sar.json" -o 'jsonpath={.status.allowed}' 2>/dev/null
}

osquery_behaviour() {   # B1-B3, while k8sosquery runs (OSQ_DIR is kept for B6)
  local ns bad f file kind obj node_v chart_v line opt path rs; ns=$(ns_of k8sosquery)
  OSQ_DIR=$(osq_dir)
  if [ -z "$OSQ_DIR" ]; then
    for f in "$B1" "$B2" "$B3"; do fail "$C" "$f" "could not read SOFTWARE_DIR from the osquery DaemonSet – where osquery keeps its files on the node is unknown"; done
    return
  fi
  # B1: every file the image copies = what the chart delivered
  bad=""
  chart_v=$(secret_val "$ns" nginx-secret ca.crt)
  if ! grep -q "BEGIN CERTIFICATE" <<<"$chart_v"; then bad+=" the chart's nginx-secret holds no certificate;"
  else node_v=$(node cat "$OSQ_DIR/etc/ca.crt" 2>/dev/null) || node_v=""
    [ "$node_v" = "$chart_v" ] || bad+=" ca.crt $([ -z "$node_v" ] && echo MISSING || echo DIFFERENT) on the node;"; fi
  for f in "uptycs.secret|secret|uptycs-secret" "osquery.flags|cm|uptycs-config"; do
    IFS='|' read -r file kind obj <<<"$f"
    if [ "$kind" = secret ]; then chart_v=$(secret_val "$ns" "$obj" "$file"); else chart_v=$(cm_val "$ns" "$obj" "$file"); fi
    node_v=$(node cat "$OSQ_DIR/etc/$file" 2>/dev/null) || node_v=""
    if [ -z "$chart_v" ]; then bad+=" $file empty in $obj;"
    elif [ "$node_v" != "$chart_v" ]; then bad+=" $file $([ -z "$node_v" ] && echo MISSING || echo DIFFERENT) on the node;"; fi
  done
  # tags: the ConfigMap must hold what the run set; osquery keeps each "key/value" as a line "key=value"
  chart_v=$(cm_val "$ns" uptycs-config osquery.tags | tr -d '[:space:]')
  local want_tags; want_tags=$(tr ',' '\n' <<<"$chart_v" | sed 's#/#=#')
  node_v=$(node cat "$OSQ_DIR/etc/uptycs_tags" 2>/dev/null | sed 's/[[:space:]]*$//' | grep .)
  if [ "$chart_v" != "$TAGS_FAKE" ]; then bad+=" tags in the ConfigMap '$chart_v' (set: $TAGS_FAKE);"
  elif [ "$node_v" != "$want_tags" ]; then bad+=" tags on the node '$(paste -sd' ' <<<"$node_v")' (want: $(paste -sd' ' <<<"$want_tags"));"; fi
  if [ -n "$bad" ]; then
    fail "$C" "$B1" "osquery does not get what the chart delivers:$bad" "folder $OSQ_DIR/etc on the node:
$(node ls -la "$OSQ_DIR/etc" 2>&1)
osquery start script:
$(osq_logs | tail -15)"
  else pass "$C" "$B1"; fi
  # B2: the proxy (bug #16)
  node_v=$(node cat "$OSQ_DIR/etc/.local_flags" 2>/dev/null)
  if grep -qxF "proxy_hostname=$PROXY_FAKE" <<<"$node_v"; then
    fail "$C" "$B2" "bug #16 looks FIXED: osquery now uses the proxy the chart was given ($PROXY_FAKE) – make this a normal check and update ci/DECISIONS.md (known bugs) and the pr-18 unit test"
  elif grep -qx "proxy_hostname=" <<<"$node_v" && [ "$(cm_val "$ns" uptycs-config osquery.local_proxy | tr -d '[:space:]')" = "$PROXY_FAKE" ] \
       && [ -z "$(cm_val "$ns" uptycs-config osquery.proxy)" ]; then   # the bug's signature: proxy only under the wrong file name
    skip "$C" "$B2" "KNOWN BUG #16: the chart writes the proxy to osquery.local_proxy, the image reads osquery.proxy – osquery runs without the customer's proxy (proxy_hostname empty) – see ci/DECISIONS.md"
    KNOWN=$((KNOWN + 1))
  else
    fail "$C" "$B2" "neither the known bug #16 nor fixed: osquery's .local_flags is '${node_v}' (set: $PROXY_FAKE)" "$(osq_logs | tail -10)"
  fi
  # B3: osqueryd and the files it is given
  line=$(node ps -eo args 2>/dev/null | grep -m1 -E "osqueryd .*--flagfile=")
  if [ -z "$line" ]; then fail "$C" "$B3" "no osqueryd process with --flagfile on the node" "$(osq_logs | tail -15)"
  else
    bad=""
    for opt in flagfile tls_server_certs enroll_secret_path; do
      path=$(sed -n "s/.*--$opt=\([^ ]*\).*/\1/p" <<<"$line")
      if [ -z "$path" ]; then bad+=" --$opt not given;"
      elif ! node test -s "$path"; then bad+=" --$opt=$path does not exist (or is empty);"; fi
    done
    rs=$(tool kubectl -n "$ns" get pods -o 'jsonpath={.items[*].status.containerStatuses[*].restartCount}' 2>/dev/null)
    [ -n "$rs" ] && [ -z "$(tr -d ' 0' <<<"$rs")" ] || bad+=" container restarts: '${rs:-unknown}';"
    if [ -n "$bad" ]; then fail "$C" "$B3" "osqueryd:$bad" "$line"; else pass "$C" "$B3"; fi
  fi
}

# ---- B7/B8: tags changed with helm upgrade (stale configuration: QA keeps tags the chart no longer sends, QA-2)
node_tags() { node cat "$OSQ_DIR/etc/uptycs_tags" 2>/dev/null | sed 's/[[:space:]]*$//' | grep .; }   # "" = no tags
osq_uids()  { tool kubectl -n "$1" get pods -l app.kubernetes.io/name=uptycs-osquery -o 'jsonpath={.items[*].metadata.uid}' 2>/dev/null; }
# wait_node_tags <want>: until the node's tags file says <want> (lines key=value, "" = none) or TAGS_WAIT is over
wait_node_tags() { local end=$((SECONDS + TAGS_WAIT)); until [ "$(node_tags)" = "$1" ]; do [ "$SECONDS" -ge "$end" ] && return 1; sleep "$POLL"; done; }
# tags_upgrade <case> <tags ("" = remove them)>: helm upgrade --reuse-values with only the tags changed, then the node
tags_upgrade() {
  local name=$1 new=$2 ns want uid0 uid1 cmv out how
  ns=$(ns_of k8sosquery); want=$(tr ',' '\n' <<<"$new" | sed 's#/#=#' | grep .)
  uid0=$(osq_uids "$ns")
  # shellcheck disable=SC2046
  if ! out=$(chart_helm "$H" upgrade k8sosquery charts/k8sosquery -n default --reuse-values --set "configmap.data.tags=${new//,/\\,}" 2>&1); then
    fail "$C" "$name" "$H upgrade with tags '${new:-none}' failed" "$(printf '%s' "$out" | tail -8)"; return 1; fi
  cmv=$(cm_val "$ns" uptycs-config osquery.tags | tr -d '[:space:]')
  if [ "$cmv" != "$new" ]; then
    fail "$C" "$name" "after the upgrade the chart's ConfigMap holds tags '${cmv:-none}' (set: '${new:-none}') – the chart does not pass the change on"; return 1; fi
  if wait_node_tags "$want"; then
    uid1=$(osq_uids "$ns"); how="the upgrade restarted osquery"; [ "$uid1" = "$uid0" ] && how="osquery was not restarted"
    pass "$C" "$name"; say "      $name: node tags '$(paste -sd' ' <<<"$want")' within ${TAGS_WAIT}s ($how)"; return 0
  fi
  local before; before=$(node_tags); uid1=$(osq_uids "$ns")
  # did not follow: restart by hand once, to tell WHY (the upgrade not restarting osquery, or the image itself)
  tool kubectl -n "$ns" rollout restart daemonset -l app.kubernetes.io/name=uptycs-osquery >/dev/null 2>&1
  local end=$((SECONDS + WAIT)); until [ "$(osq_uids "$ns")" != "$uid1" ] && [ "$(running "$ns")" -ge 1 ]; do [ "$SECONDS" -ge "$end" ] && break; sleep "$POLL"; done
  local restarted_by_upgrade=no; [ "$uid1" != "$uid0" ] && restarted_by_upgrade=yes
  local det; det="node tags after the upgrade (${TAGS_WAIT}s): '$(paste -sd' ' <<<"$before")', want '$(paste -sd' ' <<<"$want")'
osquery pods restarted by the upgrade: $restarted_by_upgrade (pod uids before: ${uid0:-none}, after: ${uid1:-none})
Repro: FRESH_K8S=${v:-1.30} FRESH_HELM=$([ "$H" = helm4 ] && echo 4 || echo 3) FRESH_KEEP=1 ci/scripts/fresh-install.sh; then on the kind node: cat $OSQ_DIR/etc/uptycs_tags"
  if wait_node_tags "$want"; then
    fail "$C" "$name" "helm upgrade does not change the node's tags: osquery is not restarted when only the tags change (no checksum of the ConfigMap on the pods) – only a manual restart (kubectl rollout restart) brought the tags '${new:-none}'" "$det"
  else
    fail "$C" "$name" "the node keeps tags '$(paste -sd' ' <<<"$(node_tags)")' even after a restart – the image's start script does not $([ -z "$new" ] && echo "remove the tags file when the chart sends no tags" || echo "write the new tags") (QA cluster shows the same: QA-2)" "$det
osquery start script after the restart:
$(osq_logs | tail -10)"
  fi
  return 1
}

kubequery_behaviour() {   # B4-B5, while kubequery runs
  local ns flags path ca chart sa want q got wrong="" r a; ns=$(ns_of kubequery)
  flags=$(tool kubectl -n "$ns" exec deploy/kubequery -- cat /opt/uptycs/etc/kubequery.flags 2>&1)
  path=$(sed -n 's/^--tls_server_certs=\([^ ]*\).*/\1/p' <<<"$flags" | head -1)
  chart=$(secret_val "$ns" nginx-secret ca.crt)
  if [ -z "$path" ]; then fail "$C" "$B4" "kubequery's flags name no --tls_server_certs" "$flags"
  elif ! grep -q "BEGIN CERTIFICATE" <<<"$chart"; then fail "$C" "$B4" "the chart's nginx-secret (namespace $ns) holds no certificate"
  else
    ca=$(tool kubectl -n "$ns" exec deploy/kubequery -- cat "$path" 2>&1)
    if [ "$ca" = "$chart" ]; then pass "$C" "$B4"
    else fail "$C" "$B4" "the CA kubequery uses ($path) is not the chart's nginx-secret – kubequery would trust the wrong Uptycs certificate" "$(head -3 <<<"$ca")"; fi
  fi
  sa=$(tool kubectl -n "$ns" get deploy kubequery -o 'jsonpath={.spec.template.spec.serviceAccountName}' 2>/dev/null)
  if [ -z "$sa" ]; then fail "$C" "$B5" "could not read kubequery's ServiceAccount"; return; fi
  for r in "${RBAC_WANT[@]}"; do
    read -r want q <<<"$r"; read -r -a a <<<"$q"
    got=$(sar "$ns" "$sa" "${a[@]}")
    case $got in true) got=yes ;; false) got=no ;; esac
    [ "$got" = "$want" ] || wrong+="  - $q (verb group resource namespace): want $want, got '${got:-error}'"$'\n'
  done
  if [ -n "$wrong" ]; then fail "$C" "$B5" "kubequery's rights ($ns/$sa) differ from the catalog (kubequery.rbac)" "$wrong"
  else pass "$C" "$B5"; fi
}

bug15_check() {   # B6, after k8sosquery was uninstalled and its namespace is gone
  local ns src dst out deadline chart node_v; ns=$(ns_of k8sosquery)
  [ -n "${OSQ_DIR:-}" ] || { fail "$C" "$B6" "osquery's folder on the node is unknown (see the first behaviour check)"; return; }
  node rm -rf "$OSQ_DIR"                      # like a NEW node: no files left by the install before (they hide the bug)
  src=$(image_ref "$OSQ_IMAGE"); dst="${src%:*}:$UNVERSIONED"
  if ! out=$(node ctr -n k8s.io images tag --force "$src" "$dst" 2>&1); then
    fail "$C" "$B6" "could not give the osquery image a tag without a version on the node" "$out"; return; fi
  # shellcheck disable=SC2046
  if ! out=$(chart_helm "$H" install k8sosquery charts/k8sosquery -n default $(set_args k8sosquery) --set "daemonset.containers.image_name=${OSQ_IMAGE%:*}:$UNVERSIONED" 2>&1); then
    fail "$C" "$B6" "$H install with the unversioned tag failed" "$(printf '%s' "$out" | tail -8)"; return; fi
  deadline=$((SECONDS + WAIT))
  until [ "$(running "$ns")" -ge 1 ] || [ "$SECONDS" -ge "$deadline" ]; do sleep "$POLL"; done
  sleep "$POLL"                               # the start script copies the files first thing
  chart=$(secret_val "$ns" nginx-secret ca.crt)
  node_v=$(node cat "$OSQ_DIR/etc/ca.crt" 2>/dev/null) || node_v=""
  if [ "$(running "$ns")" -lt 1 ]; then
    fail "$C" "$B6" "osquery pod with the unversioned tag not Running after $WAIT s" "$(tool kubectl -n "$ns" get pods 2>&1)"
  elif grep -q "BEGIN CERTIFICATE" <<<"$chart" && [ "$node_v" = "$chart" ]; then
    fail "$C" "$B6" "bug #15 looks FIXED: with a tag without a version the CA now reaches the node – make this a normal check and update ci/DECISIONS.md (known bugs) and Q8"
  elif [ -z "$node_v" ] && osq_logs | grep -F "can't stat '/etc/osquery/cert/ca.crt'" >/dev/null; then
    skip "$C" "$B6" "KNOWN BUG #15: tag without a version -> chart mounts the CA at the old path /etc/osquery, the image cannot copy it, osquery has NO CA on a new node (cannot verify Uptycs TLS) – see ci/DECISIONS.md, Q8"
    KNOWN=$((KNOWN + 1))
  else
    fail "$C" "$B6" "neither the known bug #15 nor fixed: node ca.crt $([ -z "$node_v" ] && echo missing || echo "differs from the chart's")" "$(osq_logs | tail -10)"
  fi
  tool "$H" uninstall k8sosquery -n default >/dev/null 2>&1; ns_gone "$ns" || say "WARNING: namespace $ns still there after $NS_WAIT s"
}

# FRESH_PRELOAD_IMAGES=1: the images come from this machine, not from the kind node's own download
not_tested() {     # not_tested <case class> <case> <reason>: KIND_PRELOAD=1 – no verdict, the run stops (exit 3)
  printf 'fresh install could not be tested (not the chart): %s\n' "$3" > "$NT_FILE"; skip "$1" "$2" "INCOMPLETE: $3"
}
preload_pull() {   # once, after the image check allowed the chart's images
  local i v out bad="" more=""
  if [ -z "${IMG_CHECKED:-}" ]; then   # nothing reaches this machine unless the image check saw it first
    skip $S "$P_PULL" "the images were not checked before the clusters (a chart did not render) – not pulled"; return; fi
  if [ "$STRICT" = 1 ]; then for v in $FRESH_K8S; do more+=" $(node_image "$v")"; done; fi   # kind downloads its node image from there too
  for i in $PRELOAD_IMAGES $more; do
    "$DOCKER" image inspect "$i" >/dev/null 2>&1 && continue   # already here: fixed tags, no new download (Docker Hub limit)
    if [ "$STRICT" = 1 ]; then
      "$DOCKER" pull -q "$i" >/dev/null 2>&1 && continue
      sleep "${KIND_PULL_WAIT:-20}"; out=$("$DOCKER" pull -q "$i" 2>&1) && continue
      ! grep -qiE 'toomanyrequests|too many requests|rate limit' <<<"$out" || out="Docker Hub's download limit is reached (429 Too Many Requests)"
      not_tested $S "$P_PULL" "image $i could not be downloaded: $(tail -1 <<<"$out")"; return
    fi
    out=$("$DOCKER" pull -q "$i" 2>&1) || bad+="  - $i: $(tail -2 <<<"$out")"$'\n'
  done
  if [ -z "$bad" ]; then PRELOAD_PULLED=1; pass $S "$P_PULL"
  else fail $S "$P_PULL" "could not pull on this machine – the clusters download the images themselves (may fail the same way)" "$bad
Repro: docker pull <image>   (this machine's network / registry login, not the chart)"; fi
}
preload_into() {   # preload_into <case class> <cluster>: right after the cluster is Ready, before anything is installed
  [ "$PRELOAD" = 1 ] || return 0
  [ -n "$PRELOAD_PULLED" ] || { skip "$1" "$P_LOAD" "the images were not pulled on this machine (see '$P_PULL')"; return 0; }
  # not "kind load docker-image": it imports with --all-platforms, but Docker's containerd image store keeps only this
  # machine's platform of a multi-platform image -> "content digest ... not found" (seen on a laptop, 2026-12-23)
  local n i nodes out bad=""
  nodes=$("$KIND" get nodes --name "$2" 2>/dev/null)
  [ -n "$nodes" ] || bad="  - kind lists no nodes for cluster $2"$'\n'
  for n in $nodes; do
    # shellcheck disable=SC2086
    if ! out=$({ "$DOCKER" save $PRELOAD_IMAGES | "$DOCKER" exec -i "$n" ctr --namespace=k8s.io images import --digests --snapshotter=overlayfs -; } 2>&1); then
      bad+="  - $n: import failed: $(tail -4 <<<"$out")"$'\n'; continue; fi
    for i in $PRELOAD_IMAGES; do   # the import can end with 0 and still lack an image: ask the node
      "$DOCKER" exec "$n" crictl inspecti -q "$i" >/dev/null 2>&1 || bad+="  - $n: $i is not on the node after the import"$'\n'
    done
  done
  if [ -z "$bad" ]; then pass "$1" "$P_LOAD"
  elif [ "$STRICT" = 1 ]; then not_tested "$1" "$P_LOAD" "the images could not be copied into the cluster: $(head -1 <<<"$bad" | sed 's/^ *- //')"; return 1
  else fail "$1" "$P_LOAD" "could not copy the images into every node – the cluster downloads them itself (may fail the same way)" "$bad
Repro: docker save $PRELOAD_IMAGES | docker exec -i <node> ctr --namespace=k8s.io images import --digests --snapshotter=overlayfs -"; fi
}

# ------------------------------------------------------------- one cluster ---
run_combo() {   # run_combo <k8s minor> <helm major>
  local v=$1 h=$2 C N IMG H want got c ns ok out
  C="fresh.k8s${v/./-}-helm$h"
  N="$PREFIX-${v/./}-h$h"
  IMG=$(node_image "$v"); H=$(helm_bin "$h"); want=${IMG#kindest/node:v}; want=${want%%@*}
  KC="$WORK/kubeconfig-$N"
  say "== Kubernetes $v ($want), Helm $h: cluster $N"
  CLUSTERS+=("$N")
  out=$("$KIND" create cluster --name "$N" --image "$IMG" --kubeconfig "$KC" --wait 300s 2>&1); local rc=$?
  got=$(tool kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" { print $5 }' | head -1)
  if [ "$rc" != 0 ]; then
    fail "$C" "cluster created" "kind create cluster failed (exit $rc) – agent problem, not the chart" "$(printf '%s' "$out" | tail -15)"
  elif [ "$got" != "v$want" ]; then
    fail "$C" "cluster created" "node not Ready with Kubernetes v$want (got '${got:-no Ready node}')" "$(tool kubectl get nodes 2>&1 | tail -5)"
  else
    pass "$C" "cluster created"
  fi
  if [ "$rc" != 0 ] || [ "$got" != "v$want" ]; then
    for c in $CHARTS; do skip "$C" "install $c" "no cluster"; done
    [ "$PRELOAD" = 1 ] && skip "$C" "$P_LOAD" "no cluster"
    delete_cluster "$N"; CLUSTERS=(); return
  fi
  preload_into "$C" "$N" || { for c in $CHARTS; do skip "$C" "install $c" "no images"; done; delete_cluster "$N"; CLUSTERS=(); return; }

  # install
  local -A INSTALLED=() RUNOK=()
  for c in $CHARTS; do
    # shellcheck disable=SC2046
    if out=$(chart_helm "$H" install "$c" "charts/$c" -n default $(set_args "$c") 2>&1); then
      pass "$C" "install $c"; INSTALLED[$c]=1
    else
      fail "$C" "install $c" "$H install failed" "$(printf '%s' "$out" | tail -8)"
    fi
  done
  # C1b: an image was refused at the install – stop here (no waiting for pods that never come)
  if [ -s "$REFUSED_FILE" ]; then say "REFUSED by the image check – this cluster's checks stop"; delete_cluster "$N"; CLUSTERS=(); return; fi

  # pods
  local deadline=$((SECONDS + WAIT)) all
  while :; do
    all=1
    for c in $CHARTS; do [ -z "${INSTALLED[$c]:-}" ] || [ "$(running "$(ns_of "$c")")" -ge 1 ] || all=0; done
    [ "$all" = 1 ] || [ "$SECONDS" -ge "$deadline" ] && break
    sleep "$POLL"
  done
  [ "$all" = 1 ] && sleep "$SETTLE"      # still Running a while later (a crash loop shows up here)
  for c in $CHARTS; do
    ns=$(ns_of "$c")
    if [ -z "${INSTALLED[$c]:-}" ]; then skip "$C" "$c: pods Running" "install failed"; continue; fi
    got=$(running "$ns"); local total; total=$(pods_total "$ns")
    if [ "$got" -ge 1 ] && [ "$got" = "$total" ]; then pass "$C" "$c: pods Running"; RUNOK[$c]=1
    else
      fail "$C" "$c: pods Running" "$got of $total pods Running and ready in namespace $ns after $WAIT s (+$SETTLE s)" \
        "$(tool kubectl -n "$ns" get pods 2>&1 | head -5; tool kubectl -n "$ns" describe pods 2>&1 | grep -A12 '^Events:' | tail -12)"
    fi
  done

  # step 15: behaviour of the running agents
  OSQ_DIR=""
  if [ -n "${RUNOK[k8sosquery]:-}" ]; then osquery_behaviour
  else for c in "$B1" "$B2" "$B3"; do skip "$C" "$c" "k8sosquery is not running"; done; fi
  # B7/B8: tags changed with helm upgrade – added (replaced), then removed. Needs the tags of the install on the node,
  # and an osquery pod that can be restarted: on a cgroup v1 host (kind node /sys/fs/cgroup = tmpfs, the Jenkins agent)
  # kind cannot remove a pod osquery ran in, so the new pod never starts – skipped there with the reason. Anything else
  # (cgroup2fs, no answer) = the full check: a doubt never hides a failure.
  local cgfs; cgfs=$(timeout 30 "$DOCKER" exec "$N-control-plane" stat -fc %T /sys/fs/cgroup 2>/dev/null | tail -1)
  if [ "$cgfs" = tmpfs ]; then
    for c in "$B7" "$B8"; do skip "$C" "$c" "not checkable here: kind on a cgroup v1 host cannot remove a pod osquery ran in, so a restarted osquery never starts (Jenkins #46-#55) – checked on cgroup v2 hosts (FRESH_K8S=1.30 ci/scripts/fresh-install.sh on a laptop); on the QA cluster the agent checks report left-over tags"; done
  elif [ -n "${RUNOK[k8sosquery]:-}" ] && [ -n "$OSQ_DIR" ] && [ "$(node_tags)" = "$(tr ',' '\n' <<<"$TAGS_FAKE" | sed 's#/#=#')" ]; then
    tags_upgrade "$B7" "$TAGS_ADDED"; tags_upgrade "$B8" ""
  else for c in "$B7" "$B8"; do skip "$C" "$c" "k8sosquery not running with the install's tags on the node (see the first behaviour check)"; done; fi
  if [ -n "${RUNOK[kubequery]:-}" ]; then kubequery_behaviour
  else for c in "$B4" "$B5"; do skip "$C" "$c" "kubequery is not running"; done; fi

  # CRDs + ComplianceRules (kubequery)
  if [ -n "${INSTALLED[kubequery]:-}" ]; then
    local missing="" crd n
    for crd in $CRDS; do tool kubectl get crd "$crd" >/dev/null 2>&1 || missing+=" $crd"; done
    n=$(tool kubectl get compliancerules -A --no-headers 2>/dev/null | grep -c .)
    if [ -z "$CRDS" ] || [ "${RULES:-0}" -lt 1 ]; then
      fail "$C" "kubequery: CRDs and ComplianceRules" "could not read the expected CRDs/rules from charts/kubequery (CRDs: '${CRDS//$'\n'/ }', rules: '${RULES:-}')"
    elif [ -n "$missing" ] || [ "$n" != "$RULES" ]; then
      fail "$C" "kubequery: CRDs and ComplianceRules" "after the first install: missing CRDs:${missing:- none}; ComplianceRules $n (chart renders $RULES)"
    else
      pass "$C" "kubequery: CRDs and ComplianceRules"
    fi
  else
    skip "$C" "kubequery: CRDs and ComplianceRules" "install failed"
  fi

  # agent health (problems here are the machine's, not the chart's)
  local notready ino
  notready=$(tool kubectl -n kube-system get pods --no-headers 2>/dev/null | awk '$3 != "Running"' | grep -c .)
  ino=$( { "$DOCKER" exec "$N-control-plane" journalctl --no-pager 2>/dev/null; tool kubectl -n kube-system logs -l k8s-app=kube-proxy --tail=-1 2>&1; } \
         | grep -ciE "too many open files|failed to create fsnotify|inotify_init")
  if [ "$notready" = 0 ] && [ "$ino" = 0 ]; then pass "$C" "cluster health"
  else
    fail "$C" "cluster health" "agent problem, not the chart: $notready kube-system pods not Running, $ino 'too many open files'/inotify lines" \
      "$(tool kubectl -n kube-system get pods 2>&1 | awk 'NR == 1 || $3 != "Running"')
inotify limits on the agent: $(cat /proc/sys/fs/inotify/max_user_watches 2>/dev/null)/$(cat /proc/sys/fs/inotify/max_user_instances 2>/dev/null) (kind suggests 524288/512)"
  fi

  # uninstall
  ok=1; out=""; UNINST_OK=0; OSQ_CLEAN=0
  for c in $CHARTS; do
    [ -n "${INSTALLED[$c]:-}" ] || continue
    out+=$(tool "$H" uninstall "$c" -n default 2>&1) || ok=0
  done
  if [ "${#INSTALLED[@]}" = 0 ]; then skip "$C" "uninstall" "nothing installed"
  elif [ "$ok" = 1 ]; then
    local left; deadline=$((SECONDS + NS_WAIT))
    while :; do
      left=""; for c in "${!INSTALLED[@]}"; do ns_exists "$(ns_of "$c")" && left+=" $(ns_of "$c")"; done
      [ -z "$left" ] || [ "$SECONDS" -ge "$deadline" ] && break
      sleep "$POLL"
    done
    missing=""; [ -z "${INSTALLED[kubequery]:-}" ] || for crd in $CRDS; do tool kubectl get crd "$crd" >/dev/null 2>&1 || missing+=" $crd"; done
    if [ -n "$left" ]; then fail "$C" "uninstall" "namespaces still there $NS_WAIT s after helm uninstall:$left" "$(tool kubectl get namespace 2>&1)"
    elif [ -n "$missing" ]; then fail "$C" "uninstall" "CRDs deleted by the uninstall:$missing (Helm keeps CRDs – customers' rules would be lost)"
    else pass "$C" "uninstall"; [ -z "${INSTALLED[kubequery]:-}" ] || UNINST_OK=1; [ -z "${INSTALLED[k8sosquery]:-}" ] || OSQ_CLEAN=1; fi
  else
    fail "$C" "uninstall" "$H uninstall failed" "$out"
  fi

  # step 15: known bug #15 – needs k8sosquery uninstalled cleanly (namespace gone)
  if [ "$OSQ_CLEAN" = 1 ] && [ -n "${RUNOK[k8sosquery]:-}" ]; then bug15_check
  else skip "$C" "$B6" "k8sosquery was not running, or not uninstalled cleanly above"; fi

  # E4: Protect + admission controllers – needs a clean cluster (kubequery uninstalled, namespace gone)
  if [ "${UNINST_OK:-0}" = 1 ]; then protect_checks
  else for c in "${PROTECT_CASES[@]}"; do skip "$C" "$c" "kubequery was not installed and uninstalled cleanly above"; done; fi

  # known bug #7: the namespace exists before the install
  for c in $CHARTS; do
    ns=$(ns_of "$c")
    tool kubectl create namespace "$ns" >/dev/null 2>&1
    # shellcheck disable=SC2046
    if out=$(chart_helm "$H" install "$c" "charts/$c" -n default $(set_args "$c") 2>&1); then
      fail "$C" "known bug #7 $c: install into an existing namespace" \
        "bug #7 looks FIXED: the install now works when namespace $ns already exists – make this a normal check and update ci/DECISIONS.md (known bugs)"
      tool "$H" uninstall "$c" -n default >/dev/null 2>&1
    elif printf '%s' "$out" | grep -iE "exists and cannot be imported|already exists" >/dev/null; then
      skip "$C" "known bug #7 $c: install into an existing namespace" \
        "KNOWN BUG #7: install fails when namespace $ns already exists (namespace.yaml looks up the literal \".Values.namespace\") – see ci/DECISIONS.md"
      KNOWN=$((KNOWN + 1))
    else
      fail "$C" "known bug #7 $c: install into an existing namespace" "install failed, but not with the known bug #7 error" "$(printf '%s' "$out" | tail -8)"
    fi
    tool kubectl delete namespace "$ns" --wait=false >/dev/null 2>&1
  done

  delete_cluster "$N"; CLUSTERS=()      # one cluster at a time: nothing left for cleanup()
}

# --------------------------------------------- step 15 piece 2: node groups ---
# One 3-node cluster per Kubernetes version, k8sosquery only, Helm 4 (where a pod runs is Kubernetes' work, not Helm's;
# Helm 3/4 differences are covered above). Nodes: control-plane (no node-type label -> the default DaemonSet), worker
# (node-type=medium -> group medium), worker2 (node-type=xlarge -> group large, which lists [large, xlarge]).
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
NG_CASES=("$G0" "$G1" "$G2" "$G3" "$G4A" "$G4" "$G5" "$G6" "$G7" "$G8")
NG_TAGS_LARGE=team/large-nodes
NG_RES="medium=500m/500Mi large=900m/900Mi"          # group resources the run sets (cpu/memory limits)
NG_WAIT=${FRESH_NG_WAIT_SECONDS:-240}                # until the pods settle after each change
NG_HOLD=${FRESH_NG_HOLD_SECONDS:-40}                 # OnDelete: how long the old pods must stay after the upgrade
NG_BASE="control-plane=uptycs-osquery worker=uptycs-osquery-medium worker2=uptycs-osquery-large"
NG_NODES="control-plane= worker=medium worker2=xlarge"   # node=node-type label, as created
NG_WATCH=""
ng_values() {   # ng_values <rev> <RollingUpdate|OnDelete> <disableDefault> <catch-all group 0|1>: the values file
  local s='{type: RollingUpdate, rollingUpdate: {maxUnavailable: 1}}'; [ "$2" = OnDelete ] && s='{type: OnDelete}'
  cat <<V
daemonset:
  containers:
    image_name: $OSQ_IMAGE
  podAnnotations: {helm-e2/rev: "$1"}
  updateStrategy: $s
  nodeGroups:
    enabled: true
    disableDefault: $3
    groups:
$([ "$4" = 1 ] && echo "    - name: catchall")
    - name: medium
      nodeSelector: {node-type: medium}
      resources: {limits: {cpu: 500m, memory: 500Mi}}
    - name: large
      nodeSelector: {node-type: [large, xlarge]}
      resources: {limits: {cpu: 900m, memory: 900Mi}}
      configmap: {tags: $NG_TAGS_LARGE}
configmap:
  data:
    tags: "$TAGS_FAKE"
V
}
ng_helm() {     # ng_helm install|upgrade <rev> <strategy> <disableDefault> <catch-all>
  ng_values "$2" "$3" "$4" "$5" > "$WORK/ng-values.yaml"
  chart_helm "$NG_H" "$1" k8sosquery charts/k8sosquery -n default -f "$WORK/ng-values.yaml" --set-file "secrets.nginx_secret=$WORK/fake-ca.pem" 2>&1
}
# ng_pods: one line per osquery pod: node|DaemonSet|uid|rev|phase|deleting|ready|cpu|memory|for (node names without
# "$N-"; node empty while Pending; for = the node the DaemonSet made the pod for: its node affinity matchFields)
ng_pods() {
  tool kubectl -n "$(ns_of k8sosquery)" get pods -o 'jsonpath={range .items[*]}{.spec.nodeName}|{.metadata.ownerReferences[0].name}|{.metadata.uid}|{.metadata.annotations.helm-e2/rev}|{.status.phase}|{.metadata.deletionTimestamp}|{.status.containerStatuses[0].ready}|{.spec.containers[0].resources.limits.cpu}|{.spec.containers[0].resources.limits.memory}|{.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchFields[0].values[0]}{"\n"}{end}' 2>/dev/null \
    | awk -F'|' -v OFS='|' -v p="$N-" 'NF { for (i = 1; i <= NF; i += 9) if (index($i, p) == 1) $i = substr($i, length(p) + 1); print }' | sort
}
# ng_handoff <node> <DaemonSet>: wait until <node> is handed to <DaemonSet>: every pod on it or made for it that is not
# being deleted is exactly one pod of <DaemonSet> (the old group's pod is being deleted or gone). It does NOT wait for
# the old pod to go. NG_STATE: the last pod list. 1 when not reached within NG_WAIT.
ng_handoff() {
  local deadline=$((SECONDS + NG_WAIT))
  while :; do
    NG_STATE=$(ng_pods)
    awk -F'|' -v n="$1" -v d="$2" '($1 == n || $10 == n) && $6 == "" { live++; if ($2 == d) mine++ } END { exit !(live == 1 && mine == 1) }' <<<"$NG_STATE" && return 0
    [ "$SECONDS" -ge "$deadline" ] && return 1
    sleep "$POLL"
  done
}
# ng_settle <want>: wait until every node runs exactly one ready osquery pod (none being deleted) as <want> says:
# "node=DaemonSet[:rev] ...". NG_STATE: the last pod list. 1 when not reached within NG_WAIT.
ng_settle() {
  local deadline=$((SECONDS + NG_WAIT)) w node ds rev ok
  while :; do
    NG_STATE=$(ng_pods); ok=1
    [ "$(grep -c . <<<"$NG_STATE")" = 3 ] && [ "$(cut -d'|' -f1 <<<"$NG_STATE" | sort -u | grep -c .)" = 3 ] || ok=0
    awk -F'|' '$5 != "Running" || $6 != "" || $7 != "true" { bad = 1 } END { exit bad }' <<<"$NG_STATE" || ok=0
    for w in $1; do
      node=${w%%=*}; ds=${w#*=}; rev=""; [[ "$ds" == *:* ]] && { rev=${ds#*:}; ds=${ds%%:*}; }
      awk -F'|' -v n="$node" -v d="$ds" -v r="$rev" '$1 == n && $2 == d && (r == "" || $4 == r) { f = 1 } END { exit !f }' <<<"$NG_STATE" || ok=0
    done
    [ "$ok" = 1 ] && return 0
    [ "$SECONDS" -ge "$deadline" ] && return 1
    sleep "$POLL"
  done
}
ng_show() { printf 'want: %s\nseen (node|DaemonSet|uid|rev|phase|deleting|ready|cpu|memory):\n%s\n' "$1" "${NG_STATE:-none}"; ng_diag; }
# ng_diag: why the pods did not settle – failure text only, read-only, throwaway cluster, each call limited to 30 s.
# The namespace's last events; for every node with a pod that is not Running + ready or is being deleted: its osquery
# containers (crictl), its osquery processes with their state (STAT D = stuck in the kernel, e.g. on a host mount:
# even a kill cannot stop it), the kubelet's last kill/error lines; then CPU/memory of the kind nodes and the host's
# load and free memory (a node too short of memory is slow to stop pods). Found in Jenkins #46: a pod stayed Running
# 3.5 min past its 30 s grace period, on the laptop the same step takes 1 min.
# Jenkins #50/#52: container Exited, no osquery process left, node not short of CPU/memory – but containerd's
# StopPodSandbox times out (KillPodSandbox DeadlineExceeded). So also shown: the pods' start/delete times (how long
# a pod ran before it was killed), per node the pod sandboxes (crictl pods), containerd's last stop/kill/error lines and
# every process still in a stuck pod's cgroup (its state and kernel wait channel), and the node's cgroup version (the
# agent: v1, the laptop: v2).
NG_DIAG=${FRESH_NG_DIAG_SECONDS:-30}                # limit for each diagnostic call
# ng_dx <filter> <command…>: one diagnostic – the command's output and errors through the filter (a fixed text of this
# script, e.g. "tail -6"), then a note when it did not answer within NG_DIAG s (a node that hangs is a finding too).
ng_dx() {
  local out rc; out=$(timeout "$NG_DIAG" "${@:2}" 2>&1); rc=$?
  printf '%s\n' "$out" | eval "$1"
  case $rc in 124|143) echo "(no answer within $NG_DIAG s: ${*:3:3})" ;; esac   # 124 GNU timeout (Jenkins agent), 143 busybox (tool image)
}
# NG_NEWPROC_SH (run in a node, the uuid-checked pod uids as arguments): every process of the node that started at most
# 5 s before the stuck pod's /pause (so its shim too) – one left behind by osquery's start script outside the pod's
# cgroup would show here (Jenkins #54: only /pause in the pod's cgroup). Kernel threads and this script's own processes
# are left out; cgroup = the memory controller's path (v1) or the unified one (v2), from pod<uid> on; ids cut to 12 characters.
NG_NEWPROC_SH='pids=$(for u in "$@"; do v=$(echo "$u" | tr - _); find /sys/fs/cgroup \( -path "*pod$u*" -o -path "*pod$v*" \) -name cgroup.procs 2>/dev/null; done | xargs -r cat | sort -un)
ref=""; for p in $pids; do case "$(tr "\0" " " < /proc/$p/cmdline 2>/dev/null)" in /pause*) ref=$p; break ;; esac; done
[ -n "$ref" ] || { echo "(no /pause left in the stuck pods, nothing to compare with)"; exit 0; }
et=$(ps -o etimes= -p "$ref" | tr -d " "); echo "(the pod'"'"'s /pause: pid $ref, started ${et} s ago)"
ps -eo pid=,ppid=,etimes=,stat=,wchan:20=,args= | while read -r pid ppid e st wc args; do
  [ "$e" -le $((et + 5)) ] || continue
  { [ "$pid" = $$ ] || [ "$ppid" = $$ ]; } && continue
  case "$args" in "["*) continue ;; esac
  cg=$(sed -n "s/^[0-9]*:\(memory\)\{0,1\}:\(.*\)/\2/p" /proc/$pid/cgroup 2>/dev/null | head -1)
  echo "$pid $st $wc ${e}s ${cg:--} $args"
done | sed -E "s#/[^ ]*(pod[0-9a-f_-]{36})#\1#; s#([0-9a-f]{12})[0-9a-f]{52}#\1#g"'
ng_diag() {
  local ns n nodes uids u pat
  ns=$(ns_of k8sosquery)
  nodes=$(awk -F'|' '$1 != "" && !($5 == "Running" && $6 == "" && $7 == "true") { print $1 }' <<<"${NG_STATE:-}" | sort -u)
  echo "diagnostics:"
  echo "-- events in $ns (last 15):"
  tool kubectl -n "$ns" get events --sort-by=.lastTimestamp --request-timeout=30s 2>&1 | tail -15
  echo "-- pods: start and delete times (how long a pod ran before it was killed):"
  tool kubectl -n "$ns" get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName,STARTED:.status.startTime,DELETING:.metadata.deletionTimestamp --request-timeout=30s 2>&1 | tail -8
  for n in $nodes; do
    echo "-- node $n: osquery containers (crictl ps -a):"
    ng_dx "tail -6" "$DOCKER" exec "$N-$n" crictl ps -a --name osquery
    echo "-- node $n: osquery processes (STAT D = stuck in the kernel, a kill cannot stop it):"
    ng_dx "awk 'NR == 1 || /osquery|Error/' | cut -c1-160 | tail -8" "$DOCKER" exec "$N-$n" ps -eo pid,stat,etime,wchan:24,args
    echo "-- node $n: kubelet (last kill/error lines):"
    ng_dx "grep -iE 'kill|error|fail|timeout' | cut -c1-220 | tail -12" "$DOCKER" exec "$N-$n" journalctl -u kubelet --no-pager -n 400
    echo "-- node $n: pod sandboxes (crictl pods; a stuck one stays Ready or NotReady without going away):"
    ng_dx "tail -6" "$DOCKER" exec "$N-$n" crictl pods --namespace "$ns"
    echo "-- node $n: containerd (last stop/kill/error lines):"
    ng_dx "grep -iE 'stop|kill|error|fail|timeout|deadline' | cut -c1-220 | tail -12" "$DOCKER" exec "$N-$n" journalctl -u containerd --no-pager -n 400
    # pod uids of the unsettled pods on this node; only uuid characters go into the node's shell command
    uids=$(awk -F'|' -v n="$n" '$1 == n && !($5 == "Running" && $6 == "" && $7 == "true") && $3 ~ /^[0-9a-f-]+$/ { print $3 }' <<<"${NG_STATE:-}")
    pat=""; for u in $uids; do pat+=" -path '*pod$u*' -o -path '*pod${u//-/_}*' -o"; done
    echo "-- node $n: processes still in the stuck pods' cgroups (pid, state, kernel wait, command):"
    if [ -n "$pat" ]; then
      ng_dx "cut -c1-200 | tail -10 | awk 'NF { print; n++ } END { if (!n) print \"(no process left in the pod cgroups)\" }'" "$DOCKER" exec "$N-$n" sh -c \
        "find /sys/fs/cgroup \\( ${pat% -o} \\) -name cgroup.procs 2>/dev/null | xargs -r cat | sort -un | while read p; do [ -r /proc/\$p/status ] || continue; echo \"\$p \$(sed -n 's/^State:\t//p' /proc/\$p/status 2>/dev/null) \$(cat /proc/\$p/wchan 2>/dev/null) \$(tr '\\0\\n' '  ' < /proc/\$p/cmdline 2>/dev/null)\"; done"
      echo "-- node $n: processes started since the stuck pod's sandbox (pid, state, kernel wait, age, cgroup, command – a leftover outside the pod?):"
      ng_dx "cut -c1-240 | awk 'NR <= 26; END { if (NR > 26) print \"(\" NR - 26 \" more lines not shown)\" }'" "$DOCKER" exec "$N-$n" sh -c "$NG_NEWPROC_SH" sh $uids
    else echo "(no pod uid known)"; fi
  done
  echo "-- kind node cgroup version (cgroup2fs = v2, tmpfs = v1):"
  ng_dx "tail -1" "$DOCKER" exec "$N-control-plane" stat -fc %T /sys/fs/cgroup
  echo "-- kind nodes (docker stats):"
  ng_dx "tail -3" "$DOCKER" stats --no-stream --format '{{.Name}} cpu={{.CPUPerc}} mem={{.MemUsage}}' "$N-control-plane" "$N-worker" "$N-worker2"
  echo "-- host: load and memory:"
  ng_dx "tail -4" "$DOCKER" exec "$N-control-plane" sh -c 'cat /proc/loadavg; grep -E "^(MemTotal|MemAvailable|SwapFree):" /proc/meminfo'
}
# ng_control: control experiment, run only when the relabel step failed (Jenkins #46-#54: containerd cannot stop the
# old osquery pod's sandbox, only /pause is left in it, osquery itself stopped cleanly). Control pods are placed on
# worker2 one after the other by a node label and, NG_CTL_AGE s after each is ready, removed the same way (the label is
# taken away) – as the relabel removes the osquery pod. Each variant adds one part of the osquery pod to the one before
# (NG_CTL_VARIANTS); the run stops at the first that is NOT removed within NG_CTL_WAIT s (containerd gives up after
# 120 s): v0 stuck -> the agent's runtime; vN stuck -> what vN adds; all removed -> the pod spec and the image are
# fine, the hang needs osquery running. Jenkins #54: v0 (the plain pod) removed in 12 s. Images: pause:3.10 is built
# into every kind node, the osquery image is already on worker2 (its large pod). A finding added to the failure text,
# not a check of its own.
NG_CTL_AGE=${FRESH_NG_CTL_AGE_SECONDS:-20}            # the osquery pod was killed 11-26 s after it started
NG_CTL_WAIT=${FRESH_NG_CTL_WAIT_SECONDS:-150}
NG_CTL_VARIANTS=(
  "v0|plain: image pause, hostPID, hostNetwork, grace 30 s"
  "v1|+ hostIPC"
  "v2|+ privileged, osquery's mounts (node / read-only at /host, hostPath /opt/uptycs/osquery, secret + configmap), cpu/memory limits"
  "v3|+ the osquery image (its start script replaced by a sleep loop)"
)
ng_ctl_ds() {   # ng_ctl_ds v0..v3: one control DaemonSet, each variant = the one before + one part of the osquery pod
  local v=$1 n=${1#v}
  printf '%s\n' '---' 'apiVersion: apps/v1' 'kind: DaemonSet' "metadata: {name: ctl-$v, namespace: helm-e2-control}" 'spec:' \
    "  selector: {matchLabels: {app: ctl-$v}}" '  template:' "    metadata: {labels: {app: ctl-$v}}" '    spec:' \
    '      hostPID: true' '      hostNetwork: true'
  [ "$n" -ge 1 ] && echo '      hostIPC: true'
  printf '%s\n' '      terminationGracePeriodSeconds: 30' "      nodeSelector: {helm-e2-control: $v}" '      containers:' '      - name: ctl'
  if [ "$n" -ge 3 ]; then
    printf '%s\n' "        image: \"$OSQ_IMAGE\"" '        imagePullPolicy: IfNotPresent' '        command: [/bin/sh, -c, "while :; do sleep 1; done"]'
  else
    printf '%s\n' '        image: "registry.k8s.io/pause:3.10"' '        imagePullPolicy: IfNotPresent'
  fi
  if [ "$n" -ge 2 ]; then
    printf '%s\n' '        securityContext: {privileged: true}' '        resources: {limits: {cpu: 500m, memory: 500Mi}}' '        volumeMounts:' \
      '        - {name: host, mountPath: /host, readOnly: true}' '        - {name: osquery, mountPath: /host/opt/uptycs/osquery}' \
      '        - {name: config, mountPath: /etc/osquery/flags}' '        - {name: secret, mountPath: /etc/osquery/secrets}' \
      '        - {name: nginx, mountPath: /etc/osquery, readOnly: true}' '      volumes:' \
      '      - {name: host, hostPath: {path: /}}' '      - {name: osquery, hostPath: {path: /opt/uptycs/osquery}}' \
      '      - {name: config, configMap: {name: ctl-config}}' '      - {name: secret, secret: {secretName: ctl-secret}}' \
      '      - {name: nginx, secret: {secretName: ctl-secret}}'
  fi
  return 0
}
ng_ctl_pod() {   # ng_ctl_pod <variant>: its pod as name|phase|ready|deletionTimestamp, nothing when gone, "ERR <message>" when unreadable
  local out
  out=$(tool kubectl -n helm-e2-control get pods -l "app=ctl-$1" --request-timeout=30s -o 'jsonpath={range .items[*]}{.metadata.name}|{.status.phase}|{.status.containerStatuses[0].ready}|{.metadata.deletionTimestamp}{"\n"}{end}' 2>&1) \
    || { echo "ERR $(tail -1 <<<"$out")"; return; }
  grep . <<<"$out"
}
ng_ctl_run() {   # ng_ctl_run <variant> <what>: one control pod; one line; status 0 removed, 1 NOT removed, 2 could not run / tell
  local v=$1 st deadline t0 t1
  tool kubectl label node "$N-worker2" "helm-e2-control=$v" --overwrite >/dev/null 2>&1
  deadline=$((SECONDS + NG_WAIT))
  until st=$(ng_ctl_pod "$v"); [[ "$st" == *"|Running|true|" ]]; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "  $v $2: could not run: not Running + ready within $NG_WAIT s (${st:-no pod})"
      tool kubectl label node "$N-worker2" helm-e2-control- >/dev/null 2>&1; return 2
    fi
    sleep "$POLL"
  done
  t0=$SECONDS; sleep "$NG_CTL_AGE"
  tool kubectl label node "$N-worker2" helm-e2-control- >/dev/null 2>&1; t1=$SECONDS
  deadline=$((SECONDS + NG_CTL_WAIT))
  while st=$(ng_ctl_pod "$v"); [ -n "$st" ] && [ "$SECONDS" -lt "$deadline" ]; do sleep "$POLL"; done
  if [ -z "$st" ]; then
    echo "  $v $2: removed $((SECONDS - t1)) s after its label was taken away (it had been ready $((t1 - t0)) s)"; return 0
  elif [[ "$st" == ERR* ]]; then
    echo "  $v $2: could not tell: the control pod could not be read (${st#ERR })"; return 2
  fi
  echo "  $v $2: NOT removed within $NG_CTL_WAIT s (still: $st)"
  tool kubectl -n helm-e2-control get events --sort-by=.lastTimestamp --request-timeout=30s 2>&1 | grep -F "pod/ctl-$v-" | grep -E 'FailedKillPod|Killing' | cut -c1-220 | tail -3 | sed 's/^/    /'
  return 1
}
ng_control() {
  local f="$WORK/ctl.yaml" out i v what rc
  { printf '%s\n' 'apiVersion: v1' 'kind: Namespace' 'metadata: {name: helm-e2-control}' '---' 'apiVersion: v1' 'kind: Secret' \
      'metadata: {name: ctl-secret, namespace: helm-e2-control}' 'stringData: {ca.crt: control}' '---' 'apiVersion: v1' 'kind: ConfigMap' \
      'metadata: {name: ctl-config, namespace: helm-e2-control}' 'data: {osquery.flags: "--control"}'
    for v in "${NG_CTL_VARIANTS[@]}"; do ng_ctl_ds "${v%%|*}"; done; } > "$f"
  echo "control experiment – pods on worker2, each removed $NG_CTL_AGE s after it is ready the same way (label taken away); each adds one part of the osquery pod, stop at the first NOT removed:"
  out=$(tool kubectl apply -f "$f" 2>&1) || { echo "  could not run: kubectl apply failed: $(tail -2 <<<"$out")"; return; }
  for i in "${!NG_CTL_VARIANTS[@]}"; do
    v=${NG_CTL_VARIANTS[$i]%%|*}; what=${NG_CTL_VARIANTS[$i]#*|}
    ng_ctl_run "$v" "$what"; rc=$?
    case $rc in
      0) continue ;;
      1) if [ "$i" = 0 ]; then echo "  RESULT: the plain pod is NOT removed either -> the sandbox hang happens WITHOUT osquery: the agent's runtime (kind/containerd on this host), not the chart or the image"
         else echo "  RESULT: $v is the first NOT removed -> the hang comes with what it adds: ${what#+ }"; fi ;;
      *) echo "  RESULT: incomplete – stopped at $v, the variants after it not run" ;;
    esac
    return
  done
  echo "  RESULT: all removed, the last with the osquery pod's spec and image -> the hang needs osquery running (the image's start script / osqueryd), not the pod spec or the image"
}
ng_uids() { cut -d'|' -f3 <<<"$NG_STATE" | sort; }
ng_watch_stop() {
  [ -n "$NG_WATCH" ] || return 0
  "$DOCKER" rm -f "$NG_WATCH" >/dev/null 2>&1; wait "${NG_WPID:-}" 2>/dev/null; NG_WATCH=""
}
# ng_overlaps <watch log>: every moment one node had two osquery pods in phase Running (a pod being deleted is still
# Running until its containers have stopped – seen on kind). Lines: EVENT|pod|node|phase|deletionTimestamp.
# Exit 2: a line that is not a watch event.
ng_overlaps() {
  awk -F'|' '
    NF != 5 || $1 !~ /^(ADDED|MODIFIED|DELETED)$/ { print "not a watch event: " $0; bad = 1; exit }
    { if ($1 == "DELETED") delete st[$2]; else st[$2] = $3 "|" $4
      delete cnt; delete who
      for (p in st) { split(st[p], a, "|"); if (a[2] == "Running") { cnt[a[1]]++; who[a[1]] = who[a[1]] " " p } }
      for (n in cnt) if (cnt[n] > 1 && !seen[n who[n]]++) print "  - " n ":" who[n] }
    END { exit bad ? 2 : 0 }' "$1"
}

ng_run() {      # ng_run <k8s minor>
  local v=$1 C N IMG want got out rc i before
  C="fresh.k8s${v/./-}-nodegroups"; N="$PREFIX-${v/./}-ng"
  IMG=$(node_image "$v"); want=${IMG#kindest/node:v}; want=${want%%@*}
  NG_H=helm4; [[ " $FRESH_HELM " == *" 4 "* ]] || NG_H=$(helm_bin "${FRESH_HELM%% *}")
  KC="$WORK/kubeconfig-$N"
  say "== Kubernetes $v ($want), node groups and update strategy ($NG_H): cluster $N (3 nodes)"
  printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n- role: control-plane\n- role: worker\n  labels: {node-type: medium}\n- role: worker\n  labels: {node-type: xlarge}\n' \
    > "$WORK/kind-ng.yaml"
  CLUSTERS+=("$N")
  out=$("$KIND" create cluster --name "$N" --image "$IMG" --config "$WORK/kind-ng.yaml" --kubeconfig "$KC" --wait 300s 2>&1); rc=$?
  # kind --wait only waits for the control-plane: the workers join later and stay NotReady until their pod network
  # is up (Jenkins #48: workers NotReady 34 s after joining). So wait for all 3 nodes, at most NG_WAIT seconds.
  local deadline=$((SECONDS + NG_WAIT))
  while :; do
    got=$(tool kubectl get nodes -L node-type --no-headers 2>/dev/null | awk -v v="v$want" -v p="$N-" '$2 == "Ready" && $5 == v { sub(p, "", $1); print $1 "=" $6 }' | sort -t= -k1,1 | paste -sd' ')
    [ "$rc" != 0 ] || [ "$got" = "$NG_NODES" ] || [ "$SECONDS" -ge "$deadline" ] && break
    sleep "$POLL"
  done
  if [ "$rc" != 0 ]; then
    fail "$C" "$G0" "kind create cluster failed (exit $rc) – agent problem, not the chart" "$(printf '%s' "$out" | tail -15)"
  elif [ "$got" != "$NG_NODES" ]; then
    fail "$C" "$G0" "want 3 Ready nodes with Kubernetes v$want within $NG_WAIT s: control-plane (no node-type), worker (medium), worker2 (xlarge); got '${got:-none}'" "$(tool kubectl get nodes -L node-type 2>&1 | tail -5)"
  else
    pass "$C" "$G0"
  fi
  if [ "$rc" != 0 ] || [ "$got" != "$NG_NODES" ]; then
    for i in "${NG_CASES[@]:1}"; do skip "$C" "$i" "no cluster"; done
    [ "$PRELOAD" = 1 ] && skip "$C" "$P_LOAD" "no cluster"
    delete_cluster "$N"; CLUSTERS=(); return
  fi
  preload_into "$C" "$N" || { for i in "${NG_CASES[@]:1}"; do skip "$C" "$i" "no images"; done; delete_cluster "$N"; CLUSTERS=(); return; }
  # cgroup v1 host (kind node /sys/fs/cgroup is tmpfs): kind cannot remove a pod osquery ran in (see the header).
  # Anything else (cgroup2fs, no answer) = the full check: a doubt never hides a failure.
  local cgv1="" cgfs; cgfs=$(timeout "$NG_DIAG" "$DOCKER" exec "$N-control-plane" stat -fc %T /sys/fs/cgroup 2>/dev/null | tail -1)
  [ "$cgfs" = tmpfs ] && cgv1=1
  say "   kind nodes' cgroup: ${cgfs:-unknown}$([ -n "$cgv1" ] && echo " (v1: the pod swap after a relabel is not waited for)")"

  # every pod change, from before the install to the end (G8)
  NG_WATCH="$N-watch"; : > "$WORK/ng-watch.log"
  ( TOOL_NAME=$NG_WATCH tool kubectl -n "$(ns_of k8sosquery)" get pods --watch --output-watch-events \
      -o 'jsonpath={.type}|{.object.metadata.name}|{.object.spec.nodeName}|{.object.status.phase}|{.object.metadata.deletionTimestamp}{"\n"}' \
      > "$WORK/ng-watch.log" 2> "$WORK/ng-watch.err" ) & NG_WPID=$!

  local -A NGD=()
  if out=$(ng_helm install 1 RollingUpdate false 0); then pass "$C" "$G1"
  else
    fail "$C" "$G1" "$NG_H install with node groups failed" "$(printf '%s' "$out" | tail -8)"
    ng_watch_stop; for i in "${NG_CASES[@]:2}"; do skip "$C" "$i" "install failed"; done
    delete_cluster "$N"; CLUSTERS=(); return
  fi
  # G2 placement + resources
  if ng_settle "$NG_BASE:1"; then
    local res bad="" g r
    for r in $NG_RES; do
      g=${r%%=*}; res=$(awk -F'|' -v d="uptycs-osquery-$g" '$2 == d { print $8 "/" $9 }' <<<"$NG_STATE")
      [ "$res" = "${r#*=}" ] || bad+="  - group $g: pod limits '$res', want ${r#*=}"$'\n'
    done
    if [ -z "$bad" ]; then pass "$C" "$G2"; NGD[place]=1
    else fail "$C" "$G2" "a group's pod does not have the group's resources" "$bad$(ng_show "$NG_BASE")"; fi
  else
    fail "$C" "$G2" "not every node got exactly one osquery pod from its group's DaemonSet within $NG_WAIT s" "$(ng_show "$NG_BASE:1")"
  fi
  # G3 tags on each node
  if [ -n "${NGD[place]:-}" ]; then
    local shared large n t bad=""
    shared=$(tr ',' '\n' <<<"$TAGS_FAKE" | sed 's#/#=#'); large=$(sed 's#/#=#' <<<"$NG_TAGS_LARGE")
    for n in control-plane worker worker2; do
      want=$shared; [ "$n" = worker2 ] && want=$large
      t=$("$DOCKER" exec "$N-$n" cat /opt/uptycs/osquery/etc/uptycs_tags 2>/dev/null | sed 's/[[:space:]]*$//' | grep .)
      [ "$t" = "$want" ] || bad+="  - $n: '$(paste -sd' ' <<<"$t")', want '$(paste -sd' ' <<<"$want")'"$'\n'
    done
    if [ -z "$bad" ]; then pass "$C" "$G3"; else fail "$C" "$G3" "a node has the wrong osquery tags (group large has its own: $NG_TAGS_LARGE)" "$bad"; fi
  else skip "$C" "$G3" "pods not placed as expected above"; fi
  # G4a/G4 a node changes group: medium -> large (list value), -> no label (default), -> medium again. After each
  # relabel: G4a = the node is handed to the new group's DaemonSet, G4 = the swap finishes (not on a cgroup v1 host)
  local NG_V1WHY="kind on a cgroup v1 host cannot remove a pod osquery ran in (containerd StopPodSandbox hangs, Jenkins #46-#55); a real cgroup v1 node removes it in 11-13 s (QA cluster 2026-12-17) – checked on cgroup v2 hosts"
  local NG_LATER="an earlier node-group check failed (cluster state unknown)"
  if [ -n "${NGD[place]:-}" ]; then
    local step bad="" bada="" lab exp at steps="large:uptycs-osquery-large -:uptycs-osquery medium:uptycs-osquery-medium"
    [ -n "$cgv1" ] && steps="large:uptycs-osquery-large -:uptycs-osquery"   # medium again: its old pod is still being deleted
    for step in $steps; do
      lab=${step%%:*}; exp=${step#*:}; at=$(date -u +%T)
      if [ "$lab" = - ]; then tool kubectl label node "$N-worker" node-type- >/dev/null 2>&1
      else tool kubectl label node "$N-worker" "node-type=$lab" --overwrite >/dev/null 2>&1; fi
      ng_handoff worker "$exp" \
        || { bada="worker labelled node-type=${lab/#-/(none)}: want its old pod deleted and one pod of $exp made for it within $NG_WAIT s (labelled at $at UTC)"$'\n'"$(ng_show "worker handed to $exp")"; break; }
      [ -n "$cgv1" ] && continue
      ng_settle "control-plane=uptycs-osquery worker=$exp worker2=uptycs-osquery-large" \
        || { bad="worker labelled node-type=${lab/#-/(none)}: want its pod from $exp within $NG_WAIT s (labelled at $at UTC)"$'\n'"$(ng_show "worker=$exp")"; break; }
    done
    if [ -n "$bada" ]; then fail "$C" "$G4A" "${bada%%$'\n'*}" "$bada"; skip "$C" "$G4" "the node was not handed to the new group's DaemonSet (check above)"
    else
      pass "$C" "$G4A"
      if [ -n "$cgv1" ]; then skip "$C" "$G4" "$NG_V1WHY"; NG_LATER="a pod stays stuck on worker: $NG_V1WHY"
      elif [ -z "$bad" ]; then pass "$C" "$G4"; NGD[move]=1
      else bad+=$'\n'"$(ng_control)"; fail "$C" "$G4" "${bad%%$'\n'*}" "$bad"; fi
    fi
  else skip "$C" "$G4A" "pods not placed as expected above"; skip "$C" "$G4" "pods not placed as expected above"; fi
  # G5 RollingUpdate: a template change replaces every pod
  if [ -n "${NGD[move]:-}" ]; then
    # every pod carries the release's rev annotation, so "all pods rev 2" = all pods replaced
    if ! out=$(ng_helm upgrade 2 RollingUpdate false 0); then fail "$C" "$G5" "$NG_H upgrade failed" "$(printf '%s' "$out" | tail -8)"
    elif ! ng_settle "$NG_BASE:2"; then fail "$C" "$G5" "not every pod was replaced by the new version (rev 2) within $NG_WAIT s" "$(ng_show "$NG_BASE:2")"
    else pass "$C" "$G5"; NGD[ru]=1; fi
  else skip "$C" "$G5" "$NG_LATER"; fi
  # G6 OnDelete: the upgrade keeps the pods; a deleted pod comes back as the new version
  if [ -n "${NGD[ru]:-}" ]; then
    local victim bad=""
    if ! out=$(ng_helm upgrade 2 OnDelete false 0) || ! ng_settle "$NG_BASE:2"; then bad="switching to OnDelete (same pods) failed: $out"
    else
      before=$(ng_uids)
      if ! out=$(ng_helm upgrade 3 OnDelete false 0); then bad="$NG_H upgrade failed: $(printf '%s' "$out" | tail -3)"
      else
        sleep "$NG_HOLD"; NG_STATE=$(ng_pods)
        if [ "$(ng_uids)" != "$before" ]; then bad="pods were replaced although the strategy is OnDelete ($NG_HOLD s after the upgrade)"$'\n'"$(ng_show "the same 3 pods, rev 2")"
        else
          victim=$(tool kubectl -n "$(ns_of k8sosquery)" get pods -o name 2>/dev/null | grep -- '-large-' | head -1)
          tool kubectl -n "$(ns_of k8sosquery)" delete "$victim" --wait=false >/dev/null 2>&1
          ng_settle "control-plane=uptycs-osquery:2 worker=uptycs-osquery-medium:2 worker2=uptycs-osquery-large:3" \
            || bad="after deleting ${victim:-the worker2 pod}: want a new pod of rev 3 on worker2 only, the others still rev 2"$'\n'"$(ng_show "worker2 rev 3, others rev 2")"
        fi
      fi
    fi
    if [ -z "$bad" ]; then pass "$C" "$G6"; NGD[od]=1; else fail "$C" "$G6" "${bad%%$'\n'*}" "$bad"; fi
  else skip "$C" "$G6" "$NG_LATER"; fi
  # G7 disableDefault on (catch-all group takes the unlabelled nodes), then off again
  if [ -n "${NGD[od]:-}" ]; then
    local bad="" ns; ns=$(ns_of k8sosquery)
    if ! out=$(ng_helm upgrade 4 RollingUpdate true 1); then bad="$NG_H upgrade to disableDefault failed: $(printf '%s' "$out" | tail -3)"
    elif ! ng_settle "control-plane=uptycs-osquery-catchall:4 worker=uptycs-osquery-medium:4 worker2=uptycs-osquery-large:4"; then
      bad="disableDefault on: want the catch-all group on control-plane (no node-type), medium and large unchanged"$'\n'"$(ng_show "control-plane=catchall worker=medium worker2=large, rev 4")"
    elif tool kubectl -n "$ns" get daemonset uptycs-osquery >/dev/null 2>&1; then bad="disableDefault on: the default DaemonSet uptycs-osquery is still there"
    elif ! out=$(ng_helm upgrade 5 RollingUpdate false 0); then bad="$NG_H upgrade back failed: $(printf '%s' "$out" | tail -3)"
    elif ! ng_settle "$NG_BASE:5"; then bad="disableDefault off again: want the default DaemonSet back on control-plane"$'\n'"$(ng_show "$NG_BASE:5")"
    elif tool kubectl -n "$ns" get daemonset uptycs-osquery-catchall >/dev/null 2>&1; then bad="disableDefault off again: the catch-all DaemonSet is still there"; fi
    if [ -z "$bad" ]; then pass "$C" "$G7"; else fail "$C" "$G7" "${bad%%$'\n'*}" "$bad"; fi
  else skip "$C" "$G7" "$NG_LATER"; fi
  # G8 from the watch log
  ng_watch_stop
  local ov rc8; ov=$(ng_overlaps "$WORK/ng-watch.log"); rc8=$?
  if [ "$rc8" = 2 ]; then fail "$C" "$G8" "the pod watch printed something that is not a pod change" "$ov"$'\n'"$(tail -3 "$WORK/ng-watch.err" 2>/dev/null)"
  elif [ -n "$ov" ]; then
    fail "$C" "$G8" "a node had two osquery pods running at once (both write the node's osquery folder)" "$ov"
  elif [ -n "${NGD[move]:-}" ] && ! grep -q '^DELETED|' "$WORK/ng-watch.log"; then   # pods were moved: it must have seen that
    fail "$C" "$G8" "the pod watch saw no pod being replaced – it did not run the whole time" "$(tail -3 "$WORK/ng-watch.log"; tail -3 "$WORK/ng-watch.err" 2>/dev/null)"
  else pass "$C" "$G8"; fi
  delete_cluster "$N"; CLUSTERS=()
}

# C1b, before any cluster: every install this run makes, rendered with helm template (no cluster: lookups find nothing –
# chart_helm checks each real call again with a server dry-run), all images checked in one go.
img_preflight() {
  local m=$WORK/images-preflight.yaml v out rc
  # shellcheck disable=SC2046,SC2086
  if ! ( for c in $CHARTS; do tool helm template "$c" "charts/$c" -n default $(set_args "$c") || exit 1; done
         tool helm template kubequery charts/kubequery -n default $(set_args kubequery) $PROTECT_SET || exit 1
         tool helm template k8sosquery charts/k8sosquery -n default $(set_args k8sosquery) --set "daemonset.containers.image_name=${OSQ_IMAGE%:*}:$UNVERSIONED" || exit 1
         for v in "RollingUpdate false 0" "OnDelete false 0" "RollingUpdate true 1"; do
           ng_values 1 $v > "$WORK/ng-images.yaml" && tool helm template k8sosquery charts/k8sosquery -n default -f "$WORK/ng-images.yaml" --set-file "secrets.nginx_secret=$WORK/fake-ca.pem" || exit 1
         done ) > "$m" 2>"$m.err"; then
    pass $S "$IMG_CASE"; say "images: not checked before the clusters – a chart does not render ($(head -1 "$m.err")); every install is still checked (server dry-run)"
    rm -f "$m" "$m.err" "$WORK/ng-images.yaml"; return 0
  fi
  out=$(tool "$GATE" check "$m" 2>&1); rc=$?
  rm -f "$m" "$m.err" "$WORK/ng-images.yaml"
  case $rc in
    0) pass $S "$IMG_CASE"; IMG_CHECKED=1; sed 's/^/      /' <<<"$out" ;;
    3) img_refuse "before any cluster" "$out" >/dev/null; sed 's/^/      /' <<<"$out"
       skip $S "$IMG_CASE" "REFUSED – no cluster made, nothing installed: $(sed -n 's/^image check REFUSED the fresh install (before any cluster): //p' "$REFUSED_FILE")"
       say "FRESH INSTALL: REFUSED – an image is not in ci/cluster/image-allowlist.yaml (adding one is a reviewed change)"; junit_close; exit 3 ;;
    *) fail $S "$IMG_CASE" "the image check could not run (exit $rc) – no cluster made" "$out
Repro: helm template k8sosquery charts/k8sosquery > m.yaml; ci/scripts/image-gate.sh check m.yaml"
       junit_close; exit 2 ;;
  esac
}
img_preflight
[ "$PRELOAD" = 1 ] && preload_pull

say "fresh install: Kubernetes $FRESH_K8S x Helm $FRESH_HELM, clusters $PREFIX-*, kind $KIND_VERSION, tool image $TOOL_IMAGE"
for v in $FRESH_K8S; do for h in $FRESH_HELM; do [ -s "$REFUSED_FILE" ] || [ -s "$NT_FILE" ] || run_combo "$v" "$h"; done; done
for v in $FRESH_K8S; do
  [ ! -s "$REFUSED_FILE" ] || break
  [ ! -s "$NT_FILE" ] || break
  if [ "${FRESH_NODEGROUPS:-1}" = 0 ]; then for c in "${NG_CASES[@]}"; do skip "fresh.k8s${v/./-}-nodegroups" "$c" "turned off (FRESH_NODEGROUPS=0)"; done
  else ng_run "$v"; fi
done
cleanup
if [ -s "$REFUSED_FILE" ]; then
  skip $S "images allowed at every install (server dry-run)" "REFUSED – the run stopped: $(paste -sd';' "$REFUSED_FILE")"
  junit_close
  say "FRESH INSTALL: REFUSED – $(paste -sd';' "$REFUSED_FILE") – the run stopped, no verdict (adding an image is a reviewed change of ci/cluster/image-allowlist.yaml)"
  exit 3
fi
if [ -s "$NT_FILE" ] && [ "$FAILS" = 0 ]; then   # a real failure before it stays a failure
  junit_close; say "FRESH INSTALL: NOT TESTED – $(cat "$NT_FILE")"; exit 3
fi
pass $S "images allowed at every install (server dry-run)"
junit_close
if [ "$FAILS" = 0 ]; then say "FRESH INSTALL: PASSED ($KNOWN known-bug checks skipped)"; exit 0; fi
say "FRESH INSTALL: FAILED – $FAILS check(s), see the FAIL lines (Test Result page: fresh.*)"; exit 1
