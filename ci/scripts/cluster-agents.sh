#!/usr/bin/env bash
# =============================================================================
# cluster-agents.sh – QA enrollment checks: READ-ONLY checks that the agents on the shared QA cluster really work: the chart's settings
# reached them, they are ENROLLED with Uptycs and sending data, and the features they have switched on are active.
#
# Why: a pod can be Running 1/1 while the agent sends nothing (wrong address, certificate, enroll secret) or while a
# switched-on feature cannot work. Only the QA cluster is really enrolled (stack alphacentauri); kind clusters use a
# fake Uptycs address, so this is the only place enrollment can be proven. Investigation of the real cluster:
# ci/DECISIONS.md ("QA enrollment checks").
#
# Run inside the cluster lock, at 3 points of the QA upgrade test (cluster-upgrade.sh calls it):
#   before          before anything is changed – records what is true now (incl. old problems: KNOWN, not new)
#   after-upgrade   after the upgrade to the chart under test – a problem not seen before = FAIL (the new chart)
#   after-rollback  after the rollback – must be back to what "before" saw
# By hand (read-only, no lock needed):   KUBECONFIG=<QA kubeconfig> ci/scripts/cluster-agents.sh before
#
# Three result groups (JUnit class cluster.agents.<phase>.<group>), one test case per check:
#   config    osquery: the chart's own settings in the node's flags file (Uptycs rewrites the rest of that file after
#               enrollment – only keys the chart owns are compared: AGENT_OSQ_KEYS)
#             osquery: CA + enroll secret on every node = what the chart mounted (cmp INSIDE the pod: content never leaves it)
#             osquery: the start script copied everything (no cp / mkdir errors in the pod log)
#             osquery: tags on every node = the chart's tags (also: tags the chart no longer sends are gone)
#             kubequery: flags file = the chart's ConfigMap;  the CA file its --tls_server_certs names exists
#   enrolled  osquery on every node / kubequery: data accepted by Uptycs (HTTP 200) since the window start, no
#             rejected request (4xx/5xx) and no failed enrollment since then; a container started inside the window
#             must also show a NEW successful enrollment (/agent/enroll 200) – restart-aware: Helm restarts pods only
#             when the pod template changed. Retried for AGENT_WAIT seconds.
#   feature   osquery: settings received from Uptycs recently (/agent/config 200 within 2 x config_refresh)
#             osquery: event batches processed – only where Uptycs left events on (disable_events not true; else "off")
#             kubequery: image admission webhook served (webhook config + ready endpoint) – only if switched on
#             kubequery Gatekeeper: (1) controller switched on  (2) Gatekeeper installed  (3) controller works with it
#             (4) no repeated watch errors. Switched on but Gatekeeper missing = BLOCKED (never PASS, never a warning).
#
# Result per check: PASS · FAIL · BLOCKED (cannot work: a dependency is missing) · OFF (feature switched off) ·
# UNPROVEN (could not be shown within the wait – not a failure) · KNOWN (a problem that was already there: listed in
# KNOWN_ISSUES, or seen identically in the "before" phase) · FIXED? (failed before, passes now – a person confirms).
# JUnit: PASS/FIXED? = pass, FAIL/unknown BLOCKED = failure, the rest = skipped with the reason.
#
# Safety: reads only (kubectl get / logs / exec of cat, head, tail, wc, ls, cmp). Never reads a Secret object, never
# prints a file whose name contains "secret" (only its size, or cmp's same/different). Everything shown or saved goes
# through mask(): secret-like key=value, tokens and long base64 strings are replaced by ****MASKED****.
#
# Environment:
#   AGENT_RELEASES   "default/k8sosquery default/kubequery"   <release namespace>/<release> (chart = release name)
#   AGENT_SINCE      start of the window, UTC "YYYY-MM-DDTHH:MM:SSZ" (cluster-upgrade.sh: the time of the upgrade /
#                    rollback); default now - AGENT_WINDOW
#   AGENT_WINDOW     900    seconds to look back when AGENT_SINCE is not set
#   AGENT_WAIT       300    seconds to retry "enrolled" / "feature" checks that are not yet shown   AGENT_POLL 15
#   AGENT_BASELINE   results JSON of the "before" phase (after-* phases: decides KNOWN / FAIL / FIXED?)
#   KNOWN_ISSUES     ci/cluster/known-qa-issues.yaml   problems of the QA cluster that are not the chart's fault
#   AGENT_OSQ_KEYS   "tls_hostname enroll_secret_path"  chart-owned osquery flags compared with the node
#   AGENT_LOG_LINES  20000  lines read from the end of osquery's log on the node (~5 h on QA)
#   AGENT_KQ_FLAGS   /opt/uptycs/etc/kubequery.flags    the flags file kubequery reads
#   RESULTS_DIR (ci-results) · JUNIT_FILE ($RESULTS_DIR/junit-cluster-agents-<phase>.xml) ·
#   AGENT_RESULTS ($RESULTS_DIR/cluster/agents-<phase>.json) · CALL_TIMEOUT (60) · KUBECTL (kubectl; tests: a fake)
#
# Exit codes: 0 nothing FAILED (KNOWN / OFF / UNPROVEN allowed) · 1 a check FAILED · 2 usage · 3 cluster API unreachable
# =============================================================================
set -uo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
KUBECTL=${KUBECTL:-kubectl}
RELEASES=${AGENT_RELEASES:-"default/k8sosquery default/kubequery"}
WINDOW=${AGENT_WINDOW:-900}
WAIT=${AGENT_WAIT:-300}
POLL=${AGENT_POLL:-15}
KNOWN_FILE=${KNOWN_ISSUES:-$DIR/../cluster/known-qa-issues.yaml}
OSQ_KEYS=${AGENT_OSQ_KEYS:-"tls_hostname enroll_secret_path"}
LOG_LINES=${AGENT_LOG_LINES:-20000}
KQ_FLAGS=${AGENT_KQ_FLAGS:-/opt/uptycs/etc/kubequery.flags}
CALL_TIMEOUT=${CALL_TIMEOUT:-60}
RESULTS_DIR=${RESULTS_DIR:-ci-results}
# shellcheck source=lib/junit.sh
. "$DIR/lib/junit.sh"
if [ -z "${KUBECACHEDIR:-}" ] && ! mkdir -p "${HOME:-/}/.kube/cache" 2>/dev/null; then
  KUBECACHEDIR="${TMPDIR:-/tmp}/kube-cache-$(id -u)"; export KUBECACHEDIR
fi

usage() { sed -n '/^# Run inside/,/^# Three result/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
[ $# = 1 ] || usage
PHASE=$1
case $PHASE in before|after-upgrade|after-rollback) ;; *) echo "ERROR: unknown phase '$PHASE'" >&2; usage ;; esac
for v in WINDOW WAIT CALL_TIMEOUT LOG_LINES; do [[ "${!v}" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: $v must be a whole number > 0" >&2; exit 2; }; done
[[ "$POLL" =~ ^[0-9]+$ ]] || { echo "ERROR: AGENT_POLL must be a whole number" >&2; exit 2; }
for r in $RELEASES; do
  [[ "$r" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?/(k8sosquery|kubequery)$ ]] \
    || { echo "ERROR: AGENT_RELEASES entry '$r' is not <namespace>/k8sosquery or <namespace>/kubequery" >&2; exit 2; }
done
NOW=${AGENT_NOW:-$(date -u +%s)}   # AGENT_NOW: tests only (the New Year case of osquery's year-less log dates)
if [ -n "${AGENT_SINCE:-}" ]; then
  [[ "$AGENT_SINCE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    || { echo "ERROR: AGENT_SINCE must look like 2026-12-22T08:00:00Z (UTC)" >&2; exit 2; }
  SINCE=$(jq -rn --arg t "$AGENT_SINCE" '$t | fromdateiso8601') || { echo "ERROR: AGENT_SINCE '$AGENT_SINCE' is not a date" >&2; exit 2; }
else
  SINCE=$((NOW - WINDOW))
fi
if [ -n "${AGENT_BASELINE:-}" ] && ! jq -e '.checks | type == "array"' "$AGENT_BASELINE" >/dev/null 2>&1; then
  echo "ERROR: AGENT_BASELINE '$AGENT_BASELINE' is not a results file of cluster-agents.sh" >&2; exit 2
fi
KNOWN_JSON='[]'
if [ -f "$KNOWN_FILE" ]; then
  KNOWN_JSON=$(yq -o json '.issues // []' "$KNOWN_FILE" 2>/dev/null) && jq -e 'type == "array" and all(.[]; (.id|type)=="string" and (.check|type)=="string" and (.match|type)=="string")' <<<"$KNOWN_JSON" >/dev/null \
    || { echo "ERROR: KNOWN_ISSUES $KNOWN_FILE: needs 'issues:' – a list of {id, check, match, note}" >&2; exit 2; }
fi
JUNIT_FILE=${JUNIT_FILE:-$RESULTS_DIR/junit-cluster-agents-$PHASE.xml}
OUT_JSON=${AGENT_RESULTS:-$RESULTS_DIR/cluster/agents-$PHASE.json}

# ---------------------------------------------------------------- helpers ---
iso() { jq -rn --argjson s "$1" '$s | todate'; }
# mask: never show a secret. key=value / key: value / "key":"value" with a secret-like key, Bearer tokens, long base64
# (40+ characters; a run that starts with / is a file path and stays readable).
mask() {
  sed -E -e 's/((secret|token|passw|password|credential|apikey|api_key|node_key|nodekey|private)[A-Za-z0-9_.-]*"?[[:space:]]*[=:][[:space:]]*"?)[^[:space:],"]+/\1****MASKED****/Ig' \
         -e 's/(Bearer[[:space:]]+)[^[:space:]]+/\1****MASKED****/Ig' \
         -e 's#(^|[^/A-Za-z0-9+])[A-Za-z0-9+][A-Za-z0-9+/]{39,}={0,2}#\1****MASKED****#g'   # not a /path: no leading /
}
call() { OUT=$(timeout "$CALL_TIMEOUT" "$@" 2>&1); RC=$?; case $RC in 124|143) OUT+=$'\n'"(no answer within $CALL_TIMEOUT s)" ;; esac; }
kc()   { call "$KUBECTL" --request-timeout="${CALL_TIMEOUT}s" "$@"; }
# node_read <ns> <pod> <container> <cmd> <file...>: a READ command inside the pod. Refuses to print a secret file:
# only wc -c / cmp -s / ls / head -c 0 style use is allowed for names containing "secret".
node_read() {
  local ns=$1 pod=$2 c=$3 cmd=$4; shift 4
  case $cmd in
    cat|head|tail) local f; for f in "$@"; do case ${f,,} in *secret*) OUT="refused: $cmd of a secret file ($f)"; RC=98; return ;; esac; done ;;
    wc|cmp|ls) ;;
    *) OUT="refused: $cmd is not a reading command"; RC=98; return ;;
  esac
  kc exec -n "$ns" "$pod" -c "$c" -- "$cmd" "$@"
}
indent() { sed 's/^/    | /'; }

# record <group> <check name> <status> <one line> [<details>] [<sig>]
#   status: PASS FAIL BLOCKED OFF UNPROVEN.  sig = the problem in stable words (compared with KNOWN_ISSUES and "before")
CHECKS='[]'
record() {
  local g=$1 name=$2 st=$3 msg=$4 det=${5:-} sig=${6:-$4}
  msg=$(mask <<<"$msg"); det=$(mask <<<"$det"); sig=$(mask <<<"$sig")
  CHECKS=$(jq -c --arg g "$g" --arg n "$name" --arg s "$st" --arg m "$msg" --arg d "$det" --arg sig "$sig" \
    '. + [{group:$g, name:$n, raw:$s, message:$m, details:$d, sig:$sig}]' <<<"$CHECKS")
}

# ---------------------------------------------------------------- api ---
junit_open "$JUNIT_FILE" "cluster-agents-$PHASE"
echo "== Agent checks ($PHASE, read-only) – releases: $RELEASES – window from $(iso "$SINCE")"
kc version -o json
if [ "$RC" != 0 ] || ! jq -e '.serverVersion.gitVersion' <<<"$OUT" >/dev/null 2>&1; then
  junit_fail "cluster.agents.$PHASE.config" "cluster API answers" "cannot talk to the cluster API (exit $RC) – nothing was checked" \
    "$(mask <<<"$OUT" | indent)
Repro: kubectl version"
  junit_close; echo "FAIL  cluster API answers – nothing checked"; exit 3
fi
kc get daemonsets,deployments -A -o json; WL_RC=$RC; WL=$OUT

# workload <ns/release>: WJSON = the release's DaemonSet/Deployment (first), or "" with WHY
workload() {
  WJSON=""; WHY=""
  [ "$WL_RC" = 0 ] || { WHY="cannot list workloads (exit $WL_RC): $(head -1 <<<"$WL")"; return; }
  WJSON=$(jq -c --arg ns "${1%%/*}" --arg n "${1#*/}" '[.items[] | select(.metadata.annotations["meta.helm.sh/release-name"] == $n
           and .metadata.annotations["meta.helm.sh/release-namespace"] == $ns)][0] // empty' <<<"$WL")
  [ -n "$WJSON" ] || WHY="no DaemonSet / Deployment of release $1 (Helm annotations meta.helm.sh/release-*)"
}
# pods_of: PODS = [{name, node, started, ready}] of workload WJSON (running containers only)
pods_of() {
  local ns sel; ns=$(jq -r .metadata.namespace <<<"$WJSON")
  sel=$(jq -r '.spec.selector.matchLabels // {} | to_entries | map("\(.key)=\(.value)") | join(",")' <<<"$WJSON")
  PODS='[]'; PWHY=""
  [ -n "$sel" ] || { PWHY="the workload's selector has no matchLabels"; return; }
  kc get pods -n "$ns" -l "$sel" -o json
  [ "$RC" = 0 ] || { PWHY="cannot list pods (exit $RC): $(head -1 <<<"$OUT")"; return; }
  PODS=$(jq -c '[.items[] | select(.metadata.deletionTimestamp == null) | {name:.metadata.name, node:(.spec.nodeName // ""),
            started:(.status.containerStatuses[0].state.running.startedAt // ""), ready:(.status.containerStatuses[0].ready // false)}]' <<<"$OUT")
  [ "$(jq length <<<"$PODS")" -gt 0 ] || PWHY="no pod found with labels $sel"
}
flag() { sed -n "s/^--$1=//p" <<<"$2" | tail -1; }   # flag <name> <flags text>: its value (last wins), "" if not set
# glog lines "I1222 08:00:14.076269 ..." -> "<epoch> <line>" (the year is not in the line: the latest date not in the future)
glog_epoch() {
  jq -Rr --argjson now "$NOW" '
    ($now | strftime("%Y") | tonumber) as $y
    | . as $l | (capture("^[IWEF](?<m>[0-9]{2})(?<d>[0-9]{2}) (?<t>[0-9]{2}:[0-9]{2}:[0-9]{2})") // null)
    | if . == null then empty else
        ("\($y)-\(.m)-\(.d)T\(.t)Z" | fromdateiso8601) as $e
        | (if $e > $now + 86400 then ("\($y - 1)-\(.m)-\(.d)T\(.t)Z" | fromdateiso8601) else $e end) as $e2
        | "\($e2) \($l)" end' 2>/dev/null
}

# ================================================================ k8sosquery ===
check_osquery() {
  local r=$1 ns c chroot sw cmname flags_cm d st msg det sig p name node started ok
  workload "$r"
  local C="osquery"
  if [ -z "$WJSON" ]; then
    for x in "config|$C: chart settings in every node's flags file" "config|$C: CA and enroll secret on every node = what the chart mounted" \
             "config|$C: start script copied everything (no copy errors)" "config|$C: tags on every node = the chart's tags" \
             "enrolled|$C: enrolled and sending data on every node" "feature|$C: settings received from Uptycs on every node" \
             "feature|$C: event batches processed where Uptycs switched events on"; do
      record "${x%%|*}" "${x#*|}" FAIL "$WHY" "Repro: kubectl get daemonsets -A" "no workload"; done
    return
  fi
  ns=$(jq -r .metadata.namespace <<<"$WJSON")
  c=$(jq -r '.spec.template.spec.containers[0].name' <<<"$WJSON")
  chroot=$(jq -r '.spec.template.spec.containers[0].env // [] | map(select(.name=="CHROOT_DIR"))[0].value // "/host"' <<<"$WJSON")
  sw=$(jq -r '.spec.template.spec.containers[0].env // [] | map(select(.name=="SOFTWARE_DIR"))[0].value // "/opt/uptycs/osquery"' <<<"$WJSON")
  local E=$chroot$sw/etc LOGF=$chroot$sw/logs/osqueryd.worker.log
  cmname=$(jq -r '.spec.template.spec.volumes // [] | map(select(.configMap))[0].configMap.name // empty' <<<"$WJSON")
  # mounts of the chart's Secrets (CA, enroll secret) inside the pod
  local SMOUNTS; SMOUNTS=$(jq -r '.spec.template.spec as $s | ($s.volumes // [] | map(select(.secret)) | map(.name)) as $sv
      | $s.containers[0].volumeMounts // [] | map(select(.name as $n | $sv | index($n))) | .[].mountPath' <<<"$WJSON")
  pods_of
  if [ -n "$PWHY" ]; then
    for x in "config|$C: chart settings in every node's flags file" "enrolled|$C: enrolled and sending data on every node"; do
      record "${x%%|*}" "${x#*|}" FAIL "$PWHY" "Repro: kubectl get pods -n $ns -o wide" "no pods"; done
    return
  fi
  echo "   k8sosquery: $(jq -r 'map("\(.name)@\(.node)") | join(" ")' <<<"$PODS") – node files under $E"
  kc get configmap "$cmname" -n "$ns" -o json; local CMJ=$OUT
  flags_cm=$(jq -r '.data["osquery.flags"] // ""' <<<"$CMJ" 2>/dev/null)

  # ---- config 1: chart-owned flags on every node
  local bad="" same="" k vc vn nodeflags
  declare -gA NODEFLAGS=()
  for p in $(jq -r '.[] | @base64' <<<"$PODS"); do
    name=$(base64 -d <<<"$p" | jq -r .name); node=$(base64 -d <<<"$p" | jq -r .node)
    node_read "$ns" "$name" "$c" cat "$E/osquery.flags"
    if [ "$RC" != 0 ]; then bad+="node $node: cannot read $E/osquery.flags ($(head -1 <<<"$OUT"))"$'\n'; continue; fi
    nodeflags=$OUT; NODEFLAGS[$name]=$nodeflags
    for k in $OSQ_KEYS; do
      vc=$(flag "$k" "$flags_cm"); [ -n "$vc" ] || continue
      vn=$(flag "$k" "$nodeflags")
      if [ "$vc" != "$vn" ]; then bad+="node $node: --$k is '${vn:-<missing>}', the chart says '$vc'"$'\n'; else same+=" $k"; fi
    done
  done
  bad=$(sed '/^$/d' <<<"$bad")
  if [ -z "$flags_cm" ]; then
    record config "$C: chart settings in every node's flags file" FAIL "ConfigMap $ns/$cmname has no osquery.flags" "Repro: kubectl get configmap $cmname -n $ns -o yaml" "no osquery.flags"
  elif [ -n "$bad" ]; then
    record config "$C: chart settings in every node's flags file" FAIL "the node's osquery.flags does not hold the chart's setting(s)" "$(indent <<<"$bad")
Only keys the chart owns are compared ($OSQ_KEYS): Uptycs rewrites the rest of the file after enrollment.
Repro: kubectl exec -n $ns <pod> -c $c -- cat $E/osquery.flags | grep -e tls_hostname; kubectl get configmap $cmname -n $ns -o yaml" "$bad"
  else
    record config "$C: chart settings in every node's flags file" PASS "every node:$(tr ' ' '\n' <<<"$same" | sort -u | paste -sd' ' -) as the chart says"
  fi

  # ---- config 2: CA + enroll secret = what was mounted (cmp inside the pod; content never read)
  bad=""
  for p in $(jq -r '.[] | @base64' <<<"$PODS"); do
    name=$(base64 -d <<<"$p" | jq -r .name); node=$(base64 -d <<<"$p" | jq -r .node)
    for d in $SMOUNTS; do
      node_read "$ns" "$name" "$c" ls -1 "$d"
      [ "$RC" = 0 ] || { bad+="node $node: cannot list $d"$'\n'; continue; }
      for f in $(grep -v '^\.\.' <<<"$OUT" | grep .); do
        node_read "$ns" "$name" "$c" wc -c "$E/$f"
        local size; size=$(awk 'NR==1{print $1}' <<<"$OUT")
        if [ "$RC" != 0 ]; then bad+="node $node: $E/$f is MISSING (the chart mounts $d/$f)"$'\n'; continue; fi
        [ "${size:-0}" -gt 0 ] 2>/dev/null || { bad+="node $node: $E/$f is EMPTY"$'\n'; continue; }
        node_read "$ns" "$name" "$c" cmp -s "$d/$f" "$E/$f"
        case $RC in 0) ;; 1) bad+="node $node: $E/$f DIFFERS from what the chart mounted ($d/$f)"$'\n' ;;
          *) bad+="node $node: could not compare $E/$f (exit $RC)"$'\n' ;; esac
      done
    done
  done
  bad=$(sed '/^$/d' <<<"$bad")
  if [ -n "$bad" ]; then
    record config "$C: CA and enroll secret on every node = what the chart mounted" FAIL "the agent on the node does not use what the chart delivered" "$(indent <<<"$bad")
Compared with cmp inside the pod – the content is never read or shown.
Repro: kubectl exec -n $ns <pod> -c $c -- cmp <mounted file> $E/<file>" "$bad"
  else
    record config "$C: CA and enroll secret on every node = what the chart mounted" PASS "every node: $(paste -sd' ' <<<"$SMOUNTS") = node files (compared inside the pod)"
  fi

  # ---- config 3: start script copy errors (pod log since the container started)
  bad=""
  for p in $(jq -r '.[] | @base64' <<<"$PODS"); do
    name=$(base64 -d <<<"$p" | jq -r .name); node=$(base64 -d <<<"$p" | jq -r .node)
    kc logs -n "$ns" "$name" -c "$c" --tail=2000
    [ "$RC" = 0 ] || { bad+="node $node: cannot read the pod log"$'\n'; continue; }
    local e; e=$(grep -E "^(cp|mkdir|ln|chmod|chown): " <<<"$OUT" | sort -u)
    [ -z "$e" ] || bad+=$(sed "s/^/node $node: /" <<<"$e")$'\n'
  done
  bad=$(sed '/^$/d' <<<"$bad")
  if [ -n "$bad" ]; then
    record config "$C: start script copied everything (no copy errors)" FAIL "the osquery start script could not copy some files to the node" "$(indent <<<"$bad")
A failed copy is silent for Kubernetes: the pod stays Running, but the agent runs with old or missing files.
Repro: kubectl logs -n $ns <pod> -c $c | grep -E '^(cp|mkdir): '" "$(sed -E 's/^node [^:]+: //' <<<"$bad" | sort -u)"
  else
    record config "$C: start script copied everything (no copy errors)" PASS "no cp / mkdir errors in the start log of any pod"
  fi

  # ---- config 4: tags (the chart's "a/1,b/2" is kept by osquery as lines "a=1" "b=2"; no chart tags = no tags)
  local want got
  want=$(jq -r '.data["osquery.tags"] // ""' <<<"$CMJ" 2>/dev/null | tr -d '[:space:]' | tr ',' '\n' | sed 's#/#=#' | grep . | sort)
  bad=""
  for p in $(jq -r '.[] | @base64' <<<"$PODS"); do
    name=$(base64 -d <<<"$p" | jq -r .name); node=$(base64 -d <<<"$p" | jq -r .node)
    node_read "$ns" "$name" "$c" cat "$E/uptycs_tags"
    if [ "$RC" != 0 ]; then got=""; else got=$(sed 's/[[:space:]]*$//' <<<"$OUT" | grep . | sort); fi
    local tg; while IFS= read -r tg; do [ -n "$tg" ] && bad+="node $node: extra tag $tg (the chart does not send it – left over from an earlier setting)"$'\n'; done < <(comm -13 <(printf '%s\n' "$want" | grep .) <(printf '%s\n' "$got" | grep .))
    while IFS= read -r tg; do [ -n "$tg" ] && bad+="node $node: missing tag $tg (the chart sends it)"$'\n'; done < <(comm -23 <(printf '%s\n' "$want" | grep .) <(printf '%s\n' "$got" | grep .))
  done
  bad=$(sed '/^$/d' <<<"$bad")
  if [ -n "$bad" ]; then
    record config "$C: tags on every node = the chart's tags" FAIL "the node's osquery tags are not the chart's tags" "$(indent <<<"$bad")
Tags the chart no longer sends must disappear from the node (else Uptycs shows old tags for the asset).
Repro: kubectl exec -n $ns <pod> -c $c -- cat $E/uptycs_tags; kubectl get configmap $cmname -n $ns -o jsonpath='{.data.osquery\\.tags}'" "$bad"
  else
    record config "$C: tags on every node = the chart's tags" PASS "every node: '$(paste -sd' ' <<<"$want")' $( [ -z "$want" ] && echo "(no tags – none on the node either)")"
  fi

  # ---- enrolled + feature: osquery's own log on the node (retried)
  local end=$((NOW + WAIT)) round=0 e_bad e_unp f_bad f_unp ev_unp ev_off
  while :; do
    round=$((round + 1)); e_bad=""; e_unp=""; f_bad=""; f_unp=""; ev_unp=""; ev_off=""; local e_ok="" f_ok="" ev_ok=""
    for p in $(jq -r '.[] | @base64' <<<"$PODS"); do
      name=$(base64 -d <<<"$p" | jq -r .name); node=$(base64 -d <<<"$p" | jq -r .node); started=$(base64 -d <<<"$p" | jq -r .started)
      local st_e=0; [ -n "$started" ] && st_e=$(jq -rn --arg t "$started" '$t | fromdateiso8601' 2>/dev/null || echo 0)
      local from=$SINCE restarted=0; [ "$st_e" -gt "$SINCE" ] && { from=$st_e; restarted=1; }
      node_read "$ns" "$name" "$c" tail -n "$LOG_LINES" "$LOGF"
      if [ "$RC" != 0 ]; then e_bad+="node $node: cannot read $LOGF ($(head -1 <<<"$OUT"))"$'\n'; continue; fi
      local L; L=$(grep -E "POST response from URI|nroll|Processed [0-9]+ .*events" <<<"$OUT" | glog_epoch)
      local inwin; inwin=$(awk -v f="$from" '$1 >= f' <<<"$L")
      local rejected; rejected=$(grep -E "POST response from URI: [^ ]*/agent/[^ ]*\. Status: [^2]" <<<"$inwin" | cut -d' ' -f2- | sed -E 's/^([IWEF][0-9]{4} [0-9:]+)\.[0-9]+ [0-9]+ /\1 /' | tail -3)
      local failedenr; failedenr=$(grep -iE "failed enrol|enrol[a-z]* fail|enrol[a-z]* error" <<<"$inwin" | cut -d' ' -f2- | tail -2)
      local data200; data200=$(grep -cE "POST response from URI: [^ ]*/agent/(log|distributed_read|distributed_write|config)\. Status: 200" <<<"$inwin")
      local enr200; enr200=$(grep -cE "POST response from URI: [^ ]*/agent/enroll\. Status: 200" <<<"$inwin")
      if [ -n "$rejected$failedenr" ]; then
        e_bad+="node $node: Uptycs REJECTED requests since $(iso "$from"):"$'\n'"$(printf '%s\n%s' "$rejected" "$failedenr" | grep . | sed 's/^/    /')"$'\n'
      elif [ "$restarted" = 1 ] && [ "$enr200" = 0 ]; then
        e_unp+="node $node: the pod started $(iso "$st_e") (inside the window) – no successful enrollment (/agent/enroll 200) since then yet"$'\n'
      elif [ "$data200" = 0 ]; then
        e_unp+="node $node: no data accepted by Uptycs (/agent/* 200) since $(iso "$from") yet"$'\n'
      else
        e_ok+="node $node: $data200 accepted request(s) since $(iso "$from")$( [ "$restarted" = 1 ] && echo ", re-enrolled after the restart ($enr200 x /agent/enroll 200)")"$'\n'
      fi
      # feature: settings from Uptycs (config_refresh from the node's own flags)
      local cr; cr=$(flag config_refresh "${NODEFLAGS[$name]:-}"); [[ "$cr" =~ ^[0-9]+$ ]] || cr=900
      local cfrom=$((NOW - 2 * cr - 60)); [ "$restarted" = 1 ] && [ "$st_e" -gt "$cfrom" ] && cfrom=$st_e
      local lastcfg; lastcfg=$(grep -E "/agent/config\. Status: 200" <<<"$L" | tail -1 | cut -d' ' -f1)
      local badcfg; badcfg=$(awk -v f="${lastcfg:-0}" '$1 > f' <<<"$L" | grep -E "/agent/config\. Status: [^2]" | tail -1 | cut -d' ' -f2-)
      if [ -n "$badcfg" ]; then f_bad+="node $node: the last settings request was REJECTED: $badcfg"$'\n'
      elif [ -z "$lastcfg" ] || [ "$lastcfg" -lt "$cfrom" ]; then
        f_unp+="node $node: no settings received from Uptycs (/agent/config 200) since $(iso "$cfrom") (config_refresh ${cr}s)"$'\n'
      else f_ok+="node $node: settings received $(iso "$lastcfg")"$'\n'; fi
      # feature: event batches – only where Uptycs switched audit / events on (node flags)
      local nf=${NODEFLAGS[$name]:-}
      if [ "$(flag disable_events "$nf")" = true ]; then
        ev_off+="node $node: events switched off (disable_events=true)"$'\n'
      else
        local efrom=$((NOW - 1800)); [ "$restarted" = 1 ] && [ "$st_e" -gt "$efrom" ] && efrom=$st_e
        local nev; nev=$(awk -v f="$efrom" '$1 >= f' <<<"$L" | grep -cE "Processed [0-9]+ .*events")
        if [ "$nev" -gt 0 ]; then ev_ok+="node $node: $nev event batch(es) since $(iso "$efrom")"$'\n'
        else ev_unp+="node $node: no event batch reported since $(iso "$efrom") (osquery reports one per 1024 events – a quiet node may need longer)"$'\n'; fi
      fi
    done
    { [ -z "$e_unp" ] && [ -z "$f_unp" ] && [ -z "$ev_unp" ]; } || [ -n "$e_bad" ] && break
    [ "$(date -u +%s)" -ge "$end" ] && break
    echo "   osquery: not shown yet (round $round) – retrying in ${POLL}s (up to ${WAIT}s)"; sleep "$POLL"; NOW=$(date -u +%s)
  done
  local REPRO="Repro: kubectl exec -n $ns <pod> -c $c -- tail -n 2000 $LOGF | grep -E 'POST response|nroll'"
  if [ -n "$e_bad" ]; then
    record enrolled "$C: enrolled and sending data on every node" FAIL "Uptycs rejected the agent's requests" "$(sed '/^$/d' <<<"$e_bad" | indent)
$REPRO" "$(sed '/^$/d' <<<"$e_bad" | grep -oE 'node [^:]+|/agent/[a-z_]+\. Status: [0-9]+|ailed enrol[a-z]*' | sort -u | paste -sd' ' -)"
  elif [ -n "$e_unp" ]; then
    record enrolled "$C: enrolled and sending data on every node" FAIL "not shown within ${WAIT}s that every agent is enrolled and sending data" "$(sed '/^$/d' <<<"$e_unp$e_ok" | indent)
A Running pod is not enough: without accepted requests the customer sees nothing in Uptycs.
$REPRO" "$(sed '/^$/d' <<<"$e_unp" | cut -d: -f1 | sort -u | paste -sd' ' -) not sending"
  else
    record enrolled "$C: enrolled and sending data on every node" PASS "$(sed '/^$/d' <<<"$e_ok" | paste -sd';' -)"
  fi
  if [ -n "$f_bad" ]; then
    record feature "$C: settings received from Uptycs on every node" FAIL "Uptycs rejected the settings request" "$(indent <<<"$f_bad")
$REPRO" "$(sed -E 's/: the last settings request was REJECTED: .*Status: ([0-9]+).*/: settings REJECTED (Status \1)/' <<<"$f_bad")"   # no log time: stable between phases
  elif [ -n "$f_unp" ]; then
    record feature "$C: settings received from Uptycs on every node" UNPROVEN "not shown within ${WAIT}s" "$(sed '/^$/d' <<<"$f_unp$f_ok" | indent)
$REPRO" "settings not received"
  else
    record feature "$C: settings received from Uptycs on every node" PASS "$(sed '/^$/d' <<<"$f_ok" | paste -sd';' -)"
  fi
  if [ -n "$ev_unp" ]; then
    record feature "$C: event batches processed where Uptycs switched events on" UNPROVEN "no event batch seen on some node within ${WAIT}s" "$(sed '/^$/d' <<<"$ev_unp$ev_ok$ev_off" | indent)
$REPRO" "no events"
  elif [ -n "$ev_ok" ]; then
    record feature "$C: event batches processed where Uptycs switched events on" PASS "$(sed '/^$/d' <<<"$ev_ok" | paste -sd';' -)$( [ -n "$ev_off" ] && echo "; off: $(sed '/^$/d' <<<"$ev_off" | cut -d: -f1 | paste -sd' ' -)")"
  else
    record feature "$C: event batches processed where Uptycs switched events on" OFF "events switched off by Uptycs on every node" "$(indent <<<"$ev_off")"
  fi
}

# ================================================================ kubequery ===
check_kubequery() {
  local r=$1 ns c pod node started cmname flags_cm flags_pod C="kubequery"
  workload "$r"
  if [ -z "$WJSON" ]; then
    for x in "config|$C: flags file = the chart's ConfigMap" "enrolled|$C: enrolled and sending data"; do
      record "${x%%|*}" "${x#*|}" FAIL "$WHY" "Repro: kubectl get deployments -A" "no workload"; done
    return
  fi
  ns=$(jq -r .metadata.namespace <<<"$WJSON"); c=$(jq -r '.spec.template.spec.containers[0].name' <<<"$WJSON")
  cmname=$(jq -r '.spec.template.spec.volumes // [] | map(select(.configMap))[0].configMap.name // empty' <<<"$WJSON")
  pods_of
  if [ -n "$PWHY" ]; then
    for x in "config|$C: flags file = the chart's ConfigMap" "enrolled|$C: enrolled and sending data"; do
      record "${x%%|*}" "${x#*|}" FAIL "$PWHY" "Repro: kubectl get pods -n $ns" "no pods"; done
    return
  fi
  pod=$(jq -r '.[0].name' <<<"$PODS"); node=$(jq -r '.[0].node' <<<"$PODS"); started=$(jq -r '.[0].started' <<<"$PODS")
  echo "   kubequery: $pod@$node"
  kc get configmap "$cmname" -n "$ns" -o json
  flags_cm=$(jq -r '.data["kubequery.flags"] // ""' <<<"$OUT" 2>/dev/null)

  # ---- config: flags file = ConfigMap; CA file named by --tls_server_certs exists
  node_read "$ns" "$pod" "$c" cat "$KQ_FLAGS"; local frc=$RC; flags_pod=$OUT
  if [ "$frc" != 0 ]; then
    record config "$C: flags file = the chart's ConfigMap" FAIL "cannot read $KQ_FLAGS in the pod" "$(head -3 <<<"$flags_pod" | indent)
Repro: kubectl exec -n $ns $pod -c $c -- cat $KQ_FLAGS" "cannot read flags"
  elif [ "$(sed '/^$/d' <<<"$flags_pod")" != "$(sed '/^$/d' <<<"$flags_cm")" ]; then
    record config "$C: flags file = the chart's ConfigMap" FAIL "kubequery's flags file differs from the chart's ConfigMap $ns/$cmname" \
      "$({ comm -23 <(sed '/^$/d' <<<"$flags_cm" | sort) <(sed '/^$/d' <<<"$flags_pod" | sort) | sed 's/^/chart: /'
           comm -13 <(sed '/^$/d' <<<"$flags_cm" | sort) <(sed '/^$/d' <<<"$flags_pod" | sort) | sed 's/^/pod:   /'; } | head -20 | indent)
Repro: kubectl exec -n $ns $pod -c $c -- cat $KQ_FLAGS; kubectl get configmap $cmname -n $ns -o yaml" \
      "$(comm -3 <(sed '/^$/d' <<<"$flags_cm" | sort) <(sed '/^$/d' <<<"$flags_pod" | sort) | sed -E 's/^[[:space:]]+//; s/=.*//' | sort -u)"
  else
    record config "$C: flags file = the chart's ConfigMap" PASS "$KQ_FLAGS = ConfigMap $ns/$cmname ($(grep -c . <<<"$flags_cm") lines)"
  fi
  local ca; ca=$(flag tls_server_certs "$flags_cm")
  if [ -z "$ca" ]; then
    record config "$C: the CA file named by --tls_server_certs exists" FAIL "the chart's flags name no --tls_server_certs" "Repro: kubectl get configmap $cmname -n $ns -o yaml" "no tls_server_certs"
  else
    node_read "$ns" "$pod" "$c" wc -c "$ca"; local size; size=$(awk 'NR==1{print $1}' <<<"$OUT")
    if [ "$RC" = 0 ] && [ "${size:-0}" -gt 0 ] 2>/dev/null; then record config "$C: the CA file named by --tls_server_certs exists" PASS "$ca ($size bytes)"
    else record config "$C: the CA file named by --tls_server_certs exists" FAIL "$ca is missing or empty in the pod" "Repro: kubectl exec -n $ns $pod -c $c -- ls -l $ca" "CA missing"; fi
  fi

  # ---- enrolled (+ watch errors) from the pod log, retried
  local st_e=0; [ -n "$started" ] && st_e=$(jq -rn --arg t "$started" '$t | fromdateiso8601' 2>/dev/null || echo 0)
  local from=$SINCE; [ "$st_e" -gt "$SINCE" ] && from=$st_e
  local end=$((NOW + WAIT)) round=0 LOG ok rej
  while :; do
    round=$((round + 1))
    kc logs -n "$ns" "$pod" -c "$c" --timestamps --since-time="$(iso "$from")"
    LOG=$(awk -v f="$(iso "$from")" '$1 >= f' <<<"$OUT")   # RFC3339 sorts as text; also filters a fake that ignores --since-time
    ok=$(grep -cE "response code: 2[0-9][0-9]" <<<"$LOG"); rej=$(grep -E "response code: [013-9][0-9][0-9]" <<<"$LOG" | tail -3)
    { [ "$ok" -gt 0 ] || [ -n "$rej" ]; } && break
    [ "$(date -u +%s)" -ge "$end" ] && break
    echo "   kubequery: no accepted data yet (round $round) – retrying in ${POLL}s (up to ${WAIT}s)"; sleep "$POLL"; NOW=$(date -u +%s)
  done
  local REPRO; REPRO="Repro: kubectl logs -n $ns $pod -c $c --since-time=$(iso "$from") | grep 'response code'"
  if [ -n "$rej" ]; then
    record enrolled "$C: enrolled and sending data" FAIL "Uptycs rejected kubequery's data since $(iso "$from")" "$(cut -c1-220 <<<"$rej" | indent)
$REPRO" "$(grep -oE 'response code: [0-9]+' <<<"$rej" | sort -u | paste -sd' ' -)"
  elif [ "$ok" = 0 ]; then
    record enrolled "$C: enrolled and sending data" FAIL "no data accepted by Uptycs since $(iso "$from") (waited ${WAIT}s)" "Uptycs only accepts data from an enrolled agent.
$REPRO" "not sending"
  else
    record enrolled "$C: enrolled and sending data" PASS "$ok batch(es) accepted (response code 2xx) since $(iso "$from"), none rejected"
  fi

  # ---- feature: repeated watch errors (any resource)
  local watch; watch=$(grep -oE 'Failed to watch" err="failed to list [^:]+' <<<"$LOG" | sed 's/.*failed to list //; s/, Resource=/\//' | tr -d ' ' | sort | uniq -c | awk '$1 >= 2 {print $2" ("$1" times)"}')

  # ---- feature: image admission webhook
  if [ "$(flag disable_image_admission_controller "$flags_cm")" = false ]; then
    kc get validatingwebhookconfigurations -o json
    local svcs; svcs=$(jq -r --arg ns "$ns" '[.items[].webhooks[]? | .clientConfig.service | select(. != null and .namespace == $ns) | .name] | unique | .[]' <<<"$OUT" 2>/dev/null)
    if [ -z "$svcs" ]; then
      record feature "$C: image admission webhook served" FAIL "switched on (disable_image_admission_controller=false), but no ValidatingWebhookConfiguration points to a service in $ns" "Repro: kubectl get validatingwebhookconfigurations -o wide" "no webhook"
    else
      local nob=""; for s in $svcs; do
        kc get endpoints "$s" -n "$ns" -o json
        [ "$RC" = 0 ] && [ "$(jq '[.subsets[]?.addresses[]?] | length' <<<"$OUT" 2>/dev/null)" -gt 0 ] 2>/dev/null || nob+="$s "
      done
      if [ -n "$nob" ]; then record feature "$C: image admission webhook served" FAIL "webhook service(s) without a ready endpoint: $nob" "With failurePolicy Ignore the cluster is not blocked, but images are not checked.
Repro: kubectl get endpoints -n $ns $nob" "no endpoint: $nob"
      else record feature "$C: image admission webhook served" PASS "webhook → service(s) $(paste -sd' ' <<<"$svcs") with a ready endpoint"; fi
    fi
  else
    record feature "$C: image admission webhook served" OFF "switched off (disable_image_admission_controller=$(flag disable_image_admission_controller "$flags_cm"))"
  fi

  # ---- feature: Gatekeeper (4 separate checks – never PASS just because it is switched on)
  local G="$C Gatekeeper"
  if [ "$(flag disable_gatekeeper_controller "$flags_cm")" != false ]; then
    record feature "$G: (1) controller switched on" OFF "switched off (disable_gatekeeper_controller=$(flag disable_gatekeeper_controller "$flags_cm"))"
    for x in "(2) Gatekeeper installed" "(3) controller works with Gatekeeper" "(4) no repeated watch errors"; do
      record feature "$G: $x" OFF "the controller is switched off"; done
  else
    record feature "$G: (1) controller switched on" PASS "disable_gatekeeper_controller=false"
    kc get crd constrainttemplates.templates.gatekeeper.sh -o name; local inst=0
    if [ "$RC" = 0 ]; then inst=1; record feature "$G: (2) Gatekeeper installed" PASS "CRD constrainttemplates.templates.gatekeeper.sh present"
    elif grep -q NotFound <<<"$OUT"; then
      record feature "$G: (2) Gatekeeper installed" BLOCKED "the controller is switched on, but Gatekeeper is NOT installed (no CRD constrainttemplates.templates.gatekeeper.sh)" \
        "Either install Gatekeeper or switch the controller off (disable_gatekeeper_controller=true).
Repro: kubectl get crd | grep gatekeeper" "gatekeeper not installed"
    else record feature "$G: (2) Gatekeeper installed" FAIL "cannot look up the Gatekeeper CRD (exit $RC)" "$(head -2 <<<"$OUT" | indent)" "crd lookup failed"; fi
    local gw; gw=$(grep -i gatekeeper <<<"$watch")
    if [ "$inst" = 0 ]; then
      record feature "$G: (3) controller works with Gatekeeper" BLOCKED "cannot work: Gatekeeper is not installed" "See check (2)." "gatekeeper not installed"
    elif [ -n "$gw" ]; then
      record feature "$G: (3) controller works with Gatekeeper" FAIL "Gatekeeper is installed, but the controller cannot watch it: $gw" "$REPRO" "cannot watch gatekeeper"
    else record feature "$G: (3) controller works with Gatekeeper" PASS "installed and watched without errors since $(iso "$from")"; fi
    if [ -n "$gw" ]; then
      record feature "$G: (4) no repeated watch errors" FAIL "repeated 'Failed to watch' errors since $(iso "$from"): $(paste -sd';' <<<"$gw")" "$(indent <<<"$gw")
$REPRO" "watch errors: $(sed -E 's/ \([0-9]+ times\)//' <<<"$gw" | paste -sd' ' -)"
    else record feature "$G: (4) no repeated watch errors" PASS "no repeated Gatekeeper watch error since $(iso "$from")"; fi
  fi
  local other; other=$(grep -vi gatekeeper <<<"$watch")
  if [ -n "$other" ]; then
    record feature "$C: no repeated watch errors (other resources)" FAIL "repeated 'Failed to watch' errors: $(paste -sd';' <<<"$other")" "$(indent <<<"$other")
$REPRO" "watch errors: $(sed -E 's/ \([0-9]+ times\)//' <<<"$other" | paste -sd' ' -)"
  else record feature "$C: no repeated watch errors (other resources)" PASS "none since $(iso "$from")"; fi
}

for r in $RELEASES; do
  case ${r#*/} in k8sosquery) check_osquery "$r" ;; kubequery) check_kubequery "$r" ;; esac
done

# ================================================================ classify + report ===
# KNOWN: listed in KNOWN_ISSUES (check name contains .check AND sig contains .match), or the same check had the same
# problem (sig) in the "before" phase. FIXED?: failed/known before, passes now. Everything else keeps its raw status.
BASEJ='{"checks":[]}'; [ -n "${AGENT_BASELINE:-}" ] && BASEJ=$(cat "$AGENT_BASELINE")
RESULT=$(jq -c --argjson known "$KNOWN_JSON" --argjson base "$BASEJ" --arg phase "$PHASE" '
  [ .[] | . as $c
    | ($c.sig | split("\n") | map(select(length > 0))) as $lines
    | ($known | map(select(.check as $kc | $c.name | contains($kc)))) as $kk
    # the known entry of each problem line (null = not known)
    | [$lines[] as $l | ($kk | map(select(.match as $m | $l | contains($m)))[0])] as $hits
    | ($base.checks | map(select(.name == $c.name))[0]) as $b
    | (($b.sig // "") | split("\n") | map(select(length > 0))) as $blines
    | if ($c.raw == "FAIL" or $c.raw == "BLOCKED") then
        if ($lines | length) > 0 and ($hits | all(. != null)) then
          ($hits | map(.id) | unique) as $ids
          | . + {status:"KNOWN", known:($ids | join(",")), note:"\($c.raw) – known QA problem \($ids | join(", ")): \($hits | unique_by(.id) | map(.note // "") | join(" | "))"}
        elif $b != null and ($b.status == "FAIL" or $b.status == "KNOWN" or $b.status == "BLOCKED") and ($lines | length) > 0
             and ($lines - $blines | length) == 0 then
          . + {status:"KNOWN", known:"before", note:"\($c.raw) – exactly the same before the upgrade (not caused by the chart under test)"}
        else . + {status:$c.raw} end
      elif $c.raw == "PASS" and $b != null and ($b.status == "FAIL" or $b.status == "KNOWN" or $b.status == "BLOCKED") then
        . + {status:"FIXED?", note:"failed before (\($b.status)), passes now – a person confirms the fix"}
      else . + {status:$c.raw} end ]' <<<"$CHECKS") && jq -e 'type == "array" and length > 0' <<<"$RESULT" >/dev/null \
  || { junit_fail "cluster.agents.$PHASE.config" "results could be built" "internal error: the results could not be classified – nothing is proven" \
         "This is a bug in cluster-agents.sh, not a cluster problem. Repro: KUBECONFIG=<QA> ci/scripts/cluster-agents.sh $PHASE"
       junit_close; echo "ERROR: internal error – the results could not be classified (bug in cluster-agents.sh); nothing is proven" >&2; exit 2; }

mkdir -p "$(dirname "$OUT_JSON")"
jq -n --arg phase "$PHASE" --arg since "$(iso "$SINCE")" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson c "$RESULT" \
  '{phase:$phase, window_from:$since, checked_at:$at, checks:$c}' > "$OUT_JSON"

FAILS=0
while IFS= read -r row; do
  g=$(jq -r .group <<<"$row"); n=$(jq -r .name <<<"$row"); s=$(jq -r .status <<<"$row")
  m=$(jq -r .message <<<"$row"); d=$(jq -r .details <<<"$row"); note=$(jq -r '.note // ""' <<<"$row")
  cls="cluster.agents.$PHASE.$g"
  case $s in
    PASS)     junit_pass "$cls" "$n"; echo "PASS      $n – $m" ;;
    "FIXED?") junit_pass "$cls" "$n"; echo "FIXED?    $n – $m ($note)" ;;
    FAIL)     FAILS=$((FAILS + 1)); junit_fail "$cls" "$n" "$m" "$m"$'\n'"$d"; echo "FAIL      $n"; echo "  $m"; [ -z "$d" ] || sed 's/^/  /' <<<"$d" ;;
    BLOCKED)  FAILS=$((FAILS + 1)); junit_fail "$cls" "$n" "BLOCKED: $m" "BLOCKED: $m"$'\n'"$d"; echo "BLOCKED   $n"; echo "  $m"; [ -z "$d" ] || sed 's/^/  /' <<<"$d" ;;
    KNOWN)    junit_skip "$cls" "$n" "KNOWN ($note): $m"; echo "KNOWN     $n – $m"; echo "  $note" ;;
    OFF)      junit_skip "$cls" "$n" "OFF: $m"; echo "OFF       $n – $m" ;;
    UNPROVEN) junit_skip "$cls" "$n" "UNPROVEN: $m"$'\n'"$(head -3 <<<"$d")"; echo "UNPROVEN  $n – $m"; [ -z "$d" ] || sed 's/^/  /' <<<"$d" ;;
  esac
done < <(jq -c '.[]' <<<"$RESULT")
junit_close
echo "== Results: $OUT_JSON"
if [ "$FAILS" = 0 ]; then echo "== Agent checks ($PHASE): nothing failed ($(jq -r 'group_by(.status) | map("\(length) \(.[0].status)") | join(", ")' <<<"$RESULT"))"; exit 0; fi
echo "== Agent checks ($PHASE): $FAILS check(s) FAILED / BLOCKED – details above"; exit 1
