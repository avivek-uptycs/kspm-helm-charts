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
#   FRESH_KEEP=1    keep the clusters for debugging (delete later: kind delete clusters --all … see the log)
#   RESULTS_DIR     ci-results – report: $RESULTS_DIR/junit-fresh-install.xml
#   kind: pinned v0.27.0, downloaded once to .cache/kind/ (KIND_CACHE_DIR) and checked by sha256 every run
#                   (KIND=<path> to use another binary). Work files: .fresh-install/ (FRESH_WORK), deleted at the end
# Exit codes: 0 all good (known bugs are skipped tests) · 1 a check failed · 2 usage, or preflight failed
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
WAIT=${FRESH_WAIT_SECONDS:-240}; SETTLE=${FRESH_SETTLE_SECONDS:-60}; NS_WAIT=${FRESH_NS_WAIT_SECONDS:-120}
POLL=${FRESH_POLL_SECONDS:-10}
DOCKER=${DOCKER:-docker}
RESULTS_DIR=${RESULTS_DIR:-ci-results}
RUN_ID=${RUN_ID:-$([ -n "${BUILD_NUMBER:-}" ] && echo "b$BUILD_NUMBER" || echo "l$$")}
RUN_ID=$(printf '%s' "$RUN_ID" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | cut -c1-20)
PREFIX=helm-e2-$RUN_ID
WORK=${FRESH_WORK:-$PWD/.fresh-install}   # under the workspace: Docker on the host must see the same path (kubeconfigs)
CHARTS="k8sosquery kubequery"
REPRO="FRESH_K8S=<version> FRESH_HELM=<4|3> FRESH_KEEP=1 ci/scripts/fresh-install.sh   (on a machine with Docker; FRESH_KEEP=1 keeps the cluster to look at)"

mkdir -p "$RESULTS_DIR"
junit_open "$RESULTS_DIR/junit-fresh-install.xml" "fresh-install"
FAILS=0; KNOWN=0; CLUSTERS=()
say()  { echo "[$(date +%H:%M:%S)] $*"; }
pass() { junit_pass "$1" "$2"; say "PASS  $2"; }
fail() { junit_fail "$1" "$2" "$3" "${4:-$3}
Repro: $REPRO"; say "FAIL  $2 – $3"; [ -z "${4:-}" ] || printf '%s\n' "$4" | sed 's/^/      /'; FAILS=$((FAILS + 1)); }
skip() { junit_skip "$1" "$2" "$3"; say "SKIP  $2 – $3"; }

# tool <cmd...>: helm/helm4/kubectl from the tool image, with the current cluster's kubeconfig (KC).
# FRESH_TOOL_RUNNER: a stand-in (tests).
tool() {
  if [ -n "${FRESH_TOOL_RUNNER:-}" ]; then KUBECONFIG=${KC:-} "$FRESH_TOOL_RUNNER" "$@"; return; fi
  local extra=${DOCKER_RUN_ARGS//--network=host/}      # already set: given twice, docker run refuses
  # shellcheck disable=SC2086
  "$DOCKER" run --rm --network=host $extra -u "$(id -u):$(id -g)" -v "$PWD":"$PWD" -w "$PWD" \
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
    k8sosquery) echo "--set daemonset.containers.image_name=$OSQ_IMAGE" ;;
    kubequery)  echo "--set deployment.spec.containers.image_name=$KQ_IMAGE --set deployment.spec.hostname=helm-e2 --set-file secrets.nginx_secret=$WORK/fake-ca.pem" ;;
  esac
}
helm_bin() { [ "$1" = 3 ] && echo helm || echo helm4; }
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
    delete_cluster "$N"; CLUSTERS=(); return
  fi

  # install
  local -A INSTALLED=()
  for c in $CHARTS; do
    # shellcheck disable=SC2046
    if out=$(tool "$H" install "$c" "charts/$c" -n default $(set_args "$c") 2>&1); then
      pass "$C" "install $c"; INSTALLED[$c]=1
    else
      fail "$C" "install $c" "$H install failed" "$(printf '%s' "$out" | tail -8)"
    fi
  done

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
    if [ "$got" -ge 1 ] && [ "$got" = "$total" ]; then pass "$C" "$c: pods Running"
    else
      fail "$C" "$c: pods Running" "$got of $total pods Running and ready in namespace $ns after $WAIT s (+$SETTLE s)" \
        "$(tool kubectl -n "$ns" get pods 2>&1 | head -5; tool kubectl -n "$ns" describe pods 2>&1 | grep -A12 '^Events:' | tail -12)"
    fi
  done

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
  ok=1; out=""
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
    else pass "$C" "uninstall"; fi
  else
    fail "$C" "uninstall" "$H uninstall failed" "$out"
  fi

  # known bug #7: the namespace exists before the install
  for c in $CHARTS; do
    ns=$(ns_of "$c")
    tool kubectl create namespace "$ns" >/dev/null 2>&1
    # shellcheck disable=SC2046
    if out=$(tool "$H" install "$c" "charts/$c" -n default $(set_args "$c") 2>&1); then
      fail "$C" "known bug #7 $c: install into an existing namespace" \
        "bug #7 looks FIXED: the install now works when namespace $ns already exists – make this a normal check and update ci/DECISIONS.md (known bugs)"
      tool "$H" uninstall "$c" -n default >/dev/null 2>&1
    elif printf '%s' "$out" | grep -qiE "exists and cannot be imported|already exists"; then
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

say "fresh install: Kubernetes $FRESH_K8S x Helm $FRESH_HELM, clusters $PREFIX-*, kind $KIND_VERSION, tool image $TOOL_IMAGE"
for v in $FRESH_K8S; do for h in $FRESH_HELM; do run_combo "$v" "$h"; done; done
cleanup
junit_close
if [ "$FAILS" = 0 ]; then say "FRESH INSTALL: PASSED ($KNOWN known-bug checks skipped)"; exit 0; fi
say "FRESH INSTALL: FAILED – $FAILS check(s), see the FAIL lines (Test Result page: fresh.*)"; exit 1
