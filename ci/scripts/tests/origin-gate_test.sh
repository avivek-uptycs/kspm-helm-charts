#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/origin-gate.sh (review finding C1): may this build's chart code run on a real cluster?
# Each test writes a ci-results/chart-under-test.txt exactly as ci/scripts/use-chart-branch.sh writes it, then runs the
# gate for fresh-install / upgrade. Allowed = exit 0 and NO refused file; refused = exit 3, the reason file and line.
#
# Run (repo root; bash + sed only, ~2 s):   ci/scripts/tests/origin-gate_test.sh ["part of a test name"]
# RUN_SCRIPT = a copy of origin-gate.sh to test instead (origin-gate_breaks.sh)
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/origin-gate.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
GATE=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/origin-gate.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-origin-gate.sh}")
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

# summary <kind> <what> <origin line>: what use-chart-branch.sh writes (kind pr|branch)
summary() {
  mkdir -p "$T/ci-results"
  {
    echo "Testing charts from: https://github.com/uptycslabs/kspm-helm-charts.git"
    if [ "$1" = pr ]; then echo "  PR:      #$2 (refs/pull/$2/head) @ 0123456789abcdef0123456789abcdef01234567  \"subject\""
    else                   echo "  branch:  $2 @ 0123456789abcdef0123456789abcdef01234567  \"subject\""; fi
    echo "  main:    89abcdef0123456789abcdef0123456789abcdef"
    [ -z "$3" ] || echo "  origin:  $3"
    echo "  tests, snapshots, profiles: helm-automation @ abc1234"
  } > "$T/ci-results/chart-under-test.txt"
}
gate() { OUT=$(cd "$T" && env -u CHART_BRANCH ${CB:+CHART_BRANCH=$CB} "$GATE" "$@" 2>&1); RC=$?; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_allowed() { want_rc 0; want_text "ALLOWED: $1"; [ ! -e "$T/ci-results/$1-refused.txt" ] || ERR+="  - allowed, but $1-refused.txt was written"$'\n'; }
want_refused() {  # want_refused <step> <text in the reason>
  want_rc 3; want_text "REFUSED: $1 refused: "; want_text "$2"
  if [ -f "$T/ci-results/$1-refused.txt" ]; then
    grep -qF -- "$2" "$T/ci-results/$1-refused.txt" || ERR+="  - $1-refused.txt should contain: $2"$'\n'
    [ "$(wc -l < "$T/ci-results/$1-refused.txt")" = 1 ] || ERR+="  - $1-refused.txt must be exactly one line"$'\n'
  else ERR+="  - refused, but no ci-results/$1-refused.txt (the report could not show the reason)"$'\n'; fi
}

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; CB=""; rm -rf "$T/ci-results"
  "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
       echo "  Output:"; sed 's/^/    | /' <<<"$OUT"; fi
}
UP="upstream (the PR's branch is in uptycslabs/kspm-helm-charts)"
FORK="fork (the PR's branch is in someone/kspm-helm-charts)"

# ---------------------------------------------------------------- allowed
t_own()      { gate fresh-install; want_allowed fresh-install; want_text "no CHART_BRANCH"; gate upgrade; want_allowed upgrade; }
t "[allowed] no CHART_BRANCH (helm-automation's own charts) -> both steps allowed, even without a summary file" \
  "ci/scripts/origin-gate.sh upgrade" t_own
t_up_pr()    { CB=pr/61; summary pr 61 "$UP"; gate upgrade; want_allowed upgrade; want_text "pr/61 is proven to come from uptycslabs"; gate fresh-install; want_allowed fresh-install; }
t "[allowed] pr/61 with 'origin: upstream' for #61 -> allowed" "CHART_BRANCH=pr/61 ci/scripts/origin-gate.sh upgrade" t_up_pr
t_up_br()    { CB=feature/x.y_1; summary branch feature/x.y_1 "upstream (branch of uptycslabs/kspm-helm-charts)"; gate fresh-install; want_allowed fresh-install; }
t "[allowed] uptycslabs branch with / . _ in its name -> allowed" "CHART_BRANCH=feature/x.y_1 ci/scripts/origin-gate.sh fresh-install" t_up_br

# ---------------------------------------------------------------- refused
t_fork()     { CB=pr/70; summary pr 70 "$FORK"; gate upgrade; want_refused upgrade "pr/70 is not proven to come from uptycslabs"; want_text "someone/kspm-helm-charts"; }
t "[refused] fork PR (origin: fork) -> upgrade refused, reason names the fork" "CHART_BRANCH=pr/70 (fork) ci/scripts/origin-gate.sh upgrade" t_fork
t_fork_fi()  { CB=pr/70; summary pr 70 "$FORK"; gate fresh-install; want_refused fresh-install "not proven"; }
t "[refused] fork PR -> fresh-install refused" "CHART_BRANCH=pr/70 (fork) ci/scripts/origin-gate.sh fresh-install" t_fork_fi
t_api()      { CB=pr/71; summary pr 71 "fork (GitHub API did not answer – cannot prove the PR's branch is in uptycslabs/kspm-helm-charts)"; gate upgrade; want_refused upgrade "GitHub API did not answer"; }
t "[refused] GitHub API down (use-chart-branch fell back to fork) -> refused (fail closed)" "origin: fork (API down)" t_api
t_nofile()   { CB=pr/61; gate upgrade; want_refused upgrade "Chart branch stage did not finish"; }
t "[refused] no chart-under-test.txt (Chart branch stage failed) -> refused" "CHART_BRANCH=pr/61, no ci-results/" t_nofile
t_noline()   { CB=pr/61; summary pr 61 ""; gate upgrade; want_refused upgrade "has no origin line"; }
t "[refused] summary without an origin line (older use-chart-branch) -> refused" "summary without origin:" t_noline
t_other_pr() { CB=pr/61; summary pr 610 "$UP"; gate upgrade; want_refused upgrade "is not about pr/61"; summary pr 6 "$UP"; gate upgrade; want_refused upgrade "is not about pr/61"; }
t "[refused] summary of ANOTHER PR (#610, #6 for pr/61) -> refused" "summary #610 for CHART_BRANCH=pr/61" t_other_pr
t_other_br() { CB=feature; summary branch feature-2 "upstream (branch of uptycslabs/kspm-helm-charts)"; gate fresh-install; want_refused fresh-install "is not about branch feature"; }
t "[refused] summary of another branch (feature-2 for feature) -> refused" "summary branch feature-2" t_other_br
t_pr_as_br() { CB=pr/61; summary branch pr/61 "upstream (branch of uptycslabs/kspm-helm-charts)"; gate upgrade; want_refused upgrade "is not about pr/61"; }
t "[refused] pr/61 but the summary is of a BRANCH named pr/61 -> refused" "summary branch pr/61" t_pr_as_br
t_odd()      { CB=pr/61; summary pr 61 "upstreamish (x)"; gate upgrade; want_refused upgrade "unexpected origin line"; }
t "[refused] unknown origin word (upstreamish) -> refused" "origin: upstreamish" t_odd
t_two()      { CB=pr/61; summary pr 61 "$UP"; echo "  origin:  fork (second line)" >> "$T/ci-results/chart-under-test.txt"; gate upgrade; want_refused upgrade "unexpected origin line"; }
t "[refused] two origin lines (upstream + fork) -> refused, never the first one wins" "two origin: lines" t_two
t_noparen()  { CB=pr/61; summary pr 61 "upstream"; gate upgrade; want_refused upgrade "no origin line"; }
t "[refused] 'origin:  upstream' without its reason (not what use-chart-branch writes) -> refused" "origin: upstream (no reason)" t_noparen
t_indent()   { CB=pr/61; summary pr 61 "$UP"; sed -i 's/^  origin:/origin:/' "$T/ci-results/chart-under-test.txt"; gate upgrade; want_refused upgrade "no origin line"; }
t "[refused] origin line not in use-chart-branch's format (no indent) -> refused" "origin: at column 0" t_indent
t_unread()   { CB=pr/61; summary pr 61 "$UP"; chmod 000 "$T/ci-results/chart-under-test.txt"
               if [ -r "$T/ci-results/chart-under-test.txt" ]; then chmod 644 "$T/ci-results/chart-under-test.txt"; return; fi   # root: cannot test
               gate upgrade; chmod 644 "$T/ci-results/chart-under-test.txt"; want_refused upgrade "cannot be read"; }
t "[refused] unreadable summary -> refused" "chmod 000 chart-under-test.txt" t_unread
t_resdir()   { CB=pr/61; mkdir -p "$T/other"; summary pr 61 "$UP"; mv "$T/ci-results/chart-under-test.txt" "$T/other/"
               OUT=$(cd "$T" && CHART_BRANCH=pr/61 RESULTS_DIR=other "$GATE" upgrade 2>&1); RC=$?; want_allowed upgrade
               rm "$T/other/chart-under-test.txt"; OUT=$(cd "$T" && CHART_BRANCH=pr/61 RESULTS_DIR=other "$GATE" upgrade 2>&1); RC=$?; want_rc 3
               [ -f "$T/other/upgrade-refused.txt" ] || ERR+="  - RESULTS_DIR=other: reason file not in other/"$'\n'; }
t "[edge] RESULTS_DIR is honoured (summary read from it, reason written to it)" "RESULTS_DIR=other" t_resdir

# ---------------------------------------------------------------- contract
# The summaries above are hand-written copies of what ci/scripts/use-chart-branch.sh prints. If that script changes its
# format, the gate would refuse every PR (fail closed, but the feature silently dies) – so pin the three lines here.
t_contract() {
  local u="$REPO/ci/scripts/use-chart-branch.sh"
  grep -qF 'echo "  origin:  $ORIGIN ($WHY)"' "$u" || ERR+="  - use-chart-branch.sh no longer prints '  origin:  <origin> (<why>)'"$'\n'
  grep -qF 'echo "  PR:      #$PR ($SRCREF) @ $SHA' "$u" || ERR+="  - use-chart-branch.sh no longer prints '  PR:      #<N> (...) @ <sha>'"$'\n'
  grep -qF 'echo "  branch:  $BRANCH @ $SHA' "$u" || ERR+="  - use-chart-branch.sh no longer prints '  branch:  <branch> @ <sha>'"$'\n'
  grep -qE 'ORIGIN=(upstream|fork)' "$u" || ERR+="  - use-chart-branch.sh no longer sets ORIGIN=upstream|fork"$'\n'
  [ -z "$(grep -oE 'ORIGIN=[a-z]+' "$u" | sort -u | grep -vxE 'ORIGIN=(upstream|fork)')" ] || ERR+="  - use-chart-branch.sh sets an ORIGIN other than upstream|fork"$'\n'
}
t "[contract] use-chart-branch.sh still prints the PR / branch / origin lines the gate reads" \
  "grep -n 'origin:\|PR:  \|branch:' ci/scripts/use-chart-branch.sh" t_contract

# ---------------------------------------------------------------- H4: upgrade-matrix (kind on the agent, like fresh-install)
t_um() {
  gate upgrade-matrix; want_allowed upgrade-matrix; want_text "no CHART_BRANCH"
  CB=pr/61; summary pr 61 "$UP"; gate upgrade-matrix; want_allowed upgrade-matrix
  CB=pr/70; summary pr 70 "$FORK"; gate upgrade-matrix; want_refused upgrade-matrix "not proven"
}
t "[upgrade-matrix] own charts + uptycslabs PR allowed, fork PR refused (reason file upgrade-matrix-refused.txt)" \
  "CHART_BRANCH=pr/70 (fork) ci/scripts/origin-gate.sh upgrade-matrix" t_um

# ---------------------------------------------------------------- cluster-features (customer options, kind on the agent)
t_cf() {
  gate cluster-features; want_allowed cluster-features; want_text "no CHART_BRANCH"
  CB=pr/61; summary pr 61 "$UP"; gate cluster-features; want_allowed cluster-features
  CB=pr/70; summary pr 70 "$FORK"; gate cluster-features; want_refused cluster-features "not proven"
}
t "[cluster-features] own charts + uptycslabs PR allowed, fork PR refused (reason file cluster-features-refused.txt)" \
  "CHART_BRANCH=pr/70 (fork) ci/scripts/origin-gate.sh cluster-features" t_cf

# ---------------------------------------------------------------- usage
t_usage() {
  gate; want_rc 2; gate cluster; want_rc 2; gate check; want_rc 2; gate fresh-install upgrade; want_rc 2; gate ""; want_rc 2
  [ ! -d "$T/ci-results" ] || ERR+="  - a usage error must write nothing"$'\n'
}
t "[usage] no step, unknown step (cluster, check), two steps, empty -> exit 2, nothing written" "ci/scripts/origin-gate.sh check" t_usage

echo
echo "origin-gate tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
