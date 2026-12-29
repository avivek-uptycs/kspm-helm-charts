#!/usr/bin/env bash
# =============================================================================
# Proves the cluster-features tests can FAIL: breaks ci/scripts/cluster-features.sh on purpose, one break at a time (in a
# copy next to copies of lib/ and image-gate.sh – the real script is never touched), and runs the tests that must
# notice it. Every break must be CAUGHT.
#
# Run (from the repo root, inside the CI tool image, PARTS/PART split it: 8 parts at once ~2 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/cluster-features_breaks.sh        # all;  add a part of a break's description to run only those
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/cluster-features.sh; TESTS=ci/scripts/tests/cluster-features_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
ONLY=${1:-}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/lib"; cp ci/scripts/lib/junit.sh ci/scripts/lib/kind.sh "$TMP/lib/"; cp ci/scripts/image-gate.sh "$TMP/"
CAUGHT=0; MISSED=0; MISSED_LIST=()
# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
brk() {
  local what=$1 filter=$2 copy="$TMP/cluster-features.sh"
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  BN=$((${BN:-0} + 1)); [ $((BN % ${PARTS:-1})) = "${PART:-0}" ] || return 0
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"; chmod +x "$copy"
  env -u PARTS -u PART "$VAR=$copy" timeout 600 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 600 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- cluster features: judgement
brk "a pod being deleted or not ready counts as ready" "osquery never ready" '|| $4 == "" || $4 ~ /false/) bad = 1' ') bad = 1'
brk "fewer pods than wanted count as ready" "toleration lost" 'exit !(t == n && !bad)' 'exit !(t >= 1 && !bad)'
brk "a second chart refused for any reason is an open question" "refused for another reason" 'elif grep -q '"'"'nginx-secret'"'"' <<<"$out" && grep -q '"'"'exists and cannot be imported'"'"' <<<"$out"; then' 'elif true; then'
brk "default namespaces not looked at" "default namespace is made too" 'for out in uptycs kubequery; do' 'for out in; do'
brk "kubequery's rights not judged" "no rights there" '"$x" yes "may system' 'yes yes "may system'
# ---- webhook certificate
if command -v openssl >/dev/null 2>&1; then   # not in the tool image: run these on a machine with openssl, filter "[openssl]"
brk "[openssl] any certificate trusted" "[openssl]" 'echo "not trusted for $4: $(grep -m1 -i error "$d/o")"' ':'
brk "[openssl] name in the certificate not checked" "[openssl]" '-verify_hostname "$4" "$d/crt"' '"$d/crt"'
brk "[openssl] end date not checked" "[openssl]" '-checkend 2592000' '-checkend 1'
brk "[openssl] key not compared with the certificate" "[openssl]" 'echo "tls.key does not belong to tls.crt"' ':'
else echo "SKIP    4 [openssl] breaks – no openssl here"; fi
brk "webhook's Service namespace not compared" "another namespace" '[ "$ns" = "$2" ] || bad+=' 'true || bad+='
brk "Service without a pod accepted" "no pod behind" '2>/dev/null)" ] || bad+="$svc: its Service' '2>/dev/null)x" ] || bad+="$svc: its Service'
brk "missing webhook configuration ignored" "no webhook configuration" 'bad+="$svc: no webhook configuration with a caBundle"' ':;: "$svc: no webhook configuration with a caBundle"'
brk "openssl not running is a pass" "openssl missing" 'grep -qx "done" <<<"$out" || out="openssl did not run in the node: $out"' 'grep -qx "done" <<<"$out" || out=done'
brk "certificate not checked again after the upgrade" "broken only by the helm upgrade" '  webhook_cert "webhook certificate: trusted, right names, key fits (after helm upgrade)" $k' '  pass "webhook certificate: trusted, right names, key fits (after helm upgrade)"'
# ---- secrets
brk "kubequery's old files accepted" "files keep the old CA" 'if until_ "$FOLLOW" kq_is $k $KQ_CA "$nca" && until_ "$FOLLOW" kq_is $k $KQ_SEC "$sec"; then' 'if true; then'
brk "osquery keeping the old CA shown as PASS" "charts as they are" 'if until_ "$((end - SECONDS))" node_is ca.crt "$nca" && node_is uptycs.secret "$sec"; then' 'if true; then'
brk "kubequery not restarted shown as PASS" "charts as they are" 'if [ "$p0" != "$p1" ]; then' 'if true; then'
brk "old files after a restart accepted" "even after a restart" 'until_ 30 node_is ca.crt "$nca" || x+=' 'true || x+='
brk "enroll secret in the log not reported" "charts as they are" "elif grep -qE '__UPTYCS_ENROLL_SECRET__|new-secret'" "elif grep -qE 'no-such-text'"
brk "empty log = no secret in it" "log empty" 'if [ ! -s "$WORK/kq.log" ]; then' 'if false; then'
# ---- options
brk "pod running without the CA secret accepted" "without the customer's CA" "elif grep -q '|Running|' <<<\"\$x\"; then" 'elif false; then'
brk "another CA than the customer's accepted" "use another CA" 'if node_is ca.crt "$ca" && kq_is $k $KQ_CA "$ca"; then' 'if true; then'
brk "want() always passes" "tags not on the node" 'if [ "$2" = "$3" ]; then pass "$1"' 'if true; then pass "$1"'
brk "missing flags ignored" "flag missing" '<<<"$f" || x+="$line "' '<<<"$f" || true'
brk "objects without the company label ignored" "company label missing" '!($2 == "acme-sec" && $3 == "sec-team")' '0'
brk "no objects = all labelled" "no objects found" '[ -n "$out" ] || x+="$n: no objects found; "' ':'
brk "known bug #11's Secret blamed" "charts as they are" '$1 != "Secret/webhook-server-tls" && ' ''
brk "customer's CA secret gone after uninstall accepted" "removes the customer's own" 'elif exists secret nginx-secret -n $k; then' 'elif true; then'
brk "failed uninstall ignored" "helm uninstall fails" 'if grep -qi error <<<"$out"; then fail "$x" "helm uninstall' 'if false; then fail "$x" "helm uninstall'
# ---- recovery
brk "restart of the node not waited for (stale Running believed)" "osquery never started again" 'elif ! until_ "$WAIT" restarted $o "$y"; then' 'elif false; then'
brk "osqueryd process not looked at" "no osqueryd process" 'ready $k $KQ_SEL 1 && until_ 30 osqueryd_runs' 'ready $k $KQ_SEL 1'
brk "kubequery not looked at after the node restart" "kubequery stays down" 'ready $o $OSQ_SEL $all && ready $k $KQ_SEL 1 &&' 'ready $o $OSQ_SEL $all &&'
brk "a node that cannot be restarted is a failure of the chart" "cannot be restarted" 'incomplete "$x" "the kind node could not be restarted"' 'fail "$x" "the kind node could not be restarted"'
brk "cgroup v1 host not recognised" "[cgroup v1]" '!= tmpfs ] || V1=1' '!= tmpfs ] || V1='
# ---- failures group
brk "kubequery running on with a wrong CA accepted" "runs on as if nothing" 'if until_ "$WAIT" kq_crashed $k; then' 'if true; then'
brk "crash without a reason in the log accepted" "no log line names it" "if grep -qiE '(panic|fatal|error).*(ca ?cert|certificate)' <<<\"\$l\"; then" 'if true; then'
brk "failing probe without a restart accepted" "failing probe has no effect" 'if (r[i] > 0) f = 1 } END' 'f = 1 } END'
brk "osquery on a node it must not tolerate accepted" "must not tolerate" 'if ready $o $OSQ_SEL 1; then want' 'if true; then PODS="|||||$CL-control-plane"; want'
brk "missing sidecar accepted" "[protect]" 'if [ "$(grep -c '"'"'osquery-protect-inspector=true:0 '"'"' <<<"$out")" = 2 ] &&' 'if'
# ---- machine, images, exit codes
brk "cluster not made = chart failure" "one cluster cannot be made" '    incomplete "cluster created" "the kind cluster could not be made' '    fail "cluster created" "the kind cluster could not be made'
brk "INCOMPLETE ends with exit 0" "one cluster cannot be made" '[ "${N[INCOMPLETE]}" = 0 ] || exit 3' ':'
brk "FAIL ends with exit 0" "tags not on the node" '[ "${N[FAIL]}" = 0 ] || exit 1' ':'
brk "images on the node not checked" "image not on the node" 'crictl inspecti -q "$i" >/dev/null 2>&1 || bad+=' 'crictl inspecti -q "$i" >/dev/null 2>&1 || true || bad+='
brk "Protect image not copied" "KIND_PRELOAD=1" '|| KIND_EXTRA_IMAGES=$PROTECT_IMAGE' '|| true'
brk "Protect image copied everywhere" "KIND_PRELOAD=1" '[ "$G" != failures ] || KIND_EXTRA' 'KIND_EXTRA'
brk "download problem told as the inotify limit" "KIND_PRELOAD=1" "grep -q '^ERROR: image' <<<\"\$err\" ||" 'false ||'
brk "refused images installed anyway" "not allowed" 'if [ -n "$REFUSED" ]; then' 'if false; then'
brk "a chart that does not render is ignored" "does not render" 'REFUSED+="$c ($f) does not render: ' ': "$c ($f) does not render: '
brk "clusters kept until the end (all at once on the agent)" "charts as they are" 'kind_delete "$PREFIX-$g"; rm -f "$WORK/made-$g"; }; }' ':; }; }'
brk "abort leaves the clusters" "abort in the middle" 'junit_close; cleanup_all; exit 1; }' 'junit_close; CLEANED=1; exit 1; }'
brk "unknown group accepted" "[usage]" 'known: namespace options failures)" >&2; exit 2 ;;' 'known: namespace options failures)" >&2 ;;'
brk "work dir outside the repo accepted" "[usage]" 'case $WORK in "$PWD"/*) ;; *)' 'case $WORK in *) ;; x)'

echo; echo "cluster-features breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"; [ "$MISSED" = 0 ] || { printf '   MISSED %s\n' "${MISSED_LIST[@]}"; exit 1; }
