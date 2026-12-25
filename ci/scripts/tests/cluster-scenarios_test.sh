#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/cluster-scenarios.sh (plan piece 6 – cluster scenarios as data on kind), lib/scenario.sh and
# lib/kind.sh, with the stand-in tests/fake-scenario-cluster.sh (kind, docker, helm4, kubectl; real helm renders).
#
# The "customer" is the PR author and the QA lead: a scenario wrongly PROVED is a fake safety net; one wrongly
# failed blocks a good PR; a cluster left behind or the wrong cluster deleted hurts the agent. So every verdict is
# checked both ways, the cluster handling (one at a time, shared per layout, new after a dirty cleanup, all deleted,
# never an empty name) is checked from the calls, and nothing a scenario says may reach a shell.
#
# Fixture chart "app" (namespace app-ns, DaemonSet app-agent [app=agent, tolerates everything], Deployment app-api
# [app=api], CRD widgets.example.com, image uptycs/app:1):
#   main  the agent runs on every node, no command; log "agent started", file /etc/agent/mode = default;
#         ServiceAccount app-ns/app-sa may get/list pods (ClusterRole app-read)
#   PR    + agent.nodeSelector (with) and agent.command; agent.bad: true -> {{ fail "agent.bad is not allowed" }};
#         + agent.proxy -> file /etc/agent/proxy and log line "proxy=<proxy>"; + Role app-cm: app-sa may create
#         configmaps in app-ns
# (the fake cluster reads a pod's log / files from the annotations fake/log / fake/files – see fake-scenario-cluster.sh)
# Run (from the repo root, inside the CI tool image, ~6 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/cluster-scenarios_test.sh          # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of cluster-scenarios.sh, its lib/ next to it> runs against that copy (cluster-scenarios_breaks.sh).
# Each test: Situation, Expect (+ why), Repro.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/cluster-scenarios.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/cluster-scenarios.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-cluster-scenarios.sh}")
LIBDIR=$(dirname "$SCRIPT")/lib
FAKE=$REPO/ci/scripts/tests/fake-scenario-cluster.sh
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()

# ---------------------------------------------------------------- fixture ---
chart() {  # chart <dir> main|pr
  local c=$1/charts/app; mkdir -p "$c/templates" "$c/crds"
  printf 'apiVersion: v2\nname: app\nversion: 0.1.0\n' > "$c/Chart.yaml"
  printf 'image: uptycs/app:1\nagent:\n  nodeSelector: {}\n  command: []\n  bad: false\n  proxy: ""\n  tolerations: [{operator: Exists}]\n' > "$c/values.yaml"
  cat > "$c/templates/rbac.yaml" <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: app-sa
  namespace: app-ns
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: app-read
rules:
  - apiGroups: [""]
    resources: [pods]
    verbs: [get, list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: app-read
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: app-read}
subjects:
  - {kind: ServiceAccount, name: app-sa, namespace: app-ns}
EOF
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: app-ns\n' > "$c/templates/ns.yaml"
  printf 'apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: widgets.example.com\nspec:\n  group: example.com\n' > "$c/crds/widgets.yaml"
  cat > "$c/templates/api.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app-api
  namespace: app-ns
spec:
  replicas: 1
  template:
    metadata:
      labels: {app: api, part: app}
    spec:
      containers:
        - name: api
          image: {{ .Values.image }}
EOF
  if [ "$2" = main ]; then
    cat > "$c/templates/agent.yaml" <<'EOF'
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: app-agent
  namespace: app-ns
spec:
  template:
    metadata:
      labels: {app: agent, part: app}
      annotations:
        fake/log: "agent started"
        fake/files: {{ dict "/etc/agent/mode" "default" | toJson | quote }}
    spec:
      tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
      containers:
        - name: agent
          image: {{ .Values.image }}
EOF
  else
    cat > "$c/templates/role.yaml" <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: app-cm
  namespace: app-ns
rules:
  - apiGroups: [""]
    resources: [configmaps]
    verbs: [create]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: app-cm
  namespace: app-ns
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: app-cm}
subjects:
  - {kind: ServiceAccount, name: app-sa, namespace: app-ns}
EOF
    cat > "$c/templates/agent.yaml" <<'EOF'
{{- if .Values.agent.bad }}{{ fail "agent.bad is not allowed" }}{{ end }}
{{- $files := dict "/etc/agent/mode" "default" }}
{{- with .Values.agent.proxy }}{{ $_ := set $files "/etc/agent/proxy" . }}{{ end }}
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: app-agent
  namespace: app-ns
spec:
  template:
    metadata:
      labels: {app: agent, part: app}
      annotations:
        fake/log: {{ printf "agent started%s" (ternary (printf " proxy=%s" .Values.agent.proxy) "" (ne .Values.agent.proxy "")) | quote }}
        fake/files: {{ $files | toJson | quote }}
    spec:
      tolerations: {{ toJson .Values.agent.tolerations }}
      {{- with .Values.agent.nodeSelector }}
      nodeSelector:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      containers:
        - name: agent
          image: {{ .Values.image }}
          {{- with .Values.agent.command }}
          command: {{ toJson . }}
          {{- end }}
EOF
  fi
}
# scenario <name> <yaml>: $T/sc/<name>.yaml, prints the path
scenario() { mkdir -p "$T/sc"; printf '%s\n' "$2" > "$T/sc/$1.yaml"; echo "$T/sc/$1.yaml"; }
SC_SSD='id: sc-ssd
it: "agent only on the ssd node [spec positive 1]"
chart: app
nodes: {worker: {disk: ssd}, worker2: {}}
values: {agent.nodeSelector: {disk: ssd}}
wait: 10
expect:
  - pods_on: {selector: app=agent, nodes: [worker]}'

# ---------------------------------------------------------------- helpers ---
ERR=""; OUT=""; RC=""
fail_if() { ERR+="  - $1"$'\n'; }
run() {  # run <scenario files...>: the runner on $B $A with the fakes; OUT, RC
  OUT=$(cd "$T" && SCEN_ORIGIN=${ORIGIN:-upstream} RESULTS_DIR="$T/res" SCEN_WORK="$T/work" SCEN_POLL=1 SCEN_NS_WAIT=${NSW:-3} \
        KIND="$T/kind" DOCKER="$T/docker" KIND_TOOL_RUNNER="$T/tool" KIND_POLL=0 KIND_WAIT=2 RUN_ID=t SCEN_READ_SECS=2 \
        "$SCRIPT" "$B" "$A" "$@" 2>&1); RC=$?
}
rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
has() { grep -qF -- "$1" <<<"$OUT" || fail_if "output must contain: $1 ($2)"; }
hasnt() { ! grep -qF -- "$1" <<<"$OUT" || fail_if "output must NOT contain: $1 ($2)"; }
status() {  # status <id> <STATUS> <why>: the report line of that scenario
  grep -qE "^  $2 +$1 " <<<"$OUT" || fail_if "scenario $1 must be $2 ($3), got: $(grep -E "^  [A-Z ]+ +$1 " <<<"$OUT" | sed 's/  */ /g' | head -1)"
}
calls() { grep -c -- "$1" "$STUB/calls.log" 2>/dev/null || true; }
ncalls() { [ "$(calls "$1")" = "$2" ] || fail_if "calls '$1' must happen $2 time(s) ($3), got $(calls "$1")"; }
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; ORIGIN=upstream; NSW=3
  T=$(mktemp -d); B=$T/main; A=$T/pr; chart "$B" main; chart "$A" pr
  export STUB=$T/stub; mkdir -p "$STUB"; : > "$STUB/calls.log"
  for w in kind docker tool; do printf '#!/usr/bin/env bash\nexec "%s" %s "$@"\n' "$FAKE" "$w" > "$T/$w"; chmod +x "$T/$w"; done
  "$fn"
  # every test: no cluster left, never an empty-name delete
  [ -z "$(ls "$STUB/c" 2>/dev/null)" ] || fail_if "clusters left behind: $(ls "$STUB/c")"
  ! grep -q "DANGER" "$STUB/calls.log" || fail_if "kind delete without a name (would delete the default cluster 'kind')"
  if [ -z "$ERR" ]; then echo "PASS  $name"; PASS=$((PASS + 1)); rm -rf "$T"
  else
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output (last 30 lines):"; tail -30 <<<"$OUT" | sed 's/^/    | /'; echo "  work dir kept: $T"
    FAILN=$((FAILN + 1)); FAILED+=("$name")
  fi
}
REPRO="ci/scripts/tests/cluster-scenarios_test.sh"

# ================================================================ usage ===
u_args() { OUT=$(SCEN_ORIGIN=upstream "$SCRIPT" "$B" "$A" 2>&1); RC=$?; rc 2 "no scenario file"; has "Usage" "usage text shown"; }
t "[usage] no scenario file -> exit 2 with the usage text" "$REPRO '[usage]'" u_args
u_origin() { OUT=$(cd "$T" && "$SCRIPT" "$B" "$A" "$(scenario a "$SC_SSD")" 2>&1); RC=$?; rc 2 "where the PR lives must be said"; has "SCEN_ORIGIN must be upstream or fork" "names the missing setting"; ncalls "kind create" 0 "nothing made"; }
t "[usage] SCEN_ORIGIN missing -> exit 2, no cluster (a fork PR must never run by default)" "$REPRO '[usage]'" u_origin
u_file() { run "$T/nope.yaml"; rc 2 "missing scenario file"; has "not found" "names it"; }
t "[usage] scenario file missing -> exit 2" "$REPRO '[usage]'" u_file
u_k8s() { OUT=$(cd "$T" && SCEN_ORIGIN=upstream SCEN_K8S=1.99 "$SCRIPT" "$B" "$A" "$(scenario a "$SC_SSD")" 2>&1); RC=$?; rc 2 "unknown version"; has "unknown Kubernetes version" "named"; }
t "[usage] unknown SCEN_K8S -> exit 2" "$REPRO '[usage]'" u_k8s
p_docker() { echo 1 > "$STUB/docker-info-rc"; run "$(scenario a "$SC_SSD")"; rc 2 "no Docker, no kind"; has "Docker is not reachable" "says why"; ncalls "kind create" 0 "nothing made"
  grep -q 'failures="1"' "$T/res/junit-cluster-scenarios.xml" 2>/dev/null || fail_if "JUnit must hold the preflight failure"; }
t "[preflight] Docker not reachable -> exit 2, no cluster, JUnit failure" "$REPRO '[preflight]'" p_docker

p_kindcache() {  # KIND not given: the pinned binary from the cache (sha256 checked) must be found AND used
  mkdir -p "$T/kc"; cp "$T/kind" "$T/kc/kind-v0.27.0"
  OUT=$(cd "$T" && SCEN_ORIGIN=upstream RESULTS_DIR="$T/res" SCEN_WORK="$T/work" SCEN_POLL=1 SCEN_NS_WAIT=3 KIND_CACHE_DIR="$T/kc" \
        KIND_SHA256=$(sha256sum "$T/kc/kind-v0.27.0" | cut -d' ' -f1) DOCKER="$T/docker" KIND_TOOL_RUNNER="$T/tool" KIND_POLL=0 KIND_WAIT=2 RUN_ID=t \
        env -u KIND "$SCRIPT" "$B" "$A" "$(scenario a "$SC_SSD")" 2>&1); RC=$?
  rc 0 "the cached kind is used for create and delete"; hasnt "unbound variable" "KIND must reach the runner"; ncalls "kind create" 1 "cluster made with it"; }
t "[preflight] KIND not set: cached pinned kind (sha256 ok) found and used for create + delete" "$REPRO '[preflight]'" p_kindcache
p_kindbad() { mkdir -p "$T/kc"; cp "$T/kind" "$T/kc/kind-v0.27.0"
  OUT=$(cd "$T" && SCEN_ORIGIN=upstream RESULTS_DIR="$T/res" SCEN_WORK="$T/work" KIND_CACHE_DIR="$T/kc" KIND_SHA256=0000 KIND_URL="file:///nonexistent" \
        DOCKER="$T/docker" KIND_TOOL_RUNNER="$T/tool" RUN_ID=t env -u KIND "$SCRIPT" "$B" "$A" "$(scenario a "$SC_SSD")" 2>&1); RC=$?
  rc 2 "a kind whose sha256 does not match is never run"; has "sha256" "says why"; ncalls "kind create" 0 "no cluster"; }
t "[preflight][neg] cached kind with the wrong sha256, download fails -> exit 2, kind never run" "$REPRO '[preflight]'" p_kindbad

# ============================================================== verdicts ===
v_proved() { run "$(scenario a "$SC_SSD")"; rc 0 "PR places the agent on the ssd node only, main everywhere"
  status sc-ssd PROVED "passes on the PR, fails on main"; has "pods on [control-plane, worker, worker2], want exactly [worker]" "main's real placement is shown"
  [ -s "$T/res/cluster-scenarios.txt" ] || fail_if "report text must be written"; grep -q 'tests="1"' "$T/res/junit-cluster-scenarios.xml" && grep -q 'failures="0"' "$T/res/junit-cluster-scenarios.xml" \
    && grep -q 'skipped="0"' "$T/res/junit-cluster-scenarios.xml" || fail_if "JUnit: 1 test, passed (not failed, not skipped)"; }
t "[verdict] nodeSelector scenario -> PROVED (PR: worker only; main: every node), exit 0" "$REPRO '[verdict]'" v_proved
v_main() { run "$(scenario a 'id: sc-api
it: "api runs [spec positive 1]"
chart: app
wait: 10
expect:
  - pods_running: {selector: app=api, count: 1}')"
  rc 1 "a scenario that proves nothing fails the run"; status sc-api "PASSES ON MAIN" "main runs the api too"; }
t "[verdict][neg] scenario that also passes on main -> PASSES ON MAIN, exit 1" "$REPRO '[verdict]'" v_main
v_bs() { run "$(scenario a 'id: sc-api
it: "api still runs [spec negative 1] [baseline-same]"
chart: app
wait: 10
expect:
  - pods_running: {selector: app=api, min: 1}')"
  rc 0 "baseline-same and same on main is right"; status sc-api PROVED "[baseline-same] passes on both"; has "passes on the PR and on main" "reason"; }
t "[verdict] [baseline-same] passing on PR and main -> PROVED" "$REPRO '[verdict]'" v_bs
v_bsdiff() { run "$(scenario a "$(sed 's/\[spec positive 1\]/[spec edge 1] [baseline-same]/' <<<"$SC_SSD")")"
  rc 1 "the claim 'same as main' is wrong"; status sc-ssd "DIFFERS ON MAIN" "main puts the agent everywhere"; }
t "[verdict][neg] [baseline-same] but main behaves differently -> DIFFERS ON MAIN" "$REPRO '[verdict]'" v_bsdiff
v_prfail() { run "$(scenario a "$(sed 's/nodes: \[worker\]/nodes: [worker2]/' <<<"$SC_SSD")")"
  rc 1 "the PR does not do it"; status sc-ssd "FAILS ON PR" "agent is on worker, not worker2"; has "pods on [worker], want exactly [worker2]" "what the PR really did is shown"; }
t "[verdict][neg] PR does not do what the scenario expects -> FAILS ON PR, shows the real placement" "$REPRO '[verdict]'" v_prfail
v_nomain() { rm -rf "$B/charts/app"; run "$(scenario a "$SC_SSD")"; rc 0 "a new chart: not on main = fails on main"; status sc-ssd PROVED "new chart"
  ncalls "helm4 install sc1 $T/work/main" 0 "nothing to install on main"; }
t "[verdict][edge] chart created by the PR (absent on main) -> PROVED" "$REPRO '[verdict]'" v_nomain
v_nopr() { rm -rf "$A/charts/app"; run "$(scenario a "$SC_SSD")"; rc 1 "chart missing in the PR"; status sc-ssd "FAILS ON PR" "nothing to install"; has "the chart does not exist in the PR code" "reason"; }
t "[verdict][neg] chart absent in the PR code -> FAILS ON PR" "$REPRO '[verdict]'" v_nopr
v_order() { run "$(scenario a "$SC_SSD")"
  local m p; m=$(grep -n "helm4 install sc1 $T/work/main" "$STUB/calls.log" | head -1 | cut -d: -f1); p=$(grep -n "helm4 install sc1 $T/work/pr" "$STUB/calls.log" | head -1 | cut -d: -f1)
  [ -n "$m" ] && [ -n "$p" ] && [ "$m" -lt "$p" ] || fail_if "main must be installed first, then the PR (lines $m / $p)"
  ncalls "helm4 uninstall sc1" 2 "each side uninstalled"; ncalls "kubectl delete -f $T/work/main/charts/app/crds" 1 "main's CRDs removed before the PR side (Helm keeps CRDs)"; }
t "[verdict] main side first, each side uninstalled and its CRDs deleted" "$REPRO '[verdict]'" v_order

# ================================================================ checks ===
c_install() { run "$(scenario a 'id: sc-bad
it: "agent.bad refused [spec negative 1]"
chart: app
values: {agent.bad: true}
expect:
  - install_fails: {message: "agent.bad is not allowed"}')"
  rc 0 "PR refuses, main accepts"; status sc-bad PROVED "install_fails"; has "FAIL install_fails: the install worked" "main installed it"; }
t "[check] install_fails: PR refuses the value, main installs -> PROVED" "$REPRO '[check]'" c_install
c_installmsg() { run "$(scenario a 'id: sc-bad
it: "agent.bad refused [spec negative 1]"
chart: app
values: {agent.bad: true}
expect:
  - install_fails: {message: "something else"}')"
  rc 1 "it failed, but for another reason"; status sc-bad "FAILS ON PR" "wrong message"; has "not with 'something else'" "says it"; }
t "[check][neg] install_fails with another message -> FAILS ON PR" "$REPRO '[check]'" c_installmsg
c_installbroken() { echo "boom" > "$STUB/install-fail"; run "$(scenario a "$SC_SSD")"; rc 1 "install fails on both"; status sc-ssd "FAILS ON PR" "PR install fails"; has "helm4 install failed" "the install error"; }
t "[check][neg] install fails when it should not -> FAILS ON PR with helm's error" "$REPRO '[check]'" c_installbroken
c_field() { run "$(scenario a 'id: sc-cmd
it: "command given [spec positive 1]"
chart: app
values: {agent.command: [/bin/agent, --x]}
wait: 10
expect:
  - field_equals: {kind: DaemonSet, name: app-agent, namespace: app-ns, path: "spec.template.spec.containers[0].command", value: [/bin/agent, --x]}')"
  rc 0 "PR sets the command, main does not"; status sc-cmd PROVED "field_equals"; has 'command = null, want ["/bin/agent","--x"]' "main's value shown"; }
t "[check] field_equals on the live DaemonSet -> PROVED, main's value shown" "$REPRO '[check]'" c_field
c_fieldkey() { run "$(scenario a 'id: sc-lbl
it: "label [spec positive 1] [baseline-same]"
chart: app
wait: 10
expect:
  - field_equals: {kind: DaemonSet, name: app-agent, path: "spec.template.metadata.labels[\"app\"]", value: agent}')"
  rc 0 "[\"key\"] path form"; status sc-lbl PROVED "same on both"; }
t "[check][edge] field_equals path with [\"key\"] and no namespace" "$REPRO '[check]'" c_fieldkey
c_objects() { run "$(scenario a 'id: sc-obj
it: "objects [spec positive 1] [baseline-same]"
chart: app
wait: 10
expect:
  - object_exists: {kind: CustomResourceDefinition, name: widgets.example.com}
  - object_exists: {kind: Deployment, name: app-api, namespace: app-ns}
  - object_absent: {kind: Deployment, name: app-other}')"
  rc 0 "the CRD and the Deployment exist on both"; status sc-obj PROVED "objects"; }
t "[check] object_exists (CRD from crds/, namespaced) / object_absent -> PROVED" "$REPRO '[check]'" c_objects
c_kind() { run "$(scenario a 'id: sc-kind
it: "typo [spec negative 1] [baseline-same]"
chart: app
wait: 10
expect:
  - object_absent: {kind: Widgetz, name: x}')"
  rc 1 "a kind the cluster does not know is an error, never 'absent'"; status sc-kind "FAILS ON PR" "typo"; has "doesn't have a resource type" "the cluster's answer shown"; }
t "[check][neg] object_absent with a kind the cluster does not know -> fails (a typo never passes)" "$REPRO '[check]'" c_kind
c_noton() { run "$(scenario a 'id: sc-not
it: "agent not on worker2 [spec positive 1]"
chart: app
nodes: {worker: {disk: ssd}, worker2: {}}
values: {agent.nodeSelector: {disk: ssd}}
wait: 10
expect:
  - not_on: {selector: app=agent, nodes: [worker2, control-plane]}')"
  rc 0 "PR keeps the agent off worker2"; status sc-not PROVED "not_on"; }
t "[check] not_on -> PROVED (main has the agent there)" "$REPRO '[check]'" c_noton
c_settle() { touch "$STUB/unsettled"; run "$(scenario a 'id: sc-not
it: "agent not on worker2 [spec positive 1]"
chart: app
nodes: {worker: {disk: ssd}, worker2: {}}
values: {agent.nodeSelector: {disk: ssd}}
wait: 10
expect:
  - not_on: {selector: app=agent, nodes: [worker2]}')"
  rc 1 "workloads never settle: a negative check must not pass early"; status sc-not "FAILS ON PR" "never settled"; has "workloads not settled" "says why"; }
t "[check][neg] workloads not settled -> nothing passes (not_on cannot pass before pods exist)" "$REPRO '[check]'" c_settle
c_ready() { touch "$STUB/pods-notready"; run "$(scenario a 'id: sc-api
it: "api ready [spec positive 1] [baseline-same]"
chart: app
wait: 10
expect:
  - pods_running: {selector: app=api, min: 1}')"
  rc 1 "pods not ready"; status sc-api "FAILS ON PR" "0 ready"; has "0 ready of 1" "count shown"; }
t "[check][neg] pods_running with pods not ready -> fails, counts shown" "$REPRO '[check]'" c_ready
c_count() { run "$(scenario a 'id: sc-cnt
it: "one agent per node [spec positive 1] [baseline-same]"
chart: app
nodes: {worker: {}}
wait: 10
expect:
  - pods_running: {selector: app=agent, count: 2}')"
  rc 0 "2 nodes, tolerates the control-plane taint"; status sc-cnt PROVED "count"; }
t "[check] pods_running count = one agent per node (control-plane tolerated)" "$REPRO '[check]'" c_count
c_countneg() { run "$(scenario a 'id: sc-cnt
it: "one agent [spec positive 1] [baseline-same]"
chart: app
nodes: {worker: {}}
wait: 10
expect:
  - pods_running: {selector: app=agent, count: 1}')"
  rc 1 "count is exact: 2 agents is not 1"; status sc-cnt "FAILS ON PR" "two agents"; has "2 ready of 2, want exactly 1" "counts shown"; }
t "[check][neg] pods_running count is exact (2 pods, want 1) -> fails" "$REPRO '[check]'" c_countneg
c_fieldneg() { run "$(scenario a 'id: sc-cmd
it: "command given [spec positive 1]"
chart: app
values: {agent.command: [/bin/agent]}
wait: 10
expect:
  - field_equals: {kind: DaemonSet, name: app-agent, namespace: app-ns, path: "spec.template.spec.containers[0].command", value: [/bin/other]}')"
  rc 1 "wrong expected value"; status sc-cmd "FAILS ON PR" "value differs"; has 'command = ["/bin/agent"], want ["/bin/other"]' "both values shown"; }
t "[check][neg] field_equals with another value -> FAILS ON PR, both values shown" "$REPRO '[check]'" c_fieldneg
c_absentneg() { run "$(scenario a 'id: sc-abs
it: "no api [spec positive 1]"
chart: app
wait: 10
expect:
  - object_absent: {kind: Deployment, name: app-api}')"
  rc 1 "the Deployment is there"; status sc-abs "FAILS ON PR" "present"; has "app-api: there (in app-ns)" "where it is"; }
t "[check][neg] object_absent of an object that exists -> fails" "$REPRO '[check]'" c_absentneg
c_existsneg() { run "$(scenario a 'id: sc-ex
it: "other [spec positive 1]"
chart: app
wait: 10
expect:
  - object_exists: {kind: Deployment, name: app-other}')"
  rc 1 "no such Deployment"; status sc-ex "FAILS ON PR" "absent"; has "app-other: not there" "said"; }
t "[check][neg] object_exists of an object that does not exist -> fails" "$REPRO '[check]'" c_existsneg
c_big() { touch "$STUB/many-pods"; run "$(scenario a "$SC_SSD")"; rc 0 "a big real-cluster pod list must still be judged"
  status sc-ssd PROVED "4000 other pods do not matter"; hasnt "Argument list too long" "cluster answers go through files"; }
t "[check][edge] big pod list (4000 kube-system pods, as on a real cluster) -> still judged" "$REPRO '[check]'" c_big
c_selector() { run "$(scenario a 'id: sc-sel
it: "api stays on worker [spec negative 1] [baseline-same]"
chart: app
nodes: {worker: {disk: ssd}, worker2: {}}
values: {agent.nodeSelector: {disk: ssd}}
wait: 10
expect:
  - pods_on: {selector: app=api, nodes: [worker]}')"
  rc 0 "only the api pod counts – the agent (everywhere on main) must not"; status sc-sel PROVED "selector respected"; }
t "[check] the selector picks only its pods (agent pods elsewhere do not count)" "$REPRO '[check]'" c_selector
c_down() { touch "$STUB/kubectl-down"; run "$(scenario a "$SC_SSD")"; rc 3 "cannot read the cluster: not a chart verdict"; status sc-ssd INCOMPLETE "cluster unreachable"; }
t "[check][edge] cluster unreadable -> INCOMPLETE (exit 3), never PROVED or FAILS" "$REPRO '[check]'" c_down

# ================================================ checks added in step 1a ===
# pod_logs / container_file / can_i (lib/scenario.sh reads). The "customer" view: a PR that promises "the proxy
# reaches the agent" or "the agent may now create ConfigMaps" is PROVED only when the live pod / API server says so,
# and a read that fails can never count as "the text is not there".
SC_PROXY_LOG='id: sc-plog
it: "proxy set -> the agent log shows it [spec positive 1]"
chart: app
values: {agent.proxy: "http://p:3128"}
wait: 10
expect:
  - pod_logs: {selector: app=agent, contains: "proxy=http://p:3128"}'
SC_PROXY_FILE='id: sc-pfile
it: "proxy set -> /etc/agent/proxy in the agent [spec positive 1]"
chart: app
values: {agent.proxy: "http://p:3128"}
wait: 10
expect:
  - container_file: {selector: app=agent, path: /etc/agent/proxy, contains: "http://p:3128"}'
n_logs() { run "$(scenario a "$SC_PROXY_LOG")"; rc 0 "PR logs the proxy, main does not"; status sc-plog PROVED "pod_logs contains"
  has 'log contains "proxy=http://p:3128": ok in 1 of 1 pod(s)' "the PR side shows every pod read"
  has 'ok in 0 of 1 pod(s) – app-agent-control-plane@control-plane: does not have it' "main's pod is named with its answer"; }
t "[check][1a] pod_logs contains: PR logs the proxy, main does not -> PROVED, every pod named" "$REPRO '[1a]'" n_logs
n_bigread() { touch "$STUB/many-pods"; run "$(scenario a "$SC_PROXY_LOG")"; rc 0 "a big real-cluster pod list must not stop the log read"
  status sc-plog PROVED "only the agent pods are read, 4000 others do not matter"; hasnt "Argument list too long" "the pod list goes through a file"; }
t "[check][1a][edge] big pod list (4000 kube-system pods) with a pod_logs check -> still PROVED" "$REPRO '[1a]'" n_bigread
n_logsneg() { run "$(scenario a "$(sed 's/contains: "proxy=http:\/\/p:3128"/contains: "proxy=http:\/\/other:1"/' <<<"$SC_PROXY_LOG")")"
  rc 1 "text not in the log"; status sc-plog "FAILS ON PR" "wrong text"; has "does not have it" "says the pod lacks it"; }
t "[check][1a][neg] pod_logs contains a text the log does not have -> FAILS ON PR" "$REPRO '[1a]'" n_logsneg
n_logsnot() { run "$(scenario a 'id: sc-nopanic
it: "agent never panics [spec negative 1] [baseline-same]"
chart: app
wait: 10
expect:
  - pod_logs: {selector: app=agent, not_contains: "panic"}')"
  rc 0 "neither side logs panic"; status sc-nopanic PROVED "not_contains on both"; has 'must not contain "panic": ok in 1 of 1' "said"; }
t "[check][1a] pod_logs not_contains, true on PR and main ([baseline-same]) -> PROVED" "$REPRO '[1a]'" n_logsnot
n_logsnotneg() { run "$(scenario a 'id: sc-nostart
it: "x [spec negative 1] [baseline-same]"
chart: app
wait: 10
expect:
  - pod_logs: {selector: app=agent, not_contains: "agent started"}')"
  rc 1 "the text IS in the log"; status sc-nostart "FAILS ON PR" "present"; has "has it" "the pod that has it is named"; }
t "[check][1a][neg] pod_logs not_contains a text the log has -> FAILS ON PR" "$REPRO '[1a]'" n_logsnotneg
n_nopod() { run "$(scenario a 'id: sc-none
it: "x [spec negative 1] [baseline-same]"
chart: app
wait: 10
expect:
  - pod_logs: {selector: app=nothing, not_contains: "panic"}
  - container_file: {selector: app=nothing, path: /etc/agent/mode, not_contains: "x"}')"
  rc 1 "no pod read = no proof, even for 'must not contain'"; status sc-none "FAILS ON PR" "no pod"
  has "app=nothing: no pod to read log from" "pod_logs says it"; has "app=nothing: no pod to read /etc/agent/mode from" "container_file says it"; }
t "[check][1a][neg] no pod matches: not_contains must NOT pass on nothing (pod_logs and container_file)" "$REPRO '[1a]'" n_nopod
n_logsfail() { touch "$STUB/logs-fail"; run "$(scenario a 'id: sc-nopanic
it: "agent never panics [spec negative 1] [baseline-same]"
chart: app
wait: 10
expect:
  - pod_logs: {selector: app=agent, not_contains: "panic"}')"
  rc 1 "an unreadable log is no proof that panic is absent"; status sc-nopanic "FAILS ON PR" "read failed"
  has "log: could not read in app-agent-control-plane (Error from server" "kubectl's own error shown"; }
t "[check][1a][neg] log cannot be read -> fails with kubectl's error (never 'text absent')" "$REPRO '[1a]'" n_logsfail
n_logsall() { run "$(scenario a 'id: sc-all
it: "every app pod says started [spec positive 1] [baseline-same]"
chart: app
wait: 10
expect:
  - pod_logs: {selector: part=app, contains: "agent started"}')"
  rc 1 "the api pod does not log it: EVERY matching pod must"; status sc-all "FAILS ON PR" "one pod lacks it"
  has "ok in 1 of 2 pod(s)" "counts shown"; }
t "[check][1a][neg] pod_logs: every matching pod must have the text (1 of 2 -> fails)" "$REPRO '[1a]'" n_logsall
n_file() { run "$(scenario a "$SC_PROXY_FILE")"; rc 0 "PR writes the proxy file, main has none"; status sc-pfile PROVED "container_file"
  has "/etc/agent/proxy: could not read in app-agent-control-plane (cat: can't open '/etc/agent/proxy'" "main: the missing file is named"
  grep -qx "exec-args cat /etc/agent/proxy" "$STUB/calls.log" || fail_if "the only command in the pod must be: cat <path> (got: $(grep exec-args "$STUB/calls.log" | head -1))"; }
t "[check][1a] container_file contains: PR has the proxy file, main not -> PROVED; only 'cat <path>' runs" "$REPRO '[1a]'" n_file
n_filenot() { run "$(scenario a 'id: sc-nofile
it: "x [spec negative 1] [baseline-same]"
chart: app
wait: 10
expect:
  - container_file: {selector: app=agent, path: /etc/agent/proxy, not_contains: "http"}')"
  rc 1 "a missing file is not 'the text is absent'"; status sc-nofile "FAILS ON PR" "unreadable"; has "could not read" "says it"; }
t "[check][1a][neg] container_file not_contains on a file that does not exist -> fails (never passes)" "$REPRO '[1a]'" n_filenot
n_filectr() { run "$(scenario a "$(sed 's/selector: app=agent, path/selector: app=agent, container: agent, path/' <<<"$SC_PROXY_FILE")")"
  rc 0 "the named container works"; status sc-pfile PROVED "container given"
  run "$(scenario a "$(sed 's/selector: app=agent, path/selector: app=agent, container: sidecar, path/' <<<"$SC_PROXY_FILE")")"
  rc 1 "no such container"; status sc-pfile "FAILS ON PR" "wrong container"; has "container sidecar is not valid" "kubectl's answer"; }
t "[check][1a] container_file with container: right one -> PROVED, missing one -> fails with the reason" "$REPRO '[1a]'" n_filectr
n_execfail() { touch "$STUB/exec-fail"; run "$(scenario a "$SC_PROXY_FILE")"; rc 1 "exec broken"; status sc-pfile "FAILS ON PR" "unreadable"
  has "unable to upgrade connection" "the error shown"; }
t "[check][1a][neg] kubectl exec fails -> FAILS ON PR with the error" "$REPRO '[1a]'" n_execfail
n_hang() { touch "$STUB/exec-hang"; local t0=$SECONDS; run "$(scenario a "$SC_PROXY_FILE")"; rc 1 "no answer"
  status sc-pfile "FAILS ON PR" "timed out"; has "no answer within 2 s" "says it"
  [ $((SECONDS - t0)) -lt 60 ] || fail_if "a pod that never answers must not hold the run ($((SECONDS - t0)) s)"; }
t "[check][1a][edge] kubectl exec never answers -> stopped after the time limit, fails" "$REPRO '[1a]'" n_hang
n_big() { run "$(scenario a 'id: sc-big
it: "big file [spec positive 1] [baseline-same]"
chart: app
wait: 10
expect:
  - container_file: {selector: app=agent, path: /big, contains: "big file line"}')"
  rc 0 "a 3 MB file is read up to 1 MiB and judged"; status sc-big PROVED "cut, not an error"; has "(first 1 MiB read)" "the cut is shown"
  [ "$(wc -c < "$T/res/cluster-scenarios.txt" 2>/dev/null || echo 9999999)" -lt 20000 ] || fail_if "the file content must not end up in the report"; }
t "[check][1a][edge] big file (3 MB) -> read up to 1 MiB, judged, cut shown" "$REPRO '[1a]'" n_big
n_cani() { run "$(scenario a 'id: sc-cm
it: "app-sa may create configmaps in app-ns [spec positive 1]"
chart: app
wait: 10
expect:
  - can_i: {serviceaccount: app-ns/app-sa, verb: create, resource: configmaps, namespace: app-ns, want: "yes"}')"
  rc 0 "PR adds the Role"; status sc-cm PROVED "can_i yes"
  has "app-ns/app-sa may create configmaps in app-ns: no, want yes" "main's answer"; has "app-ns/app-sa may create configmaps in app-ns: yes, want yes" "PR's answer"; }
t "[check][1a] can_i: PR gives a new right, main not -> PROVED, both answers shown" "$REPRO '[1a]'" n_cani
n_canino() { run "$(scenario a 'id: sc-rights
it: "app-sa reads pods, deletes nothing [spec negative 1] [baseline-same]"
chart: app
wait: 10
expect:
  - can_i: {serviceaccount: app-ns/app-sa, verb: list, resource: pods, want: "yes"}
  - can_i: {serviceaccount: app-ns/app-sa, verb: delete, resource: pods, namespace: app-ns, want: "no"}
  - can_i: {serviceaccount: app-ns/app-sa, verb: list, group: apps, resource: pods, want: "no"}
  - can_i: {serviceaccount: other-ns/app-sa, verb: list, resource: pods, want: "no"}')"
  rc 0 "cluster-wide yes, delete no, other group no, same name in another namespace no"; status sc-rights PROVED "rights"
  has "may list pods in all namespaces: yes, want yes" "cluster-wide question"; has "may list apps/pods in all namespaces: no, want no" "group is part of the question"; }
t "[check][1a] can_i: yes / no / group / other namespace's ServiceAccount -> all judged right" "$REPRO '[1a]'" n_canino
n_canineg() { run "$(scenario a 'id: sc-rd
it: "x [spec negative 1] [baseline-same]"
chart: app
wait: 10
expect:
  - can_i: {serviceaccount: app-ns/app-sa, verb: get, resource: pods, want: "no"}')"
  rc 1 "the right exists"; status sc-rd "FAILS ON PR" "allowed"; has "may get pods in all namespaces: yes, want no" "answer shown"; }
t "[check][1a][neg] can_i want no, but the API server says yes -> FAILS ON PR" "$REPRO '[1a]'" n_canineg
n_sarfail() { touch "$STUB/sar-fail"; run "$(scenario a 'id: sc-rd
it: "x [spec negative 1] [baseline-same]"
chart: app
wait: 10
expect:
  - can_i: {serviceaccount: app-ns/app-sa, verb: delete, resource: pods, want: "no"}')"
  rc 1 "no answer is never 'no'"; status sc-rd "FAILS ON PR" "refused"; has "could not ask the API server (Error from server (Forbidden)" "the refusal shown"; }
t "[check][1a][neg] the API server refuses the question -> fails (never counted as 'no')" "$REPRO '[1a]'" n_sarfail
n_inject() { run "$(scenario a 'id: sc-x
it: "x [spec positive 1]"
chart: app
wait: 10
expect:
  - container_file: {selector: app=agent, path: "/etc/x;touch '"$T"'/pwned", contains: "$(touch '"$T"'/pwned)"}
  - pod_logs: {selector: app=agent, container: "a;b", contains: "x"}
  - can_i: {serviceaccount: "app-ns/app-sa;id", verb: get, resource: pods, want: "yes", user: admin}')" "$(scenario b "$SC_PROXY_FILE")"
  [ ! -e "$T/pwned" ] || fail_if "a scenario value reached a shell"; status sc-x INVALID "refused before anything runs"
  has "path is an absolute file path" "path refused"; has "container is a container name" "container refused"
  has "serviceaccount is <namespace>/<name>" "serviceaccount refused"; has "can_i: unknown parameter user" "no way to ask for another user"
  status sc-pfile PROVED "a valid scenario next to it still runs"
  ! grep -q "exec-args .*pwned" "$STUB/calls.log" || fail_if "the bad path must never reach kubectl exec"; }
t "[safety][1a] shell text / other user in the new checks -> INVALID, nothing run, valid one still runs" "$REPRO '[1a]'" n_inject

# ================================================================= taints (1b) ===
# taints: kind puts them on the node when it makes it (JoinConfiguration patch); right after, the runner checks the
# nodes really carry them – a scenario judged on a cluster without its taints would prove nothing (INCOMPLETE).
# Fixture: main's agent tolerates only the control-plane taint; the PR's agent takes agent.tolerations.
TOL_CP='{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}'
SC_TAINT="id: sc-taint
it: \"agent tolerates the dedicated node [spec positive 1]\"
chart: app
nodes: {worker: {}, worker2: {}}
taints: {worker: [{key: dedicated, value: osquery, effect: NoSchedule}]}
values: {agent.tolerations: [$TOL_CP, {key: dedicated, operator: Equal, value: osquery, effect: NoSchedule}]}
wait: 10
expect:
  - pods_on: {selector: app=agent, nodes: [control-plane, worker, worker2]}"
b_proved() { run "$(scenario a "$SC_TAINT")"; rc 0 "the PR tolerates the taint, main does not"; status sc-taint PROVED "taint respected on main, tolerated on PR"
  has "pods on [control-plane, worker2], want exactly [control-plane, worker, worker2]" "main's agent stays off the tainted worker"; }
t "[check][1b] taint on worker: PR tolerates it, main does not -> PROVED" "$REPRO '[1b]'" b_proved
b_value() { run "$(scenario a "$(sed 's/operator: Equal, value: osquery/operator: Equal, value: other/' <<<"$SC_TAINT")")"
  rc 1 "a toleration for another value does not tolerate"; status sc-taint "FAILS ON PR" "wrong value"; }
t "[check][1b][neg] toleration with another value -> FAILS ON PR (pod kept off)" "$REPRO '[1b]'" b_value
b_effect() { run "$(scenario a "$(sed '/^values:/s/value: osquery, effect: NoSchedule}]}$/value: osquery, effect: NoExecute}]}/' <<<"$SC_TAINT")")"
  rc 1 "a toleration for another effect does not tolerate"; status sc-taint "FAILS ON PR" "wrong effect"; }
t "[check][1b][neg] toleration with another effect -> FAILS ON PR" "$REPRO '[1b]'" b_effect
b_exists() { run "$(scenario a "$(sed 's/{key: dedicated, operator: Equal, value: osquery, effect: NoSchedule}/{key: dedicated, operator: Exists}/' <<<"$SC_TAINT")")"
  rc 0 "Exists with the key (no value, no effect) tolerates every dedicated taint"; status sc-taint PROVED "Exists"; }
t "[check][1b][edge] toleration operator Exists with only the key -> PROVED" "$REPRO '[1b]'" b_exists
b_prefer() { run "$(scenario a "$(sed 's/^taints: .*/taints: {worker: [{key: dedicated, value: osquery, effect: PreferNoSchedule}]}/' <<<"$SC_TAINT")")"
  rc 1 "PreferNoSchedule never keeps a pod off: main passes too"; status sc-taint "PASSES ON MAIN" "proves nothing"; }
t "[check][1b][edge] PreferNoSchedule taint keeps nobody off -> PASSES ON MAIN (proves nothing)" "$REPRO '[1b]'" b_prefer
b_noton() { run "$(scenario a "id: sc-off
it: \"no agent on the NoExecute node without a toleration [spec negative 1] [baseline-same]\"
chart: app
nodes: {worker: {}, worker2: {}}
taints: {worker2: [{key: gpu, effect: NoExecute}]}
values: {agent.tolerations: [$TOL_CP]}
wait: 10
expect:
  - not_on: {selector: app=agent, nodes: [worker2]}
  - pods_on: {selector: app=agent, nodes: [control-plane, worker]}")"
  rc 0 "no toleration, no pod – on both sides"; status sc-off PROVED "[baseline-same], taint without a value"; }
t "[check][1b] taint without a value on worker2, no toleration -> pod kept off on both ([baseline-same])" "$REPRO '[1b]'" b_noton
b_lost() { touch "$STUB/taints-lost"; run "$(scenario a "$SC_TAINT")"; rc 3 "a cluster without the asked taint is a cluster problem"
  status sc-taint INCOMPLETE "never judged on the wrong cluster"
  has "the nodes do not carry the scenario's taints: worker: taint dedicated=osquery:NoSchedule missing (node has: none)" "the missing taint is named"
  ncalls "helm4 install" 0 "nothing installed on the wrong cluster"
  [ "$(calls 'kind create')" = "$(calls 'kind delete')" ] || fail_if "every cluster made must be deleted ($(calls 'kind create') made, $(calls 'kind delete') deleted)"; }
t "[check][1b][neg] kind makes the nodes without the taints -> INCOMPLETE, missing taint named, nothing installed" "$REPRO '[1b]'" b_lost
b_changed() { local f; for f in value effect; do echo "$f" > "$STUB/taints-changed"; : > "$STUB/calls.log"; run "$(scenario a "$SC_TAINT")"
    rc 3 "a taint with another $f is not the asked taint"; status sc-taint INCOMPLETE "$f differs"
    has "worker: taint dedicated=osquery:NoSchedule missing (node has: dedicated=$([ $f = value ] && echo changed:NoSchedule || echo osquery:NoExecute))" "what the node has instead is shown"; done; }
t "[check][1b][neg] kind sets the taint with another value / effect -> INCOMPLETE, both shown" "$REPRO '[1b]'" b_changed
b_down() { local f; f=$(scenario a "$SC_TAINT"); "$LIBDIR/scenario.sh" validate "$T/vw" "$f" > /dev/null 2>&1
  printf 'cluster: x\n' > "$T/kc"; touch "$STUB/kubectl-down"
  OUT=$(KUBECONFIG="$T/kc" "$FAKE" tool "$LIBDIR/scenario.sh" taints "$T/vw/s/1/scenario.json" x 2>&1); RC=$?
  rc 2 "nodes that cannot be read are never 'taints ok'"; has "kubectl get nodes:" "says why"; }
t "[check][1b][neg] nodes cannot be read for the taint check -> exit 2, never ok" "$REPRO '[1b]'" b_down
b_share() { run "$(scenario a "$SC_TAINT")" "$(scenario b "$(sed 's/sc-taint/sc-taint2/' <<<"$SC_TAINT")")" \
    "$(scenario c "$(sed 's/sc-taint/sc-taint3/; s/key: dedicated, value: osquery/key: dedicated, value: kq/; s/operator: Equal, value: osquery/operator: Equal, value: kq/' <<<"$SC_TAINT")")" \
    "$(scenario d "$(sed -n '/^taints:/!p' <<<"$SC_TAINT" | sed 's/sc-taint/sc-plain/; s/ \[spec positive 1\]/ [spec positive 1] [baseline-same]/')")"
  rc 0 "all proved"; ncalls "kind create" 3 "same taints share a cluster; another taint value or no taint = its own cluster"; }
t "[cluster][1b] same taints share one cluster; other taints / none get their own" "$REPRO '[1b]'" b_share
b_layout() { local f; f=$(scenario v "$SC_TAINT"); "$LIBDIR/scenario.sh" validate "$T/vw" "$f" > /dev/null 2>&1
  OUT=$(yq -o=json -I0 '[.nodes[] | .kubeadmConfigPatches // [] | length]' "$T/vw/s/1/layout" 2>&1)
  [ "$OUT" = '[0,1,0]' ] || fail_if "only worker (the 2nd node) gets a patch, got: $OUT"
  OUT=$(yq -o=json -I0 '.nodes[1].kubeadmConfigPatches[0] | from_yaml | [.kind, .nodeRegistration.taints]' "$T/vw/s/1/layout" 2>&1)
  [ "$OUT" = '["JoinConfiguration",[{"key":"dedicated","value":"osquery","effect":"NoSchedule"}]]' ] \
    || fail_if "worker's patch is a JoinConfiguration with exactly its taint, got: $OUT"; }
t "[cluster][1b] the kind config gives only the tainted worker its taint (JoinConfiguration patch)" "$REPRO '[1b]'" b_layout
b_old() { run "$(scenario a "$SC_SSD")"; rc 0 "a scenario without taints works as before"
  OUT=$(cat "$T/work/s/1/layout" 2>/dev/null; true); ! grep -q kubeadmConfigPatches <<<"$OUT" || fail_if "no taints -> no patch in the kind config"; }
t "[cluster][1b][edge] scenario without taints -> runs as before, no patch in the kind config" "$REPRO '[1b]'" b_old

# ======================================================= image download (fix 1) ===
# An image that cannot be downloaded (ErrImagePull / ImagePullBackOff) is the chart's fault only when the other side
# does not use that image (a wrong tag in the PR); an image both sides use = registry / network: INCOMPLETE, run again.
SC_RUN='id: sc-run
it: "agent pods run [spec positive 1] [baseline-same]"
chart: app
wait: 10
expect:
  - pods_running: {selector: app=agent, min: 1}'
pr_image() { sed -i 's#^image: uptycs/app:1#image: uptycs/app:2#' "$A/charts/app/values.yaml"; }
i_both() { echo "uptycs/app:1" > "$STUB/pull-fail"; run "$(scenario a "$SC_RUN")"; rc 3 "the registry, not the chart"
  status sc-run INCOMPLETE "both sides use the image"; has "image could not be downloaded on the PR side: uptycs/app:1 – main uses it too, so not the PR's fault" "says which image and why"; }
t "[check][pull][neg] image both sides use cannot be downloaded -> INCOMPLETE (not FAILS ON PR), image named" "$REPRO '[pull]'" i_both
i_own() { pr_image; echo "uptycs/app:2" > "$STUB/pull-fail"; run "$(scenario a "$SC_RUN")"; rc 1 "a wrong image in the PR is the PR's fault"
  status sc-run "FAILS ON PR" "only the PR uses it"; has "image could not be downloaded: uptycs/app:2, and main does not use it (a wrong image or tag in the PR?)" "names the PR's image"; }
t "[check][pull][neg] image only the PR uses cannot be downloaded -> FAILS ON PR, 'wrong image or tag?'" "$REPRO '[pull]'" i_own
i_prflake() { echo "pr uptycs/app:1" > "$STUB/pull-fail"; run "$(scenario a "$SC_RUN")"; rc 3 "main downloaded the same image: bad luck on the PR side"
  status sc-run INCOMPLETE "same image"; has "main uses it too" "why"; }
t "[check][pull][edge] same image downloads on main, not on the PR -> INCOMPLETE (bad luck, run again)" "$REPRO '[pull]'" i_prflake
i_mainflake() { echo "main uptycs/app:1" > "$STUB/pull-fail"; run "$(scenario a "$(sed 's/ \[baseline-same\]//' <<<"$SC_RUN")")"; rc 3 "main failed only because of the download"
  status sc-run INCOMPLETE "never a false PROVED"; has "main could not be judged: image could not be downloaded: uptycs/app:1 – the PR uses it too" "why"; }
t "[check][pull][neg] main cannot download an image the PR uses -> INCOMPLETE, never a false PROVED" "$REPRO '[pull]'" i_mainflake
i_mainown() { pr_image; echo "uptycs/app:1" > "$STUB/pull-fail"; run "$(scenario a "$(sed 's/ \[baseline-same\]//' <<<"$SC_RUN")")"; rc 0 "the PR fixes main's broken image"
  status sc-run PROVED "main's own image is broken, the PR's works"; }
t "[check][pull] main's own image cannot be downloaded, the PR changes it and runs -> PROVED" "$REPRO '[pull]'" i_mainown
i_none() { run "$(scenario a "$(sed 's/min: 1/min: 9/' <<<"$SC_RUN")")"; rc 1 "a plain failure"; status sc-run "FAILS ON PR" "no download problem"
  hasnt "could not be downloaded" "no image talk when every image downloaded"; }
t "[check][pull][edge] PR fails with every image downloaded -> FAILS ON PR, no image reason" "$REPRO '[pull]'" i_none

# ======================================================== weak checks (fix 2) ===
# In a PROVED scenario a check that passes on main too proves nothing about the PR: the report says so (a note).
SC_WEAK='id: sc-weak
it: "agent only on ssd [spec positive 1]"
chart: app
nodes: {worker: {disk: ssd}, worker2: {}}
values: {agent.nodeSelector: {disk: ssd}}
wait: 10
expect:
  - pods_on: {selector: app=agent, nodes: [worker]}
  - pods_running: {selector: app=api, min: 1}'
w_note() { run "$(scenario a "$SC_WEAK")"; rc 0 "still PROVED"; status sc-weak PROVED "a note does not change the verdict"
  has "note: expect[1] pods_running pass(es) on main too, so it proves nothing about this PR" "the weak check is named"
  hasnt "expect[0] pods_on pass(es)" "the check that fails on main is not named"; }
t "[verdict][weak] PROVED with a check that passes on main too -> note names that check only" "$REPRO '[weak]'" w_note
w_none() { run "$(scenario a "$SC_SSD")"; rc 0 "proved"; status sc-ssd PROVED "proved"; hasnt "proves nothing" "every check fails on main: no note"; }
t "[verdict][weak][neg] PROVED where every check fails on main -> no note" "$REPRO '[weak]'" w_none
w_bs() { run "$(scenario a "$SC_RUN")"; rc 0 "proved"; status sc-run PROVED "[baseline-same]"; hasnt "proves nothing" "[baseline-same] passes on main on purpose: no note"; }
t "[verdict][weak][edge] [baseline-same] scenario -> no note (passing on main is the point)" "$REPRO '[weak]'" w_bs

# ============================================================== clusters ===
k_share() { run "$(scenario a "$SC_SSD")" "$(scenario b "$(sed 's/sc-ssd/sc-ssd2/' <<<"$SC_SSD")")" "$(scenario c 'id: sc-one
it: "api [spec positive 1] [baseline-same]"
chart: app
wait: 10
expect:
  - pods_running: {selector: app=api, min: 1}')"
  rc 0 "all proved"; ncalls "kind create" 2 "two layouts -> two clusters, the two ssd scenarios share one"
  ncalls "kind delete cluster --name helm-sc-t-1" 1 "first cluster deleted"; ncalls "kind delete cluster --name helm-sc-t-2" 1 "second deleted"; }
t "[cluster] same nodes share one cluster; each layout its own; all deleted" "$REPRO '[cluster]'" k_share
k_one() { run "$(scenario a "$SC_SSD")" "$(scenario b "$(sed 's/sc-ssd/sc-ssd2/' <<<"$SC_SSD")")"
  awk '/^kind create/ {c++} /^kind delete/ {d++} /^kind create/ && c - d > 1 {bad = 1} END {exit bad}' "$STUB/calls.log" || fail_if "never two clusters at a time"; }
t "[cluster] one cluster at a time" "$REPRO '[cluster]'" k_one
k_dirty() { touch "$STUB/ns-stuck"; NSW=1; run "$(scenario a "$SC_SSD")"
  ncalls "kind create" 2 "main's cleanup left a namespace -> the PR side gets a new cluster"
  has "cleanup left: namespace app-ns still there" "says what was left"; status sc-ssd PROVED "the verdict still stands (both sides judged)"; }
t "[cluster] cleanup leaves something -> next side on a NEW cluster, reason shown" "$REPRO '[cluster]'" k_dirty
k_relleft() { touch "$STUB/uninstall-keeps"; run "$(scenario a "$SC_SSD")"
  has "helm uninstall sc1 failed" "the failed uninstall is named"; has "releases left: sc1" "and what is left"
  ncalls "kind create" 2 "the PR side gets a new cluster"; }
t "[cluster] release left after uninstall -> named, next side on a NEW cluster" "$REPRO '[cluster]'" k_relleft
k_fail() { echo 1 > "$STUB/kind-create-rc"; run "$(scenario a "$SC_SSD")"; rc 3 "agent problem, not the chart"; status sc-ssd INCOMPLETE "no cluster"
  has "the cluster could not be made: kind create cluster failed (exit 1)" "kind's own failure is named"; }
t "[cluster][neg] kind cannot make the cluster -> INCOMPLETE, exit 3" "$REPRO '[cluster]'" k_fail
k_notready() { touch "$STUB/node-notready"; run "$(scenario a "$SC_SSD")"; rc 3 "nodes never Ready"; status sc-ssd INCOMPLETE "no usable cluster"; ncalls "helm4 install" 0 "nothing installed on a cluster that is not Ready"; }
t "[cluster][neg] nodes never Ready -> INCOMPLETE, nothing installed" "$REPRO '[cluster]'" k_notready
k_labels() { run "$(scenario a "$SC_SSD")"
  grep -q '"disk": "ssd"' "$T/work/s/1/layout" 2>/dev/null || [ -n "$(calls 'kind create')" ] || fail_if "labels must reach the kind config"
  ncalls "--config $T/work/s/1/layout" 1 "the scenario's layout is the kind config"; }
t "[cluster] node labels of the scenario are the kind config" "$REPRO '[cluster]'" k_labels

# ========================================================== safety rules ===
s_fork() { ORIGIN=fork; run "$(scenario a "$SC_SSD")"; rc 3 "fork: nothing run, listed by name"; status sc-ssd SKIPPED "fork PR"; has "fork PR – cluster scenarios run only for uptycslabs branches" "reason"
  ncalls "kind create" 0 "no cluster for a fork"; ncalls "helm" 0 "fork PR code is never rendered here"; }
t "[safety] fork PR -> every scenario SKIPPED by name, no cluster, PR code not rendered" "$REPRO '[safety]'" s_fork
s_image() { run "$(scenario a 'id: sc-img
it: "evil image [spec positive 1]"
chart: app
values: {image: "evil/miner:1"}
wait: 10
expect:
  - pods_running: {selector: app=api, min: 1}')"
  rc 3 "not allowed image: skipped, listed"; status sc-img SKIPPED "image"; has "image not in ci/cluster/image-allowlist.yaml: docker.io/evil/miner:1" "the image named"
  ncalls "kind create" 0 "no cluster for it"; }
t "[safety] image outside the allow-list -> SKIPPED naming the image, no cluster" "$REPRO '[safety]'" s_image
s_imgok() { run "$(scenario a "$SC_SSD")"; hasnt "image not in" "uptycs/app:1 = docker.io/uptycs/app:1 is allowed"; rc 0 "runs"
  OUT=$("$LIBDIR/scenario.sh" images "$A/charts/app" /dev/null); [ "$OUT" = "docker.io/uptycs/app:1" ] || fail_if "the check must really see the chart's image (an empty list would allow everything), got: ${OUT:-<none>}"; }
t "[safety][neg] allowed image (uptycs/…, normalised to docker.io/uptycs/) -> runs" "$REPRO '[safety]'" s_imgok
s_imgfail() { touch "$STUB/images-fail"; run "$(scenario a "$SC_SSD")"; rc 3 "image check could not run: never treated as allowed"
  status sc-ssd SKIPPED "fail closed"; has "could not be read" "says why"; ncalls "kind create" 0 "no cluster"; }
t "[safety][neg] image check cannot run -> SKIPPED (fail closed), no cluster" "$REPRO '[safety]'" s_imgfail
s_inject() { run "$(scenario a 'id: sc-x
it: "x $(touch /tmp/pwned) [spec positive 1]"
chart: app
values: {"agent.command": ["$(touch '"$T"'/pwned)", "`id`"]}
wait: 10
expect:
  - field_equals: {kind: DaemonSet, name: app-agent, namespace: app-ns, path: "spec.template.spec.containers[0].command", value: ["$(touch '"$T"'/pwned)", "`id`"]}')"
  [ ! -e "$T/pwned" ] || fail_if "a value reached a shell"; status sc-x PROVED "the text is just a value"; }
t "[safety] shell text in values / it / expect stays text (never runs)" "$REPRO '[safety]'" s_inject

# ================================================================ format ===
f_invalid() { run "$(scenario a 'id: sc-a
it: "x"
chart: app
run: "rm -rf /"
expect:
  - shell: {cmd: x}')" "$(scenario b "$SC_SSD")"
  rc 1 "an invalid scenario fails the run"; status sc-a INVALID "format"; has "unknown field: run" "named"; has "unknown check shell" "named"
  status sc-ssd PROVED "a valid one next to it still runs"; }
t "[format][neg] invalid scenario -> INVALID with every problem, the valid one still runs" "$REPRO '[format]'" f_invalid
f_onlyinvalid() { run "$(scenario a 'id: X')"; rc 1 "invalid"; ncalls "kind create" 0 "no cluster for invalid scenarios"; }
t "[format][neg] only invalid scenarios -> no cluster made" "$REPRO '[format]'" f_onlyinvalid
vrun() {  # vrun <yaml>: lib/scenario.sh validate on one file; OUT = its problems
  local f; f=$(scenario v "$1"); OUT=$("$LIBDIR/scenario.sh" validate "$T/vw" "$f" 2>&1 | cut -f3-)
}
f_rules() {
  local base='id: sc-1
it: "x"
chart: app
expect:
  - pods_on: {selector: app=agent, nodes: [control-plane]}'
  vrun "$base"; [ -z "$OUT" ] || fail_if "the base scenario must be valid, got: $OUT"
  local case want
  while IFS='|' read -r case want; do
    [ -n "$case" ] || continue
    vrun "$(printf '%b' "$case")"; grep -qF -- "$want" <<<"$OUT" || fail_if "scenario [$(printf '%b' "$case" | tr '\n' ' ' | cut -c1-90)] must give '$want', got: ${OUT:-<valid>}"
  done <<'EOF'
id: Sc_1\nit: x\nchart: app\nexpect: [{object_absent: {kind: A, name: b}}]|id: [a-z0-9-]
id: sc-1\nchart: app\nexpect: [{object_absent: {kind: A, name: b}}]|it: a description is needed
id: sc-1\nit: x\nchart: ../x\nexpect: [{object_absent: {kind: A, name: b}}]|chart: a chart folder name
id: sc-1\nit: x\nchart: app\nnodes: {worker3: {}}\nexpect: [{object_absent: {kind: A, name: b}}]|only control-plane, worker, worker2
id: sc-1\nit: x\nchart: app\nnodes: {worker2: {}}\nexpect: [{object_absent: {kind: A, name: b}}]|worker2 needs worker
id: sc-1\nit: x\nchart: app\nnodes: {worker: {"a b": x}}\nexpect: [{object_absent: {kind: A, name: b}}]|is not a valid label
id: sc-1\nit: x\nchart: app\nvalues: {"a;b": 1}\nexpect: [{object_absent: {kind: A, name: b}}]|values: bad path
id: sc-1\nit: x\nchart: app\nwait: 5\nexpect: [{object_absent: {kind: A, name: b}}]|wait: whole seconds, 10-600
id: sc-1\nit: x\nchart: app\nexpect: []|expect: at least one check
id: sc-1\nit: x\nchart: app\nexpect: [{pods_on: {selector: a=b, nodes: [worker]}}]|node worker is not in this cluster
id: sc-1\nit: x\nchart: app\nexpect: [{pods_on: {selector: "a=b;x", nodes: [control-plane]}}]|selector key=value
id: sc-1\nit: x\nchart: app\nexpect: [{pods_running: {selector: a=b, count: 1, min: 1}}]|count or min, not both
id: sc-1\nit: x\nchart: app\nexpect: [{pods_running: {selector: a=b, min: 0}}]|min is a whole number >= 1
id: sc-1\nit: x\nchart: app\nexpect: [{object_exists: {kind: "a b", name: x}}]|kind like DaemonSet
id: sc-1\nit: x\nchart: app\nexpect: [{field_equals: {kind: A, name: x, path: "a;b", value: 1}}]|path like a.b[0].c
id: sc-1\nit: x\nchart: app\nexpect: [{field_equals: {kind: A, name: x, path: a}}]|value is needed
id: sc-1\nit: x\nchart: app\nexpect: [{install_fails: {message: x}}, {object_absent: {kind: A, name: b}}]|install_fails must be the only check
id: sc-1\nit: x\nchart: app\nexpect: [{object_absent: {kind: A, name: b, extra: 1}}]|unknown parameter extra
id: sc-1\nit: x\nchart: app\nexpect: [{object_absent: {kind: A, name: b}, pods_on: {selector: a=b, nodes: [control-plane]}}]|exactly one check per item
id: sc-1\nit: x\nchart: app\nexpect: [{pod_logs: {selector: a=b, contains: x, not_contains: y}}]|exactly one of contains / not_contains
id: sc-1\nit: x\nchart: app\nexpect: [{pod_logs: {selector: a=b}}]|exactly one of contains / not_contains
id: sc-1\nit: x\nchart: app\nexpect: [{pod_logs: {selector: a=b, contains: ""}}]|the text is one line of 1-500 characters
id: sc-1\nit: x\nchart: app\nexpect: [{pod_logs: {selector: "a b", contains: x}}]|selector key=value
id: sc-1\nit: x\nchart: app\nexpect: [{pod_logs: {selector: a=b, container: Bad_C, contains: x}}]|container is a container name
id: sc-1\nit: x\nchart: app\nexpect: [{container_file: {selector: a=b, path: etc/x, contains: x}}]|path is an absolute file path
id: sc-1\nit: x\nchart: app\nexpect: [{container_file: {selector: a=b, path: /etc/../root/x, contains: x}}]|path is an absolute file path
id: sc-1\nit: x\nchart: app\nexpect: [{container_file: {selector: a=b, path: /etc/./x, contains: x}}]|path is an absolute file path
id: sc-1\nit: x\nchart: app\nexpect: [{container_file: {selector: a=b, path: "/etc/x y", contains: x}}]|path is an absolute file path
id: sc-1\nit: x\nchart: app\nexpect: [{container_file: {selector: a=b, contains: x}}]|path is an absolute file path
id: sc-1\nit: x\nchart: app\nexpect: [{container_file: {selector: a=b, path: /dev/zero, contains: x}}]|path under /dev, /proc or /sys is not allowed
id: sc-1\nit: x\nchart: app\nexpect: [{container_file: {selector: a=b, path: /proc/1/environ, contains: x}}]|path under /dev, /proc or /sys is not allowed
id: sc-1\nit: x\nchart: app\nexpect: [{can_i: {serviceaccount: app-sa, verb: get, resource: pods, want: "yes"}}]|serviceaccount is <namespace>/<name>
id: sc-1\nit: x\nchart: app\nexpect: [{can_i: {serviceaccount: a/b, verb: DELETE, resource: pods, want: "yes"}}]|verb like get, list, create, delete
id: sc-1\nit: x\nchart: app\nexpect: [{can_i: {serviceaccount: a/b, verb: get, resource: "pods;x", want: "yes"}}]|resource like pods or pods/exec
id: sc-1\nit: x\nchart: app\nexpect: [{can_i: {serviceaccount: a/b, verb: get, group: "Apps!", resource: pods, want: "yes"}}]|group like apps
id: sc-1\nit: x\nchart: app\nexpect: [{can_i: {serviceaccount: a/b, verb: get, resource: pods, namespace: "A_B", want: "yes"}}]|can_i: namespace
id: sc-1\nit: x\nchart: app\nexpect: [{can_i: {serviceaccount: a/b, verb: get, resource: pods, want: true}}]|want is yes or no
id: sc-1\nit: x\nchart: app\nexpect: [{can_i: {serviceaccount: a/b, verb: get, resource: pods}}]|want is yes or no
id: sc-1\nit: x\nchart: app\nexpect: [{can_i: {serviceaccount: a/b, verb: get, resource: pods, want: "yes", user: admin}}]|unknown parameter user
id: sc-1\nit: x\nchart: app\ntaints: [x]\nexpect: [{object_absent: {kind: A, name: b}}]|taints: a map of node -> list of taints
id: sc-1\nit: x\nchart: app\ntaints: {control-plane: [{key: a, effect: NoSchedule}]}\nexpect: [{object_absent: {kind: A, name: b}}]|only worker, worker2
id: sc-1\nit: x\nchart: app\ntaints: {worker: [{key: a, effect: NoSchedule}]}\nexpect: [{object_absent: {kind: A, name: b}}]|taints: worker is not in this cluster
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: []}\nexpect: [{object_absent: {kind: A, name: b}}]|a list of 1-5 taints
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: {key: a, effect: NoSchedule}}\nexpect: [{object_absent: {kind: A, name: b}}]|a list of 1-5 taints
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [{key: a, effect: NoSchedule}, {key: b, effect: NoSchedule}, {key: c, effect: NoSchedule}, {key: d, effect: NoSchedule}, {key: e, effect: NoSchedule}, {key: f, effect: NoSchedule}]}\nexpect: [{object_absent: {kind: A, name: b}}]|a list of 1-5 taints
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [x]}\nexpect: [{object_absent: {kind: A, name: b}}]|taints.worker[0]: {key, value (optional), effect}
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [{key: a, effect: NoSchedule, operator: Exists}]}\nexpect: [{object_absent: {kind: A, name: b}}]|taints.worker[0]: unknown field operator
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [{key: "a b;id", effect: NoSchedule}]}\nexpect: [{object_absent: {kind: A, name: b}}]|key is not a valid taint key
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [{effect: NoSchedule}]}\nexpect: [{object_absent: {kind: A, name: b}}]|key is not a valid taint key
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [{key: a, value: "x y", effect: NoSchedule}]}\nexpect: [{object_absent: {kind: A, name: b}}]|value is not a valid taint value
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [{key: a, value: "", effect: NoSchedule}]}\nexpect: [{object_absent: {kind: A, name: b}}]|value is not a valid taint value
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [{key: a, value: 1, effect: NoSchedule}]}\nexpect: [{object_absent: {kind: A, name: b}}]|value is not a valid taint value
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [{key: a, effect: Never}]}\nexpect: [{object_absent: {kind: A, name: b}}]|effect is NoSchedule, PreferNoSchedule or NoExecute
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [{key: a}]}\nexpect: [{object_absent: {kind: A, name: b}}]|effect is NoSchedule, PreferNoSchedule or NoExecute
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}}\ntaints: {worker: [{key: a, value: x, effect: NoSchedule}, {key: a, value: y, effect: NoSchedule}]}\nexpect: [{object_absent: {kind: A, name: b}}]|taints.worker: a with effect NoSchedule given twice
id: sc-1\nit: x\nchart: app\nnodes: {worker: {}, worker2: {}}\ntaints: {worker3: [{key: a, effect: NoSchedule}]}\nexpect: [{object_absent: {kind: A, name: b}}]|only worker, worker2
- just a list|not a YAML map
EOF
}
t "[format] every format rule gives its message (lib/scenario.sh validate)" "$REPRO '[format]'" f_rules
f_dup() { local a b; a=$(scenario a "$SC_SSD"); b=$(scenario b "$SC_SSD"); OUT=$("$LIBDIR/scenario.sh" validate "$T/vw" "$a" "$b" 2>&1)
  grep -q $'^2\tsc-ssd\tid sc-ssd is used twice' <<<"$OUT" || fail_if "the second sc-ssd must be refused, got: $OUT"; }
t "[format][neg] the same id twice -> the second one refused" "$REPRO '[format]'" f_dup
n_valid() {
  vrun 'id: sc-1
it: "x"
chart: app
expect:
  - pod_logs: {selector: app=agent, contains: "a b: c"}
  - pod_logs: {selector: app=agent, container: agent, not_contains: "panic"}
  - container_file: {selector: app=agent, path: /etc/osquery/.local_flags, contains: "proxy_hostname="}
  - can_i: {serviceaccount: kubequery/kubequery-sa, verb: delete, group: apiextensions.k8s.io, resource: customresourcedefinitions, want: "no"}
  - can_i: {serviceaccount: a/b, verb: create, resource: pods/exec, namespace: x, want: "yes"}'
  [ -z "$OUT" ] || fail_if "every new check written right must be valid, got: $OUT"
  vrun 'id: sc-1
it: "x"
chart: app
expect:
  - pod_logs: {selector: app=agent, contains: "line one\nline two"}'
  grep -qF "the text is one line of 1-500 characters" <<<"$OUT" || fail_if "a text over two lines must be refused, got: ${OUT:-<valid>}"; }
t "[format][1a] new checks written right are valid (dot files, subresource); a two-line text is refused" "$REPRO '[format]'" n_valid
b_valid() { vrun 'id: sc-1
it: "x"
chart: app
nodes: {worker: {}, worker2: {}}
taints:
  worker: [{key: dedicated, value: osquery, effect: NoSchedule}, {key: dedicated, value: osquery, effect: NoExecute}]
  worker2: [{key: example.com/gpu, effect: PreferNoSchedule}]
expect:
  - pods_on: {selector: app=agent, nodes: [worker]}'
  [ -z "$OUT" ] || fail_if "taints written right (same key with two effects, prefixed key, no value) must be valid, got: $OUT"; }
t "[format][1b] taints written right are valid (same key, two effects; prefixed key; no value)" "$REPRO '[format]'" b_valid

# ================================================================== lib ===
l_images() { OUT=$("$LIBDIR/scenario.sh" images "$A/charts/app" /dev/null)
  [ "$OUT" = "docker.io/uptycs/app:1" ] || fail_if "uptycs/app:1 must be normalised to docker.io/uptycs/app:1, got: $OUT"
  printf -- '--set\nimage=nginx\n' > "$T/args"; OUT=$("$LIBDIR/scenario.sh" images "$A/charts/app" "$T/args")
  [ "$OUT" = "docker.io/library/nginx" ] || fail_if "nginx must be normalised to docker.io/library/nginx, got: $OUT"
  printf -- '--set\nimage=ghcr.io/x/y:1\n' > "$T/args"; OUT=$("$LIBDIR/scenario.sh" images "$A/charts/app" "$T/args")
  [ "$OUT" = "ghcr.io/x/y:1" ] || fail_if "a registry name stays as it is, got: $OUT"
  printf -- '--set\nagent.bad=true\n' > "$T/args"; OUT=$("$LIBDIR/scenario.sh" images "$A/charts/app" "$T/args")
  [[ "$OUT" == "RENDER ERROR"* ]] || fail_if "a chart that does not render must say RENDER ERROR, got: $OUT"; }
t "[lib] images: Docker Hub names normalised, registries kept, render errors reported" "$REPRO '[lib]'" l_images

# ================================================================= done ===
echo
echo "Cluster scenario tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
