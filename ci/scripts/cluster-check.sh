#!/usr/bin/env bash
# =============================================================================
# cluster-check.sh – E1: READ-ONLY smoke check of the shared QA cluster, run before any cluster test.
#
# Why: an upgrade test is only meaningful if the cluster was healthy BEFORE it. If a release is already "failed" or a
# pod is already crash-looping, the test would blame the chart under test for an old problem. This check proves the
# starting point is good and records it (the "baseline": revisions, history, images + digests) so that later steps
# can show exactly what changed.
#
# Run it through cluster-run.sh (it holds the cluster lock, so no other run upgrades in the middle of our reading):
#   LOCK_HOLDER=me@laptop ci/scripts/cluster-run.sh check
#
# Checks (one JUnit test case each, class "cluster.check"):
#   api       the API server answers (records its version)    – if not, every other check is skipped (exit 3)
#   nodes     every node is Ready (records version + CPU architecture)
#   rights    this account may do everything (cluster-admin)  – the upgrade tests need it
#   per release <namespace>/<name> in CHECK_RELEASES:
#     deployed     Helm 4 shows the release with status "deployed" (records revision, chart, history)
#     helm3-view   Helm 3 sees the same revision, status and chart (both read the same release Secrets)
#     rolled-out   every workload of the release (found by Helm's meta.helm.sh/release-* annotations – the
#                  k8sosquery DaemonSet lives in ns "uptycs" while its release is in "default") is fully rolled out
#     pods         every pod of those workloads is Running with all containers ready; records image + digest
#                  (imageID) per container and whether it is an Uptycs-Protect image (the chart's own rule:
#                  the image name contains "Uptycs-Protect")
#
# Reads only: version, nodes, can-i, workloads, pods, helm list/history. It never reads values or Secrets'
# contents (helm list/history show revision/status/chart/description only).
#
# Environment:
#   CHECK_RELEASES   "default/k8sosquery default/kubequery"   releases that must be there
#   RESULTS_DIR      ci-results          JUNIT_FILE  $RESULTS_DIR/junit-cluster-check.xml
#   BASELINE_FILE    $RESULTS_DIR/cluster/baseline.json
#   CALL_TIMEOUT     60   seconds per kubectl/helm call (an unreachable API would otherwise hang ~2.5 min per call)
#   KUBECTL / HELM4 / HELM3   kubectl / helm4 / helm   (tests use fakes)
#
# Exit codes: 0 all checks passed · 1 a check failed · 2 usage · 3 cannot talk to the cluster API
# =============================================================================
set -uo pipefail

KUBECTL=${KUBECTL:-kubectl}
HELM4=${HELM4:-helm4}
HELM3=${HELM3:-helm}
RELEASES=${CHECK_RELEASES:-"default/k8sosquery default/kubequery"}
RESULTS_DIR=${RESULTS_DIR:-ci-results}
JUNIT_FILE=${JUNIT_FILE:-$RESULTS_DIR/junit-cluster-check.xml}
BASELINE_FILE=${BASELINE_FILE:-$RESULTS_DIR/cluster/baseline.json}
CALL_TIMEOUT=${CALL_TIMEOUT:-60}
CLASS=cluster.check
# shellcheck source=lib/junit.sh
. "$(dirname "$0")/lib/junit.sh"
# same reason as in cluster-lock.sh: without a writable discovery cache every kubectl call costs 3 requests
if [ -z "${KUBECACHEDIR:-}" ] && ! mkdir -p "${HOME:-/}/.kube/cache" 2>/dev/null; then
  KUBECACHEDIR="${TMPDIR:-/tmp}/kube-cache-$(id -u)"; export KUBECACHEDIR
fi

[ $# -eq 0 ] || { sed -n '/^# Run it/,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[[ "$CALL_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: CALL_TIMEOUT must be a whole number > 0" >&2; exit 2; }
for r in $RELEASES; do
  [[ "$r" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?/[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
    || { echo "ERROR: CHECK_RELEASES entry '$r' is not <namespace>/<release>" >&2; exit 2; }
done
[ -n "${RELEASES// /}" ] || { echo "ERROR: CHECK_RELEASES is empty" >&2; exit 2; }

FAILS=0
pass() { junit_pass "$CLASS" "$1"; echo "PASS  $1"; }
fail() {   # fail <test> <one line> <details: what we saw, why it matters, repro>
  FAILS=$((FAILS + 1)); junit_fail "$CLASS" "$1" "$2" "$2"$'\n'"$3"
  echo "FAIL  $1"; echo "  $2"; sed 's/^/  /' <<<"$3"
}
skip() { junit_skip "$CLASS" "$1" "$2"; echo "SKIP  $1 ($2)"; }
# call <cmd...>: OUT = output (stdout+stderr), RC = exit code; never longer than CALL_TIMEOUT
# (timeout exits 124 when time is up – GNU; busybox in the tool image exits 143 = killed by TERM)
call() { OUT=$(timeout "$CALL_TIMEOUT" "$@" 2>&1); RC=$?; case $RC in 124|143) OUT+=$'\n'"(no answer within $CALL_TIMEOUT s)" ;; esac; }
kc()   { call "$KUBECTL" --request-timeout="${CALL_TIMEOUT}s" "$@"; }
indent() { sed 's/^/    | /'; }

junit_open "$JUNIT_FILE" "cluster-check"
echo "== Cluster check (read-only) – releases: $RELEASES"

# ---------------------------------------------------------------- api ---
kc version -o json
SERVER=$(jq -r '.serverVersion.gitVersion // empty' <<<"$OUT" 2>/dev/null)
if [ "$RC" != 0 ] || [ -z "$SERVER" ]; then
  fail "api: the cluster API answers" "cannot talk to the cluster API (exit $RC) – nothing else can be checked" \
"$(indent <<<"$OUT")
Why it matters: every cluster test needs the API. This is a cluster / network / credential problem, not a chart problem.
Repro: kubectl version"
  for c in "nodes: every node is Ready" "rights: this account may do everything"; do skip "$c" "API not reachable"; done
  for r in $RELEASES; do for c in "release deployed (helm 4)" "helm 3 sees the same release" "workloads fully rolled out" "pods running and ready (images recorded)"; do
    skip "$r: $c" "API not reachable"; done; done
  junit_close; exit 3
fi
pass "api: the cluster API answers"; echo "      server $SERVER"
BASE=$(jq -n --arg s "$SERVER" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{checked_at:$t, server_version:$s, nodes:[], releases:[]}')

# -------------------------------------------------------------- nodes ---
kc get nodes -o json
if [ "$RC" != 0 ]; then
  fail "nodes: every node is Ready" "cannot list nodes (exit $RC)" "$(indent <<<"$OUT")
Repro: kubectl get nodes"
else
  NODES=$(jq -c '[.items[] | {name:.metadata.name, version:.status.nodeInfo.kubeletVersion, arch:.status.nodeInfo.architecture,
                   ready:([.status.conditions[]? | select(.type=="Ready") | .status][0] // "Unknown")}]' <<<"$OUT")
  BASE=$(jq --argjson n "$NODES" '.nodes = $n' <<<"$BASE")
  notready=$(jq -r '.[] | select(.ready != "True") | "\(.name) (Ready=\(.ready))"' <<<"$NODES")
  if [ "$(jq length <<<"$NODES")" = 0 ]; then
    fail "nodes: every node is Ready" "the cluster has no nodes" "Repro: kubectl get nodes"
  elif [ -n "$notready" ]; then
    fail "nodes: every node is Ready" "node(s) not Ready: $(paste -sd' ' <<<"$notready")" \
"Why it matters: pods cannot run there – an upgrade would look broken for a reason outside the chart.
Repro: kubectl get nodes; kubectl describe node <name>"
  else
    pass "nodes: every node is Ready"
  fi
  jq -r '.[] | "      node \(.name) \(.version) \(.arch) Ready=\(.ready)"' <<<"$NODES"
fi

# ------------------------------------------------------------- rights ---
kc auth can-i '*' '*' --all-namespaces
if [ "$RC" = 0 ] && [ "$(tail -1 <<<"$OUT")" = yes ]; then
  pass "rights: this account may do everything"
else
  fail "rights: this account may do everything" "kubectl auth can-i '*' '*' --all-namespaces answered: $(tail -1 <<<"$OUT") (exit $RC)" \
"Why it matters: the upgrade tests change cluster-wide objects (CRDs, ClusterRoles, webhooks) – they need cluster-admin.
Fix: ci/cluster/access.yaml (ClusterRoleBinding helm-automation-cluster-admin) – see ci/cluster/make-kubeconfig.sh
Repro: kubectl auth can-i '*' '*' --all-namespaces"
fi

# ------------------------------------------- what Helm and the cluster show (one call each) ---
kc get daemonsets,deployments,statefulsets -A -o json; WL_RC=$RC; WL=$OUT
call "$HELM4" list -A -o json;    H4_RC=$RC; H4=$OUT        # Helm 4 lists every status by default (it has no -a)
call "$HELM3" list -A -a -o json; H3_RC=$RC; H3=$OUT        # Helm 3 shows only deployed/failed without -a

for r in $RELEASES; do
  ns=${r%%/*}; name=${r#*/}
  REL=$(jq -n --arg ns "$ns" --arg n "$name" '{namespace:$ns, name:$n}')

  # --- deployed (helm 4) ---
  t="$r: release deployed (helm 4)"
  if [ "$H4_RC" != 0 ] || ! jq -e 'type == "array"' <<<"$H4" >/dev/null 2>&1; then
    fail "$t" "helm4 list failed (exit $H4_RC)" "$(indent <<<"$H4")
Repro: helm4 list -A"
  else
    e=$(jq -c --arg ns "$ns" --arg n "$name" '[.[] | select(.namespace==$ns and .name==$n)]' <<<"$H4")
    st=$(jq -r '.[0].status // ""' <<<"$e")
    if [ "$(jq length <<<"$e")" = 0 ]; then
      fail "$t" "release $name is not installed in namespace $ns" \
"Why it matters: the cluster tests upgrade the release that is already there (the customer case) – there is nothing to upgrade.
Repro: helm4 list -A"
    elif [ "$st" != deployed ]; then
      fail "$t" "release $r has status '$st' (revision $(jq -r '.[0].revision' <<<"$e")), expected 'deployed'" \
"Why it matters: a failed or pending release is an old problem – a test now would blame the chart under test for it.
A human must look at it first (helm4 history $name -n $ns) and repair it.
Repro: helm4 list -A; helm4 history $name -n $ns"
    else
      pass "$t"
    fi
    REL=$(jq --argjson e "$e" '. + {helm4: ($e[0] // null | if . then {revision:(.revision|tonumber), status, chart, app_version, updated} else null end)}' <<<"$REL")
    call "$HELM4" history "$name" -n "$ns" -o json
    if [ "$RC" = 0 ] && jq -e 'type == "array"' <<<"$OUT" >/dev/null 2>&1; then
      REL=$(jq --argjson h "$OUT" '.history = [$h[] | {revision, status, chart, updated, description}]' <<<"$REL")
      jq -r '.history[] | "      rev \(.revision) \(.status) \(.chart) \(.updated[0:19]) – \(.description | split("\n") | join(" "))"' <<<"$REL"
    else
      REL=$(jq '.history = null' <<<"$REL")
    fi
  fi

  # --- helm 3 view ---
  t="$r: helm 3 sees the same release"
  if [ "$H3_RC" != 0 ] || ! jq -e 'type == "array"' <<<"$H3" >/dev/null 2>&1; then
    fail "$t" "helm (3) list failed (exit $H3_RC)" "$(indent <<<"$H3")
Repro: helm list -A -a"
  else
    v4=$(jq -c --arg ns "$ns" --arg n "$name" '[.[] | select(.namespace==$ns and .name==$n) | {revision, status, chart}]' <<<"$H4" 2>/dev/null)
    v3=$(jq -c --arg ns "$ns" --arg n "$name" '[.[] | select(.namespace==$ns and .name==$n) | {revision, status, chart}]' <<<"$H3")
    REL=$(jq --argjson v "$v3" '.helm3 = ($v[0] // null | if . then .revision |= tonumber else . end)' <<<"$REL")
    if [ "$v3" = "$v4" ]; then
      pass "$t"
    else
      fail "$t" "Helm 3 and Helm 4 see release $r differently" \
"helm 4: ${v4:-<list failed>}
helm 3: $v3
Why it matters: customers use both Helm versions on the same release; they must agree on revision and status.
Repro: helm4 list -A; helm list -A -a"
    fi
  fi

  # --- workloads rolled out ---
  t="$r: workloads fully rolled out"
  WORK="[]"
  if [ "$WL_RC" != 0 ]; then
    fail "$t" "cannot list workloads (exit $WL_RC)" "$(indent <<<"$WL")
Repro: kubectl get daemonsets,deployments,statefulsets -A"
  else
    WORK=$(jq -c --arg ns "$ns" --arg n "$name" '[.items[]
      | select(.metadata.annotations["meta.helm.sh/release-name"] == $n and .metadata.annotations["meta.helm.sh/release-namespace"] == $ns)
      | {kind, namespace:.metadata.namespace, name:.metadata.name, gen:.metadata.generation, seen:(.status.observedGeneration // 0),
         selector:.spec.selector,
         want:(if .kind=="DaemonSet" then (.status.desiredNumberScheduled // 0) else (.spec.replicas // 1) end),
         ready:(if .kind=="DaemonSet" then (.status.numberReady // 0) else (.status.readyReplicas // 0) end),
         updated:(if .kind=="DaemonSet" then (.status.updatedNumberScheduled // 0) else (.status.updatedReplicas // 0) end),
         available:(if .kind=="DaemonSet" then (.status.numberAvailable // 0) elif .kind=="Deployment" then (.status.availableReplicas // 0) else (.status.readyReplicas // 0) end)}]' <<<"$WL")
    REL=$(jq --argjson w "$WORK" '.workloads = [$w[] | {kind, namespace, name, ready:"\(.ready)/\(.want)"}]' <<<"$REL")
    bad=$(jq -r '.[] | select(.want == 0 or .gen != .seen or .ready != .want or .updated != .want or .available != .want)
      | "\(.kind) \(.namespace)/\(.name): wanted \(.want), ready \(.ready), updated \(.updated), available \(.available), generation \(.gen) seen \(.seen)"
        + (if .want == 0 then " – runs NOWHERE (0 wanted)" else "" end)' <<<"$WORK")
    if [ "$(jq length <<<"$WORK")" = 0 ]; then
      fail "$t" "no DaemonSet/Deployment/StatefulSet belongs to release $r" \
"Helm marks every object it installs with the annotations meta.helm.sh/release-name=$name and meta.helm.sh/release-namespace=$ns.
None was found, so the release has no running workload (deleted by hand?).
Repro: kubectl get daemonsets,deployments,statefulsets -A -o custom-columns=KIND:.kind,NS:.metadata.namespace,NAME:.metadata.name,RELEASE:.metadata.annotations.meta\\.helm\\.sh/release-name"
    elif [ -n "$bad" ]; then
      fail "$t" "workload(s) of $r not fully rolled out" "$(indent <<<"$bad")
Why it matters: a rollout already in progress or stuck before the test starts would be blamed on the chart under test.
Repro: kubectl get daemonsets,deployments,statefulsets -A | grep -e NAME $(jq -r '[.[].name] | map("-e " + .) | join(" ")' <<<"$WORK")"
    else
      pass "$t"
    fi
    jq -r '.[] | "      \(.kind) \(.namespace)/\(.name) ready \(.ready)/\(.want)"' <<<"$WORK"
  fi

  # --- pods ---
  t="$r: pods running and ready (images recorded)"
  if [ "$WL_RC" != 0 ] || [ "$(jq length <<<"$WORK")" = 0 ]; then
    skip "$t" "no workload of the release to look at (see 'workloads fully rolled out')"
  else
    PODS="[]"; problems=""
    while IFS= read -r w; do
      wns=$(jq -r .namespace <<<"$w"); wname=$(jq -r '"\(.kind)/\(.name)"' <<<"$w")
      if jq -e '(.selector.matchExpressions // []) | length > 0' <<<"$w" >/dev/null || ! jq -e '(.selector.matchLabels // {}) | length > 0' <<<"$w" >/dev/null; then
        problems+="$wns/$wname: its selector is not a plain label list (matchExpressions) – this check cannot find its pods"$'\n'; continue
      fi
      sel=$(jq -r '.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")' <<<"$w")
      kc get pods -n "$wns" -l "$sel" -o json
      if [ "$RC" != 0 ]; then problems+="$wns/$wname: cannot list its pods (exit $RC): $(head -1 <<<"$OUT")"$'\n'; continue; fi
      p=$(jq -c --arg w "$wname" '[.items[] | {workload:$w, namespace:.metadata.namespace, name:.metadata.name, node:(.spec.nodeName // ""),
            phase:(.status.phase // "Unknown"), terminating:(.metadata.deletionTimestamp != null),
            containers:[(.status.containerStatuses // [])[] | {name, image, imageID:(.imageID // ""), ready, restarts:.restartCount,
                         protect:(.image | contains("Uptycs-Protect")),
                         waiting:(.state.waiting.reason // "")}],
            declared:((.spec.containers // []) | length)}]' <<<"$OUT")
      [ "$(jq length <<<"$p")" = 0 ] && problems+="$wns/$wname: no pod found with labels $sel"$'\n'
      problems+=$(jq -r '.[] |
          if .terminating then "\(.namespace)/\(.name): is being deleted (a rollout is in progress)"
          elif .phase != "Running" then "\(.namespace)/\(.name): phase \(.phase)"
          elif (.containers | length) < .declared then "\(.namespace)/\(.name): only \(.containers | length) of \(.declared) containers have started"
          else (.containers[] | select((.ready | not) or .imageID == "")
                | "\(.namespace)/\(.name): container \(.name) " + (if .imageID == "" then "has no image digest (image not pulled)" else "not ready" end)
                  + (if .waiting != "" then " – \(.waiting)" else "" end))
          end' <<<"$p")$'\n'
      PODS=$(jq -c --argjson p "$p" '. + $p' <<<"$PODS")
    done < <(jq -c '.[]' <<<"$WORK")
    problems=$(sed '/^$/d' <<<"$problems")
    REL=$(jq --argjson p "$PODS" '.pods = [$p[] | del(.declared)]
             | .protect = ([$p[].containers[].protect] | if length == 0 then null else any end)' <<<"$REL")
    if [ -n "$problems" ]; then
      fail "$t" "pod(s) of $r not healthy" "$(indent <<<"$problems")
Why it matters: an already unhealthy pod would make the upgrade test fail (or pass) for the wrong reason.
ImagePullBackOff / no digest = an IMAGE problem (tag missing, registry unreachable), not a chart problem.
Repro: kubectl get pods -A -o wide | grep -e NAME $(jq -r '[.[].namespace] | unique | map("-e " + .) | join(" ")' <<<"$WORK")"
    else
      pass "$t"
    fi
    jq -r '.[] | "      pod \(.namespace)/\(.name) \(.phase)" + (.containers[] | "\n        \(.name) \(.image) \(.imageID | sub(".*@"; "@")) ready=\(.ready) restarts=\(.restarts)")' <<<"$PODS"
    echo "      Uptycs-Protect image: $(jq -r 'if .protect == null then "unknown" else .protect end' <<<"$REL")"  # not "//": it treats false as missing
  fi

  BASE=$(jq --argjson r "$REL" '.releases += [$r]' <<<"$BASE")
done

mkdir -p "$(dirname "$BASELINE_FILE")"
jq . <<<"$BASE" > "$BASELINE_FILE"
junit_close
echo "== Baseline written to $BASELINE_FILE"
if [ "$FAILS" = 0 ]; then echo "== Cluster check: all passed – the cluster is ready for tests"; exit 0; fi
echo "== Cluster check: $FAILS check(s) FAILED – do not run cluster tests until fixed (details above)"; exit 1
