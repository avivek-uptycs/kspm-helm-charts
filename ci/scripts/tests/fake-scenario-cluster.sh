#!/usr/bin/env bash
# =============================================================================
# Stand-in for ci/scripts/cluster-scenarios.sh tests (plan piece 6): kind, docker, and the tool image's helm4 and
# kubectl. Real helm (v3) renders the charts, so main and PR differ exactly as their templates do.
#   fake-scenario-cluster.sh kind|docker <args>      as the binaries
#   fake-scenario-cluster.sh tool <cmd...>           runs <cmd> with helm4 / kubectl on PATH replaced by this script
# State in $STUB: calls.log ("<who> <args>"), c/<cluster>/ (nodes.json, version, rel/<release>.json rendered
# objects, crds.json CRDs left by uninstalls, stuck = namespaces that never go). The kubeconfig kind writes holds
# "cluster: <name>".
# Pods are made from the DaemonSets / Deployments: a DaemonSet gets one pod per node it may run on (nodeSelector,
# required node affinity In/NotIn/Exists/DoesNotExist, taints vs tolerations – the control-plane of a cluster with
# workers is tainted, as in kind); a Deployment gets its replicas on the first allowed worker (else control-plane).
# Switches (files in $STUB, absent = normal):
#   docker-info-rc     exit code of docker info          kind-create-rc   exit code of kind create (no cluster)
#   node-notready      nodes stay NotReady               install-fail     helm4 install fails (message in the file)
#   pods-notready      pods Running but not ready        unsettled        DaemonSets never schedule everything
#   ns-stuck           namespaces of an uninstalled release never go
#   uninstall-keeps    helm4 uninstall keeps the release (fails)
#   kubectl-down       every kubectl get fails (cluster unreachable)
#   many-pods          4000 extra kube-system pods (a real cluster's pod list is too big for a command argument)
#   images-fail        the image check (lib/scenario.sh images) does not run
# =============================================================================
set -uo pipefail
ME=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
who=$1; shift
echo "$who $*" >> "$STUB/calls.log"
sw() { [ -f "$STUB/$1" ]; }
cluster() { sed -n 's/^cluster: //p' "${KUBECONFIG:-/dev/null}" 2>/dev/null | head -1; }

case $who in
docker)
  case ${1:-} in info) exit "$(cat "$STUB/docker-info-rc" 2>/dev/null || echo 0)" ;; *) exit 0 ;; esac ;;
kind)
  case ${1:-} in
    version) echo "kind v0.27.0 (fake)"; exit 0 ;;
    create)
      shift; name="" cfg="" kc="" img=""
      while [ $# -gt 0 ]; do case $1 in --name) name=$2; shift ;; --config) cfg=$2; shift ;; --kubeconfig) kc=$2; shift ;; --image) img=$2; shift ;; esac; shift; done
      sw kind-create-rc && { echo "ERROR: failed to create cluster (fake)"; exit "$(cat "$STUB/kind-create-rc")"; }
      d="$STUB/c/$name"; mkdir -p "$d/rel"; echo '[]' > "$d/crds.json"; : > "$d/stuck"
      v=${img#kindest/node:}; echo "${v%%@*}" > "$d/version"
      yq -o=json '.nodes' "$cfg" | jq -c --arg n "$name" '
        (length > 1) as $multi
        | [to_entries[] | (if .value.role == "control-plane" then "control-plane" elif .key == 1 then "worker" else "worker\(.key)" end) as $s
           | {name: "\($n)-\($s)", short: $s,
              labels: ({"kubernetes.io/hostname": "\($n)-\($s)", "kubernetes.io/os": "linux"}
                       + (if $s == "control-plane" then {"node-role.kubernetes.io/control-plane": ""} else {} end)
                       + (.value.labels // {} | map_values(tostring))),
              taints: (if $s == "control-plane" and $multi then [{key: "node-role.kubernetes.io/control-plane", effect: "NoSchedule"}] else [] end)}]' > "$d/nodes.json"
      printf 'apiVersion: v1\nkind: Config\ncluster: %s\n' "$name" > "$kc"; exit 0 ;;
    delete)
      shift; name=""; while [ $# -gt 0 ]; do case $1 in --name) name=$2; shift ;; esac; shift; done
      [ -n "$name" ] || { echo "ERROR: fake kind: delete without --name would delete the default cluster 'kind'" >&2; echo "DANGER empty-name-delete" >> "$STUB/calls.log"; exit 1; }
      rm -rf "${STUB:?}/c/$name"; exit 0 ;;
  esac; exit 0 ;;
tool)
  sw images-fail && [[ "$*" == *"scenario.sh images"* ]] && { echo "fake: image check broken" >&2; exit 1; }
  mkdir -p "$STUB/bin"
  for b in helm4 kubectl; do printf '#!/usr/bin/env bash\nexec "%s" %s "$@"\n' "$ME" "$b" > "$STUB/bin/$b"; chmod +x "$STUB/bin/$b"; done
  PATH="$STUB/bin:$PATH" exec "$@" ;;
esac

# ------------------------------------------------------------ in-cluster ---
CL=$(cluster); D="$STUB/c/$CL"
objs() { cat "$D"/rel/*.json 2>/dev/null | jq -cs 'add // []'; }
pods_json() {  # all pods made from the workloads
  jq -cn --argjson o "$(objs)" --slurpfile nodes "$D/nodes.json" --arg notready "$(sw pods-notready && echo 1)" '
    def allowed($t; $n): ($t.spec.nodeSelector // {}) as $ns
      | (all($ns | to_entries[]; $n.labels[.key] == (.value | tostring)))
      and (($t.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms // null) as $terms
           | $terms == null or any($terms[]; all((.matchExpressions // [])[];
               . as $e | ($n.labels | has($e.key)) as $has | ($n.labels[$e.key]) as $v
               | if $e.operator == "In" then $has and ($e.values | index($v) != null)
                 elif $e.operator == "NotIn" then ($has | not) or ($e.values | index($v) == null)
                 elif $e.operator == "Exists" then $has else ($has | not) end)))
      and all($n.taints[]; . as $tt | any(($t.spec.tolerations // [])[]; (.operator == "Exists" and (.key // "") == "") or .key == $tt.key));
    def pod($w; $node; $i): {metadata: {name: "\($w.metadata.name)-\($node.short // "pending")\(if $i > 0 then "-\($i)" else "" end)", namespace: $w.metadata.namespace,
        labels: ($w.spec.template.metadata.labels // {})},
      spec: ({} + (if $node then {nodeName: $node.name} else {} end)),
      status: {phase: (if $node then "Running" else "Pending" end),
               containerStatuses: (if $node then [($w.spec.template.spec.containers // [])[] | {name, ready: ($notready != "1")}] else [] end)}};
    {apiVersion: "v1", kind: "List", items: [
      ($o[] | select(.kind == "DaemonSet") | . as $w | $nodes[0][] | select(allowed($w.spec.template; .)) | pod($w; .; 0)),
      ($o[] | select(.kind == "Deployment") | . as $w
       | ([$nodes[0][] | select(allowed($w.spec.template; .))] | sort_by(if .short == "control-plane" then 1 else 0 end) | first) as $node
       | range(0; $w.spec.replicas // 1) as $i | pod($w; $node; $i))]}'
}
case $who in
helm4)
  case ${1:-} in
    version) echo "v4.0.0+fake"; exit 0 ;;
    install)
      rel=$2; chart=$3; shift 3; args=()
      while [ $# -gt 0 ]; do case $1 in --timeout) shift ;; *) args+=("$1") ;; esac; shift; done
      [ -f "$D/rel/$rel.json" ] && { echo "Error: INSTALLATION FAILED: cannot re-use a name that is still in use"; exit 1; }
      sw install-fail && { echo "Error: INSTALLATION FAILED: $(cat "$STUB/install-fail")"; exit 1; }
      out=$(helm template "$rel" "$chart" --include-crds "${args[@]}" 2>&1) || { echo "Error: INSTALLATION FAILED: ${out#Error: }"; exit 1; }
      printf '%s\n' "$out" | yq ea -o=json -I0 '[.] | map(select(. != null))' | jq -c --arg ns default '
        map(. + {metadata: (.metadata + (if .kind | IN("Namespace", "CustomResourceDefinition", "ClusterRole", "ClusterRoleBinding") then {} else {namespace: (.metadata.namespace // $ns)} end) + {generation: 1})})' > "$D/rel/$rel.json"
      echo "NAME: $rel"; echo "STATUS: deployed"; exit 0 ;;
    status) [ -f "$D/rel/$2.json" ]; exit ;;
    get) [ "${2:-}" = manifest ] && [ -f "$D/rel/$3.json" ] || { echo "Error: release: not found"; exit 1; }
      jq -c '.[]' "$D/rel/$3.json" | while IFS= read -r o; do echo "---"; yq -P <<<"$o"; done; exit 0 ;;
    uninstall)
      [ -f "$D/rel/$2.json" ] || { echo "Error: uninstall: Release not loaded: $2: release: not found"; exit 1; }
      sw uninstall-keeps && { echo "Error: uninstallation completed with 1 error(s): fake"; exit 1; }
      jq -c --slurpfile c "$D/crds.json" '$c[0] + [.[] | select(.kind == "CustomResourceDefinition")]' "$D/rel/$2.json" > "$D/crds.tmp" && mv "$D/crds.tmp" "$D/crds.json"
      sw ns-stuck && jq -r '.[] | select(.kind == "Namespace") | .metadata.name' "$D/rel/$2.json" >> "$D/stuck"
      rm -f "$D/rel/$2.json"; echo "release \"$2\" uninstalled"; exit 0 ;;
    list) for f in "$D"/rel/*.json; do [ -f "$f" ] && basename "$f" .json; done; exit 0 ;;
  esac; exit 0 ;;
kubectl)
  [ "${1:-}" = version ] && { echo "Client Version: v1.30.0 (fake)"; exit 0; }
  sw kubectl-down && { echo "The connection to the server was refused (fake)"; exit 1; }
  if [ "${1:-}" = delete ]; then   # delete -f <crds dir> --ignore-not-found: those CRDs go
    names=$(cat "$3"/*.yaml 2>/dev/null | yq ea -r 'select(.kind == "CustomResourceDefinition") | .metadata.name' | grep -v '^---$')
    jq -c --arg n "$names" '[.[] | select(.metadata.name as $x | ($n | split("\n") | index($x)) | not)]' "$D/crds.json" > "$D/crds.tmp" && mv "$D/crds.tmp" "$D/crds.json"; exit 0
  fi
  [ "${1:-}" = get ] || exit 0
  what=$2; shift 2; ns="" fs="" out="" nohead=""
  while [ $# -gt 0 ]; do case $1 in -n) ns=$2; shift ;; -A) ;; --field-selector) fs=${2#metadata.name=}; shift ;; -o) out=$2; shift ;; --no-headers) nohead=1 ;; *) [ -z "${pos:-}" ] && pos=$1 ;; esac; shift; done
  case $what in
    nodes)
      if [ "$out" = json ]; then jq -c '{items: [.[] | {metadata: {name, labels}, spec: {taints}}]}' "$D/nodes.json"
      else st=Ready; sw node-notready && st=NotReady
        jq -r --arg st "$st" --arg v "$(cat "$D/version")" '.[] | "\(.name) \($st) role 1m \($v)"' "$D/nodes.json"; fi; exit 0 ;;
    pods) if sw many-pods; then pods_json | jq -c '.items += [range(0; 4000) | {metadata: {name: "filler-\(.)-\("x" * 40)", namespace: "kube-system", labels: {app: "filler"}}, spec: {nodeName: "n"}, status: {phase: "Running", containerStatuses: [{name: "c", ready: true}]}}]'
          else pods_json; fi; exit 0 ;;
    namespace|namespaces)
      n=${pos:-}; [ -n "$n" ] || exit 0
      [ "$n" = default ] && exit 0
      if objs | jq -e --arg n "$n" 'any(.[]; .kind == "Namespace" and .metadata.name == $n)' >/dev/null || grep -qx "$n" "$D/stuck"; then echo "$n Active"; exit 0; fi
      echo "Error from server (NotFound): namespaces \"$n\" not found"; exit 1 ;;
    daemonsets,deployments)
      objs | jq -c --arg uns "$(sw unsettled && echo 1)" --argjson pods "$(pods_json)" '
        {items: [.[] | select(.kind == "DaemonSet" or .kind == "Deployment") | . as $w
          | ([$pods.items[] | select(.metadata.name | startswith($w.metadata.name + "-")) | select(.spec.nodeName)] | length) as $n
          | . + {status: (if .kind == "DaemonSet" then {observedGeneration: 1, desiredNumberScheduled: $n, currentNumberScheduled: (if $uns == "1" then ([$n - 1, 0] | max) else $n end), numberMisscheduled: 0}
                          else {observedGeneration: 1, replicas: (if $uns == "1" then 0 else (.spec.replicas // 1) end)} end)}]}'
      exit 0 ;;
    *)
      k=$(tr 'A-Z' 'a-z' <<<"$what")
      known="namespace daemonset deployment configmap secret service serviceaccount clusterrole clusterrolebinding role rolebinding customresourcedefinition validatingwebhookconfiguration networkpolicy"
      [[ " $known " == *" $k "* ]] || { echo "error: the server doesn't have a resource type \"$what\""; exit 1; }
      { objs; cat "$D/crds.json"; } | jq -cs --arg k "$k" --arg name "$fs" --arg ns "$ns" '
        {items: [add[] | select((.kind | ascii_downcase) == $k and .metadata.name == $name and ($ns == "" or .metadata.namespace == $ns))] | unique_by(.metadata.name + "/" + (.metadata.namespace // ""))}'
      exit 0 ;;
  esac ;;
esac
