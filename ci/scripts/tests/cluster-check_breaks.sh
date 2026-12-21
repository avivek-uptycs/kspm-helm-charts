#!/usr/bin/env bash
# =============================================================================
# Proves the cluster-check tests can FAIL: breaks ci/scripts/cluster-check.sh on purpose, one break at a time (in a
# copy – the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
# A break that is NOT caught means a test is missing or too weak.
#
# Run (from the repo root, ~2 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/cluster-check_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/cluster-check.sh; TESTS=ci/scripts/tests/cluster-check_test.sh; VAR=CHECK_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <sed expression on the script>
brk() {
  # shellcheck disable=SC2155  # basename cannot fail
  local what=$1 filter=$2 expr=$3 copy="$TMP/$(basename "$SCRIPT")"
  mkdir -p "$TMP/lib"; cp ci/scripts/lib/junit.sh "$TMP/lib/"
  cp "$SCRIPT" "$copy"; chmod +x "$copy"; sed -i "$expr" "$copy"
  if cmp -s "$SCRIPT" "$copy"; then
    echo "ERROR   break did not change the script (pattern not found): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (pattern not found)"); return
  fi
  env "$VAR=$copy" timeout 180 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 180 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

brk "API unreachable reported as a normal failure (exit 1 = looks like a chart problem)" "[api]" \
    's/  junit_close; exit 3/  junit_close; exit 1/'
brk "no time limit per call (a dead API hangs the run)" "API never answers" \
    's/OUT=\$(timeout "\$CALL_TIMEOUT" "\$@" 2>&1)/OUT=$("$@" 2>\&1)/'
brk "busybox timeout code 143 not recognised (no 'no answer within' hint)" "API never answers" \
    's/124|143)/124)/'
brk "NotReady nodes ignored" "[nodes]" \
    's/select(.ready != "True")/select(false)/'
brk "rights not checked" "[rights]" \
    's/if \[ "\$RC" = 0 \] && \[ "\$(tail -1 <<<"\$OUT")" = yes \]; then/if true; then/'
brk "release status ignored (failed / pending release passes)" "[deployed]" \
    's/elif \[ "\$st" != deployed \]; then/elif false; then/'
brk "release matched by name only (a release in another namespace counts)" "ANOTHER namespace" \
    "s/select(.namespace==\$ns and .name==\$n)\]' <<<\"\$H4\")/select(.name==\$n)]' <<<\"\$H4\")/"
brk "Helm 3 list without -a (hides pending releases -> false mismatch)" "[helm3-view]" \
    's/list -A -a -o json/list -A -o json/'
brk "Helm 3 view never compared" "[helm3-view]" \
    's/if \[ "\$v3" = "\$v4" \]; then/if true; then/'
brk "workloads matched by release name only (another namespace's release counts)" "OTHER releases" \
    's/ and .metadata.annotations\["meta.helm.sh\/release-namespace"\] == \$ns)/)/'
brk "ready count not compared" "[rolled-out]" \
    's/ or .ready != .want//'
brk "available count not compared" "[rolled-out]" \
    's/ or .available != .want//'
brk "generation not compared (rollout in progress passes)" "generation 4" \
    's/ or .gen != .seen//'
brk "updated count not compared (old pods pass)" "updated 0 of 1" \
    's/ or .updated != .want//'
brk "0 wanted replicas pass (workload runs nowhere)" "NOWHERE" \
    's/select(.want == 0 or /select(/'
brk "StatefulSets not looked at" "StatefulSet" \
    's/get daemonsets,deployments,statefulsets -A/get daemonsets,deployments -A/'
brk "pods selected by the FIRST label only" "2 labels" \
    's/map("\\(.key)=\\(.value)") | join(",")/map("\\(.key)=\\(.value)") | .[0:1] | join(",")/'
brk "terminating pods pass" "being deleted" \
    's/if .terminating then/if false then/'
brk "pod phase not checked" "ImagePullBackOff" \
    's/elif .phase != "Running" then/elif false then/'
brk "missing container statuses pass" "2 containers" \
    's/elif (.containers | length) < .declared then/elif false then/'
brk "image-not-pulled shown as plain 'not ready' (image problem not named)" "ImagePullBackOff" \
    's/(if .imageID == "" then "has no image digest (image not pulled)" else "not ready" end)/"not ready"/'
brk "workload without pods passes" "has no pod" \
    's/\[ "\$(jq length <<<"\$p")" = 0 \] \&\& problems+=/false \&\& problems+=/'
brk "matchExpressions selector not reported" "matchExpressions" \
    's/(.selector.matchExpressions \/\/ \[\]) | length > 0/false/'
brk "failed pod list call ignored" "pod list call fails" \
    's/if \[ "\$RC" != 0 \]; then problems+="\$wns\/\$wname: cannot list its pods/if false; then problems+="$wns\/$wname: cannot list its pods/'
brk "Protect state not recorded" "[baseline]" \
    's/protect:(.image | contains("Uptycs-Protect"))/protect:false/'
brk "Helm 3 revision stored as text" "[baseline]" \
    's/ | if . then .revision |= tonumber else . end//'
brk "release history not recorded" "[baseline]" \
    "s/'.history = \[\$h\[\] | {revision, status, chart, updated, description}\]'/'.history = []'/"
brk "Protect 'false' printed as unknown (jq // treats false as missing)" "[baseline]" \
    "s/'if .protect == null then \"unknown\" else .protect end'/'.protect \/\/ \"unknown\"'/"
brk "a non-reading call slips in (helm get values)" "[read-only]" \
    's/^kc version -o json$/kc version -o json; call "$HELM4" get values kubequery -n default/'
brk "CHECK_RELEASES not validated" "[usage]" \
    's/|| { echo "ERROR: CHECK_RELEASES entry/|| true || { echo "ERROR: CHECK_RELEASES entry/'

echo
echo "Cluster-check breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
