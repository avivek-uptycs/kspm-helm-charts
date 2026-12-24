#!/usr/bin/env bash
# =============================================================================
# Proves the cluster-run tests can FAIL: breaks ci/scripts/cluster-run.sh on purpose, one break at a time (in a
# copy – the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
# A break that is NOT caught means a test is missing or too weak.
#
# Run (from the repo root, ~2 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/cluster-run_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/cluster-run.sh; TESTS=ci/scripts/tests/cluster-run_test.sh; VAR=RUN_SCRIPT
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

brk "a failed step skips the release (lock stays held for 5 min)" "check fails" \
    's/^  worst "\$src"$/  worst "$src"; [ "$src" = 0 ] || exit "$src"/'
brk "steps still run when the lock could not be taken" "[no-lock]" \
    's/^if \[ "\$arc" != 0 \]; then/if false; then/'
brk "BROKEN lock reported as plain 'busy' (exit 1)" "BROKEN" \
    's/  RC=\$arc; \[ "\$arc" -le 5 \] || RC=1/  RC=1/'
brk "unknown acquire codes passed through" "unexpected code" \
    's/  RC=\$arc; \[ "\$arc" -le 5 \] || RC=1/  RC=$arc/'
brk "LOCK_HOLDER not required" "[usage]" \
    's/\[ -n "\${LOCK_HOLDER:-}" \] || {/true || {/'
brk "lost lock not reported (results look trustworthy)" "[lost]" \
    's/^    if \[ -f "\$LOCK_LOST_FILE" \]; then$/    if false; then/'
brk "steps go on after the lock was lost" "[lost]" \
    's/^  if \[ -f "\$LOCK_LOST_FILE" \]; then   # going on/  if false; then   # going on/'
brk "the LAST exit code is kept, not the worst" "WORST code" \
    's/^worst() { \[ "\$1" -gt "\$RC" \] \&\& RC=\$1; return 0; }/worst() { RC=$1; }/'
brk "failed release not reported" "release fails" \
    's/    if \[ "\$rc" = 0 \]; then junit_pass "\$CLASS" "lock: released"/    if true; then junit_pass "$CLASS" "lock: released"/'
brk "abort handled only after the running command ends (acquire may wait 30 min)" "[abort]" \
    's/^run() { "\$@" & CHILD=\$!; wait "\$CHILD"; local rc=\$?; CHILD=""; return "\$rc"; }/run() { "$@"; }/'
brk "abort does not release the lock" "read-only check" \
    's/^  finish; bye$/  bye/'
brk "abort during a CHANGING step releases instead of marking BROKEN" "CHANGES the cluster" \
    's/\[\[ "\$READ_ONLY_STEPS" != \*" \$STEP "\* \]\]/false/'
brk "a BROKEN lock is released afterwards" "CHANGES the cluster" \
    's/^  \[ "\$BROKEN" = 0 \] || return 0 .*/  true/'
brk "heartbeat never started" "heartbeat" \
    's/^"\$LOCK" heartbeat \& HB=\$!/HB=""/'
brk "heartbeat not stopped at the end" "lock free, check passes" \
    's/^stop_heartbeat() { \[ -z "\$HB" \] || { kill "\$HB" 2>\/dev\/null; wait "\$HB" 2>\/dev\/null; HB=""; }; }/stop_heartbeat() { HB=""; }/'

brk "preflight: missing tool not noticed (old tool image 1.0 goes on)" "a tool is missing" \
    's/command -v "\$tool" >\/dev\/null 2>\&1 || PRE+=/true || PRE+=/'
brk "preflight: default tool list without helm4" "default tool list" \
    's/\${HELM4:-helm4} //'
brk "preflight: KUBECONFIG file not checked (missing credential goes on)" "missing file" \
    's/if \[ ! -f "\$kc" \] || \[ ! -r "\$kc" \]; then/if false; then/'
brk "preflight: a directory accepted as KUBECONFIG" "is a directory" \
    's/if \[ ! -f "\$kc" \] || \[ ! -r "\$kc" \]; then/if [ ! -r "$kc" ]; then/'
brk "preflight: empty KUBECONFIG accepted" "is empty" \
    's/elif \[ ! -s "\$kc" \]; then/elif false; then/'
brk "preflight: only the first file of a KUBECONFIG list checked" "list a:b, b missing" \
    's/for kc in "\${KCS\[@\]}"; do/for kc in "${KCS[0]}"; do/'
brk "preflight: no ~/.kube/config check when KUBECONFIG is unset" "KUBECONFIG unset" \
    's/^elif \[ ! -r "\${HOME:-\/}\/.kube\/config" \]; then/elif false; then/'
brk "preflight failure still takes the lock and runs the steps" "[preflight]" \
    's/^  exit 2$/  :/'
# ---- E3: step upgrade
brk "upgrade runs although the check failed (cluster not known-good)" "[upgrade] check FAILS" \
    's/if \[ "\$s" = upgrade \] \&\& \[ "\$RC" != 0 \]; then/if false; then/'
brk "upgrade step never started" "[upgrade] check passes" \
    's/ upgrade) run "\$UPGRADE"; src=\$? ;;//'
brk "exit 4 (release not back) does not mark the lock BROKEN" "[upgrade] upgrade ends with exit 4" \
    's/if \[ "\$src" = 4 \] \&\& \[\[/if false \&\& [[/'
brk "exit 4 of the READ-ONLY check marks the lock BROKEN" "[upgrade][edge]" \
    's/if \[ "\$src" = 4 \] \&\& \[\[ "\$READ_ONLY_STEPS" != \*" \$s "\* \]\]; then/if [ "$src" = 4 ]; then/'
brk "steps still run after the lock was marked BROKEN" "[upgrade] upgrade ends with exit 4" \
    's/  if \[ "\$BROKEN" = 1 \]; then/  if false; then/'
brk "marking BROKEN failed is reported as success" "exit 4 AND marking BROKEN fails" \
    's/    if \[ "\$brc" = 0 \]; then$/    if true; then/'
# ---- step agents (read-only agent checks)
brk "step 'agents' not run" "[agents]" 's/agents) run "\$AGENTS" before; src=\$? ;;/agents) src=0 ;;/'
brk "step 'agents' runs without phase 'before'" "[agents]" 's/agents) run "\$AGENTS" before;/agents) run "\$AGENTS";/'
brk "step 'agents' treated as changing the cluster (abort -> BROKEN)" "[agents]" 's/READ_ONLY_STEPS-" check agents "/READ_ONLY_STEPS-" check "/'
brk "'agents' together with 'upgrade' accepted" "[usage]" 's/^  echo "ERROR: steps .agents. and .upgrade. together.*exit 2$/  true/'

echo
echo "Cluster-run breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
