#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/cluster-agents.sh (read-only checks: the QA cluster's agents got the chart's settings, are
# enrolled and sending data, and their switched-on features are active)
#
# No cluster needed: ci/scripts/tests/fake-agents-cluster.sh plays kubectl against a pretend QA cluster that make_world
# builds like the real one (survey 2026-12-22): 2 osquery pods (worker + master), 1 kubequery pod, Uptycs rewrote the
# nodes' osquery.flags, and the 3 real QA problems are there (compliance is a file, stale tag team=red, Gatekeeper
# switched on but not installed). Log lines are written relative to NOW, so the time windows are real.
# Each test changes that world to build ONE situation, runs the check, and looks at exit code, output, JUnit, results.
#
# Run (from the repo root, in the tool image):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/cluster-agents_test.sh
# Run one test:  add a part of its name, e.g.  ... cluster-agents_test.sh "[tags]"
# Against the REAL cluster (read-only) the check itself is the test:  KUBECONFIG=<QA> ci/scripts/cluster-agents.sh before
#
# Each test: Situation = the comment above it, Expect = what the check must say and why, Repro = how to see it by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/cluster-agents.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
CHECK=${CHECK_SCRIPT:-"$REPO/ci/scripts/cluster-agents.sh"}   # CHECK_SCRIPT: a deliberately broken copy (cluster-agents_breaks.sh)
FAKE="$REPO/ci/scripts/tests/fake-agents-cluster.sh"
KNOWN_REAL="$REPO/ci/cluster/known-qa-issues.yaml"
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT
SECRET_VALUE="FAKE-ENROLL-SECRET-must-never-appear-7f3a"      # planted in the fake secret files: must never be shown
CA_TEXT="FAKE-CA-BODY-must-never-appear-9b2c"

# ---------------------------------------------------------------- the pretend QA cluster ---
NOW=$(date -u +%s)
glogt() { date -u -d "@$1" +%m%d\ %H:%M:%S; }                 # osquery log time (no year, like the real one)
isot()  { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
# osq_log <pod> <seconds ago> <level I|W|E> <text>: a line of osquery's log on the pod's node (sorted by time later)
osq_log() { printf '%s\t%s%s.000000 2870887 tls.cpp:338] %s\n' "$((NOW - $2))" "$3" "$(glogt $((NOW - $2)))" "$4" >> "$W/raw-$1.osq"; }
resp()    { osq_log "$1" "$2" I "TLS/HTTPS POST response from URI: https://alphacentauri.uptycs.net/agent/$3. Status: $4. Content size: 2"; }
# pod_log <pod> <seconds ago> <text>: a line of the pod's stdout (kubectl logs)
pod_log() { printf '%s %s\n' "$(isot $((NOW - $2)))" "$3" >> "$W/raw-$1.pod"; }
osq_cm_flags='--config_refresh=60
--disable_events=false
--enroll_secret_path=/opt/uptycs/osquery/etc/uptycs.secret
--enroll_tls_endpoint=/agent/enroll
--host_identifier=uuid
--tls_hostname=alphacentauri.uptycs.net'
kq_cm_flags='--disable_gatekeeper_controller=false
--disable_image_admission_controller=false
--image_security_policy=runtimepolicy
--cloud_provider=Unmanaged
--tls_hostname=alphacentauri.uptycs.net
--tls_server_certs=/opt/uptycs/etc/nginx/ca.crt
--enroll_secret_path=/opt/uptycs/config/enroll/enroll.secret
--logger_tls_endpoint=/agent/kubequery/log'

osq_pod_fs() {   # osq_pod_fs <pod>: mounts + node files as on QA (Uptycs rewrote osquery.flags)
  local R="$W/api/fs/$1" E="$W/api/fs/$1/host/opt/uptycs/osquery/etc"
  mkdir -p "$R/etc/osquery/flags" "$R/etc/osquery/secrets" "$R/etc/osquery/cert" "$E" "$R/host/opt/uptycs/osquery/logs"
  printf '%s\n' "$osq_cm_flags" > "$R/etc/osquery/flags/osquery.flags"
  echo "$SECRET_VALUE" > "$R/etc/osquery/secrets/uptycs.secret"; cp "$R/etc/osquery/secrets/uptycs.secret" "$E/uptycs.secret"
  printf -- '-----BEGIN CERTIFICATE-----\n%s\n-----END CERTIFICATE-----\n' "$CA_TEXT" > "$R/etc/osquery/cert/ca.crt"; cp "$R/etc/osquery/cert/ca.crt" "$E/ca.crt"
  printf '%s\n' "--allow_nw_events=true" "--config_refresh=900" "--disable_audit=false" "--disable_events=false" \
    "--enroll_secret_path=/opt/uptycs/osquery/etc/uptycs.secret" "--tls_hostname=alphacentauri.uptycs.net" "--tls_server_certs=/opt/uptycs/osquery/etc/ca.crt" > "$E/osquery.flags"
  case $1 in osq-m) echo "team=blue" ;; *) echo "team=red" ;; esac > "$E/uptycs_tags"   # QA-2: stale tags (as on QA)
  echo "old compliance bundle" > "$E/compliance"                       # QA-1: a FILE where a folder is expected
}
make_world() {
  NOW=${WORLD_NOW:-$(date -u +%s)}   # log times are relative to the moment the world is built (tests take minutes)
  W="$TMPROOT/w-$RANDOM$RANDOM"; mkdir -p "$W/bin" "$W/res" "$W/api/logs" "$W/api/fs"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$FAKE" > "$W/bin/kubectl"; chmod +x "$W/bin/kubectl"
  export FAKE_CLUSTER_DIR="$W/api" KUBECTL="$W/bin/kubectl" RESULTS_DIR="$W/res" CALL_TIMEOUT=10 AGENT_WAIT=1 AGENT_POLL=0 \
         KNOWN_ISSUES="$KNOWN_REAL"
  unset AGENT_SINCE AGENT_BASELINE AGENT_RELEASES JUNIT_FILE AGENT_RESULTS AGENT_NOW WORLD_NOW
  echo '{"serverVersion":{"gitVersion":"v1.30.5"}}' > "$W/api/version.json"
  jq -n '{items:[
    {kind:"DaemonSet", metadata:{namespace:"uptycs", name:"uptycs-osquery",
       annotations:{"meta.helm.sh/release-name":"k8sosquery","meta.helm.sh/release-namespace":"default"}},
     spec:{selector:{matchLabels:{"app.kubernetes.io/name":"uptycs-osquery"}}, template:{spec:{
       containers:[{name:"uptycs-osquery", env:[{name:"CHROOT_DIR",value:"/host"},{name:"SOFTWARE_DIR",value:"/opt/uptycs/osquery"}],
         volumeMounts:[{name:"host",mountPath:"/host"},{name:"osquery",mountPath:"/host/opt/uptycs/osquery"},{name:"config",mountPath:"/etc/osquery/flags"},
                       {name:"secret",mountPath:"/etc/osquery/secrets"},{name:"nginxsecret",mountPath:"/etc/osquery/cert"}]}],
       volumes:[{name:"host",hostPath:{path:"/"}},{name:"osquery",hostPath:{path:"/opt/uptycs/osquery"}},{name:"secret",secret:{secretName:"uptycs-secret"}},
                {name:"nginxsecret",secret:{secretName:"nginx-secret"}},{name:"config",configMap:{name:"uptycs-config"}}]}}}},
    {kind:"Deployment", metadata:{namespace:"kubequery", name:"kubequery",
       annotations:{"meta.helm.sh/release-name":"kubequery","meta.helm.sh/release-namespace":"default"}},
     spec:{selector:{matchLabels:{app:"kubequery"}}, template:{spec:{
       containers:[{name:"uptycs-kubequery", volumeMounts:[{name:"config",mountPath:"/opt/uptycs/config"},{name:"enrollsecret",mountPath:"/opt/uptycs/config/enroll"}]}],
       volumes:[{name:"config",configMap:{name:"kubequery-config"}},{name:"enrollsecret",secret:{secretName:"enroll.secret"}}]}}}}]}' > "$W/api/workloads.json"
  jq -n --arg s5 "$(isot $((NOW - 5*86400)))" --arg s13 "$(isot $((NOW - 13*86400)))" --arg s4 "$(isot $((NOW - 4*86400)))" '{items:[
    {metadata:{namespace:"uptycs", name:"osq-w", labels:{"app.kubernetes.io/name":"uptycs-osquery"}}, spec:{nodeName:"kube-workernode-qa"},
     status:{containerStatuses:[{ready:true, state:{running:{startedAt:$s5}}}]}},
    {metadata:{namespace:"uptycs", name:"osq-m", labels:{"app.kubernetes.io/name":"uptycs-osquery"}}, spec:{nodeName:"kube-masternode-qa"},
     status:{containerStatuses:[{ready:true, state:{running:{startedAt:$s13}}}]}},
    {metadata:{namespace:"kubequery", name:"kq-1", labels:{app:"kubequery"}}, spec:{nodeName:"kube-workernode-qa"},
     status:{containerStatuses:[{ready:true, state:{running:{startedAt:$s4}}}]}}]}' > "$W/api/pods.json"
  jq -n --arg f "$osq_cm_flags" '{data:{"osquery.flags":$f}}' > "$W/api/cm-uptycs-uptycs-config.json"
  jq -n --arg f "$kq_cm_flags" '{data:{"kubequery.flags":$f, "kubequery.conf":""}}' > "$W/api/cm-kubequery-kubequery-config.json"
  jq -n '{items:[{metadata:{name:"kubequery-webhook"}, webhooks:[{clientConfig:{service:{namespace:"kubequery", name:"kubequery-webhook"}}}]},
                 {metadata:{name:"kubequery-webhook-gatekeeper"}, webhooks:[{clientConfig:{service:{namespace:"kubequery", name:"kubequery-webhook-gatekeeper"}}}]}]}' > "$W/api/webhooks.json"
  for s in kubequery-webhook kubequery-webhook-gatekeeper; do echo '{"subsets":[{"addresses":[{"ip":"10.0.0.9"}]}]}' > "$W/api/endpoints-kubequery-$s.json"; done
  printf '%s\n' ciliumnetworkpolicies.cilium.io compliancerules.uptycs.io > "$W/api/crds"
  local p; for p in osq-w osq-m; do
    osq_pod_fs "$p"
    pod_log "$p" $((5*86400)) "mkdir: can't create directory '/host/opt/uptycs/osquery/etc/compliance': File exists"
    pod_log "$p" $((5*86400)) "cp: can't stat '/host/opt/uptycs/osquery/etc/compliance/': Not a directory"
    pod_log "$p" $((5*86400)) "osquery_tags flag must be accompanied with at least one set of asset tags in key=value format"
    resp "$p" $((5*86400)) enroll 200                                   # enrolled when the pod started (5 days ago)
    osq_log "$p" 3000 E "lxd.cpp:211] Error getting LXD instances: LXD socket does not exist"   # harmless E-level noise
    local a; for a in 1800 1500 1200 900 600 300 120 30; do resp "$p" "$a" log 200; done
    resp "$p" 1000 config 200; resp "$p" 100 config 200
    osq_log "$p" 400 I "events.cpp:772] Osquery instance f656: Processed 1024 syscall_events events"
  done
  mkdir -p "$W/api/fs/kq-1/opt/uptycs/etc/nginx"
  printf '%s\n' "$kq_cm_flags" > "$W/api/fs/kq-1/opt/uptycs/etc/kubequery.flags"
  printf -- '-----BEGIN CERTIFICATE-----\n%s\n-----END CERTIFICATE-----\n' "$CA_TEXT" > "$W/api/fs/kq-1/opt/uptycs/etc/nginx/ca.crt"
  for a in 1700 1100 500 200 60; do pod_log kq-1 "$a" 'time="x" level=info msg="Successfully logged row count: 2 to url: https://alphacentauri.uptycs.net/agent/kubequery/log and recevied response code: 200 and response: ok"'; done
  for a in 800 400 120; do pod_log kq-1 "$a" 'E1222 07:54:01.895914       1 reflector.go:200] "Failed to watch" err="failed to list templates.gatekeeper.sh/v1, Resource=constrainttemplates: the server could not find the requested resource"'; done
}
finalize() {   # write the sorted logs into the fake cluster
  local f p
  for f in "$W"/raw-*.osq; do [ -f "$f" ] || continue; p=$(basename "$f" .osq); p=${p#raw-}
    sort -n "$f" | cut -f2- > "$W/api/fs/$p/host/opt/uptycs/osquery/logs/osqueryd.worker.log"; done
  for f in "$W"/raw-*.pod; do [ -f "$f" ] || continue; p=$(basename "$f" .pod); p=${p#raw-}; sort "$f" > "$W/api/logs/$p.log"; done
}
NODE() { echo "$W/api/fs/$1/host/opt/uptycs/osquery/etc"; }
no_known() { printf 'issues: []\n' > "$W/known.yaml"; export KNOWN_ISSUES="$W/known.yaml"; }
# drop every line of an osquery node log / pod log that matches <regex>
drop_osq() { local f; for f in "$W"/raw-*.osq; do grep -vE "$1" "$f" > "$f.n"; mv "$f.n" "$f"; done; }
drop_pod() { local f="$W/raw-$1.pod"; grep -vE "$2" "$f" > "$f.n"; mv "$f.n" "$f"; }
# a clean cluster: the 3 QA problems repaired
repair_qa() {
  local p; for p in osq-w osq-m; do rm -f "$(NODE $p)/compliance" "$(NODE $p)/uptycs_tags"; drop_pod "$p" "^[^ ]+ (cp|mkdir): "; done
  echo constrainttemplates.templates.gatekeeper.sh >> "$W/api/crds"; drop_pod kq-1 "Failed to watch"
}

# ---------------------------------------------------------------- running + looking ---
check() { finalize; OUT=$("$CHECK" "$@" 2>&1); RC=$?; }
JUNIT() { echo "$W/res/junit-cluster-agents-${1:-before}.xml"; }
RES()   { echo "$W/res/cluster/agents-${1:-before}.json"; }
status() { jq -r --arg n "$1" '[.checks[] | select(.name | contains($n)) | .status] | if length == 0 then "missing" else join(",") end' "$(RES "${2:-before}")" 2>/dev/null || echo "no results"; }
case_state() {
  local j; j=$(JUNIT "${3:-before}"); [ -f "$j" ] || { echo missing; return; }
  yq -p xml -o json '.' "$j" | jq -r --arg n "$1" '
    [.testsuites.testsuite.testcase | if type == "array" then .[] else . end | select(."+@name" | contains($n))] as $c
    | if ($c | length) == 0 then "missing"
      elif ($c | map(has("failure")) | any) then "fail" elif ($c | map(has("skipped")) | any) then "skip" else "pass" end'
}
counts() { yq -p xml -o json '.' "$(JUNIT before)" | jq -r '.testsuites.testsuite | "\(."+@tests") \(."+@failures") \(."+@skipped")"'; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_status()  { local s; s=$(status "$1" "${3:-before}"); [ "$s" = "$2" ] || ERR+="  - check '$1' (${3:-before}): expected $2, got $s"$'\n'; }
want_case()    { local s; s=$(case_state "$1" "$2" "${3:-before}"); [ "$s" = "$2" ] || ERR+="  - JUnit case '$1': expected $2, got $s"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""
  make_world; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Last output of the check:"; tail -25 <<<"$OUT" | sed 's/^/    | /'
  fi
  rm -rf "$W"
}
CFG1="osquery: chart settings in every node's flags file"; CFG2="osquery: CA and enroll secret"; CFG3="osquery: start script copied everything"
CFG4="osquery: tags on every node"; ENR1="osquery: enrolled and sending data"; FEA1="osquery: settings received from Uptycs"
FEA2="osquery: event batches processed"; KQC1="kubequery: flags file"; KQC2="kubequery: the CA file"; KQE="kubequery: enrolled and sending data"
KQW="kubequery: image admission webhook"; GK1="Gatekeeper: (1)"; GK2="Gatekeeper: (2)"; GK3="Gatekeeper: (3)"; GK4="Gatekeeper: (4)"
KQX="kubequery: no repeated watch errors (other"

# ================================================================== QA TODAY ===

# Situation: the QA cluster as it is today (incl. its 3 known problems). Expect: 11 PASS, the 3 problems as KNOWN
# (QA-1 copy error, QA-2 stale tag, QA-3 Gatekeeper x3) – not FAILED, exit 0; JUnit 16 cases, 0 failures, 5 skipped.
test_qa_today() {
  check before; want_rc 0; want_text "nothing failed (5 KNOWN, 11 PASS)"
  for c in "$CFG1" "$CFG2" "$ENR1" "$FEA1" "$FEA2" "$KQC1" "$KQC2" "$KQE" "$KQW" "$GK1" "$KQX"; do want_status "$c" PASS; done
  want_status "$CFG3" KNOWN; want_status "$CFG4" KNOWN; want_status "$GK2" KNOWN; want_status "$GK3" KNOWN; want_status "$GK4" KNOWN
  want_text "known QA problem QA-1"; want_text "known QA problem QA-2"; want_text "known QA problem QA-3"
  [ "$(counts)" = "16 0 5" ] || fail_if "JUnit counts (tests failures skipped): expected '16 0 5', got '$(counts)'"
  want_case "$CFG3" skip; want_case "$ENR1" pass
  [ "$(yq -p xml -o json . "$(JUNIT)" | jq -r '[.testsuites.testsuite.testcase[]."+@classname"] | unique | join(",")')" = \
    "cluster.agents.before.config,cluster.agents.before.enrolled,cluster.agents.before.feature" ] || fail_if "JUnit classes must be cluster.agents.<phase>.config|enrolled|feature"
}
t "[qa-today] QA cluster as today -> 11 PASS, its 3 known problems KNOWN (not failed), exit 0, JUnit 16/0/5 in 3 groups" \
  "KUBECONFIG=<QA> ci/scripts/cluster-agents.sh before" test_qa_today

# Situation: the 3 QA problems repaired. Expect: every check PASS, exit 0 (nothing hidden behind KNOWN).
test_clean() {
  repair_qa; check before; want_rc 0; want_text "nothing failed (16 PASS)"
}
t "[clean] QA problems repaired -> all 16 checks PASS" "KUBECONFIG=<QA> ci/scripts/cluster-agents.sh before" test_clean

# Situation: today's cluster, but no known-issues list. Expect: the 3 problems are FAILED / BLOCKED (never silently ok),
# exit 1 – Gatekeeper switched on but not installed is BLOCKED, reported as a failure, not a warning.
test_no_known_list() {
  no_known; check before; want_rc 1
  want_status "$CFG3" FAIL; want_status "$CFG4" FAIL; want_status "$GK2" BLOCKED; want_status "$GK3" BLOCKED; want_status "$GK4" FAIL
  want_case "$GK2" fail; want_text "BLOCKED   kubequery Gatekeeper: (2) Gatekeeper installed"
}
t "[known] without the known-issues list -> the 3 QA problems FAIL / BLOCKED (failures), exit 1" \
  "KNOWN_ISSUES=/dev/null-like file ci/scripts/cluster-agents.sh before" test_no_known_list

# ================================================================== CONFIG ===

# Situation: one node's flags file has another Uptycs address than the chart. Expect: FAIL naming node, key and both values.
test_flag_differs() {
  sed -i 's/^--tls_hostname=.*/--tls_hostname=other.uptycs.net/' "$(NODE osq-m)/osquery.flags"; check before; want_rc 1
  want_status "$CFG1" FAIL; want_text "node kube-masternode-qa: --tls_hostname is 'other.uptycs.net', the chart says 'alphacentauri.uptycs.net'"
}
t "[config] a node's --tls_hostname differs from the chart -> FAIL with node, key, both values" \
  "kubectl exec -n uptycs <pod> -- cat /host/opt/uptycs/osquery/etc/osquery.flags | grep tls_hostname" test_flag_differs

# Situation: Uptycs changed MANY other flags on the node (as on QA: 310 vs 196 lines). Expect: PASS – only chart-owned keys count.
test_uptycs_flags_ignored() {
  printf '%s\n' "--config_refresh=5" "--disable_carver=false" "--watchdog_level=3" >> "$(NODE osq-w)/osquery.flags"; check before
  want_status "$CFG1" PASS
}
t "[config] Uptycs rewrote other flags on the node -> still PASS (only the chart's own keys are compared)" \
  "AGENT_OSQ_KEYS=... ci/scripts/cluster-agents.sh before" test_uptycs_flags_ignored

# Situation: a chart key missing on the node. Expect: FAIL '<missing>'.
test_flag_missing() {
  sed -i '/^--enroll_secret_path=/d' "$(NODE osq-w)/osquery.flags"; check before; want_status "$CFG1" FAIL
  want_text "--enroll_secret_path is '<missing>'"
}
t "[config] a chart key missing in a node's flags file -> FAIL '<missing>'" "grep enroll_secret_path <node flags>" test_flag_missing

# Situation: the node's CA differs from the mounted one / the enroll secret is missing / empty. Expect: FAIL each,
# named per node and file – and the content of neither file appears anywhere.
test_ca_secret() {
  echo "other CA" > "$(NODE osq-w)/ca.crt"; rm "$(NODE osq-m)/uptycs.secret"; check before; want_rc 1
  want_status "$CFG2" FAIL
  want_text "node kube-workernode-qa: /host/opt/uptycs/osquery/etc/ca.crt DIFFERS from what the chart mounted"
  want_text "node kube-masternode-qa: /host/opt/uptycs/osquery/etc/uptycs.secret is MISSING"
  make_world; : > "$(NODE osq-w)/uptycs.secret"; check before; want_text "uptycs.secret is EMPTY"
}
t "[config] node CA differs / enroll secret missing / empty -> FAIL per node and file" \
  "kubectl exec -n uptycs <pod> -- cmp /etc/osquery/cert/ca.crt /host/opt/uptycs/osquery/etc/ca.crt" test_ca_secret

# Situation: a NEW copy error (not the known compliance one). Expect: FAIL (the known entry must not hide it).
test_new_copy_error() {
  repair_qa; pod_log osq-w 100 "cp: can't create '/host/opt/uptycs/osquery/etc/osquery.flags': Read-only file system"
  check before; want_rc 1; want_status "$CFG3" FAIL; want_text "node kube-workernode-qa: cp: can't create"
  make_world; pod_log osq-w 100 "cp: can't create '/host/opt/uptycs/osquery/etc/ca.crt': No space left on device"
  check before; want_status "$CFG3" FAIL   # known compliance error AND a new one: the new one must still FAIL
}
t "[config] a new start-script copy error (alone, or next to the known compliance one) -> FAIL, not KNOWN" \
  "kubectl logs -n uptycs <pod> | grep -E '^(cp|mkdir): '" test_new_copy_error

# ==================================================================== TAGS ===

# Situation: the chart sends tags a/1,b/2 and both nodes have a=1, b=2. Expect: PASS.
test_tags_match() {
  jq '.data["osquery.tags"] = "a/1,b/2"' "$W/api/cm-uptycs-uptycs-config.json" > "$W/x" && mv "$W/x" "$W/api/cm-uptycs-uptycs-config.json"
  for p in osq-w osq-m; do printf 'a=1\nb=2\n' > "$(NODE $p)/uptycs_tags"; done; check before; want_status "$CFG4" PASS
}
t "[tags] chart tags a/1,b/2 = node lines a=1 b=2 -> PASS" "kubectl exec -n uptycs <pod> -- cat /host/opt/uptycs/osquery/etc/uptycs_tags" test_tags_match

# Situation: the chart sends a/1,b/2 but one node only has a=1. Expect: FAIL naming the node.
test_tags_missing() {
  jq '.data["osquery.tags"] = "a/1,b/2"' "$W/api/cm-uptycs-uptycs-config.json" > "$W/x" && mv "$W/x" "$W/api/cm-uptycs-uptycs-config.json"
  printf 'a=1\nb=2\n' > "$(NODE osq-w)/uptycs_tags"; printf 'a=1\n' > "$(NODE osq-m)/uptycs_tags"; check before
  want_status "$CFG4" FAIL; want_text "node kube-masternode-qa: missing tag b=2 (the chart sends it)"; want_no_text "node kube-workernode-qa: missing"
}
t "[tags] a chart tag missing on one node -> FAIL naming the node" "cat uptycs_tags on each node" test_tags_missing

# Situation: the chart sends NO tags and a node still has another old tag (not the known team=red). Expect: FAIL
# "left over" – removing tags must clean the node; only the known QA case team=red is KNOWN.
test_tags_stale_unknown() {
  echo "env=old" > "$(NODE osq-w)/uptycs_tags"; rm -f "$(NODE osq-m)/uptycs_tags"; check before
  want_status "$CFG4" FAIL; want_text "node kube-workernode-qa: extra tag env=old (the chart does not send it – left over from an earlier setting)"
}
t "[tags] chart sends no tags, a node keeps an old tag (not the known one) -> FAIL 'left over'" "cat uptycs_tags" test_tags_stale_unknown

# Situation: the known tags swapped between the nodes (worker team=blue, master team=red). Expect: FAIL – a known
# entry names node AND tag, so the same tag on another node is new.
test_tags_swapped() { echo team=blue > "$(NODE osq-w)/uptycs_tags"; echo team=red > "$(NODE osq-m)/uptycs_tags"; check before; want_rc 1; want_status "$CFG4" FAIL; }
t "[tags] known old tags on the wrong nodes (worker team=blue, master team=red) -> FAIL (known = node + tag)" "cat uptycs_tags" test_tags_swapped

# Situation: a node has the KNOWN old tag team=red AND a new wrong tag. Expect: FAIL – the known tag must not hide the new one.
test_tags_known_plus_new() { printf 'team=red\nenv=old\n' > "$(NODE osq-w)/uptycs_tags"; check before; want_rc 1; want_status "$CFG4" FAIL; want_text "extra tag env=old"; }
t "[tags] known old tag team=red AND a new wrong tag on one node -> FAIL (the known one does not hide the new one)" "cat uptycs_tags" test_tags_known_plus_new

# Situation: no tags in the chart, no tag file on the nodes. Expect: PASS.
test_tags_none() { for p in osq-w osq-m; do rm -f "$(NODE $p)/uptycs_tags"; done; check before; want_status "$CFG4" PASS; }
t "[tags] no tags in the chart and none on the nodes -> PASS" "cat uptycs_tags" test_tags_none

# ================================================================ ENROLLED ===

# Situation: Uptycs rejects a node's requests inside the window (401). Expect: FAIL "REJECTED" at once (no waiting).
test_rejected() {
  resp osq-w 200 log 401; check before; want_rc 1; want_status "$ENR1" FAIL
  want_text "node kube-workernode-qa: Uptycs REJECTED requests"; want_text "Status: 401"
}
t "[enrolled] a 401 from Uptycs inside the window -> FAIL REJECTED, node named" \
  "kubectl exec -n uptycs <pod> -- tail -n 2000 <worker.log> | grep 'Status: [^2]'" test_rejected

# Situation: a 401 BEFORE the window, accepted data inside it. Expect: PASS (an old, solved problem is not counted).
test_old_reject() { resp osq-w 5000 log 401; check before; want_status "$ENR1" PASS; }
t "[enrolled] a 401 before the window, 200s inside it -> PASS (old problem ignored)" "AGENT_WINDOW=900" test_old_reject

# Situation: a failed enrollment line inside the window. Expect: FAIL.
test_failed_enroll() { osq_log osq-m 100 E "tls_enroll.cpp:108] Failed enrollment request to https://alphacentauri.uptycs.net/agent/enroll"; check before; want_status "$ENR1" FAIL; want_text "Failed enrollment"; }
t "[enrolled] 'Failed enrollment' in the window -> FAIL" "grep -i 'failed enrol' <worker.log>" test_failed_enroll

# Situation: a node sends nothing in the window (only old 200s). Expect: FAIL after the wait – a Running pod is not enough.
test_silent() {
  drop_osq "Status: 200"; resp osq-w 5000 log 200; resp osq-m 300 log 200; check before; want_rc 1; want_status "$ENR1" FAIL
  want_text "node kube-workernode-qa: no data accepted by Uptycs"; want_no_text "node kube-masternode-qa: no data"
}
t "[enrolled] one node sends nothing in the window -> FAIL naming only that node" "grep 'Status: 200' <worker.log> | tail" test_silent

# Situation: a pod restarted INSIDE the window (after an upgrade) and shows no new enrollment. Expect: FAIL – data
# from before the restart does not count.
test_restart_no_enroll() {
  jq --arg t "$(isot $((NOW - 400)))" '(.items[] | select(.metadata.name == "osq-w") | .status.containerStatuses[0].state.running.startedAt) = $t' \
     "$W/api/pods.json" > "$W/x" && mv "$W/x" "$W/api/pods.json"
  check before; want_status "$ENR1" FAIL; want_text "node kube-workernode-qa: the pod started"; want_text "no successful enrollment (/agent/enroll 200) since then"
}
t "[enrolled-restart] pod restarted inside the window, no new /agent/enroll 200 -> FAIL" \
  "kubectl get pod <pod> -o jsonpath='{.status.containerStatuses[0].state.running.startedAt}'" test_restart_no_enroll

# Situation: restarted inside the window AND re-enrolled. Expect: PASS, says "re-enrolled after the restart".
test_restart_enrolled() {
  jq --arg t "$(isot $((NOW - 400)))" '(.items[] | select(.metadata.name == "osq-w") | .status.containerStatuses[0].state.running.startedAt) = $t' \
     "$W/api/pods.json" > "$W/x" && mv "$W/x" "$W/api/pods.json"
  resp osq-w 390 enroll 200; resp osq-w 380 config 200; check before; want_status "$ENR1" PASS; want_text "re-enrolled after the restart (1 x /agent/enroll 200)"
}
t "[enrolled-restart] pod restarted inside the window and re-enrolled -> PASS 're-enrolled'" "grep '/agent/enroll' <worker.log>" test_restart_enrolled

# Situation: pod NOT restarted (Helm did not change the pod template) – no enroll line in the window. Expect: PASS on
# accepted data alone (demanding a new enrollment would fail for nothing).
test_no_restart() { check before; want_status "$ENR1" PASS; want_no_text "re-enrolled"; }
t "[enrolled-restart] pod not restarted, no enroll line in the window, data accepted -> PASS" "AGENT_SINCE=<upgrade time>" test_no_restart

# Situation: AGENT_SINCE (the upgrade time) given: data only before it. Expect: FAIL – the window starts at AGENT_SINCE.
test_since() {
  drop_osq "Status: 200"; resp osq-w 600 log 200; resp osq-m 600 log 200; resp osq-w 600 config 200; resp osq-m 600 config 200
  AGENT_SINCE=$(isot $((NOW - 300))) check after-upgrade; want_status "$ENR1" FAIL after-upgrade
  make_world; AGENT_SINCE=$(isot $((NOW - 300))) check after-upgrade; want_status "$ENR1" PASS after-upgrade
}
t "[enrolled] AGENT_SINCE = upgrade time: data only before it -> FAIL; data after it -> PASS" \
  "AGENT_SINCE=2026-12-22T08:00:00Z ci/scripts/cluster-agents.sh after-upgrade" test_since

# Situation: no data yet, but it arrives while the check waits. Expect: PASS after a retry (not a failure).
test_retry() {
  drop_osq "Status: 200"; resp osq-m 100 log 200; resp osq-m 100 config 200; finalize   # osq-w: nothing accepted yet
  ( sleep 3; for u in log config; do printf '%s%s.000000 1 tls.cpp:338] TLS/HTTPS POST response from URI: https://alphacentauri.uptycs.net/agent/%s. Status: 200. Content size: 2\n' I "$(glogt "$(date -u +%s)")" "$u"; done \
      >> "$W/api/fs/osq-w/host/opt/uptycs/osquery/logs/osqueryd.worker.log" ) &
  OUT=$(AGENT_WAIT=30 AGENT_POLL=2 "$CHECK" before 2>&1); RC=$?; wait
  want_status "$ENR1" PASS; want_text "not shown yet (round 1) – retrying"
}
t "[retry] data arrives while waiting -> retried, then PASS" "AGENT_WAIT=300 ci/scripts/cluster-agents.sh after-upgrade" test_retry

# Situation: kubequery's data is rejected (403) / nothing accepted. Expect: FAIL each.
test_kq_enrolled() {
  pod_log kq-1 30 'time="x" level=error msg="failed to log to url: https://alphacentauri.uptycs.net/agent/kubequery/log and recevied response code: 403"'
  check before; want_rc 1; want_status "$KQE" FAIL; want_text "response code: 403"
  make_world; drop_pod kq-1 "response code"; check before; want_status "$KQE" FAIL; want_text "no data accepted by Uptycs"
}
t "[kubequery] data rejected (403) / nothing accepted -> FAIL" "kubectl logs -n kubequery <pod> | grep 'response code'" test_kq_enrolled

# ================================================================= FEATURE ===

# Situation: no settings from Uptycs for longer than 2 x config_refresh. Expect: UNPROVEN (skipped), NOT failed;
# a rejected settings request: FAIL.
test_settings() {
  drop_osq "agent/config"; check before; want_rc 0; want_status "$FEA1" UNPROVEN; want_case "$FEA1" skip
  make_world; resp osq-w 50 config 500; check before; want_rc 1; want_status "$FEA1" FAIL; want_text "the last settings request was REJECTED"
}
t "[feature] no settings for 2 x config_refresh -> UNPROVEN (skipped, not failed); rejected settings request -> FAIL" \
  "grep '/agent/config' <worker.log> | tail -3" test_settings

# Situation: settings WERE received, but last 50 min ago (config_refresh=900 -> due within 2 x 900 + 60 s = 31 min).
# Expect: UNPROVEN on that node – an old settings fetch does not prove the agent still gets settings.
test_settings_old() {
  drop_osq "agent/config"; resp osq-w 3000 config 200; resp osq-m 100 config 200; check before; want_rc 0
  want_status "$FEA1" UNPROVEN; want_text "kube-workernode-qa"
}
t "[feature] settings last received 50 min ago (> 2 x config_refresh) -> UNPROVEN, not PASS" "grep '/agent/config' <worker.log> | tail -1" test_settings_old

# Situation: events switched off by Uptycs on both nodes / switched on but no batch for 30 min. Expect: OFF / UNPROVEN.
test_events() {
  for p in osq-w osq-m; do sed -i 's/^--disable_events=false/--disable_events=true/' "$(NODE $p)/osquery.flags"; done
  check before; want_status "$FEA2" OFF
  make_world; drop_osq "Processed"; check before; want_status "$FEA2" UNPROVEN; want_rc 0
}
t "[feature] events switched off -> OFF; on but no batch in 30 min -> UNPROVEN (not failed)" "grep 'Processed' <worker.log>" test_events

# Situation: kubequery's flags file differs from its ConfigMap / cannot be read. Expect: FAIL with the key names.
test_kq_flags() {
  sed -i 's/^--cloud_provider=.*/--cloud_provider=EKS/' "$W/api/fs/kq-1/opt/uptycs/etc/kubequery.flags"; check before
  want_status "$KQC1" FAIL; want_text "chart:"; want_text "--cloud_provider=Unmanaged"; want_text "--cloud_provider=EKS"
  make_world; rm "$W/api/fs/kq-1/opt/uptycs/etc/kubequery.flags"; check before; want_status "$KQC1" FAIL; want_text "cannot read"
}
t "[kubequery] flags file differs from the ConfigMap (shown chart vs pod) / missing -> FAIL" \
  "kubectl exec -n kubequery <pod> -- cat /opt/uptycs/etc/kubequery.flags" test_kq_flags

# Situation: kubequery's CA file (named by --tls_server_certs) missing. Expect: FAIL.
test_kq_ca() { rm "$W/api/fs/kq-1/opt/uptycs/etc/nginx/ca.crt"; check before; want_status "$KQC2" FAIL; }
t "[kubequery] the CA file named by --tls_server_certs missing -> FAIL" "kubectl exec -n kubequery <pod> -- ls -l /opt/uptycs/etc/nginx/ca.crt" test_kq_ca

# Situation: admission controller on, but one webhook service has no ready endpoint / no webhook at all; switched off.
# Expect: FAIL naming the service / FAIL / OFF.
test_webhook() {
  echo '{"subsets":[]}' > "$W/api/endpoints-kubequery-kubequery-webhook.json"; check before; want_status "$KQW" FAIL; want_text "without a ready endpoint: kubequery-webhook"
  make_world; echo '{"items":[]}' > "$W/api/webhooks.json"; check before; want_status "$KQW" FAIL
  make_world; sed -i 's/^--disable_image_admission_controller=false/--disable_image_admission_controller=true/' "$W/api/fs/kq-1/opt/uptycs/etc/kubequery.flags"
  jq --arg f "$(cat "$W/api/fs/kq-1/opt/uptycs/etc/kubequery.flags")" '.data["kubequery.flags"] = $f' "$W/api/cm-kubequery-kubequery-config.json" > "$W/x" && mv "$W/x" "$W/api/cm-kubequery-kubequery-config.json"
  check before; want_status "$KQW" OFF
}
t "[webhook] admission on: service without endpoint / no webhook -> FAIL; switched off -> OFF" "kubectl get endpoints -n kubequery" test_webhook

# ============================================================== GATEKEEPER ===

set_kq_flag() {   # set_kq_flag <name> <value>: in the ConfigMap AND the pod file (they stay equal)
  local f="$W/api/fs/kq-1/opt/uptycs/etc/kubequery.flags"; sed -i "s/^--$1=.*/--$1=$2/" "$f"
  jq --arg f "$(cat "$f")" '.data["kubequery.flags"] = $f' "$W/api/cm-kubequery-kubequery-config.json" > "$W/x" && mv "$W/x" "$W/api/cm-kubequery-kubequery-config.json"
}
# Situation: Gatekeeper controller switched off. Expect: (1)-(4) all OFF – nothing PASSes for a feature that is off.
test_gk_off() { set_kq_flag disable_gatekeeper_controller true; drop_pod kq-1 "Failed to watch"; check before
  for c in "$GK1" "$GK2" "$GK3" "$GK4"; do want_status "$c" OFF; done; }
t "[gatekeeper] controller switched off -> (1)-(4) OFF" "grep disable_gatekeeper_controller <kubequery.flags>" test_gk_off

# Situation: on + installed + no watch errors. Expect: (1)-(4) PASS.
test_gk_ok() { echo constrainttemplates.templates.gatekeeper.sh >> "$W/api/crds"; drop_pod kq-1 "Failed to watch"; check before
  for c in "$GK1" "$GK2" "$GK3" "$GK4"; do want_status "$c" PASS; done; }
t "[gatekeeper] on, installed, no watch errors -> (1)-(4) PASS" "kubectl get crd constrainttemplates.templates.gatekeeper.sh" test_gk_ok

# Situation: on + installed, but the controller keeps failing to watch it. Expect: (3) and (4) FAIL – being installed is not enough.
test_gk_errors() { no_known; echo constrainttemplates.templates.gatekeeper.sh >> "$W/api/crds"; check before; want_rc 1
  want_status "$GK2" PASS; want_status "$GK3" FAIL; want_status "$GK4" FAIL; want_text "templates.gatekeeper.sh/v1/constrainttemplates (3 times)"; }
t "[gatekeeper] on and installed but repeated watch errors -> (3) and (4) FAIL" "kubectl logs -n kubequery <pod> | grep 'Failed to watch'" test_gk_errors

# Situation: ONE watch error only (a blip). Expect: (4) PASS – only repeated errors count.
test_gk_one_error() { echo constrainttemplates.templates.gatekeeper.sh >> "$W/api/crds"; drop_pod kq-1 "Failed to watch"
  pod_log kq-1 100 'E1222 07:54:01.895914       1 reflector.go:200] "Failed to watch" err="failed to list templates.gatekeeper.sh/v1, Resource=constrainttemplates: timeout"'
  check before; want_status "$GK4" PASS; }
t "[gatekeeper] a single watch error -> (4) PASS (only repeated errors count)" "kubectl logs ... | grep -c 'Failed to watch'" test_gk_one_error

# Situation: repeated watch errors for another resource. Expect: the 'other resources' check FAILs.
test_other_watch() {
  for a in 300 200; do pod_log kq-1 "$a" 'E1222 07:54:01.895914       1 reflector.go:200] "Failed to watch" err="failed to list apps/v1, Resource=deployments: forbidden"'; done
  check before; want_status "$KQX" FAIL; want_text "apps/v1/deployments (2 times)"
}
t "[watch] repeated watch errors for another resource -> FAIL (other resources)" "kubectl logs ... | grep 'Failed to watch'" test_other_watch

# ================================================================= BASELINE ===

# Situation: after the upgrade the cluster is exactly as before (incl. an unknown problem seen before). Expect: that
# problem is KNOWN ("exactly the same before"), exit 0 – the chart under test is not blamed for it.
test_same_as_before() {
  no_known; check before; cp "$(RES before)" "$W/before.json"
  AGENT_BASELINE="$W/before.json" check after-upgrade; want_rc 0; want_status "$CFG3" KNOWN after-upgrade
  want_text "exactly the same before the upgrade"
}
t "[baseline] a problem seen identically before the upgrade -> KNOWN after it (exit 0)" \
  "AGENT_BASELINE=ci-results/cluster/agents-before.json ci/scripts/cluster-agents.sh after-upgrade" test_same_as_before

# Situation: a problem only AFTER the upgrade. Expect: FAIL (the chart under test caused it).
test_new_after() {
  check before; cp "$(RES before)" "$W/before.json"
  sed -i 's/^--tls_hostname=.*/--tls_hostname=broken.example/' "$(NODE osq-w)/osquery.flags"
  AGENT_BASELINE="$W/before.json" check after-upgrade; want_rc 1; want_status "$CFG1" FAIL after-upgrade
}
t "[baseline] a problem that appears only after the upgrade -> FAIL" "compare agents-before.json and agents-after-upgrade.json" test_new_after

# Situation: same check failed before, but now with ANOTHER problem. Expect: FAIL (not hidden as KNOWN).
test_changed_problem() {
  no_known; check before; cp "$(RES before)" "$W/before.json"
  pod_log osq-w 50 "cp: can't stat '/host/opt/uptycs/osquery/etc/lenses/': Not a directory"
  AGENT_BASELINE="$W/before.json" check after-upgrade; want_rc 1; want_status "$CFG3" FAIL after-upgrade
}
t "[baseline] same check, a DIFFERENT problem after the upgrade -> FAIL (not KNOWN)" "jq .checks agents-*.json" test_changed_problem

# Situation: failed before, passes after. Expect: FIXED? (pass + note for a person).
test_fixed() {
  no_known; check before; cp "$(RES before)" "$W/before.json"; repair_qa
  AGENT_BASELINE="$W/before.json" check after-rollback; want_status "$CFG3" "FIXED?" after-rollback; want_case "$CFG3" pass after-rollback
  want_text "a person confirms the fix"
}
t "[baseline] failed before, passes now -> FIXED? (pass, a person confirms)" "jq .checks agents-*.json" test_fixed

# Situation: settings rejected (500) before the upgrade and again after it (a NEW log line, other time). Expect: KNOWN
# after the upgrade – the problem text holds node + status, not the log time, so the same problem is recognised.
test_same_problem_new_time() {
  resp osq-w 50 config 500; check before; cp "$(RES before)" "$TMPROOT/before-$$.json"; want_status "$FEA1" FAIL
  make_world; resp osq-w 20 config 500
  AGENT_BASELINE="$TMPROOT/before-$$.json" check after-upgrade; want_status "$FEA1" KNOWN after-upgrade
  jq -e '.checks[] | select(.name | contains("settings received")) | .sig == "node kube-workernode-qa: settings REJECTED (Status 500)"' "$(RES after-upgrade)" >/dev/null \
    || fail_if "problem text must be 'node kube-workernode-qa: settings REJECTED (Status 500)' (no log time)"
}
t "[baseline] same problem, new log line with another time after the upgrade -> KNOWN (problem text has no log time)" \
  "jq '.checks[].sig' ci-results/cluster/agents-*.json" test_same_problem_new_time

# =================================================================== SAFETY ===

# Situation: any run (here with problems, so details are printed). Expect: the planted enroll secret and CA content
# never appear in output, JUnit or results; secret files are only measured (wc -c), compared (cmp -s) or listed.
test_secrets_never_shown() {
  no_known; echo "other" > "$(NODE osq-w)/uptycs.secret"; check before
  ! grep -rqF "$SECRET_VALUE" - "$W/res" <<<"$OUT" || fail_if "the enroll secret value appeared in the output or results"
  ! grep -rqF "$CA_TEXT" - "$W/res" <<<"$OUT" || fail_if "the CA content appeared in the output or results"
  local bad; bad=$(grep -iE -- '-- (cat|head|tail) [^ ]*secret' "$W/api/calls.log")
  [ -z "$bad" ] || fail_if "a secret file was read: $bad"
  ! grep -qE ' get (secret|secrets)( |$)' "$W/api/calls.log" || fail_if "a Secret object was read"
}
t "[safety] secrets: planted secret + CA content never shown; secret files never cat/tail'ed; no Secret object read" \
  "cat \$FAKE_CLUSTER_DIR/calls.log after a test run" test_secrets_never_shown

# Situation: a rejected request whose log line carries secret-looking values. Expect: masked in output and results.
test_mask() {
  resp osq-w 100 "log?node_key=abcdef123456&x=1" 401
  osq_log osq-w 90 E "tls_enroll.cpp:1] Failed enrollment: enroll_secret=topsecret123 token: tok-999 key Bearer abc.def.ghi QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVphYmNkZWZnaGlqa2xtbm9w"
  check before; want_status "$ENR1" FAIL
  for s in topsecret123 tok-999 abc.def.ghi QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVph abcdef123456; do
    ! grep -rqF "$s" - "$W/res" <<<"$OUT" || fail_if "not masked: $s"; done
  want_text "****MASKED****"
  # a long PATH is not mistaken for key material (else the known problem QA-1 would no longer be recognised)
  jq -e '.checks[] | select(.name | contains("start script")) | .sig | contains("can'"'"'t stat '"'"'/host/opt/uptycs/osquery/etc/compliance/'"'"'")' "$(RES)" >/dev/null \
    || fail_if "the long path /host/opt/uptycs/osquery/etc/compliance/ was masked (it is not a secret)"
}
t "[safety] secret-looking values in log lines (key=, token:, Bearer, long base64) -> ****MASKED**** everywhere" \
  "ci/scripts/cluster-agents.sh before | grep MASKED" test_mask

# Situation: any run. Expect: only reading calls (get / logs / exec of cat, head, tail, wc, ls, cmp); the fake refuses
# anything else with exit 99, and every kubectl call carries the request timeout.
test_read_only() {
  check before; want_rc 0
  local bad; bad=$(grep -vE '^kubectl --request-timeout=10s (version -o json|get (daemonsets,deployments -A|pods -n [a-z-]+ -l [^ ]+|configmap [a-z.-]+ -n [a-z-]+|validatingwebhookconfigurations|endpoints [a-z.-]+ -n [a-z-]+) -o json|get crd [a-z.-]+ -o name|logs -n [a-z-]+ [a-z0-9-]+ -c [a-z-]+ .*|exec -n [a-z-]+ [a-z0-9-]+ -c [a-z-]+ -- (cat|tail -n [0-9]+|wc -c|ls -1|cmp -s) .*)$' "$W/api/calls.log")
  [ -z "$bad" ] || fail_if "calls that are not plain reads: $(head -3 <<<"$bad" | paste -sd'|' -)"
}
t "[read-only] any run -> only get / logs / exec of reading commands, each with the request timeout" "cat \$FAKE_CLUSTER_DIR/calls.log" test_read_only

# ==================================================================== EDGES ===

# Situation: API unreachable. Expect: exit 3 (not a chart problem), one failed case, nothing else claimed.
test_api_down() { touch "$W/api/down"; check before; want_rc 3; want_text "nothing checked"; [ "$(counts)" = "1 1 0" ] || fail_if "JUnit: expected 1 failed case, got $(counts)"; }
t "[api] cluster API unreachable -> exit 3, one failed case, nothing else claimed" "kubectl version" test_api_down

# Situation: a release has no workload / no pods. Expect: FAIL (not a crash, not a silent pass).
test_no_workload() {
  jq '.items |= map(select(.kind != "Deployment"))' "$W/api/workloads.json" > "$W/x" && mv "$W/x" "$W/api/workloads.json"
  check before; want_rc 1; want_status "$KQC1" FAIL; want_status "$KQE" FAIL; want_text "no DaemonSet / Deployment of release default/kubequery"
  make_world; jq '.items |= map(select(.metadata.namespace != "uptycs"))' "$W/api/pods.json" > "$W/x" && mv "$W/x" "$W/api/pods.json"
  check before; want_rc 1; want_status "$CFG1" FAIL; want_text "no pod found"
}
t "[edge] release without workload / without pods -> FAIL (named), no crash" "kubectl get daemonsets,deployments -A" test_no_workload

# Situation: AGENT_RELEASES=default/kubequery. Expect: only kubequery's checks.
test_one_release() { AGENT_RELEASES=default/kubequery check before; want_no_text "osquery:"; want_status "$KQE" PASS; want_status "$ENR1" missing; }
t "[edge] AGENT_RELEASES=default/kubequery -> only kubequery checked" "AGENT_RELEASES=default/kubequery ci/scripts/cluster-agents.sh before" test_one_release

# Situation: 1 January 00:05, log lines from 31 December (osquery's log has no year), incl. an old 401 from 20:05.
# Expect: read as last year -> recent lines in the window, the old 401 outside it -> PASS (read with this year, every
# 31 Dec line would lie in the future and the old 401 would count -> FAIL).
test_new_year() {
  local ny; ny=$(date -u -d "$(date -u +%Y)-01-01T00:05:00Z" +%s 2>/dev/null || date -u -D %Y-%m-%dT%H:%M:%SZ -d "$(date -u +%Y)-01-01T00:05:00Z" +%s)
  WORLD_NOW=$ny make_world
  resp osq-w $((4 * 3600)) log 401   # 31 Dec 20:05, long before the 15-min window: must stay outside it (as the future it would count)
  AGENT_NOW=$ny check before
  want_status "$ENR1" PASS
}
t "[edge] New Year: lines dated 31 Dec read on 1 Jan -> last year, inside the window -> PASS" "AGENT_NOW=<1 Jan> ..." test_new_year

# Situation: usage errors. Expect: exit 2 and no cluster call.
test_usage() {
  check; want_rc 2; check sometime; want_rc 2
  AGENT_SINCE=yesterday check before; want_rc 2; want_text "AGENT_SINCE must look like"
  AGENT_RELEASES=default/other check before; want_rc 2
  AGENT_WAIT=0 check before; want_rc 2
  echo '{}' > "$W/bad.json"; AGENT_BASELINE="$W/bad.json" check after-upgrade; want_rc 2; want_text "not a results file"
  printf 'issues:\n  - id: X\n' > "$W/k.yaml"; KNOWN_ISSUES="$W/k.yaml" check before; want_rc 2; want_text "KNOWN_ISSUES"
  [ ! -s "$W/api/calls.log" ] || fail_if "a usage error must not call the cluster"
}
t "[usage] no/unknown phase, bad AGENT_SINCE / release / wait / baseline / known list -> exit 2, no cluster call" \
  "ci/scripts/cluster-agents.sh sometime" test_usage

# Situation: JUNIT_FILE / AGENT_RESULTS in new folders. Expect: written there.
test_paths() { JUNIT_FILE="$W/x/j.xml" AGENT_RESULTS="$W/y/r.json" check before; [ -f "$W/x/j.xml" ] && [ -f "$W/y/r.json" ] || fail_if "JUNIT_FILE / AGENT_RESULTS not honoured"; }
t "[usage] JUNIT_FILE / AGENT_RESULTS in new folders -> written there" "JUNIT_FILE=... AGENT_RESULTS=..." test_paths

# Situation: the ONLY problem is BLOCKED (Gatekeeper switched on, not installed, no watch errors yet), no known list.
# Expect: exit 1 – BLOCKED is a failure, not a warning.
test_only_blocked() {
  no_known; repair_qa; sed -i '/gatekeeper/d' "$W/api/crds"; check before; want_rc 1
  want_status "$GK2" BLOCKED; want_status "$GK3" BLOCKED; want_status "$GK4" PASS; want_text "2 check(s) FAILED / BLOCKED"
}
t "[known] only problem: Gatekeeper BLOCKED (nothing else failing) -> exit 1 (BLOCKED is a failure, not a warning)" \
  "kubectl get crd constrainttemplates.templates.gatekeeper.sh" test_only_blocked

# Situation: the real known-issues file. Expect: every entry has id, check, match, note, found – and each check text
# matches a real check name of this script (a renamed check would silently stop matching).
test_known_file() {
  yq -o json '.issues' "$KNOWN_REAL" | jq -e 'all(.[]; .id and .check and .match and .note and .found)' >/dev/null || fail_if "an entry misses id/check/match/note/found"
  check before; local c; for c in $(yq -r '.issues[].check | @base64' "$KNOWN_REAL"); do
    c=$(base64 -d <<<"$c"); [ "$(status "$c")" != missing ] || fail_if "known issue check '$c' matches no check name"; done
}
t "[known] ci/cluster/known-qa-issues.yaml: complete entries, each 'check' matches a real check" "yq . ci/cluster/known-qa-issues.yaml" test_known_file

# ================================================================= SUMMARY ===
echo
echo "Cluster-agents tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
