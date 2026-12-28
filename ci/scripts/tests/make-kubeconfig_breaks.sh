#!/usr/bin/env bash
# =============================================================================
# Proves the make-kubeconfig tests can FAIL: breaks ci/cluster/make-kubeconfig.sh or ci/cluster/access.yaml on purpose
# (in a copy – the real files are never touched), one break at a time, and runs the tests that must notice it.
# Every break must be CAUGHT. Run (from the repo root, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/make-kubeconfig_breaks.sh
# =============================================================================
set -uo pipefail
[ -f ci/cluster/make-kubeconfig.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks> <script|access> <tests to run (name part)> <sed expression>
brk() {
  local what=$1 target=$2 filter=$3 expr=$4 orig copy
  case $target in script) orig=ci/cluster/make-kubeconfig.sh ;; access) orig=ci/cluster/access.yaml ;; esac
  copy="$TMP/$(basename "$orig")"; cp ci/cluster/make-kubeconfig.sh ci/cluster/access.yaml "$TMP/"; chmod +x "$TMP/make-kubeconfig.sh"
  sed -i "$expr" "$copy"
  if cmp -s "$orig" "$copy"; then echo "ERROR   pattern not found: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (pattern not found)"); return; fi
  MAKE_KUBECONFIG_SCRIPT="$TMP/make-kubeconfig.sh" ACCESS_UNDER_TEST="$TMP/access.yaml" \
    timeout 120 ci/scripts/tests/make-kubeconfig_test.sh "$filter" > "$TMP/out" 2>&1; local rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then echo "ERROR   no test matches '$filter': $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return; fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -1 | sed 's/^FAIL  //')"; CAUGHT=$((CAUGHT + 1)); fi
}

brk "admin check skipped (non-admin gets half-applied objects)" script "not cluster admin" \
    "s/^r=\$(\"\$KUBECTL\" auth can-i '\*' '\*' --all-namespaces 2>&1)$/r=yes/"
brk "--rotate does not delete the old token" script "[rotate]" \
    's/  r=$("$KUBECTL" -n "$NS" delete secret "$SECRET" --ignore-not-found 2>&1)/  r=ok/'
brk "kubeconfig readable by everyone (mode 644)" script "[happy] admin runs it" \
    's/chmod 600 "$OUT"/chmod 644 "$OUT"/'
brk "certificate check switched off in the kubeconfig" script "[happy] admin runs it" \
    's/^      server: $SERVER$/      server: $SERVER\n      insecure-skip-tls-verify: true/'
brk "no current-context (kubectl would not use the file)" script "[happy] admin runs it" \
    's/^current-context: $SA@qa$//'
brk "SERVER_URL argument ignored" script "SERVER_URL given" \
    's/^SERVER=${SERVER:-https:\/\/192.168.144.170:6443}$/SERVER=https:\/\/192.168.144.170:6443/'
brk "no waiting for the token" script "token filled in only after" \
    's/  sleep 1; i=$((i + 1))/  i=$((i + 999))/'
brk "a failed proof leaves the file (with the token) behind" script "[fail]" \
    "s/^TMP=\"\"; trap '\[ -z \"\$TMP\" \] || rm -f \"\$TMP\"' EXIT$/TMP=\"\"/"
brk "certificate error not explained" script "certificate does not cover" \
    "s/  if grep -qi 'x509\\\\|certificate' <<<\"\$r\"; then/  if false; then/"
brk "wrong identity accepted" script "logs in as someone else" \
    's/^\[ "$r" = "$WANT_USER" \] || fail/true || fail/'
brk "missing full rights accepted" script "no full rights" \
    's/^\[ "$r" = yes \] || fail "$WANT_USER is not cluster admin/true || fail "$WANT_USER is not cluster admin/'
brk "anything accepted as the cluster's certificate" script "ca.crt in the Secret" \
    "s/^grep -q 'BEGIN CERTIFICATE' <<</true <<</"
brk "certificate check pipes into grep -q again (random failures)" script "[static] script never pipes" \
    "s/^grep -q 'BEGIN CERTIFICATE' <<<.* || fail/printf '%s' \"\$CA_B64\" | base64 -d | grep -q 'BEGIN CERTIFICATE' || fail/"
brk "token printed in the output" script "[happy] admin runs it" \
    's/^echo "    token ready (not shown)"$/echo "    token ready: $TOKEN"/'
brk "plain http accepted as SERVER_URL" script "[usage]" \
    's/\^https:\/\/\[A-Za-z0-9.-\]/^https?:\/\/[A-Za-z0-9.-]/'
brk "access.yaml: binding to cluster-admin gets a 2nd subject (group)" access "[access] access.yaml =" \
    's/^  - kind: ServiceAccount$/  - kind: Group\n    name: system:authenticated\n    apiGroup: rbac.authorization.k8s.io\n  - kind: ServiceAccount/'
brk "access.yaml: Secret not linked to the ServiceAccount" access "[access] access.yaml =" \
    's/    kubernetes.io\/service-account.name: helm-automation/    kubernetes.io\/service-account.name: default/'
brk "access.yaml: ServiceAccount in namespace default" access "[access] access.yaml =" \
    '/^kind: ServiceAccount$/,/^---$/ s/^  namespace: helm-automation$/  namespace: default/'

echo
echo "make-kubeconfig breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
