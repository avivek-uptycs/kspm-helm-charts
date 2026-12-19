#!/usr/bin/env bash
# =============================================================================
# nightly.sh – Phase F (test plan F, "nightly + which commit broke it"): every night, test the LATEST uptycslabs main
# with OUR suite (the committed helm-automation: tests, snapshots, profiles, catalog), and for every check that is red
# say WHY – and, when a PR on main caused it, WHICH PR.
#
#   1. Tonight's main T (MAIN_REF) and the main helm-automation already has merged, B = merge-base(HEAD, T)
#      (= the last main our suite was brought up to date with: by piece 9 or by hand).
#   2. Runs the checks (CHECKS, default: lint unit snapshots schemas catalog coverage – the same ci/scripts/pr-checks.sh
#      stages as every build, coverage gate on, mutation off) on main's charts at T, in a git worktree of HEAD
#      (.cache/nightly/wt: main's chart code, OUR charts/<chart>/tests/ and .helmignore – like use-chart-branch.sh).
#      The workspace itself is never changed.
#   3. Every red check is classified (each answer is checked, never assumed):
#        INFRA      the check could not run at all (exit code not 0/1: tool error, timeout, missing chart) – tonight AND
#                   on the suite's own main B – no bisect. If it runs on B, a PR on main made it unable to run (e.g. a
#                   chart that no longer renders: coverage cannot measure it) -> bisected like BROKEN, "cannot run"
#                   counting as red.
#        FLAKY      red at T, green when run again at T – no bisect (yellow).
#        SUITE      red at T and ALSO red on B (or T == B): our own suite fails on the main it was made for – a problem
#                   in helm-automation (tests / catalog / tool), not a PR on main (red).
#        BROKEN     green on B, red on T: a PR merged into main after B broke it. Bisect (below) names it (red).
#        BEHIND     the same, for snapshots / catalog: main's output changed / a PR is not in the catalog yet – the suite
#                   is behind main, expected until piece 9 (Helm-add-to-suite) adds PR #N (yellow, not a bug).
#        INCOMPLETE BROKEN/BEHIND but the culprit was not found: a probe could not run, or MAX_PROBES was reached (red).
#   4. Bisect: binary search over main's FIRST-PARENT history B..T (ci/DECISIONS.md #6: merge commits, so each step is
#      one merged PR), running only the red check, at most MAX_PROBES runs. The answer is a pair seen in this run: the
#      culprit commit RED and the commit before it (first parent, or B) GREEN – never a guess. PR number from the merge
#      subject "Merge pull request #N …" or a squash subject "… (#N)"; otherwise "commit <sha> (no PR number)".
#      If main was broken, fixed and broken again between B and T, bisect names ONE green->red step (still a real one).
#
# Usage (repo root = a checkout of helm-automation, inside the CI tool image; needs git, tar, jq):
#   git fetch https://github.com/uptycslabs/kspm-helm-charts.git +refs/heads/main:refs/nightly/main
#   ci/scripts/nightly.sh run
# Env: MAIN_REF    (refs/nightly/main) tonight's main, already fetched – this script never fetches
#      CHECKS      ("lint unit snapshots schemas catalog coverage") any of: lint unit snapshots schemas catalog coverage
#      MAX_PROBES  (10) most bisect runs per red check (1-99; 10 covers ~1000 merged PRs since B)
#      OUT         (ci-results/nightly) results: summary.txt, result.txt (GREEN|YELLOW|RED), result.json,
#                  slack.json (only when not GREEN, for ci/scripts/slack-send.sh), runs/<sha>-<check>-<n>.log
#      BUILD_URL   (optional) put into the Slack message
#      CHECK_CMD   tests only: replaces "ci/scripts/pr-checks.sh" (gets the stage name; runs in the worktree)
# Each check run gets: RESULTS_DIR (its own folder), MAIN_REF=refs/nightly/probe (= the main commit under test, for the
#   catalog check), COVERAGE_GATE=1, MUTATION=off, SCHEMA_CACHE=<repo>/.cache/kubeconform.
# Exit codes: 0 = GREEN (every check passed) · 3 = YELLOW (only FLAKY / BEHIND) · 1 = RED (INFRA / SUITE / BROKEN /
#             INCOMPLETE) · 2 = usage error / main not found / no common history (nothing tested).
# Uses only local git: no network, no credentials. Runs main's merged chart code (as every Helm-automation build does).
# =============================================================================
set -uo pipefail

die2() { echo "ERROR: $*" >&2; exit 2; }
g() { git -c safe.directory='*' "$@"; }
ALLOWED=" lint unit snapshots schemas catalog coverage "

[ "${1:-}" = run ] && [ $# = 1 ] || die2 "usage: ci/scripts/nightly.sh run   (see the header for the environment)"
[ -f ci/scripts/pr-checks.sh ] && g rev-parse --git-dir > /dev/null 2>&1 || die2 "run from the repo root (a git checkout of helm-automation)"
ROOT=$(pwd)
MAIN_REF=${MAIN_REF:-refs/nightly/main}
CHECKS=${CHECKS:-lint unit snapshots schemas catalog coverage}
MAX_PROBES=${MAX_PROBES:-10}
OUT=${OUT:-ci-results/nightly}; case "$OUT" in /*) ;; *) OUT="$ROOT/$OUT" ;; esac
CHECK_CMD=${CHECK_CMD:-ci/scripts/pr-checks.sh}
WT="$ROOT/.cache/nightly/wt"

[[ "$MAX_PROBES" =~ ^[1-9][0-9]?$ ]] || die2 "MAX_PROBES must be 1-99, got '$MAX_PROBES'"
read -ra CHECK_LIST <<<"$CHECKS"
[ "${#CHECK_LIST[@]}" -gt 0 ] || die2 "CHECKS is empty"
for c in "${CHECK_LIST[@]}"; do [[ "$ALLOWED" == *" $c "* ]] || die2 "unknown check '$c' (allowed:$ALLOWED)"; done

T=$(g rev-parse --verify -q "$MAIN_REF^{commit}") || die2 "main not found at '$MAIN_REF' – fetch it first (see Usage)"
SUITE=$(g rev-parse --verify -q HEAD) || die2 "no HEAD commit"
B=$(g merge-base HEAD "$T") || die2 "helm-automation (HEAD) and main ($MAIN_REF) have no common history"
mapfile -t CHARTS < <(g ls-tree --name-only "$SUITE" charts/ | sed 's#^charts/##' | while read -r c; do
  g cat-file -e "$SUITE:charts/$c/Chart.yaml" 2>/dev/null && echo "$c"; done)
[ "${#CHARTS[@]}" -gt 0 ] || die2 "no charts/<chart>/Chart.yaml in HEAD"

rm -rf "$OUT"; mkdir -p "$OUT/runs" || die2 "cannot write $OUT"
cleanup() {
  g worktree remove --force "$WT" > /dev/null 2>&1; rm -rf "$WT"; g worktree prune > /dev/null 2>&1
  g update-ref -d refs/nightly/probe > /dev/null 2>&1
  return 0
}
trap cleanup EXIT
cleanup
mkdir -p "$(dirname "$WT")"
g worktree add -q --detach "$WT" "$SUITE" > /dev/null 2>&1 || die2 "cannot create the worktree $WT"

short() { g rev-parse --short=7 "$1"; }
subject() { g log -1 --format=%s "$1"; }
# who <sha>: "PR #N" from a merge / squash subject, else "commit <short> (no PR number)"
who() {
  local s; s=$(subject "$1")
  if [[ "$s" =~ ^Merge\ pull\ request\ \#([0-9]+) ]]; then echo "PR #${BASH_REMATCH[1]}"
  elif [[ "$s" =~ \(\#([0-9]+)\)$ ]]; then echo "PR #${BASH_REMATCH[1]}"
  else echo "commit $(short "$1") (no PR number)"; fi
}

# set_charts <sha>: main's chart code at <sha> into the worktree; our tests/ and .helmignore stay. 1 = a chart is missing.
set_charts() {
  local sha=$1 c
  for c in "${CHARTS[@]}"; do
    g cat-file -e "$sha:charts/$c/Chart.yaml" 2>/dev/null || return 1
    find "$WT/charts/$c" -mindepth 1 -maxdepth 1 ! -name tests ! -name .helmignore -exec rm -rf {} + || return 1
    g archive "$sha" -- "charts/$c" ":(exclude)charts/$c/tests" ":(exclude)charts/$c/.helmignore" | tar -x -C "$WT" || return 1
  done
}

R=""
declare -A RES=()    # "<sha> <check>" -> pass | fail | error  (first run only; reruns are not cached)
RUNS=0
# run_check <sha> <check> [fresh]: sets R = pass | fail | error. Never call it in $( ): the cache and RUNS must survive.
run_check() {
  local sha=$1 c=$2 key="$1 $2" rc log
  if [ -z "${3:-}" ] && [ -n "${RES[$key]:-}" ]; then R=${RES[$key]}; return; fi
  RUNS=$((RUNS + 1)); log="$OUT/runs/$(short "$sha")-$c-$RUNS"
  if ! set_charts "$sha" > "$log.log" 2>&1; then
    echo "main's charts at $(short "$sha") could not be put in place (chart missing?)" >> "$log.log"; rc=2
  else
    g update-ref refs/nightly/probe "$sha"
    ( cd "$WT" && env RESULTS_DIR="$log" MAIN_REF=refs/nightly/probe COVERAGE_GATE=1 MUTATION=off \
        SCHEMA_CACHE="$ROOT/.cache/kubeconform" $CHECK_CMD "$c" ) >> "$log.log" 2>&1
    rc=$?
  fi
  case "$rc" in 0) R=pass ;; 1) R=fail ;; *) R=error ;; esac
  echo "  run $RUNS: $c at $(short "$sha") -> $R (exit $rc)" >&2
  [ -z "${3:-}" ] && RES[$key]=$R
  return 0
}

echo "== nightly: main $(short "$T") ($(subject "$T")) · helm-automation $(short "$SUITE") · suite up to date with main $(short "$B")" >&2
[ "$B" = "$T" ] && echo "   main has nothing newer than what helm-automation merged" >&2 \
  || echo "   $(g rev-list --first-parent --count "$B..$T") merge(s) on main since then" >&2

declare -A STATUS=() DETAIL=() CULPRIT=() GOOD=() WHO=() PROBES=()
for c in "${CHECK_LIST[@]}"; do
  run_check "$T" "$c"; PROBES[$c]=0; ERRRED=""
  case "$R" in
    pass)  STATUS[$c]=PASS; continue ;;
    error) # cannot run tonight: main's fault (a chart that no longer renders) or ours? Ask the suite's own main.
           if [ "$B" != "$T" ]; then run_check "$B" "$c"; fi
           if [ "$B" = "$T" ] || [ "$R" != pass ]; then
             STATUS[$c]=INFRA; DETAIL[$c]="could not run at main $(short "$T") nor on the suite's main (tool / setup error – see runs/*-$c-*.log), not bisected"; continue
           fi
           ERRRED=1 ;;   # runs on B, cannot run on T: a PR on main caused it -> bisect, "cannot run" counts as red
  esac
  if [ -z "$ERRRED" ]; then
  run_check "$T" "$c" fresh
  if [ "$R" = pass ]; then STATUS[$c]=FLAKY; DETAIL[$c]="red, then green when run again at main $(short "$T") – not bisected"; continue; fi
  if [ "$R" = error ]; then STATUS[$c]=INFRA; DETAIL[$c]="red, then could not run when repeated at $(short "$T") – not bisected"; continue; fi
  if [ "$B" = "$T" ]; then STATUS[$c]=SUITE; DETAIL[$c]="red, and main has nothing newer than helm-automation: our suite itself fails"; continue; fi
  run_check "$B" "$c"
  case "$R" in
    fail)  STATUS[$c]=SUITE; DETAIL[$c]="red on main $(short "$T") AND on $(short "$B") (the main helm-automation already has): a problem in our suite, not a PR on main"; continue ;;
    error) STATUS[$c]=INCOMPLETE; DETAIL[$c]="red at $(short "$T"), but could not run at $(short "$B") to compare – culprit not searched"; continue ;;
  esac
  fi
  # bisect: L[0..n-1] = first-parent merges after B, oldest first; L[n-1] = T (red), B (green)
  mapfile -t L < <(g rev-list --first-parent --reverse "$B..$T")
  lo=-1; hi=$((${#L[@]} - 1)); n=0; stop=""
  while [ $((hi - lo)) -gt 1 ]; do
    if [ "$n" -ge "$MAX_PROBES" ]; then stop="MAX_PROBES ($MAX_PROBES) reached"; break; fi
    mid=$(((lo + hi) / 2)); n=$((n + 1))
    run_check "${L[$mid]}" "$c"
    case "$R" in
      pass) lo=$mid ;; fail) hi=$mid ;;
      *) if [ -n "$ERRRED" ]; then hi=$mid; else stop="could not run at $(short "${L[$mid]}")"; break; fi ;;
    esac
  done
  PROBES[$c]=$n
  good=$([ "$lo" = -1 ] && echo "$B" || echo "${L[$lo]}")
  if [ -n "$stop" ]; then
    STATUS[$c]=INCOMPLETE
    DETAIL[$c]="green on $(short "$B"), red on $(short "$T"); culprit between $(short "$good") (green) and $(short "${L[$hi]}") (red) – $stop"
    continue
  fi
  CULPRIT[$c]=${L[$hi]}; GOOD[$c]=$good; WHO[$c]=$(who "${L[$hi]}")
  if [ "$c" = snapshots ] || [ "$c" = catalog ]; then
    STATUS[$c]=BEHIND
    DETAIL[$c]="${WHO[$c]} ($(subject "${L[$hi]}")) – main $(short "${L[$hi]}") red, $(short "$good") before it green: the suite is behind main – add ${WHO[$c]} to the suite (Helm-add-to-suite)"
  else
    STATUS[$c]=BROKEN
    DETAIL[$c]="${WHO[$c]} ($(subject "${L[$hi]}")) – main $(short "${L[$hi]}") red, $(short "$good") before it green"
  fi
  [ -n "$ERRRED" ] && DETAIL[$c]="${DETAIL[$c]} (red = the check cannot run at all, e.g. a chart no longer renders)"
done

# ---- result
RESULT=GREEN
for c in "${CHECK_LIST[@]}"; do
  case "${STATUS[$c]}" in
    INFRA|SUITE|BROKEN|INCOMPLETE) RESULT=RED ;;
    FLAKY|BEHIND) [ "$RESULT" = GREEN ] && RESULT=YELLOW ;;
  esac
done

{
  echo "Helm nightly: $RESULT"
  echo "main $(short "$T") ($(subject "$T")) · helm-automation $(short "$SUITE") · suite up to date with main $(short "$B")"
  for c in "${CHECK_LIST[@]}"; do
    printf '%-10s %-10s %s\n' "$c" "${STATUS[$c]}" "${DETAIL[$c]:-}"
  done
  echo "($RUNS check run(s); logs in runs/)"
} > "$OUT/summary.txt"
echo "$RESULT" > "$OUT/result.txt"

{
  for c in "${CHECK_LIST[@]}"; do
    jq -n --arg check "$c" --arg status "${STATUS[$c]}" --arg detail "${DETAIL[$c]:-}" --arg culprit "${CULPRIT[$c]:-}" \
      --arg who "${WHO[$c]:-}" --arg last_green "${GOOD[$c]:-}" --argjson probes "${PROBES[$c]:-0}" \
      '{check: $check, status: $status, detail: $detail, culprit: $culprit, who: $who, last_green: $last_green, probes: $probes}'
  done
} | jq -s --arg r "$RESULT" --arg main "$T" --arg base "$B" --arg suite "$SUITE" --argjson runs "$RUNS" \
  '{schema: 1, result: $r, main: $main, base: $base, suite: $suite, runs: $runs, checks: .}' > "$OUT/result.json" \
  || die2 "could not write result.json"

if [ "$RESULT" != GREEN ]; then
  head="Helm nightly: *$RESULT*${BUILD_URL:+ – $BUILD_URL}"
  body=$(awk 'NR > 1 && $2 != "PASS"' "$OUT/summary.txt" | cut -c1-2800)
  text="$head"$'\n```\n'"$body"$'\n```'
  jq -n --arg t "${text:0:3000}" '{text: $t}' > "$OUT/slack.json" || die2 "could not write slack.json"
fi

cat "$OUT/summary.txt"
case "$RESULT" in GREEN) exit 0 ;; YELLOW) exit 3 ;; *) exit 1 ;; esac
