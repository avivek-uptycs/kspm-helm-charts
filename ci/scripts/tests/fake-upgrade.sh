#!/usr/bin/env bash
# =============================================================================
# fake-upgrade.sh – stand-in for the CHANGING calls of cluster-upgrade.sh (E3), on top of fake-cluster.sh (which
# answers every read the same way it does for cluster-check.sh). Same cluster folder: $FAKE_CLUSTER_DIR.
#   fake-upgrade.sh kubectl|helm4|helm3 <args...>
# Behaves like the real tools where the script relies on it (checked on a kind cluster with Helm 4.3.2, 2026-12-14):
#   helm4 upgrade --dry-run=server        prints "Release ...", NAME/STATUS/..., "HOOKS:", "MANIFEST:", the objects, "NOTES:" –
#                                         the objects come from render-<release>.yaml (hooks: hooks-<release>.yaml); saves nothing
#   helm4 upgrade (real)                  adds a revision (deployed, chart = name-version of <chart>/Chart.yaml), the
#                                         previous deployed one becomes superseded; failure adds a "failed" revision
#   helm4 rollback <rel> <rev>            adds a revision "Rollback to <rev>" with that revision's chart; puts the
#                                         pods back as they were at the start (pods.orig.json)
#   kubectl apply --server-side --dry-run=server -f F   saves nothing; a conflict prints the real error text
#   kubectl diff --server-side -f F       exit 0 same, 1 different (prints a diff), >1 error
# Refuses (exit 97/98/99) what the script must never do: an upgrade without --reset-then-reuse-values or --wait, a
# dry-run without --hide-secret, a rollback without --force-conflicts, an apply that is NOT a server dry-run.
#
# Switch files in $FAKE_CLUSTER_DIR (name = release, rule = ComplianceRule name, file = crds/ file name):
#   fail-render-<name> (error text)  fail-upgrade-<name> (error text)  needs-force-<name> (upgrade conflicts without
#   --force-conflicts)  upgrade-unhealthy-<name>  upgrade-image-<name>  upgrade-sidecar-<name>  upgrade-hang
#   upgrade-noop-<name> (says OK, records no revision)  heal-after (N: pods are healthy again only after N more pod listings)  fail-rollback-<name> (error text)
#   rollback-unhealthy-<name>  rollback-digest-<name>  rollback-chart-<name> (chart to report)
#   conflict-<rule>  apply-error-<rule> (error text)  crd-diff-<file>  crd-error
# Every call is logged to calls.log by fake-cluster.sh, or here for the calls handled here.
# =============================================================================
set -uo pipefail
D=${FAKE_CLUSTER_DIR:?FAKE_CLUSTER_DIR not set}
FAKE_CLUSTER=${FAKE_CLUSTER:-$(dirname "$0")/fake-cluster.sh}
tool=$1; shift
all="$*"
has() { [[ " $all " == *" $1 "* ]]; }
log() { echo "$tool $all" >> "$D/calls.log"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# pods of a release: in the namespaces of its workloads (found by Helm's annotations, like cluster-check.sh)
release_ns() { jq -r --arg n "$1" '[.items[] | select(.metadata.annotations["meta.helm.sh/release-name"] == $n) | .metadata.namespace] | unique | .[]' "$D/workloads.json"; }
edit_pods() {   # edit_pods <release> <jq filter for one pod>
  local nss; nss=$(release_ns "$1" | jq -R . | jq -sc .)
  jq --argjson nss "$nss" ".items |= map(if (.metadata.namespace as \$ns | \$nss | index(\$ns)) then ($2) else . end)" "$D/pods.json" > "$D/pods.new" && mv "$D/pods.new" "$D/pods.json"
}
add_rev() {     # add_rev <ns> <name> <status> <chart> <description>
  local h=$D/history-$1-$2.json rev
  rev=$(( $(jq '[.[].revision] | max' "$h") + 1 ))
  if [ "$3" = deployed ]; then jq '(.[] | select(.status == "deployed") | .status) = "superseded"' "$h" > "$h.new" && mv "$h.new" "$h"; fi
  jq --argjson r "$rev" --arg s "$3" --arg c "$4" --arg d "$5" --arg t "$(now)" \
     '. + [{revision:$r, updated:$t, status:$s, chart:$c, app_version:"", description:$d}]' "$h" > "$h.new" && mv "$h.new" "$h"
  # helm list shows the latest revision
  jq --arg ns "$1" --arg n "$2" --arg r "$rev" --arg s "$3" --arg c "$4" \
     'map(if .namespace == $ns and .name == $n then .revision = $r | .status = $s | .chart = $c else . end)' "$D/helm-list.json" > "$D/l.new" && mv "$D/l.new" "$D/helm-list.json"
}

# the verb: first argument that is not --request-timeout=... (cluster-check.sh puts that first)
pos=(); for a in "$@"; do case $a in --request-timeout=*) ;; *) pos+=("$a") ;; esac; done
case "$tool ${pos[0]:-}" in
  "helm4 upgrade")
    log; shift; name=""; chart=""; ns=""
    while [ $# -gt 0 ]; do case $1 in -n) ns=$2; shift 2 ;; --timeout) shift 2 ;; -*) shift ;; *) if [ -z "$name" ]; then name=$1; else chart=$1; fi; shift ;; esac; done
    has --reset-then-reuse-values || { echo "fake: upgrade without --reset-then-reuse-values (the release's values would be lost)" >&2; exit 97; }
    if has --dry-run=server; then
      has --hide-secret || { echo "fake: dry-run without --hide-secret would print Secrets" >&2; exit 98; }
      [ -f "$D/fail-render-$name" ] && { cat "$D/fail-render-$name" >&2; exit 1; }
      printf 'Release "%s" has been upgraded. Happy Helming!\nNAME: %s\nLAST DEPLOYED: Mon Dec 14 12:41:33 2026\nNAMESPACE: %s\nSTATUS: pending-upgrade\nREVISION: 9\nDESCRIPTION: Dry run complete\nTEST SUITE: None\nHOOKS:\n' "$name" "$name" "$ns"
      cat "$D/hooks-$name.yaml" 2>/dev/null; printf 'MANIFEST:\n'
      cat "$D/render-$name.yaml" 2>/dev/null
      printf '\nNOTES:\nkind: ComplianceRule\nThank you for installing %s. SECRET-IN-NOTES-must-not-be-shown\n' "$name"
      exit 0
    fi
    has --wait || { echo "fake: upgrade without --wait" >&2; exit 97; }
    [ -f "$D/upgrade-hang" ] && exec sleep 60
    target=$(yq -r '.name + "-" + .version' "$chart/Chart.yaml")
    if [ -f "$D/fail-upgrade-$name" ]; then add_rev "$ns" "$name" failed "$target" "Upgrade \"$name\" failed"; cat "$D/fail-upgrade-$name" >&2; exit 1; fi
    if [ -f "$D/needs-force-$name" ] && ! has --force-conflicts; then
      add_rev "$ns" "$name" failed "$target" "Upgrade \"$name\" failed: conflict"
      printf 'Error: UPGRADE FAILED: conflict occurred while applying object /x compliance.uptycs.io/v1beta1, Kind=ComplianceRule: Apply failed with 2 conflicts: conflicts with "kubectl-client-side-apply":\n- .reason\n- .spec.rego\n' >&2; exit 1
    fi
    [ -f "$D/upgrade-noop-$name" ] && { echo "Release \"$name\" has been upgraded."; exit 0; }   # says OK, records nothing
    add_rev "$ns" "$name" deployed "$target" "Upgrade complete"
    [ -f "$D/upgrade-unhealthy-$name" ] && edit_pods "$name" '.status.containerStatuses |= map(.ready = false | .state = {waiting:{reason:"CrashLoopBackOff"}})'
    [ -f "$D/upgrade-image-$name" ] && edit_pods "$name" '.status.containerStatuses[0].image = "docker.io/other/image:9.9" | .status.containerStatuses[0].imageID = "docker.io/other/image@sha256:9999"'
    [ -f "$D/upgrade-sidecar-$name" ] && edit_pods "$name" '.spec.containers += [{name:"sidecar"}] | .status.containerStatuses += [{name:"sidecar", image:"docker.io/uptycs/sidecar:1", imageID:"docker.io/uptycs/sidecar@sha256:5555", ready:true, restartCount:0, state:{running:{}}}]'
    echo "Release \"$name\" has been upgraded. SECRET-IN-STDOUT-must-not-be-shown"
    exit 0 ;;
  "helm4 rollback")
    log; shift; name=$1; rev=$2; ns=""; shift 2
    while [ $# -gt 0 ]; do case $1 in -n) ns=$2; shift 2 ;; *) shift ;; esac; done
    has --force-conflicts || { echo "fake: rollback without --force-conflicts (would hit bug #12)" >&2; exit 97; }
    has --wait || { echo "fake: rollback without --wait" >&2; exit 97; }
    [ -f "$D/fail-rollback-$name" ] && { cat "$D/fail-rollback-$name" >&2; exit 1; }
    chart=$(jq -r --argjson r "$rev" '.[] | select(.revision == $r) | .chart' "$D/history-$ns-$name.json")
    [ -f "$D/rollback-chart-$name" ] && chart=$(cat "$D/rollback-chart-$name")
    add_rev "$ns" "$name" deployed "$chart" "Rollback to $rev"
    # pods as they were at the start, for this release's namespaces
    nss=$(release_ns "$name" | jq -R . | jq -sc .)
    jq --argjson nss "$nss" --slurpfile o "$D/pods.orig.json" \
       '.items = ([.items[] | select(.metadata.namespace as $ns | $nss | index($ns) | not)] + [$o[0].items[] | select(.metadata.namespace as $ns | $nss | index($ns))])' \
       "$D/pods.json" > "$D/pods.new" && mv "$D/pods.new" "$D/pods.json"
    [ -f "$D/rollback-unhealthy-$name" ] && edit_pods "$name" '.status.containerStatuses |= map(.ready = false)'
    [ -f "$D/rollback-digest-$name" ] && edit_pods "$name" '.status.containerStatuses[0].imageID = (.status.containerStatuses[0].imageID | sub("@sha256:.*"; "@sha256:1111"))'
    echo "Rollback was a success! SECRET-IN-STDOUT-must-not-be-shown"
    exit 0 ;;
  "kubectl apply")
    log
    has --server-side && has --field-manager=helm && has --dry-run=server || { echo "fake: kubectl apply that is not a server-side dry-run as helm – it would CHANGE the cluster" >&2; exit 99; }
    f=""; prev=""; for a in "$@"; do [ "$prev" = -f ] && f=$a; prev=$a; done
    rule=$(yq -r '.metadata.name' "$f")
    if [ -f "$D/conflict-$rule" ]; then
      printf 'error: Apply failed with 2 conflicts: conflicts with "kubectl-client-side-apply":\n- .reason\n- .spec.rego\nPlease review the fields above--they currently have other managers.\n' >&2; exit 1
    fi
    [ -f "$D/apply-error-$rule" ] && { cat "$D/apply-error-$rule" >&2; exit 1; }
    echo "compliancerule.compliance.uptycs.io/$rule serverside-applied (server dry run)"; exit 0 ;;
  "kubectl diff")
    log
    has --server-side || { echo "fake: diff without --server-side" >&2; exit 99; }
    f=""; prev=""; for a in "$@"; do [ "$prev" = -f ] && f=$a; prev=$a; done
    [ -f "$D/crd-error" ] && { echo "error: unable to recognize \"$f\": no matches for kind" >&2; exit 2; }
    if [ -f "$D/crd-diff-$(basename "$f")" ]; then
      printf -- '--- /tmp/LIVE-1/crd\n+++ /tmp/MERGED-1/crd\n@@ -21,7 +21,7 @@\n-          standards like NSA\n+          standards like NSA (changed)\n'; exit 1
    fi
    exit 0 ;;
  "kubectl get")
    # pods healthy again only after N more listings (a slow rollout)
    if [ "${pos[1]:-}" = pods ] && [ -f "$D/heal-after" ]; then
      n=$(cat "$D/heal-after")
      if [ "$n" -le 0 ]; then
        rm -f "$D/heal-after"
        jq '.items |= map(.status.containerStatuses |= map(.ready = true | del(.state.waiting)))' "$D/pods.json" > "$D/pods.new" && mv "$D/pods.new" "$D/pods.json"
      else echo $((n - 1)) > "$D/heal-after"; fi
    fi ;;
esac
exec "$FAKE_CLUSTER" "$tool" "$@"
