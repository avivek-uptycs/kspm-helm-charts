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
# workers is tainted, as in kind; a scenario's taints come from the kind config's JoinConfiguration patch, matched
# as Kubernetes does: key, operator Equal (value) / Exists, effect; PreferNoSchedule never blocks); a Deployment gets its replicas on the first allowed worker (else control-plane).
# Switches (files in $STUB, absent = normal):
#   docker-info-rc     exit code of docker info          kind-create-rc   exit code of kind create (no cluster)
#   node-notready      nodes stay NotReady               install-fail     helm4 install fails (message in the file)
#   pods-notready      pods Running but not ready        unsettled        DaemonSets never schedule everything
#   ns-stuck           namespaces of an uninstalled release never go
#   uninstall-keeps    helm4 uninstall keeps the release (fails)
#   kubectl-down       every kubectl get fails (cluster unreachable)
#   many-pods          4000 extra kube-system pods (a real cluster's pod list is too big for a command argument)
#   images-fail        the image check (lib/scenario.sh images) does not run
#   logs-fail          kubectl logs fails                exec-fail        kubectl exec fails
#   sar-fail           the SubjectAccessReview is refused                 exec-hang        kubectl exec never answers
#   pull-fail          images (one per line) that cannot be downloaded: their pods stay Pending, ImagePullBackOff;
#                      "main <image>" / "pr <image>" = only while main's / the PR's chart is installed
#   taints-lost        kind makes the nodes without the scenario's taints
#   taints-changed     kind changes the scenario's taints: file says "value" (value -> changed) or "effect"
# pod_logs / container_file / can_i: a pod's log is its template annotation fake/log, its files the JSON map in
# fake/files ({"<path>": "<content>"}); kubectl exec only knows `cat <path>`. A SubjectAccessReview is answered from
# the release's Roles / ClusterRoles and their bindings to the ServiceAccount (verbs, apiGroups, resources, "*").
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
      yq -o=json '.nodes | map(. + {"_taints": ([(.kubeadmConfigPatches // [])[] | from_yaml | .nodeRegistration.taints // []] | flatten)})' "$cfg" \
        | jq -c --arg n "$name" --arg lost "$(sw taints-lost && echo 1)" --arg chg "$(cat "$STUB/taints-changed" 2>/dev/null)" '
        (length > 1) as $multi
        | [to_entries[] | (if .value.role == "control-plane" then "control-plane" elif .key == 1 then "worker" else "worker\(.key)" end) as $s
           | {name: "\($n)-\($s)", short: $s,
              labels: ({"kubernetes.io/hostname": "\($n)-\($s)", "kubernetes.io/os": "linux"}
                       + (if $s == "control-plane" then {"node-role.kubernetes.io/control-plane": ""} else {} end)
                       + (.value.labels // {} | map_values(tostring))),
              taints: ((if $s == "control-plane" and $multi then [{key: "node-role.kubernetes.io/control-plane", effect: "NoSchedule"}] else [] end)
                       + (if $lost == "1" then [] else .value._taints // [] | map(if $chg == "value" then .value = "changed"
                          elif $chg == "effect" then .effect = (if .effect == "NoExecute" then "NoSchedule" else "NoExecute" end) else . end) end))}]' > "$d/nodes.json"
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
  local pfl="" a b side; side=$(cat "$D/side" 2>/dev/null)
  while read -r a b; do [ -n "$a" ] || continue; if [ -z "$b" ]; then pfl+="$a"$'\n'; elif [ "$a" = "$side" ]; then pfl+="$b"$'\n'; fi; done < <(cat "$STUB/pull-fail" 2>/dev/null)
  jq -cn --argjson o "$(objs)" --slurpfile nodes "$D/nodes.json" --arg notready "$(sw pods-notready && echo 1)" \
    --arg pullfail "$pfl" '
    def allowed($t; $n): ($t.spec.nodeSelector // {}) as $ns
      | (all($ns | to_entries[]; $n.labels[.key] == (.value | tostring)))
      and (($t.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms // null) as $terms
           | $terms == null or any($terms[]; all((.matchExpressions // [])[];
               . as $e | ($n.labels | has($e.key)) as $has | ($n.labels[$e.key]) as $v
               | if $e.operator == "In" then $has and ($e.values | index($v) != null)
                 elif $e.operator == "NotIn" then ($has | not) or ($e.values | index($v) == null)
                 elif $e.operator == "Exists" then $has else ($has | not) end)))
      and all($n.taints[] | select(.effect != "PreferNoSchedule"); . as $tt | any(($t.spec.tolerations // [])[];
            ((.effect // "") == "" or .effect == $tt.effect)
            and (if (.operator // "Equal") == "Exists" then (.key // "") == "" or .key == $tt.key
                 else .key == $tt.key and (.value // "") == ($tt.value // "") end)));
    def pod($w; $node; $i): {metadata: {name: "\($w.metadata.name)-\($node.short // "pending")\(if $i > 0 then "-\($i)" else "" end)", namespace: $w.metadata.namespace,
        labels: ($w.spec.template.metadata.labels // {}), annotations: ($w.spec.template.metadata.annotations // {})},
      spec: ({containers: [($w.spec.template.spec.containers // [])[] | {name, image}]} + (if $node then {nodeName: $node.name} else {} end)),
      status: (([($w.spec.template.spec.containers // [])[] | .image as $im | ($pullfail | split("\n") | index($im)) != null] | any) as $pf
        | {phase: (if $node and ($pf | not) then "Running" else "Pending" end),
           containerStatuses: (if $node then [($w.spec.template.spec.containers // [])[] | (.image as $im | ($pullfail | split("\n") | index($im)) != null) as $f
             | {name, image: ("docker.io/" + .image), ready: ($notready != "1" and ($f | not))}
               + (if $f then {state: {waiting: {reason: "ImagePullBackOff"}}} else {state: {running: {}}} end)] else [] end)})};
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
      case $chart in */main/charts/*) echo main ;; *) echo pr ;; esac > "$D/side"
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
  podof() {  # podof <ns> <pod> [<container>]: the pod's JSON; exit 1 with kubectl's message when not there
    local p; p=$(pods_json | jq -c --arg ns "$1" --arg n "$2" '.items[] | select(.metadata.namespace == $ns and .metadata.name == $n)')
    [ -n "$p" ] || { echo "Error from server (NotFound): pods \"$2\" not found"; return 1; }
    if [ -n "${3:-}" ] && ! jq -e --arg c "$3" 'any(.spec.containers[]; .name == $c)' <<<"$p" >/dev/null; then
      echo "error: container $3 is not valid for pod $2"; return 1; fi
    printf '%s' "$p"
  }
  if [ "${1:-}" = logs ]; then   # logs -n <ns> <pod> [-c <c>] --tail=N --limit-bytes=N
    shift; ns="" pod="" c=""
    while [ $# -gt 0 ]; do case $1 in -n) ns=$2; shift ;; -c) c=$2; shift ;; --*) ;; *) pod=$1 ;; esac; shift; done
    sw logs-fail && { echo "Error from server: Get \"https://node:10250/containerLogs\": dial tcp: connection refused (fake)" >&2; exit 1; }
    p=$(podof "$ns" "$pod" "$c") || { echo "$p" >&2; exit 1; }
    jq -r '.metadata.annotations["fake/log"] // ""' <<<"$p"; exit 0
  fi
  if [ "${1:-}" = exec ]; then   # exec -n <ns> <pod> [-c <c>] -- cat <path>
    shift; ns="" pod="" c=""
    while [ $# -gt 0 ]; do case $1 in -n) ns=$2; shift ;; -c) c=$2; shift ;; --) shift; break ;; *) pod=$1 ;; esac; shift; done
    echo "exec-args $*" >> "$STUB/calls.log"
    sw exec-fail && { echo "error: unable to upgrade connection: container not found (fake)" >&2; exit 1; }
    sw exec-hang && exec sleep 20
    p=$(podof "$ns" "$pod" "$c") || { echo "$p" >&2; exit 1; }
    [ "${1:-}" = cat ] && [ $# = 2 ] || { echo "fake: exec knows only 'cat <path>', got: $*" >&2; exit 126; }
    # /big: 3 MB; when the reader stops early, this ends with SIGPIPE (exit 141) like the real kubectl
    if [ "$2" = /big ]; then yes "big file line" | head -c 3000000; exit "${PIPESTATUS[1]}"; fi
    jq -e --arg f "$2" '.metadata.annotations["fake/files"] // "{}" | fromjson | has($f)' <<<"$p" >/dev/null \
      || { echo "cat: can't open '$2': No such file or directory" >&2; exit 1; }
    jq -r --arg f "$2" '.metadata.annotations["fake/files"] | fromjson | .[$f]' <<<"$p"; exit 0
  fi
  if [ "${1:-}" = create ]; then   # create -f <SubjectAccessReview file> -o json
    sw sar-fail && { echo "Error from server (Forbidden): subjectaccessreviews is forbidden (fake)" >&2; exit 1; }
    objs | jq -c --slurpfile q "$3" '
      $q[0].spec as $q | $q.resourceAttributes as $a | ($q.user | split(":")) as $u
      | def subj: any((.subjects // [])[]; .kind == "ServiceAccount" and .name == $u[3] and (.namespace // "") == $u[2]);
        def ruleok: any(.rules[]?; ((.verbs // []) | any(. == "*" or . == $a.verb))
            and ((.apiGroups // []) | any(. == "*" or . == $a.group))
            and ((.resources // []) | any(. == "*" or . == ($a.resource + (if $a.subresource then "/" + $a.subresource else "" end)))));
        . as $all
        | ([$all[] | select(.kind == "ClusterRoleBinding" and subj) | .roleRef.name] as $crb
           | any($all[]; .kind == "ClusterRole" and (.metadata.name | IN($crb[])) and ruleok)) as $cluster
        | ([$all[] | select(.kind == "RoleBinding" and subj and (.metadata.namespace == $a.namespace)) | .roleRef] as $rb
           | any($all[]; ((.kind == "Role" and .metadata.namespace == $a.namespace) or .kind == "ClusterRole")
                 and (.kind as $k | .metadata.name as $n | any($rb[]; .kind == $k and .name == $n)) and ruleok)) as $ns
        | {kind: "SubjectAccessReview", status: {allowed: ($cluster or ($a.namespace != null and $ns))}}'
    exit 0
  fi
  [ "${1:-}" = get ] || exit 0
  what=$2; shift 2; ns="" fs="" out=""
  while [ $# -gt 0 ]; do case $1 in -n) ns=$2; shift ;; -A) ;; --field-selector) fs=${2#metadata.name=}; shift ;; -o) out=$2; shift ;; --no-headers) ;; *) [ -z "${pos:-}" ] && pos=$1 ;; esac; shift; done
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
