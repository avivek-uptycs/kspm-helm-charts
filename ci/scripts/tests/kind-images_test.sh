#!/usr/bin/env bash
# =============================================================================
# Tests of the image part of ci/scripts/lib/kind.sh (KIND_PRELOAD=1): this machine downloads each image once and copies it into
# every node, so a new cluster never downloads (Docker Hub's limit made a whole Helm-regression night red, build #15). An image
# that cannot be had must give a reason that does not blame the chart. Stand-ins for docker, kind and kubectl, no cluster.
#
# Run (repo root, seconds): docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> \
#   ci/scripts/tests/kind-images_test.sh [part of a test name]
# RUN_SCRIPT=<copy of lib/kind.sh>: test that copy (breaks)
# =============================================================================
set -uo pipefail
LIB=$(realpath "${RUN_SCRIPT:-ci/scripts/lib/kind.sh}"); FILTER=${1:-}
TMPROOT=$(mktemp -d) || exit 2; trap 'rm -rf "$TMPROOT"' EXIT
PASS=0; FAILN=0; FAILED=()
OSQ=uptycs/k8sosquery:5.23.1.31-Uptycs-202611250834; KQ=uptycs/uptycs-kubequery:5.2.6
fail_if() { ERR+="  - $1"$'\n'; }
n_calls() { local n; n=$(grep -cE -- "$1" "$D/calls"); [ "$n" = "$2" ] || fail_if "want $2 call(s) of '$1', got $n"; }
rc() { [ "$RC" = "$1" ] || fail_if "exit $1 expected, got $RC"; }
out() { grep -qF -- "$1" <<<"$OUT" || fail_if "output should contain: $1"; }
setup() {   # here/: images on this machine · refuse/: downloads that still fail · node/: images in the nodes
  mkdir -p "$D/here" "$D/refuse" "$D/node"; : > "$D/calls"
  cat > "$D/docker" <<'E'
#!/usr/bin/env bash
echo "docker $*" >> "$D/calls"; f=${*: -1}; f=${f//\//_}
case "$1 ${2:-}" in
  "image inspect") [ -e "$D/here/$f" ] ;;
  "pull -q") left=$(cat "$D/refuse/$f" 2>/dev/null || echo 0)
    if [ "$left" -gt 0 ]; then echo $((left - 1)) > "$D/refuse/$f"; echo "pulling" >&2; cat "$D/why" >&2; exit 1; fi; : > "$D/here/$f" ;;
  save\ *) [ ! -e "$D/save-fails" ] || { echo "fake: save broken" >&2; exit 1; }; shift; printf '%s\n' "$@" ;;
  "exec -i") imgs=$(cat); [ ! -e "$D/import-fails" ] || [ "$3" != "$(cat "$D/import-fails")" ] || { echo "ctr: no space left" >&2; exit 1; }
    while read -r i; do [ "$i" = "$(cat "$D/lost" 2>/dev/null)" ] || : > "$D/node/$3 ${i//\//_}"; done <<<"$imgs" ;;
  exec\ *) [ "$3 $4 $5" = "crictl inspecti -q" ] && [ -e "$D/node/$2 $f" ] ;;
esac
E
  cat > "$D/kind" <<'E'
#!/usr/bin/env bash
echo "kind $*" >> "$D/calls"
case "$1 $2" in "get nodes") [ -e "$D/no-nodes" ] || printf '%s\n' "$4-control-plane" "$4-worker" ;; esac
E
  printf '#!/usr/bin/env bash\necho "a Ready r 1m v1.30.10"; echo "b Ready r 1m v1.30.10"\n' > "$D/tool"
  chmod +x "$D/docker" "$D/kind" "$D/tool"; printf -- '- role: control-plane\n- role: worker\n' > "$D/cfg"
  echo "toomanyrequests: You have reached your unauthenticated pull rate limit." > "$D/why"
}
create() {   # create [env...]: kind_create of a 2-node cluster
  OUT=$(env -u KIND_OSQUERY_IMAGE -u KIND_KUBEQUERY_IMAGE -u KIND_PRELOAD -u KIND_EXTRA_IMAGES D="$D" DOCKER="$D/docker" KIND="$D/kind" KIND_TOOL_RUNNER="$D/tool" WORK="$D" KC="$D/kc" \
    KIND_POLL=0 KIND_WAIT=2 KIND_PULL_WAIT=0 "$@" bash -uc '. "$0"; kind_create c1 1.30 "$1"' "$LIB" "$D/cfg" 2>&1); RC=$?
}
t() {
  local name=$1 fn=$2; [ -z "$FILTER" ] || [[ "$name" == *"$FILTER"* ]] || return 0
  ERR=""; OUT=""; RC=""; D=$(mktemp -d "$TMPROOT/XXXXXX"); export D; setup; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/kind-images_test.sh '$name'"; tail -8 <<<"$OUT" | sed 's/^/    | /'; fi
}

a_off() { create; rc 0; n_calls '^docker' 0; n_calls '^kind create' 1; }
t "[off] KIND_PRELOAD not set: cluster made as before, no image touched" a_off
a_first() { create KIND_PRELOAD=1; rc 0; n_calls "^docker pull -q $OSQ\$" 1; n_calls "^docker pull -q $KQ\$" 1; n_calls '^docker save' 2; n_calls "crictl inspecti" 4
  [ "$(grep -nE '^docker pull|^kind create|^docker save' "$D/calls" | sed 's/^[0-9]*:[a-z]* //; s/ .*//' | uniq | paste -sd' ')" = "pull create save" ] || fail_if "order must be: download, make the cluster, copy"
  : > "$D/calls"; create KIND_PRELOAD=1; rc 0; n_calls '^docker pull' 0; n_calls '^docker save' 2; }
t "[copy] first cluster downloads each image once, both nodes get them; the next cluster downloads nothing" a_first
a_extra() { create KIND_PRELOAD=1 KIND_EXTRA_IMAGES=uptycs/x:1; rc 0; n_calls '^docker pull -q uptycs/x:1$' 1; n_calls "^docker save $OSQ $KQ uptycs/x:1\$" 2; }
t "[copy] an extra image is copied too" a_extra
a_again() { echo 1 > "$D/refuse/${KQ//\//_}"; create KIND_PRELOAD=1; rc 0; n_calls "^docker pull -q $KQ\$" 2; }
t "[download] refused once: tried a second time, then fine" a_again
a_limit() { echo 9 > "$D/refuse/${KQ//\//_}"; create KIND_PRELOAD=1; rc 1; n_calls "^docker pull -q $KQ\$" 2; n_calls '^kind create' 0
  [ "$OUT" = "ERROR: image $KQ could not be downloaded (not the chart): Docker Hub's download limit is reached (429 Too Many Requests)" ] || fail_if "one clear line expected, got: $OUT"
  echo 9 > "$D/refuse/${KQ//\//_}"; echo "unexpected status from HEAD request: 429 Too Many Requests" > "$D/why"; create KIND_PRELOAD=1; out "download limit is reached"; }
t "[download] Docker Hub's limit: stops after two tries, no cluster made, the reason in plain words" a_limit
a_other() { echo 9 > "$D/refuse/${OSQ//\//_}"; echo "dial tcp: lookup registry-1.docker.io: i/o timeout" > "$D/why"; create KIND_PRELOAD=1; rc 1; out "image $OSQ could not"; out "i/o timeout"; ! grep -q limit <<<"$OUT" || fail_if "not the download limit"; }
t "[download] another problem (network): its own reason is shown" a_other
a_import() { echo c1-worker > "$D/import-fails"; create KIND_PRELOAD=1; rc 1; out "ERROR: images not copied into node c1-worker"; out "no space left"; rm "$D/import-fails"; : > "$D/save-fails"; create KIND_PRELOAD=1; rc 1; out "not copied into node c1-control-plane"; out "save broken"; }
t "[copy] import into one node or docker save fails: error naming the node" a_import
a_lost() { echo "$KQ" > "$D/lost"; create KIND_PRELOAD=1; rc 1; out "ERROR: image $KQ is not on node c1-control-plane"; : > "$D/no-nodes"; create KIND_PRELOAD=1; rc 1; out "kind lists no nodes"; }
t "[copy] import says fine but the image is missing, or no node is listed: error, never silent" a_lost

echo; echo "kind-images tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
