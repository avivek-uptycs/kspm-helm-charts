#!/usr/bin/env bash
# =============================================================================
# Proves the fresh-install tests can FAIL: breaks ci/scripts/fresh-install.sh on purpose, one break at a time (in a
# copy – the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
# A break that is NOT caught means a test is missing or too weak.
#
# Run (from the repo root, ~3 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/fresh-install_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/fresh-install.sh; TESTS=ci/scripts/tests/fresh-install_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export IMAGE_GATE=$PWD/ci/scripts/image-gate.sh   # the copy runs from $TMP: use the real image check (C1b)
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
ONLY=${1:-}   # a part of a break description: run only those
# shellcheck source=../lib/parts.sh
. ci/scripts/lib/parts.sh   # PARTS=4 PART=0..3: run a part of this file
brk() {
  # shellcheck disable=SC2155  # basename cannot fail
  local what=$1 filter=$2 copy="$TMP/$(basename "$SCRIPT")"
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  mine || return 0
  mkdir -p "$TMP/lib"; cp ci/scripts/lib/junit.sh "$TMP/lib/"
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"
  chmod +x "$copy"
  env "$VAR=$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 300 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- preflight + kind download
brk "unknown Kubernetes version accepted" "unknown version (1.31)" \
    'node_image "$v" >/dev/null || PRE+=' 'true || PRE+='
brk "unknown Helm version accepted" "unknown version (2)" \
    'case $h in 3|4) ;;' 'case $h in *) ;;'
brk "blank FRESH_K8S accepted (green run that tested nothing)" "FRESH_K8S is blank" \
    '[ -n "${FRESH_K8S// /}" ] || PRE+=' 'true || PRE+='
brk "Docker not checked" "Docker not reachable" \
    '"$DOCKER" info >/dev/null 2>&1 || PRE+=' 'true || PRE+='
brk "tool image not checked (1.0 without helm4 goes on)" "without helm4" \
    'tool $t >/dev/null 2>&1 || PRE+=' 'true || PRE+='
brk "helm 3 left out of the tool check" "without helm (3)" \
    '"helm4 version --short" "helm version --short" "kubectl' '"helm4 version --short" "kubectl'
brk "preflight failure goes on and creates clusters" "[preflight]" \
    $'  exit 2\nfi\npass $S' $'  :\nfi\npass $S'
brk "kind with a wrong sha256 accepted (tampered download)" "[kind]" \
    'sha_ok() { [ -s "$1" ] && ' 'sha_ok() { [ -s "$1" ] || '
brk "cached kind never reused (download every run)" "cached kind reused" \
    'if [ ! -x "$KIND" ] || ! sha_ok "$KIND"; then' 'if true; then'
brk "partial download left in the cache" "wrong sha256" \
    'rm -f "$KIND.part"; PRE+=' 'PRE+='
brk "usage: arguments silently ignored" "[usage]" \
    '[ $# -eq 0 ] || usage' 'true'
# ---- clusters
brk "Kubernetes 1.33 node image digest changed" "FRESH_K8S='1.29 1.30 1.33'" \
    'v1.33.0@sha256:02f73d6a' 'v1.33.0@sha256:02f73d6b'
brk "kind create failure ignored" "kind cannot create" \
    $'  if [ "$rc" != 0 ]; then\n    fail "$C" "cluster created"' $'  if false; then\n    fail "$C" "cluster created"'
brk "Kubernetes version of the node not checked" "another Kubernetes version" \
    'elif [ "$got" != "v$want" ]; then' 'elif false; then'
brk "installs run although the cluster failed" "kind cannot create" \
    'for c in $CHARTS; do skip "$C" "install $c" "no cluster"; done
    [ "$PRELOAD" = 1 ] && skip "$C" "$P_LOAD" "no cluster"
    delete_cluster "$N"; CLUSTERS=(); return' 'for c in $CHARTS; do skip "$C" "install $c" "no cluster"; done
    [ "$PRELOAD" = 1 ] && skip "$C" "$P_LOAD" "no cluster"
    delete_cluster "$N"; CLUSTERS=()'
brk "clusters never deleted (agent fills up)" "[normal] defaults" \
    '"$KIND" delete cluster --name "$1" >/dev/null 2>&1 ||' 'true ||'
brk "all clusters kept until the end (not one at a time)" "one cluster at a time" \
    'delete_cluster "$N"; CLUSTERS=()      # one cluster' ':      # one cluster'
brk "FRESH_KEEP ignored" "FRESH_KEEP=1 ->" \
    'if [ "${FRESH_KEEP:-0}" = 1 ]; then say "kept cluster' 'if false; then say "kept cluster'
brk "work folder (kubeconfigs) left behind" "[normal] defaults" \
    '[ "${FRESH_KEEP:-0}" = 1 ] || rm -rf "$WORK"' 'true'
brk "Helm 3 cluster uses helm4" "one cluster at a time" \
    'helm_bin() { [ "$1" = 3 ] && echo helm || echo helm4; }' 'helm_bin() { echo helm4; }'
brk "RUN_ID not shortened (kind node names > 63 chars)" "cluster names" \
    "| cut -c1-20)" ")"
# ---- fake values
brk "fake CA not passed to kubequery (panics 'empty caCert')" "fake values" \
    '--set deployment.spec.hostname=helm-e2 --set-file secrets.nginx_secret=$WORK/fake-ca.pem' '--set deployment.spec.hostname=helm-e2'
brk "fake CA not passed to osquery (node CA check would compare placeholders)" "fake values" \
    '$OSQ_IMAGE --set-file secrets.nginx_secret=$WORK/fake-ca.pem' '$OSQ_IMAGE'
brk "fake CA keeps the YAML indent (invalid PEM)" "fake values" \
    "s/^    //p' > \"\$WORK/fake-ca.pem\"" "p' > \"\$WORK/fake-ca.pem\""
brk "missing fake CA goes on" "fake CA cannot be made" \
    'if grep -q "BEGIN CERTIFICATE" "$WORK/fake-ca.pem" &&' 'if true ||'
# ---- pods
brk "pods: Running but not ready accepted" "not ready (0/1)" \
    '$3 == "Running" && r[1] == r[2] && r[2] > 0' '$3 == "Running"'
brk "pods: one Running pod is enough" "1 of 2 osquery pods" \
    'if [ "$got" -ge 1 ] && [ "$got" = "$total" ]; then' 'if [ "$got" -ge 1 ]; then'
brk "pods: no waiting (first look counts)" "after a few polls" \
    '[ "$all" = 1 ] || [ "$SECONDS" -ge "$deadline" ] && break' 'break'
# ---- CRDs / rules / health
brk "CRDs not checked" "no CRDs" \
    $'    for crd in $CRDS; do tool kubectl get crd "$crd" >/dev/null 2>&1 || missing+=" $crd"; done\n    n=' $'    :\n    n='
brk "ComplianceRules count not compared" "18 ComplianceRules" \
    '[ "$n" != "$RULES" ]' 'false'
brk "kube-system health not checked" "kube-system pod Pending" \
    $'awk \'$3 != "Running"\' | grep -c .)' $'awk \'0\' | grep -c .)'
brk "inotify errors not looked for" "too many open files" \
    'grep -ciE "too many open files|failed to create fsnotify|inotify_init")' 'grep -ciE "NEVER-MATCHES")'
# ---- uninstall
brk "uninstall failure ignored" "helm uninstall fails" \
    'out+=$(tool "$H" uninstall "$c" -n default 2>&1) || ok=0' 'out+=$(tool "$H" uninstall "$c" -n default 2>&1)'
brk "namespaces left after uninstall not noticed" "namespaces stay" \
    'if [ -n "$left" ]; then fail "$C" "uninstall"' 'if false; then fail "$C" "uninstall"'
brk "CRDs deleted by uninstall not noticed" "deletes the CRDs" \
    'elif [ -n "$missing" ]; then fail "$C" "uninstall"' 'elif false; then fail "$C" "uninstall"'
# ---- known bug #7
brk "bug #7 fixed is not reported (stays 'known bug' for ever)" "bug #7 fixed" \
    'fail "$C" "known bug #7 $c: install into an existing namespace" \' 'skip "$C" "known bug #7 $c: install into an existing namespace" \'
brk "any install error counted as bug #7 (real failures hidden)" "ANOTHER error" \
    'elif printf '"'"'%s'"'"' "$out" | grep -iE "exists and cannot be imported|already exists" >/dev/null; then' 'elif true; then'
brk "bug #7 check does not pre-create the namespace (tests nothing)" "[normal] defaults" \
    'tool kubectl create namespace "$ns" >/dev/null 2>&1' ':'
brk "bug #7 check leaves its namespaces" "namespaces are deleted again" \
    'tool kubectl delete namespace "$ns" --wait=false >/dev/null 2>&1' ':'
# ---- E4: Protect + admission controllers
brk "Protect block never runs (cases missing)" "[normal] defaults" \
    'if [ "${UNINST_OK:-0}" = 1 ]; then protect_checks' 'if false; then protect_checks'
brk "Protect block runs on an unclean cluster" "first uninstall failed" \
    'if [ "${UNINST_OK:-0}" = 1 ]; then protect_checks' 'if true; then protect_checks'
brk "Protect install without the Gatekeeper switch" "[protect] normal flow" \
    '--set admissionControllerParameters.disable_gatekeeper_controller=false"' '"'
brk "Protect install failure not reported" "install with Protect fails" \
    'fail "$C" "$P1" "$H install with Protect on failed"' 'skip "$C" "$P1" "$H install with Protect on failed"'
brk "missing webhook not noticed" "Gatekeeper webhook not created" \
    'missing+=" ValidatingWebhookConfiguration/$o"
    else' ': 
    else'
brk "failurePolicy not checked" "failurePolicy Fail" \
    '[ "$fp" = Ignore ] || bad+=' 'true || bad+='
brk "Gatekeeper CRD ownership not checked" "Gatekeeper CRD not created" \
    'o=$(crd_owner); [ "$o" = kubequery ] || missing+=' 'o=$(crd_owner); true || missing+='
brk "rejected probe pod passes" "normal pod rejected" \
    'fail "$C" "$P3" "a normal pod' 'pass "$C" "$P3"; : "a normal pod'
brk "probe namespace left behind" "normal pod rejected" \
    'tool kubectl delete namespace "$PROBE_NS" --wait=false >/dev/null 2>&1' ':'
brk "no ConstraintTemplate before the upgrade (impact not shown)" "[protect] normal flow" \
    'if out=$(ct_apply); then
    if ! out=$(chart_helm "$H" upgrade' 'if true; then
    if ! out=$(chart_helm "$H" upgrade'
brk "bug #14 fixed not noticed (stays a skip)" "bug #14 fixed" \
    'fail "$C" "$P4" "bug #14 looks FIXED' 'skip "$C" "$P4" "bug #14 looks FIXED'
brk "any CRD state counted as bug #14 (other bugs hidden)" "keeps the CRD but loses the ConstraintTemplate" \
    'elif [ -z "$(crd_owner)" ]; then
      skip "$C" "$P4"' 'elif true; then
      skip "$C" "$P4"'
brk "failed upgrade counted as bug #14" "helm upgrade fails" \
    'if ! out=$(chart_helm "$H" upgrade kubequery charts/kubequery -n default --reuse-values 2>&1); then
      fail "$C" "$P4"' 'if false; then
      fail "$C" "$P4"'
brk "leftover webhook after uninstall not noticed" "uninstall leaves the webhooks" \
    'tool kubectl get validatingwebhookconfiguration "$o" >/dev/null 2>&1 && missing+=' 'false && missing+='
brk "customer CRD round without the customer's CRD" "[protect] normal flow" \
    'if ! out=$(tool kubectl apply -f "$WORK/gk-crd.yaml" 2>&1) ||' 'if ! out=$(true) ||'
brk "customer CRD taken over not noticed" "takes over the customer" \
    'if [ "$o" = "-" ] && ct_there; then pass "$C" "$P6"' 'if [ -n "$o" ] && ct_there; then pass "$C" "$P6"'
brk "customer CRD deleted not noticed" "deletes the customer's Gatekeeper CRD" \
    'if [ "$o" = "-" ] && ct_there; then pass "$C" "$P6"' 'if true; then pass "$C" "$P6"'
brk "chart's leftover CRD not removed before the customer round" "still there after the uninstall" \
    '[ "$(crd_owner)" = "" ] || tool kubectl delete crd' 'true || tool kubectl delete crd'
brk "bug #14 not counted as a known bug in the summary" "[normal] defaults" \
    'only when lookup finds none) – see ci/DECISIONS.md"
      KNOWN=$((KNOWN + 1))' 'only when lookup finds none) – see ci/DECISIONS.md"'
brk "Protect install while namespace kubequery is still terminating (customer round)" "Terminating for a while" \
    'while ns_exists "$(ns_of kubequery)"; do' 'while false; do'
# ---- step 15: behaviour
brk "node CA not compared (any CA accepted)" "differs from the chart's" \
    '[ "$node_v" = "$chart_v" ] || bad+=" ca.crt' 'true || bad+=" ca.crt'
brk "empty chart CA accepted (empty = empty)" "empty = empty" \
    'if ! grep -q "BEGIN CERTIFICATE" <<<"$chart_v"; then bad+=' 'if false; then bad+='
brk "flags file not checked" "osquery.flags not copied" \
    'elif [ "$node_v" != "$chart_v" ]; then bad+=" $file' 'elif false; then bad+=" $file'
brk "tags on the node not checked" "tags do not reach" \
    'elif [ "$node_v" != "$want_tags" ]; then bad+=" tags on the node' 'elif false; then bad+=" tags on the node'
brk "tags compared as given (osquery's key=value form ignored)" "[behaviour] normal flow" \
    "want_tags=\$(tr ',' '\\n' <<<\"\$chart_v\" | sed 's#/#=#')" "want_tags=\$(tr ',' '\\n' <<<\"\$chart_v\")"
brk "only one tag set (list form never tested)" "fake values" \
    'TAGS_FAKE="helm-e2/fresh,team/qa"' 'TAGS_FAKE="helm-e2/fresh"'
brk "SubjectAccessReview for the wrong user (namespace left out)" "may delete pods" \
    '"user":"system:serviceaccount:%s:%s"' '"user":"system:serviceaccount:%s"'
brk "SubjectAccessReview without the ServiceAccount groups" "may delete pods" \
    '"groups":["system:serviceaccounts","system:serviceaccounts:%s","system:authenticated"],' '"groups":[],'
brk "no SOFTWARE_DIR -> a guessed folder instead of FAIL" "SOFTWARE_DIR" \
    '  if [ -z "$OSQ_DIR" ]; then' '  [ -n "$OSQ_DIR" ] || OSQ_DIR=/opt/uptycs/osquery; if false; then'
brk "proxy: bug #16 'fixed' not reported" "bug #16 fixed" \
    'if grep -qxF "proxy_hostname=$PROXY_FAKE" <<<"$node_v"; then' 'if false; then'
brk "proxy: any proxy accepted as the known bug" "ANOTHER proxy" \
    'elif grep -qx "proxy_hostname=" <<<"$node_v" && ' 'elif '
brk "proxy: signature 'no osquery.proxy in the ConfigMap' not checked" "osquery.proxy too" \
    '&& [ -z "$(cm_val "$ns" uptycs-config osquery.proxy)" ]; then' '; then'
brk "proxy: signature 'proxy under osquery.local_proxy' not checked" "did not deliver it" \
    '&& [ "$(cm_val "$ns" uptycs-config osquery.local_proxy' '&& true || [ "$(cm_val "$ns" uptycs-config osquery.local_proxy'
brk "osqueryd process not required" "no osqueryd process" \
    'if [ -z "$line" ]; then fail "$C" "$B3"' 'if false; then fail "$C" "$B3"'
brk "--tls_server_certs not required" "without --tls_server_certs" \
    'if [ -z "$path" ]; then bad+=" --$opt not given;"' 'if [ -z "$path" ]; then :'
brk "restarts not checked" "restarted" \
    '|| bad+=" container restarts:' '|| true " container restarts:'
brk "kubequery CA not compared" "image's own CA" \
    'if [ "$ca" = "$chart" ]; then pass "$C" "$B4"' 'if true; then pass "$C" "$B4"'
brk "kubequery without --tls_server_certs passes" "kubequery flags without" \
    'if [ -z "$path" ]; then fail "$C" "$B4"' 'if false; then fail "$C" "$B4"'
brk "RBAC answers not compared" "may delete pods" \
    '[ "$got" = "$want" ] || wrong+=' 'true || wrong+='
brk "RBAC: delete rights no longer checked" "may delete pods" \
    '"no delete - pods default" ' ''
brk "#15: node not wiped first (stale CA hides the bug)" "normal flow" \
    '  node rm -rf "$OSQ_DIR"   ' '  :   '
brk "#15: known copy error looked up with 'osq_logs | grep -qF' again (broken pipe on a long log -> false FAIL)" "200 KB of log" \
    "osq_logs | grep -F \"can't stat '/etc/osquery/cert/ca.crt'\" >/dev/null; then" "osq_logs | grep -qF \"can't stat '/etc/osquery/cert/ca.crt'\"; then"
brk "#15: bug fixed not reported" "bug #15 fixed" \
    'elif grep -q "BEGIN CERTIFICATE" <<<"$chart" && [ "$node_v" = "$chart" ]; then' 'elif false; then'
brk "#15: any missing CA taken as the known bug (copy error not required)" "WITHOUT the known copy error" \
    "elif [ -z \"\$node_v\" ] && osq_logs | grep -F \"can't stat '/etc/osquery/cert/ca.crt'\" >/dev/null; then" 'elif [ -z "$node_v" ]; then'
brk "#15: re-tag failure ignored" "cannot be re-tagged" \
    'if ! out=$(node ctr -n k8s.io images tag' 'if false && out=$(node ctr -n k8s.io images tag'
brk "#15: pod not running taken as the known bug" "never runs" \
    'if [ "$(running "$ns")" -lt 1 ]; then' 'if false; then'
brk "#15: image name not normalised for containerd (docker.io/)" "[behaviour] normal flow" \
    '*/*) echo "docker.io/$1" ;;' '*/*) echo "$1" ;;'
brk "#15: registry with a port gets docker.io/ in front" "registry with a port" \
    'case ${1%%/*} in *.*|*:*|localhost) echo "$1" ;;' 'case ${1%%/*} in localhost) echo "$1" ;;'
brk "behaviour checks run even when k8sosquery is not running" "install fails -> its behaviour" \
    'if [ -n "${RUNOK[k8sosquery]:-}" ]; then osquery_behaviour' 'if true; then osquery_behaviour'
brk "#15 runs although osquery never ran" "never runs (e.g. image" \
    'if [ "$OSQ_CLEAN" = 1 ] && [ -n "${RUNOK[k8sosquery]:-}" ]; then bug15_check' 'if [ "$OSQ_CLEAN" = 1 ]; then bug15_check'
brk "#15 runs although k8sosquery was not uninstalled cleanly" "helm uninstall fails" \
    'if [ "$OSQ_CLEAN" = 1 ] && [ -n' 'if true && [ -n'
brk "fake values: no tags/proxy set for osquery" "fake values" \
    ' --set configmap.data.tags=${TAGS_FAKE//,/\\,} --set configmap.data.local_proxy=$PROXY_FAKE" ;;' '" ;;'

# ---- step 15 piece 2: node groups + update strategy
brk "control experiment never runs after a failed relabel" "relabel step fails -> control experiment" \
    'else bad+=$'\''\n'\''"$(ng_control)"; fail' 'else fail'
brk "control experiment also runs when the relabel passes" "relabel passes, or is skipped" \
    'then pass "$C" "$G4"; NGD[move]=1' 'then ng_control >/dev/null; pass "$C" "$G4"; NGD[move]=1'
brk "control pod removed at once, not FRESH_NG_CTL_AGE_SECONDS after ready" "relabel step fails -> control experiment" \
    't0=$SECONDS; sleep "$NG_CTL_AGE"' 't0=$SECONDS'
brk "control pods without hostPID (not the osquery pod's setup)" "relabel step fails -> control experiment" \
    "'      hostPID: true' '      hostNetwork: true'" "'      hostPID: false' '      hostNetwork: true'"
brk "control v0 already has hostIPC (variants no longer add one part each)" "control manifest" \
    "[ \"\$n\" -ge 1 ] && echo '      hostIPC: true'" "echo '      hostIPC: true'"
brk "control v2 without privileged, osquery's mounts and limits" "control manifest" \
    '  if [ "$n" -ge 2 ]; then' '  if [ "$n" -ge 3 ]; then'
brk "control v3 without the osquery image" "control manifest" \
    '  if [ "$n" -ge 3 ]; then' '  if false; then'
brk "control v3 with a fixed osquery image, not the run's" "control manifest" \
    '"        image: \"$OSQ_IMAGE\""' '"        image: \"uptycs/k8sosquery:5.23.1.31-Uptycs-202611250834\""'
brk "control pods read without their variant's label" "relabel step fails -> control experiment" \
    'get pods -l "app=ctl-$1" --request-timeout=30s' 'get pods --request-timeout=30s'
brk "unreadable control pod counted as removed" "control experiment cannot run" \
    '|| { echo "ERR $(tail -1 <<<"$out")"; return; }' '|| return'
brk "control pod that is still there reported as removed" "is not removed either" \
    '  if [ -z "$st" ]; then
    echo "  $v $2: removed' '  if true; then
    echo "  $v $2: removed'
brk "control removal not waited for" "control pods go away a few reads" \
    'while st=$(ng_ctl_pod "$v"); [ -n "$st" ] && [ "$SECONDS" -lt "$deadline" ]; do sleep "$POLL"; done' 'st=$(ng_ctl_pod "$v")'
brk "control removal wait has no time limit" "is not removed either" \
    'while st=$(ng_ctl_pod "$v"); [ -n "$st" ] && [ "$SECONDS" -lt "$deadline" ]; do' 'while st=$(ng_ctl_pod "$v"); [ -n "$st" ]; do'
brk "control pod not waited for to be ready" "control experiment cannot run" \
    'until st=$(ng_ctl_pod "$v"); [[ "$st" == *"|Running|true|" ]]; do' 'until st=$(ng_ctl_pod "$v"); true; do'
brk "control pod that never got ready keeps its label" "control experiment cannot run" \
    '      tool kubectl label node "$N-worker2" helm-e2-control- >/dev/null 2>&1; return 2' '      return 2'
brk "control experiment goes on after a stuck variant" "a later control variant" \
    '    ng_ctl_run "$v" "$what"; rc=$?' '    ng_ctl_run "$v" "$what"; rc=$?; [ $rc = 1 ] && continue'
brk "stuck plain pod not blamed on the agent's runtime" "is not removed either" \
    'if [ "$i" = 0 ]; then echo "  RESULT: the plain pod' 'if false; then echo "  RESULT: the plain pod'
brk "incomplete control experiment ends in 'all removed'" "control experiment cannot run" \
    '      *) echo "  RESULT: incomplete – stopped at $v, the variants after it not run" ;;' '      *) continue ;;'
brk "control: every variant's events shown, not only the stuck one's" "a later control variant" \
    ' | grep -F "pod/ctl-$v-" |' ' |'
brk "diag: processes started since the stuck pod's sandbox not shown" "pod sandbox cannot be stopped" \
    '"$DOCKER" exec "$N-$n" sh -c "$NG_NEWPROC_SH" sh $uids' 'true'
brk "diag: new-process listing without the pod uids" "pod sandbox cannot be stopped" \
    'sh -c "$NG_NEWPROC_SH" sh $uids' 'sh -c "$NG_NEWPROC_SH" sh'
brk "diag: long new-process listing cut without saying so" "left outside the stuck pod" \
    'END { if (NR > 26) print' 'END { if (0) print'
brk "diag: pods' start/delete times not shown" "pod sandbox cannot be stopped" \
    '  tool kubectl -n "$ns" get pods -o custom-columns=' '  : tool kubectl -n "$ns" get pods -o custom-columns='
brk "diag: pod sandboxes (crictl pods) not shown" "pod sandbox cannot be stopped" \
    'ng_dx "tail -6" "$DOCKER" exec "$N-$n" crictl pods --namespace "$ns"' ':'
brk "diag: containerd log not shown" "pod sandbox cannot be stopped" \
    '"$DOCKER" exec "$N-$n" journalctl -u containerd --no-pager -n 400' 'true'
brk "diag: pod uid put into the node's shell unchecked" "not a uuid" \
    ' && $3 ~ /^[0-9a-f-]+$/ { print $3 }' ' { print $3 }'
brk "diag: cgroup search misses the systemd spelling (underscores)" "pod sandbox cannot be stopped" \
    ' -o -path '\''*pod${u//-/_}*'\'' -o"; done' ' -o"; done'
brk "diag: empty cgroup shows nothing (no 'no process left')" "nothing stuck" \
    'awk '\''NF { print; n++ } END { if (!n) print' 'awk '\''NF { print; n++ } END { if (0) print'
brk "diag: cgroup version not shown" "pod sandbox cannot be stopped" \
    'ng_dx "tail -1" "$DOCKER" exec "$N-control-plane" stat -fc %T /sys/fs/cgroup' 'ng_dx "tail -1" true'
brk "relabel failure does not say when the node was relabelled" "relabelled node keeps its old group" \
    'made for it within $NG_WAIT s (labelled at $at UTC)"' 'made for it within $NG_WAIT s"'
NG="[nodegroups]"
brk "node groups never run" "$NG normal flow" \
    '  else ng_run "$v"; fi' '  else :; fi'
brk "FRESH_NODEGROUPS=0 not honoured" "FRESH_NODEGROUPS=0" \
    'if [ "${FRESH_NODEGROUPS:-1}" = 0 ]; then' 'if false; then'
brk "node-group cluster always uses helm4 (FRESH_HELM=3 ignored)" "FRESH_HELM=3" \
    '[[ " $FRESH_HELM " == *" 4 "* ]] || NG_H=$(helm_bin "${FRESH_HELM%% *}")' 'true'
brk "kind config: worker2 labelled large instead of xlarge (list value never used)" "$NG normal flow" \
    "labels: {node-type: medium}\\n- role: worker\\n  labels: {node-type: xlarge}\\n" "labels: {node-type: medium}\\n- role: worker\\n  labels: {node-type: large}\\n"
brk "cluster: node version not checked" "nodes report another Kubernetes version" \
    '$2 == "Ready" && $5 == v {' '$2 == "Ready" {'
brk "cluster: missing node not noticed" "a worker is missing" \
    '  elif [ "$got" != "$NG_NODES" ]; then' '  elif false; then'
brk "cluster failure does not stop the node-group steps" "kind cannot make the 3-node cluster" \
    '  if [ "$rc" != 0 ] || [ "$got" != "$NG_NODES" ]; then' '  if false; then'
brk "cluster: nodes checked once, workers not waited for (Jenkins #48)" "workers NotReady for the first 3 checks" \
    '    [ "$rc" != 0 ] || [ "$got" = "$NG_NODES" ] || [ "$SECONDS" -ge "$deadline" ] && break' '    break'
brk "cluster: NotReady workers accepted" "workers never turn Ready" \
    '$2 == "Ready" && $5 == v {' '$5 == v {'
brk "cluster: keeps waiting after all nodes are Ready" "all 3 nodes Ready at the first check" \
    '    [ "$rc" != 0 ] || [ "$got" = "$NG_NODES" ] || [ "$SECONDS" -ge "$deadline" ] && break' '    [ "$rc" != 0 ] || [ "$SECONDS" -ge "$deadline" ] && break'
brk "cluster: node wait has no time limit" "workers never turn Ready" \
    '    [ "$rc" != 0 ] || [ "$got" = "$NG_NODES" ] || [ "$SECONDS" -ge "$deadline" ] && break' '    [ "$rc" != 0 ] || [ "$got" = "$NG_NODES" ] && break'
brk "values: group large without the list value" "fake values" \
    'nodeSelector: {node-type: [large, xlarge]}' 'nodeSelector: {node-type: large}'
brk "values: group large without its own tags" "fake values" \
    '      configmap: {tags: $NG_TAGS_LARGE}' '      configmap: {}'
brk "pod watch on the wrong namespace" "$NG normal flow" \
    '( TOOL_NAME=$NG_WATCH tool kubectl -n "$(ns_of k8sosquery)" get pods --watch' '( TOOL_NAME=$NG_WATCH tool kubectl -n default get pods --watch'
brk "pod watch container not named (cannot be stopped)" "real tool path" \
    '${TOOL_NAME:+--name "$TOOL_NAME"} ' ''
brk "install failure does not stop the node-group steps" "node-group install fails" \
    '    ng_watch_stop; for i in "${NG_CASES[@]:2}"; do skip "$C" "$i" "install failed"; done
    delete_cluster "$N"; CLUSTERS=(); return' '    :'
brk "settle: count of 3 pods not required" "a node runs two osquery pods" \
    '[ "$(grep -c . <<<"$NG_STATE")" = 3 ] && ' ''
brk "settle: any DaemonSet accepted" "DEFAULT DaemonSet" \
    "\$1 == n && \$2 == d && (r == \"\" || \$4 == r)" "\$1 == n && (r == \"\" || \$4 == r)"
brk "settle: rev not compared" "RollingUpdate replaces nothing" \
    '(r == "" || $4 == r)' '(1)'
brk "settle: a Pending pod counts as settled" "Pending / being deleted" \
    '$5 != "Running" || $6' '0 || $6'
brk "settle: a pod being deleted counts as settled" "Pending / being deleted" \
    '|| $6 != "" ||' '|| 0 ||'
brk "settle: a not-ready pod counts as settled" "Pending / being deleted" \
    '|| $7 != "true" {' '|| 0 {'
brk "group resources not checked" "another group's cpu/memory" \
    '[ "$res" = "${r#*=}" ] || bad+=' 'true || bad+='
brk "tags: not compared" "gets the shared tags" \
    '[ "$t" = "$want" ] || bad+="  - $n:' 'true || bad+="  - $n:'
brk "tags: group large's own tags not expected" "$NG normal flow" \
    '[ "$n" = worker2 ] && want=$large' 'true'
brk "tags checked although placement failed" "DEFAULT DaemonSet" \
    '  if [ -n "${NGD[place]:-}" ]; then
    local shared large' '  if true; then
    local shared large'
brk "relabel: move not checked" "relabel step fails -> control experiment" \
    '      ng_settle "control-plane=uptycs-osquery worker=$exp worker2=uptycs-osquery-large" \' '      true \'
brk "relabel: label not put back to medium" "$NG normal flow" \
    'steps="large:uptycs-osquery-large -:uptycs-osquery medium:uptycs-osquery-medium"' 'steps="large:uptycs-osquery-large -:uptycs-osquery"'
brk "relabel: no-label step left out" "$NG normal flow" \
    'steps="large:uptycs-osquery-large -:uptycs-osquery medium:uptycs-osquery-medium"' 'steps="large:uptycs-osquery-large medium:uptycs-osquery-medium"'
# handover (G4a) and the cgroup v1 host (Jenkins #46-#55, QA 2026-12-17)
CG="cgroup v1 host where kind cannot remove"
brk "cgroup v1 not detected (the agent's run red again)" "$CG" \
    '[ "$cgfs" = tmpfs ] && cgv1=1' ':'
brk "unknown cgroup answer treated as v1 (a doubt hides a failure)" "node cgroup not 'tmpfs'" \
    '[ "$cgfs" = tmpfs ] && cgv1=1' '[ "$cgfs" != cgroup2fs ] && cgv1=1'
brk "cgroup v1: swap still waited for" "$CG" \
    '      [ -n "$cgv1" ] && continue' '      :'
brk "cgroup v1: relabel to medium still run (its old pod is still being deleted)" "$CG" \
    '[ -n "$cgv1" ] && steps="large:uptycs-osquery-large -:uptycs-osquery"' ':'
brk "cgroup v1: swap reported as passed instead of skipped" "$CG" \
    'if [ -n "$cgv1" ]; then skip "$C" "$G4" "$NG_V1WHY";' 'if [ -n "$cgv1" ]; then pass "$C" "$G4";'
brk "cgroup v1: later steps skipped without the reason" "$CG" \
    'NG_LATER="a pod stays stuck on worker: $NG_V1WHY"' ':'
brk "cgroup v1: also skips a failed handover (chart problem hidden)" "NOT handed to the new group" \
    'if [ -n "$bada" ]; then fail "$C" "$G4A"' 'if [ -n "$bada" ] && [ -z "$cgv1" ]; then fail "$C" "$G4A"'
brk "handover not checked" "keeps its old group's pod (no new pod made)" \
    '      ng_handoff worker "$exp" \' '      true \'
brk "handover: the old pod still live accepted (two pods for the node)" "handover: the old pod is not deleted" \
    'END { exit !(live == 1 && mine == 1) }' 'END { exit !(mine == 1) }'
brk "handover: a Pending pod (not yet on a node) not seen" "$CG" \
    '($1 == n || $10 == n) && $6 == ""' '$1 == n && $6 == ""'
brk "pod list: the 'made for' node keeps the cluster prefix" "$CG" \
    'for (i = 1; i <= NF; i += 9)' 'for (i = 1; i <= 1; i += 9)'
brk "handover failure does not skip the swap check" "keeps its old group's pod (no new pod made)" \
    'skip "$C" "$G4" "the node was not handed to the new group'\''s DaemonSet (check above)"' 'pass "$C" "$G4"'
brk "RollingUpdate: new version not required" "RollingUpdate replaces nothing" \
    'elif ! ng_settle "$NG_BASE:2"; then' 'elif ! ng_settle "$NG_BASE"; then'
brk "RollingUpdate: upgrade failure ignored" "node-group upgrade fails" \
    'if ! out=$(ng_helm upgrade 2 RollingUpdate false 0); then fail' 'if false; then fail'
brk "OnDelete: pods replaced on upgrade not noticed" "OnDelete still replaces" \
    'if [ "$(ng_uids)" != "$before" ]; then bad=' 'if false; then bad='
brk "OnDelete: upgrade uses RollingUpdate" "$NG normal flow" \
    'out=$(ng_helm upgrade 3 OnDelete false 0)' 'out=$(ng_helm upgrade 3 RollingUpdate false 0)'
brk "OnDelete: deleted pod not checked to come back" "deleted pod does not come back" \
    '          ng_settle "control-plane=uptycs-osquery:2 worker=uptycs-osquery-medium:2 worker2=uptycs-osquery-large:3" \' '          true \'
brk "OnDelete: deletes some pod, not worker2's" "$NG normal flow" \
    "grep -- '-large-' | head -1" "head -1"
brk "disableDefault: default DaemonSet left not noticed" "leaves the default DaemonSet" \
    'elif tool kubectl -n "$ns" get daemonset uptycs-osquery >/dev/null 2>&1; then bad=' 'elif false; then bad='
brk "disableDefault: catch-all left not noticed" "leaves the catch-all DaemonSet" \
    'elif tool kubectl -n "$ns" get daemonset uptycs-osquery-catchall >/dev/null 2>&1; then bad=' 'elif false; then bad='
brk "disableDefault: never turned back off" "$NG normal flow" \
    'out=$(ng_helm upgrade 5 RollingUpdate false 0)' 'out=$(ng_helm upgrade 5 RollingUpdate true 1)'
brk "overlap: two pods allowed" "new pod runs before the old one stopped" \
    'if (cnt[n] > 1 && ' 'if (cnt[n] > 2 && '
brk "overlap: a pod being deleted no longer counts" "being deleted but still Running" \
    'else st[$2] = $3 "|" $4' 'else st[$2] = $3 "|" ($5 != "" ? "Gone" : $4)'
brk "overlap: a stopped pod (Succeeded) still counts" "stopped (Succeeded) but is not deleted" \
    'if (a[2] == "Running") {' 'if (1) {'
brk "overlap: a deleted pod is never forgotten" "force delete" \
    '{ if ($1 == "DELETED") delete st[$2]; else st[$2]' '{ if (0) delete st[$2]; else st[$2]'
brk "overlap: watch lines not validated" "prints an error line" \
    'NF != 5 || $1 !~ /^(ADDED|MODIFIED|DELETED)$/ {' '0 {'
brk "overlap: empty watch accepted" "watch saw nothing" \
    "elif [ -n \"\${NGD[move]:-}\" ] && ! grep -q '^DELETED|'" "elif false && ! grep -q '^DELETED|'"
brk "watch not stopped before it is judged" "$NG normal flow" \
    '  # G8 from the watch log
  ng_watch_stop' '  # G8 from the watch log
  :'
brk "abort leaves the pod watch container" "node-group pod watch runs" \
    '  [ -z "${NG_WATCH:-}" ] || "$DOCKER" rm -f "$NG_WATCH" >/dev/null 2>&1' '  :'

# ---- node-group failure diagnostics (after Jenkins #46: a pod stuck Running 3.5 min past its grace period)
DG="the failure shows events"
brk "diag: failures show no diagnostics" "$DG" \
    '"${NG_STATE:-none}"; ng_diag; }' '"${NG_STATE:-none}"; }'
brk "diag: no events" "$DG" \
    'tool kubectl -n "$ns" get events --sort-by=.lastTimestamp --request-timeout=30s 2>&1 | tail -15' ':'
brk "diag: settled pods count as stuck (every node examined)" "$DG" \
    '$1 != "" && !($5 == "Running" && $6 == "" && $7 == "true") { print $1 }' '$1 != "" { print $1 }'
brk "diag: a pod being deleted is not examined" "$DG" \
    '$1 != "" && !($5 == "Running" && $6 == "" && $7 == "true")' '$1 != "" && !($5 == "Running" && $7 == "true")'
brk "diag: no containers (crictl)" "$DG" \
    'ng_dx "tail -6" "$DOCKER" exec "$N-$n" crictl ps -a --name osquery' ':'
brk "diag: no process state (STAT D)" "$DG" \
    'ps -eo pid,stat,etime,wchan:24,args' 'ps -eo pid,etime,args'
brk "diag: process list not filtered to osquery" "STAT D" \
    "awk 'NR == 1 || /osquery|Error/'" "awk '1'"
brk "diag: no kubelet lines" "$DG" \
    "grep -iE 'kill|error|fail|timeout' | cut -c1-220 | tail -12" "grep -c XYZ"
brk "diag: kubelet log read on the wrong node" "$DG" \
    '"$DOCKER" exec "$N-$n" journalctl -u kubelet' '"$DOCKER" exec "$N-control-plane" journalctl -u kubelet'
brk "diag: no node CPU/memory" "$DG" \
    'ng_dx "tail -3" "$DOCKER" stats' 'ng_dx "tail -3" true'
brk "diag: no host memory" "$DG" \
    'grep -E "^(MemTotal|MemAvailable|SwapFree):" /proc/meminfo' 'true'
brk "diag: error output hidden" "diagnostics themselves fail" \
    'out=$(timeout "$NG_DIAG" "${@:2}" 2>&1)' 'out=$(timeout "$NG_DIAG" "${@:2}" 2>/dev/null)'
brk "diag: no time limit (a hanging node hangs the run)" "a diagnostic hangs" \
    'out=$(timeout "$NG_DIAG" "${@:2}" 2>&1)' 'out=$("${@:2}" 2>&1)'
brk "diag: a call that hit the limit is not reported" "a diagnostic hangs" \
    'case $rc in 124|143) echo "(no answer' 'case $rc in 0) echo "(no answer'
brk "diag: FRESH_NG_DIAG_SECONDS ignored" "a diagnostic hangs" \
    'NG_DIAG=${FRESH_NG_DIAG_SECONDS:-30}' 'NG_DIAG=30'

# ---- end
brk "abort leaves the run's clusters" "[abort]" \
    'trap aborted TERM INT HUP' 'trap - TERM'
brk "exit 0 although a check failed" "kubequery install fails" \
    'if [ "$FAILS" = 0 ]; then say "FRESH INSTALL: PASSED' 'if true; then say "FRESH INSTALL: PASSED'
# ---- C1b images
brk "no image check before the clusters" "refused before any cluster" $'\nimg_preflight\n[ "$PRELOAD"' $'\n[ "$PRELOAD"'
brk "node-group value sets not checked before the clusters" "3 node-group value sets" 'for v in "RollingUpdate false 0" "OnDelete false 0" "RollingUpdate true 1"; do' 'for v in "RollingUpdate false 0"; do'
brk "refused before the clusters, run goes on" "refused before any cluster" $'say "FRESH INSTALL: REFUSED – an image is not in ci/cluster/image-allowlist.yaml (adding one is a reviewed change)"; junit_close; exit 3 ;;' 'true ;;'
brk "install-time refusal ignored (installed anyway)" "caught by the server dry-run" '    3) img_refuse "$h $verb $rel" "$out"; return 3 ;;' '    3) img_refuse "$h $verb $rel" "$out" ;;'
brk "node-group installs bypass the image check" "every real install/upgrade" '  chart_helm "$NG_H" "$1" k8sosquery' '  tool "$NG_H" "$1" k8sosquery'
brk "unversioned-tag install bypasses the image check" "every real install/upgrade" 'out=$(chart_helm "$H" install k8sosquery charts/k8sosquery -n default $(set_args k8sosquery) --set' 'out=$(tool "$H" install k8sosquery charts/k8sosquery -n default $(set_args k8sosquery) --set'
brk "dry-run without --hide-secret" "normal run -> both image cases" '"$@" --dry-run=server --hide-secret > "$f" 2>&1; then' '"$@" --dry-run=server > "$f" 2>&1; then'
brk "failed dry-run -> installed unchecked" "server dry-run fails" $'"${verb%e}ed"; return 1
  fi' $'"${verb%e}ed"; tool "$h" "$verb" "$rel" "$ch" "$@"; return $?
  fi'
brk "image check error at install -> installed anyway" "cannot read the dry-run" '"$rc" "${verb%e}ed" "$(tail -3 <<<"$out")"; return 2 ;;' '"$rc" "${verb%e}ed" "$(tail -3 <<<"$out")" ;;'
brk "run does not stop after a refusal" "caught by the server dry-run" '[ -s "$REFUSED_FILE" ] || [ -s "$NT_FILE" ] || run_combo' '[ -s "$NT_FILE" ] || run_combo'
brk "refused combo waits for pods" "caught by the server dry-run" $'  if [ -s "$REFUSED_FILE" ]; then say "REFUSED by the image check – this cluster\'s checks stop"; delete_cluster "$N"; CLUSTERS=(); return; fi
' ''
brk "refused run exits 0" "caught by the server dry-run" $'  exit 3
fi
if [ -s "$NT_FILE" ]' $'  exit 0
fi
if [ -s "$NT_FILE" ]'
brk "old refusal file kept" "left from before" 'rm -f "$REFUSED_FILE"   # this run' ':   # this run'
brk "broken allow-list treated as allowed" "broken allow-list" 'out=$(tool "$GATE" check "$m" 2>&1); rc=$?' 'out=$(tool "$GATE" check "$m" 2>&1); rc=$?; [ "$rc" = 2 ] && rc=0'
# ---- B7/B8: tags changed with helm upgrade (all descriptions start "tags upgrade:" – run them alone with that)
brk "tags upgrade: never run" "[tags]" '    tags_upgrade "$B7" "$TAGS_ADDED"; tags_upgrade "$B8" ""' '    pass "$C" "$B7"; pass "$C" "$B8"'
brk "tags upgrade: node never looked at (ConfigMap only)" "[tags]" 'until [ "$(node_tags)" = "$1" ]; do' 'until true; do'
brk "tags upgrade: ConfigMap not checked" "ConfigMap keeps the old tags" '  if [ "$cmv" != "$new" ]; then' '  if false; then'
brk "tags upgrade: values not reused (other settings reset)" "working chart" ' -n default --reuse-values --set "configmap.data.tags=' ' -n default --set "configmap.data.tags='
brk "tags upgrade: removal sends no empty tags (old tags stay in the release)" "working chart" '    tags_upgrade "$B7" "$TAGS_ADDED"; tags_upgrade "$B8" ""' '    tags_upgrade "$B7" "$TAGS_ADDED"; tags_upgrade "$B8" "$TAGS_ADDED"'
brk "tags upgrade: a manual restart counts as a pass" "does not restart osquery" '  if wait_node_tags "$want"; then
    fail "$C" "$name" "helm upgrade does not change' '  if wait_node_tags "$want"; then pass "$C" "$name"; return 0
    fail "$C" "$name" "helm upgrade does not change'
brk "tags upgrade: no manual restart (cause not named)" "does not restart osquery" '  tool kubectl -n "$ns" rollout restart daemonset -l app.kubernetes.io/name=uptycs-osquery >/dev/null 2>&1' '  :'
brk "tags upgrade: 'restarted by the upgrade' always no" "image keeps the old tags" '[ "$uid1" != "$uid0" ] && restarted_by_upgrade=yes' 'true'
brk "tags upgrade: run on a cgroup v1 host (would hang / fail falsely on Jenkins)" "cgroup v1 host" '  if [ "$cgfs" = tmpfs ]; then' '  if false; then'
brk "tags upgrade: skipped on every host (unknown cgroup = skip)" "cgroup v1 host" '  if [ "$cgfs" = tmpfs ]; then' '  if [ "$cgfs" != cgroup2fs ]; then'
brk "tags upgrade: run although the install's tags never reached the node" "first behaviour check fails" \
    '  elif [ -n "${RUNOK[k8sosquery]:-}" ] && [ -n "$OSQ_DIR" ] && [ "$(node_tags)" = ' '  elif [ -n "${RUNOK[k8sosquery]:-}" ] && [ -n "$OSQ_DIR" ] || [ "$(node_tags)" = '
brk "tags upgrade: failed helm upgrade ignored" "helm upgrade fails" '    fail "$C" "$name" "$H upgrade with tags '"'"'${new:-none}'"'"' failed" "$(printf '"'"'%s'"'"' "$out" | tail -8)"; return 1; fi' '    :; fi'
# ---- KIND_PRELOAD=1 (all descriptions start "not-tested:")
NTF='[not-tested]'
brk "not-tested: a missing image is a failure again" "${NTF}" 'STRICT=${KIND_PRELOAD:-0}' 'STRICT=0'
brk "not-tested: KIND_PRELOAD does not copy" "${NTF}" '|| PRELOAD=1' '|| true'
brk "not-tested: node image not looked at" "${NTF}[neg] Docker" 'more+=" $(node_image "$v")"' 'more+=""'
brk "not-tested: only one try" "${NTF}[edge] the first" 'out=$("$DOCKER" pull -q "$i" 2>&1) && continue
      !' 'out="x"
      !'
brk "not-tested: limit not in plain words" "${NTF}[neg] Docker" "! grep -qiE 'toomanyrequests" "true || grep -qiE 'toomanyrequests"
brk "not-tested: every error called the limit" "${NTF}[neg] another" "! grep -qiE 'toomanyrequests|too many requests|rate limit' <<<\"\$out\" ||" 'false ||'
brk "not-tested: clusters made without images" "${NTF}[neg] Docker" '|| [ -s "$NT_FILE" ] || run_combo' '|| run_combo'
brk "not-tested: node-group cluster made without images" "${NTF}[neg]" '  [ ! -s "$NT_FILE" ] || break' '  true'
brk "not-tested: green without a test" "${NTF}[neg] Docker" 'if [ -s "$NT_FILE" ] && [ "$FAILS" = 0 ]; then' 'if false; then'
brk "not-tested: hides a chart failure" "${NTF}[neg] a chart" 'if [ -s "$NT_FILE" ] && [ "$FAILS" = 0 ]; then' 'if [ -s "$NT_FILE" ]; then'
brk "not-tested: old reason file kept" "${NTF}[edge] an old" 'rm -f "$NT_FILE"' 'true'
brk "not-tested: a failed copy is a failure" "${NTF}[neg] the images" 'elif [ "$STRICT" = 1 ]; then not_tested' 'elif false; then not_tested'
# ---- FRESH_PRELOAD_IMAGES (all descriptions start "preload:")
brk "preload: on by default" "[preload] off" 'PRELOAD=${FRESH_PRELOAD_IMAGES:-0};' 'PRELOAD=${FRESH_PRELOAD_IMAGES:-1};'
brk "preload: never pulled" "[preload] FRESH" '[ "$PRELOAD" = 1 ] && preload_pull' ':'
brk "preload: downloaded again every run" "[preload] an image" '"$DOCKER" image inspect "$i" >/dev/null 2>&1 && continue' ':'
brk "preload: pulled before the image check" "[preload]" $'img_preflight\n[ "$PRELOAD" = 1 ] && preload_pull' $'[ "$PRELOAD" = 1 ] && IMG_CHECKED=1 preload_pull\nimg_preflight'
brk "preload: unchecked images pulled" "nothing pulled" '  if [ -z "${IMG_CHECKED:-}" ]; then   # nothing' '  if false; then   # nothing'
brk "preload: pause image left out" "[preload] FRESH" 'PRELOAD_IMAGES="$OSQ_IMAGE $KQ_IMAGE registry.k8s.io/pause:3.10"' 'PRELOAD_IMAGES="$OSQ_IMAGE $KQ_IMAGE"'
brk "preload: a failed pull counts as pulled" "docker pull fails" '  if [ -z "$bad" ]; then PRELOAD_PULLED=1; pass $S "$P_PULL"' '  if true; then PRELOAD_PULLED=1; pass $S "$P_PULL"'
brk "preload: loaded although the pull failed" "docker pull fails" $'  [ -n "$PRELOAD_PULLED" ] || { skip "$1" "$P_LOAD" "the images were not pulled' $'  [ -n "$PRELOAD_PULLED" ] || true || { skip "$1" "$P_LOAD" "the images were not pulled'
brk "preload: failed import counts as pass" "[preload][neg] import into" 'bad+="  - $n: import failed: $(tail -4 <<<"$out")"$'"'\\n'"'; continue; fi' 'continue; fi'
brk "preload: failed docker save hidden" "[preload][neg] import into" '"$DOCKER" save $PRELOAD_IMAGES | "$DOCKER" exec' '{ "$DOCKER" save $PRELOAD_IMAGES || true; } | "$DOCKER" exec'
brk "preload: images on the node not checked" "import says OK" '"$DOCKER" exec "$n" crictl inspecti -q "$i" >/dev/null 2>&1 ||' 'true ||'
brk "preload: no nodes = green" "kind lists no nodes" '[ -n "$nodes" ] || bad=' 'true || bad='
brk "preload: only the first node loaded" "[preload] FRESH" $'  for n in $nodes; do\n    # shellcheck' $'  for n in ${nodes%%[[:space:]]*}; do\n    # shellcheck'
brk "preload: loaded into the wrong cluster" "[preload] FRESH" 'get nodes --name "$2"' 'get nodes --name "$PREFIX"'
brk "preload: not loaded into the normal clusters" "[preload] FRESH" 'preload_into "$C" "$N" || { for c in $CHARTS' 'true || { for c in $CHARTS'
brk "preload: not loaded into the node-group cluster" "[preload] FRESH" 'preload_into "$C" "$N" || { for i in' 'true || { for i in'
brk "preload: no case when the cluster is missing" "cluster not created" $'    for c in $CHARTS; do skip "$C" "install $c" "no cluster"; done\n    [ "$PRELOAD" = 1 ] && skip "$C" "$P_LOAD" "no cluster"' $'    for c in $CHARTS; do skip "$C" "install $c" "no cluster"; done'
brk "preload: any value accepted" "FRESH_PRELOAD_IMAGES=yes" '0|1) ;; *) PRE+="  - FRESH_PRELOAD_IMAGES' '*) ;; 0|1) PRE+="  - FRESH_PRELOAD_IMAGES'
echo; parts_line
echo "Fresh-install breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
