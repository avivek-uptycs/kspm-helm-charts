#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/sweep-kind.sh (E5 – remove old left-over kind clusters of the Fresh install tests)
#
# docker is replaced by ci/scripts/tests/fake-docker-sweep.sh (containers kept in a file), and "now" is fixed with
# SWEEP_NOW, so every age and every failure can be forced in milliseconds.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/sweep-kind_test.sh
# Run one test:  add a part of its name, e.g.  ... sweep-kind_test.sh "[age]"
#
# Each test: name = situation -> what sweep-kind.sh must do; on failure: what was wrong, Repro, output, calls.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/sweep-kind.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
RUN=${RUN_SCRIPT:-"$REPO/ci/scripts/sweep-kind.sh"}   # RUN_SCRIPT: a deliberately broken copy (sweep-kind_breaks.sh)
FAKE=$REPO/ci/scripts/tests/fake-docker-sweep.sh
TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

NOW=1797595200            # 2026-12-15 12:00:00 UTC
H=3600
# at <seconds before NOW>: creation time as Docker prints it
at() { date -u -d "@$((NOW - $1))" +%Y-%m-%dT%H:%M:%S.123456789Z; }

# ---------------------------------------------------------------- helpers ---
new_world() {
  W="$TMPROOT/w-$RANDOM$RANDOM"; mkdir -p "$W"; : > "$W/containers"
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$FAKE" > "$W/docker"; chmod +x "$W/docker"
  export STUB=$W DOCKER="$W/docker" SWEEP_NOW=$NOW
  unset SWEEP_HOURS SWEEP_DRY_RUN SWEEP_CALL_TIMEOUT
}
# box <id> <name> <cluster label or -> <age in seconds | raw Created text>
box() { local c=$4; [[ "$c" =~ ^[0-9]+$ ]] && c=$(at "$4"); echo "$1 $2 $3 $c" >> "$W/containers"; }
srun()  { "$RUN" "$@" > "$W/out" 2>&1; RC=$?; OUT=$(cat "$W/out"); }
calls() { cat "$W/calls.log" 2>/dev/null; }
left()  { awk '{ print $1 }' "$W/containers" | paste -sd' '; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_left()    { local l; l=$(left); [ "$l" = "$1" ] || ERR+="  - containers left: expected '$1', got '$l'"$'\n'; }
want_call()    { grep -qxF -- "$1" <<<"$(calls)" || ERR+="  - calls should include exactly: '$1'"$'\n'; }
want_no_rm()   { ! grep -q '^docker rm' <<<"$(calls)" || ERR+="  - no 'docker rm' allowed, got: $(grep '^docker rm' <<<"$(calls)")"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -z "$FILTER" ] || [[ "$name" == *"$FILTER"* ]] || return 0
  ERR=""; new_world; "$fn"
  if [ -z "$ERR" ]; then echo "PASS  $name"; PASS=$((PASS + 1))
  else
    echo "FAIL  $name"; printf '%s' "$ERR"
    echo "    Repro: $repro"
    echo "    --- output ---"; sed 's/^/    | /' <<<"$OUT"
    echo "    --- docker calls ---"; calls | sed 's/^/    | /'
    FAILN=$((FAILN + 1)); FAILED+=("$name")
  fi
}
R="ci/scripts/sweep-kind.sh   (on the agent; see 'docker ps -a --filter label=io.x-k8s.kind.cluster')"

# ================================================================== NORMAL ===
# Situation: no kind containers at all (the usual case). Expect: one line saying so, no rm, exit 0.
test_empty() { srun; want_rc 0; want_text "nothing to sweep"; want_no_rm; }
t "[normal] no kind clusters -> 'nothing to sweep', nothing removed, exit 0" "$R" test_empty

# Situation: a cluster from build 40 left 7 h ago (agent died). Expect: removed WITH volumes, name + age printed.
test_old() {
  box a1 helm-e2-b40-130-h4-control-plane helm-e2-b40-130-h4 $((7 * H))
  srun; want_rc 0; want_left ""
  want_call "docker rm -f -v a1"
  want_text "removed helm-e2-b40-130-h4 (age 7 h 0 min, 1 container(s) + their volumes)"
  want_text "done: 1 removed, 0 kept (minimum age 6 h)"
}
t "[normal] helm-e2 cluster 7 h old -> removed with 'docker rm -f -v', name and age printed" "$R" test_old

# Situation: a cluster 1 h old (may be a running build's). Expect: kept, said why.
test_young() {
  box a1 helm-e2-b41-130-h4-control-plane helm-e2-b41-130-h4 $((1 * H))
  srun; want_rc 0; want_left "a1"; want_no_rm
  want_text "kept helm-e2-b41-130-h4 (age 1 h 0 min, not older than 6 h"
}
t "[normal] helm-e2 cluster 1 h old -> kept (may belong to a running build)" "$R" test_young

# Situation: two old clusters and one young one. Expect: only the two old ones removed, counts right.
test_mix() {
  box a1 helm-e2-b40-130-h4-control-plane helm-e2-b40-130-h4 $((9 * H))
  box b1 helm-e2-b40-130-h3-control-plane helm-e2-b40-130-h3 $((8 * H))
  box c1 helm-e2-b44-133-h4-control-plane helm-e2-b44-133-h4 $((30 * 60))
  srun; want_rc 0; want_left "c1"
  want_call "docker rm -f -v a1"; want_call "docker rm -f -v b1"
  want_text "done: 2 removed, 1 kept"
}
t "[normal] two old + one young cluster -> only the two old ones removed" "$R" test_mix

# Situation: an old cluster with 2 nodes. Expect: both containers removed in one call.
test_multinode() {
  box a1 helm-e2-b40-x-control-plane helm-e2-b40-x $((7 * H))
  box a2 helm-e2-b40-x-worker        helm-e2-b40-x $((7 * H))
  srun; want_rc 0; want_left ""; want_call "docker rm -f -v a1 a2"; want_text "2 container(s)"
}
t "[normal] old cluster with 2 nodes -> both containers removed together" "$R" test_multinode

# Piece 8b: cluster-scenarios.sh clusters (helm-sc-<run>-<n>) are swept by the same rules.
test_sc_old() {
  box a1 helm-sc-b40-1-control-plane helm-sc-b40-1 $((7 * H)); box a2 helm-sc-b40-1-worker helm-sc-b40-1 $((7 * H))
  box b1 helm-sc-b41-1-control-plane helm-sc-b41-1 $((1 * H))
  srun; want_rc 0; want_left "b1"; want_call "docker rm -f -v a1 a2"; want_text "removed helm-sc-b40-1"; want_text "kept helm-sc-b41-1 (age 1 h 0 min"
}
t "[normal] helm-sc cluster (cluster scenarios) 7 h old -> removed; 1 h old -> kept" "$R" test_sc_old
test_sc_lookalike() {
  box a1 helm-scx-1-control-plane helm-scx-1 $((9 * H)); box b1 helm-sc-control-plane helm-sc $((9 * H))
  srun; want_rc 0; want_left "a1 b1"; want_no_rm
}
t "[which] helm-sc look-alike names (helm-scx-1, helm-sc) -> kept" "$R" test_sc_lookalike
test_mixed_prefix() {
  box a1 helm-sc-b40-1-control-plane helm-sc-b40-1 $((9 * H)); box a2 helm-e2-b40-1-worker helm-sc-b40-1 $((9 * H))
  srun; want_rc 0; want_left "a1 a2"; want_no_rm; want_text "kept helm-sc-b40-1: a container of it is not named helm-sc-*"
}
t "[which] helm-sc cluster with a helm-e2 container (mixed prefixes) -> kept" "$R" test_mixed_prefix
# H4: upgrade-matrix.sh clusters (helm-um-b<build>-<n> from Helm-automation, helm-um-n<build>-<n> from Helm-regression)
# are swept by the same rules – an agent that died in the middle of a matrix run leaves them behind.
test_um_old() {
  box a1 helm-um-b40-1-control-plane helm-um-b40-1 $((7 * H)); box c1 helm-um-n12-2-control-plane helm-um-n12-2 $((8 * H))
  box b1 helm-um-b41-1-control-plane helm-um-b41-1 $((1 * H))
  srun; want_rc 0; want_left "b1"; want_text "removed helm-um-b40-1"; want_text "removed helm-um-n12-2"; want_text "kept helm-um-b41-1 (age 1 h 0 min"
}
t "[normal] helm-um cluster (upgrade matrix, PR build and nightly) 7-8 h old -> removed; 1 h old -> kept" "$R" test_um_old
test_um_lookalike() {
  box a1 helm-umx-1-control-plane helm-umx-1 $((9 * H)); box b1 helm-um-control-plane helm-um $((9 * H))
  srun; want_rc 0; want_left "a1 b1"; want_no_rm
}
t "[which] helm-um look-alike names (helm-umx-1, helm-um) -> kept" "$R" test_um_lookalike

# cluster-features.sh clusters (helm-cf-b<build>-<group>): same rules.
test_cf() {
  box a1 helm-cf-b40-options-control-plane helm-cf-b40-options $((7 * H)); box a2 helm-cf-b40-options-worker helm-cf-b40-options $((7 * H))
  box b1 helm-cf-b41-failures-control-plane helm-cf-b41-failures $((1 * H)); box c1 helm-cfx-1-control-plane helm-cfx-1 $((9 * H))
  srun; want_rc 0; want_left "b1 c1"; want_text "removed helm-cf-b40-options"
}
t "[normal] helm-cf cluster (cluster features) 7 h old -> removed with its worker; 1 h old and look-alike helm-cfx -> kept" "$R" test_cf

# ===================================================================== AGE ===
# Situation: ages right at the limit. Expect: exactly 6 h kept ("older than" 6 h), 6 h + 1 s removed.
test_boundary() {
  box a1 helm-e2-b1-control-plane helm-e2-b1 $((6 * H))
  box b1 helm-e2-b2-control-plane helm-e2-b2 $((6 * H + 1))
  box c1 helm-e2-b3-control-plane helm-e2-b3 $((6 * H - 1))
  srun; want_rc 0; want_left "a1 c1"; want_call "docker rm -f -v b1"
}
t "[age] boundary: exactly 6 h and 6 h - 1 s kept, 6 h + 1 s removed" "$R" test_boundary

# Situation: one node old, one node young in the same cluster (should never happen; e.g. a node re-created).
# Expect: the whole cluster kept – the YOUNGEST node decides.
test_mixed_age() {
  box a1 helm-e2-b40-x-control-plane helm-e2-b40-x $((9 * H))
  box a2 helm-e2-b40-x-worker        helm-e2-b40-x $((1 * H))
  srun; want_rc 0; want_left "a1 a2"; want_no_rm; want_text "kept helm-e2-b40-x (age 1 h 0 min"
}
t "[age] cluster with one old and one young node -> whole cluster kept (youngest node decides)" "$R" test_mixed_age

# Situation: SWEEP_HOURS=10. Expect: an 8 h cluster kept, a 12 h one removed.
test_hours() {
  export SWEEP_HOURS=10
  box a1 helm-e2-b1-control-plane helm-e2-b1 $((8 * H))
  box b1 helm-e2-b2-control-plane helm-e2-b2 $((12 * H))
  srun; want_rc 0; want_left "a1"; want_text "minimum age 10 h"
}
t "[age] SWEEP_HOURS=10 -> 8 h cluster kept, 12 h removed" "SWEEP_HOURS=10 $R" test_hours

# Situation: SWEEP_HOURS that could hit a running build or is nonsense. Expect: nothing removed (not even a 50 h
# cluster), a WARNING, exit 0 (never fails the build).
test_bad_hours() {
  local v
  for v in 0 1 -1 abc 2.5 " 6"; do
    : > "$W/calls.log"; : > "$W/containers"; box a1 helm-e2-b1-control-plane helm-e2-b1 $((50 * H))
    export SWEEP_HOURS="$v"; srun
    [ "$RC" = 0 ] || fail_if "SWEEP_HOURS='$v': exit $RC, expected 0"
    [ "$(left)" = a1 ] || fail_if "SWEEP_HOURS='$v': cluster removed"
    grep -qF "is not a whole number of at least 2" <<<"$OUT" || fail_if "SWEEP_HOURS='$v': no warning"
  done
}
t "[age] SWEEP_HOURS 0, 1, -1, abc, 2.5, ' 6' -> refused: nothing removed, WARNING, exit 0" "SWEEP_HOURS=1 $R" test_bad_hours

# Situation: SWEEP_HOURS=2 (the smallest allowed) and SWEEP_HOURS=06. Expect: accepted as 2 h / 6 h.
test_min_hours() {
  export SWEEP_HOURS=2
  box a1 helm-e2-b1-control-plane helm-e2-b1 $((3 * H))
  srun; want_rc 0; want_left ""
  : > "$W/containers"; box b1 helm-e2-b2-control-plane helm-e2-b2 $((5 * H))
  export SWEEP_HOURS=06; srun; want_left "b1"; want_text "minimum age 6 h"
  export SWEEP_HOURS=""; srun; want_left "b1"; want_text "minimum age 6 h"   # empty (Jenkins param not set) = default 6
}
t "[age] SWEEP_HOURS=2 accepted (3 h cluster removed); 06 and empty read as 6 (5 h cluster kept)" "SWEEP_HOURS=2 $R" test_min_hours

# ================================================================ SAFETY ===
# Situation: an old kind cluster that is NOT ours (someone's dev cluster). Expect: never touched, not even mentioned.
test_other_kind() {
  box a1 dev-control-plane dev $((99 * H))
  box b1 kind-control-plane kind $((99 * H))
  srun; want_rc 0; want_left "a1 b1"; want_no_rm; want_text "nothing to sweep"
}
t "[safety] other people's kind clusters (dev, kind), 99 h old -> never touched" "$R" test_other_kind

# Situation: an old container NAMED helm-e2-… but without kind's label (not a kind node). Expect: never touched.
test_no_label() {
  box a1 helm-e2-b40-something - $((99 * H))
  srun; want_rc 0; want_left "a1"; want_no_rm; want_no_text "WARNING"
  want_call 'docker ps -a --filter label=io.x-k8s.kind.cluster --format {{.ID}} {{.Names}} {{.Label "io.x-k8s.kind.cluster"}}'
}
t "[safety] helm-e2-… container without kind's label, 99 h old -> never touched" "$R" test_no_label

# Situation: cluster label helm-e2-… but a container of it named differently. Expect: kept with a WARNING.
test_odd_name() {
  box a1 helm-e2-b40-x-control-plane helm-e2-b40-x $((9 * H))
  box a2 mine-worker                 helm-e2-b40-x $((9 * H))
  srun; want_rc 0; want_left "a1 a2"; want_no_rm; want_text "WARNING: kept helm-e2-b40-x: a container of it is not named helm-e2-*"
}
t "[safety] helm-e2 cluster with a container not named helm-e2-… -> whole cluster kept, WARNING" "$R" test_odd_name

# Situation: prefix look-alikes: label 'helm-e2' (no dash), 'xhelm-e2-b1', 'HELM-E2-b1'. Expect: none touched.
test_lookalike() {
  box a1 helm-e2-control-plane  helm-e2     $((99 * H))
  box b1 xhelm-e2-b1-control-plane xhelm-e2-b1 $((99 * H))
  box c1 HELM-E2-b1-control-plane  HELM-E2-b1  $((99 * H))
  srun; want_rc 0; want_left "a1 b1 c1"; want_no_rm
}
t "[safety] look-alike names (helm-e2 without dash, xhelm-e2-…, HELM-E2-…) -> never touched" "$R" test_lookalike

# Situation: creation time unreadable / in the future / inspect fails. Expect: kept with a WARNING each, others go on.
test_bad_time() {
  box a1 helm-e2-b1-control-plane helm-e2-b1 "garbage"
  box b1 helm-e2-b2-control-plane helm-e2-b2 "$(date -u -d "@$((NOW + 2 * H))" +%Y-%m-%dT%H:%M:%SZ)"
  box c1 helm-e2-b3-control-plane helm-e2-b3 $((9 * H)); touch "$W/inspect-fails-c1"
  box d1 helm-e2-b4-control-plane helm-e2-b4 $((9 * H))
  srun; want_rc 0; want_left "a1 b1 c1"; want_call "docker rm -f -v d1"
  want_text "WARNING: kept helm-e2-b1: creation time of container helm-e2-b1-control-plane unknown"
  want_text "WARNING: kept helm-e2-b2: container helm-e2-b2-control-plane was created in the future"
  want_text "WARNING: kept helm-e2-b3: creation time of container helm-e2-b3-control-plane unknown"
  want_text "done: 1 removed, 3 kept"
}
t "[safety] creation time garbage / in the future / inspect fails -> those kept with WARNING, the good old one removed" "$R" test_bad_time

# Situation: Docker time without fraction (2026-12-15T05:00:00Z). Expect: understood (removed when old).
test_no_fraction() {
  box a1 helm-e2-b1-control-plane helm-e2-b1 "$(date -u -d "@$((NOW - 7 * H))" +%Y-%m-%dT%H:%M:%SZ)"
  srun; want_rc 0; want_left ""; want_text "age 7 h 0 min"
}
t "[safety] creation time without fractional seconds -> read correctly (7 h, removed)" "$R" test_no_fraction

# Situation: SWEEP_DRY_RUN=1. Expect: says what it would remove, removes nothing.
test_dry() {
  export SWEEP_DRY_RUN=1
  box a1 helm-e2-b1-control-plane helm-e2-b1 $((9 * H))
  srun; want_rc 0; want_left "a1"; want_no_rm; want_text "would remove helm-e2-b1 (age 9 h 0 min, 1 container(s)) – SWEEP_DRY_RUN=1"
}
t "[safety] SWEEP_DRY_RUN=1 -> prints 'would remove', removes nothing" "SWEEP_DRY_RUN=1 $R" test_dry

# ============================================================== FAILURES ===
# Situation: Docker down / ps fails / rm fails. Expect: WARNING, exit 0 (the build is never failed by the sweep).
test_docker_down() { touch "$W/docker-down"; box a1 helm-e2-b1-control-plane helm-e2-b1 $((9 * H))
  srun; want_rc 0; want_left "a1"; want_text "WARNING: Docker is not reachable"; }
t "[failure] Docker not reachable -> WARNING, nothing removed, exit 0" "$R" test_docker_down
test_ps_fails() { touch "$W/ps-fails"; srun; want_rc 0; want_text "WARNING: could not list kind containers"; want_no_text "nothing to sweep"; }
t "[failure] 'docker ps' fails -> WARNING (not 'nothing to sweep'), exit 0" "$R" test_ps_fails
test_rm_fails() { touch "$W/rm-fails"; box a1 helm-e2-b1-control-plane helm-e2-b1 $((9 * H)); box b1 helm-e2-b2-control-plane helm-e2-b2 $((9 * H))
  srun; want_rc 0; want_text "WARNING: could not remove helm-e2-b1"; want_text "WARNING: could not remove helm-e2-b2"; want_text "done: 0 removed, 2 kept"; }
t "[failure] 'docker rm' fails -> WARNING per cluster, goes on with the next, exit 0" "$R" test_rm_fails

# Situation: a docker call hangs. Expect: stopped after SWEEP_CALL_TIMEOUT, WARNING, exit 0 within a few seconds.
test_hang() {
  printf '#!/usr/bin/env bash\nexec sleep 30\n' > "$W/docker"; export SWEEP_CALL_TIMEOUT=1
  local s=$SECONDS; srun; want_rc 0; want_text "WARNING: Docker is not reachable"
  [ $((SECONDS - s)) -le 5 ] || fail_if "took $((SECONDS - s)) s – the docker call was not stopped"
}
t "[failure] docker hangs -> stopped after SWEEP_CALL_TIMEOUT, WARNING, exit 0" "SWEEP_CALL_TIMEOUT=1 $R" test_hang

# ================================================================== USAGE ===
test_usage() { box a1 helm-e2-b1-control-plane helm-e2-b1 $((9 * H)); srun --all; want_rc 2; want_text "usage:"; want_left "a1"; }
t "[usage] any argument -> usage, exit 2, nothing removed" "$R --all" test_usage

# ================================================================= SUMMARY ===
echo
echo "Sweep-kind tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
