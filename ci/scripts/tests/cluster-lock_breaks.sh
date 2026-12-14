#!/usr/bin/env bash
# =============================================================================
# Proves the cluster-lock tests can FAIL: breaks ci/scripts/cluster-lock.sh on purpose, one break at a time (in a
# copy – the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT
# (at least one test fails). A break that is NOT caught means a test is missing or too weak.
#
# Run (from the repo root, ~3 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/cluster-lock_breaks.sh
# =============================================================================
set -uo pipefail
[ -f ci/scripts/cluster-lock.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <sed expression on the script>
brk() {
  local what=$1 filter=$2 expr=$3 copy="$TMP/cluster-lock.sh"
  cp ci/scripts/cluster-lock.sh "$copy"; chmod +x "$copy"
  sed -i "$expr" "$copy"
  if cmp -s ci/scripts/cluster-lock.sh "$copy"; then
    echo "ERROR   break did not change the script (pattern not found): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (pattern not found)"); return
  fi
  # hard limit: a break that makes the script hang must not hang this check (timeout = caught: the tests did not pass)
  LOCK_SCRIPT="$copy" timeout 180 ci/scripts/tests/cluster-lock_test.sh "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 180 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then
    echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else
    echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | paste -sd '|' -)"
    CAUGHT=$((CAUGHT + 1))
  fi
}

brk "second create of an existing lock treated as success (two holders)" "[race]" \
    's/        exists) continue ;;/        exists) return 0 ;;/'
brk "Conflict on a stale takeover treated as success (two winners)" "[race]" \
    's/        conflict) continue ;;   # another waiter/        conflict) return 0 ;;   # another waiter/'
brk "stale = immediately (live, slow run loses its lock)" "[stale]" \
    's/elif \[ \$((t - seen_at)) -ge "\$L_DUR" \]/elif [ $((t - seen_at)) -ge 0 ]/'
brk "staleness not reset when the holder renews (measured from first sight)" "slow but alive" \
    's/if \[ "\$L_RV" != "\$last_rv" \]; then last_rv=\$L_RV; seen_at=\$t/if [ -z "$last_rv" ]; then last_rv=$L_RV; seen_at=$t/'
brk "BROKEN lock not recognised (treated like a held lock)" "[broken]" \
    's/      broken) show_broken; exit 4 ;;/      broken) : ;;/'
brk "release frees a lock that is not ours" "[release]" \
    's/    if \[ "\$L_HOLDER" != "\$HOLDER" \]; then/    if false; then/'
brk "release also frees a BROKEN lock" "[broken]" \
    's/    if \[ "\$L_STATE" = broken \]; then log/    if false; then log/'
brk "anyone may mark another run's lock BROKEN" "[broken]" \
    's/\[ "\$L_HOLDER" = "\$HOLDER" \] || { echo "ERROR: cannot mark BROKEN/true || { echo "ERROR: cannot mark BROKEN/'
brk "heartbeat ignores a lost lock" "[heartbeat]" \
    's/      5) \[ -z "\${LOCK_LOST_FILE:-}" \]/      5) last_ok=$(now); continue; [ -z "${LOCK_LOST_FILE:-}" ]/'
brk "API errors reported as a normal failure (exit 1 = looks like 'busy')" "[api]" \
    's/>&2; exit 3; }$/>\&2; exit 1; }/'
brk "renewTime without microseconds (real API rejects it)" "[format]" \
    's/%H:%M:%S.000000Z/%H:%M:%SZ/'
brk "release deletes the Lease instead of freeing it" "[release]" \
    's/    replace_lock "\$free_filter" --arg a "\$A"\n    case \$KIND in ok) log "released/X/; /^cmd_release/,/^}/ s/    replace_lock "\$free_filter" --arg a "\$A"/    kc delete lease "$NAME"/'
brk "re-acquire by the same run waits for itself (deadlock)" "lock it already holds" \
    's/    if \[ "\$L_HOLDER" = "\$HOLDER" \]; then/    if false; then/'
brk "holder compared by prefix only (another run's lock counted as ours)" "holder name with spaces" \
    's/    if \[ "\$L_HOLDER" = "\$HOLDER" \]; then/    if [[ "$HOLDER" == "$L_HOLDER"* || "$L_HOLDER" == "$HOLDER"* ]]; then/'

brk "clear gives up on the first Conflict (live heartbeat renews in between)" "[conflict]" \
    's/    case \$KIND in ok) log "cleared (was: \$was)"; return 0 ;; conflict) continue ;;/    case $KIND in ok) log "cleared (was: $was)"; return 0 ;; conflict) exit 5 ;;/'
brk "release gives up on the first Conflict" "[conflict]" \
    's/    case \$KIND in ok) log "released \$NS\/\$NAME by \$HOLDER"; return 0 ;; conflict) continue ;;/    case $KIND in ok) log "released $NS\/$NAME by $HOLDER"; return 0 ;; conflict) exit 3 ;;/'
brk "heartbeat cannot be stopped during a renew (TERM waits for kubectl)" "run stops the heartbeat" \
    's/    ( cmd_renew ) \& child=\$!; wait "\$child"; rc=\$?; child=""/    child=""; ( sleep 3; cmd_renew ); rc=$?/'

echo
echo "Lock script breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
