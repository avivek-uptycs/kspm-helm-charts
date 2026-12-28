#!/usr/bin/env bash
# =============================================================================
# Tests for ci/cluster/make-kubeconfig.sh + ci/cluster/access.yaml (E1 – the cluster-test account and Jenkins' kubeconfig)
#
# No cluster needed: a fake kubectl (written below) plays the cluster; the REAL kubectl of the tool image reads the
# kubeconfig file that was written, so the file is proven to be a valid kubeconfig with the right server/CA/token.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/make-kubeconfig_test.sh
# Run one test:  add a part of its name, e.g.  ... make-kubeconfig_test.sh "certificate"
#
# Each test: Situation = what the admin/cluster does, Expect = what the script must do + why, Repro = by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/cluster/make-kubeconfig.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
SCRIPT=${MAKE_KUBECONFIG_SCRIPT:-"$REPO/ci/cluster/make-kubeconfig.sh"}   # a deliberately broken copy for break checks
ACCESS=${ACCESS_UNDER_TEST:-"$REPO/ci/cluster/access.yaml"}   # a deliberately broken copy for break checks
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT
TOKEN_REAL='eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJzeXN0ZW06c2VydmljZWFjY291bnQ6aGVsbS1hdXRvbWF0aW9uIn0.c2lnbmF0dXJlLXNlY3JldA'
CA_PEM=$'-----BEGIN CERTIFICATE-----\nMIIBfakeCAforTests\n-----END CERTIFICATE-----'

# ------------------------------------------------------------ fake kubectl ---
# Behaviour set per test with FK_* variables. Every call is logged (args only) to $FK_DIR/calls.log.
FAKE="$TMPROOT/fake-kubectl"
cat > "$FAKE" <<'FAKE_EOF'
#!/usr/bin/env bash
D=$FK_DIR; echo "$*" >> "$D/calls.log"
kc=""; args=()
while [ $# -gt 0 ]; do case $1 in --kubeconfig) kc=$2; shift 2 ;; -n) shift 2 ;; *) args+=("$1"); shift ;; esac; done
set -- "${args[@]}"
if [ -n "$kc" ]; then
  # calls WITH the new kubeconfig = Jenkins' view. It only works if the file holds the right token, CA and server.
  grep -q "token: \"$FK_TOKEN\"" "$kc" || { echo "error: You must be logged in to the server (Unauthorized)" >&2; exit 1; }
  grep -q "certificate-authority-data: $(printf '%s' "$FK_CA" | base64 | tr -d '\n')" "$kc" || { echo "x509: certificate signed by unknown authority" >&2; exit 1; }
  case ${FK_VERIFY:-ok} in
    x509) echo "Unable to connect to the server: tls: failed to verify certificate: x509: certificate is valid for 10.96.0.1, 192.168.144.170, not 10.0.0.9" >&2; exit 1 ;;
    down) echo "Unable to connect to the server: dial tcp 10.0.0.9:6443: i/o timeout" >&2; exit 1 ;;
  esac
  case "$1 $2" in
    "version ") echo "Client Version: v1.30.14"; echo "Kustomize Version: v5.0.4"; echo "Server Version: v1.30.5" ;;
    "auth whoami") echo -n "${FK_WHOAMI:-system:serviceaccount:helm-automation:helm-automation}" ;;
    "auth can-i") echo "${FK_SA_ADMIN:-yes}"; [ "${FK_SA_ADMIN:-yes}" = yes ] ;;
    *) echo "fake: unexpected call with kubeconfig: $*" >&2; exit 1 ;;
  esac
  exit
fi
case "$1 $2" in
  "auth can-i") echo "${FK_ADMIN:-yes}"; [ "${FK_ADMIN:-yes}" = yes ] ;;
  "apply -f") [ "${FK_APPLY:-ok}" = ok ] || { echo "error: unable to recognize \"$3\": forbidden" >&2; exit 1; }
              touch "$D/applied"; echo "namespace/helm-automation created"; echo "clusterrolebinding.rbac.authorization.k8s.io/helm-automation-cluster-admin created" ;;
  "delete secret") rm -f "$D/applied"; echo "secret \"helm-automation-token\" deleted" ;;
  "get secret")
    [ -f "$D/applied" ] || { echo "Error from server (NotFound): secrets \"helm-automation-token\" not found" >&2; exit 1; }
    n=$(cat "$D/gets" 2>/dev/null || echo 0); echo $((n + 1)) > "$D/gets"
    [ "$n" -ge "${FK_TOKEN_AFTER:-0}" ] || exit 0          # not filled in yet: empty output
    case "$*" in
      *data.token*) printf '%s' "${FK_TOKEN_B64:-$(printf '%s' "$FK_TOKEN" | base64 | tr -d '\n')}" ;;
      *ca*)    printf '%s' "$FK_CA" | base64 | tr -d '\n' ;;
    esac ;;
  *) echo "fake: unexpected call: $*" >&2; exit 1 ;;
esac
FAKE_EOF
chmod +x "$FAKE"

# ---------------------------------------------------------------- helpers ---
new_world() {
  W="$TMPROOT/w-$RANDOM$RANDOM"; mkdir -p "$W"
  export FK_DIR="$W" FK_TOKEN="$TOKEN_REAL" FK_CA="$CA_PEM" KUBECTL="$FAKE" ACCESS_YAML="$ACCESS" OUT="$W/qa.kubeconfig" TOKEN_WAIT_SECONDS=3
  unset FK_ADMIN FK_APPLY FK_TOKEN_AFTER FK_TOKEN_B64 FK_VERIFY FK_WHOAMI FK_SA_ADMIN
}
run() { OUT_TXT=$("$SCRIPT" "$@" 2>&1); RC=$?; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT_TXT" || ERR+="  - output should contain: $1"$'\n'; }
want_file()    { [ -f "$OUT" ] || ERR+="  - kubeconfig $OUT should exist"$'\n'; }
want_no_file() { [ ! -f "$OUT" ] || ERR+="  - kubeconfig must NOT be left behind (it does not work)"$'\n'
                 ! ls "$W"/qa.kubeconfig.tmp.* >/dev/null 2>&1 || ERR+="  - a temp kubeconfig (with the token) was left behind"$'\n'; }
want_no_token_shown() {
  ! grep -qF -- "$TOKEN_REAL" <<<"$OUT_TXT" || ERR+="  - the TOKEN was printed in the output"$'\n'
  ! grep -qF -- "$TOKEN_REAL" "$W/calls.log" 2>/dev/null || ERR+="  - the TOKEN appeared on a kubectl command line (visible in ps)"$'\n'
}
calls_has()    { grep -qF -- "$1" "$W/calls.log" 2>/dev/null; }
real_kc()      { kubectl --kubeconfig "$OUT" config view --raw -o jsonpath="$1" 2>&1; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT_TXT=""; RC=""
  new_world; "$fn"; want_no_token_shown
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output of the script (last 15 lines):"; tail -15 <<<"$OUT_TXT" | sed 's/^/    | /'
  fi
  rm -rf "$W"
}

# ============================================================== ACCESS.YAML ===

# Situation: what the admin applies. Expect: exactly the 4 objects, cluster-admin bound to OUR ServiceAccount only,
# token Secret linked to it, all in namespace helm-automation (where the lock lives too), all labelled.
test_access_content() {
  local kinds; kinds=$(yq -N '.kind + "/" + .metadata.name' "$ACCESS" | sort | paste -sd ' ' -)
  [ "$kinds" = "ClusterRoleBinding/helm-automation-cluster-admin Namespace/helm-automation Secret/helm-automation-token ServiceAccount/helm-automation" ] \
    || fail_if "objects should be exactly Namespace, ServiceAccount, Secret, ClusterRoleBinding (got: $kinds)"
  [ "$(yq 'select(.kind=="ClusterRoleBinding") | .roleRef.name' "$ACCESS")" = cluster-admin ] || fail_if "binding must point to ClusterRole cluster-admin (user decision)"
  [ "$(yq 'select(.kind=="ClusterRoleBinding") | .subjects | length' "$ACCESS")" = 1 ] || fail_if "binding must have exactly ONE subject"
  [ "$(yq 'select(.kind=="ClusterRoleBinding") | .subjects[0].kind + "/" + .subjects[0].namespace + "/" + .subjects[0].name' "$ACCESS")" = "ServiceAccount/helm-automation/helm-automation" ] \
    || fail_if "binding subject must be ServiceAccount helm-automation/helm-automation only"
  [ "$(yq 'select(.kind=="Secret") | .type' "$ACCESS")" = kubernetes.io/service-account-token ] || fail_if "Secret must be type service-account-token"
  [ "$(yq 'select(.kind=="Secret") | .metadata.annotations["kubernetes.io/service-account.name"]' "$ACCESS")" = helm-automation ] || fail_if "Secret must be linked to the ServiceAccount"
  [ "$(yq -N 'select(.kind != "Namespace" and .kind != "ClusterRoleBinding") | .metadata.namespace' "$ACCESS" | sort -u)" = helm-automation ] || fail_if "namespaced objects must be in helm-automation"
  [ "$(yq -N '.metadata.labels["app.kubernetes.io/managed-by"]' "$ACCESS" | sort -u)" = helm-automation ] || fail_if "every object needs label managed-by=helm-automation (find/clean up)"
  grep -q 'LOCK_NAMESPACE:-helm-automation}' "$REPO/ci/scripts/cluster-lock.sh" || fail_if "the lock's default namespace must be the one access.yaml creates"
}
t "[access] access.yaml = Namespace + ServiceAccount + token Secret + ONE cluster-admin binding to that ServiceAccount only, all labelled" \
  "yq '.kind + \"/\" + .metadata.name' ci/cluster/access.yaml" test_access_content

# Situation: Kubernetes must accept the file. Expect: valid against the 1.30 schemas (the QA cluster's version).
test_access_schema() {
  local out
  mkdir -p "$REPO/.cache/kubeconform"   # a clean checkout (Jenkins, Helm-selftest) has no schema cache yet
  out=$(kubeconform -strict -summary -kubernetes-version 1.30.0 -cache "$REPO/.cache/kubeconform" "$ACCESS" 2>&1) \
    || { if grep -q "failed downloading\|no such host\|dial tcp" <<<"$out"; then echo "  (schema download not possible here – checked by kind/name instead)"; else fail_if "kubeconform: $out"; fi; }
}
t "[access] access.yaml is valid Kubernetes 1.30 (kubeconform -strict)" \
  "kubeconform -strict -kubernetes-version 1.30.0 ci/cluster/access.yaml" test_access_schema

# ================================================================ HAPPY PATH ===

# Situation: admin runs it on the master node. Expect: a working kubeconfig, mode 600, server/CA/token right (read back
# by the REAL kubectl), namespace helm-automation, checks shown, next steps (Jenkins credential ID) shown.
test_happy() {
  run; want_rc 0; want_file
  want_text "Server Version: v1.30.5"; want_text "logged in as: system:serviceaccount:helm-automation:helm-automation"
  want_text "full rights: yes"; want_text "ID: qa-cluster-kubeconfig"; want_text "rm $OUT"
  [ "$(stat -c %a "$OUT" 2>/dev/null)" = 600 ] || fail_if "kubeconfig mode must be 600, got $(stat -c %a "$OUT")"
  [ "$(real_kc '{.clusters[0].cluster.server}')" = https://192.168.144.170:6443 ] || fail_if "server should be the default https://192.168.144.170:6443, got $(real_kc '{.clusters[0].cluster.server}')"
  [ "$(real_kc '{.users[0].user.token}')" = "$TOKEN_REAL" ] || fail_if "real kubectl reads a different token from the file"
  [ "$(real_kc '{.clusters[0].cluster.certificate-authority-data}' | base64 -d)" = "$CA_PEM" ] || fail_if "real kubectl reads a different CA"
  [ "$(real_kc '{.contexts[0].context.namespace}')" = helm-automation ] || fail_if "context namespace should be helm-automation"
  [ "$(real_kc '{.current-context}')" = helm-automation@qa ] || fail_if "current-context not set (kubectl would not use it)"
  ! grep -q 'insecure-skip-tls-verify' "$OUT" || fail_if "kubeconfig must never skip the certificate check"
  ! grep -qF -- "$TOKEN_REAL" "$W/calls.log" || fail_if "token on a command line"
  calls_has "apply -f $ACCESS" || fail_if "access.yaml was not applied"
}
t "[happy] admin runs it -> working kubeconfig (mode 600; server, CA, token read back by real kubectl), proven, next steps shown" \
  "./make-kubeconfig.sh on the master node" test_happy

# Situation: the admin gives another API address. Expect: used in the file.
test_server_arg() { run https://qa-api.example.com:6443; want_rc 0; [ "$(real_kc '{.clusters[0].cluster.server}')" = https://qa-api.example.com:6443 ] || fail_if "SERVER_URL not used"; }
t "[happy] SERVER_URL given -> that address is in the kubeconfig" "./make-kubeconfig.sh https://qa-api.example.com:6443" test_server_arg

# Situation: Kubernetes needs a moment to fill in the token. Expect: script waits and succeeds.
test_token_slow() { export FK_TOKEN_AFTER=4; run; want_rc 0; want_file; }
t "[happy] token filled in only after a few seconds -> waits and succeeds" "token controller slow" test_token_slow

# Situation: run again later (e.g. new laptop). Expect: same token, works again (apply is idempotent, no rotation).
test_rerun() { run; run; want_rc 0; want_file; calls_has "delete secret" && fail_if "a normal re-run must NOT delete (rotate) the token"; }
t "[happy] run twice -> works again, token NOT rotated" "./make-kubeconfig.sh twice" test_rerun

# Situation: token leaked -> --rotate. Expect: old token Secret deleted BEFORE apply (new token), file works.
test_rotate() {
  run --rotate; want_rc 0; want_file; want_text "old token stops working NOW"
  local d a; d=$(grep -n "delete secret" "$W/calls.log" | head -1 | cut -d: -f1); a=$(grep -n "apply -f" "$W/calls.log" | head -1 | cut -d: -f1)
  [ -n "$d" ] && [ -n "$a" ] && [ "$d" -lt "$a" ] || fail_if "--rotate must delete the old Secret before applying (delete line ${d:-none}, apply line ${a:-none})"
}
t "[rotate] --rotate -> old token Secret deleted first, new token, working kubeconfig" "./make-kubeconfig.sh --rotate" test_rotate

# ================================================================== FAILURES ===

# Situation: run with a normal (non-admin) kubeconfig. Expect: stops BEFORE changing anything, says how to run as admin.
test_not_admin() { export FK_ADMIN=no; run; want_rc 3; want_text "not cluster admin"; want_text "admin.conf"; want_no_file; calls_has "apply" && fail_if "must not apply anything as non-admin"; }
t "[fail] not cluster admin -> stops before applying anything, tells how (admin.conf)" "KUBECONFIG=<non-admin> ./make-kubeconfig.sh" test_not_admin

test_apply_fails() { export FK_APPLY=fail; run; want_rc 3; want_text "kubectl apply failed"; want_text "forbidden"; want_no_file; }
t "[fail] apply refused by the cluster -> exit 3 with the cluster's message, no file" "apply forbidden" test_apply_fails

test_token_never() { export FK_TOKEN_AFTER=999; run; want_rc 3; want_text "token not filled in after 3 s"; want_text "describe secret"; want_no_file; }
t "[fail] token never filled in -> gives up after TOKEN_WAIT_SECONDS with what to check, no file" "token controller down" test_token_never

test_token_garbage() { export FK_TOKEN_B64='!!!not-base64'; run; want_rc 3; want_no_file; }
t "[fail] token in the Secret is not valid base64 -> exit 3, no file" "corrupt Secret" test_token_garbage

# Situation: the API server certificate does not name the address (e.g. NAT/other IP). Expect: clear message to use an
# address the certificate names; the file is NOT kept; never suggests switching off the check.
test_x509() {
  export FK_VERIFY=x509; run https://10.0.0.9:6443; want_rc 3; want_text "certificate does not match https://10.0.0.9:6443"
  want_text "valid for 10.96.0.1, 192.168.144.170"; want_text "Do NOT switch off the certificate check"; want_no_file
}
t "[fail] API certificate does not cover the address -> says which addresses it covers, file not kept, no insecure fallback" \
  "./make-kubeconfig.sh https://10.0.0.9:6443 (address not in the certificate)" test_x509

test_unreachable() { export FK_VERIFY=down; run https://10.0.0.9:6443; want_rc 3; want_text "cannot reach https://10.0.0.9:6443"; want_no_file; }
t "[fail] address not reachable from this machine -> exit 3 'cannot reach', file not kept" "./make-kubeconfig.sh https://10.0.0.9:6443 (no route)" test_unreachable

test_wrong_user() { export FK_WHOAMI=kubernetes-admin; run; want_rc 3; want_text "logs in as 'kubernetes-admin'"; want_no_file; }
t "[fail] kubeconfig logs in as someone else -> exit 3, file not kept" "whoami != system:serviceaccount:helm-automation:helm-automation" test_wrong_user

test_sa_not_admin() { export FK_SA_ADMIN=no; run; want_rc 3; want_text "is not cluster admin"; want_text "clusterrolebinding helm-automation-cluster-admin"; want_no_file; }
t "[fail] account has no full rights (binding missing) -> exit 3 naming the binding, file not kept" "binding deleted" test_sa_not_admin

# Situation: the token in the file is wrong (broken writer). Expect: the proof step catches it (Unauthorized).
test_proof_catches_bad_file() { export FK_TOKEN="other-token"; FK_TOKEN_B64=$(printf '%s' "$TOKEN_REAL" | base64 | tr -d '\n'); export FK_TOKEN_B64; run; want_rc 3; want_text "Unauthorized"; want_no_file; }
t "[fail] file holds a token the cluster does not accept -> proof step fails (Unauthorized), file not kept" "token mismatch" test_proof_catches_bad_file

# ===================================================================== USAGE ===
test_usage() {
  run http://192.168.144.170:6443; want_rc 2; want_text "must look like https://"
  run "https://x:6443/path"; want_rc 2
  run https://a:1 https://b:2; want_rc 2
  run --force; want_rc 2
  ACCESS_YAML=/nope run; want_rc 2; want_text "not found"
  TOKEN_WAIT_SECONDS=x run; want_rc 2
  [ ! -f "$W/calls.log" ] || fail_if "usage errors must not call kubectl"
}
t "[usage] http:// / path in URL / two URLs / unknown option / missing access.yaml / bad wait -> exit 2, kubectl never called" \
  "./make-kubeconfig.sh http://..." test_usage

# Situation: someone adds 'set -x' (debug) or echoes the token. Expect: the script has neither (static guard).
test_static_no_leak() {
  ! grep -nE '^\s*set -[a-z]*x' "$SCRIPT" || fail_if "set -x would print the token"
  ! grep -nE 'echo .*\$TOKEN|--token' "$SCRIPT" || fail_if "token printed or passed on a command line"
}
t "[static] script has no 'set -x', never echoes \$TOKEN, never uses --token on a command line" "grep -n 'set -x\\|TOKEN' ci/cluster/make-kubeconfig.sh" test_static_no_leak

# Situation: the Secret holds something else than a certificate. Expect: exit 3 naming ca.crt, no file.
test_ca_garbage() { export FK_CA="not a certificate"; run; want_rc 3; want_text "ca.crt in Secret helm-automation-token is not a certificate"; want_no_file; }
t "[fail] ca.crt in the Secret is not a certificate -> exit 3 naming it, no file" "corrupt Secret (ca.crt)" test_ca_garbage

# Situation: someone pipes into 'grep -q' again. Expect: none (with pipefail a good answer is now and then read as an error).
test_static_no_pipe() { ! grep -vE '^[[:space:]]*#' "$SCRIPT" | grep -E '\|[[:space:]]*grep -[a-zA-Z]*q' > "$W/pipes" || fail_if "pipes into grep -q: $(cat "$W/pipes")"; }
t "[static] script never pipes into grep -q (random failures)" "grep -n '| *grep -q' ci/cluster/make-kubeconfig.sh" test_static_no_pipe

echo
echo "make-kubeconfig tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
