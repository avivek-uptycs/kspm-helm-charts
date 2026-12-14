#!/usr/bin/env bash
# =============================================================================
# fake-cluster.sh – stand-in for kubectl / helm4 / helm (3) against a recorded cluster, for the cluster-check tests.
#   fake-cluster.sh kubectl|helm4|helm3 <args...>
# The cluster is a folder of JSON files ($FAKE_CLUSTER_DIR; start: tests/fixtures/qa-cluster = the real QA cluster
# as surveyed on 2026-12-11, trimmed to the fields the check reads). Tests change these files to build a situation.
#   version.json  nodes.json  workloads.json (DaemonSets+Deployments+StatefulSets)  pods.json (every pod)
#   cani (yes|no)  helm-list.json (what both Helms read from the release Secrets)  helm3-list.json (optional:
#   Helm 3 sees something else)  history-<ns>-<name>.json
# Behaves like the real tools where the check relies on it (each point checked on the QA cluster 2026-12-11):
#   helm4 list shows every status; helm (3) list shows only deployed/failed unless -a; helm4 has no -a flag
#   kubectl get pods -n NS -l k=v,k2=v2 returns only that namespace's pods carrying ALL those labels
#   helm history of a missing release: "Error: release: not found", exit 1
# Any call it does not know (e.g. anything that CHANGES the cluster) fails with exit 99 – so the check must stay read-only.
# Fault injection: file "down" -> every call fails like an unreachable API; "hang" -> every call sleeps 30 s;
#   "fail-<tool>-<verb>" / "fail-<tool>-<verb>-<what>" (e.g. fail-kubectl-get-pods) -> that call fails (exit 1, text = file content).
# Every call is appended to calls.log ("<tool> <args>").
# =============================================================================
set -uo pipefail
D=${FAKE_CLUSTER_DIR:?FAKE_CLUSTER_DIR not set}
tool=$1; shift
echo "$tool $*" >> "$D/calls.log"
unsupported() { echo "fake-cluster: unsupported call: $tool $*" >&2; exit 99; }

ns=""; sel=""; all_ns=0; all=0; out=""; args=()
while [ $# -gt 0 ]; do
  case $1 in
    -n) ns=$2; shift 2 ;;
    -l) sel=$2; shift 2 ;;
    -o) out=$2; shift 2 ;;
    -A|--all-namespaces) all_ns=1; shift ;;
    -a) [ "$tool" = helm4 ] && { echo "Error: unknown shorthand flag: 'a' in -a" >&2; exit 1; }; all=1; shift ;;
    --request-timeout=*) shift ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
verb=${1:-}

[ -f "$D/hang" ] && exec sleep 30   # exec: one process, like the real kubectl (a child would keep the output pipe open)
if [ -f "$D/down" ]; then
  case $tool in
    kubectl) echo "Unable to connect to the server: dial tcp 192.168.144.170:6443: i/o timeout" >&2 ;;
    *) echo "Error: kubernetes cluster unreachable: Get \"https://192.168.144.170:6443/version\": dial tcp 192.168.144.170:6443: i/o timeout" >&2 ;;
  esac
  exit 1
fi
[ -f "$D/fail-$tool-$verb" ] && { cat "$D/fail-$tool-$verb" >&2; exit 1; }
[ -f "$D/fail-$tool-$verb-${2:-}" ] && { cat "$D/fail-$tool-$verb-${2:-}" >&2; exit 1; }

case $tool in
  kubectl)
    case "$verb ${2:-} ${3:-} ${4:-}" in
      "version   ")   [ "$out" = json ] || unsupported "$@"; cat "$D/version.json" ;;
      "auth can-i * *") [ "$all_ns" = 1 ] || unsupported "$@"; a=$(cat "$D/cani"); echo "$a"; [ "$a" = yes ] ;;
      "get nodes  ")  [ "$out" = json ] || unsupported "$@"; cat "$D/nodes.json" ;;
      "get daemonsets,deployments,statefulsets  ")
                      [ "$out" = json ] && [ "$all_ns" = 1 ] || unsupported "$@"; cat "$D/workloads.json" ;;
      "get pods  ")   [ "$out" = json ] && [ -n "$ns" ] && [ -n "$sel" ] || unsupported "$@"
                      jq --arg ns "$ns" --arg sel "$sel" '
                        ($sel | split(",") | map(split("=") | {key:.[0], value:(.[1:] | join("="))}) | from_entries) as $want
                        | {kind:"List", items:[.items[] | select(.metadata.namespace == $ns)
                            | select(. as $p | $want | to_entries | all(.value == ($p.metadata.labels[.key] // null)))]}' "$D/pods.json" ;;
      *) unsupported "$@" ;;
    esac ;;
  helm4|helm3)
    case $verb in
      list)    [ "$out" = json ] && [ "$all_ns" = 1 ] && [ $# = 1 ] || unsupported "$@"
               f=$D/helm-list.json; [ "$tool" = helm3 ] && [ -f "$D/helm3-list.json" ] && f=$D/helm3-list.json
               if [ "$tool" = helm3 ] && [ "$all" = 0 ]; then jq -c '[.[] | select(.status == "deployed" or .status == "failed")]' "$f"
               else jq -c . "$f"; fi ;;
      history) [ "$out" = json ] && [ -n "$ns" ] && [ $# = 2 ] || unsupported "$@"
               f=$D/history-$ns-$2.json
               [ -f "$f" ] || { echo "Error: release: not found" >&2; exit 1; }
               jq -c . "$f" ;;
      *) unsupported "$@" ;;
    esac ;;
  *) unsupported "$@" ;;
esac
