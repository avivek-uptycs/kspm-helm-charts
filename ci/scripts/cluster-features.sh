#!/usr/bin/env bash
# =============================================================================
# cluster-features.sh – the customer's OPTIONS on a real cluster: both charts installed the way customers configure
# them, on throwaway kind clusters. Never the QA cluster.
#
# Why: fresh-install.sh and upgrade-matrix.sh install with almost only default values. Unit tests prove the YAML of
# every option; this script proves that Kubernetes and the RUNNING agents do what the option promises.
#
# Three groups (CF_GROUPS), each on its own cluster (namespace: 1 node, the others 2), independent of each other:
#   namespace   customer installs each chart into an own namespace, Protect + both admission webhooks on
#                 agents run there, nothing lands in the charts' default namespaces, kubequery's rights work there
#                 webhook certificate: the CA in the webhook signed it, it is valid for the Service's name, the key fits,
#                 valid for > 30 days – after the install AND after a helm upgrade (each upgrade makes a new one)
#                 new CA + enroll secret with helm upgrade: does the running agent get them? and after a pod restart?
#                 both charts in ONE namespace · the enroll secret is not in kubequery's log
#   options     own CA secret (createNginxSecret=false): pods wait for it, then run and use it; helm uninstall keeps it
#                 pull secret, priority class, tolerations (tainted node), affinity, pod annotations, host network,
#                 good probes, labels / annotations on the live objects, kubequery's flags file (agentless, EKS audit
#                 log, compliance tag, cloud provider)
#                 recovery: pod deleted, node restarted -> the agents come back on their own
#   failures    wrong CA -> kubequery says so in its log, and recovers when the CA is corrected
#                 failing liveness probe -> Kubernetes restarts the container (kubequery, osquery)
#                 tainted node without a toleration -> no osquery there; taint removed -> osquery arrives
#                 Protect image + protectInspector.enabled -> the sidecar runs next to osquery
#
# Result per check: PASS · FAIL · OPEN (the chart behaves like this today; whether it is intended is a question for the
# chart owners, ci/DECISIONS.md "Cluster feature tests" – a skipped test, becomes PASS by itself when it changes) ·
# SKIP (cannot be checked on this machine) · INCOMPLETE (no cluster / not reachable – not the chart's fault).
# On a cgroup v1 host (the Jenkins agent) kind cannot remove a pod osquery ran in (ci/DECISIONS.md, Jenkins #46-#55):
# checks that replace an osquery pod are SKIPped there.
#
# Fake values only (lib/kind.sh): the agents cannot enroll – real enrollment is cluster-agents.sh on the QA cluster.
# Images (C1b): every render is checked with image-gate.sh before a cluster is made; refused -> exit 3, nothing installed.
#
# Runs on the machine itself (Docker for kind), NOT inside the tool image; helm/kubectl come from the tool image,
# openssl from the kind node.
# Usage (from the repo root):   ci/scripts/cluster-features.sh
# Environment: CF_GROUPS ("namespace options failures") · CF_JOBS (1) clusters at the same time – 2 or 3 need a
#   higher inotify limit (fs.inotify.max_user_instances 128 is enough for about 3 kind nodes) ·
#   CF_K8S (1.30) · CF_WAIT (180 s) for pods · CF_FOLLOW (120 s) for a changed secret to arrive · CF_POLL (4 s) ·
#   CF_PRELOAD=1 copy the images from this machine into the nodes (a laptop whose containers have no DNS) ·
#   KIND_PRELOAD=1 the same through lib/kind.sh, a download problem is then INCOMPLETE (Helm-regression) ·
#   CF_PROTECT_IMAGE · KIND_KEEP=1 keep the clusters · TOOL_IMAGE · DOCKER_RUN_ARGS · RUN_ID ·
#   CF_WORK (.cluster-features, deleted at the end) · RESULTS_DIR (ci-results): junit-cluster-features.xml +
#   cluster-features.txt
# Exit codes: 0 nothing failed (OPEN / SKIP are shown, not counted) · 1 a check failed ·
#             2 usage, or preflight failed (no cluster made) · 3 nothing failed, but something is INCOMPLETE / refused
# =============================================================================
set -uo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/junit.sh
. "$DIR/lib/junit.sh"
# shellcheck source=lib/kind.sh
. "$DIR/lib/kind.sh"
[ $# -eq 0 ] || { sed -n '/^# Usage/,/^# Environment/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
for c in k8sosquery kubequery; do [ -f "charts/$c/Chart.yaml" ] || { echo "ERROR: charts/$c/Chart.yaml not found: run from the repo root" >&2; exit 2; }; done

GROUPS_=${CF_GROUPS:-namespace options failures}; JOBS=${CF_JOBS:-1}; K8S=${CF_K8S:-1.30}
WAIT=${CF_WAIT:-180}; FOLLOW=${CF_FOLLOW:-120}; POLL=${CF_POLL:-4}; PRELOAD=${CF_PRELOAD:-0}
PROTECT_IMAGE=${CF_PROTECT_IMAGE:-uptycs/k8sosquery:5.23.1.31-Uptycs-Protect-202611250834}
WORK=${CF_WORK:-$PWD/.cluster-features}
TOOL_IMAGE=${TOOL_IMAGE:-bparekhuptycs/kspm:helm-ci-tools-1.1}; DOCKER=${DOCKER:-docker}
RESULTS_DIR=${RESULTS_DIR:-ci-results}
RUN_ID=${RUN_ID:-$([ -n "${BUILD_NUMBER:-}" ] && echo "b$BUILD_NUMBER" || echo "l$$")}
RUN_ID=$(printf '%s' "$RUN_ID" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | cut -c1-20)
PREFIX=helm-cf-$RUN_ID
[ -n "${GROUPS_// /}" ] || { echo "ERROR: CF_GROUPS is empty" >&2; exit 2; }
for g in $GROUPS_; do case $g in namespace|options|failures) ;; *) echo "ERROR: CF_GROUPS: unknown group '$g' (known: namespace options failures)" >&2; exit 2 ;; esac; done
[[ "$JOBS" =~ ^[1-3]$ ]] || { echo "ERROR: CF_JOBS must be 1-3, got '$JOBS'" >&2; exit 2; }
for v in WAIT FOLLOW POLL; do [[ "${!v}" =~ ^[0-9]+$ ]] || { echo "ERROR: CF_$v must be a number of seconds, got '${!v}'" >&2; exit 2; }; done
kind_node_image "$K8S" >/dev/null || { echo "ERROR: CF_K8S: unknown Kubernetes version '$K8S' (known: 1.29 1.30 1.33)" >&2; exit 2; }
case $WORK in "$PWD"/*) ;; *) echo "ERROR: CF_WORK must be under the repo ($PWD): Docker mounts only that" >&2; exit 2 ;; esac

say() { echo "[$(date +%H:%M:%S)] ${G:+$G: }$*"; }
G=""; US=$'\x1f'; RS=$'\x1e'
# results go to one file per group (groups may run at the same time); merged into the reports at the end
rec() { printf '%s\n' "$1$US$G$US$2$US${3//$'\n'/$RS}" >> "$WORK/results-$G"; say "$1  $2$([ "$1" = PASS ] || echo " – ${3%%$'\n'*}")"; }
pass() { rec PASS "$1" "${2:-}"; }
fail() { rec FAIL "$1" "$2"; }
open() { rec OPEN "$1" "$2"; }
skip() { rec SKIP "$1" "$2"; }
incomplete() { rec INCOMPLETE "$1" "$2"; }
# want <case> <actual> <expected> <what>: PASS when equal
want() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "$4: want '$3', got '${2:-(nothing)}'"; fi; }

CLEANED=0
cleanup_all() {
  [ "$CLEANED" = 1 ] && return; CLEANED=1
  local g; for g in $GROUPS_; do [ ! -e "$WORK/made-$g" ] || kind_delete "$PREFIX-$g"; done
  [ "${KIND_KEEP:-0}" = 1 ] || rm -rf "$WORK"
}
aborted() {
  trap '' TERM INT HUP; local p; for p in $(jobs -p); do kill "$p" 2>/dev/null; done; wait
  echo "ABORTED – deleting this run's clusters"
  junit_open "$RESULTS_DIR/junit-cluster-features.xml" cluster-features; junit_prop kubernetes "$K8S"
  junit_fail features.setup "run finished" "the run was aborted – results are incomplete"; junit_close; cleanup_all; exit 1; }
trap aborted TERM INT HUP
trap cleanup_all EXIT
rm -rf "$WORK"; mkdir -p "$WORK" "$RESULTS_DIR"; rm -f "$RESULTS_DIR/cluster-features.txt" "$RESULTS_DIR/junit-cluster-features.xml"

# ---------------------------------------------------- the customers' values ---
write_values() {
  cat > "$WORK/protect-kq.yaml" <<E
uptycsProtectDisabled: false
admissionControllerParameters: {disable_image_admission_controller: false, disable_gatekeeper_controller: false}
E
  cat > "$WORK/options-osq.yaml" <<E
commonLabels: {team: acme-sec}
commonAnnotations: {acme.io/owner: sec-team}
secrets: {createNginxSecret: false, enroll_secret: acme-osq-secret}
configmap: {data: {tags: "env/prod"}}
daemonset:
  priorityClassName: acme-high
  imagePullSecrets: acme-registry
  podAnnotations: {sidecar.istio.io/inject: "false"}
  tolerations:
  - {key: dedicated, operator: Equal, value: security, effect: NoSchedule}
  - {key: node-role.kubernetes.io/control-plane, effect: NoSchedule}
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms: [{matchExpressions: [{key: acme.io/no-osquery, operator: DoesNotExist}]}]
  containers:
    image_name: $KIND_OSQ_IMAGE
    livenessProbe: {exec: {command: [sh, -c, pgrep osqueryd]}, initialDelaySeconds: 10, periodSeconds: 5}
    readinessProbe: {exec: {command: [sh, -c, pgrep osqueryd]}, periodSeconds: 5}
E
  cat > "$WORK/options-kq.yaml" <<E
commonLabels: {team: acme-sec}
commonAnnotations: {acme.io/owner: sec-team}
secrets: {createNginxSecret: false, enroll_secret: acme-kq-secret}
isAgentless: true
complianceTag: acme-compliance
cloudProvider: EKS
uptycsCloud: acme.uptycs.invalid
auditLogDetections:
  eks: {disable_audit: false, eks_log_group: /aws/eks/acme/cluster, eks_log_stream: kube-apiserver-audit, eks_log_region: us-east-1}
deployment:
  spec:
    hostname: acme-cluster
    hostNetwork: true
    priorityClassName: acme-high
    imagePullSecrets: acme-registry
    tolerations: [{key: dedicated, operator: Equal, value: security, effect: NoSchedule}]
    containers:
      image_name: $KIND_KQ_IMAGE
      livenessProbe: {exec: {command: [cat, /proc/1/cmdline]}, initialDelaySeconds: 5, periodSeconds: 5}
E
  printf 'daemonset: {containers: {image_name: "%s"}, protectInspector: {enabled: true}}\n' "$PROTECT_IMAGE" > "$WORK/protect-osq.yaml"
  echo "this is not a certificate" > "$WORK/bad-ca.pem"
}

# ------------------------------------------------------------- helpers ---
OSQ_SEL=app.kubernetes.io/name=uptycs-osquery; KQ_SEL=app=kubequery; NODE_ETC=/opt/uptycs/osquery/etc
h()    { tool helm4 "$@" 2>&1; }
node() { "$DOCKER" exec "$WN" "$@"; }
sha()  { sha256sum | cut -c1-16; }
# pods <ns> <selector>: name|phase|deleting since|ready,..|restarts,..|node|uid|waiting reason
pods() { tool kubectl get pods -n "$1" -l "$2" -o 'jsonpath={range .items[*]}{.metadata.name}|{.status.phase}|{.metadata.deletionTimestamp}|{range .status.containerStatuses[*]}{.ready},{end}|{range .status.containerStatuses[*]}{.restartCount},{end}|{.spec.nodeName}|{.metadata.uid}|{range .status.containerStatuses[*]}{.state.waiting.reason}{end}{"\n"}{end}' 2>/dev/null; }
all_ready() { awk -F'|' -v n="$1" 'NF { t++; if ($2 != "Running" || $3 != "" || $4 == "" || $4 ~ /false/) bad = 1 } END { exit !(t == n && !bad) }' <<<"$2"; }
# ready <ns> <selector> <number of pods> [<s>]: exactly that many pods, all Running + ready; PODS = last look
ready() {
  local end=$((SECONDS + ${4:-$WAIT}))
  while :; do
    PODS=$(pods "$1" "$2"); all_ready "$3" "$PODS" && return 0
    [ "$SECONDS" -lt "$end" ] || return 1; sleep "$POLL"
  done
}
seen() { [ -n "$PODS" ] && awk -F'|' 'NF { printf "%s on %s: %s ready=%s restarts=%s %s %s; ", $1, $6, $2, $4, $5, $8, ($3 != "" ? "(being deleted)" : "") }' <<<"$PODS" || echo "no pod"; }
# until_ <seconds> <command...>: retry until it succeeds
until_() { local end=$((SECONDS + $1)); shift; until "$@"; do [ "$SECONDS" -lt "$end" ] || return 1; sleep "$POLL"; done; }
running() {   # running <case> <ns> <selector> <pods>
  if ready "$2" "$3" "$4"; then pass "$1"; else fail "$1" "want $4 pod(s) Running and ready within $WAIT s, got: $(seen)
Repro: kubectl describe pods -n $2 -l $3"; return 1; fi
}
helm_ok() {   # helm_ok <case> <helm args...>
  local name=$1 out; shift
  if out=$(h "$@"); then pass "$name"; else fail "$name" "$(grep -m1 -i error <<<"$out" || tail -2 <<<"$out")
Repro: helm $*"; return 1; fi
}
node_file() { node cat "$NODE_ETC/$1" 2>/dev/null; }
kq_file()   { tool kubectl exec -n "$1" deploy/kubequery -c uptycs-kubequery -- cat "$2" 2>/dev/null; }
node_is()   { [ "$(node_file "$1" | sha)" = "$2" ]; }
kq_is()     { [ "$(kq_file "$1" "$2" | sha)" = "$3" ]; }
KQ_CA=/opt/uptycs/etc/nginx/ca.crt; KQ_SEC=/opt/uptycs/config/enroll/enroll.secret
exists()    { [ -n "$(tool kubectl get "$@" --ignore-not-found -o name 2>/dev/null)" ]; }

# make_cluster: 2 nodes, images; 1 = INCOMPLETE recorded. V1 = 1 on a cgroup v1 host
V1WHY="kind on a cgroup v1 host cannot remove a pod osquery ran in (Jenkins #46-#55) – checked on cgroup v2 hosts (a laptop)"
make_cluster() {
  local err n i imgs="$KIND_OSQ_IMAGE $KIND_KQ_IMAGE" bad=""
  # shellcheck disable=SC2034  # KC is read by lib/kind.sh
  KC="$WORK/kubeconfig-$G"; CL="$PREFIX-$G"; WN="$CL-worker"; local nodes="control-plane worker"
  [ "$G" != namespace ] || { WN="$CL-control-plane"; nodes=control-plane; }
  # shellcheck disable=SC2086
  { printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n'; printf -- '- role: %s\n' $nodes; } > "$WORK/layout-$G.yaml"
  : > "$WORK/made-$G"
  local KIND_EXTRA_IMAGES=""
  # shellcheck disable=SC2034  # read by kind_create in lib/kind.sh
  [ "$G" != failures ] || KIND_EXTRA_IMAGES=$PROTECT_IMAGE
  if ! err=$(kind_create "$CL" "$K8S" "$WORK/layout-$G.yaml" 240); then 
    incomplete "cluster created" "the kind cluster could not be made (a problem of this machine, not the chart): $(grep -iE -m2 '^ERROR|^error|not Ready|want [0-9]+ Ready' <<<"$err" | tr '\n' ' ')
$(grep -q '^ERROR: image' <<<"$err" || echo "Often the inotify limit: $(cat /proc/sys/fs/inotify/max_user_instances 2>/dev/null || echo '?') instances here, about 3 kind nodes fit into 128 – use CF_JOBS=1")
$(head -20 <<<"$err")"; return 1; fi
  if [ "$PRELOAD" = 1 ]; then
    [ "$G" != failures ] || imgs+=" $PROTECT_IMAGE"
    for n in $nodes; do
      # shellcheck disable=SC2086
      "$DOCKER" save $imgs | "$DOCKER" exec -i "$CL-$n" ctr --namespace=k8s.io images import --digests --snapshotter=overlayfs - >/dev/null 2>&1
      for i in $imgs; do "$DOCKER" exec "$CL-$n" crictl inspecti -q "$i" >/dev/null 2>&1 || bad+="$n: $i; "; done
    done
    [ -z "$bad" ] || { incomplete "cluster created" "images not copied into the nodes: $bad"; return 1; }
  fi
  V1=""; [ "$(timeout 30 "$DOCKER" exec "$WN" stat -fc %T /sys/fs/cgroup 2>/dev/null | tail -1)" != tmpfs ] || V1=1
  pass "cluster created"
}

# webhook_cert <case> <ns>: both webhooks: the CA in the webhook configuration signed the certificate kubequery serves
webhook_cert() {
  local crt key ca svc ns port out bad=""
  crt=$(tool kubectl get secret webhook-server-tls -n "$2" -o 'jsonpath={.data.tls\.crt}' 2>/dev/null)
  key=$(tool kubectl get secret webhook-server-tls -n "$2" -o 'jsonpath={.data.tls\.key}' 2>/dev/null)
  if [ -z "$crt" ] || [ -z "$key" ]; then fail "$1" "Secret $2/webhook-server-tls has no tls.crt / tls.key"; return; fi
  for svc in kubequery-webhook kubequery-webhook-gatekeeper; do
    IFS='|' read -r ns port ca < <(tool kubectl get validatingwebhookconfiguration "$svc" -o 'jsonpath={.webhooks[0].clientConfig.service.namespace}|{.webhooks[0].clientConfig.service.port}|{.webhooks[0].clientConfig.caBundle}{"\n"}' 2>/dev/null)
    [ -n "$ca" ] || { bad+="$svc: no webhook configuration with a caBundle"$'\n'; continue; }
    [ "$ns" = "$2" ] || bad+="$svc: calls a Service in namespace '$ns', kubequery runs in '$2'"$'\n'
    [ -n "$(tool kubectl get endpoints "$svc" -n "$2" -o 'jsonpath={.subsets[*].addresses[*].ip}' 2>/dev/null)" ] || bad+="$svc: its Service has no ready pod behind it (port $port)"$'\n'
    # the API server connects to <service>.<namespace>.svc and trusts only caBundle
    # shellcheck disable=SC2016  # expanded in the node
    out=$(node sh -c 'd=$(mktemp -d); for f in "crt:$1" "key:$2" "ca:$3"; do echo "${f#*:}" | base64 -d > "$d/${f%%:*}"; done
      openssl verify -CAfile "$d/ca" -verify_hostname "$4" "$d/crt" >"$d/o" 2>&1 || echo "not trusted for $4: $(grep -m1 -i error "$d/o")"
      openssl x509 -in "$d/crt" -noout -checkend 2592000 >/dev/null 2>&1 || echo "expires within 30 days (or unreadable)"
      [ "$(openssl x509 -in "$d/crt" -noout -pubkey 2>/dev/null)" = "$(openssl pkey -in "$d/key" -pubout 2>/dev/null)" ] || echo "tls.key does not belong to tls.crt"
      echo done; rm -rf "$d"' _ "$crt" "$key" "$ca" "$svc.$2.svc" 2>&1)
    grep -qx "done" <<<"$out" || out="openssl did not run in the node: $out"
    out=$(grep -vx "done" <<<"$out"); [ -z "$out" ] || bad+="$svc: $out"$'\n'
  done
  if [ -z "$bad" ]; then pass "$1"; else fail "$1" "the API server would not trust or reach the webhook; with failurePolicy Ignore images are then silently NOT checked:
$bad"; fi
}

# ------------------------------------------------------ group: namespace ---
g_namespace() {
  local o=acme-osq k=acme-kq a b out x oca nca p0 p1 sec end
  mapfile -t a < <(kind_fake_args k8sosquery); mapfile -t b < <(kind_fake_args kubequery)
  helm_ok "own namespace: helm install k8sosquery -n $o" install osq charts/k8sosquery -n $o --create-namespace "${a[@]}" || return
  # both charts in one namespace – before kubequery is installed anywhere, so only the namespace can be the reason
  x="both charts in ONE namespace"
  if out=$(h install kq2 charts/kubequery -n $o "${b[@]}" --skip-crds --dry-run=server); then pass "$x"
  elif grep -q 'nginx-secret' <<<"$out" && grep -q 'exists and cannot be imported' <<<"$out"; then
    open "$x" "the second install is refused: both charts create a Secret named nginx-secret. Today customers need two namespaces (or createNginxSecret=false for the second chart). Intended?"
  else fail "$x" "refused for an unexpected reason: $(tail -2 <<<"$out")"; fi
  helm_ok "own namespace: helm install kubequery -n $k (Protect + webhooks on)" install kq charts/kubequery -n $k --create-namespace "${b[@]}" -f "$WORK/protect-kq.yaml" || return
  running "own namespace: osquery runs" $o $OSQ_SEL 1
  running "own namespace: kubequery runs" $k $KQ_SEL 1
  x=""; for out in uptycs kubequery; do ! exists namespace $out || x+="$out "; done
  if [ -z "$x" ]; then pass "own namespace: the charts' default namespaces are not created"; else fail "own namespace: the charts' default namespaces are not created" "namespace(s) made although the customer chose an own one: $x"; fi
  x=$(tool kubectl auth can-i list pods -A --as=system:serviceaccount:$k:kubequery-sa 2>/dev/null | tail -1)
  want "own namespace: kubequery's rights reach the ServiceAccount there" "$x" yes "may system:serviceaccount:$k:kubequery-sa list pods"
  webhook_cert "webhook certificate: trusted, right names, key fits (after install)" $k

  # a new CA and enroll secret
  oca=$(sha < "$WORK/fake-ca.pem"); nca=$(sha < "$WORK/new-ca.pem"); sec=$(printf new-secret | sha)
  if ! node_is ca.crt "$oca" || ! kq_is $k $KQ_CA "$oca"; then fail "new CA / enroll secret: helm upgrade" "the agents did not even have the FIRST CA (node $(node_file ca.crt | sha), kubequery $(kq_file $k $KQ_CA | sha), chart $oca)"; return; fi
  p0=$(pods $k $KQ_SEL | cut -d'|' -f5,7)
  out=$(h upgrade osq charts/k8sosquery -n $o --reuse-values --set-file "secrets.nginx_secret=$WORK/new-ca.pem" --set secrets.enroll_secret=new-secret) \
    && out=$(h upgrade kq charts/kubequery -n $k --reuse-values --set-file "secrets.nginx_secret=$WORK/new-ca.pem" --set secrets.enroll_secret=new-secret)
  # shellcheck disable=SC2181
  if [ $? = 0 ]; then pass "new CA / enroll secret: helm upgrade"; else fail "new CA / enroll secret: helm upgrade" "$(tail -2 <<<"$out")"; return; fi
  end=$((SECONDS + FOLLOW))   # one deadline for both agents
  if until_ "$FOLLOW" kq_is $k $KQ_CA "$nca" && until_ "$FOLLOW" kq_is $k $KQ_SEC "$sec"; then pass "new CA / enroll secret: the files in the kubequery pod change"
  else fail "new CA / enroll secret: the files in the kubequery pod change" "still the old file(s) $FOLLOW s after helm upgrade"; fi
  p1=$(pods $k $KQ_SEL | cut -d'|' -f5,7)
  if [ "$p0" != "$p1" ]; then pass "new CA / enroll secret: kubequery is restarted to use them"
  else open "new CA / enroll secret: kubequery is restarted to use them" "helm upgrade does not restart kubequery (no checksum of the Secret on the pod template): the running process keeps the old secret until someone restarts the pod. Intended?"; fi
  if until_ "$((end - SECONDS))" node_is ca.crt "$nca" && node_is uptycs.secret "$sec"; then pass "new CA / enroll secret: osquery on the node gets them"
  else open "new CA / enroll secret: osquery on the node gets them" "$FOLLOW s after helm upgrade the node still has the old CA / secret: the image copies them only when the pod starts, and the chart does not restart it. If Uptycs then uses a certificate of the new CA, osquery cannot connect until someone restarts the pods. Intended?"; fi
  webhook_cert "webhook certificate: trusted, right names, key fits (after helm upgrade)" $k
  if [ -n "$V1" ]; then skip "new CA / enroll secret: after a restart both agents have them" "$V1WHY"
  else
    tool kubectl rollout restart ds/uptycs-osquery -n $o >/dev/null 2>&1; tool kubectl rollout restart deploy/kubequery -n $k >/dev/null 2>&1
    tool kubectl rollout status ds/uptycs-osquery -n $o --timeout="${WAIT}s" >/dev/null 2>&1; tool kubectl rollout status deploy/kubequery -n $k --timeout="${WAIT}s" >/dev/null 2>&1
    x=""; until_ 30 node_is ca.crt "$nca" || x+="osquery: CA on the node; "; node_is uptycs.secret "$sec" || x+="osquery: enroll secret on the node; "
    ready $k $KQ_SEL 1 || x+="kubequery not ready: $(seen)"; kq_is $k $KQ_CA "$nca" || x+="kubequery: CA; "; kq_is $k $KQ_SEC "$sec" || x+="kubequery: enroll secret; "
    if [ -z "$x" ]; then pass "new CA / enroll secret: after a restart both agents have them"; else fail "new CA / enroll secret: after a restart both agents have them" "still old: $x"; fi
  fi
  # the agent's log is read by many people and shipped to log systems
  x="kubequery's log does not show the enroll secret"
  tool kubectl logs deploy/kubequery -n $k --tail=5000 > "$WORK/kq.log" 2>/dev/null
  if [ ! -s "$WORK/kq.log" ]; then incomplete "$x" "the log could not be read"
  elif grep -qE '__UPTYCS_ENROLL_SECRET__|new-secret' "$WORK/kq.log"; then open "$x" "image $KIND_KQ_IMAGE writes the enroll secret in plain text into its log (line 'msg=enrolling ... request='): everyone who may read pod logs can read it. A question for the kubequery owners (image, not chart)"
  else pass "$x"; fi
}

# -------------------------------------------------------- group: options ---
g_options() {
  local o=acme-osq k=acme-kq n x y f line out ca all=2
  ca=$(sha < "$WORK/new-ca.pem")
  tool kubectl create priorityclass acme-high --value=100000 >/dev/null 2>&1
  tool kubectl taint node "$WN" dedicated=security:NoSchedule >/dev/null 2>&1
  for n in $o $k; do
    tool kubectl create namespace $n >/dev/null 2>&1
    tool kubectl create secret docker-registry acme-registry -n $n --docker-server=registry.acme.invalid --docker-username=u --docker-password=p >/dev/null 2>&1
  done
  helm_ok "customer options: helm install k8sosquery" install osq charts/k8sosquery -n $o -f "$WORK/options-osq.yaml" || return
  helm_ok "customer options: helm install kubequery" install kq charts/kubequery -n $k -f "$WORK/options-kq.yaml" || return
  # own CA secret, not there yet: the pods must wait for it, not run without a CA
  sleep "$((POLL * 2))"; x=$(pods $o $OSQ_SEL)$'\n'$(pods $k $KQ_SEL)
  if [ -z "${x//[$'\n']/}" ]; then fail "own CA secret: without it the pods wait" "no pods at all"
  elif grep -q '|Running|' <<<"$x"; then fail "own CA secret: without it the pods wait" "a pod runs although the CA secret does not exist: $(grep -m1 '|Running|' <<<"$x" | cut -d'|' -f1)"
  else pass "own CA secret: without it the pods wait"; fi
  for n in $o $k; do tool kubectl create secret generic nginx-secret -n $n --from-file="ca.crt=$WORK/new-ca.pem" >/dev/null 2>&1; done
  # also proves: toleration (the worker is tainted), affinity, good probes, pull secret of a registry that is not needed
  running "tolerations + probes: osquery ready on both nodes, one of them tainted" $o $OSQ_SEL $all
  running "tolerations + probes: kubequery ready" $k $KQ_SEL 1 || return
  want "tolerations: kubequery runs on the tainted node" "$(cut -d'|' -f6 <<<"$PODS")" "$WN" "node of the kubequery pod"
  if node_is ca.crt "$ca" && kq_is $k $KQ_CA "$ca"; then pass "own CA secret: both agents use the customer's CA"
  else fail "own CA secret: both agents use the customer's CA" "node $(node_file ca.crt | sha), kubequery $(kq_file $k $KQ_CA | sha), customer's CA $ca"; fi
  y='jsonpath={.items[0].spec.priority}|{.items[0].spec.imagePullSecrets[*].name}|{.items[0].spec.hostNetwork}|{.items[0].metadata.annotations.sidecar\.istio\.io/inject}'
  want "priority class, pull secret, host network, pod annotation: on the osquery pod" "$(tool kubectl get pods -n $o -l $OSQ_SEL -o "$y" 2>/dev/null)" "100000|acme-registry|true|false" "priority|pull secret|hostNetwork|annotation"
  want "priority class, pull secret, host network: on the kubequery pod" "$(tool kubectl get pods -n $k -l $KQ_SEL -o "$y" 2>/dev/null)" "100000|acme-registry|true|" "priority|pull secret|hostNetwork|annotation"
  want "tags: on the node" "$(node_file uptycs_tags)" "env=prod" "tags file"
  # kubequery's flags as the running pod sees them
  f=$(kq_file $k /opt/uptycs/etc/kubequery.flags); x=""
  for line in --is_agentless=true --compliance_tag=acme-compliance --cloud_provider=EKS --disable_eks_audit=false \
      --eks_log_group=/aws/eks/acme/cluster --eks_log_stream=kube-apiserver-audit --eks_log_region=us-east-1 --tls_hostname=acme.uptycs.invalid; do
    grep -qxF -- "$line" <<<"$f" || x+="$line "
  done
  if [ -z "$x" ]; then pass "agentless, EKS audit log, compliance tag, cloud: in the running kubequery's flags"; else fail "agentless, EKS audit log, compliance tag, cloud: in the running kubequery's flags" "missing in /opt/uptycs/etc/kubequery.flags: $x"; fi
  # company labels / annotations on every live object Helm made (known bug #11: webhook-server-tls has none)
  x=""; y='jsonpath={range .items[*]}{.kind}/{.metadata.name} {.metadata.labels.team} {.metadata.annotations.acme\.io/owner}{"\n"}{end}'
  for n in $o $k; do
    out=$(tool kubectl get ds,deploy,cm,secret,svc,sa -n $n -l app.kubernetes.io/managed-by=Helm -o "$y" 2>/dev/null)
    [ -n "$out" ] || x+="$n: no objects found; "
    x+=$(awk '$1 != "Secret/webhook-server-tls" && !($2 == "acme-sec" && $3 == "sec-team") { printf "%s; ", $1 }' <<<"$out")
  done
  if [ -z "$x" ]; then pass "company labels / annotations: on every live object"; else fail "company labels / annotations: on every live object" "missing on: $x"; fi

  # recovery
  tool kubectl delete pod -n $k -l $KQ_SEL --wait=false >/dev/null 2>&1; sleep "$POLL"
  running "recovery: kubequery pod deleted -> a new one runs" $k $KQ_SEL 1
  if [ -n "$V1" ]; then
    skip "recovery: osquery pod deleted -> a new one runs" "$V1WHY"; skip "recovery: node restarted -> both agents run again" "$V1WHY"
  else
    y=$(pods $o $OSQ_SEL | awk -F'|' -v n="$WN" '$6 == n { print $1 }')
    tool kubectl delete pod -n $o "$y" --wait=false >/dev/null 2>&1; sleep "$POLL"
    running "recovery: osquery pod deleted -> a new one runs" $o $OSQ_SEL $all
    x="recovery: node restarted -> both agents run again"
    y=$(pods $o $OSQ_SEL | awk -F'|' -v n="$WN" '$6 == n { print $5 }')
    if ! "$DOCKER" restart -t 5 "$WN" >/dev/null 2>&1; then incomplete "$x" "the kind node could not be restarted"
    # the API still shows the pods Running until the kubelet reports: wait for the restart to be counted first
    elif ! until_ "$WAIT" restarted $o "$y"; then fail "$x" "osquery on the restarted node was not started again within $WAIT s: $(PODS=$(pods $o $OSQ_SEL); seen)"
    elif ready $o $OSQ_SEL $all && ready $k $KQ_SEL 1 && until_ 30 osqueryd_runs; then pass "$x"
    else fail "$x" "not back within $WAIT s: $(seen) osqueryd on the node: $(osqueryd_runs && echo yes || echo no)"; fi
  fi
  # uninstall leaves what belongs to the customer
  out=$(h uninstall kq -n $k); x="uninstall keeps the customer's own CA secret"
  if grep -qi error <<<"$out"; then fail "$x" "helm uninstall failed: $(tail -1 <<<"$out")"
  elif exists secret nginx-secret -n $k; then pass "$x"; else fail "$x" "Secret $k/nginx-secret (not made by the chart) is gone after helm uninstall"; fi
}
restarted()     { local r; r=$(pods "$1" $OSQ_SEL | awk -F'|' -v n="$WN" '$6 == n { print $5 }'); [ -n "$r" ] && [ "$r" != "$2" ]; }
osqueryd_runs() { node pgrep osqueryd >/dev/null 2>&1; }

# ------------------------------------------------------- group: failures ---
g_failures() {
  local o=acme-osq k=acme-kq b x out l
  mapfile -t b < <(kind_fake_args kubequery)
  # wrong CA
  helm_ok "wrong CA: helm install kubequery" install kq charts/kubequery -n $k --create-namespace "${b[@]}" --set-file "secrets.nginx_secret=$WORK/bad-ca.pem" || return
  x="wrong CA: kubequery names the problem in its log"
  if until_ "$WAIT" kq_crashed $k; then
    l=$( { tool kubectl logs deploy/kubequery -n $k --tail=200; tool kubectl logs deploy/kubequery -n $k --previous --tail=200; } 2>/dev/null)
    if grep -qiE '(panic|fatal|error).*(ca ?cert|certificate)' <<<"$l"; then pass "$x"; else fail "$x" "the pod stops, but no log line names the certificate: $(tail -2 <<<"$l")"; fi
  else fail "$x" "the CA is not a certificate, but the pod neither stops nor restarts within $WAIT s: $(PODS=$(pods $k $KQ_SEL); seen)"; fi
  out=$(h upgrade kq charts/kubequery -n $k --reuse-values --set-file "secrets.nginx_secret=$WORK/fake-ca.pem"); tool kubectl rollout restart deploy/kubequery -n $k >/dev/null 2>&1; sleep "$POLL"
  running "wrong CA corrected (helm upgrade + restart) -> kubequery runs" $k $KQ_SEL 1
  # failing liveness probe
  out=$(h upgrade kq charts/kubequery -n $k --reuse-values --set 'deployment.spec.containers.livenessProbe.exec.command={cat,/no/such/file}' --set deployment.spec.containers.livenessProbe.initialDelaySeconds=1 --set deployment.spec.containers.livenessProbe.periodSeconds=2)
  if until_ "$WAIT" probe_restart $k $KQ_SEL; then pass "failing liveness probe: Kubernetes restarts kubequery"
  else fail "failing liveness probe: Kubernetes restarts kubequery" "no restart within $WAIT s: $(PODS=$(pods $k $KQ_SEL); seen) $(grep -m1 -i error <<<"$out")"; fi

  # Protect sidecar + tainted node without a toleration
  tool kubectl taint node "$WN" dedicated=security:NoSchedule >/dev/null 2>&1
  helm_ok "Protect sidecar: helm install k8sosquery" install osq charts/k8sosquery -n $o --create-namespace -f "$WORK/protect-osq.yaml" --set-file "secrets.nginx_secret=$WORK/fake-ca.pem" || return
  if ready $o $OSQ_SEL 1; then want "tainted node without a toleration: osquery only on the other node" "$(cut -d'|' -f6 <<<"$PODS")" "$CL-control-plane" "node(s) with an osquery pod"
  else fail "tainted node without a toleration: osquery only on the other node" "want 1 ready pod on $CL-control-plane, got: $(seen)"; fi
  tool kubectl taint node "$WN" dedicated- >/dev/null 2>&1
  running "taint removed: osquery arrives on the node" $o $OSQ_SEL 2
  x="Protect sidecar: osquery-protect-inspector runs next to osquery on every node"
  out=$(tool kubectl get pods -n $o -l $OSQ_SEL -o 'jsonpath={range .items[*]}{range .status.containerStatuses[*]}{.name}={.ready}:{.restartCount} {end}{"\n"}{end}' 2>/dev/null)
  if [ "$(grep -c 'osquery-protect-inspector=true:0 ' <<<"$out")" = 2 ] && [ "$(grep -c 'uptycs-osquery=true:0 ' <<<"$out")" = 2 ]; then pass "$x"; else fail "$x" "want both containers ready without a restart on 2 nodes, got: $(tr '\n' ';' <<<"$out")"; fi
  x="failing liveness probe: Kubernetes restarts osquery"
  if [ -n "$V1" ]; then skip "$x" "$V1WHY"; return; fi
  out=$(h upgrade osq charts/k8sosquery -n $o --reuse-values --set 'daemonset.containers.livenessProbe.exec.command={cat,/no/such/file}' --set daemonset.containers.livenessProbe.initialDelaySeconds=1 --set daemonset.containers.livenessProbe.periodSeconds=2)
  if until_ "$WAIT" probe_restart $o $OSQ_SEL; then pass "$x"; else fail "$x" "no restart within $WAIT s: $(PODS=$(pods $o $OSQ_SEL); seen) $(grep -m1 -i error <<<"$out")"; fi
}
kq_crashed()    { pods "$1" $KQ_SEL | awk -F'|' '{ split($5, r, ","); if (r[1] > 0 || $8 ~ /CrashLoopBackOff|Error/) f = 1 } END { exit !f }'; }
probe_restart() { pods "$1" "$2" | awk -F'|' '{ n = split($5, r, ","); for (i = 1; i <= n; i++) if (r[i] > 0) f = 1 } END { exit !f }'; }

run_group() {   # in a subshell
  trap - EXIT TERM INT HUP; G=$1
  make_cluster && "g_$1"
  : > "$WORK/finished-$1"
}

# ------------------------------------------------------------------ run ---
kind_preflight; PRE=$KIND_PRE; write_values
if [ -z "$PRE" ]; then
  { kind_fake_ca "$WORK/new-ca.pem" && kind_fake_ca "$WORK/fake-ca.pem" && ! cmp -s "$WORK/new-ca.pem" "$WORK/fake-ca.pem"; } || PRE+="  - two different fake CAs could not be made (helm genCA in the tool image)"$'\n'
fi
if [ -z "$PRE" ] && [ "$PRELOAD" = 1 ]; then
  for i in "$KIND_OSQ_IMAGE" "$KIND_KQ_IMAGE" "$PROTECT_IMAGE"; do   # only the chart's own, fixed test images
    "$DOCKER" image inspect "$i" >/dev/null 2>&1 || "$DOCKER" pull -q "$i" >/dev/null 2>&1 || PRE+="  - image $i cannot be pulled on this machine"$'\n'; done
fi
junit_open "$RESULTS_DIR/junit-cluster-features.xml" cluster-features; junit_prop kubernetes "$K8S"
if [ -n "$PRE" ]; then
  junit_fail features.setup "preflight: Docker, tool image, kind" "the run cannot start" "$PRE"; junit_close
  printf 'ERROR: preflight failed – no cluster was made:\n%s' "$PRE" >&2; exit 2
fi
# C1b: every image any of the installs renders must be allowed – before a cluster is made
REFUSED=""
for r in "k8sosquery options-osq.yaml" "k8sosquery protect-osq.yaml" "k8sosquery -" "kubequery options-kq.yaml" "kubequery protect-kq.yaml"; do
  read -r c f <<<"$r"; a=(); case $f in -|protect-kq.yaml) mapfile -t a < <(kind_fake_args "$c") ;; esac
  [ "$f" = - ] || a+=(-f "$WORK/$f")
  if ! tool helm4 template x "charts/$c" -n acme "${a[@]}" > "$WORK/render.yaml" 2> "$WORK/render.err"; then REFUSED+="$c ($f) does not render: $(grep -m1 -i "^Error" "$WORK/render.err" || tail -2 "$WORK/render.err")"$'\n'
  elif ! out=$(tool "$DIR/image-gate.sh" check "$WORK/render.yaml" 2>&1); then REFUSED+="$c ($f): $(grep -m1 '^IMAGES:' <<<"$out" || tail -1 <<<"$out")"$'\n'; fi
done
if [ -n "$REFUSED" ]; then
  junit_skip features.setup "images allowed" "INCOMPLETE: nothing was installed: $REFUSED"; junit_close
  printf 'INCOMPLETE  images allowed: %s\n' "$REFUSED" | tee "$RESULTS_DIR/cluster-features.txt"; exit 3
fi

for g in $GROUPS_; do
  while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n; done
  ( run_group "$g" ) &
  [ "$JOBS" != 1 ] || { wait; [ ! -e "$WORK/made-$g" ] || { kind_delete "$PREFIX-$g"; rm -f "$WORK/made-$g"; }; }   # one cluster at a time
done
wait

# --------------------------------------------------------------- report ---
declare -A N=([PASS]=0 [FAIL]=0 [OPEN]=0 [SKIP]=0 [INCOMPLETE]=0)
{
  for g in $GROUPS_; do
    while IFS=$US read -r st grp name msg; do
      msg=${msg//$RS/$'\n'}; N[$st]=$((N[$st] + 1))
      case $st in
        PASS) junit_pass "features.$grp" "$name" ;;
        FAIL) junit_fail "features.$grp" "$name" "${msg%%$'\n'*}" "$msg
Repro: CF_GROUPS=$grp KIND_KEEP=1 ci/scripts/cluster-features.sh   (repo root, machine with Docker)" ;;
        *) junit_skip "features.$grp" "$name" "$st: $msg" ;;
      esac
      printf '  %-10s  %s | %s%s\n' "$st" "$grp" "$name" "$([ "$st" = PASS ] || echo ": ${msg//$'\n'/ }")"
    done < <(cat "$WORK/results-$g" 2>/dev/null)
    if [ ! -e "$WORK/finished-$g" ]; then
      N[INCOMPLETE]=$((N[INCOMPLETE] + 1)); junit_skip "features.$g" "group finished" "INCOMPLETE: the group stopped before its end"
      printf '  %-10s  %s | group finished: stopped before its end\n' INCOMPLETE "$g"; fi
  done
  echo "-- ${N[PASS]} passed, ${N[FAIL]} failed, ${N[OPEN]} open question(s), ${N[SKIP]} skipped, ${N[INCOMPLETE]} could not be checked"
} > "$WORK/report"
{ echo "== Customer options on real clusters (Kubernetes $K8S, Helm 4)"; cat "$WORK/report"; } | tee "$RESULTS_DIR/cluster-features.txt"
junit_close
[ "${N[FAIL]}" = 0 ] || exit 1
[ "${N[INCOMPLETE]}" = 0 ] || exit 3
exit 0
