#!/usr/bin/env bash
# =============================================================================
# cluster-upgrade.sh – E3: upgrade the releases ALREADY on the QA cluster to the charts in this workspace (main, or a
# developer branch put there by the "Chart branch" stage), check them, and ALWAYS roll back to where they were.
#
# Why in place: both charts use fixed cluster-wide names (CRDs, ClusterRoles, webhooks, namespaces) – a second copy
# cannot be installed next to the QA team's. So we upgrade theirs, the way a customer upgrades, and put it back.
#
# Per release (one after the other – only ONE release is ever away from its baseline):
#   1. baseline    cluster-check.sh for this release must pass (healthy before we touch it); records revision, chart,
#                  images + digests                                   (not healthy -> this release is not touched)
#   2. render      the target chart renders against the cluster with the release's own values
#   2b. images     (C1b) every image of that render is in ci/cluster/image-allowlist.yaml or already runs in the
#                  release (baseline pods) – else REFUSED: not upgraded, reason in $RESULTS_DIR/upgrade-refused.txt
#                  (helm4 upgrade --dry-run=server: only renders + lookups, sends NOTHING to the API server;
#                  Secrets hidden, output kept in memory, never printed)
#   3. bug #12     every ComplianceRule of the render is applied as field manager "helm" with a real SERVER dry-run
#                  (kubectl apply --server-side --dry-run=server, nothing saved) WITHOUT --force-conflicts:
#                  conflicts -> known-bug SKIP naming the rules (the upgrade then uses --force-conflicts),
#                  none -> PASS (e.g. a branch that fixed bug #13)
#   4. CRDs        helm never updates crds/ on an upgrade: each crds/ file is compared with the cluster
#                  (kubectl diff, dry-run) – a difference is reported as a WARNING (skipped case), not a failure
#   5. upgrade     helm4 upgrade --reset-then-reuse-values --wait (values and secrets stay on the cluster, the new
#                  chart's defaults are added – what "helm upgrade -f my-values.yaml" does for a customer)
#   6. after       wait until cluster-check passes; latest revision deployed with the target chart; every container
#                  that was there before still runs the same image
#   7. rollback    ALWAYS when step 5 ran (also when it failed): helm4 rollback <baseline revision> --wait
#                  --force-conflicts (rollback writes the rules too, so it would hit bug #12 as well)
#   8. back        wait until cluster-check passes; latest revision deployed with the baseline chart; exactly the
#                  baseline containers, images AND digests
#   Agent checks (ci/scripts/cluster-agents.sh, read-only, UPGRADE_AGENT_CHECKS=1): are the agents of the release
#   really enrolled at Uptycs and is what the chart switched on active – at 3 points:
#     before          after step 1 (baseline). Its result is the baseline of the two later ones. A failure here is
#                     reported (red) but does NOT stop the upgrade: the cluster itself is healthy (step 1), and a
#                     problem that was already there is then KNOWN later instead of blamed on the chart.
#     after-upgrade   after step 6, before the rollback (only if the upgrade ran). Window from the upgrade's start.
#     after-rollback  after step 8 (only if the release is back at its baseline). Window from the rollback's start.
#   A failed agent check never skips the rollback, and never marks the lock BROKEN by itself (exit 1, not 4).
#   Details: JUnit junit-cluster-agents-<release>-<phase>.xml, results $RESULTS_DIR/cluster/agents-<release>-<phase>.json.
#   Rollback failed or not back at the baseline -> exit 4 and the remaining releases are NOT touched:
#   cluster-run.sh then marks the cluster lock BROKEN, so no run starts until a human checked the cluster.
#
# Never reads values or Secret contents. Helm's normal output goes to /dev/null; error text is shown with long
# base64-looking strings replaced by <redacted>.
#
# Run it through cluster-run.sh (it holds the cluster lock):   LOCK_HOLDER=me@laptop ci/scripts/cluster-run.sh check upgrade
#
# Environment:
#   UPGRADE_RELEASES      "default/k8sosquery default/kubequery"   <namespace>/<release>; chart = $CHARTS_DIR/<release>
#   CHARTS_DIR            charts
#   UPGRADE_TIMEOUT       300   seconds for each helm upgrade / rollback (helm --timeout)
#   UPGRADE_WAIT_SECONDS  300   how long to wait for the release to be healthy again after upgrade / rollback
#   UPGRADE_POLL_SECONDS  10
#   RESULTS_DIR           ci-results   (JUnit $RESULTS_DIR/junit-cluster-upgrade.xml, evidence in $RESULTS_DIR/cluster/)
#   CALL_TIMEOUT          60    seconds per kubectl call
#   UPGRADE_AGENT_CHECKS  1     0 = no agent checks (only for a quick run – the report then says they were skipped)
#   AGENT_WAIT            300   seconds the agent checks wait for proof (enrolled / data / settings) – cluster-agents.sh
#   KUBECTL / HELM4 / CLUSTER_CHECK / IMAGE_GATE / CLUSTER_AGENTS   kubectl / helm4 / ci/scripts/cluster-check.sh /
#                         ci/scripts/image-gate.sh / ci/scripts/cluster-agents.sh
#                         (tests use fakes; IMAGE_ALLOWLIST is passed on to image-gate.sh)
#
# Exit codes: 0 all good · 1 a check failed, every release is back at its baseline · 2 usage or preflight ·
#             3 cluster API unreachable before anything was changed · 4 a release is NOT back at its baseline
#             (rollback failed or not verified) – a human must check the cluster
# =============================================================================
set -uo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
KUBECTL=${KUBECTL:-kubectl}
HELM4=${HELM4:-helm4}
CHECK=${CLUSTER_CHECK:-$DIR/cluster-check.sh}
GATE=${IMAGE_GATE:-$DIR/image-gate.sh}
AGENTS=${CLUSTER_AGENTS:-$DIR/cluster-agents.sh}
AGENT_CHECKS=${UPGRADE_AGENT_CHECKS:-1}
RELEASES=${UPGRADE_RELEASES:-"default/k8sosquery default/kubequery"}
CHARTS_DIR=${CHARTS_DIR:-charts}
TIMEOUT=${UPGRADE_TIMEOUT:-300}
WAIT=${UPGRADE_WAIT_SECONDS:-300}
POLL=${UPGRADE_POLL_SECONDS:-10}
CALL_TIMEOUT=${CALL_TIMEOUT:-60}
RESULTS_DIR=${RESULTS_DIR:-ci-results}
EVID=$RESULTS_DIR/cluster
# shellcheck source=lib/junit.sh
. "$DIR/lib/junit.sh"
usage() { sed -n '/^# Run it/,/^# Exit codes/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }

[ $# -eq 0 ] || usage
for v in TIMEOUT WAIT CALL_TIMEOUT; do [[ "${!v}" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: $v must be a whole number > 0" >&2; exit 2; }; done
[[ "$POLL" =~ ^[0-9]+$ ]] || { echo "ERROR: UPGRADE_POLL_SECONDS must be a whole number" >&2; exit 2; }
[[ "$AGENT_CHECKS" =~ ^[01]$ ]] || { echo "ERROR: UPGRADE_AGENT_CHECKS must be 0 or 1" >&2; exit 2; }
[ -n "${RELEASES// /}" ] || { echo "ERROR: UPGRADE_RELEASES is empty" >&2; exit 2; }
for r in $RELEASES; do
  [[ "$r" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?/[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
    || { echo "ERROR: UPGRADE_RELEASES entry '$r' is not <namespace>/<release>" >&2; exit 2; }
done

TMP=$(mktemp -d)
mkdir -p "$EVID"
junit_open "$RESULTS_DIR/junit-cluster-upgrade.xml" "cluster-upgrade"
RC=0; CHILD=""; CLASS=cluster.upgrade; PHASE=""; REFUSED=(); AGENTS_BASE=""
worst() { [ "$1" -gt "$RC" ] && RC=$1; return 0; }
pass() { junit_pass "$CLASS" "$1"; echo "PASS  $1"; }
fail() { junit_fail "$CLASS" "$1" "$2" "$2"$'\n'"${3:-}"; echo "FAIL  $1"; echo "  $2"; [ -z "${3:-}" ] || sed 's/^/  /' <<<"$3"; }
skip() { junit_skip "$CLASS" "$1" "$2"; echo "SKIP  $1 – $2"; }
# hide anything that looks like key material (long base64) in error text we show
redact() { sed -E 's#[A-Za-z0-9+/]{40,}={0,2}#<redacted>#g'; }
bye() { junit_close; rm -rf "$TMP"; exit "$RC"; }
# run <cmd...>: in the background + wait, so an abort (TERM) is handled at once, not after a 5-minute helm --wait
run() { "$@" & CHILD=$!; wait "$CHILD"; local rc=$?; CHILD=""; return "$rc"; }
aborted() {
  trap '' TERM INT HUP
  [ -z "$CHILD" ] || { kill "$CHILD" 2>/dev/null; wait "$CHILD" 2>/dev/null; }
  fail "${PHASE:-run} – run finished" "run aborted during: ${PHASE:-start}" \
"If this was during an upgrade or rollback, the release may be half-changed (status pending-upgrade / pending-rollback).
Check: helm4 history <release> -n <namespace>; repair: helm4 rollback <release> <baseline revision> -n <namespace> --force-conflicts
(baseline revision: $EVID/upgrade-<release>-before.json, .releases[0].helm4.revision)"
  worst 1; bye
}
trap aborted TERM INT HUP

# check_phase <ns/name> <phase>: cluster-check.sh for this one release -> CRC, CJSON (evidence), CLOG
check_phase() {
  CJSON=$EVID/upgrade-${1#*/}-$2.json; CLOG=$EVID/upgrade-${1#*/}-$2.log
  run env CHECK_RELEASES="$1" JUNIT_FILE=/dev/null BASELINE_FILE="$CJSON" CALL_TIMEOUT="$CALL_TIMEOUT" "$CHECK" > "$CLOG" 2>&1; CRC=$?
}
# wait_healthy <ns/name> <phase>: repeat the check until it passes or WAIT seconds are over
wait_healthy() {
  local end=$(( $(date +%s) + WAIT ))
  while :; do
    check_phase "$1" "$2"
    [ "$CRC" = 0 ] && return 0
    [ "$(date +%s)" -ge "$end" ] && return 1
    run sleep "$POLL"
  done
}
rel()    { jq -r ".releases[0].$1 // empty" "$2" 2>/dev/null; }
# images <json> full|tag: one line per (workload, container): with digest (full) or without (tag)
images() { jq -r --arg m "$2" '[.releases[0].pods[]? as $p | $p.containers[] | "\($p.workload) \(.name) \(.image)" + (if $m == "full" then " \(.imageID)" else "" end)] | .[]' "$1" 2>/dev/null | LC_ALL=C sort -u; }
# agents <ns/name> <phase> [<since epoch>]: the read-only agent checks of one release (cluster-agents.sh). Writes its
# own JUnit (classes cluster.agents.<phase>.*); here ONE case sums it up. Never stops the run: the caller goes on
# (the rollback always follows). Sets AGENTS_BASE after "before" (baseline of the later phases).
agents() {
  local r=$1 ph=$2 since=${3:-} n=${1#*/} T_AG lg res arc sum
  T_AG="$1: agents $ph: enrolled at Uptycs, chart settings delivered, features active"
  if [ "$AGENT_CHECKS" = 0 ]; then skip "$T_AG" "switched off (UPGRADE_AGENT_CHECKS=0)"; return 0; fi
  lg=$EVID/agents-$n-$ph.log; res=$EVID/agents-$n-$ph.json
  [ "$ph" = before ] && { AGENTS_BASE=""; rm -f "$res"; }
  PHASE="$r agent checks $ph"
  local opt=()
  [ -z "$since" ] || opt+=("AGENT_SINCE=$(date -u -d "@$since" +%Y-%m-%dT%H:%M:%SZ)")
  [ -z "$AGENTS_BASE" ] || opt+=("AGENT_BASELINE=$AGENTS_BASE")
  run env AGENT_RELEASES="$r" "${opt[@]}" JUNIT_FILE="$RESULTS_DIR/junit-cluster-agents-$n-$ph.xml" \
      AGENT_RESULTS="$res" CALL_TIMEOUT="$CALL_TIMEOUT" KUBECTL="$KUBECTL" RESULTS_DIR="$RESULTS_DIR" \
      "$AGENTS" "$ph" > "$lg" 2>&1; arc=$?
  [ "$ph" = before ] && [ -s "$res" ] && AGENTS_BASE=$res
  grep -E '^(PASS|FAIL|BLOCKED|KNOWN|OFF|UNPROVEN|FIXED\?) ' "$lg" | cut -c1-160 | sed 's/^/      /'
  sum=$(grep -E '^== Agent checks \(' "$lg" | tail -1 | sed 's/^== //')
  case $arc in
    0) pass "$T_AG"; echo "      $sum" ;;
    1) fail "$T_AG" "${sum:-an agent check failed}" "$(grep -E -A6 '^(FAIL|BLOCKED) ' "$lg" | grep -v '^--$' | head -40)
Each check is its own test case (group QA cluster › agents $ph). Full log: $lg
Repro: AGENT_RELEASES=$r ci/scripts/cluster-agents.sh $ph"
       worst 1 ;;
    *) fail "$T_AG" "the agent checks could not run (exit $arc) – nothing about the agents is proven" "$(tail -8 "$lg")
Full log: $lg
Repro: AGENT_RELEASES=$r ci/scripts/cluster-agents.sh $ph"
       worst 1 ;;
  esac
  return 0
}
# the FAIL lines of a cluster-check log with their reason and the details it shows (the "| ..." lines)
failed_lines() { grep -E '^FAIL|^  [^ ]|^ +\| ' "$1" | grep -vE '^  (Why it matters|Repro:|Fix:)' | head -20; }

echo "== Upgrade test – releases: $RELEASES – charts from $CHARTS_DIR/"
STOP=""
for r in $RELEASES; do
  ns=${r%%/*}; name=${r#*/}; chart=$CHARTS_DIR/$name; T="$r:"
  if [ -n "$STOP" ]; then
    skip "$T not tested" "$STOP is NOT back at its baseline – nothing else is touched until a human checked the cluster"; continue
  fi
  echo "== $r"

  # ---------------------------------------------------------------- 1. baseline ---
  PHASE="$r baseline"
  if [ ! -f "$chart/Chart.yaml" ]; then
    fail "$T baseline: healthy before the upgrade" "no chart $chart/Chart.yaml in this workspace – nothing to upgrade to" "Repro: ls $CHARTS_DIR"
    worst 2; continue
  fi
  target=$(yq -r '.name + "-" + .version' "$chart/Chart.yaml" 2>/dev/null)
  check_phase "$r" before; BEFORE=$CJSON
  if [ "$CRC" = 3 ]; then
    fail "$T baseline: healthy before the upgrade" "cannot talk to the cluster API – nothing was changed" "$(tail -5 "$CLOG")
Repro: kubectl version"
    worst 3; later=0
    for x in $RELEASES; do [ "$later" = 1 ] && skip "$x: not tested" "cluster API unreachable"; [ "$x" = "$r" ] && later=1; done
    bye
  fi
  if [ "$CRC" != 0 ]; then
    fail "$T baseline: healthy before the upgrade" "release $r is not healthy BEFORE the upgrade – not touched (an old problem would be blamed on the chart)" \
"$(failed_lines "$CLOG")
Full check: $CLOG
Repro: CHECK_RELEASES=$r ci/scripts/cluster-check.sh"
    worst 1; continue
  fi
  B=$(rel helm4.revision "$BEFORE"); bchart=$(rel helm4.chart "$BEFORE")
  if [ "${bchart%-*}" != "${target%-*}" ]; then
    fail "$T baseline: healthy before the upgrade" "release $r runs chart '$bchart', but $chart is chart '$target' – not touched" \
"The release name decides the chart folder ($CHARTS_DIR/<release>). Repro: helm4 list -n $ns; yq .name $chart/Chart.yaml"
    worst 1; continue
  fi
  pass "$T baseline: healthy before the upgrade"
  echo "      revision $B, chart $bchart -> target $target ($chart)"
  agents "$r" before

  # ---------------------------------------------------------------- 2. render ---
  PHASE="$r render"
  T_RENDER="$T target chart renders with the release's values"
  out=$(run timeout "$((TIMEOUT + 60))" "$HELM4" upgrade "$name" "$chart" -n "$ns" --reset-then-reuse-values \
          --dry-run=server --hide-secret 2>"$TMP/err"); hrc=$?
  if [ "$hrc" != 0 ]; then
    fail "$T_RENDER" "the chart under test does not render for this release (exit $hrc) – NOT upgraded" \
"$(redact < "$TMP/err" | head -20)
Nothing was changed (render only).
Repro: helm4 upgrade $name $chart -n $ns --reset-then-reuse-values --dry-run=server --hide-secret > /dev/null"
    worst 1; out=""; continue
  fi
  pass "$T_RENDER"

  # ---------------------------------------------------------------- 2b. images (C1b) ---
  # Every image of the render must be in ci/cluster/image-allowlist.yaml or already run in this release (the
  # baseline's pods, recorded by cluster-check in step 1 – no manifest or Secret is read). Else REFUSED: this release
  # is not upgraded, ci-results/upgrade-refused.txt names the image(s) -> report INCOMPLETE, Jenkins yellow.
  PHASE="$r image check"
  T_IMG="$T images allowed (ci/cluster/image-allowlist.yaml or already running in the release)"
  printf '%s\n' "$out" > "$TMP/render.out"
  jq '[.releases[0].pods[]?.containers[]?.image | select(type == "string") | {image: .}]' "$BEFORE" > "$TMP/running.json" 2>/dev/null \
    || { echo "      WARNING: the baseline's images could not be read – only the allow-list counts"; echo '[]' > "$TMP/running.json"; }
  gout=$(run "$GATE" check "$TMP/render.out" --helm-output --running "$TMP/running.json" 2>&1); grc=$?
  rm -f "$TMP/render.out"
  gout=$(redact <<<"$gout")
  case $grc in
    0) pass "$T_IMG"; sed 's/^/      /' <<<"$gout" ;;
    3) why=$(tail -1 <<<"$gout"); why=${why#IMAGES: REFUSED: }
       skip "$T_IMG" "REFUSED – $r was NOT upgraded: image(s) not allowed: $why. Adding an image is a reviewed change of ci/cluster/image-allowlist.yaml"
       sed 's/^/      /' <<<"$gout"
       mkdir -p "$RESULTS_DIR" && printf 'image check REFUSED the QA upgrade of %s (not upgraded): %s\n' "$r" "$why" >> "$RESULTS_DIR/upgrade-refused.txt"
       REFUSED+=("$r"); out=""; continue ;;
    *) fail "$T_IMG" "the image check could not run (exit $grc) – $r NOT upgraded" "$gout
Repro: helm4 upgrade $name $chart -n $ns --reset-then-reuse-values --dry-run=server --hide-secret > r.txt; ci/scripts/image-gate.sh check r.txt --helm-output"
       worst 1; out=""; continue ;;
  esac
  # the rendered objects, between "MANIFEST:" and "NOTES:"; only ComplianceRules are written out (one file each)
  rm -rf "$TMP/rules"; mkdir -p "$TMP/rules"
  awk -v d="$TMP/rules" '
    function flush() { if (keep) { n++; printf "%s", doc > (d "/" n ".yaml"); close(d "/" n ".yaml") } doc = ""; keep = 0 }
    /^MANIFEST:/ { m = 1; next }
    /^NOTES:/    { if (m) flush(); m = 0 }
    !m { next }
    /^---/ { flush(); next }
    { doc = doc $0 "\n"; if ($0 == "kind: ComplianceRule") keep = 1 }
    END { if (m) flush() }' <<<"$out"
  out=""
  FORCE=()

  # ---------------------------------------------------------------- 3. bug #12 ---
  PHASE="$r bug #12 check"
  nrules=$(find "$TMP/rules" -name '*.yaml' | wc -l | tr -d ' ')
  if [ "$nrules" -gt 0 ]; then
    T12="$T known bug #12: Helm 4 upgrade without --force-conflicts"
    conflicts=""; errors=""
    for f in "$TMP"/rules/*.yaml; do
      rn=$(yq -r '.metadata.name' "$f")
      ao=$(run timeout "$CALL_TIMEOUT" "$KUBECTL" apply --server-side --field-manager=helm --dry-run=server -f "$f" 2>&1); arc=$?
      [ "$arc" = 0 ] && continue
      if grep -q 'Apply failed with .* conflict' <<<"$ao"; then
        conflicts+="$rn ($(grep '^- ' <<<"$ao" | sed 's/^- //' | paste -sd' ' -) owned by $(grep -o 'conflicts with "[^"]*"' <<<"$ao" | head -1 | cut -d'"' -f2))"$'\n'
      else
        errors+="$rn: $(redact <<<"$ao" | head -3 | paste -sd' ' -)"$'\n'
      fi
    done
    conflicts=$(sed '/^$/d' <<<"$conflicts"); errors=$(sed '/^$/d' <<<"$errors")
    if [ -n "$errors" ]; then
      fail "$T12" "server dry-run of the ComplianceRules failed (not a field conflict)" "$errors
Repro: helm4 upgrade $name $chart -n $ns --reset-then-reuse-values --dry-run=server --hide-secret | (pick one ComplianceRule) | kubectl apply --server-side --field-manager=helm --dry-run=server -f -"
      worst 1
    elif [ -n "$conflicts" ]; then
      skip "$T12" "KNOWN BUG #12: $(grep -c . <<<"$conflicts") of $nrules ComplianceRule(s) conflict with the agent's own text – a customer's Helm 4 upgrade fails without --force-conflicts (cause: bug #13); this run upgrades WITH --force-conflicts – see ci/DECISIONS.md. Rules: $(paste -sd';' - <<<"$conflicts")"
      FORCE=(--force-conflicts)
    else
      pass "$T12"
      echo "      $nrules ComplianceRules: no field conflict – a Helm 4 upgrade needs no --force-conflicts (bug #12 not seen)"
    fi
  fi

  # ---------------------------------------------------------------- 4. CRDs ---
  PHASE="$r CRD check"
  if [ -d "$chart/crds" ]; then
    T_CRD="$T CRDs in crds/ match the cluster (helm upgrade never updates them)"
    diffs=""; derr=""
    for f in "$chart"/crds/*.yaml "$chart"/crds/*.yml; do
      [ -f "$f" ] || continue
      d=$(run timeout "$CALL_TIMEOUT" "$KUBECTL" diff --server-side --field-manager=helm --force-conflicts -f "$f" 2>&1); drc=$?
      case $drc in
        0) ;;
        1) diffs+="--- $(basename "$f"):"$'\n'"$(head -30 <<<"$d")"$'\n' ;;
        *) derr+="$(basename "$f"): $(head -3 <<<"$d" | paste -sd' ' -)"$'\n' ;;
      esac
    done
    if [ -n "$derr" ]; then
      fail "$T_CRD" "could not compare crds/ with the cluster" "$derr
Repro: kubectl diff --server-side --field-manager=helm --force-conflicts -f $chart/crds/"
      worst 1
    elif [ -n "$diffs" ]; then
      skip "$T_CRD" "WARNING: a CRD in $chart/crds/ differs from the cluster – helm upgrade does NOT apply it, so upgrading customers keep the old CRD (or none, if it is new) unless they apply it by hand"
      sed 's/^/      | /' <<<"$diffs"
    else
      pass "$T_CRD"
    fi
  fi

  # ---------------------------------------------------------------- 5. upgrade ---
  PHASE="$r upgrade"
  T_UP="$T upgrade to $target (helm 4)"
  UP_START=$(date -u +%s)
  echo "      helm4 upgrade $name $chart -n $ns --reset-then-reuse-values --wait --timeout ${TIMEOUT}s ${FORCE[*]:-}"
  run timeout "$((TIMEOUT + 120))" "$HELM4" upgrade "$name" "$chart" -n "$ns" --reset-then-reuse-values --wait \
      --timeout "${TIMEOUT}s" "${FORCE[@]}" >/dev/null 2>"$TMP/err"; urc=$?
  if [ "$urc" = 0 ]; then
    pass "$T_UP"
    # ---------------------------------------------------------------- 6. after ---
    PHASE="$r check after upgrade"
    T_AFTER="$T healthy after the upgrade"
    wait_healthy "$r" after-upgrade; hrc=$?
    probs=""
    if [ "$hrc" != 0 ]; then
      probs+="not healthy within $WAIT s after the upgrade:"$'\n'"$(failed_lines "$CLOG")"$'\n'
    else
      ar=$(rel helm4.revision "$CJSON"); ast=$(rel helm4.status "$CJSON"); ach=$(rel helm4.chart "$CJSON")
      [ "$ach" = "$target" ] && [ "$ast" = deployed ] && [ "$ar" -gt "$B" ] 2>/dev/null \
        || probs+="latest revision $ar is '$ast' with chart '$ach' – expected a revision above $B, deployed, chart $target"$'\n'
      gone=$(comm -23 <(images "$BEFORE" tag) <(images "$CJSON" tag))
      [ -z "$gone" ] || probs+="containers that ran before are gone or run another image now (workload container image):"$'\n'"$(sed 's/^/  before: /' <<<"$gone")"$'\n'"$(comm -13 <(images "$BEFORE" tag) <(images "$CJSON" tag) | sed 's/^/  now:    /')"$'\n'
      new=$(comm -13 <(images "$BEFORE" tag) <(images "$CJSON" tag))
      [ -n "$new" ] && [ -z "$gone" ] && echo "      new containers after the upgrade: $(paste -sd';' - <<<"$new")"
    fi
    if [ -z "$probs" ]; then pass "$T_AFTER"
    else
      fail "$T_AFTER" "release $r is not right after the upgrade to $target" "$probs
The images come from the release's own values (kept by --reset-then-reuse-values) – a changed image means the chart changed it.
Evidence: $CJSON, $CLOG
Repro: helm4 history $name -n $ns; CHECK_RELEASES=$r ci/scripts/cluster-check.sh"
      worst 1
    fi
    agents "$r" after-upgrade "$UP_START"      # also when not healthy: shows what the agents say (rollback follows)
  else
    fail "$T_UP" "helm4 upgrade failed (exit $urc) – rolling back" "$(redact < "$TMP/err" | head -20)
Repro: helm4 upgrade $name $chart -n $ns --reset-then-reuse-values --wait ${FORCE[*]:-}"
    skip "$T healthy after the upgrade" "the upgrade failed"
    [ "$AGENT_CHECKS" = 0 ] || skip "$r: agents after-upgrade: enrolled at Uptycs, chart settings delivered, features active" "the upgrade failed"
    worst 1
  fi

  # ---------------------------------------------------------------- 7. rollback (always) ---
  PHASE="$r rollback"
  T_RB="$T rollback to revision $B"
  RB_START=$(date -u +%s)
  echo "      helm4 rollback $name $B -n $ns --wait --timeout ${TIMEOUT}s --force-conflicts"
  run timeout "$((TIMEOUT + 120))" "$HELM4" rollback "$name" "$B" -n "$ns" --wait --timeout "${TIMEOUT}s" --force-conflicts \
      >/dev/null 2>"$TMP/err"; rrc=$?
  if [ "$rrc" != 0 ]; then
    fail "$T_RB" "helm4 rollback FAILED (exit $rrc) – release $r is NOT back at its baseline" "$(redact < "$TMP/err" | head -20)
A human must check: helm4 history $name -n $ns
Repair:  helm4 rollback $name $B -n $ns --wait --force-conflicts
Baseline: $BEFORE"
    skip "$T back at the baseline after the rollback" "the rollback failed"
    [ "$AGENT_CHECKS" = 0 ] || skip "$r: agents after-rollback: enrolled at Uptycs, chart settings delivered, features active" "the rollback failed – a human must check the release first"
    worst 4; STOP=$r; continue
  fi
  pass "$T_RB"

  # ---------------------------------------------------------------- 8. back at baseline ---
  PHASE="$r check after rollback"
  T_BACK="$T back at the baseline after the rollback"
  wait_healthy "$r" after-rollback; hrc=$?
  probs=""
  if [ "$hrc" != 0 ]; then
    probs+="not healthy within $WAIT s after the rollback:"$'\n'"$(failed_lines "$CLOG")"$'\n'
  else
    br=$(rel helm4.revision "$CJSON"); bst=$(rel helm4.status "$CJSON"); bch=$(rel helm4.chart "$CJSON")
    [ "$bch" = "$bchart" ] && [ "$bst" = deployed ] && [ "$br" -gt "$B" ] 2>/dev/null \
      || probs+="latest revision $br is '$bst' with chart '$bch' – expected a revision above $B, deployed, chart $bchart"$'\n'
    if [ "$(images "$BEFORE" full)" != "$(images "$CJSON" full)" ]; then   # comm, not diff: busybox diff has no <> lines
      probs+="containers / images / digests differ from the baseline:"$'\n'"$(comm -23 <(images "$BEFORE" full) <(images "$CJSON" full) | sed 's/^/  before: /')"$'\n'"$(comm -13 <(images "$BEFORE" full) <(images "$CJSON" full) | sed 's/^/  now:    /')"$'\n'
    fi
  fi
  if [ -z "$probs" ]; then pass "$T_BACK"; agents "$r" after-rollback "$RB_START"
  else
    fail "$T_BACK" "release $r is NOT back at its baseline after the rollback" "$probs
A human must check before the next run (the cluster lock is marked BROKEN).
Baseline: $BEFORE   now: $CJSON
Repro: helm4 history $name -n $ns; CHECK_RELEASES=$r ci/scripts/cluster-check.sh"
    [ "$AGENT_CHECKS" = 0 ] || skip "$r: agents after-rollback: enrolled at Uptycs, chart settings delivered, features active" "not back at the baseline – a human must check the release first"
    worst 4; STOP=$r; continue
  fi
done
PHASE=""

if [ "$RC" = 0 ] && [ "${#REFUSED[@]}" -gt 0 ]; then
  echo "== UPGRADE TEST: INCOMPLETE – NOT upgraded (image not allowed): ${REFUSED[*]}; every other release upgraded, checked and rolled back"
elif [ "$RC" = 0 ]; then echo "== UPGRADE TEST: PASSED – every release upgraded, checked and rolled back to its baseline"
elif [ "$RC" = 4 ]; then echo "== UPGRADE TEST: FAILED – a release is NOT back at its baseline: a human must check the cluster (details above)"
else echo "== UPGRADE TEST: FAILED – see the FAIL lines above; every touched release is back at its baseline"; fi
bye
