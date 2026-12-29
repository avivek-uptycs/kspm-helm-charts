#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/cluster-features.sh (customer options on real kind clusters), with the stand-in
# tests/fake-features-cluster.sh (kind, docker, helm4, kubectl); the repo's real charts are rendered for the image check.
#
# The "customer" is the QA lead: an option that does not work on a cluster must be a FAIL naming the option; the chart's
# known behaviour (open questions) must never look like a pass or a failure; a machine problem must be INCOMPLETE.
#
# Run (from the repo root, inside the CI tool image; PARTS/PART split it: 6 parts at once ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace:ro -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/cluster-features_test.sh          # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of cluster-features.sh, lib/ and image-gate.sh next to it> runs against that copy (breaks).
# =============================================================================
set -uo pipefail
REPO=$(pwd); [ -f "$REPO/ci/scripts/cluster-features.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SRC=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/cluster-features.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-cluster-features.sh}")
FAKE=$REPO/ci/scripts/tests/fake-features-cluster.sh
FILTER=${1:-}; PARTS=${PARTS:-1}; PART=${PART:-0}; TN=0; PASS=0; FAILN=0; FAILED=()

fail_if() { ERR+="  - $1"$'\n'; }
sw()   { local s; for s in "$@"; do : > "$STUB/$s"; done; }
run()  { OUT=$(cd "$T/ws" && env RESULTS_DIR="$T/res" CF_WAIT=1 CF_FOLLOW=1 CF_POLL=0 KIND="$T/kind" DOCKER="$T/docker" KIND_TOOL_RUNNER="$T/tool" \
           KIND_POLL=0 RUN_ID=t IMAGE_ALLOWLIST="$REPO/ci/cluster/image-allowlist.yaml" "$@" "$SRC" 2>&1); RC=$?; REP=$(cat "$T/res/cluster-features.txt" 2>/dev/null); }
rc()   { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
# line <STATUS> <group> <case start> [<text in the message>]
line() { local l; l=$(grep -F "  $2 | $3" <<<"$REP" | head -1)
  grep -qE "^  $1 " <<<"$l" && [[ "$l" == *"${4:-}"* ]] || fail_if "report must have $1 for '$2 | $3' ${4:+with '$4'}, got: ${l:-(no such line)}"; }
fails() { local n; n=$(grep -c '^  FAIL ' <<<"$REP"); [ "$n" = "$1" ] || fail_if "want exactly $1 FAIL line(s), got $n: $(grep '^  FAIL ' <<<"$REP" | cut -c1-120 | paste -sd';' -)"; }
none() { ! grep -qE "^  $1 " <<<"$REP" || fail_if "no $1 line expected, got: $(grep -m1 "^  $1 " <<<"$REP" | cut -c1-160)"; }
calls() { grep -c -- "$1" "$STUB/calls.log" || true; }
t() {
  local name=$1 repro=$2 fn=$3; shift 3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  TN=$((TN + 1)); [ $((TN % PARTS)) = "$PART" ] || return 0
  ERR=""; OUT=""; RC=""; REP=""; T=$(mktemp -d); mkdir -p "$T/ws"; cp -R "$REPO/charts" "$T/ws/"
  export STUB=$T/stub; mkdir -p "$STUB"; : > "$STUB/calls.log"
  local w; for w in kind docker tool; do printf '#!/usr/bin/env bash\nexec "%s" %s "$@"\n' "$FAKE" "$w" > "$T/$w"; chmod +x "$T/$w"; done
  "$fn" "$@"
  [ -z "$(ls "$STUB/c" 2>/dev/null)" ] || fail_if "clusters left behind: $(ls "$STUB/c")"
  ! grep -q DANGER "$STUB/calls.log" || fail_if "kind delete without a name (would delete the default cluster)"
  [ ! -d "$T/ws/.cluster-features" ] || fail_if "work dir left behind"
  if [ -z "$ERR" ]; then echo "PASS  $name"; PASS=$((PASS + 1)); rm -rf "$T"
  else echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"; tail -30 <<<"$OUT" | cut -c1-220 | sed 's/^/    | /'; echo "  work dir kept: $T"; FAILN=$((FAILN + 1)); FAILED+=("$name"); fi
}
R="ci/scripts/tests/cluster-features_test.sh"
# one <group> <case> <text> <switch...>: with the switch, exactly this case fails (exit 1), nothing else does
one() { local g=$1 c=$2 x=$3; shift 3; sw "$@"; run CF_GROUPS="$g"; rc 1 "a check failed"; line FAIL "$g" "$c" "$x"; fails 1; none INCOMPLETE; }

# ============================================================== as today ===
v_today() {
  run; rc 0 "open questions are not failures"; none FAIL; none INCOMPLETE; none SKIP
  local n; n=$(grep -c '^  OPEN ' <<<"$REP"); [ "$n" = 4 ] || fail_if "want the 4 open questions known today, got $n"
  line OPEN namespace "both charts in ONE namespace" "nginx-secret"
  line OPEN namespace "new CA / enroll secret: kubequery is restarted" "does not restart kubequery"
  line OPEN namespace "new CA / enroll secret: osquery on the node" "still has the old CA"
  line OPEN namespace "kubequery's log does not show" "plain text"
  grep -q 'failures="0"' "$T/res/junit-cluster-features.xml" || fail_if "JUnit must say failures=0"
  grep -q 'classname="features.options" name="recovery: node restarted' "$T/res/junit-cluster-features.xml" || fail_if "JUnit must list the checks per group"
  ! grep -q 'clusters at once: [23]' "$STUB/calls.log" || fail_if "CF_JOBS=1: one cluster at a time (the 5-CPU agent)"
}
t "[today] charts as they are -> exit 0, no FAIL, exactly the 4 known open questions, one cluster at a time" "ci/scripts/cluster-features.sh" v_today
v_fixed() { sw same-ns-ok osq-follows kq-restarts log-clean; run CF_GROUPS=namespace; rc 0 "all good"; none OPEN; none FAIL
  line PASS namespace "both charts in ONE namespace"; line PASS namespace "new CA / enroll secret: osquery on the node"; line PASS namespace "kubequery's log does not show"; }
t "[today] the 4 questions fixed in the charts -> they turn PASS by themselves" "$R '[today]'" v_fixed
v_v1() { sw cgroup-v1; run; rc 0 "skips are fine"; none FAIL; local n; n=$(grep -c '^  SKIP ' <<<"$REP"); [ "$n" = 4 ] || fail_if "want 4 SKIP on a cgroup v1 host, got $n"
  line SKIP options "recovery: node restarted" "cgroup v1"; line PASS options "recovery: kubequery pod deleted"; [ "$(calls 'docker restart')" = 0 ] || fail_if "the node must not be restarted there"; }
t "[cgroup v1] Jenkins agent -> only the checks that replace an osquery pod are skipped, with the reason" "$R '[cgroup v1]'" v_v1

# =================================================== group namespace: bad ===
N=namespace
t "[namespace] an agent's default namespace is made too -> FAIL" "$R '[namespace]'" one $N "own namespace: the charts' default" "uptycs" default-ns-made
t "[namespace] kubequery has no rights there -> FAIL" "$R '[namespace]'" one $N "own namespace: kubequery's rights" "got 'no'" no-rights
t "[namespace] osquery never ready -> FAIL with the pod state" "$R '[namespace]'" one $N "own namespace: osquery runs" "ready=false" notready-acme-osq
t "[namespace] second chart refused for another reason -> FAIL, not an open question" "$R '[namespace]'" one $N "both charts in ONE namespace" "unexpected reason" same-ns-other
v_inst() { sw install-fail-kq; run CF_GROUPS=namespace; rc 1 "install failed"; line FAIL namespace "own namespace: helm install kubequery" "fake reason"; fails 1; }
t "[namespace] kubequery does not install -> FAIL with helm's reason, checks after it not claimed" "$R '[namespace]'" v_inst
cert="webhook certificate: trusted, right names, key fits"
v_cert() { sw "$1"; run CF_GROUPS=namespace; rc 1 "certificate broken"; line FAIL namespace "$cert (after install)" "$2"; line FAIL namespace "$cert (after helm upgrade)"; fails 2; }
t "[webhook] certificate not signed by the webhook's CA / wrong name -> FAIL" "$R '[webhook]'" v_cert cert-bad "not trusted"
t "[webhook] webhook calls a Service in another namespace -> FAIL" "$R '[webhook]'" v_cert webhook-other-ns "in namespace 'kubequery'"
t "[webhook] no pod behind the Service -> FAIL" "$R '[webhook]'" v_cert webhook-no-endpoint "no ready pod"
t "[webhook] no webhook configuration -> FAIL" "$R '[webhook]'" v_cert no-webhook "no webhook configuration"
t "[webhook] certificate Secret missing -> FAIL" "$R '[webhook]'" v_cert no-webhook-secret "has no tls.crt"
t "[webhook] openssl missing in the node -> FAIL, never a silent pass" "$R '[webhook]'" v_cert openssl-missing "did not run"
t "[webhook] broken only by the helm upgrade -> only the check after it FAILs" "$R '[webhook]'" one $N "$cert (after helm upgrade)" "not trusted" cert-bad-after
t "[secrets] kubequery's files keep the old CA after helm upgrade -> FAIL" "$R '[secrets]'" one $N "new CA / enroll secret: the files in the kubequery pod" "still the old" kq-files-stay
t "[secrets] old CA / secret even after a restart -> FAIL" "$R '[secrets]'" one $N "new CA / enroll secret: after a restart" "osquery: CA" restart-keeps-old
t "[secrets] helm upgrade refused -> FAIL with the reason" "$R '[secrets]'" one $N "new CA / enroll secret: helm upgrade" "fake reason" upgrade-fail-osq
v_nolog() { sw no-log; run CF_GROUPS=namespace; rc 3 "could not be checked"; line INCOMPLETE namespace "kubequery's log does not show"; none FAIL; }
t "[secrets] kubequery's log empty -> INCOMPLETE (not 'no secret in it')" "$R '[secrets]'" v_nolog

# The certificate code that runs in the kind node, cut out of the script and run here with real certificates. Needs openssl:
# the tool image has none -> SKIP there; run it on a machine with openssl (no Docker needed):  ci/scripts/tests/cluster-features_test.sh '[openssl]'
v_ssl() {
  local code c=$T/c; mkdir -p "$c"
  code=$(awk "/out=.*node sh -c 'd=/ { on = 1; sub(/.*sh -c '/, \"\") } on { if (/' _ \"/) { sub(/' _ \".*/, \"\"); print; exit } print }" "$SRC")
  [ -n "$code" ] || { fail_if "the certificate code was not found in the script"; return; }
  ca()   { openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj "/CN=$1" -keyout "$c/$1.key" -out "$c/$1.crt" 2>/dev/null; }
  leaf() { openssl req -newkey rsa:2048 -nodes -subj /CN=kubequery -keyout "$c/$1.key" -out "$c/$1.csr" 2>/dev/null
    printf 'subjectAltName=DNS:%s' "$2" > "$c/ext"; openssl x509 -req -in "$c/$1.csr" -CA "$c/good.crt" -CAkey "$c/good.key" -CAcreateserial -days "$3" -extfile "$c/ext" -out "$c/$1.crt" 2>/dev/null; }
  chk()  { OUT=$(sh -c "$code" _ "$(base64 -w0 < "$c/$1.crt")" "$(base64 -w0 < "$c/$2.key")" "$(base64 -w0 < "$c/$3.crt")" svc.ns.svc 2>&1)
    [ "$(grep -vx "done" <<<"$OUT" | cut -c1-15)" = "${4:0:15}" ] && grep -qx "done" <<<"$OUT" || fail_if "$5: want '${4:-only done}', got: $OUT"; }
  ca good; ca other; leaf ok svc.ns.svc 90; leaf name svc.other.svc 90; leaf old svc.ns.svc 5
  chk ok ok good "" "signed by the CA, right name, own key"
  chk ok ok other "not trusted for svc.ns.svc" "signed by another CA"
  chk name name good "not trusted for svc.ns.svc" "certificate for another Service name"
  chk old old good "expires within 30 days" "5 days left"
  chk ok name good "tls.key does not belong" "key of another certificate"
}
if command -v openssl >/dev/null 2>&1; then t "[openssl] real certificates: other CA / other name / 5 days left / other key -> each named; good one -> nothing" "$R '[openssl]'" v_ssl
elif [ -z "$FILTER" ] || [[ "[openssl]" == *"$FILTER"* ]]; then [ "$PART" != 0 ] || echo "SKIP  [openssl] real certificates – no openssl here; run on a machine with openssl: $R '[openssl]'"; fi

# ===================================================== group options: bad ===
O=options
t "[options] a pod runs without the customer's CA secret -> FAIL" "$R '[options]'" one $O "own CA secret: without it" "a pod runs" runs-without-ca
t "[options] agents use another CA than the customer's -> FAIL" "$R '[options]'" one $O "own CA secret: both agents" "customer's CA" own-ca-ignored
v_tol() { sw no-osq-on-worker; run CF_GROUPS=options; rc 1 "no osquery on the tainted node"; line FAIL options "tolerations + probes: osquery ready" "want 2"; }
t "[options] osquery not on the tainted node (toleration lost) -> FAIL" "$R '[options]'" v_tol
t "[options] kubequery on the wrong node -> FAIL" "$R '[options]'" one $O "tolerations: kubequery runs on the tainted node" "control-plane" kq-wrong-node
v_prio() { sw no-priority; run CF_GROUPS=options; rc 1 "priority lost"; line FAIL options "priority class, pull secret, host network, pod annotation" "want '100000|acme-registry|true|false'"; line FAIL options "priority class, pull secret, host network: on the kubequery"; fails 2; }
t "[options] priority class / pull secret / annotation not on the pods -> FAIL for both agents" "$R '[options]'" v_prio
t "[options] tags not on the node -> FAIL" "$R '[options]'" one $O "tags: on the node" "env=prod" no-tags
t "[options] a kubequery flag missing in the running pod -> FAIL naming the flag" "$R '[options]'" one $O "agentless, EKS audit log" "--compliance_tag=acme-compliance" flag-missing
t "[options] company label missing on a live object -> FAIL naming it (known bug #11's Secret is not blamed)" "$R '[options]'" one $O "company labels" "ConfigMap/x" no-label
t "[options] no objects found -> FAIL, not a pass" "$R '[options]'" one $O "company labels" "no objects found" no-objects
v_reck() { sw not-replaced-acme-kq; run CF_GROUPS=options; rc 1 "not back"; line FAIL options "recovery: kubequery pod deleted" "CrashLoopBackOff"; }
v_reco() { sw not-replaced-acme-osq; run CF_GROUPS=options; rc 1 "not back"; line FAIL options "recovery: osquery pod deleted" "want 2"; line PASS options "recovery: kubequery pod deleted"; }
t "[recovery] deleted kubequery pod does not come back healthy -> FAIL" "$R '[recovery]'" v_reck
t "[recovery] deleted osquery pod does not come back healthy -> FAIL" "$R '[recovery]'" v_reco
rn="recovery: node restarted -> both"
t "[recovery] node restarted, osquery never started again -> FAIL (old 'Running' status is not believed)" "$R '[recovery]'" one $O "$rn" "not started again" node-stays-down
t "[recovery] node restarted, kubequery stays down -> FAIL" "$R '[recovery]'" one $O "$rn" "not back" kq-lost-after-restart
t "[recovery] pod Running but no osqueryd process -> FAIL" "$R '[recovery]'" one $O "$rn" "osqueryd on the node: no" osqueryd-dead
v_nr() { sw node-restart-fails; run CF_GROUPS=options; rc 3 "machine problem"; line INCOMPLETE options "$rn"; none FAIL; }
t "[recovery] the kind node cannot be restarted -> INCOMPLETE" "$R '[recovery]'" v_nr
t "[options] helm uninstall removes the customer's own CA secret -> FAIL" "$R '[options]'" one $O "uninstall keeps" "is gone" uninstall-takes-secret
t "[options] helm uninstall fails -> FAIL" "$R '[options]'" one $O "uninstall keeps" "uninstall failed" uninstall-fail

# ==================================================== group failures: bad ===
F=failures
t "[failures] wrong CA, kubequery runs on as if nothing happened -> FAIL" "$R '[failures]'" one $F "wrong CA: kubequery names" "neither stops nor restarts" bad-ca-runs
t "[failures] wrong CA, no log line names it -> FAIL" "$R '[failures]'" one $F "wrong CA: kubequery names" "no log line" bad-ca-silent
v_probe() { sw probe-ignored; run CF_GROUPS=failures; rc 1 "probe ignored"; line FAIL failures "failing liveness probe: Kubernetes restarts kubequery" "no restart"; line FAIL failures "failing liveness probe: Kubernetes restarts osquery" "no restart"; fails 2; }
t "[failures] failing probe has no effect -> FAIL for both agents" "$R '[failures]'" v_probe
v_taint() { sw taint-ignored; run CF_GROUPS=failures; rc 1 "osquery on a tainted node"; line FAIL failures "tainted node without a toleration" "want 1 ready pod"; }
t "[failures] osquery runs on a tainted node it must not tolerate -> FAIL" "$R '[failures]'" v_taint
side="Protect sidecar: osquery-protect-inspector runs"
t "[protect] sidecar missing -> FAIL" "$R '[protect]'" one $F "$side" "want both containers" no-sidecar
t "[protect] sidecar crashing -> FAIL" "$R '[protect]'" one $F "$side" "false:4" sidecar-crashes

# =================================================== machine, images, usage ===
v_kc() { sw kind-create-fail-options; run; rc 3 "nothing failed, one group could not run"; line INCOMPLETE options "cluster created" "inotify"; none FAIL; line PASS namespace "own namespace: osquery runs"; line PASS failures "$side"; }
t "[machine] one cluster cannot be made -> that group INCOMPLETE, the others still run, exit 3" "$R '[machine]'" v_kc
v_pre() { sw docker-down; run; rc 2 "preflight"; grep -q "Docker is not reachable" <<<"$OUT" || fail_if "must name Docker"; [ "$(calls 'kind create')" = 0 ] || fail_if "no cluster may be made"; }
t "[machine] Docker down -> exit 2, no cluster" "$R '[machine]'" v_pre
v_load() { sw no-image-on-node; run CF_PRELOAD=1 CF_GROUPS=options; rc 3 "images missing"; line INCOMPLETE options "cluster created" "images not copied"; [ "$(calls 'helm4 install')" = 0 ] || fail_if "nothing may be installed"; }
t "[machine] CF_PRELOAD=1, image not on the node -> INCOMPLETE, nothing installed" "$R '[machine]'" v_load
v_kpre() { sw no-image; run KIND_PRELOAD=1 KIND_PULL_WAIT=0; rc 3 "not downloaded"; none FAIL; none PASS; line INCOMPLETE options "cluster created" "could not be downloaded (not the chart)"; ! grep -q "inotify" <<<"$REP" || fail_if "must not point at the inotify limit"; [ "$(calls 'kind create')" = 0 ] || fail_if "no cluster may be made"
  rm "$STUB/no-image"; : > "$STUB/calls.log"; run KIND_PRELOAD=1 CF_GROUPS="options failures"; none FAIL; [ "$(calls 'docker save .*Protect')" = 2 ] || fail_if "the Protect image: only for the 2 nodes of group failures, got $(calls 'docker save .*Protect')"; [ "$(calls 'docker save')" = 4 ] || fail_if "images into all 4 nodes, got $(calls 'docker save')"; }
t "[machine] KIND_PRELOAD=1: image not downloadable -> INCOMPLETE, no cluster; else copied into every node, Protect only where needed" "$R '[machine]'" v_kpre
v_jobs() { run CF_JOBS=3; rc 0 "same result in parallel"; none FAIL; none INCOMPLETE; [ "$(grep -c '^  PASS ' <<<"$REP")" -ge 35 ] || fail_if "all groups must be in the report"; [ "$(grep -n '| cluster created' <<<"$REP" | sed 's/.* \([a-z]*\) |.*/\1/' | paste -sd' ' -)" = "namespace options failures" ] || fail_if "report order must stay namespace, options, failures"; }
t "[machine] CF_JOBS=3 -> same checks, report in the same order" "$R '[machine]'" v_jobs
v_abort() { sw kind-hangs
  ( cd "$T/ws" && exec env RESULTS_DIR="$T/res" KIND="$T/kind" DOCKER="$T/docker" KIND_TOOL_RUNNER="$T/tool" RUN_ID=t IMAGE_ALLOWLIST="$REPO/ci/cluster/image-allowlist.yaml" "$SRC" ) > "$T/out" 2>&1 & local p=$! i
  for i in $(seq 100); do grep -q "kind create" "$STUB/calls.log" && break; sleep "0.$((i % 2 + 1))"; done; kill -TERM $p; wait $p; RC=$?; OUT=$(cat "$T/out"); rc 1 "aborted"
  grep -q "run was aborted" "$T/res/junit-cluster-features.xml" || fail_if "JUnit must say the run was aborted"; [ "$(calls 'kind delete cluster --name helm-cf-t-namespace')" -ge 1 ] || fail_if "the cluster must be deleted"; }
t "[machine] abort in the middle -> clusters deleted, report says aborted, exit 1" "$R '[machine]'" v_abort
v_img() { sed -i 's/image: {{ .Values.deployment.spec.containers.image_name }}/image: evil.example.com\/x:1/' "$T/ws/charts/kubequery/templates/deployment.yaml"; run; rc 3 "refused"; grep -q "evil.example.com" <<<"$OUT" || fail_if "must name the image"; [ "$(calls 'kind create')" = 0 ] || fail_if "no cluster for a refused image"; }
t "[images] the chart renders an image that is not allowed -> refused before any cluster, exit 3" "$R '[images]'" v_img
v_render() { echo '{{ fail "broken template" }}' >> "$T/ws/charts/k8sosquery/templates/configmap.yaml"; run; rc 3 "cannot render"; grep -q "broken template" <<<"$OUT" || fail_if "must show why"; [ "$(calls 'kind create')" = 0 ] || fail_if "no cluster"; }
t "[images] the chart does not render -> named, no cluster" "$R '[images]'" v_render
v_use() { local a; for a in CF_GROUPS=x CF_GROUPS= CF_JOBS=9 CF_WAIT=abc CF_K8S=1.10 CF_WORK=/tmp/x; do run "$a"; [ "$a" = CF_GROUPS= ] && continue; [ "$RC" = 2 ] || fail_if "$a must be exit 2, got $RC"; done; run "CF_GROUPS= "; rc 2 "empty list"; [ "$(calls 'kind create')" -le 3 ] || fail_if "no cluster on bad usage"; }
t "[usage] unknown group / version, bad numbers, work dir outside the repo -> exit 2" "$R '[usage]'" v_use

echo; echo "cluster-features tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"; [ "$FAILN" = 0 ] || { printf '   FAIL %s\n' "${FAILED[@]}"; exit 1; }
