# shellcheck shell=bash
# =============================================================================
# lib/kind.sh – the kind helpers of plan piece 6 (ci/scripts/cluster-scenarios.sh), copied from fresh-install.sh
# (which stays untouched while its Jenkins job is green; merging the two is a later step). Sourced, not run.
#
# Needs from the caller: say (log line), WORK (work folder under $PWD – Docker on the host must see the same path),
#   KC (the current cluster's kubeconfig, for tool), DOCKER (docker), TOOL_IMAGE.
# KIND_PRELOAD=1 (default 0; Helm-regression sets it): the nodes never download the charts' images. This machine downloads each
#   image once, only when it does not have it yet, and kind_create copies them into every node. Why: Docker Hub limits
#   downloads ("429 Too Many Requests", Helm-regression #15); every new cluster used to download everything again.
#   An image that cannot be had = kind_create fails with the reason, so the callers report "could not be tested".
#   KIND_EXTRA_IMAGES: more images than the charts' two · KIND_PULL_WAIT (20 s) before the second and last try.
# Test stand-ins: KIND_TOOL_RUNNER (instead of docker run <tool image>), KIND=<binary> (instead of the download).
# =============================================================================
KIND_VERSION=v0.27.0
KIND_SHA256=${KIND_SHA256:-a6875aaea358acf0ac07786b1a6755d08fd640f4c79b7a2e46681cc13f49a04b}
KIND_URL=${KIND_URL:-https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-linux-amd64}
# node images made for kind v0.27.0 (pinned by digest); the newest that still run on cgroup v1 hosts
kind_node_image() {
  case $1 in
    1.29) echo "kindest/node:v1.29.14@sha256:8703bd94ee24e51b778d5556ae310c6c0fa67d761fae6379c8e0bb480e6fea29" ;;
    1.30) echo "kindest/node:v1.30.10@sha256:4de75d0e82481ea846c0ed1de86328d821c1e6a6a91ac37bf804e5313670e507" ;;
    1.33) echo "kindest/node:v1.33.0@sha256:02f73d6ae3f11ad5d543f16736a2cb2a63a300ad60e81dac22099b0b04784a4e" ;;
    *) return 1 ;;
  esac
}
# tool <cmd...>: helm/helm4/kubectl from the tool image with the current cluster's kubeconfig (KC)
tool() {
  if [ -n "${KIND_TOOL_RUNNER:-}" ]; then KUBECONFIG=${KC:-} "$KIND_TOOL_RUNNER" "$@"; return; fi
  local extra=${DOCKER_RUN_ARGS:-}; extra=${extra//--network=host/}
  # shellcheck disable=SC2086
  "$DOCKER" run --rm --network=host $extra -u "$(id -u):$(id -g)" -v "$PWD":"$PWD" -w "$PWD" \
    -e KUBECONFIG="${KC:-}" "$TOOL_IMAGE" "$@"
}
# kind_preflight: Docker, tool image, the pinned kind (downloaded once, sha256 checked every run). Sets KIND and
# KIND_PRE (the problems, empty = ok). Call it directly – NOT in $( ): KIND must reach the caller.
kind_preflight() {
  local pre="" t
  "$DOCKER" info >/dev/null 2>&1 || pre+="  - Docker is not reachable ('$DOCKER info' failed): kind needs Docker on this machine"$'\n'
  if [ -z "$pre" ]; then
    for t in "helm4 version --short" "kubectl version --client"; do
      # shellcheck disable=SC2086
      tool $t >/dev/null 2>&1 || pre+="  - '${t%% *}' does not run in the tool image $TOOL_IMAGE: use 1.1 or newer"$'\n'
    done
  fi
  if [ -z "$pre" ] && [ -z "${KIND:-}" ]; then
    KIND=${KIND_CACHE_DIR:-$PWD/.cache/kind}/kind-$KIND_VERSION
    _kind_sha_ok() { [ -s "$1" ] && [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$KIND_SHA256" ]; }
    if [ ! -x "$KIND" ] || ! _kind_sha_ok "$KIND"; then
      mkdir -p "$(dirname "$KIND")"; rm -f "$KIND"
      if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 3 -o "$KIND.part" "$KIND_URL"; else wget -q -O "$KIND.part" "$KIND_URL"; fi
      if _kind_sha_ok "$KIND.part"; then mv "$KIND.part" "$KIND"; chmod +x "$KIND"
      else rm -f "$KIND.part"; pre+="  - kind $KIND_VERSION: download from $KIND_URL failed or its sha256 is not $KIND_SHA256"$'\n'; fi
    fi
  fi
  [ -n "$pre" ] || "$KIND" version >/dev/null 2>&1 || pre+="  - kind '${KIND:-}' does not run"$'\n'
  # shellcheck disable=SC2034  # read by the caller (cluster-scenarios.sh)
  KIND_PRE=$pre
}
# kind_fake_ca <out pem>: a self-signed fake CA from helm's own genCA (kubequery panics on an empty caCert)
kind_fake_ca() {
  mkdir -p "$WORK/fakeca/templates"
  printf 'apiVersion: v2\nname: fakeca\nversion: 0.0.1\n' > "$WORK/fakeca/Chart.yaml"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: fakeca\ndata:\n  ca.crt: |\n{{ (genCA "helm-automation fake CA" 2).Cert | indent 4 }}\n' \
    > "$WORK/fakeca/templates/ca.yaml"
  tool helm template "$WORK/fakeca" 2>&1 | sed -n '/BEGIN CERTIFICATE/,/END CERTIFICATE/s/^    //p' > "$1"
  grep -q "BEGIN CERTIFICATE" "$1" && grep -q "END CERTIFICATE" "$1"
}
# kind_fake_args <chart>: fake values (placeholder secrets, public images, the fake CA) – one argument per line
KIND_OSQ_IMAGE=${KIND_OSQUERY_IMAGE:-uptycs/k8sosquery:5.23.1.31-Uptycs-202611250834}
KIND_KQ_IMAGE=${KIND_KUBEQUERY_IMAGE:-uptycs/uptycs-kubequery:5.2.6}
kind_fake_args() {
  case $1 in
    k8sosquery) printf '%s\n' --set "daemonset.containers.image_name=$KIND_OSQ_IMAGE" --set-file "secrets.nginx_secret=$WORK/fake-ca.pem" ;;
    kubequery)  printf '%s\n' --set "deployment.spec.containers.image_name=$KIND_KQ_IMAGE" --set deployment.spec.hostname=helm-e2 \
                  --set-file "secrets.nginx_secret=$WORK/fake-ca.pem" ;;
  esac
}
# kind_images_get <image...>: every image on this machine; prints the first one that cannot be had, with the reason; 1 then
kind_images_get() {
  local i err
  for i in "$@"; do
    "$DOCKER" image inspect "$i" >/dev/null 2>&1 && continue
    err=$("$DOCKER" pull -q "$i" 2>&1) && continue
    sleep "${KIND_PULL_WAIT:-20}"
    err=$("$DOCKER" pull -q "$i" 2>&1) && continue
    if grep -qiE 'toomanyrequests|too many requests|rate limit' <<<"$err"; then err="Docker Hub's download limit is reached (429 Too Many Requests)"; fi
    echo "ERROR: image $i could not be downloaded (not the chart): $(tail -1 <<<"$err")"; return 1
  done
}
# kind_images_load <cluster> <image...>: copy them from this machine into every node, then ask each node; 1 + reason
# (not "kind load docker-image": see preload_into in fresh-install.sh)
kind_images_load() {
  local c=$1 n i nodes out; shift
  nodes=$("$KIND" get nodes --name "$c" 2>/dev/null)
  [ -n "$nodes" ] || { echo "ERROR: images not copied: kind lists no nodes for cluster $c"; return 1; }
  for n in $nodes; do
    out=$(set -o pipefail; { "$DOCKER" save "$@" | "$DOCKER" exec -i "$n" ctr --namespace=k8s.io images import --digests --snapshotter=overlayfs -; } 2>&1) \
      || { echo "ERROR: images not copied into node $n: $(tail -2 <<<"$out" | tr '\n' ' ')"; return 1; }
    for i in "$@"; do   # the import can end with 0 and still lack an image
      "$DOCKER" exec "$n" crictl inspecti -q "$i" >/dev/null 2>&1 || { echo "ERROR: image $i is not on node $n after the copy"; return 1; }
    done
  done
}
# kind_create <name> <k8s minor> <config file> -> 0 when every node of the config is Ready with that version within
# <wait> s, KIND_WAIT overrides it (only the offline tests set it) (kind --wait only waits for the control-plane; workers join later). Prints kind's output on failure.
kind_create() {
  local n=$1 v=$2 cfg=$3 wait=${KIND_WAIT:-${4:-240}} img want out rc deadline need got imgs=()
  img=$(kind_node_image "$v") || { echo "unknown Kubernetes version $v"; return 1; }
  want=${img#kindest/node:v}; want=${want%%@*}
  need=$(grep -c -- '- role:' "$cfg")
  if [ "${KIND_PRELOAD:-0}" = 1 ]; then
    read -ra imgs <<<"$KIND_OSQ_IMAGE $KIND_KQ_IMAGE ${KIND_EXTRA_IMAGES:-}"
    kind_images_get "${imgs[@]}" || return 1   # first: no cluster for nothing
  fi
  out=$("$KIND" create cluster --name "$n" --image "$img" --config "$cfg" --kubeconfig "$KC" --wait 300s 2>&1); rc=$?
  [ "$rc" = 0 ] || { printf 'kind create cluster failed (exit %s):\n%s\n' "$rc" "$(printf '%s' "$out" | tail -15)"; return 1; }
  deadline=$((SECONDS + wait))
  while :; do
    got=$(tool kubectl get nodes --no-headers 2>/dev/null | awk -v v="v$want" '$2 == "Ready" && $5 == v' | wc -l)
    if [ "$got" -ge "$need" ]; then
      [ "${#imgs[@]}" = 0 ] || kind_images_load "$n" "${imgs[@]}" || return 1
      return 0
    fi
    [ "$SECONDS" -ge "$deadline" ] && { printf 'want %s Ready nodes with Kubernetes v%s within %s s, got %s:\n%s\n' "$need" "$want" "$wait" "$got" "$(tool kubectl get nodes 2>&1 | tail -5)"; return 1; }
    sleep "${KIND_POLL:-5}"
  done
}
kind_delete() {
  if [ "${KIND_KEEP:-0}" = 1 ]; then say "kept cluster $1 (KIND_KEEP=1) – delete: ${KIND:-kind} delete cluster --name $1"; return; fi
  [ -n "${KIND:-}" ] || { say "WARNING: no kind binary – cannot delete cluster $1"; return; }
  "$KIND" delete cluster --name "$1" >/dev/null 2>&1 || say "WARNING: could not delete cluster $1"
}
