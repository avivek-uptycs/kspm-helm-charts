#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/cluster-lock.sh (E1 – only one test run at a time on the shared QA cluster)
#
# Every situation the lock can meet, and what it must do. By default the tests need NO cluster: they use
# ci/scripts/tests/fake-kubectl.sh, which behaves like the real API in exactly what the lock relies on
# (AlreadyExists / NotFound / Conflict, new resourceVersion on every change – checked on the QA cluster 2026-12-11).
# Times are shrunk (fake API: stale after 3 s instead of 300 s, heartbeat 1 s instead of 60 s); against the REAL cluster every
# limit is scaled to the measured time of one kubectl call (see "Time units" below).
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/cluster-lock_test.sh
# Run one test:  add a part of its name, e.g.  ... cluster-lock_test.sh "stale"
# Against the REAL cluster (same tests; uses its own lease helm-automation-locktest-<random>, deleted afterwards;
# fault-injection tests are skipped):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace -v <kubeconfig>:/kube/config:ro \
#     -e KUBECONFIG=/kube/config -e LOCK_TEST_REAL=1 <tool image 1.1> ci/scripts/tests/cluster-lock_test.sh
#
# Each test: Situation = what happens on the cluster, Expect = what the lock must do + why, Repro = how to see it by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/cluster-lock.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; SKIPN=0; FAILED=()
LOCK=${LOCK_SCRIPT:-"$REPO/ci/scripts/cluster-lock.sh"}   # LOCK_SCRIPT: a deliberately broken copy (cluster-lock_breaks.sh)
FAKE="$REPO/ci/scripts/tests/fake-kubectl.sh"
REAL=${LOCK_TEST_REAL:-0}
TMPROOT=$(mktemp -d)
BGPIDS=()
cleanup() { local p; for p in "$TMPROOT"/*/*.pid "${BGPIDS[@]}"; do [ -f "$p" ] && p=$(cat "$p"); kill "$p" 2>/dev/null; done; rm -rf "$TMPROOT"; }
trap cleanup EXIT

export LOCK_NAMESPACE=${LOCK_NAMESPACE:-helm-automation}
# Time units. Fake API: calls are instant -> lease 3 s, heartbeat 1 s. REAL cluster: one kubectl call takes C seconds
# (measured below; ~1 s laptop -> QA cluster), so every limit grows with it – same checks, honest limits:
#   S  "at once" = 1 + 3 calls          L  lease (stale after)  = 3*S      R  heartbeat interval = S
#   W  default wait = 2*S               BIG  wait long enough for any takeover = 6*L+2
C=0
if [ "$REAL" = 1 ]; then
  export KUBECACHEDIR=${KUBECACHEDIR:-/tmp/kube-cache-$(id -u)}
  kubectl -n "$LOCK_NAMESPACE" get lease -o name >/dev/null 2>&1   # warm the discovery cache
  _s=$EPOCHREALTIME; kubectl -n "$LOCK_NAMESPACE" get lease -o name >/dev/null 2>&1 \
    || { echo "ERROR: cannot reach the cluster with KUBECONFIG=${KUBECONFIG:-}" >&2; exit 2; }
  _ms=$(( (${EPOCHREALTIME/./} - ${_s/./}) / 1000 )); C=$(( (_ms + 999) / 1000 ))
  echo "REAL cluster: one kubectl call = ${_ms} ms -> time unit C = ${C} s"
fi
S=$((1 + 3 * C)); L=$((3 * S)); R=$S; W=$((2 * S)); BIG=$((6 * L + 2))
[ "$REAL" = 1 ] || { L=3; R=1; W=2; BIG=20; }
export LOCK_LEASE_SECONDS=$L LOCK_RENEW_SECONDS=$R LOCK_POLL_SECONDS=1 LOCK_WAIT_SECONDS=$W
[ "$REAL" = 1 ] && echo "limits: at once <= ${S} s, lease ${L} s, heartbeat ${R} s, wait ${W} s"

# ---------------------------------------------------------------- helpers ---
new_world() {
  W="$TMPROOT/w-$RANDOM$RANDOM"; mkdir -p "$W"
  if [ "$REAL" = 1 ]; then
    export KUBECTL=kubectl LOCK_NAME="helm-automation-locktest-$RANDOM$RANDOM"
  else
    export KUBECTL="$FAKE" FAKE_KUBE_DIR="$W/api" LOCK_NAME=helm-automation-lock
  fi
}
end_world() {
  local p; for p in "$W"/*.pid; do [ -f "$p" ] && kill "$(cat "$p")" 2>/dev/null; done
  for p in "${BGPIDS[@]}"; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done; BGPIDS=()
  [ "$REAL" = 1 ] && kubectl -n "$LOCK_NAMESPACE" delete lease "$LOCK_NAME" --ignore-not-found >/dev/null 2>&1
  rm -rf "$W"
}
# lock <holder> <command...>: run the lock script as that run; OUT = output, RC = exit code
lock()    { local h=$1; shift; OUT=$(LOCK_HOLDER="$h" LOCK_INFO="build-of-$h" "$LOCK" "$@" 2>&1); RC=$?; }
# bg <file> <holder> <command...>: same, in the background; exit code goes to <file>.rc, output to <file>
bg()      {   # the lock script's own pid is tracked too: killing only the wrapper would leave e.g. a heartbeat running
  local f=$1 h=$2; shift 2
  ( LOCK_HOLDER="$h" LOCK_INFO="build-of-$h" "$LOCK" "$@" > "$W/$f" 2>&1 & echo $! > "$W/$f.pid"; wait $!; echo $? > "$W/$f.rc" ) &
  BGPIDS+=($!)
}
bg_wait() { local i n=$(( (4 * L) * 10 )); for i in $(seq 1 "$n"); do [ -f "$W/$1.rc" ] && return 0; sleep 0.1; done; fail_if "background '$1' did not finish within $((4 * L)) s"; }
bg_rc()   { cat "$W/$1.rc" 2>/dev/null; }
field()   { "$KUBECTL" -n "$LOCK_NAMESPACE" get lease "$LOCK_NAME" -o json 2>/dev/null | jq -r "$1"; }
holder()  { field '.spec.holderIdentity // ""'; }
state()   { field '.metadata.annotations["helm-automation/state"] // ""'; }
fake_only() { [ "$REAL" = 1 ] && { SKIP_REASON="fake API only (fault injection / call log)"; return 0; }; return 1; }

want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_holder()  { local h; h=$(holder); [ "$h" = "$1" ] || ERR+="  - lock holder: expected '${1}', got '$h'"$'\n'; }
want_state()   { local s; s=$(state); [ "$s" = "$1" ] || ERR+="  - lock state: expected '$1', got '$s'"$'\n'; }
want_no_delete() { [ "$REAL" = 1 ] || ! grep -q '^delete' "$FAKE_KUBE_DIR/calls.log" 2>/dev/null || ERR+="  - the lock script DELETED the Lease (must never happen)"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; SKIP_REASON=""
  new_world; "$fn"; want_no_delete
  if [ -n "$SKIP_REASON" ]; then
    SKIPN=$((SKIPN + 1)); echo "SKIP  $name ($SKIP_REASON)"
  elif [ -z "$ERR" ]; then
    PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Last output of the lock script:"; tail -15 <<<"$OUT" | sed 's/^/    | /'
    echo "  Lock now: holder='$(holder)' state='$(state)'"
  fi
  end_world
}

# ================================================================== ACQUIRE ===

# Situation: first run ever – no lock object on the cluster. Expect: the run gets the lock at once (it creates it).
test_acquire_new() {
  lock run-A acquire; want_rc 0; want_text "acquired"; want_holder run-A; want_state held
  [ "$(field .spec.leaseDurationSeconds)" = "$L" ] || fail_if "leaseDurationSeconds should be LOCK_LEASE_SECONDS ($L)"
  [ -n "$(field '.spec.renewTime // ""')" ] || fail_if "renewTime must be set (waiting runs and humans see when it was last alive)"
  [ "$(field '.metadata.annotations["helm-automation/info"]')" = build-of-run-A ] || fail_if "LOCK_INFO (build URL) must be stored for waiting runs"
}
t "[acquire] first run on a cluster without a lock -> lock created and held by that run (with lease time, renew time, build info)" \
  "LOCK_HOLDER=A ci/scripts/cluster-lock.sh acquire; kubectl -n helm-automation get lease helm-automation-lock -o yaml" test_acquire_new

# Situation: an earlier run finished and released. Expect: the next run takes the free lock at once, no waiting.
test_acquire_free() {
  lock run-A acquire; lock run-A release; want_state free
  local t0=$SECONDS; lock run-B acquire; want_rc 0; want_holder run-B; want_state held
  [ $((SECONDS - t0)) -le "$S" ] || fail_if "took $((SECONDS - t0)) s – a free lock must be taken without waiting (limit $S s)"
}
t "[acquire] lock released by the previous run -> next run takes it immediately" \
  "A: acquire + release; B: acquire -> holder B" test_acquire_free

# Situation: the same build asks again (Jenkins retries the step). Expect: it is ours – success, no self-deadlock.
test_acquire_same() {
  lock run-A acquire; local rv; rv=$(field .metadata.resourceVersion)
  lock run-A acquire; want_rc 0; want_text "already ours"; want_holder run-A
  [ "$(field .metadata.resourceVersion)" != "$rv" ] || fail_if "re-acquire must renew the lock (else it could look stale)"
}
t "[acquire] the same run asks for the lock it already holds (retried step) -> success, lock renewed, no deadlock" \
  "LOCK_HOLDER=A cluster-lock.sh acquire twice" test_acquire_same

# ===================================================================== BUSY ===

# Situation: run A holds the lock and is alive (heartbeat). Run B starts. Expect: B waits, then gives up with
# "cluster busy" + who holds it (exit 1). B must NOT take a live lock, A keeps it.
test_busy_timeout() {
  lock run-A acquire; bg hbA run-A heartbeat
  local bw=$((2 * L - 1)) t0=$SECONDS; LOCK_WAIT_SECONDS=$bw lock run-B acquire
  want_rc 1; want_text "cluster busy"; want_text "run-A"; want_text "build-of-run-A"; want_holder run-A
  [ $((SECONDS - t0)) -ge "$bw" ] || fail_if "gave up after $((SECONDS - t0)) s, must wait LOCK_WAIT_SECONDS ($bw)"
}
t "[busy] lock held by a live run (heartbeat) -> second run waits LOCK_WAIT_SECONDS then fails 'cluster busy, held by run-A (build info)'" \
  "A: acquire + heartbeat; B: LOCK_WAIT_SECONDS=5 acquire -> exit 1" test_busy_timeout

# Situation: B waits while A finishes and releases. Expect: B gets the lock as soon as it is free, before the timeout.
test_busy_then_free() {
  lock run-A acquire
  LOCK_WAIT_SECONDS=$((3 * L + S)) bg acqB run-B acquire
  sleep $((S + 1)); lock run-A release
  bg_wait acqB; [ "$(bg_rc acqB)" = 0 ] || fail_if "B should get the lock after A released (exit $(bg_rc acqB))"
  grep -q "waiting" "$W/acqB" || fail_if "B should say it is waiting for run-A"
  want_holder run-B
}
t "[busy] second run waits, first run releases -> second run gets the lock without timing out" \
  "A: acquire; B: acquire (waits); A: release -> B holds it" test_busy_then_free

# ==================================================================== STALE ===

# Situation: run A crashed (agent died) – its lock is never renewed. Expect: B takes it over after the lease time
# (3 s here, 5 min in Jenkins) and says so; it does not wait the full LOCK_WAIT_SECONDS.
test_stale_takeover() {
  lock run-A acquire
  local t0=$SECONDS; LOCK_WAIT_SECONDS=$BIG lock run-B acquire
  want_rc 0; want_text "STALE"; want_text "run-A"; want_holder run-B
  local took=$((SECONDS - t0))
  [ "$took" -ge "$L" ] || fail_if "took over after $took s – must wait at least the lease time ($L s)"
  [ "$took" -le $((L + 2 * S)) ] || fail_if "took over after $took s – should be shortly after the lease time ($L s, limit $((L + 2 * S)) s)"
}
t "[stale] holder crashed (never renews) -> next run takes over after the lease time and names the dead run" \
  "A: acquire (no heartbeat); B: acquire -> after ~3 s 'took over a STALE lock of run-A'" test_stale_takeover

# Situation: run A is SLOW but alive (heartbeat), much longer than the lease time. Expect: never taken over.
test_slow_alive() {
  lock run-A acquire; bg hbA run-A heartbeat
  LOCK_WAIT_SECONDS=$((2 * L + 2)) lock run-B acquire
  want_rc 1; want_holder run-A; want_no_text "STALE"
}
t "[stale] holder is slow but alive (heartbeat) for 8 s > lease 3 s -> lock is NOT taken over" \
  "A: acquire + heartbeat; B: LOCK_WAIT_SECONDS=8 acquire -> busy, A still holds it" test_slow_alive

# Situation: B starts long after A crashed (lock is old). Expect: B still waits one full lease time on ITS OWN clock
# before taking over – it never compares timestamps written by another machine (clock skew cannot fool it).
test_stale_own_clock() {
  lock run-A acquire; sleep $((L + 1))
  local t0=$SECONDS; LOCK_WAIT_SECONDS=$BIG lock run-B acquire
  want_rc 0; want_holder run-B
  [ $((SECONDS - t0)) -ge "$L" ] || fail_if "took over after $((SECONDS - t0)) s – must observe the lock unchanged for a full lease ($L s) itself"
}
t "[stale] lock already old when the next run starts -> it still observes 3 s itself before takeover (no clock comparison)" \
  "A: acquire; wait 4 s; B: acquire -> takes over only after observing 3 s" test_stale_own_clock

# Situation: run A's renewTime is far in the FUTURE (its machine's clock is wrong) and A crashed. Expect: takeover
# still happens after the lease time – timestamps are not trusted.
test_stale_future_clock() {
  lock run-A acquire
  local obj; obj=$("$KUBECTL" -n "$LOCK_NAMESPACE" get lease "$LOCK_NAME" -o json | jq '.spec.renewTime = "2099-01-01T00:00:00.000000Z"')
  "$KUBECTL" -n "$LOCK_NAMESPACE" replace -f - <<<"$obj" >/dev/null || fail_if "test setup: could not set a future renewTime"
  LOCK_WAIT_SECONDS=$BIG lock run-B acquire; want_rc 0; want_holder run-B
}
t "[stale] crashed holder wrote renewTime in 2099 (wrong clock) -> still taken over after the lease time" \
  "set .spec.renewTime=2099-...; B: acquire -> holder B" test_stale_future_clock

# ===================================================================== RACE ===

# Situation: two runs start at the same moment on a free cluster (no lock object). Expect: exactly ONE gets it, the
# other waits and times out "busy". Repeated 5 times to give the race a chance.
test_race_create() {
  local i
  for i in 1 2 3 4 5; do
    [ "$REAL" = 1 ] && kubectl -n "$LOCK_NAMESPACE" delete lease "$LOCK_NAME" --ignore-not-found >/dev/null 2>&1
    [ "$REAL" = 1 ] || rm -f "$FAKE_KUBE_DIR"/lease_*.json
    rm -f "$W"/r?.rc
    LOCK_WAIT_SECONDS=1 bg r1 run-X acquire; LOCK_WAIT_SECONDS=1 bg r2 run-Y acquire
    bg_wait r1; bg_wait r2
    local ok=0; [ "$(bg_rc r1)" = 0 ] && ok=$((ok + 1)); [ "$(bg_rc r2)" = 0 ] && ok=$((ok + 1))
    [ "$ok" = 1 ] || { fail_if "round $i: $ok runs got the lock (exit codes $(bg_rc r1) / $(bg_rc r2)) – must be exactly 1"; break; }
  done
}
t "[race] two runs start at the same moment on a cluster without a lock -> exactly one gets it (5 rounds)" \
  "start two 'acquire' in parallel -> one exit 0, one exit 1" test_race_create

# Situation: two waiting runs both see the same STALE lock and try to take it over at the same moment.
# Expect: exactly one takes over run-A's lock (replace with resourceVersion -> the other gets Conflict and keeps
# waiting). The winner starts its heartbeat at once (as the real run does), so the loser then times out "busy".
test_race_takeover() {
  lock run-A acquire
  local tw=$((2 * L + 2))
  LOCK_WAIT_SECONDS=$tw bg t1 run-X acquire; LOCK_WAIT_SECONDS=$tw bg t2 run-Y acquire
  local i win=""; for i in $(seq 1 $((tw * 10))); do
    grep -q "STALE lock of run-A" "$W/t1" 2>/dev/null && { win=run-X; break; }
    grep -q "STALE lock of run-A" "$W/t2" 2>/dev/null && { win=run-Y; break; }
    sleep 0.1; done
  [ -n "$win" ] || { fail_if "nobody took over the stale lock within $tw s"; return; }
  bg hbW "$win" heartbeat                       # the winner's run keeps its lock alive
  bg_wait t1; bg_wait t2
  local n; n=$(cat "$W/t1" "$W/t2" | grep -c "STALE lock of run-A")
  [ "$n" = 1 ] || fail_if "$n runs took over run-A's stale lock – must be exactly 1"
  local ok=0; [ "$(bg_rc t1)" = 0 ] && ok=$((ok + 1)); [ "$(bg_rc t2)" = 0 ] && ok=$((ok + 1))
  [ "$ok" = 1 ] || fail_if "$ok runs got the lock (exit codes $(bg_rc t1) / $(bg_rc t2)) – the loser must time out busy while the winner is alive"
  want_holder "$win"
}
t "[race] two waiting runs take over the same stale lock at the same moment -> exactly one wins" \
  "A: acquire (dies); X and Y: acquire in parallel -> one exit 0, one exit 1" test_race_takeover

# Situation: the run that releases and a waiting run act at the same time, 5 rounds. Expect: never two holders, the
# waiting run ends up with the lock every time.
test_race_release() {
  local i
  for i in 1 2 3 4 5; do
    rm -f "$W"/rr.rc
    lock run-A acquire
    LOCK_WAIT_SECONDS=$((L + 2 * S)) bg rr run-B acquire
    sleep 0.$((RANDOM % 9 + 1)); lock run-A release
    bg_wait rr
    [ "$(bg_rc rr)" = 0 ] || { fail_if "round $i: waiting run did not get the released lock (exit $(bg_rc rr))"; break; }
    [ "$(holder)" = run-B ] || { fail_if "round $i: holder '$(holder)', expected run-B"; break; }
    lock run-B release
  done
}
t "[race] release and a waiting run at the same moment (5 rounds) -> waiting run always gets it, never two holders" \
  "A: acquire; B: acquire (waits); A: release -> B holds it" test_race_release

# ================================================================== RELEASE ===

# Situation: the run finished. Expect: lock free (no holder), the Lease object stays (never deleted).
test_release_own() {
  lock run-A acquire; lock run-A release; want_rc 0; want_text "released"; want_state free; want_holder ""
  [ -n "$(field .metadata.name)" ] || fail_if "the Lease object must stay (free = no holder), not be deleted"
}
t "[release] run releases its own lock -> state free, no holder, Lease object kept (never deleted)" \
  "A: acquire + release; kubectl get lease -> state free" test_release_own

# Situation: run A's lock was taken over (A looked dead), then A's cleanup releases. Expect: A must NOT free B's lock.
test_release_not_ours() {
  lock run-A acquire; LOCK_WAIT_SECONDS=$BIG lock run-B acquire   # stale takeover after the lease time
  lock run-A release; want_rc 0; want_text "not releasing"; want_holder run-B; want_state held
}
t "[release] lock now held by another run (ours was taken over) -> left alone with a warning, the other run keeps it" \
  "A: acquire; B: acquire (takes over after 3 s); A: release -> holder still B" test_release_not_ours

# Situation: release on a cluster that never had a lock (e.g. Jenkins post-step after acquire failed). Expect: fine.
test_release_none() { lock run-A release; want_rc 0; want_text "nothing to release"; }
t "[release] no lock exists (acquire never happened) -> nothing to do, exit 0 (Jenkins post-step stays green)" \
  "LOCK_HOLDER=A cluster-lock.sh release on an empty cluster" test_release_none

# Situation: release called twice (script trap + Jenkins post). Expect: second call harmless.
test_release_twice() { lock run-A acquire; lock run-A release; lock run-A release; want_rc 0; want_state free; }
t "[release] released twice (script trap + Jenkins post step) -> second call harmless" \
  "A: acquire, release, release" test_release_twice

# =================================================================== BROKEN ===

# Situation: a run could not roll the cluster back. Expect: lock BROKEN with reason, next run stops AT ONCE (exit 4,
# no waiting) and shows the reason, what to check and how to clear.
test_broken_blocks() {
  lock run-A acquire; lock run-A broken "rollback of kubequery to revision 3 failed"; want_rc 0; want_state broken
  local t0=$SECONDS; LOCK_WAIT_SECONDS=$BIG lock run-B acquire
  want_rc 4; want_text "BROKEN"; want_text "rollback of kubequery to revision 3 failed"; want_text "cluster-lock.sh clear"
  want_text "helm4 history"; want_holder run-A
  [ $((SECONDS - t0)) -le "$S" ] || fail_if "waited $((SECONDS - t0)) s – a BROKEN lock must stop the run at once (limit $S s)"
}
t "[broken] previous run could not roll back -> next run stops at once (exit 4) with the reason, what to check, how to clear" \
  "A: acquire + broken 'reason'; B: acquire -> exit 4" test_broken_blocks

# Situation: BROKEN lock, much older than the lease time. Expect: it does NOT expire (a broken cluster stays blocked).
test_broken_never_expires() {
  lock run-A acquire; lock run-A broken "upgrade half done"; sleep $((L + 1))
  LOCK_WAIT_SECONDS=$BIG lock run-B acquire; want_rc 4; want_state broken; want_holder run-A
}
t "[broken] BROKEN lock older than the lease time -> still blocks (never taken over as stale)" \
  "A: acquire + broken; wait 4 s; B: acquire -> exit 4" test_broken_never_expires

# Situation: the failed run's cleanup then calls release (Jenkins post). Expect: BROKEN stays.
test_broken_release_keeps() {
  lock run-A acquire; lock run-A broken "x"; lock run-A release; want_rc 0; want_text "BROKEN"; want_state broken
}
t "[broken] release after marking BROKEN (Jenkins post step) -> lock stays BROKEN" \
  "A: acquire + broken + release -> state broken" test_broken_release_keeps

# Situation: the heartbeat keeps running after BROKEN. Expect: no error, still BROKEN.
test_broken_heartbeat() {
  lock run-A acquire; lock run-A broken "x"; lock run-A renew; want_rc 0; want_state broken
}
t "[broken] renew on a BROKEN lock of ours -> ok, stays BROKEN" "A: acquire + broken + renew" test_broken_heartbeat

# Situation: a run that does not hold the lock tries to mark it BROKEN. Expect: refused (exit 5), lock unchanged.
test_broken_not_ours() {
  lock run-A acquire; lock run-B broken "x"; want_rc 5; want_state held; want_holder run-A
}
t "[broken] a run that does not hold the lock marks it BROKEN -> refused (exit 5), other run's lock unchanged" \
  "A: acquire; B: broken x -> exit 5" test_broken_not_ours

# Situation: broken without a reason. Expect: usage error – a BROKEN lock must always say why.
test_broken_no_reason() { lock run-A acquire; lock run-A broken ""; want_rc 2; want_state held; }
t "[broken] mark BROKEN without a reason -> refused (exit 2): a BROKEN lock must always say why" \
  "cluster-lock.sh broken ''" test_broken_no_reason

# ==================================================================== CLEAR ===

# Situation: a human checked the broken cluster and clears the lock. Expect: free, next run works.
test_clear_broken() {
  lock run-A acquire; lock run-A broken "rollback failed"
  lock human clear; want_rc 0; want_text "cleared"; want_text "rollback failed"; want_state free
  lock run-B acquire; want_rc 0; want_holder run-B
}
t "[clear] human clears a BROKEN lock -> free (old reason shown), next run gets it" \
  "A: acquire + broken; cluster-lock.sh clear; B: acquire" test_clear_broken

# Situation: someone runs "clear" while a run holds the lock. Expect: refused unless LOCK_FORCE=1.
# (With a live heartbeat renewing at the same time: see [heartbeat] lock taken away – clear retries on Conflict.)
test_clear_live() {
  lock run-A acquire
  lock human clear; want_rc 5; want_text "LOCK_FORCE=1"; want_holder run-A
  OUT=$(LOCK_FORCE=1 "$LOCK" clear 2>&1); RC=$?; want_rc 0; want_state free
}
t "[clear] clear while a run holds the lock -> refused (exit 5); LOCK_FORCE=1 clears it" \
  "A: acquire; cluster-lock.sh clear -> exit 5; LOCK_FORCE=1 cluster-lock.sh clear -> free" test_clear_live

# Situation: another writer (a live heartbeat) changes the lock between our read and our write, twice in a row.
# Expect: clear / release re-read and decide again (Conflict is retried), they do not give up.
test_conflict_retry() {
  fake_only && return
  lock run-A acquire; echo 2 > "$FAKE_KUBE_DIR/bump-next-replace"
  lock run-A release; want_rc 0; want_text "released"; want_state free
  lock run-A acquire; echo 2 > "$FAKE_KUBE_DIR/bump-next-replace"
  OUT=$(LOCK_FORCE=1 "$LOCK" clear 2>&1); RC=$?; want_rc 0; want_text "cleared"; want_state free
  [ "$(grep -c '^replace' "$FAKE_KUBE_DIR/calls.log")" -ge 6 ] || fail_if "expected the Conflicts to be retried (replace calls: $(grep -c '^replace' "$FAKE_KUBE_DIR/calls.log"))"
}
t "[conflict] lock changed by another writer between read and write (2x) -> release and clear retry and succeed" \
  "fake: echo 2 > \$FAKE_KUBE_DIR/bump-next-replace; cluster-lock.sh release" test_conflict_retry

# ============================================================ RENEW/HEARTBEAT ===

test_renew_own() {
  lock run-A acquire; local rv; rv=$(field .metadata.resourceVersion)
  lock run-A renew; want_rc 0
  [ "$(field .metadata.resourceVersion)" != "$rv" ] || fail_if "renew must change the lock (waiting runs see it is alive)"
}
t "[renew] holder renews -> lock changes (resourceVersion), so waiting runs see it is alive" "A: acquire + renew" test_renew_own

test_renew_lost() { lock run-A acquire; lock run-A release; lock run-B acquire; lock run-A renew; want_rc 5; want_text "LOST"; }
t "[renew] lock now held by another run -> renew fails 'lock LOST' (exit 5)" "A: acquire, release; B: acquire; A: renew" test_renew_lost

# Situation: heartbeat running, the lock gets taken over (e.g. agent was frozen > lease time). Expect: heartbeat notices
# within one interval, exits 5 and writes LOCK_LOST_FILE (the run must not trust its results).
test_heartbeat_lost() {
  lock run-A acquire
  LOCK_LOST_FILE="$W/lost" bg hb run-A heartbeat
  sleep $((R + 1)); OUT=$(LOCK_FORCE=1 "$LOCK" clear 2>&1); RC=$?; want_rc 0   # clear works even while the heartbeat renews
  lock run-B acquire
  bg_wait hb; [ "$(bg_rc hb)" = 5 ] || fail_if "heartbeat should exit 5 when the lock is lost, got $(bg_rc hb)"
  [ -s "$W/lost" ] || fail_if "LOCK_LOST_FILE not written – the run would not know its results are untrustworthy"
}
t "[heartbeat] lock taken away while the run works -> heartbeat exits 5 and writes LOCK_LOST_FILE" \
  "A: acquire + heartbeat; force-clear; B: acquire -> A's heartbeat exit 5" test_heartbeat_lost

# Situation: heartbeat is stopped by the run (TERM). Expect: exits 0 quickly.
test_heartbeat_stop() {
  lock run-A acquire
  LOCK_HOLDER=run-A "$LOCK" heartbeat > "$W/hb" 2>&1 & local pid=$!; BGPIDS+=("$pid")
  sleep $((R + 1)); kill -TERM "$pid"   # lands during a renew or a pause – both must stop within a second
  local i; for i in $(seq 1 15); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  ! kill -0 "$pid" 2>/dev/null || fail_if "heartbeat still running 1.5 s after TERM"
  wait "$pid"; RC=$?; want_rc 0; want_holder run-A
}
t "[heartbeat] run stops the heartbeat (TERM) -> it ends within a second" "A: acquire + heartbeat; kill -TERM" test_heartbeat_stop

# ================================================================ API ERRORS ===

# Situation: the cluster API is unreachable when the run starts. Expect: exit 3 "cannot talk to the cluster API" –
# not "busy", not a takeover, not a silent success.
test_api_down_acquire() {
  fake_only && return
  FAKE_KUBE_DOWN=1 lock run-A acquire; want_rc 3; want_text "cannot talk to the cluster API"; want_text "i/o timeout"; want_no_text "acquired"
}
t "[api] cluster API unreachable at acquire -> exit 3 'cannot talk to the cluster API' with the kubectl error" \
  "KUBECTL pointing to an unreachable server: cluster-lock.sh acquire -> exit 3" test_api_down_acquire

# Situation: API errors on the heartbeat for SHORTER than the lease time. Expect: heartbeat survives, lock kept.
test_api_blip() {
  fake_only && return
  lock run-A acquire; echo 1 > "$FAKE_KUBE_DIR/fail-next-get"
  LOCK_LOST_FILE="$W/lost" bg hb run-A heartbeat; sleep 3.5
  [ ! -f "$W/hb.rc" ] || fail_if "heartbeat stopped after one failed renew (exit $(bg_rc hb)) – a short API blip must be survived"
  [ ! -f "$W/lost" ] || fail_if "LOCK_LOST_FILE written after a short blip"
  want_holder run-A
}
t "[api] one failed renew (short API blip) -> heartbeat keeps going, lock kept, no LOST file" \
  "inject 1 failing get; heartbeat keeps running" test_api_blip

# Situation: API unreachable for LONGER than the lease time during the run. Expect: heartbeat gives up, exit 5,
# LOCK_LOST_FILE written (another run may have taken the lock meanwhile).
test_api_long_outage() {
  fake_only && return
  lock run-A acquire; echo 100 > "$FAKE_KUBE_DIR/fail-next-get"
  LOCK_LOST_FILE="$W/lost" bg hb run-A heartbeat
  local i; for i in $(seq 1 60); do [ -f "$W/hb.rc" ] && break; sleep 0.1; done
  [ "$(bg_rc hb)" = 5 ] || fail_if "heartbeat should give up with exit 5 after the lease time without renewal, got '$(bg_rc hb)'"
  grep -q "could not renew" "$W/lost" 2>/dev/null || fail_if "LOCK_LOST_FILE should say it could not renew"
}
t "[api] API unreachable longer than the lease time -> heartbeat exits 5, LOCK_LOST_FILE says 'could not renew'" \
  "inject 100 failing gets; heartbeat exits 5 after ~3 s" test_api_long_outage

# Situation: release fails because the API is down. Expect: exit 3 (Jenkins shows it), lock frees itself after the
# lease time anyway (no heartbeat any more).
test_api_down_release() {
  fake_only && return
  lock run-A acquire; FAKE_KUBE_DOWN=1 lock run-A release; want_rc 3; want_text "cannot talk to the cluster API"
}
t "[api] release while the API is unreachable -> exit 3 (visible in Jenkins); lock frees itself after the lease time" \
  "FAKE_KUBE_DOWN=1 cluster-lock.sh release -> exit 3" test_api_down_release

# Situation: Jenkins job names contain spaces, quotes, slashes, '#'. Expect: stored exactly, compared exactly.
test_holder_special() {
  local h='jenkins:helm pr "checks"/main#12 $x'
  lock "$h" acquire; want_rc 0; want_holder "$h"
  lock "$h" acquire; want_rc 0; want_text "already ours"
  # a prefix of the name is NOT the same holder: it must wait as for any other run, naming the real holder
  lock "jenkins:helm pr" acquire; want_rc 1; want_text "cluster lock is held by $h"; want_no_text "LOST"; want_no_text "already ours"; want_holder "$h"
  lock "$h" release; want_rc 0; want_state free
}
t "[acquire] holder name with spaces, quotes, slash, #, \$ (real Jenkins job names) -> stored and compared exactly" \
  "LOCK_HOLDER='jenkins:helm pr \"checks\"/main#12 \$x' cluster-lock.sh acquire" test_holder_special

# ==================================================================== USAGE ===

test_usage() {
  OUT=$("$LOCK" acquire 2>&1); RC=$?; want_rc 2; want_text "LOCK_HOLDER is not set"
  OUT=$("$LOCK" 2>&1); RC=$?; want_rc 2
  OUT=$("$LOCK" fly 2>&1); RC=$?; want_rc 2
  OUT=$(LOCK_HOLDER=A "$LOCK" acquire extra 2>&1); RC=$?; want_rc 2
  OUT=$(LOCK_HOLDER=A LOCK_LEASE_SECONDS=abc "$LOCK" acquire 2>&1); RC=$?; want_rc 2; want_text "whole number"
  OUT=$(LOCK_HOLDER=A LOCK_LEASE_SECONDS=60 LOCK_RENEW_SECONDS=60 "$LOCK" acquire 2>&1); RC=$?; want_rc 2; want_text "smaller than"
  OUT=$(LOCK_HOLDER=$'A\nB' "$LOCK" acquire 2>&1); RC=$?; want_rc 2; want_text "one line"
  [ -z "$(field .metadata.name)" ] || fail_if "a usage error must not create a lock"
}
t "[usage] no LOCK_HOLDER, no/unknown command, extra argument, bad numbers, renew >= lease, two-line holder -> exit 2, nothing created" \
  "cluster-lock.sh acquire (no LOCK_HOLDER) -> exit 2" test_usage

# Situation: "status" in every state. Expect: readable for a human.
test_status() {
  lock x status; want_rc 0; want_text "none yet"
  lock run-A acquire; lock x status; want_text "held"; want_text "run-A"; want_text "build-of-run-A"
  lock run-A broken "why"; lock x status; want_text "broken"; want_text "why"
  lock human clear; lock x status; want_text "free"
}
t "[status] none / held (holder + build) / broken (reason) / free -> each shown" "cluster-lock.sh status" test_status

# Situation: every successful change. Expect: Kubernetes MicroTime format, the real API refuses anything else
# (fake-kubectl checks it like the API).
test_time_format() {
  lock run-A acquire; want_rc 0
  local t; t=$(field .spec.renewTime)
  [[ "$t" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}Z$ ]] || fail_if "renewTime '$t' is not MicroTime"
}
t "[format] acquireTime/renewTime in Kubernetes MicroTime (2026-12-11T10:00:00.000000Z) -> accepted by the API" \
  "cluster-lock.sh acquire; kubectl get lease -o jsonpath='{.spec.renewTime}'" test_time_format

# ================================================================== HYGIENE ===
# Situation: after every test above. Expect: no lock process left running (a leftover heartbeat would keep renewing).
test_no_leftovers() {
  [ "$REAL" = 1 ] && { SKIP_REASON="process check runs with the fake API run"; return; }
  sleep 1.2
  local left; left=$(ps -eo pid,args 2>/dev/null | grep -F "$LOCK" | grep -v grep || true)
  [ -z "$left" ] || fail_if "lock processes still running after the tests: $(echo $left)"
}
[ -z "$FILTER" ] && t "[hygiene] after all tests no lock script process is left running (heartbeats stopped)" \
  "ps -ef | grep cluster-lock.sh" test_no_leftovers

# ================================================================= SUMMARY ===
echo
echo "Cluster-lock tests ($([ "$REAL" = 1 ] && echo "REAL cluster" || echo "fake API")): $PASS passed, $FAILN failed, $SKIPN skipped, $((PASS + FAILN + SKIPN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
