#!/usr/bin/env bash
# =============================================================================
# Stand-in for ci/scripts/upgrade-matrix.sh tests (review item H4): kind, docker, and the tool image's helm4 and
# kubectl. Real helm (v3) renders the charts (released .tgz packages and charts/<chart>), so the objects of an old and
# a new version differ exactly as their templates do.
#   fake-upgrade-cluster.sh kind|docker <args>      as the binaries
#   fake-upgrade-cluster.sh tool <cmd...>           runs <cmd> with helm4 / kubectl on PATH replaced by this script
# State in $STUB: calls.log ("<who> <args>"), c/<cluster>/ (rel/<release>/<rev>.json objects + <rev>.meta
# "<status> <chart>-<version> <args file>", cur = current revision, left.json objects an upgrade did not delete,
# crds/<name> CRD text installed with the first install – helm never updates them).
# Switches (files in $STUB, absent = normal):
#   docker-info-rc        exit code of docker info            kind-create-fail   kind create fails (no cluster)
#   install-fail-<chart>-<version>   that install fails        upgrade-fail       every upgrade fails (message in file)
#   upgrade-conflict      an upgrade WITHOUT --force-conflicts fails with a ComplianceRule conflict (bug #12)
#   upgrade-conflict-other  same, but the conflict is about a ConfigMap (not bug #12)
#   rollback-fail         rollback fails                      keep-old           upgrade leaves removed objects
#   notready-from-rev-<N> pods not ready from revision N on   notready-chart-<chart>  that release's pods never ready
#   flap                  pods ready on the 1st health read of a revision, not ready afterwards
#   list-failed           helm4 list shows status failed      diff-error         kubectl diff exits 2
#   live-unreadable       kubectl get daemonset,deployment,configmap fails
#   rollback-loses-settings   the rolled back objects lack the customer's label
#   upgrade-noop          upgrade "succeeds" but the release keeps the old chart and objects
#   rollback-noop         rollback "succeeds" but the release stays on the current chart
# =============================================================================
set -uo pipefail
ME=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
who=$1; shift
echo "$who $*" >> "$STUB/calls.log"
sw() { [ -f "$STUB/$1" ]; }
cluster() { sed -n 's/^cluster: //p' "${KUBECONFIG:-/dev/null}" 2>/dev/null | head -1; }

case $who in
docker) case ${1:-} in info) exit "$(cat "$STUB/docker-info-rc" 2>/dev/null || echo 0)" ;; *) exit 0 ;; esac ;;
kind)
  case ${1:-} in
    version) echo "kind v0.27.0 (fake)"; exit 0 ;;
    create)
      shift; name="" kc="" img=""
      while [ $# -gt 0 ]; do case $1 in --name) name=$2; shift ;; --kubeconfig) kc=$2; shift ;; --image) img=$2; shift ;; esac; shift; done
      sw kind-create-fail && { echo "ERROR: failed to create cluster: fake node image pull error"; exit 1; }
      d="$STUB/c/$name"; mkdir -p "$d/rel" "$d/crds"; echo '[]' > "$d/left.json"
      v=${img#kindest/node:}; echo "${v%%@*}" > "$d/version"
      printf 'apiVersion: v1\nkind: Config\ncluster: %s\n' "$name" > "$kc"; exit 0 ;;
    delete)
      shift; name=""; while [ $# -gt 0 ]; do case $1 in --name) name=$2; shift ;; esac; shift; done
      [ -n "$name" ] || { echo "ERROR: fake kind: delete without --name would delete the default cluster 'kind'" >&2; echo "DANGER empty-name-delete" >> "$STUB/calls.log"; exit 1; }
      rm -rf "${STUB:?}/c/$name"; exit 0 ;;
  esac; exit 0 ;;
tool)
  mkdir -p "$STUB/bin"
  for b in helm4 kubectl; do printf '#!/usr/bin/env bash\nexec "%s" %s "$@"\n' "$ME" "$b" > "$STUB/bin/$b"; chmod +x "$STUB/bin/$b"; done
  PATH="$STUB/bin:$PATH" exec "$@" ;;
esac

# ------------------------------------------------------------ in-cluster ---
# no cluster needed: versions and rendering
case "$who ${1:-}" in
  "helm4 version") echo "v4.0.0+fake"; exit 0 ;;
  "helm4 template") shift; exec helm template "$@" ;;
  "kubectl version") echo "Client Version: v1.30.0 (fake)"; exit 0 ;;
esac
CL=$(cluster); D="$STUB/c/$CL"
[ -n "$CL" ] && [ -d "$D" ] || { echo "fake: no cluster '$CL' (kubeconfig ${KUBECONFIG:-none})" >&2; exit 1; }
cur() { cat "$D/rel/$1/cur" 2>/dev/null; }
objs() {  # every object in the cluster: current revision of each release + what upgrades left behind
  { for r in "$D"/rel/*/; do [ -d "$r" ] || continue; n=$(basename "$r"); cat "$r/$(cur "$n").json"; done; cat "$D/left.json"; } | jq -cs 'add // []'
}
render() {  # render <release> <chart> <args...> -> objects JSON on stdout (namespace default added)
  local rel=$1 chart=$2; shift 2; local out
  out=$(helm template "$rel" "$chart" "$@" 2>&1) || { echo "${out#Error: }" >&2; return 1; }
  printf '%s\n' "$out" | yq ea -o=json -I0 '[.] | map(select(. != null))' \
    | jq -c 'map(. + {metadata: (.metadata + (if .kind | IN("Namespace", "CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding") then {} else {namespace: (.metadata.namespace // "default")} end))})'
}
args_of() {  # args_of <file>: the stored --set / --set-file arguments, one per line
  [ -f "$1" ] && cat "$1"
}
case $who in
helm4)
  sub=${1:-}; shift || true
  case $sub in
    version) echo "v4.0.0+fake"; exit 0 ;;
    template) exec helm template "$@" ;;
    install)
      rel=$1; chart=$2; shift 2; a=()
      while [ $# -gt 0 ]; do case $1 in --timeout|-n) shift ;; --wait) ;; *) a+=("$1") ;; esac; shift; done
      [ -d "$D/rel/$rel" ] && { echo "Error: INSTALLATION FAILED: cannot re-use a name that is still in use"; exit 1; }
      cv=$(helm show chart "$chart" 2>/dev/null | yq -r '.name + "-" + .version')
      sw "install-fail-$cv" && { echo "Error: INSTALLATION FAILED: fake: $cv does not install"; exit 1; }
      mkdir -p "$D/rel/$rel"; printf '%s\n' "${a[@]+"${a[@]}"}" > "$D/rel/$rel/args"
      render "$rel" "$chart" "${a[@]+"${a[@]}"}" > "$D/rel/$rel/1.json" || { rm -rf "${D:?}/rel/$rel"; echo "Error: INSTALLATION FAILED"; exit 1; }
      echo "deployed $cv" > "$D/rel/$rel/1.meta"; echo 1 > "$D/rel/$rel/cur"
      # crds/ of the chart: installed on the first install only
      tmp=$(mktemp -d); if [ -d "$chart" ]; then cp -r "$chart" "$tmp/"; else tar -xzf "$chart" -C "$tmp"; fi
      for f in "$tmp"/*/crds/*.yaml; do [ -f "$f" ] || continue; n=$(yq -r '.metadata.name' "$f"); cp "$f" "$D/crds/$n"; done; rm -rf "$tmp"
      echo "NAME: $rel"; echo "STATUS: deployed"; exit 0 ;;
    upgrade)
      rel=$1; chart=$2; shift 2; force=0; reuse=0
      while [ $# -gt 0 ]; do case $1 in --timeout|-n) shift ;; --force-conflicts) force=1 ;; --reset-then-reuse-values) reuse=1 ;; esac; shift; done
      [ -d "$D/rel/$rel" ] || { echo "Error: UPGRADE FAILED: \"$rel\" has no deployed releases"; exit 1; }
      [ "$reuse" = 1 ] || { echo "Error: fake: upgrade without --reset-then-reuse-values (the customer's values would be lost)"; exit 1; }
      sw upgrade-fail && { echo "Error: UPGRADE FAILED: $(cat "$STUB/upgrade-fail")"; exit 1; }
      if [ "$force" = 0 ] && sw upgrade-conflict; then echo 'Error: UPGRADE FAILED: conflict occurred while applying object /N032 compliance.uptycs.io/v1, Kind=ComplianceRule: Apply failed with 1 conflict: conflict with "kubectl-client-side-apply": .spec'; exit 1; fi
      if [ "$force" = 0 ] && sw upgrade-conflict-other; then echo 'Error: UPGRADE FAILED: conflict occurred while applying object osq-ns/osq-config /v1, Kind=ConfigMap: Apply failed with 1 conflict'; exit 1; fi
      mapfile -t a < "$D/rel/$rel/args"
      c=$(cur "$rel"); n=$((c + 1))
      render "$rel" "$chart" "${a[@]+"${a[@]}"}" > "$D/rel/$rel/$n.json" || { rm -f "$D/rel/$rel/$n.json"; echo "Error: UPGRADE FAILED: render"; exit 1; }
      if sw keep-old; then   # objects the new revision no longer has stay in the cluster
        jq -c --slurpfile new "$D/rel/$rel/$n.json" --slurpfile left "$D/left.json" '
          ($new[0] | map(.kind + "/" + .metadata.name)) as $k | $left[0] + [.[] | select((.kind + "/" + .metadata.name) as $x | $k | index($x) | not)]' \
          "$D/rel/$rel/$c.json" > "$D/left.tmp" && mv "$D/left.tmp" "$D/left.json"
      fi
      if sw upgrade-noop; then cp "$D/rel/$rel/$c.json" "$D/rel/$rel/$n.json"; echo "deployed $(cut -d' ' -f2 "$D/rel/$rel/$c.meta")" > "$D/rel/$rel/$n.meta"
      else echo "deployed $(helm show chart "$chart" 2>/dev/null | yq -r '.name + "-" + .version')" > "$D/rel/$rel/$n.meta"; fi
      sed -i 's/^deployed /superseded /' "$D/rel/$rel/$c.meta"; echo "$n" > "$D/rel/$rel/cur"
      echo "Release \"$rel\" has been upgraded."; exit 0 ;;
    rollback)
      rel=$1; to=$2
      sw rollback-fail && { echo "Error: ROLLBACK FAILED: fake"; exit 1; }
      [ -f "$D/rel/$rel/$to.json" ] || { echo "Error: release has no $to version"; exit 1; }
      c=$(cur "$rel"); n=$((c + 1))
      src=$to; sw rollback-noop && src=$c   # rollback-noop: "succeeds" but stays on the current revision's chart
      cp "$D/rel/$rel/$src.json" "$D/rel/$rel/$n.json"; echo "deployed $(cut -d' ' -f2 "$D/rel/$rel/$src.meta")" > "$D/rel/$rel/$n.meta"
      sw rollback-loses-settings && sed -i 's/um-osq-team//g' "$D/rel/$rel/$n.json"
      sed -i 's/^deployed /superseded /' "$D/rel/$rel/$c.meta"; echo "$n" > "$D/rel/$rel/cur"
      echo "Rollback was a success! Happy Helming!"; exit 0 ;;
    get)
      [ "${1:-}" = manifest ] && [ -d "$D/rel/${2:-x}" ] || { echo "Error: release: not found"; exit 1; }
      jq -c '.[]' "$D/rel/$2/$(cur "$2").json" | while IFS= read -r o; do echo "---"; yq -P <<<"$o"; done; exit 0 ;;
    list)
      for r in "$D"/rel/*/; do [ -d "$r" ] || continue; n=$(basename "$r"); c=$(cur "$n"); read -r st ch < "$r/$c.meta"
        sw list-failed && st=failed
        jq -cn --arg n "$n" --arg st "$st" --arg ch "$ch" --arg rv "$c" '{name: $n, status: $st, chart: $ch, revision: $rv}'; done | jq -cs '.'; exit 0 ;;
  esac; exit 0 ;;
kubectl)
  sub=${1:-}; shift || true
  case $sub in
    version) echo "Client Version: v1.30.0 (fake)"; exit 0 ;;
    get)
      what=$1; shift; ns="" name="" out=""
      while [ $# -gt 0 ]; do case $1 in -n) ns=$2; shift ;; -o) out=$2; shift ;; --ignore-not-found|--no-headers) ;; *) name=$1 ;; esac; shift; done
      case $what in
        daemonset,deployment,configmap)
          sw live-unreadable && { echo "error: fake: timeout" >&2; exit 1; }
          objs | jq -c --arg ns "$ns" '{items: [.[] | select((.kind | IN("DaemonSet", "Deployment", "ConfigMap")) and .metadata.namespace == $ns)]}'; exit 0 ;;
        nodes) echo "$CL-control-plane Ready control-plane 1m $(cat "$D/version")"; exit 0 ;;
        pods)
          reads="$D/reads"; touch "$reads"
          objs | jq -c --arg ns "$ns" --arg nrfrom "$(ls "$STUB"/notready-from-rev-* 2>/dev/null | sed 's/.*-//' | head -1)" \
              --arg nrchart "$(ls "$STUB"/notready-chart-* 2>/dev/null | sed 's/.*notready-chart-//' | head -1)" \
              --arg flap "$(sw flap && grep -c . "$reads")" --argjson revs "$(for r in "$D"/rel/*/; do [ -d "$r" ] || continue; jq -cn --arg n "$(basename "$r")" --arg c "$(cur "$(basename "$r")")" '{($n): ($c | tonumber)}'; done | jq -cs 'add // {}')" '
            {items: [.[] | select((.kind == "DaemonSet" or .kind == "Deployment") and .metadata.namespace == $ns) | . as $w
              | ($w.metadata.labels.release // "") as $rel
              | (($nrfrom != "" and ($revs[$rel] // 0) >= ($nrfrom | tonumber)) or ($nrchart != "" and $rel == $nrchart) or ($flap != "" and ($flap | tonumber) > 0)) as $bad
              | {metadata: {name: "\($w.metadata.name)-abc12", namespace: $ns},
                 status: {phase: "Running", containerStatuses: [($w.spec.template.spec.containers // [])[] | {name, ready: ($bad | not)}]}}]}'
          echo x >> "$reads"; exit 0 ;;
        *)
          objs | jq -r --arg k "$what" --arg n "$name" --arg ns "$ns" '.[] | select((.kind | ascii_downcase) == ($k | ascii_downcase) and .metadata.name == $n and ($ns == "" or .metadata.namespace == $ns)) | "\(.kind | ascii_downcase)/\(.metadata.name)"' | head -1
          exit 0 ;;
      esac ;;
    diff)
      [ "${1:-}" = -f ] || exit 2
      sw diff-error && { echo "error: fake: the server could not be reached"; exit 2; }
      rc=0
      for f in "$2"/*.yaml; do [ -f "$f" ] || continue; n=$(yq -r '.metadata.name' "$f")
        if ! cmp -s "$f" "$D/crds/$n"; then echo "diff -u -N /tmp/LIVE/$n /tmp/MERGED/$n"; diff -u "$D/crds/$n" "$f" | grep -E '^[-+][^-+]' | head -5; rc=1; fi   # -u: busybox and GNU agree
      done; exit "$rc" ;;
  esac; exit 0 ;;
esac
