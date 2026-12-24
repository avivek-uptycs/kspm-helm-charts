#!/usr/bin/env bash
# =============================================================================
# fake-agents-cluster.sh – stand-in for kubectl against a pretend QA cluster, for the cluster-agents.sh tests.
#   fake-agents-cluster.sh <kubectl args...>
# The cluster is a folder ($FAKE_CLUSTER_DIR) the test builds (cluster-agents_test.sh: make_world), shaped like the
# real QA cluster surveyed on 2026-12-22:
#   version.json  workloads.json (DaemonSets + Deployments)  pods.json  cm-<ns>-<name>.json  webhooks.json
#   endpoints-<ns>-<name>.json  crds (one CRD name per line)
#   logs/<pod>.log    the pod's stdout, every line "<RFC3339 time> <text>" (as kubectl logs --timestamps shows it)
#   fs/<pod>/<path>   the files a command inside the pod sees (/host/... = the node, /etc/osquery/... = the mounts)
# Behaves like the real kubectl where the check relies on it:
#   get pods -n NS -l k=v,...      only that namespace's pods with ALL those labels
#   get configmap / endpoints / crd of a missing object: "Error from server (NotFound): ...", exit 1
#   logs: without --timestamps the time column is removed; --tail=N; --since-time=T keeps lines at or after T
#   exec -- <cmd>: only cat, head -n, tail -n, wc -c, cmp -s, ls -1 – on fs/<pod>; a missing file: exit 1 (cmp: 2)
# Anything else (e.g. a call that CHANGES the cluster, or another command in exec) fails with exit 99.
# Fault injection: file "down" -> every call fails like an unreachable API; "fail-<verb>-<what>" -> that call fails.
# Every call is appended to calls.log.
# =============================================================================
set -uo pipefail
D=${FAKE_CLUSTER_DIR:?FAKE_CLUSTER_DIR not set}
echo "kubectl $*" >> "$D/calls.log"
unsupported() { echo "fake-agents-cluster: unsupported call: kubectl $*" >&2; exit 99; }
notfound() { echo "Error from server (NotFound): $1 \"$2\" not found" >&2; exit 1; }

ns=""; sel=""; out=""; c=""; tail=""; ts=0; since=""; all_ns=0; args=(); after=()
while [ $# -gt 0 ]; do
  case $1 in
    --) shift; after=("$@"); break ;;
    -n) ns=$2; shift 2 ;;
    -l) sel=$2; shift 2 ;;
    -o) out=$2; shift 2 ;;
    -c) c=$2; shift 2 ;;
    -A|--all-namespaces) all_ns=1; shift ;;
    --tail=*) tail=${1#--tail=}; shift ;;
    --timestamps) ts=1; shift ;;
    --since-time=*) since=${1#--since-time=}; shift ;;
    --request-timeout=*) shift ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
verb=${1:-}

if [ -f "$D/down" ]; then echo "Unable to connect to the server: dial tcp 192.168.144.170:6443: i/o timeout" >&2; exit 1; fi
[ -f "$D/fail-$verb-${2:-}" ] && { cat "$D/fail-$verb-${2:-}" >&2; exit 1; }

case "$verb" in
  version) [ "$out" = json ] || unsupported "$@"; cat "$D/version.json" ;;
  get)
    case ${2:-} in
      daemonsets,deployments) [ "$out" = json ] && [ "$all_ns" = 1 ] || unsupported "$@"; cat "$D/workloads.json" ;;
      pods) [ "$out" = json ] && [ -n "$ns" ] && [ -n "$sel" ] || unsupported "$@"
            jq --arg ns "$ns" --arg sel "$sel" '
              ($sel | split(",") | map(split("=") | {key:.[0], value:(.[1:] | join("="))}) | from_entries) as $want
              | {kind:"List", items:[.items[] | select(.metadata.namespace == $ns)
                  | select(. as $p | $want | to_entries | all(.value == ($p.metadata.labels[.key] // null)))]}' "$D/pods.json" ;;
      configmap) [ "$out" = json ] && [ -n "$ns" ] && [ -n "${3:-}" ] || unsupported "$@"
            f=$D/cm-$ns-$3.json; [ -f "$f" ] || notfound configmaps "$3"; cat "$f" ;;
      endpoints) [ "$out" = json ] && [ -n "$ns" ] && [ -n "${3:-}" ] || unsupported "$@"
            f=$D/endpoints-$ns-$3.json; [ -f "$f" ] || notfound endpoints "$3"; cat "$f" ;;
      validatingwebhookconfigurations) [ "$out" = json ] || unsupported "$@"; cat "$D/webhooks.json" ;;
      crd) [ "$out" = name ] && [ -n "${3:-}" ] || unsupported "$@"
            grep -qxF "$3" "$D/crds" 2>/dev/null || notfound customresourcedefinitions.apiextensions.k8s.io "$3"
            echo "customresourcedefinition.apiextensions.k8s.io/$3" ;;
      *) unsupported "$@" ;;
    esac ;;
  logs)
    pod=${2:-}; [ -n "$ns" ] && [ -n "$pod" ] && [ -n "$c" ] || unsupported "$@"
    f=$D/logs/$pod.log; [ -f "$f" ] || notfound pods "$pod"
    { if [ -n "$since" ]; then awk -v s="$since" '$1 >= s' "$f"; else cat "$f"; fi; } \
      | { if [ -n "$tail" ]; then tail -n "$tail"; else cat; fi; } \
      | { if [ "$ts" = 1 ]; then cat; else cut -d' ' -f2-; fi; } ;;
  exec)
    pod=${2:-}; [ -n "$ns" ] && [ -n "$pod" ] && [ -n "$c" ] && [ ${#after[@]} -gt 0 ] || unsupported "$@"
    R=$D/fs/$pod; [ -d "$R" ] || notfound pods "$pod"
    set -- "${after[@]}"
    case $1 in
      cat)  [ $# = 2 ] || unsupported exec "$@"; [ -f "$R$2" ] || { echo "cat: can't open '$2': No such file or directory" >&2; exit 1; }; cat "$R$2" ;;
      head|tail) [ $# = 4 ] && [ "$2" = -n ] || unsupported exec "$@"
            [ -f "$R$4" ] || { echo "$1: can't open '$4': No such file or directory" >&2; exit 1; }; "$1" -n "$3" "$R$4" ;;
      wc)   [ $# = 3 ] && [ "$2" = -c ] || unsupported exec "$@"
            [ -f "$R$3" ] || { echo "wc: $3: No such file or directory" >&2; exit 1; }; echo "$(wc -c < "$R$3" | tr -d ' ') $3" ;;
      cmp)  [ $# = 4 ] && [ "$2" = -s ] || unsupported exec "$@"
            { [ -f "$R$3" ] && [ -f "$R$4" ]; } || exit 2; cmp -s "$R$3" "$R$4" ;;
      ls)   [ $# = 3 ] && [ "$2" = -1 ] || unsupported exec "$@"
            [ -d "$R$3" ] || { echo "ls: $3: No such file or directory" >&2; exit 1; }; ls -1 "$R$3" ;;
      *) unsupported exec "$@" ;;
    esac ;;
  *) unsupported "$@" ;;
esac
