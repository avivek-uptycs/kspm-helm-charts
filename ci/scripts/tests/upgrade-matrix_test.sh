#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/upgrade-matrix.sh (review item H4 – upgrade from released chart versions on kind), with the
# stand-in tests/fake-upgrade-cluster.sh (kind, docker, helm4, kubectl; real helm renders) and a fake Helm repo
# (helm package + helm repo index into a folder, read as file://).
#
# The "customer" is the release manager and the QA lead: an upgrade break reported green ships to customers; a red
# that is not this build's fault (old release cannot install, download failed) blocks good work – that must be
# INCOMPLETE, never FAIL and never PASS. Clusters: one per minor line, all deleted, never an empty name.
#
# Fixture: released k8sosquery 1.3.0 1.3.9 1.3.13 1.4.0 1.5.0 1.5.1-rc1, kubequery 1.1.0 1.2.0; this build k8sosquery 1.6.0,
# kubequery 1.3.0. k8sosquery (Namespace osq-ns, DaemonSet osq-agent) 1.3.x also has ConfigMap osq-old (gone in 1.4.0);
# kubequery (Namespace kq-ns, Deployment kq, crds/rules.example.com).
# Run (from the repo root, inside the CI tool image, ~3 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/upgrade-matrix_test.sh          # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of upgrade-matrix.sh, its lib/ and image-gate.sh next to it> runs against that copy (breaks).
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/upgrade-matrix.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/upgrade-matrix.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-upgrade-matrix.sh}")
FAKE=$REPO/ci/scripts/tests/fake-upgrade-cluster.sh
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
export HOME=${HOME:-/tmp}

# ---------------------------------------------------------------- fixture ---
# mk <dir> <chart> <version> [crd marker]: one chart version
mk() {
  local c=$1/$2; mkdir -p "$c/templates"
  printf 'apiVersion: v2\nname: %s\nversion: %s\n' "$2" "$3" > "$c/Chart.yaml"
  if [ "$2" = k8sosquery ]; then
    printf 'daemonset:\n  containers:\n    image_name: uptycs/k8sosquery:_IMAGE_TAG_\nsecrets:\n  nginx_secret: ""\nextraImage: ""\n' > "$c/values.yaml"
    printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: osq-ns\n' > "$c/templates/ns.yaml"
    cat > "$c/templates/ds.yaml" <<'EOF'
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: osq-agent
  namespace: osq-ns
  annotations: {settings: {{ list .Values.commonLabels .Values.commonAnnotations .Values.configmap .Values.daemonset.podAnnotations .Values.daemonset.containers.resources | toJson | quote }}}
  labels: {release: {{ .Release.Name }}}
spec:
  template:
    spec:
      containers:
        - name: osquery
          image: {{ .Values.daemonset.containers.image_name }}
{{- if .Values.extraImage }}
        - name: extra
          image: {{ .Values.extraImage }}
{{- end }}
EOF
    case $3 in 1.3.*) printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: osq-old\n  namespace: osq-ns\n' > "$c/templates/old.yaml" ;; esac
  else
    mkdir -p "$c/crds"
    printf 'deployment:\n  spec:\n    hostname: ""\n    containers:\n      image_name: uptycs/uptycs-kubequery:_UPTYCS_IMAGE_VERSION_\nsecrets:\n  nginx_secret: ""\n' > "$c/values.yaml"
    printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: kq-ns\n' > "$c/templates/ns.yaml"
    cat > "$c/templates/dep.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: kq
  namespace: kq-ns
  annotations: {settings: {{ list .Values.commonLabels .Values.commonAnnotations .Values.complianceTag (printf "is_agentless=%v" .Values.isAgentless) .Values.deployment.spec | toJson | quote }}}
  labels: {release: {{ .Release.Name }}}
spec:
  replicas: 1
  template:
    spec:
      containers:
        - name: kubequery
          image: {{ .Values.deployment.spec.containers.image_name }}
EOF
    printf 'apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: rules.example.com\nspec:\n  group: example.com\n  marker: %s\n' "${4:-same}" > "$c/crds/rules.yaml"
  fi
}
release() {  # release <chart> <version>...: package them into the fake Helm repo
  local c=$1 v; shift
  for v in "$@"; do rm -rf "$T/src"; mkdir -p "$T/src"; mk "$T/src" "$c" "$v"; helm package "$T/src/$c" -d "$T/repo" >/dev/null || fail_if "test setup: helm package $c $v"; done
}
index() { helm repo index "$T/repo" >/dev/null || fail_if "test setup: helm repo index"; }

run() {  # run [env...]: the script in the workspace with the fakes; OUT, RC
  OUT=$(cd "$T/ws" && env UM_REPO_URL="file://$T/repo" UM_CACHE="$T/ws/.cache/um" UM_WORK="$T/ws/.um" RESULTS_DIR="$T/res" \
        UM_WAIT=2 UM_SETTLE=0 UM_POLL=0 KIND="$T/kind" DOCKER="$T/docker" KIND_TOOL_RUNNER="$T/tool" KIND_POLL=0 RUN_ID=t \
        IMAGE_ALLOWLIST="$REPO/ci/cluster/image-allowlist.yaml" "$@" "$SCRIPT" 2>&1); RC=$?
}
fail_if() { ERR+="  - $1"$'\n'; }
rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
has() { grep -qF -- "$1" <<<"$OUT" || fail_if "output must contain: $1 ($2)"; }
hasnt() { ! grep -qF -- "$1" <<<"$OUT" || fail_if "output must NOT contain: $1 ($2)"; }
# line <STATUS> <class> <case>: the report has "<STATUS> upgrade.<class> | <case>..."
line() { grep -qE "^  $1 +upgrade\.$2 \| $(sed 's/[][\.*^$()+?{}|]/\\&/g' <<<"$3")" <<<"$OUT" \
  || fail_if "report must have $1 for $2 | $3, got: $(grep -F "upgrade.$2 | $3" <<<"$OUT" | sed 's/  */ /g' | head -1)"; }
noline() { ! grep -qF "upgrade.$1 | $2" <<<"$OUT" || fail_if "report must NOT have a line for $1 | $2 (nothing may run there)"; }
calls() { grep -c -- "$1" "$STUB/calls.log" 2>/dev/null || true; }
ncalls() { [ "$(calls "$1")" = "$2" ] || fail_if "calls '$1' must happen $2 time(s) ($3), got $(calls "$1")"; }
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  TN=$((${TN:-0} + 1)); [ $((TN % ${PARTS:-1})) = "${PART:-0}" ] || return 0   # PARTS/PART: split the suite
  ERR=""; OUT=""; RC=""
  T=$(mktemp -d); mkdir -p "$T/ws/charts" "$T/repo"
  mk "$T/ws/charts" k8sosquery 1.6.0; mk "$T/ws/charts" kubequery 1.3.0
  release k8sosquery 1.3.0 1.3.9 1.3.13 1.4.0 1.5.0 1.5.1-rc1; release kubequery 1.1.0 1.2.0; index
  export STUB=$T/stub; mkdir -p "$STUB"; : > "$STUB/calls.log"
  for w in kind docker tool; do printf '#!/usr/bin/env bash\nexec "%s" %s "$@"\n' "$FAKE" "$w" > "$T/$w"; chmod +x "$T/$w"; done
  "$fn"
  # every test: no cluster left, never an empty-name delete, work dir gone
  [ -z "$(ls "$STUB/c" 2>/dev/null)" ] || fail_if "clusters left behind: $(ls "$STUB/c")"
  ! grep -q "DANGER" "$STUB/calls.log" || fail_if "kind delete without a name (would delete the default cluster 'kind')"
  [ ! -d "$T/ws/.um" ] || fail_if "work dir .um left behind"
  if [ -z "$ERR" ]; then echo "PASS  $name"; PASS=$((PASS + 1)); rm -rf "$T"
  else
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output (last 30 lines):"; tail -30 <<<"$OUT" | sed 's/^/    | /'; echo "  work dir kept: $T"
    FAILN=$((FAILN + 1)); FAILED+=("$name")
  fi
}
R="ci/scripts/tests/upgrade-matrix_test.sh"

# ========================================================== which versions ===
v_lines() {
  run; rc 0 "everything passes"
  has "k8sosquery: this build 1.6.0; from 1.5.0 1.4.0 1.3.13" "newest of each of the 3 newest minor lines (1.3.13 > 1.3.9: version order, not text order)"
  has "kubequery: this build 1.3.0; from 1.2.0 1.1.0" "only 2 lines released"
  hasnt "1.5.1-rc1" "a pre-release is never a 'from' version"; hasnt "1.3.9 ->" "1.3.9 is not the newest of 1.3 (text order would pick it)"
  ncalls "kind create" 3 "one cluster per line (line 3: k8sosquery only)"; ncalls "kind delete" 3 "every cluster deleted"
  local d1 c2; d1=$(grep -n "^kind delete cluster --name helm-um-t-1" "$STUB/calls.log" | head -1 | cut -d: -f1); c2=$(grep -n "^kind create cluster --name helm-um-t-2" "$STUB/calls.log" | head -1 | cut -d: -f1)
  [ -n "$d1" ] && [ -n "$c2" ] && [ "$d1" -lt "$c2" ] || fail_if "cluster 1 must be deleted before cluster 2 is made (one cluster at a time on the 5-CPU agent)"
}
t "[versions] newest release of each of the 3 newest minor lines per chart, pre-release ignored; 3 clusters, all deleted" "$R '[versions]'" v_lines
v_one() { run UM_LINES=1; rc 0 "ok"; has "from 1.5.0" "newest only"; hasnt "1.4.0" "older lines not run"; ncalls "kind create" 1 "one cluster"; }
t "[versions] UM_LINES=1 -> only the newest release of each chart, one cluster" "$R '[versions]'" v_one
v_pair() {
  run; grep -q "cluster helm-um-t-1 (Kubernetes 1.30): k8sosquery 1.5.0 -> 1.6.0; kubequery 1.2.0 -> 1.3.0;" <<<"$OUT" || fail_if "cluster 1 must hold both newest releases"
  grep -q "cluster helm-um-t-3 (Kubernetes 1.30): k8sosquery 1.3.13 -> 1.6.0;$" <<<"$OUT" || fail_if "cluster 3 must hold only k8sosquery 1.3.13 (kubequery has no 3rd line)"
}
t "[versions] line i of both charts shares cluster i; a chart without that line is not in it" "$R '[versions]'" v_pair

# ================================================================ happy path ===
h_all() {
  run; rc 0 "all checks pass"
  local cv
  for cv in k8sosquery-1.5.0 k8sosquery-1.4.0 k8sosquery-1.3.13 kubequery-1.2.0 kubequery-1.1.0; do
    line PASS "$cv" "install ${cv#*-}"; line PASS "$cv" "healthy before upgrade"; line PASS "$cv" "upgrade to this build"
    line PASS "$cv" "upgraded to"; line PASS "$cv" "healthy after upgrade"; line PASS "$cv" "nothing left from ${cv#*-}"
    line PASS "$cv" "customer settings still used after upgrade"; line PASS "$cv" "customer settings still used after rollback"
    line PASS "$cv" "rollback to ${cv#*-}"; line PASS "$cv" "healthy after rollback"
  done
  line PASS kubequery-1.2.0 "CRDs up to date"; noline k8sosquery-1.5.0 "CRDs up to date"
  has "-- 0 failed, 0 could not be checked, 0 warning(s)" "summary"
  [ -f "$T/res/junit-upgrade-matrix.xml" ] && grep -q 'tests="52"' "$T/res/junit-upgrade-matrix.xml" || fail_if "JUnit must have 52 cases (5 x 10 + 2 CRD), got: $(grep -o 'tests="[0-9]*"' "$T/res/junit-upgrade-matrix.xml" 2>/dev/null)"
  [ -f "$T/res/upgrade-matrix.txt" ] || fail_if "report file upgrade-matrix.txt missing"
}
t "[pass] every released line installs, upgrades to this build, is healthy, leaves nothing, rolls back -> exit 0, 52 JUnit cases" "$R '[pass]'" h_all
h_calls() {
  run UM_LINES=1; rc 0 "ok"
  grep -q "^helm4 upgrade k8sosquery charts/k8sosquery -n default --reset-then-reuse-values --wait" "$STUB/calls.log" || fail_if "upgrade must use charts/<chart> with --reset-then-reuse-values (what a customer does)"
  grep -q "^helm4 rollback k8sosquery 1 -n default --wait" "$STUB/calls.log" || fail_if "rollback must go to revision 1 (the released version)"
  grep -q "^helm4 install k8sosquery .*/k8sosquery-1.5.0-[0-9a-f]\{64\}.tgz -n default --wait" "$STUB/calls.log" || fail_if "install must use the downloaded package, checked by digest"
  ncalls "force-conflicts" 0 "no --force-conflicts without bug #12"
}
t "[pass] calls: install of the cached package, upgrade charts/<chart> --reset-then-reuse-values, rollback to revision 1" "$R '[pass]'" h_calls
h_removed() { run; rc 0 "ok"; line PASS k8sosquery-1.3.13 "nothing left from 1.3.13"; }
t "[pass] 1.3.13 has ConfigMap osq-old, this build not: helm removes it -> 'nothing left' PASS" "$R '[pass]'" h_removed

# ========================================================= customer settings ===
# A customer's values.yaml must still work after the upgrade: helm ignores a key the chart no longer knows.
c_lost() {
  sed -i 's/.Values.daemonset.podAnnotations/.Values.daemonset.annotationsForPods/' "$T/ws/charts/k8sosquery/templates/ds.yaml"
  run UM_LINES=1; rc 1 "a lost setting is red"; line FAIL k8sosquery-1.5.0 "customer settings still used after upgrade"; has "any more: daemonset.podAnnotations (" "names exactly the lost setting"
  line PASS k8sosquery-1.5.0 "customer settings still used after rollback"; line PASS kubequery-1.2.0 "customer settings still used after upgrade"
}
t "[customer] this build renamed a values key -> FAIL naming the customer's setting; the rollback has it again" "$R '[customer]'" c_lost
c_old() {   # the released version does not know the key yet: not lost by the rollback
  rm -f "$T/repo/kubequery-1.2.0.tgz"; rm -rf "$T/src"; mkdir -p "$T/src"; mk "$T/src" kubequery 1.2.0; sed -i 's/.Values.complianceTag/"none"/' "$T/src/kubequery/templates/dep.yaml"
  helm package "$T/src/kubequery" -d "$T/repo" >/dev/null; index
  run UM_LINES=1; rc 0 "the old version never had it"; line PASS kubequery-1.2.0 "customer settings still used after upgrade"; line PASS kubequery-1.2.0 "customer settings still used after rollback"
}
t "[customer] the released version does not know a setting yet -> not blamed on the rollback" "$R '[customer]'" c_old
c_rb() { touch "$STUB/rollback-loses-settings"; run UM_LINES=1; rc 1 "red"; line FAIL k8sosquery-1.5.0 "customer settings still used after rollback"; line PASS k8sosquery-1.5.0 "customer settings still used after upgrade"; }
t "[customer] a setting is gone after the rollback -> FAIL" "$R '[customer]'" c_rb
c_unread() { touch "$STUB/live-unreadable"; run UM_LINES=1; rc 3 "could not be checked"; line INCOMPLETE k8sosquery-1.5.0 "customer settings still used after upgrade"; }
t "[customer] live objects cannot be read -> INCOMPLETE, never PASS" "$R '[customer]'" c_unread
c_off() { run UM_LINES=1 UM_CUSTOMER=0; rc 0 "ok"; noline k8sosquery-1.5.0 "customer settings"; ! grep -q "customer-k8sosquery.yaml" "$STUB/calls.log" || fail_if "no customer values may be used"; run UM_CUSTOMER=x; rc 2 "usage"; }
t "[customer] UM_CUSTOMER=0 -> default values, no such check; bad value -> exit 2" "$R '[customer]'" c_off

# =================================================================== failures ===
f_upgrade() {
  echo "immutable field spec.selector" > "$STUB/upgrade-fail"; run UM_LINES=1; rc 1 "an upgrade break is red"
  line FAIL k8sosquery-1.5.0 "upgrade to this build"; has "immutable field spec.selector" "helm's reason shown"
  noline k8sosquery-1.5.0 "upgraded to"; line PASS k8sosquery-1.5.0 "rollback to 1.5.0"
}
t "[fail] upgrade fails -> FAIL with helm's reason, exit 1; rollback still checked" "$R '[fail]'" f_upgrade
f_unhealthy() { touch "$STUB/notready-from-rev-2"; run UM_LINES=1; rc 1 "red"; line FAIL k8sosquery-1.5.0 "healthy after upgrade"; has "osq-agent-abc12 Running not ready" "names the pod"; }
t "[fail] pods not ready after the upgrade -> FAIL 'healthy after upgrade' naming the pod" "$R '[fail]'" f_unhealthy
f_version() { touch "$STUB/list-failed"; run UM_LINES=1; rc 1 "red"; line FAIL k8sosquery-1.5.0 "upgraded to 1.6.0"; has "want deployed k8sosquery-1.6.0, helm shows: failed k8sosquery-1.6.0" "what helm shows"; }
t "[fail] helm shows the release not 'deployed' after the upgrade -> FAIL 'upgraded to'" "$R '[fail]'" f_version
f_noop() { touch "$STUB/upgrade-noop"; run UM_LINES=1; rc 1 "red"; line FAIL k8sosquery-1.5.0 "upgraded to 1.6.0"; has "helm shows: deployed k8sosquery-1.5.0" "still the old version"; }
t "[fail] upgrade says ok but the release still runs the released version -> FAIL 'upgraded to' (version checked, not only 'deployed')" "$R '[fail]'" f_noop
f_left() { touch "$STUB/keep-old"; run; rc 1 "red"; line FAIL k8sosquery-1.3.13 "nothing left from 1.3.13"; has "ConfigMap osq-ns/osq-old" "names the object"; line PASS k8sosquery-1.5.0 "nothing left from 1.5.0"; }
t "[fail] an object of 1.3.13 that this build no longer has stays in the cluster -> FAIL naming it" "$R '[fail]'" f_left
f_keep() {
  touch "$STUB/keep-old"
  rm -f "$T"/repo/k8sosquery-1.3.13.tgz; rm -rf "$T/src"; mkdir -p "$T/src"; mk "$T/src" k8sosquery 1.3.13
  sed -i 's/  name: osq-old/  name: osq-old\n  annotations: {helm.sh\/resource-policy: keep}/' "$T/src/k8sosquery/templates/old.yaml"
  helm package "$T/src/k8sosquery" -d "$T/repo" >/dev/null; index
  run; rc 0 "kept on purpose"; line PASS k8sosquery-1.3.13 "nothing left from 1.3.13"
}
t "[pass] the left object is marked helm.sh/resource-policy: keep -> not a failure" "$R '[pass]'" f_keep
f_rollback() { touch "$STUB/rollback-fail"; run UM_LINES=1; rc 1 "red"; line FAIL k8sosquery-1.5.0 "rollback to 1.5.0"; noline k8sosquery-1.5.0 "healthy after rollback"; }
t "[fail] rollback fails -> FAIL (the customer's way back must work)" "$R '[fail]'" f_rollback
f_rbnoop() { touch "$STUB/rollback-noop"; run UM_LINES=1; rc 1 "red"; line FAIL k8sosquery-1.5.0 "rollback to 1.5.0"; has "want deployed k8sosquery-1.5.0 after the rollback, helm shows: deployed k8sosquery-1.6.0" "names the version"; }
t "[fail] rollback says ok but the release stays on this build's version -> FAIL (version checked)" "$R '[fail]'" f_rbnoop
f_rbhealth() { touch "$STUB/notready-from-rev-3"; run UM_LINES=1; rc 1 "red"; line PASS k8sosquery-1.5.0 "healthy after upgrade"; line FAIL k8sosquery-1.5.0 "healthy after rollback"; }
t "[fail] pods not ready after the rollback -> FAIL 'healthy after rollback'" "$R '[fail]'" f_rbhealth
f_other_conflict() { touch "$STUB/upgrade-conflict-other"; run UM_LINES=1; rc 1 "red"; line FAIL k8sosquery-1.5.0 "upgrade to this build"; hasnt "KNOWN BUG #12" "a ConfigMap conflict is not bug #12"; ncalls "force-conflicts" 0 "never forced"; }
t "[fail] upgrade conflict on a ConfigMap (not a ComplianceRule) -> FAIL, never taken as bug #12, never forced" "$R '[fail]'" f_other_conflict

# ============================================================ known bugs / warnings ===
k_bug12() {
  touch "$STUB/upgrade-conflict"; run UM_LINES=1; rc 0 "known bug only"
  line WARNING k8sosquery-1.5.0 "known bug #12"; line PASS k8sosquery-1.5.0 "upgrade to this build"
  grep -q "^helm4 upgrade k8sosquery .*--force-conflicts" "$STUB/calls.log" || fail_if "retry with --force-conflicts"
  grep -q "^helm4 rollback k8sosquery 1 .*--force-conflicts" "$STUB/calls.log" || fail_if "rollback with --force-conflicts too (it writes the rules as well)"
}
t "[known-bug] ComplianceRule conflict (bug #12) -> WARNING, upgrade + rollback with --force-conflicts, exit 0" "$R '[known-bug]'" k_bug12
k_crd() {
  mk "$T/ws/charts" kubequery 1.3.0 newfield; run UM_LINES=1; rc 0 "a warning is not red"
  line WARNING kubequery-1.2.0 "CRDs up to date"; has "customers who upgrade must apply charts/kubequery/crds/ themselves" "says what it means"; has "+  marker: newfield" "shows the difference"
}
t "[warning] this build's CRD differs from the cluster's (helm keeps old CRDs) -> WARNING with the difference, exit 0" "$R '[warning]'" k_crd
k_crd_err() { touch "$STUB/diff-error"; run UM_LINES=1; rc 3 "could not be checked"; line INCOMPLETE kubequery-1.2.0 "CRDs up to date"; }
t "[incomplete] kubectl diff does not run -> INCOMPLETE, exit 3 (never PASS)" "$R '[incomplete]'" k_crd_err

# ================================================================ incomplete ===
i_install() {
  touch "$STUB/install-fail-k8sosquery-1.4.0"; run; rc 3 "not this build's fault"
  line INCOMPLETE k8sosquery-1.4.0 "install 1.4.0"; has "not this build's fault" "says so"; noline k8sosquery-1.4.0 "upgrade to this build"
  line PASS kubequery-1.1.0 "upgrade to this build"; line PASS k8sosquery-1.5.0 "rollback to 1.5.0"
}
t "[incomplete] the released 1.4.0 does not install -> INCOMPLETE (no upgrade tried), the rest still runs, exit 3" "$R '[incomplete]'" i_install
i_notready() { touch "$STUB/notready-chart-kubequery"; run UM_LINES=1; rc 3 "old release broken here"; line INCOMPLETE kubequery-1.2.0 "healthy before upgrade"; noline kubequery-1.2.0 "upgrade to this build"; line PASS k8sosquery-1.5.0 "healthy after rollback"; }
t "[incomplete] the released version is not healthy before the upgrade -> INCOMPLETE, no upgrade" "$R '[incomplete]'" i_notready
i_flap() { touch "$STUB/flap"; run UM_LINES=1 UM_CHARTS=k8sosquery; rc 3 "never healthy long enough"; line INCOMPLETE k8sosquery-1.5.0 "healthy before upgrade"; has "healthy, but not 0 s later" "settle re-check"; }
t "[incomplete] pods ready once, not ready at the settle re-check -> not healthy (no single lucky read)" "$R '[incomplete]'" i_flap
i_digest() {
  printf 'tampered' >> "$T/repo/k8sosquery-1.5.0.tgz"; run UM_LINES=1; rc 3 "package not trusted"
  line INCOMPLETE k8sosquery-1.5.0 "install 1.5.0"; has "does not match the index's sha256" "says why"
  ncalls "helm4 install k8sosquery" 0 "a package that fails its digest is never installed"; line PASS kubequery-1.2.0 "rollback to 1.2.0"
}
t "[incomplete] released package does not match the index's sha256 -> INCOMPLETE, never installed" "$R '[incomplete]'" i_digest
# Regression (Jenkins #69, 2026-12-21): GitHub answers a release download with a 302 redirect and an EMPTY body; curl
# without -L saved 0 bytes and exited 0, so every package "did not match the index's sha256". A fake curl acting like
# GitHub: without -L (also inside -fsSL) / --location it writes an empty file and exits 0; with it, the real curl runs.
gh_curl() {
  local real; real=$(command -v curl); mkdir -p "$T/bin"
  {
    echo '#!/usr/bin/env bash'
    echo 'follow=0; out=""; prev=""'
    echo 'for a in "$@"; do'
    echo '  case $a in --location) follow=1 ;; --*) ;; -*L*) follow=1 ;; esac'
    echo '  [ "$prev" = -o ] && out=$a; prev=$a'
    echo 'done'
    echo 'if [ "$follow" = 0 ] && [ -n "$out" ]; then : > "$out"; exit 0; fi   # 302 + empty body, exit 0'
    echo "exec '$real' \"\$@\""
  } > "$T/bin/curl"
  chmod +x "$T/bin/curl"
}
i_redirect() { gh_curl; run PATH="$T/bin:$PATH"; rc 0 "downloads behind a redirect must work (curl -L)"
  line PASS k8sosquery-1.5.0 "install 1.5.0"; hasnt "does not match the index's sha256" "no false digest error"; }
t "[download] GitHub-style redirect (empty body without -L) -> followed, packages install (regression Jenkins #69)" "$R download" i_redirect
# a curl that "succeeds" with an empty package (index served normally)
i_empty() {
  local real; real=$(command -v curl); mkdir -p "$T/bin"
  {
    echo '#!/usr/bin/env bash'
    echo 'prev=""; for a in "$@"; do [ "$prev" = -o ] && case $a in *.part) : > "$a"; exit 0 ;; esac; prev=$a; done'
    echo "exec '$real' \"\$@\""
  } > "$T/bin/curl"
  chmod +x "$T/bin/curl"
  run PATH="$T/bin:$PATH"; rc 3 "empty package"; line INCOMPLETE k8sosquery-1.5.0 "install 1.5.0"
  has "gave an EMPTY file (a redirect not followed, or the server sent nothing)" "named as empty, not as a digest mismatch"
}
t "[download] package download gives an empty file -> INCOMPLETE 'EMPTY file', not 'sha256 mismatch'" "$R download" i_empty
i_missing() { rm -f "$T/repo/k8sosquery-1.4.0.tgz"; run; rc 3 "download failed"; line INCOMPLETE k8sosquery-1.4.0 "install 1.4.0"; has "download of file://" "names the URL"; }
t "[incomplete] released package cannot be downloaded -> INCOMPLETE for that version, exit 3" "$R '[incomplete]'" i_missing
i_index() { rm -f "$T/repo/index.yaml"; run; rc 3 "nothing to compare with"; line INCOMPLETE setup "released versions from the Helm repo"; ncalls "kind create" 0 "no cluster for nothing"; }
t "[incomplete] Helm repo index cannot be downloaded -> INCOMPLETE, no cluster, exit 3 (never green)" "$R '[incomplete]'" i_index
i_index_bad() { printf 'entries: [\n' > "$T/repo/index.yaml"; run; rc 3 "unreadable"; has "cannot be read" "says so"; ncalls "kind create" 0 "no cluster"; }
t "[incomplete] Helm repo index is not valid YAML -> INCOMPLETE, no cluster" "$R '[incomplete]'" i_index_bad
i_index_none() { printf 'apiVersion: v1\nentries:\n  other: []\n' > "$T/repo/index.yaml"; run; rc 3 "no release"; has "lists no release of k8sosquery" "names the chart"; ncalls "kind create" 0 "no cluster"; }
t "[incomplete] index lists no release of a chart -> INCOMPLETE, no cluster" "$R '[incomplete]'" i_index_none
i_img_old() {
  rm -f "$T/repo/k8sosquery-1.5.0.tgz"; rm -rf "$T/src"; mkdir -p "$T/src"; mk "$T/src" k8sosquery 1.5.0
  sed -i 's/^extraImage: ""/extraImage: evil\/miner:1/' "$T/src/k8sosquery/values.yaml"; helm package "$T/src/k8sosquery" -d "$T/repo" >/dev/null; index
  run UM_LINES=1; rc 3 "refused image"; line INCOMPLETE k8sosquery-1.5.0 "install 1.5.0"; has "docker.io/evil/miner:1" "names the image"
  ncalls "helm4 install k8sosquery" 0 "never installed"
}
t "[incomplete][C1b] released version renders an image not in the allow-list -> INCOMPLETE, not installed" "$R '[C1b]'" i_img_old
i_img_new() {
  sed -i 's/^extraImage: ""/extraImage: evil\/miner:1/' "$T/ws/charts/k8sosquery/values.yaml"
  run UM_LINES=1; rc 3 "refused image"; line INCOMPLETE k8sosquery-1.5.0 "upgrade to this build"; has "this build's k8sosquery chart" "says which side"
  ncalls "helm4 install k8sosquery" 0 "nothing installed"; line PASS kubequery-1.2.0 "rollback to 1.2.0"
}
t "[incomplete][C1b] this build renders an image not in the allow-list -> INCOMPLETE, nothing installed for it" "$R '[C1b]'" i_img_new
i_kind() { touch "$STUB/kind-create-fail"; run UM_LINES=1; rc 3 "agent problem"; line INCOMPLETE k8sosquery-1.5.0 "install 1.5.0"; has "the kind cluster could not be made" "says why"; ncalls "helm4 install" 0 "nothing installed"; }
t "[incomplete] kind cluster cannot be made -> INCOMPLETE for its charts, exit 3" "$R '[incomplete]'" i_kind

# ===================================================================== cache ===
c_cache() {
  run UM_LINES=1; rc 0 "first run downloads"; rm -f "$T"/repo/*.tgz
  run UM_LINES=1; rc 0 "second run uses the cache (packages gone from the repo)"; line PASS k8sosquery-1.5.0 "install 1.5.0"
}
t "[cache] second run installs from the cache, packages are not downloaded again" "$R '[cache]'" c_cache
c_bad() {
  run UM_LINES=1; rc 0 "first run"; for f in "$T"/ws/.cache/um/*.tgz; do printf 'x' >> "$f"; done
  run UM_LINES=1; rc 0 "corrupt cache entry downloaded again"; line PASS k8sosquery-1.5.0 "install 1.5.0"
  local f d   # appended bytes still unpack (gzip ignores trailing garbage): the proof is that the cache holds the right package again
  for f in "$T"/ws/.cache/um/*.tgz; do d=${f%.tgz}; d=${d##*-}
    [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$d" ] || fail_if "cached $(basename "$f") still does not match its digest (was used as is)"; done
}
t "[cache] a cached package that no longer matches its digest is downloaded again (never installed as is)" "$R '[cache]'" c_bad

# ============================================================= UM_CHARTS_DIR ===
# Helm-regression upgrades to tonight's main, unpacked into a folder of the workspace (the workspace charts stay untouched).
d_dir() {
  mkdir -p "$T/ws/.night"; mk "$T/ws/.night" k8sosquery 1.7.0; mk "$T/ws/.night" kubequery 1.4.0
  run UM_LINES=1 UM_CHARTS_DIR=.night; rc 0 "ok"
  has "k8sosquery: this build 1.7.0" "target version read from UM_CHARTS_DIR"; line PASS k8sosquery-1.5.0 "upgraded to 1.7.0"
  grep -q "^helm4 upgrade k8sosquery .night/k8sosquery " "$STUB/calls.log" || fail_if "upgrade must use UM_CHARTS_DIR/<chart>"
  ! grep -q "^helm4 upgrade k8sosquery charts/" "$STUB/calls.log" || fail_if "the workspace charts/ must not be used"
}
t "[UM_CHARTS_DIR] upgrade TO the charts in another folder of the repo (tonight's main) – versions, calls, never charts/" "$R UM_CHARTS_DIR" d_dir
d_bad() {
  run UM_CHARTS_DIR=../x; rc 2 "outside"; has "UM_CHARTS_DIR must be a folder under the repo" "says why"
  run UM_CHARTS_DIR=a/../../x; rc 2 "'..' inside"; run UM_CHARTS_DIR=/abs/charts; rc 2 "absolute"
  run UM_CHARTS_DIR=nope; rc 2 "missing folder"; ncalls "kind create" 0 "nothing made"
}
t "[UM_CHARTS_DIR] '..', absolute path or a missing folder -> exit 2, no cluster" "$R UM_CHARTS_DIR" d_bad

# ================================================================ UM_SLACK ===
# Helm-regression sends $RESULTS_DIR/slack.json ({text}) – only when not green, naming what failed.
s_red() {
  echo "immutable field" > "$STUB/upgrade-fail"; run UM_LINES=1 UM_SLACK=1 BUILD_URL=https://jenkins/job/n/7/; rc 1 "red"
  local tx; tx=$(jq -r .text "$T/res/slack.json" 2>/dev/null)
  grep -qF "RED – 2 check(s) failed" <<<"$tx" || fail_if "Slack text must say RED and how many failed, got: $tx"
  grep -qF "FAIL        upgrade.k8sosquery-1.5.0 | upgrade to this build (1.6.0)" <<<"$tx" || fail_if "Slack text must name the failed check"
  grep -qF "https://jenkins/job/n/7/" <<<"$tx" || fail_if "Slack text must link the build"
}
t "[UM_SLACK] red run with UM_SLACK=1 -> slack.json says RED, names the failed checks, links the build" "$R UM_SLACK" s_red
s_yellow() { touch "$STUB/install-fail-k8sosquery-1.5.0"; run UM_LINES=1 UM_SLACK=1; rc 3 "yellow"
  grep -qF "YELLOW – 1 check(s) could not be run" <<<"$(jq -r .text "$T/res/slack.json" 2>/dev/null)" || fail_if "Slack text must say YELLOW"; }
t "[UM_SLACK] something could not be checked -> slack.json says YELLOW" "$R UM_SLACK" s_yellow
s_green() { mkdir -p "$T/res"; echo '{"text":"old"}' > "$T/res/slack.json"; run UM_LINES=1 UM_SLACK=1; rc 0 "green"
  [ ! -f "$T/res/slack.json" ] || fail_if "green: no Slack message (and last night's must be gone)"; }
t "[UM_SLACK] green -> no slack.json (an old one is removed)" "$R UM_SLACK" s_green
s_off() { echo x > "$STUB/upgrade-fail"; run UM_LINES=1; rc 1 "red"; [ ! -f "$T/res/slack.json" ] || fail_if "without UM_SLACK=1 no Slack message (Helm-automation has its own report)"; }
t "[UM_SLACK] red without UM_SLACK -> no slack.json" "$R UM_SLACK" s_off

# ============================================================ preflight / usage ===
p_docker() { echo 1 > "$STUB/docker-info-rc"; run; rc 2 "cannot start"; has "Docker is not reachable" "says why"; ncalls "kind create" 0 "no cluster"; }
t "[preflight] Docker not reachable -> exit 2, no cluster" "$R '[preflight]'" p_docker
p_usage() {
  run UM_LINES=0; rc 2 "UM_LINES 0"; has "UM_LINES must be 1-5" "names it"
  run UM_LINES=x; rc 2 "UM_LINES x"
  run UM_K8S=1.99; rc 2 "unknown Kubernetes"; has "unknown Kubernetes version" "names it"
  run UM_WAIT=soon; rc 2 "UM_WAIT not a number"
  run UM_WORK=/tmp/elsewhere; rc 2 "work dir outside the repo"; has "UM_WORK must be under the repo" "says why"
  run UM_CHARTS=nope; rc 2 "unknown chart"; has "charts/nope/Chart.yaml not found" "names it"
  OUT=$(cd "$T/ws" && "$SCRIPT" extra 2>&1); RC=$?; rc 2 "no arguments taken"; has "Usage" "usage shown"
  OUT=$(cd "$T" && "$SCRIPT" 2>&1); RC=$?; rc 2 "not the repo root"; has "run from the repo root" "says why"
  ncalls "kind create" 0 "nothing made"
}
t "[usage] bad UM_LINES / UM_K8S / UM_WAIT / UM_WORK / UM_CHARTS, an argument, not the repo root -> exit 2, no cluster" "$R '[usage]'" p_usage

echo
echo "upgrade-matrix tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
