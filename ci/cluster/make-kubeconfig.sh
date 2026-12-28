#!/usr/bin/env bash
# =============================================================================
# make-kubeconfig.sh – E1: create the cluster-test account (ci/cluster/access.yaml) and the kubeconfig file Jenkins uses.
# Run ONCE by a cluster admin ON THE QA MASTER NODE (needs only bash, kubectl, base64 – no jq/yq there):
#
#   ./make-kubeconfig.sh [--rotate] [SERVER_URL]
#     SERVER_URL  the API address Jenkins uses (default https://192.168.144.170:6443 – reachable from Jenkins, 2026-12-11)
#     --rotate    make a NEW token: the old one stops working at once (old Jenkins credential must then be replaced)
#   Env: OUT (default ./helm-automation-qa.kubeconfig), ACCESS_YAML (default access.yaml next to this script),
#        TOKEN_WAIT_SECONDS (30), KUBECTL (kubectl; tests use a fake)
#
# What it does: checks you are cluster admin -> applies access.yaml (idempotent) -> waits for Kubernetes to fill the
# token -> writes the kubeconfig (mode 600) -> PROVES it works from this machine with the certificate CHECKED
# (never insecure-skip-tls-verify) and that it is the helm-automation account with full rights -> tells you the next steps.
# The token is never printed (no set -x, not on any command line). A file that does not work is not left behind.
#
# Exit codes: 0 ok · 2 usage · 3 a step failed (message says which and what to do)
# =============================================================================
set -uo pipefail
KUBECTL=${KUBECTL:-kubectl}
OUT=${OUT:-./helm-automation-qa.kubeconfig}
ACCESS=${ACCESS_YAML:-"$(dirname "$0")/access.yaml"}
TOKEN_WAIT=${TOKEN_WAIT_SECONDS:-30}
NS=helm-automation; SA=helm-automation; SECRET=helm-automation-token
WANT_USER="system:serviceaccount:$NS:$SA"

usage() { sed -n '/^# Run ONCE/,/^#$/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
fail()  { echo "ERROR: $*" >&2; exit 3; }
step()  { echo "--- $*"; }

ROTATE=0; SERVER=""
for a in "$@"; do
  case $a in
    --rotate) ROTATE=1 ;;
    -h|--help) usage ;;
    -*) echo "ERROR: unknown option $a" >&2; usage ;;
    *) [ -z "$SERVER" ] || { echo "ERROR: only one SERVER_URL" >&2; usage; }; SERVER=$a ;;
  esac
done
SERVER=${SERVER:-https://192.168.144.170:6443}
[[ "$SERVER" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || { echo "ERROR: SERVER_URL must look like https://<host or IP>[:port], got '$SERVER'" >&2; exit 2; }
[[ "$TOKEN_WAIT" =~ ^[0-9]+$ ]] || { echo "ERROR: TOKEN_WAIT_SECONDS must be a whole number" >&2; exit 2; }
[ -f "$ACCESS" ] || { echo "ERROR: $ACCESS not found – copy ci/cluster/access.yaml next to this script (or set ACCESS_YAML)" >&2; exit 2; }

TMP=""; trap '[ -z "$TMP" ] || rm -f "$TMP"' EXIT

step "1/6 you must be cluster admin here (creating a cluster-admin binding needs it)"
r=$("$KUBECTL" auth can-i '*' '*' --all-namespaces 2>&1)
[ "$r" = yes ] || fail "this kubectl is not cluster admin (auth can-i '*' '*' said: $r). Run it with the admin kubeconfig, e.g. KUBECONFIG=/etc/kubernetes/admin.conf (sudo)."

if [ "$ROTATE" = 1 ]; then
  step "   --rotate: deleting the old token Secret – the old token stops working NOW"
  r=$("$KUBECTL" -n "$NS" delete secret "$SECRET" --ignore-not-found 2>&1) || fail "could not delete the old token: $r"
fi

step "2/6 apply $ACCESS (namespace, ServiceAccount, token Secret, cluster-admin binding)"
r=$("$KUBECTL" apply -f "$ACCESS" 2>&1) || fail "kubectl apply failed:"$'\n'"$r"
echo "$r" | sed 's/^/    /'

step "3/6 wait for Kubernetes to fill in the token (max $TOKEN_WAIT s)"
TOKEN_B64=""; CA_B64=""; i=0
while :; do
  TOKEN_B64=$("$KUBECTL" -n "$NS" get secret "$SECRET" -o jsonpath='{.data.token}' 2>/dev/null)
  CA_B64=$("$KUBECTL" -n "$NS" get secret "$SECRET" -o jsonpath='{.data.ca\.crt}' 2>/dev/null)
  [ -n "$TOKEN_B64" ] && [ -n "$CA_B64" ] && break
  [ "$i" -ge "$TOKEN_WAIT" ] && fail "token not filled in after $TOKEN_WAIT s. Check: kubectl -n $NS describe secret $SECRET (is the token controller running? kubectl -n kube-system get pods -l component=kube-controller-manager)"
  sleep 1; i=$((i + 1))
done
TOKEN=$(printf '%s' "$TOKEN_B64" | base64 -d 2>/dev/null) && [ -n "$TOKEN" ] || fail "token in Secret $SECRET is not valid base64"
[[ "$TOKEN" != *[[:space:]\"\\]* ]] || fail "token contains unexpected characters – not writing it"
# decode first, then search: "base64 -d | grep -q" now and then ends in a broken pipe = a good certificate refused
grep -q 'BEGIN CERTIFICATE' <<<"$(printf '%s' "$CA_B64" | base64 -d 2>/dev/null)" || fail "ca.crt in Secret $SECRET is not a certificate"
echo "    token ready (not shown)"

step "4/6 write the kubeconfig (mode 600)"
TMP=$(umask 077; mktemp "${OUT}.tmp.XXXXXX") || fail "cannot write next to $OUT"
cat > "$TMP" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: qa
    cluster:
      server: $SERVER
      certificate-authority-data: $CA_B64
users:
  - name: $SA
    user:
      token: "$TOKEN"
contexts:
  - name: $SA@qa
    context:
      cluster: qa
      user: $SA
      namespace: $NS
current-context: $SA@qa
EOF
unset TOKEN TOKEN_B64

step "5/6 prove it works: reach $SERVER with the certificate CHECKED, as $WANT_USER, with full rights"
r=$("$KUBECTL" --kubeconfig "$TMP" version 2>&1)
if ! grep -q 'Server Version' <<<"$r"; then
  if grep -qi 'x509\|certificate' <<<"$r"; then
    fail "the API server certificate does not match $SERVER:"$'\n'"$r"$'\n'"Use an address the certificate names (see 'valid for' above) as SERVER_URL. Do NOT switch off the certificate check."
  fi
  fail "cannot reach $SERVER with the new kubeconfig:"$'\n'"$r"
fi
echo "$r" | grep 'Server Version' | sed 's/^/    /'
r=$("$KUBECTL" --kubeconfig "$TMP" auth whoami -o jsonpath='{.status.userInfo.username}' 2>&1)
[ "$r" = "$WANT_USER" ] || fail "the kubeconfig logs in as '$r', expected $WANT_USER"
echo "    logged in as: $r"
r=$("$KUBECTL" --kubeconfig "$TMP" auth can-i '*' '*' --all-namespaces 2>&1)
[ "$r" = yes ] || fail "$WANT_USER is not cluster admin (can-i said: $r) – is the ClusterRoleBinding there? kubectl get clusterrolebinding helm-automation-cluster-admin"
echo "    full rights: yes"

mv -f "$TMP" "$OUT" && TMP="" && chmod 600 "$OUT" || fail "could not move the kubeconfig to $OUT"

step "6/6 done: $OUT"
cat <<EOF

NEXT (the file is a full-admin key to the QA cluster – handle it like a password):
  1. Copy it to your laptop:      scp <user>@<this node>:$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT") .
  2. Jenkins -> Manage Jenkins -> Credentials -> (global) -> Add Credentials:
       Kind: Secret file   File: $(basename "$OUT")   ID: qa-cluster-kubeconfig
       Description: QA cluster, ServiceAccount helm-automation (cluster-admin) – ci/cluster/access.yaml
  3. Delete every copy outside Jenkins:   rm $OUT   (here and on your laptop)
  Revoke at once if it leaks:  kubectl -n $NS delete secret $SECRET   (then re-run with --rotate for a new one)
EOF
