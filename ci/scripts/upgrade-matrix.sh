#!/usr/bin/env bash
# =============================================================================
# upgrade-matrix.sh – review item H4: upgrade from the RELEASED chart versions customers run to the charts in this
# workspace (main, or a branch the "Chart branch" stage put there), on throwaway kind clusters. Never the QA cluster.
#
# Why: E3 (cluster-upgrade.sh) only upgrades whatever the QA team runs. A change that breaks the upgrade from an older
# release (renamed object, immutable field, removed key) would pass every other check.
#
# From which versions: read from the published Helm repo (UM_REPO_URL/index.yaml – what customers install), per chart
# the newest release of each of the UM_LINES newest minor lines (default 3: today k8sosquery 1.5.0 1.4.4 1.3.13,
# kubequery 1.3.5 1.2.9 1.1.6). Line i of both charts shares cluster i (one NEW cluster each, one at a time,
# Kubernetes UM_K8S, Helm 4). Pre-releases (1.2.0-rc1) are not used.
# The released package is downloaded once (UM_CACHE), its sha256 checked against the index's digest every run.
#
# Per cluster, per chart (JUnit class upgrade.<chart>-<from version>):
#   install <from>                 helm4 install of the released package, fake values (lib/kind.sh), --wait
#                                  fails -> INCOMPLETE (the OLD release does not install here – not this build's fault)
#   healthy before upgrade         every pod of the release's DaemonSets / Deployments Running + ready, still after UM_SETTLE
#   upgrade to this build          helm4 upgrade charts/<chart> --reset-then-reuse-values --wait (what a customer does)
#   known bug #12                  upgrade refused for a ComplianceRule field-manager conflict -> known-bug SKIP, the
#                                  upgrade (and the rollback) then use --force-conflicts – as E3 does
#   upgraded to <target>           latest revision deployed with charts/<chart>'s version
#   healthy after upgrade          as above
#   customer settings still used   the releases are installed with a customer's own settings (tags, labels, annotations,
#                                  limits, pod annotation, cluster name, compliance tag, agentless – write_customer below):
#                                  after the upgrade every one must be in the live objects, after the rollback every one
#                                  that was there before. A renamed / dropped values key is silent in helm – seen only here.
#                                  UM_CUSTOMER=0: default values only, no such check
#   nothing left from <from>       every object the old release had and the new one does not (kind/namespace/name) is
#                                  gone – except objects marked helm.sh/resource-policy: keep
#   CRDs up to date                helm never updates crds/ on an upgrade: kubectl diff of charts/<chart>/crds/ vs the
#                                  cluster – a difference is a WARNING (skipped case): customers keep the old CRDs
#   rollback to <from>             helm4 rollback <rev 1> --wait (the customer's way back), then deployed with <from>
#   healthy after rollback         as above
# Images (C1b): the released and this build's render must only use images in ci/cluster/image-allowlist.yaml
# (image-gate.sh) – else that chart is INCOMPLETE, nothing installed.
#
# Runs on the agent itself (Docker for kind), NOT inside the tool image; helm/kubectl/yq come from the tool image.
# Usage (from the repo root):  ci/scripts/upgrade-matrix.sh
# Environment: UM_CHARTS_DIR (charts: the charts to upgrade TO – relative, under the repo; Helm-regression passes tonight's
#   main) · UM_REPO_URL (https://uptycslabs.github.io/kspm-helm-charts) · UM_LINES (3, 1-5) · UM_CHARTS
#   ("k8sosquery kubequery") · UM_CUSTOMER (1) · UM_K8S (1.30) · UM_WAIT (300 s for --wait and for health) · UM_SETTLE (20 s) ·
#   UM_POLL (10 s) · UM_CACHE (.cache/upgrade-matrix) · UM_WORK (.upgrade-matrix, deleted at the end) · KIND_KEEP=1 ·
#   KIND_PRELOAD=1 (lib/kind.sh: images downloaded once by this machine, copied into every cluster) ·
#   TOOL_IMAGE (helm-ci-tools-1.1) · DOCKER_RUN_ARGS · RUN_ID · RESULTS_DIR (ci-results): junit-upgrade-matrix.xml +
#   upgrade-matrix.txt · UM_SLACK=1: also slack.json ({text}) when not green (Helm-regression sends it) · BUILD_URL
# Exit codes: 0 every check passed (warnings / known bugs shown, not counted) · 1 a check failed ·
#             2 usage, or preflight failed (no cluster made) · 3 nothing failed but something could not be checked
# =============================================================================
set -uo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/junit.sh
. "$DIR/lib/junit.sh"
# shellcheck source=lib/kind.sh
. "$DIR/lib/kind.sh"
[ $# -eq 0 ] || { sed -n '/^# Usage/,/^# Environment/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
CD=${UM_CHARTS_DIR:-charts}; CD=${CD%/}
# the charts to upgrade TO: a folder under the repo (Docker mounts only $PWD), given relative, no ".."
[[ "$CD" =~ ^[A-Za-z0-9._][A-Za-z0-9._/-]*$ ]] && [[ "/$CD/" != *"/../"* ]] \
  || { echo "ERROR: UM_CHARTS_DIR must be a folder under the repo, relative, without '..' – got '$CD'" >&2; exit 2; }
[ -d "$CD" ] || { echo "ERROR: run from the repo root (no $CD/ here)" >&2; exit 2; }

REPO_URL=${UM_REPO_URL:-https://uptycslabs.github.io/kspm-helm-charts}; REPO_URL=${REPO_URL%/}
CUSTOMER=${UM_CUSTOMER:-1}; [[ "$CUSTOMER" =~ ^[01]$ ]] || { echo "ERROR: UM_CUSTOMER must be 0 or 1, got '$CUSTOMER'" >&2; exit 2; }
LINES_N=${UM_LINES:-3}; CHARTS=${UM_CHARTS:-k8sosquery kubequery}; K8S=${UM_K8S:-1.30}
WAIT=${UM_WAIT:-300}; SETTLE=${UM_SETTLE:-20}; POLL=${UM_POLL:-10}
CACHE=${UM_CACHE:-$PWD/.cache/upgrade-matrix}; WORK=${UM_WORK:-$PWD/.upgrade-matrix}
TOOL_IMAGE=${TOOL_IMAGE:-bparekhuptycs/kspm:helm-ci-tools-1.1}; DOCKER=${DOCKER:-docker}
RESULTS_DIR=${RESULTS_DIR:-ci-results}
RUN_ID=${RUN_ID:-$([ -n "${BUILD_NUMBER:-}" ] && echo "b$BUILD_NUMBER" || echo "l$$")}
RUN_ID=$(printf '%s' "$RUN_ID" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | cut -c1-20)
PREFIX=helm-um-$RUN_ID
REPRO="KIND_KEEP=1 ci/scripts/upgrade-matrix.sh   (repo root, machine with Docker; UM_LINES=1 for the newest release only)"
[[ "$LINES_N" =~ ^[1-5]$ ]] || { echo "ERROR: UM_LINES must be 1-5, got '$LINES_N'" >&2; exit 2; }
for v in WAIT SETTLE POLL; do [[ "${!v}" =~ ^[0-9]+$ ]] || { echo "ERROR: UM_$v must be a number of seconds, got '${!v}'" >&2; exit 2; }; done
kind_node_image "$K8S" >/dev/null || { echo "ERROR: UM_K8S: unknown Kubernetes version '$K8S' (known: 1.29 1.30 1.33)" >&2; exit 2; }
case $WORK in "$PWD"/*) ;; *) echo "ERROR: UM_WORK must be under the repo ($PWD): Docker mounts only that" >&2; exit 2 ;; esac
for c in $CHARTS; do [ -f "$CD/$c/Chart.yaml" ] || { echo "ERROR: $CD/$c/Chart.yaml not found" >&2; exit 2; }; done

say() { echo "[$(date +%H:%M:%S)] $*"; }
mkdir -p "$RESULTS_DIR"; junit_open "$RESULTS_DIR/junit-upgrade-matrix.xml" "upgrade-matrix"; junit_prop kubernetes "$K8S"
FAILS=0; INCOMPLETE=0; WARNS=0; REPORT=()
pass()  { junit_pass "$1" "$2"; REPORT+=("  PASS        $1 | $2"); }
fail()  { junit_fail "$1" "$2" "$3" "$3
Repro: $REPRO"; FAILS=$((FAILS + 1)); REPORT+=("  FAIL        $1 | $2: $3"); }
incomplete() { junit_skip "$1" "$2" "INCOMPLETE: $3"; INCOMPLETE=$((INCOMPLETE + 1)); REPORT+=("  INCOMPLETE  $1 | $2: $3"); }
warn()  { junit_skip "$1" "$2" "$3"; WARNS=$((WARNS + 1)); REPORT+=("  WARNING     $1 | $2: $3"); }

CL=""; CLUSTERS=(); CLEANED=0
cleanup_all() {
  [ "$CLEANED" = 1 ] && return; CLEANED=1
  local c; for c in "${CLUSTERS[@]+"${CLUSTERS[@]}"}"; do [ -n "$c" ] && kind_delete "$c"; done   # never an empty name (= kind's default cluster)
  [ "${KIND_KEEP:-0}" = 1 ] || rm -rf "$WORK"
}
aborted() { trap '' TERM INT HUP; say "ABORTED – deleting this run's clusters"
  junit_fail upgrade.setup "run finished" "the run was aborted – results are incomplete" "Repro: $REPRO"; cleanup_all; junit_close; exit 1; }
trap aborted TERM INT HUP
trap cleanup_all EXIT
rm -rf "$WORK"; mkdir -p "$WORK" "$CACHE"

# ------------------------------------------------------------ preflight ---
kind_preflight; PRE=$KIND_PRE
command -v curl >/dev/null 2>&1 || PRE+="  - curl is not installed on this machine (downloads the Helm repo index and the released packages)"$'\n'
[ -n "$PRE" ] || kind_fake_ca "$WORK/fake-ca.pem" || PRE+="  - the fake CA could not be made (helm genCA in the tool image)"$'\n'
if [ -n "$PRE" ]; then
  junit_fail upgrade.setup "preflight: Docker, tool image, kind" "the run cannot start" "$PRE
Repro: docker info; docker run --rm $TOOL_IMAGE helm4 version"
  junit_close; printf 'ERROR: preflight failed – no cluster was made:\n%s' "$PRE" >&2; exit 2
fi
declare -A TARGET=()
for c in $CHARTS; do TARGET[$c]=$(tool yq -r '.version' "$CD/$c/Chart.yaml" 2>/dev/null); done

# ----------------------------------------------- 1. released versions ---
# FROM[<chart>:<i>] = "<version> <sha256> <url>" – i = 1 newest minor line
declare -A FROM=()
# -L: GitHub answers a release download with a redirect (and an EMPTY body) – follow it, https only, at most 5 hops
CURL_GET=(curl -fsSL --proto-redir "=https" --max-redirs 5 --retry 3 --retry-delay 5)
idx_err=$("${CURL_GET[@]}" --max-time 60 -o "$WORK/index.yaml" "$REPO_URL/index.yaml" 2>&1) \
  || idx_err="could not download $REPO_URL/index.yaml: $idx_err"
if [ -z "$idx_err" ]; then
  for c in $CHARTS; do
    rows=$(tool yq -r ".entries.\"$c\"[] | .version + \" \" + (.digest // \"-\") + \" \" + (.urls[0] // \"-\")" "$WORK/index.yaml" 2>&1) \
      || { idx_err="the index $REPO_URL/index.yaml cannot be read: $(head -c 200 <<<"$rows")"; break; }
    rows=$( { grep -E '^[0-9]+\.[0-9]+\.[0-9]+ [0-9a-f]{64} [^ ]+$' <<<"$rows" || true; } | sort -t' ' -k1,1 -V -r)
    [ -n "$rows" ] || { idx_err="the index $REPO_URL/index.yaml lists no release of $c (with a sha256 digest)"; break; }
    i=0; seen=""
    while read -r ver dig url; do
      line=${ver%.*}; [[ " $seen " == *" $line "* ]] && continue
      seen+=" $line"; i=$((i + 1)); [ "$i" -le "$LINES_N" ] || break
      FROM[$c:$i]="$ver $dig $url"
    done <<<"$rows"
  done
fi
if [ -n "$idx_err" ]; then
  incomplete upgrade.setup "released versions from the Helm repo" "$idx_err"
  say "INCOMPLETE: $idx_err"
fi

# ------------------------------------------------------------- helpers ---
# fetch <chart> <version> <sha256> <url>: the released package -> PKG (cached by digest); 1 + FETCH_ERR when it fails
fetch() {
  local c=$1 v=$2 d=$3 u=$4 err
  case $u in http://*|https://*|file://*) ;; *) u="$REPO_URL/$u" ;; esac
  PKG="$CACHE/$c-$v-$d.tgz"
  [ -s "$PKG" ] && [ "$(sha256sum "$PKG" | cut -d' ' -f1)" = "$d" ] && return 0
  rm -f "$PKG"
  if ! err=$("${CURL_GET[@]}" --max-time 120 -o "$PKG.part" "$u" 2>&1); then
    rm -f "$PKG.part"; FETCH_ERR="download of $u failed: $err"; return 1; fi
  if [ ! -s "$PKG.part" ]; then
    rm -f "$PKG.part"; FETCH_ERR="download of $u gave an EMPTY file (a redirect not followed, or the server sent nothing)"; return 1; fi
  if [ "$(sha256sum "$PKG.part" | cut -d' ' -f1)" != "$d" ]; then
    rm -f "$PKG.part"; FETCH_ERR="$u does not match the index's sha256 $d"; return 1; fi
  mv "$PKG.part" "$PKG"
}
# write_customer: a customer's own settings; every value is unusual, so finding it in a live object proves the setting works
write_customer() {
  cat > "$WORK/customer-k8sosquery.yaml" <<E
commonLabels: {um-team: um-osq-team}
commonAnnotations: {um/owner: um-osq-owner}
configmap: {data: {tags: "um-env/um-prod"}}
daemonset: {podAnnotations: {um/mesh: um-no-mesh}, containers: {resources: {limits: {cpu: 900m, memory: 477Mi}}}}
E
  cat > "$WORK/customer-kubequery.yaml" <<E
commonLabels: {um-team: um-kq-team}
commonAnnotations: {um/owner: um-kq-owner}
complianceTag: um-compliance
isAgentless: true
deployment: {spec: {hostname: um-cluster, containers: {resources: {limits: {cpu: 900m, memory: 977Mi}}}}}
E
}
declare -A MARKS=([k8sosquery]="commonLabels=um-osq-team commonAnnotations=um-osq-owner configmap.data.tags=um-env/um-prod daemonset.podAnnotations=um-no-mesh daemonset.containers.resources=477Mi"
  [kubequery]="commonLabels=um-kq-team commonAnnotations=um-kq-owner complianceTag=um-compliance isAgentless=is_agentless=true deployment.spec.hostname=um-cluster deployment.spec.containers.resources=977Mi")
# args_for <chart>: A = the values of every install: fake secrets / images, plus the customer's settings
args_for() {
  local x prev="" b=(); mapfile -t A < <(kind_fake_args "$1"); [ "$CUSTOMER" = 1 ] || return 0
  for x in "${A[@]}"; do   # our own --set hostname would win over the customer's cluster name
    if [[ "$x" == deployment.spec.hostname=* ]]; then prev=""; continue; fi
    [ -z "$prev" ] || b+=("$prev"); prev=$x; done
  [ -z "$prev" ] || b+=("$prev")
  A=("${b[@]}" -f "$WORK/customer-$1.yaml")
}
# settings_seen <chart>: SEEN = the customer's settings found in the release's live workloads and ConfigMaps; 1 = not readable
settings_seen() {
  local ns m; SEEN=""; : > "$WORK/live.json"
  for ns in $(workloads "$1" | cut -d' ' -f2 | sort -u); do
    tool kubectl get daemonset,deployment,configmap -n "$ns" -o json >> "$WORK/live.json" 2>/dev/null || return 1; done
  [ -s "$WORK/live.json" ] || return 1
  for m in ${MARKS[$1]}; do ! grep -qF -- "${m#*=}" "$WORK/live.json" || SEEN+="${m%%=*} "; done
}
# settings_kept <class> <case> <chart> <settings that must be there>
settings_kept() {
  local s miss=""
  settings_seen "$3" || { incomplete "$1" "$2" "the live objects of $3 cannot be read"; return; }
  for s in $4; do [[ " $SEEN" == *" $s "* ]] || miss+="$s "; done
  if [ -z "$miss" ]; then pass "$1" "$2"; else fail "$1" "$2" "the customer set these, but no live object has them any more: ${miss% } (renamed or dropped in the chart? helm says nothing about a key it does not know)"; fi
}
# images_ok <chart dir or package> <chart> <label>: 0 = every rendered image is allowed; IMG_ERR otherwise
images_ok() {
  local a=() out
  args_for "$2"; a=("${A[@]}")
  if ! tool helm4 template "$2" "$1" -n default "${a[@]}" > "$WORK/render.yaml" 2> "$WORK/render.err"; then
    IMG_ERR="the $3 chart does not render: $(tail -2 "$WORK/render.err" | tr '\n' ' ')"; return 1; fi
  out=$(tool "$DIR/image-gate.sh" check "$WORK/render.yaml" 2>&1) && return 0
  IMG_ERR="$3 chart: $(grep -m1 '^IMAGES:' <<<"$out" || tail -1 <<<"$out")"; return 1
}
# workloads <release>: "<kind> <namespace> <name>" of the release's DaemonSets / Deployments (deployed manifest)
# (jq / yq run in the tool image, on files: tool is "docker run" without -i – it reads no stdin)
workloads() {
  tool helm4 get manifest "$1" -n default > "$WORK/wl.yaml" 2>/dev/null || return 0
  tool yq ea -r 'select(.kind == "DaemonSet" or .kind == "Deployment") | .kind + " " + (.metadata.namespace // "default") + " " + .metadata.name' \
    "$WORK/wl.yaml" 2>/dev/null | grep -v '^---$' || true
}
# healthy_now <release>: 0 when every workload has >= 1 pod and all its pods are Running with every container ready
healthy_now() {
  local w k ns n bad=""
  w=$(workloads "$1"); [ -n "$w" ] || { HEALTH="no DaemonSet / Deployment in the release's manifest"; return 1; }
  while read -r k ns n; do
    tool kubectl get pods -n "$ns" -o json > "$WORK/pods.json" 2> "$WORK/pods.err" \
      || { HEALTH="pods in $ns cannot be read: $(head -c 200 "$WORK/pods.err")"; return 1; }
    bad+=$(tool jq -r --arg p "$n-" --arg w "$k/$n" '
      [.items[] | select(.metadata.name | startswith($p))] as $ps
      | if ($ps | length) == 0 then "\($w): no pod; "
        else ($ps[] | select(.status.phase != "Running" or any((.status.containerStatuses // [])[]; .ready != true) or ((.status.containerStatuses // []) | length) == 0)
              | "\($w): pod \(.metadata.name) \(.status.phase) not ready; ") end' "$WORK/pods.json" 2>/dev/null | tr -d '\n') \
      || bad+="$k/$n: pod list unreadable; "
  done <<<"$w"
  HEALTH=${bad% }; [ -z "$bad" ]
}
# healthy <release>: healthy within WAIT seconds and still healthy SETTLE seconds later
healthy() {
  local deadline=$((SECONDS + WAIT))
  until healthy_now "$1"; do
    [ "$SECONDS" -ge "$deadline" ] && { HEALTH="not healthy within $WAIT s: $HEALTH"; return 1; }
    sleep "$POLL"
  done
  sleep "$SETTLE"
  healthy_now "$1" || { HEALTH="healthy, but not $SETTLE s later: $HEALTH"; return 1; }
}
# deployed <release> <chart> <version>: latest revision deployed with that chart version; DEP = what was seen
deployed() {
  tool helm4 list -n default -o json > "$WORK/list.json" 2>/dev/null
  DEP=$(tool jq -r --arg r "$1" '.[] | select(.name == $r) | "\(.status) \(.chart) rev \(.revision)"' "$WORK/list.json" 2>/dev/null)
  [[ "$DEP" == "deployed $2-$3 rev "* ]]
}
# objects <file>: "<kind> <namespace> <name>" of a manifest, without objects marked helm.sh/resource-policy: keep
objects() {
  tool yq ea -r 'select(.kind != null and (.metadata.annotations."helm.sh/resource-policy" // "") != "keep")
    | .kind + " " + (.metadata.namespace // "-") + " " + .metadata.name' "$1" 2>/dev/null | grep -v '^---$' | sort -u || true
}

# --------------------------------------------------------------- 2. run ---
CLN=0; write_customer
for i in $(seq 1 "$LINES_N"); do
  todo=""; for c in $CHARTS; do [ -n "${FROM[$c:$i]:-}" ] && todo+=" $c"; done
  [ -n "$todo" ] || continue
  # downloads + images first: no cluster for nothing
  declare -A PK=(); run=""
  for c in $todo; do
    read -r ver dig url <<<"${FROM[$c:$i]}"; cls="upgrade.$c-$ver"
    if ! fetch "$c" "$ver" "$dig" "$url"; then incomplete "$cls" "install $ver" "$FETCH_ERR"; continue; fi
    if ! images_ok "$PKG" "$c" "released $c $ver"; then incomplete "$cls" "install $ver" "image check: $IMG_ERR"; continue; fi
    if ! images_ok "$CD/$c" "$c" "this build's $c"; then incomplete "$cls" "upgrade to this build (${TARGET[$c]})" "image check: $IMG_ERR"; continue; fi
    PK[$c]=$PKG; run+=" $c"
  done
  [ -n "$run" ] || continue
  CLN=$((CLN + 1)); CL="$PREFIX-$CLN"; CLUSTERS+=("$CL")
  # shellcheck disable=SC2034  # KC is read by lib/kind.sh (kind_create, tool): the kubeconfig of this cluster
  KC="$WORK/kubeconfig-$CL"
  printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n- role: control-plane\n' > "$WORK/layout-$CL.yaml"
  say "== cluster $CL (Kubernetes $K8S):$(for c in $run; do printf ' %s %s -> %s;' "$c" "${FROM[$c:$i]%% *}" "${TARGET[$c]}"; done)"
  if ! err=$(kind_create "$CL" "$K8S" "$WORK/layout-$CL.yaml" 240); then
    for c in $run; do incomplete "upgrade.$c-${FROM[$c:$i]%% *}" "install ${FROM[$c:$i]%% *}" "the kind cluster could not be made: $(head -3 <<<"$err" | tr '\n' ' ')"; done
    kind_delete "$CL"; continue
  fi
  for c in $run; do
    ver=${FROM[$c:$i]%% *}; cls="upgrade.$c-$ver"; tgt=${TARGET[$c]}; force=()
    args_for "$c"; a=("${A[@]}"); before=""
    say "-- $c $ver -> $tgt"
    # install the released version
    if ! out=$(tool helm4 install "$c" "${PK[$c]}" -n default --wait --timeout "${WAIT}s" "${a[@]}" 2>&1); then
      incomplete "$cls" "install $ver" "the released $c $ver does not install on Kubernetes $K8S (not this build's fault): $(tail -2 <<<"$out" | tr '\n' ' ')"; continue; fi
    pass "$cls" "install $ver"
    if ! healthy "$c"; then incomplete "$cls" "healthy before upgrade" "the released $c $ver is not healthy here (not this build's fault): $HEALTH"; continue; fi
    pass "$cls" "healthy before upgrade"
    [ "$CUSTOMER" = 0 ] || { settings_seen "$c"; before=$SEEN; }
    tool helm4 get manifest "$c" -n default > "$WORK/old-$c.yaml" 2>/dev/null
    # upgrade to this build
    out=$(tool helm4 upgrade "$c" "$CD/$c" -n default --reset-then-reuse-values --wait --timeout "${WAIT}s" 2>&1); rc=$?
    if [ "$rc" != 0 ] && grep -qi 'conflict' <<<"$out" && grep -qi 'compliancerule' <<<"$out"; then
      warn "$cls" "known bug #12: ComplianceRule field-manager conflict" "KNOWN BUG #12: the upgrade was refused for a ComplianceRule conflict (the kubequery agent applies the rules itself) – upgrade and rollback use --force-conflicts, as E3 does (ci/DECISIONS.md)"
      force=(--force-conflicts)
      out=$(tool helm4 upgrade "$c" "$CD/$c" -n default --reset-then-reuse-values --wait --timeout "${WAIT}s" "${force[@]}" 2>&1); rc=$?
    fi
    if [ "$rc" != 0 ]; then
      fail "$cls" "upgrade to this build ($tgt)" "helm4 upgrade from the released $ver failed: $(tail -3 <<<"$out" | tr '\n' ' ')"
    else
      pass "$cls" "upgrade to this build ($tgt)"
      if deployed "$c" "$c" "$tgt"; then pass "$cls" "upgraded to $tgt"; else fail "$cls" "upgraded to $tgt" "want deployed $c-$tgt, helm shows: ${DEP:-no release}"; fi
      if healthy "$c"; then pass "$cls" "healthy after upgrade"; else fail "$cls" "healthy after upgrade" "$HEALTH"; fi
      all=""; for m in ${MARKS[$c]}; do all+="${m%%=*} "; done
      [ "$CUSTOMER" = 0 ] || settings_kept "$cls" "customer settings still used after upgrade" "$c" "$all"
      tool helm4 get manifest "$c" -n default > "$WORK/new-$c.yaml" 2>/dev/null
      left=""
      while read -r k ns n; do
        [ -n "$k" ] || continue
        if [ "$ns" = - ]; then got=$(tool kubectl get "$k" "$n" --ignore-not-found -o name 2>&1)
        else got=$(tool kubectl get "$k" "$n" -n "$ns" --ignore-not-found -o name 2>&1); fi
        [ -z "$got" ] || left+="$k $([ "$ns" = - ] || echo "$ns/")$n; "
      done < <(comm -23 <(objects "$WORK/old-$c.yaml") <(objects "$WORK/new-$c.yaml"))
      if [ -z "$left" ]; then pass "$cls" "nothing left from $ver"
      else fail "$cls" "nothing left from $ver" "still in the cluster although this build's chart no longer has them: ${left%; }"; fi
      if [ -d "$CD/$c/crds" ]; then
        d=$(tool kubectl diff -f "$CD/$c/crds/" 2>&1); drc=$?
        case $drc in
          0) pass "$cls" "CRDs up to date" ;;
          1) warn "$cls" "CRDs up to date" "WARNING: the cluster keeps $ver's CRDs (helm never updates crds/ on an upgrade) – customers who upgrade must apply $CD/$c/crds/ themselves: $(grep -E '^[-+][^-+]' <<<"$d" | head -4 | tr '\n' ' ')" ;;
          *) incomplete "$cls" "CRDs up to date" "kubectl diff did not run: $(tail -2 <<<"$d" | tr '\n' ' ')" ;;
        esac
      fi
    fi
    # rollback – always (also after a failed upgrade: the customer's way back must work)
    out=$(tool helm4 rollback "$c" 1 -n default --wait --timeout "${WAIT}s" "${force[@]+"${force[@]}"}" 2>&1)
    if [ $? != 0 ]; then fail "$cls" "rollback to $ver" "helm4 rollback to revision 1 failed: $(tail -3 <<<"$out" | tr '\n' ' ')"
    elif ! deployed "$c" "$c" "$ver"; then fail "$cls" "rollback to $ver" "want deployed $c-$ver after the rollback, helm shows: ${DEP:-no release}"
    else
      pass "$cls" "rollback to $ver"
      if healthy "$c"; then pass "$cls" "healthy after rollback"; else fail "$cls" "healthy after rollback" "$HEALTH"; fi
      [ "$CUSTOMER" = 0 ] || settings_kept "$cls" "customer settings still used after rollback" "$c" "$before"
    fi
  done
  kind_delete "$CL"; CLUSTERS=("${CLUSTERS[@]/$CL}")
done

# ------------------------------------------------------------ 3. report ---
{
  echo "== Upgrade matrix (released versions from $REPO_URL, Kubernetes $K8S, Helm 4)"
  for c in $CHARTS; do printf '  %s: this build %s; from' "$c" "${TARGET[$c]}"; for i in $(seq 1 "$LINES_N"); do [ -z "${FROM[$c:$i]:-}" ] || printf ' %s' "${FROM[$c:$i]%% *}"; done; echo; done
  printf '%s\n' "${REPORT[@]+"${REPORT[@]}"}"
  echo "-- $FAILS failed, $INCOMPLETE could not be checked, $WARNS warning(s) / known bug(s)"
} | tee "$RESULTS_DIR/upgrade-matrix.txt"
junit_close
# UM_SLACK=1 (Helm-regression): a Slack message when the result is not green – the first FAIL / INCOMPLETE lines
rm -f "$RESULTS_DIR/slack.json"
if [ "${UM_SLACK:-0}" = 1 ] && [ $((FAILS + INCOMPLETE)) -gt 0 ]; then
  verdict=$([ "$FAILS" -gt 0 ] && echo "RED – $FAILS check(s) failed" || echo "YELLOW – $INCOMPLETE check(s) could not be run")
  text="Helm upgrade matrix (released versions -> $CD): $verdict"$'\n'"$(printf '%s\n' "${REPORT[@]}" | grep -E '^  (FAIL|INCOMPLETE) ' | head -8 | cut -c1-220)"${BUILD_URL:+$'\n'"$BUILD_URL"}
  tool jq -n --arg t "$text" '{text: $t}' > "$RESULTS_DIR/slack.json" 2>/dev/null \
    && tool jq -e '.text | length > 0' "$RESULTS_DIR/slack.json" >/dev/null 2>&1 \
    || { rm -f "$RESULTS_DIR/slack.json"; say "WARNING: the Slack message could not be written"; }
fi
[ "$FAILS" -gt 0 ] && exit 1
[ "$INCOMPLETE" -gt 0 ] && exit 3
exit 0
