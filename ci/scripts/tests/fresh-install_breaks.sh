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
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
brk() {
  local what=$1 filter=$2 copy="$TMP/$(basename "$SCRIPT")"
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
    'delete_cluster "$N"; CLUSTERS=(); return' 'delete_cluster "$N"; CLUSTERS=()'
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
    ' --set-file secrets.nginx_secret=$WORK/fake-ca.pem' ''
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
    'elif printf '"'"'%s'"'"' "$out" | grep -qiE "exists and cannot be imported|already exists"; then' 'elif true; then'
brk "bug #7 check does not pre-create the namespace (tests nothing)" "[normal] defaults" \
    'tool kubectl create namespace "$ns" >/dev/null 2>&1' ':'
brk "bug #7 check leaves its namespaces" "namespaces are deleted again" \
    'tool kubectl delete namespace "$ns" --wait=false >/dev/null 2>&1' ':'
# ---- end
brk "abort leaves the run's clusters" "[abort]" \
    'trap aborted TERM INT HUP' 'trap - TERM'
brk "exit 0 although a check failed" "kubequery install fails" \
    'if [ "$FAILS" = 0 ]; then say "FRESH INSTALL: PASSED' 'if true; then say "FRESH INSTALL: PASSED'
echo
echo "Fresh-install breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
