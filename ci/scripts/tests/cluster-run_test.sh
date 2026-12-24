#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/cluster-run.sh (E1 – run cluster steps while holding the cluster lock)
#
# Most tests use stand-ins for cluster-lock.sh and cluster-check.sh (written below), so every situation can be forced:
# busy / BROKEN / API down, a failing step, a lost lock, Jenkins "Abort" while waiting or during a step. Two tests run
# the REAL cluster-lock.sh against ci/scripts/tests/fake-kubectl.sh (fake Lease API) end to end.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/cluster-run_test.sh
# Run one test:  add a part of its name, e.g.  ... cluster-run_test.sh "[abort]"
#
# Each test: Situation = what happens, Expect = what cluster-run.sh must do + why, Repro = how to see it by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/cluster-run.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
RUN=${RUN_SCRIPT:-"$REPO/ci/scripts/cluster-run.sh"}   # RUN_SCRIPT: a deliberately broken copy (cluster-run_breaks.sh)
TMPROOT=$(mktemp -d)
cleanup() { pkill -f "$TMPROOT" 2>/dev/null; rm -rf "$TMPROOT"; }
trap cleanup EXIT

# ------------------------------------------------------------- stand-ins ---
# Lock stand-in: logs every command to lock.log; behaviour from files in $STUB:
#   acquire-rc (exit code), acquire-hang (waits like a busy cluster), release-rc, broken-rc, lose (heartbeat loses the lock)
write_stubs() {
  cat > "$W/lock" <<'EOF'
#!/usr/bin/env bash
D=$STUB; echo "$*" >> "$D/lock.log"
case $1 in
  acquire)   [ -f "$D/acquire-hang" ] && exec sleep 60
             echo "LOCK: acquired by $LOCK_HOLDER"; exit "$(cat "$D/acquire-rc" 2>/dev/null || echo 0)" ;;
  heartbeat) trap 'echo "heartbeat-stopped" >> "$D/lock.log"; exit 0' TERM
             while :; do
               if [ -f "$D/lose" ]; then echo "lock lost at test time" > "$LOCK_LOST_FILE"; echo "heartbeat-lost" >> "$D/lock.log"; exit 5; fi
               sleep 0.1 & wait $!
             done ;;
  release)   echo "LOCK: released"; exit "$(cat "$D/release-rc" 2>/dev/null || echo 0)" ;;
  broken)    exit "$(cat "$D/broken-rc" 2>/dev/null || echo 0)" ;;
  status)    echo "LOCK: held by run-B (build-of-run-B)" ;;
esac
EOF
  # Check stand-in: logs, can hang (check-hang), lose the lock on the way (check-loses), exit code from check-rc
  cat > "$W/check" <<'EOF'
#!/usr/bin/env bash
D=$STUB; echo "check started" >> "$D/lock.log"
[ -f "$D/check-hang" ] && exec sleep 60
[ -f "$D/check-sleep" ] && sleep "$(cat "$D/check-sleep")"
if [ -f "$D/check-loses" ]; then touch "$D/lose"; for i in $(seq 50); do [ -f "$LOCK_LOST_FILE" ] && break; sleep 0.1; done; fi
echo "check done" >> "$D/lock.log"; exit "$(cat "$D/check-rc" 2>/dev/null || echo 0)"
EOF
  # Upgrade stand-in (E3): logs, can hang (upgrade-hang), exit code from upgrade-rc
  cat > "$W/upgrade" <<'EOF'
#!/usr/bin/env bash
D=$STUB; echo "upgrade started" >> "$D/lock.log"
[ -f "$D/upgrade-hang" ] && exec sleep 60
echo "upgrade done" >> "$D/lock.log"; exit "$(cat "$D/upgrade-rc" 2>/dev/null || echo 0)"
EOF
  # Agents stand-in (read-only agent checks): logs its phase, can hang (agents-hang), exit code from agents-rc
  cat > "$W/agents" <<'EOF'
#!/usr/bin/env bash
D=$STUB; echo "agents started $*" >> "$D/lock.log"
[ -f "$D/agents-hang" ] && exec sleep 60
echo "agents done" >> "$D/lock.log"; exit "$(cat "$D/agents-rc" 2>/dev/null || echo 0)"
EOF
  chmod +x "$W/lock" "$W/check" "$W/upgrade" "$W/agents"
}

# ---------------------------------------------------------------- helpers ---
new_world() {
  W="$TMPROOT/w-$RANDOM$RANDOM"; mkdir -p "$W/res"
  write_stubs
  export STUB=$W CLUSTER_LOCK="$W/lock" CLUSTER_CHECK="$W/check" CLUSTER_UPGRADE="$W/upgrade" CLUSTER_AGENTS="$W/agents" RESULTS_DIR="$W/res" LOCK_HOLDER=run-A
  # preflight: stand-in tool list (the stand-ins need no kubectl/helm4) and a kubeconfig file that exists
  export CLUSTER_TOOLS="bash jq" KUBECONFIG="$W/kubeconfig"; echo "apiVersion: v1" > "$KUBECONFIG"
  unset CLUSTER_READ_ONLY_STEPS LOCK_INFO KUBECTL HELM4 HELM3
}
# output via a file, not $(...): a leftover background process (e.g. a heartbeat not stopped) would hold the pipe
# open and hang the test – this way the test goes on and want_no_procs names the leftover
crun()    { "$RUN" "$@" > "$W/out" 2>&1; RC=$?; OUT=$(cat "$W/out"); }
# crun_bg + abort_when <lock.log line>: start the run, send TERM (Jenkins Abort) as soon as that line appears
crun_bg() { "$RUN" "$@" > "$W/out" 2>&1 & RUN_PID=$!; }
abort_when() {
  for _ in $(seq 100); do grep -qx "$1" "$W/lock.log" 2>/dev/null && break; sleep 0.1; done
  grep -qx "$1" "$W/lock.log" || fail_if "test setup: '$1' never happened"
  T0=$SECONDS; kill -TERM "$RUN_PID"
  for _ in $(seq 100); do kill -0 "$RUN_PID" 2>/dev/null || break; sleep 0.1; done
  TOOK=$((SECONDS - T0)); kill -0 "$RUN_PID" 2>/dev/null && { kill -9 "$RUN_PID"; fail_if "run did not stop within 10 s of the abort"; }
  wait "$RUN_PID"; RC=$?; OUT=$(cat "$W/out")
}
log()  { cat "$W/lock.log" 2>/dev/null; }
J()    { echo "$W/res/junit-cluster-lock.xml"; }
case_state() {
  [ -f "$(J)" ] || { echo missing; return; }
  yq -p xml -o json '.' "$(J)" | jq -r --arg n "$1" '
    [.testsuites.testsuite.testcase | if type == "array" then .[] else . end | select(."+@name" == $n)] as $c
    | if ($c | length) == 0 then "missing" elif ($c[0] | has("failure")) then "fail" elif ($c[0] | has("skipped")) then "skip" else "pass" end'
}
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_log()     { grep -qxF -- "$1" <<<"$(log)" || ERR+="  - lock/check calls should include: '$1'"$'\n'; }
want_no_log()  { ! grep -qF -- "$1" <<<"$(log)" || ERR+="  - lock/check calls must NOT include: '$1'"$'\n'; }
# the heartbeat runs in the background: its 'heartbeat' line may come before or after the step's lines (harmless – the
# lock was just taken and lasts LOCK_LEASE_SECONDS), so it is left out of the order and checked with want_log heartbeat
want_order()   { local got; got=$(grep -vE '^(heartbeat|heartbeat-stopped|status)$' <<<"$(log)" | paste -sd'|'); [ "$got" = "$1" ] || ERR+="  - calls in order: expected '$1', got '$got'"$'\n'; }
want_case()    { local s; s=$(case_state "$1"); [ "$s" = "$2" ] || ERR+="  - JUnit case '$1': expected $2, got $s"$'\n'; }
want_no_procs() { sleep 0.3; local left; left=$(pgrep -fa "$W/(lock|check|upgrade)" || true); [ -z "$left" ] || ERR+="  - processes left running: $(echo $left)"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""
  new_world; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output:"; tail -15 <<<"$OUT" | sed 's/^/    | /'; echo "  Calls:"; log | sed 's/^/    | /'
  fi
  pkill -f "$W/" 2>/dev/null; rm -rf "$W"
}

# =================================================================== NORMAL ===

test_ok() {
  crun check; want_rc 0
  want_order "acquire|check started|check done|release"; want_log heartbeat
  want_log heartbeat-stopped
  want_case "preflight: tools and kubeconfig" pass
  want_case "lock: acquired" pass; want_case "step check" pass; want_case "lock: held until the end of the run" pass; want_case "lock: released" pass
  want_no_procs
}
t "[normal] lock free, check passes -> preflight, acquire, heartbeat, check, heartbeat stopped, release; exit 0; 5 JUnit cases pass" \
  "LOCK_HOLDER=me ci/scripts/cluster-run.sh check" test_ok

test_step_fails() {
  echo 1 > "$W/check-rc"; crun check; want_rc 1
  want_order "acquire|check started|check done|release"; want_log heartbeat
  want_case "step check" fail; want_case "lock: released" pass; want_no_procs
}
t "[normal] check fails (exit 1) -> lock still released, step FAILS in JUnit, exit 1" "LOCK_HOLDER=me ci/scripts/cluster-run.sh check" test_step_fails

test_step_api() {
  echo 3 > "$W/check-rc"; crun check; want_rc 3; want_log release
}
t "[normal] check cannot reach the API (exit 3) -> released, exit 3 (worst code kept)" "LOCK_HOLDER=me ci/scripts/cluster-run.sh check" test_step_api

test_two_steps() {
  echo 1 > "$W/check-rc"; crun check check; want_rc 1
  [ "$(grep -c '^check started$' <<<"$(log)")" = 2 ] || fail_if "both steps must run even if the first fails"
  [ "$(grep -c '^release$' <<<"$(log)")" = 1 ] || fail_if "release exactly once"
}
t "[normal] two steps, the first fails -> the second still runs, one release" "LOCK_HOLDER=me ci/scripts/cluster-run.sh check check" test_two_steps

test_env_passed() {
  LOCK_INFO=https://jenkins/job/1 crun check; want_rc 0
  grep -q "acquired by run-A" <<<"$OUT" || fail_if "LOCK_HOLDER must reach cluster-lock.sh"
}
t "[normal] LOCK_HOLDER reaches cluster-lock.sh (output 'acquired by run-A')" "LOCK_HOLDER=me ci/scripts/cluster-run.sh check" test_env_passed

# ================================================================== NO LOCK ===

no_lock() {   # no_lock <acquire rc> <expected rc> <text>
  echo "$1" > "$W/acquire-rc"; crun check; want_rc "$2"; want_text "$3"; want_text "no cluster step ran"
  want_no_log "check started"; want_no_log heartbeat; want_no_log release
  want_case "lock: acquired" fail; want_case "step check" skip
  grep -q "held by run-B" "$(J)" || fail_if "the JUnit failure must show the lock status (who holds it)"
}
test_busy()   { no_lock 1 1 "the cluster stayed busy"; }
test_broken() { no_lock 4 4 "the cluster lock is BROKEN"; }
test_noapi()  { no_lock 3 3 "cannot talk to the cluster API"; }
test_odd()    { no_lock 7 1 "acquire failed (exit 7)"; }
t "[no-lock] cluster busy (acquire exit 1) -> no step, no release, exit 1, JUnit shows who holds it" "LOCK_HOLDER=me ci/scripts/cluster-run.sh check while another run holds the lock" test_busy
t "[no-lock] lock BROKEN (acquire exit 4) -> no step, exit 4, says a human must check" "ci/scripts/cluster-lock.sh status" test_broken
t "[no-lock] API unreachable (acquire exit 3) -> no step, exit 3" "KUBECONFIG=<wrong> ci/scripts/cluster-run.sh check" test_noapi
t "[no-lock] acquire fails with an unexpected code (7) -> no step, exit 1 (never an unknown code)" "-" test_odd

# ===================================================================== LOST ===

test_lost() {
  touch "$W/check-loses"; crun check check; want_rc 5
  want_text "NOT trustworthy"; want_case "lock: held until the end of the run" fail
  [ "$(grep -c '^check started$' <<<"$(log)")" = 1 ] || fail_if "after the lock is lost the next step must NOT run"
  want_case "step check" pass   # first step's own result; the second is reported as skipped (same name: first wins)
  grep -q "the cluster lock was lost – the step did not run" "$(J)" || fail_if "the not-run step must be SKIPPED in JUnit"
  want_no_procs
}
t "[lost] heartbeat loses the lock during step 1 -> step 2 not run (skipped), JUnit 'held until the end' FAILS, exit 5" \
  "kill the network during a run; ci/scripts/cluster-lock.sh status" test_lost

test_release_fails() {
  echo 3 > "$W/release-rc"; crun check; want_rc 1; want_case "lock: released" fail
  grep -q "STALE" "$(J)" || fail_if "must explain that others wait until the lock is STALE"
}
t "[lost] release fails -> JUnit 'released' FAILS (explains others wait until STALE), exit 1" "ci/scripts/cluster-lock.sh release" test_release_fails

test_worst_kept() {
  echo 3 > "$W/check-rc"; echo 3 > "$W/release-rc"; crun check; want_rc 3
}
t "[lost] check exit 3 AND release fails (1) -> exit 3: the WORST code is kept, not the last" "-" test_worst_kept

# ==================================================================== ABORT ===

test_abort_waiting() {
  touch "$W/acquire-hang"; crun_bg check; abort_when acquire
  [ "$RC" = 1 ] || fail_if "exit code: expected 1, got $RC"
  [ "$TOOK" -le 3 ] || fail_if "abort took $TOOK s – must be handled at once (an acquire can wait 30 min)"
  grep -q "ABORTED while waiting" <<<"$OUT" || fail_if "output should say: ABORTED while waiting"
  want_log release        # safe: release only frees a lock that is ours (the killed acquire may have just got it)
  want_no_log "check started"; want_case "lock: acquired" fail
  want_no_procs
}
t "[abort] Jenkins Abort while waiting for the lock -> stops within 3 s, release called (safe), no step, exit 1" \
  "start a run while the lock is held, press Abort" test_abort_waiting

test_abort_read_only() {
  touch "$W/check-hang"; crun_bg check; abort_when "check started"
  [ "$RC" = 1 ] || fail_if "exit code: expected 1, got $RC"
  [ "$TOOK" -le 3 ] || fail_if "abort took $TOOK s – the running step must be stopped at once"
  want_log release; want_no_log broken; want_log heartbeat-stopped
  want_case "step check" fail; want_case "lock: released" pass
  want_no_procs
}
t "[abort] Abort during the read-only check -> step stopped within 3 s, lock RELEASED (not broken), exit 1" \
  "press Abort during 'step check'" test_abort_read_only

# ================================================================== AGENTS ===
# Step "agents" = ci/scripts/cluster-agents.sh before (read-only) – for a run without upgrade.

# Situation: check passes, agents pass. Expect: check, then agents with phase "before", one release; exit 0.
test_agents_ok() {
  crun check agents; want_rc 0
  want_order "acquire|check started|check done|agents started before|agents done|release"
  want_case "step agents" pass
}
t "[agents] 'check agents' -> check, then agent checks (phase before), lock released, exit 0" \
  "LOCK_HOLDER=me ci/scripts/cluster-run.sh check agents" test_agents_ok

# Situation: the agent checks fail (exit 1). Expect: step FAILS, lock released (read-only: never BROKEN), exit 1.
test_agents_fail() {
  echo 1 > "$W/agents-rc"; crun check agents; want_rc 1
  want_case "step agents" fail; want_log release; want_no_log broken
}
t "[agents] agent checks fail -> step FAILS, lock released (not BROKEN), exit 1" "ci/scripts/cluster-agents.sh before" test_agents_fail

# Situation: the agent checks end with exit 4 (not a code they use – read-only anyway). Expect: never BROKEN.
test_agents_exit4() { echo 4 > "$W/agents-rc"; crun agents; want_no_log broken; want_log release; }
t "[agents][edge] exit 4 from the read-only agent step -> no BROKEN, lock released" "-" test_agents_exit4

# Situation: Abort while the agent checks wait (default read-only list). Expect: stopped at once, lock RELEASED.
test_agents_abort() {
  touch "$W/agents-hang"; crun_bg check agents; abort_when "agents started before"
  [ "$RC" = 1 ] || fail_if "exit code: expected 1, got $RC"
  [ "$TOOK" -le 3 ] || fail_if "abort took $TOOK s"
  want_log release; want_no_log broken; want_case "step agents" fail; want_no_procs
}
t "[agents][abort] Abort during the agent checks -> stopped within 3 s, lock RELEASED (read-only, not BROKEN), exit 1" \
  "press Abort during 'step agents'" test_agents_abort

test_abort_changing() {
  touch "$W/check-hang"; CLUSTER_READ_ONLY_STEPS="" crun_bg check; abort_when "check started"
  [ "$RC" = 4 ] || fail_if "exit code: expected 4, got $RC"
  grep -q "^broken run aborted during step 'check'" <<<"$(log)" || fail_if "lock must be marked BROKEN with the reason"
  want_no_log release
  want_case "step check" fail; want_case "lock: released" missing; want_case "lock: held until the end of the run" missing
  grep -q "lock marked BROKEN" "$(J)" || fail_if "JUnit must say the lock was marked BROKEN"
  want_no_procs
}
t "[abort] Abort during a step that CHANGES the cluster -> lock marked BROKEN (with reason), NOT released, exit 4" \
  "(E2) press Abort during an upgrade step" test_abort_changing

test_abort_broken_fails() {
  touch "$W/check-hang"; echo 3 > "$W/broken-rc"; CLUSTER_READ_ONLY_STEPS="" crun_bg check; abort_when "check started"
  [ "$RC" = 4 ] || fail_if "exit code: expected 4, got $RC"
  grep -q "marking the lock BROKEN FAILED" "$(J)" || fail_if "JUnit must say marking BROKEN failed and the cluster must be checked now"
  want_no_log release
}
t "[abort] Abort during a changing step AND marking BROKEN fails -> lock kept (not released), JUnit says check the cluster NOW, exit 4" \
  "-" test_abort_broken_fails

# ================================================================== UPGRADE ===
# E3: step "upgrade" (ci/scripts/cluster-upgrade.sh) changes the cluster and always rolls back. Its exit 4 means
# "a release is NOT back at its baseline" – then nobody may use the cluster until a human checked it.

test_upgrade_ok() {
  crun check upgrade; want_rc 0
  want_order "acquire|check started|check done|upgrade started|upgrade done|release"
  want_case "step check" pass; want_case "step upgrade" pass; want_case "lock: released" pass
  want_no_log broken; want_no_procs
}
t "[upgrade] check passes, upgrade passes -> check, then upgrade, then release; exit 0" \
  "LOCK_HOLDER=me ci/scripts/cluster-run.sh check upgrade" test_upgrade_ok

test_upgrade_after_failed_check() {
  echo 1 > "$W/check-rc"; crun check upgrade; want_rc 1
  want_no_log "upgrade started"; want_case "step upgrade" skip
  grep -q "an earlier step failed – the cluster is not in a known-good state" "$(J)" || fail_if "JUnit must say why the upgrade was skipped"
  want_text "step upgrade: SKIPPED"; want_case "lock: released" pass; want_no_procs
}
t "[upgrade] check FAILS -> upgrade NOT started (skipped with the reason: cluster not known-good), lock released, exit 1" \
  "LOCK_HOLDER=me ci/scripts/cluster-run.sh check upgrade   (with a release not healthy)" test_upgrade_after_failed_check

test_upgrade_api_down() {
  echo 3 > "$W/check-rc"; crun check upgrade; want_rc 3; want_no_log "upgrade started"; want_case "step upgrade" skip
}
t "[upgrade] check cannot reach the API (exit 3) -> upgrade not started, exit 3" "-" test_upgrade_api_down

test_upgrade_fails_back() {
  echo 1 > "$W/upgrade-rc"; crun check upgrade check; want_rc 1
  want_order "acquire|check started|check done|upgrade started|upgrade done|check started|check done|release"
  want_case "step upgrade" fail; want_no_log broken; want_case "lock: released" pass
}
t "[upgrade] upgrade fails but everything is back (exit 1) -> lock RELEASED (not broken), later steps still run, exit 1" \
  "-" test_upgrade_fails_back

test_upgrade_not_back() {
  echo 4 > "$W/upgrade-rc"; crun check upgrade check; want_rc 4
  grep -q "^broken step 'upgrade' left the cluster changed" <<<"$(log)" || fail_if "lock must be marked BROKEN with the reason"
  want_no_log release; want_log heartbeat-stopped
  [ "$(grep -c '^check started$' <<<"$(log)")" = 1 ] || fail_if "the step after a BROKEN cluster must not run"
  want_case "step upgrade" fail; want_case "lock: marked BROKEN" fail; want_case "lock: released" missing
  grep -q "the step did not run" "$(J)" || fail_if "the skipped later step must say why"
  want_text "marking the lock BROKEN"; want_no_procs
}
t "[upgrade] upgrade ends with exit 4 (a release NOT back at its baseline) -> heartbeat stopped, lock marked BROKEN with reason, NOT released, later steps skipped, exit 4" \
  "-" test_upgrade_not_back

test_upgrade_not_back_broken_fails() {
  echo 4 > "$W/upgrade-rc"; echo 3 > "$W/broken-rc"; crun upgrade; want_rc 4
  grep -q "marking the lock BROKEN FAILED" "$(J)" || fail_if "JUnit must say marking BROKEN failed and the cluster must be checked now"
  want_no_log release
}
t "[upgrade] exit 4 AND marking BROKEN fails -> lock kept (not released), JUnit says check the cluster NOW, exit 4" "-" test_upgrade_not_back_broken_fails

test_upgrade_exit4_read_only() {
  echo 4 > "$W/check-rc"; crun check; want_rc 4; want_no_log broken; want_log release
}
t "[upgrade][edge] exit 4 from the READ-ONLY check (not a cluster change) -> no BROKEN, lock released" "-" test_upgrade_exit4_read_only

test_abort_upgrade() {
  touch "$W/upgrade-hang"; crun_bg check upgrade; abort_when "upgrade started"
  [ "$RC" = 4 ] || fail_if "exit code: expected 4, got $RC"
  [ "$TOOK" -le 3 ] || fail_if "abort took $TOOK s – must be handled at once"
  grep -q "^broken run aborted during step 'upgrade'" <<<"$(log)" || fail_if "abort during the upgrade must mark the lock BROKEN"
  want_no_log release; want_no_procs
}
t "[upgrade][abort] Jenkins Abort during the upgrade (default read-only list) -> lock marked BROKEN within 3 s, NOT released, exit 4" \
  "press Abort during 'step upgrade'" test_abort_upgrade

# ==================================================================== USAGE ===

test_usage() {
  crun; want_rc 2
  crun install; want_rc 2; want_text "unknown step 'install'"
  crun check agents upgrade; want_rc 2; want_text "the upgrade step runs the agent checks itself"
  crun check nope; want_rc 2
  LOCK_HOLDER='' crun check; want_rc 2; want_text "LOCK_HOLDER is not set"
  [ -z "$(log)" ] || fail_if "a usage error must not touch the lock"
}
t "[usage] no step / unknown step / no LOCK_HOLDER -> exit 2, lock never touched" "ci/scripts/cluster-run.sh install" test_usage

# ================================================================ PREFLIGHT ===
# Before the lock is touched: tools (old tool image 1.0 has no kubectl/helm4) and kubeconfig (Jenkins credential).

pre_fails() {   # pre_fails <text the output must name>: exit 2, lock never touched, preflight case FAILS, steps skipped
  crun check; want_rc 2; want_text "preflight failed"; want_text "$1"
  [ -z "$(log)" ] || fail_if "a failed preflight must not touch the lock or run a step, calls: $(log | paste -sd' ')"
  want_case "preflight: tools and kubeconfig" fail; want_case "step check" skip; want_case "lock: acquired" missing
}
test_pre_tool() { CLUSTER_TOOLS="bash no-such-tool jq"; pre_fails "'no-such-tool' not found: use the CI tool image 1.1 or newer"; }
t "[preflight] a tool is missing (old tool image) -> exit 2, names the tool + 'tool image 1.1', lock never touched" \
  "docker run ... bparekhuptycs/kspm:helm-ci-tools-1.0 ci/scripts/cluster-run.sh check" test_pre_tool

test_pre_defaults() {
  unset CLUSTER_TOOLS; export KUBECTL="$W/no-kubectl" HELM4="$W/no-helm4" HELM3=bash
  pre_fails "'$W/no-kubectl' not found"; want_text "'$W/no-helm4' not found"
}
t "[preflight] default tool list = \$KUBECTL \$HELM4 \$HELM3 jq -> missing kubectl AND helm4 both named" \
  "KUBECTL=/nope HELM4=/nope ci/scripts/cluster-run.sh check" test_pre_defaults

test_pre_kc_missing() { KUBECONFIG="$W/nope"; pre_fails "KUBECONFIG file '$W/nope' does not exist or cannot be read"; }
t "[preflight] KUBECONFIG points to a missing file (credential not mounted) -> exit 2, names the file" \
  "KUBECONFIG=/nope ci/scripts/cluster-run.sh check" test_pre_kc_missing

test_pre_kc_empty() { : > "$KUBECONFIG"; pre_fails "KUBECONFIG file '$KUBECONFIG' is empty"; }
t "[preflight] KUBECONFIG file is empty -> exit 2" "KUBECONFIG=/dev/null-like-empty-file ci/scripts/cluster-run.sh check" test_pre_kc_empty

test_pre_kc_dir() { mkdir "$W/kcdir"; KUBECONFIG="$W/kcdir"; pre_fails "KUBECONFIG file '$W/kcdir' does not exist"; }
t "[preflight] KUBECONFIG is a directory (docker -v of a missing file makes a dir) -> exit 2" \
  "KUBECONFIG=/tmp ci/scripts/cluster-run.sh check" test_pre_kc_dir

test_pre_kc_list() { KUBECONFIG="$KUBECONFIG:$W/second"; pre_fails "'$W/second' does not exist"; }
t "[preflight] KUBECONFIG list a:b, b missing -> exit 2, names b" "KUBECONFIG=ok:/nope ci/scripts/cluster-run.sh check" test_pre_kc_list

test_pre_kc_list_ok() { echo "apiVersion: v1" > "$W/second"; KUBECONFIG="$KUBECONFIG:$W/second:"; crun check; want_rc 0; want_case "preflight: tools and kubeconfig" pass; }
t "[preflight] KUBECONFIG list a:b: (both exist, empty part ignored) -> runs, exit 0" "KUBECONFIG=a:b ci/scripts/cluster-run.sh check" test_pre_kc_list_ok

test_pre_home() {
  unset KUBECONFIG; export HOME="$W/home"; mkdir -p "$HOME"
  pre_fails "KUBECONFIG is not set and $W/home/.kube/config cannot be read"
  mkdir -p "$HOME/.kube"; echo "apiVersion: v1" > "$HOME/.kube/config"; rm -f "$W/lock.log"
  crun check; want_rc 0; want_case "preflight: tools and kubeconfig" pass
}
t "[preflight] KUBECONFIG unset: no ~/.kube/config -> exit 2; with ~/.kube/config (laptop) -> runs" \
  "env -u KUBECONFIG HOME=/empty ci/scripts/cluster-run.sh check" test_pre_home

# ========================================================= REAL LOCK SCRIPT ===
# The real cluster-lock.sh against the fake Lease API: the lock must be free afterwards, and a held lock must block.

real_lock() {
  export CLUSTER_LOCK="$REPO/ci/scripts/cluster-lock.sh" KUBECTL="$REPO/ci/scripts/tests/fake-kubectl.sh" FAKE_KUBE_DIR="$W/api" \
         LOCK_LEASE_SECONDS=3 LOCK_RENEW_SECONDS=1 LOCK_POLL_SECONDS=1 LOCK_WAIT_SECONDS=2
}
lease() { "$KUBECTL" -n helm-automation get lease helm-automation-lock -o json 2>/dev/null | jq -r "$1"; }

test_real_ok() {
  real_lock; echo 0 > "$W/check-rc"; crun check; want_rc 0
  want_text "acquired"; want_text "released"
  [ "$(lease '.spec.holderIdentity // "free"')" = free ] || fail_if "lock must be free afterwards, holder is '$(lease .spec.holderIdentity)'"
  want_no_procs
}
t "[real-lock] real cluster-lock.sh + fake API: check passes -> lock taken, then FREE afterwards, no heartbeat left" \
  "LOCK_HOLDER=me ci/scripts/cluster-run.sh check; ci/scripts/cluster-lock.sh status" test_real_ok

test_real_busy() {
  real_lock
  LOCK_HOLDER=run-B "$CLUSTER_LOCK" acquire >/dev/null 2>&1 || fail_if "setup: run-B could not take the lock"
  LOCK_HOLDER=run-B "$CLUSTER_LOCK" heartbeat >/dev/null 2>&1 & local hb=$!
  crun check; want_rc 1; want_text "run-B"; want_no_log "check started"
  [ "$(lease .spec.holderIdentity)" = run-B ] || fail_if "run-B's lock must be untouched"
  kill "$hb" 2>/dev/null; wait "$hb" 2>/dev/null
}
t "[real-lock] real cluster-lock.sh + fake API: run-B holds the lock (alive) -> busy after LOCK_WAIT_SECONDS, names run-B, no step, run-B keeps it" \
  "LOCK_HOLDER=me ci/scripts/cluster-run.sh check while another run holds the lock" test_real_busy

test_real_heartbeat() {
  real_lock; echo 7 > "$W/check-sleep"          # step takes 7 s, lease is 3 s: only the heartbeat keeps the lock
  crun_bg check
  for _ in $(seq 50); do grep -qx "check started" "$W/lock.log" 2>/dev/null && break; sleep 0.1; done
  OUT2=$(LOCK_HOLDER=run-B LOCK_WAIT_SECONDS=5 "$CLUSTER_LOCK" acquire 2>&1); RC2=$?   # waits 5 s > lease, sees renewals
  wait "$RUN_PID"; RC=$?; OUT=$(cat "$W/out")
  want_rc 0
  [ "$RC2" = 1 ] || fail_if "run-B must stay BUSY (exit 1) while our heartbeat renews, got exit $RC2: $(tail -2 <<<"$OUT2")"
  ! grep -q STALE <<<"$OUT2" || fail_if "run-B took over our lock as STALE – the heartbeat did not renew"
  want_text "released"
}
t "[real-lock] step runs longer than the lease (7 s vs 3 s) while run-B waits -> heartbeat keeps the lock, run-B stays busy, exit 0" \
  "LOCK_LEASE_SECONDS=3 ... a slow step; a second run must not take over" test_real_heartbeat

# ================================================================= SUMMARY ===
echo
echo "Cluster-run tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
