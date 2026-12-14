#!/usr/bin/env bash
# =============================================================================
# cluster-lock.sh – E1: only ONE test run at a time on the shared QA cluster.
#
# Why: the cluster tests upgrade the releases that already run there (fixed, cluster-wide names – a second copy is
# impossible) and roll them back afterwards. Two runs at once would test each other's charts and roll back to the
# wrong revision. The lock is a Kubernetes Lease (coordination.k8s.io/v1), the object Kubernetes itself uses for this.
#
# Usage (inside the CI tool image, KUBECONFIG set):
#   cluster-lock.sh acquire          wait until the lock is ours (max LOCK_WAIT_SECONDS); takes over a STALE lock
#   cluster-lock.sh renew            once: "still alive" (updates renewTime)
#   cluster-lock.sh heartbeat        renew every LOCK_RENEW_SECONDS until stopped (run it in the background)
#   cluster-lock.sh release          free the lock – only if it is ours; a BROKEN lock is left in place on purpose
#   cluster-lock.sh broken <reason>  mark OUR lock BROKEN (cluster left in a bad state): never expires, every new run
#                                    stops at once and shows the reason until a human checks the cluster and clears it
#   cluster-lock.sh status           show the lock
#   cluster-lock.sh clear            (human, after checking the cluster) free a BROKEN lock; a lock held by a run is
#                                    refused unless LOCK_FORCE=1
#
# Environment:
#   LOCK_HOLDER          who we are – unique per run, e.g. "jenkins:helm-pr-checks#123" (needed by all but status/clear)
#   LOCK_INFO            shown to waiting runs, e.g. the Jenkins build URL                 (optional)
#   LOCK_NAMESPACE       helm-automation              LOCK_NAME            helm-automation-lock
#   LOCK_LEASE_SECONDS   300  a lock not renewed for this long is STALE (its run died)
#   LOCK_RENEW_SECONDS   60   heartbeat interval        LOCK_WAIT_SECONDS 1800   LOCK_POLL_SECONDS 15
#   LOCK_LOST_FILE       heartbeat writes this file when the lock is lost (the run's results are then not trustworthy)
#   KUBECTL              kubectl (tests use a fake)
#
# How it stays correct (each point checked by ci/scripts/tests/cluster-lock_test.sh):
#   - Every change is ONE atomic API call: "create" (fails with AlreadyExists if the lock exists) or "replace" with the
#     resourceVersion we read (fails with Conflict if anyone changed it in between). Two runs can never both win.
#   - The Lease object is never deleted; free = no holder. (Delete has no "only if unchanged" option in kubectl, so a
#     delete could remove a lock another run had just taken.)
#   - STALE is measured with the WAITING run's own clock: the lock's resourceVersion did not change for
#     leaseDurationSeconds (like Kubernetes leader election). Clocks of different machines are never compared.
#   - A live run renews every 60 s, so a slow run never loses its lock; a dead run frees it after 5 min.
#
# Exit codes: 0 ok · 1 cluster busy (waited LOCK_WAIT_SECONDS) · 2 usage · 3 cannot talk to the cluster API ·
#             4 lock is BROKEN (a human must check the cluster) · 5 the lock is not ours (lost / held by someone else)
# =============================================================================
set -uo pipefail

KUBECTL=${KUBECTL:-kubectl}
NS=${LOCK_NAMESPACE:-helm-automation}
NAME=${LOCK_NAME:-helm-automation-lock}
LEASE=${LOCK_LEASE_SECONDS:-300}
RENEW=${LOCK_RENEW_SECONDS:-60}
WAIT=${LOCK_WAIT_SECONDS:-1800}
POLL=${LOCK_POLL_SECONDS:-15}
HOLDER=${LOCK_HOLDER:-}
INFO=${LOCK_INFO:-}
A=helm-automation   # annotation prefix
# kubectl keeps its API discovery cache in ~/.kube/cache. In the CI container HOME is "/" (not writable), so every call
# re-did discovery: 3 requests instead of 1, ~1.5 s instead of ~0.9 s per call (measured laptop -> QA cluster 2026-12-11).
if [ -z "${KUBECACHEDIR:-}" ] && ! mkdir -p "${HOME:-/}/.kube/cache" 2>/dev/null; then
  export KUBECACHEDIR="${TMPDIR:-/tmp}/kube-cache-$(id -u)"
fi

usage() { sed -n '/^# Usage/,/^# Environment/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
log()   { echo "LOCK: $*"; }
now()   { date -u +%s; }
stamp() { date -u +%Y-%m-%dT%H:%M:%S.000000Z; }   # Kubernetes MicroTime
is_int() { [[ "$1" =~ ^[0-9]+$ ]]; }
for v in LEASE RENEW WAIT POLL; do is_int "${!v}" || { echo "ERROR: LOCK_${v}_SECONDS must be a whole number" >&2; exit 2; }; done
[ "$LEASE" -gt 0 ] || { echo "ERROR: LOCK_LEASE_SECONDS must be > 0" >&2; exit 2; }
[ "$RENEW" -lt "$LEASE" ] || { echo "ERROR: LOCK_RENEW_SECONDS ($RENEW) must be smaller than LOCK_LEASE_SECONDS ($LEASE)" >&2; exit 2; }

# kc <args...>: run kubectl in the lock namespace; OUT = output, RC = exit code, KIND = ok|exists|notfound|conflict|api
kc() {
  OUT=$("$KUBECTL" -n "$NS" "$@" 2>&1); RC=$?
  if   [ "$RC" = 0 ];                         then KIND=ok
  elif grep -q '(AlreadyExists)' <<<"$OUT";   then KIND=exists
  elif grep -q '(NotFound)' <<<"$OUT";        then KIND=notfound
  elif grep -q '(Conflict)' <<<"$OUT";        then KIND=conflict
  else KIND=api; fi
}
api_error() { echo "ERROR: cannot talk to the cluster API ($1) – nothing was changed by this step:" >&2; echo "$OUT" | sed 's/^/  /' >&2; exit 3; }

# read_lock: LEASE_JSON + fields of the current lock; returns 1 if there is none
read_lock() {
  kc get lease "$NAME" -o json
  case $KIND in ok) ;; notfound) return 1 ;; *) api_error "get lease $NS/$NAME" ;; esac
  LEASE_JSON=$OUT
  L_RV=$(jq -r '.metadata.resourceVersion' <<<"$LEASE_JSON")
  L_HOLDER=$(jq -r '.spec.holderIdentity // ""' <<<"$LEASE_JSON")
  L_STATE=$(jq -r --arg a "$A/state" '.metadata.annotations[$a] // ""' <<<"$LEASE_JSON")
  L_INFO=$(jq -r --arg a "$A/info" '.metadata.annotations[$a] // ""' <<<"$LEASE_JSON")
  L_REASON=$(jq -r --arg a "$A/reason" '.metadata.annotations[$a] // ""' <<<"$LEASE_JSON")
  L_SINCE=$(jq -r '.spec.acquireTime // ""' <<<"$LEASE_JSON")
  L_RENEWED=$(jq -r '.spec.renewTime // ""' <<<"$LEASE_JSON")
  L_DUR=$(jq -r '.spec.leaseDurationSeconds // empty' <<<"$LEASE_JSON")
  is_int "${L_DUR:-}" && [ "$L_DUR" -gt 0 ] || L_DUR=$LEASE
  [ -n "$L_HOLDER" ] || L_STATE=free
  [ -n "$L_STATE" ] || L_STATE=held
  return 0
}
# replace_lock <jq filter> [jq args...]: change the lock we read, ONLY if nobody changed it since (resourceVersion)
replace_lock() {
  local filter=$1; shift
  local obj; obj=$(jq "$@" 'del(.metadata.managedFields) | '"$filter" <<<"$LEASE_JSON") || { echo "ERROR: jq failed" >&2; exit 3; }
  kc replace -f - <<<"$obj"
}
# the object a new holder writes (create or take over)
take_filter='.spec.holderIdentity = $h | .spec.leaseDurationSeconds = ($d|tonumber) | .spec.acquireTime = $t | .spec.renewTime = $t
  | .metadata.annotations = ((.metadata.annotations // {}) | del(.[$a+"/reason"]) | .[$a+"/state"] = "held" | .[$a+"/info"] = $i)'
take_lock() { replace_lock "$take_filter" --arg h "$HOLDER" --arg d "$LEASE" --arg t "$(stamp)" --arg a "$A" --arg i "$INFO"; }
free_filter='del(.spec.holderIdentity, .spec.acquireTime, .spec.renewTime)
  | .metadata.annotations = ((.metadata.annotations // {}) | del(.[$a+"/reason"], .[$a+"/info"]) | .[$a+"/state"] = "free")'

show_broken() {
  echo "ERROR: the QA cluster is marked BROKEN by $L_HOLDER${L_INFO:+ ($L_INFO)} since $L_RENEWED:" >&2
  echo "  $L_REASON" >&2
  echo "  An earlier run could not put the cluster back (e.g. rollback failed). No test runs until a human has" >&2
  echo "  checked it:  helm4 history k8sosquery -n default; helm4 history kubequery -n default; kubectl get pods -A" >&2
  echo "  Then clear the lock:  ci/scripts/cluster-lock.sh clear" >&2
}
need_holder() {
  [ -n "$HOLDER" ] || { echo "ERROR: LOCK_HOLDER is not set (who is taking the lock, e.g. jenkins:<job>#<build>)" >&2; exit 2; }
  [[ "$HOLDER" != *$'\n'* ]] || { echo "ERROR: LOCK_HOLDER must be one line" >&2; exit 2; }
}

# busy_exit: gave up waiting – name the holder we saw last (L_* from the last read_lock), if any
busy_exit() {
  if [ -n "${L_HOLDER:-}" ]; then
    echo "ERROR: cluster busy – the QA cluster lock is held by $L_HOLDER${L_INFO:+ ($L_INFO)} since $L_SINCE (last renewed $L_RENEWED)." >&2
  else
    echo "ERROR: cluster busy – could not get the QA cluster lock (another run kept taking it)." >&2
  fi
  echo "  Waited $WAIT s. Run again when that run has finished. Lock state: ci/scripts/cluster-lock.sh status" >&2
  exit 1
}

cmd_acquire() {
  need_holder
  local start deadline last_rv="" seen_at=0 waiting_for="" t obj
  start=$(now); deadline=$((start + WAIT))
  while :; do
    t=$(now)
    # every round, also after a "continue": the timeout must hold whatever happens (never an endless loop)
    [ "$t" -le "$deadline" ] || busy_exit
    if ! read_lock; then
      # no lock object yet: create it, already ours. AlreadyExists = another run was faster -> look again.
      obj=$(jq -n --arg h "$HOLDER" --arg d "$LEASE" --arg t "$(stamp)" --arg a "$A" --arg i "$INFO" --arg n "$NAME" --arg ns "$NS" \
        '{apiVersion:"coordination.k8s.io/v1",kind:"Lease",metadata:{name:$n,namespace:$ns}} | '"$take_filter") || exit 3
      kc create -f - <<<"$obj"
      case $KIND in
        ok) log "acquired $NS/$NAME by $HOLDER (new lock)"; return 0 ;;
        exists) continue ;;
        *) api_error "create lease $NS/$NAME" ;;
      esac
    fi
    case $L_STATE in
      broken) show_broken; exit 4 ;;
      free)
        take_lock
        case $KIND in ok) log "acquired $NS/$NAME by $HOLDER (was free)"; return 0 ;; conflict) continue ;; *) api_error "take free lease" ;; esac ;;
    esac
    if [ "$L_HOLDER" = "$HOLDER" ]; then
      # the same run asks again (e.g. a retried step): it is ours – renew it so nobody thinks it is stale
      cmd_renew >/dev/null && { log "acquired $NS/$NAME by $HOLDER (already ours)"; return 0; }
      continue
    fi
    # held by another run: stale only if its resourceVersion did not change for its lease duration – OUR clock
    if [ "$L_RV" != "$last_rv" ]; then last_rv=$L_RV; seen_at=$t
    elif [ $((t - seen_at)) -ge "$L_DUR" ]; then
      take_lock
      case $KIND in
        ok) log "acquired $NS/$NAME by $HOLDER – took over a STALE lock of $L_HOLDER${L_INFO:+ ($L_INFO)}: not renewed for $((t - seen_at)) s (limit $L_DUR s), that run is gone"; return 0 ;;
        conflict) continue ;;   # another waiter was faster, or the holder renewed after all
        *) api_error "take over stale lease" ;;
      esac
    fi
    [ "$t" -lt "$deadline" ] || busy_exit
    if [ "$waiting_for" != "$L_HOLDER" ]; then
      waiting_for=$L_HOLDER
      log "cluster busy – held by $L_HOLDER${L_INFO:+ ($L_INFO)} since $L_SINCE; waiting (max $WAIT s, checking every $POLL s)"
    fi
    sleep "$POLL"
  done
}

# renew: 0 renewed (or BROKEN and ours: nothing to renew) · 5 not ours · 3 API problem
cmd_renew() {
  need_holder
  local try
  for try in 1 2 3 4 5; do
    read_lock || { echo "ERROR: lock LOST – $NS/$NAME no longer exists" >&2; return 5; }
    [ "$L_HOLDER" = "$HOLDER" ] || { echo "ERROR: lock LOST – now held by ${L_HOLDER:-nobody} (state $L_STATE), not $HOLDER" >&2; return 5; }
    [ "$L_STATE" != broken ] || return 0
    replace_lock '.spec.renewTime = $t | .spec.leaseDurationSeconds = ($d|tonumber)' --arg t "$(stamp)" --arg d "$LEASE"
    case $KIND in ok) return 0 ;; conflict) continue ;; *) echo "WARNING: renew failed (API):" >&2; echo "$OUT" | sed 's/^/  /' >&2; return 3 ;; esac
  done
  echo "WARNING: renew kept conflicting 5 times" >&2; return 3
}

cmd_heartbeat() {
  need_holder
  local last_ok rc
  last_ok=$(now)
  local child=""
  # stop at once, also in the middle of a renew (a kubectl call can take seconds): kill the running child, exit 0
  trap '[ -z "$child" ] || kill "$child" 2>/dev/null; exit 0' TERM INT
  while :; do
    sleep "$RENEW" & child=$!; wait "$child"
    # in the background + wait: a TERM interrupts "wait" at once (bash delays traps while a foreground child runs).
    # Subshell: an API error inside read_lock exits only the subshell.
    ( cmd_renew ) & child=$!; wait "$child"; rc=$?; child=""
    case $rc in
      0) last_ok=$(now) ;;
      5) [ -z "${LOCK_LOST_FILE:-}" ] || echo "lock lost at $(stamp): not held by $HOLDER any more" > "$LOCK_LOST_FILE"
         echo "ERROR: heartbeat stopped – the lock was lost; this run's cluster results are NOT trustworthy" >&2; exit 5 ;;
      *) if [ $(($(now) - last_ok)) -ge "$LEASE" ]; then
           [ -z "${LOCK_LOST_FILE:-}" ] || echo "lock lost at $(stamp): could not renew for $LEASE s (API unreachable)" > "$LOCK_LOST_FILE"
           echo "ERROR: heartbeat could not renew for $LEASE s – another run may take the lock; results NOT trustworthy" >&2; exit 5
         fi ;;
    esac
  done
}

cmd_release() {
  need_holder
  local try
  for try in 1 2 3 4 5; do
    read_lock || { log "no lock $NS/$NAME – nothing to release"; return 0; }
    if [ "$L_HOLDER" != "$HOLDER" ]; then
      log "WARNING: not releasing – the lock is held by ${L_HOLDER:-nobody} (state $L_STATE), not by $HOLDER"; return 0
    fi
    if [ "$L_STATE" = broken ]; then log "lock stays BROKEN on purpose (a human must check the cluster and clear it)"; return 0; fi
    replace_lock "$free_filter" --arg a "$A"
    case $KIND in ok) log "released $NS/$NAME by $HOLDER"; return 0 ;; conflict) continue ;; *) api_error "release lease" ;; esac
  done
  echo "ERROR: release kept conflicting 5 times" >&2; exit 3
}

cmd_broken() {
  need_holder
  local reason=${1:-}
  [ -n "$reason" ] || { echo "ERROR: give the reason, e.g. cluster-lock.sh broken \"rollback of kubequery failed\"" >&2; exit 2; }
  local try
  for try in 1 2 3 4 5; do
    read_lock || { echo "ERROR: cannot mark BROKEN – no lock $NS/$NAME (we do not hold it)" >&2; exit 5; }
    [ "$L_HOLDER" = "$HOLDER" ] || { echo "ERROR: cannot mark BROKEN – held by ${L_HOLDER:-nobody}, not $HOLDER" >&2; exit 5; }
    replace_lock '.spec.renewTime = $t | .metadata.annotations = ((.metadata.annotations // {}) | .[$a+"/state"] = "broken" | .[$a+"/reason"] = $r)' \
      --arg t "$(stamp)" --arg a "$A" --arg r "$reason"
    case $KIND in ok) log "marked BROKEN: $reason"; return 0 ;; conflict) continue ;; *) api_error "mark lease broken" ;; esac
  done
  echo "ERROR: marking BROKEN kept conflicting 5 times" >&2; exit 3
}

cmd_status() {
  read_lock || { echo "lock $NS/$NAME: none yet (free)"; return 0; }
  echo "lock $NS/$NAME: $L_STATE"
  [ "$L_STATE" = free ] && return 0
  echo "  holder:   $L_HOLDER${L_INFO:+ ($L_INFO)}"
  echo "  since:    $L_SINCE"
  echo "  renewed:  $L_RENEWED (stale after $L_DUR s without renewal)"
  [ "$L_STATE" != broken ] || echo "  reason:   $L_REASON"
}

cmd_clear() {
  local try was
  for try in 1 2 3 4 5; do   # a live heartbeat may renew between our read and write (Conflict): read and decide again
    read_lock || { log "no lock $NS/$NAME – nothing to clear"; return 0; }
    case $L_STATE in
      free) log "lock is already free"; return 0 ;;
      held) if [ "${LOCK_FORCE:-0}" != 1 ]; then
              echo "ERROR: the lock is held by a run: $L_HOLDER${L_INFO:+ ($L_INFO)}, renewed $L_RENEWED. Not clearing." >&2
              echo "  A dead run's lock frees itself after $L_DUR s. Only if you are sure: LOCK_FORCE=1 ci/scripts/cluster-lock.sh clear" >&2
              exit 5
            fi ;;
    esac
    was="$L_STATE by $L_HOLDER${L_REASON:+ – $L_REASON}"
    replace_lock "$free_filter" --arg a "$A"
    case $KIND in ok) log "cleared (was: $was)"; return 0 ;; conflict) continue ;; *) api_error "clear lease" ;; esac
  done
  echo "ERROR: the lock kept changing while clearing (5 tries) – look again: cluster-lock.sh status" >&2; exit 5
}

case "${1:-}" in
  acquire)   [ $# -eq 1 ] || usage; cmd_acquire ;;
  renew)     [ $# -eq 1 ] || usage; cmd_renew ;;
  heartbeat) [ $# -eq 1 ] || usage; cmd_heartbeat ;;
  release)   [ $# -eq 1 ] || usage; cmd_release ;;
  broken)    [ $# -eq 2 ] || usage; cmd_broken "$2" ;;
  status)    [ $# -eq 1 ] || usage; cmd_status ;;
  clear)     [ $# -eq 1 ] || usage; cmd_clear ;;
  *) usage ;;
esac
