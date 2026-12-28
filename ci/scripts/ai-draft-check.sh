#!/usr/bin/env bash
# =============================================================================
# ai-draft-check.sh – piece 7 (ci/ai/README.md): Jenkins checks the AI drafts the scheduled Claude cloud agent pushed to
# our fork as branches claude/ai-tests-pr-<N>. The agent wrote spec + tests by hand (no tool runs in the cloud), and it
# ran the guard in its own session (not proof). Here, in the CI tool image, with no credentials:
#
#   1. fetch the draft branch from the fork (FORK_URL, public, no login)
#   2. SUPERSEDED when helm-automation already has ci/specs/pr-<N>.yaml or ci/generated/pr-<N>/ (QA committed them)
#   3. the draft's parent must be a commit of helm-automation (its history) – else REJECTED
#   4. OUR guard (this checkout's ci/scripts/ai-draft-guard.sh, never the draft's) with BASE_REF = the draft's parent
#      – REJECTED with every reason
#   5. a work copy of helm-automation (a throwaway local clone: use-chart-branch.sh / pr-prove.sh need a real .git
#      folder, a git worktree has a .git file) + ONLY the files the draft commit adds (the guard allowed just the
#      spec and ci/generated/pr-<N>/*.yaml)
#   6. Chart branch: use-chart-branch.sh <CHART_REPO> pr/<N> (conflict with main = CONFLICT, the developer must update)
#   7. Spec: pr-checks.sh spec (check-spec + "charts: = the charts the PR changes"), SPEC_FILE = the draft's spec
#   8. Validate: pr-prove.sh validate – the validator on main vs the PR with the draft's spec + tests
#   9. Cases: find-cases.sh lists the PR's cases again (main vs the PR, rendered here – never the list the agent was
#      given, never the agent's word), check-cases.sh: every case needs a test the validator accepted, or a reason
#      under untested_cases. The list cannot be made (too slow, unstable, error) = "cases NOT CHECKED": never READY
#  10. Flaky: flaky-check.sh – every draft test gives the same answer in 3 runs + with the full suite
#  11. Cluster tests (ci/cluster-cases/pr-<N>/*.yaml, only when the draft has some): the format is checked here. They RUN
#      after this script, on the Jenkins machine itself (kind needs Docker, this container has none): ai-draft-cluster.sh,
#      on temporary clusters; "finish" then adds the result. Until then such a draft is at most GAPS "NOT RUN yet" – a run
#      that dies in between is never READY. PROVED = fails on main, passes on the PR. PR from a fork: never run, GAPS.
#      (9 + 10 run whenever spec and validator could run, so QA sees every problem at once)
#
# Verdict per draft (exit code of `check`):
#   READY 0 (spec OK + validator PASS + every case tested + nothing flaky: ready for QA review) · SUPERSEDED 0 ·
#   GAPS 3 (validator gaps / cannot prove / a case without a test / cases not checked) · CONFLICT 3 (PR conflicts with
#   main) · BROKEN 1 (spec rejected, a test rejected or flaky, a question case skipped, an unknown case ID) ·
#   REJECTED 1 (guard / parent) · ERROR 2 (could not check: fetch, tool error) – an ERROR is not remembered, so the next run tries again.
# A warning is added when the PR has moved on since the draft (the draft's pr_head is not the commit checked).
#
# Usage (repo root = the job's checkout of helm-automation, in the CI tool image):
#   ci/scripts/ai-draft-check.sh check <N> [<sha>]  check the draft for PR <N> now (also when checked before); <sha> =
#                                                  the commit the watcher saw (a warning if the branch moved since)
#   ci/scripts/ai-draft-check.sh auto        check every draft branch whose commit was not checked yet (MAX_DRAFTS)
#   ci/scripts/ai-draft-check.sh new <N>     Helm-AI-draft-check while it waits for the agent: "DRAFT <N> <sha>" (there
#                                            now, and taken by this run) | "NONE <N>" (not pushed yet) | "HANDLED <N> <sha>"
#                                            (another run checks or checked it)
#   ci/scripts/ai-draft-check.sh finish      after ai-draft-cluster.sh: add the cluster results, write all results again
#   ci/scripts/ai-draft-check.sh due         Helm-PR-watch: print "DRAFT <N> <sha>" for draft commits not started yet
#   ci/scripts/ai-draft-check.sh mark <N> <sha>   Helm-PR-watch: remember that a check was started for that commit
# Exit of a check / auto run: the worst verdict – 2 ERROR > 1 BROKEN / REJECTED > 3 GAPS / CONFLICT > 0; nothing new = 0.
# due / mark: 0 ok · 2 the fork cannot be listed / bad arguments.
#
# Output in $RESULTS_DIR/ai-draft-check/ (default ci-results): pr-<N>/ (guard.log, chart-branch.log, spec.log,
# validate.log, chart-under-test.txt, draft/ (the AI's files, for draft-page.sh), validate/, cases/ (cases.json, cases-report.*), flaky/), summary.txt (one line per draft; last line "AI DRAFT CHECK: …"),
# slack.json (only when at least one draft was checked – the job sends it), approval.txt ("<N> <draft commit> <verdict>"
# for each READY / GAPS draft: the job asks for approval), all-ask-approval (exists when every checked draft is in
# approval.txt: the approval message says it all, slack.json is not needed), verdicts.txt ("<N> <draft commit> <verdict>"
# for every checked draft: read by draft-learn.sh). State: $STATE (default
# .cache/ai-draft-check/checked.txt: "<N> <draft commit> <verdict> <date>"), shared by runs that run at the same time (the
# jobs keep it outside the workspace). "CHECKING <epoch>" = a run works on it now; older than 4 h = that run died, so the
# draft counts as new. The watcher's memory of started checks: $STARTED (default .cache/pr-watch/ai-drafts-started.txt).
# Env: FORK_URL (default https://github.com/avivek-uptycs/kspm-helm-charts.git) · CHART_REPO (default
# https://github.com/uptycslabs/kspm-helm-charts.git) · MAX_DRAFTS (1-20, default 5) · BUILD_URL (Slack) ·
# CASES_TIMEOUT (s for making the case list, default 900) ·
# GUARD / USE_BRANCH / PR_CHECKS / PROVE / FIND_TOOL / CASES_TOOL / FLAKY_TOOL (the tools; tests point them at stand-ins).
# =============================================================================
set -uo pipefail
REPO=$(pwd)
g() { git -c safe.directory='*' "$@"; }
die() { echo "ERROR: $*" >&2; exit 2; }

FORK_URL=${FORK_URL:-https://github.com/avivek-uptycs/kspm-helm-charts.git}
# where QA reviews a draft (the agent opens no PR): the GitHub compare page of the fork, only for a github.com fork URL
FORK_WEB=""; [[ "$FORK_URL" =~ ^https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)$ ]] && FORK_WEB="https://github.com/${BASH_REMATCH[1]%.git}"
CHART_REPO=${CHART_REPO:-https://github.com/uptycslabs/kspm-helm-charts.git}
MAX_DRAFTS=${MAX_DRAFTS:-5}
RD=${RESULTS_DIR:-ci-results}
case $RD in /*) ;; *) RD=$REPO/$RD ;; esac
OUT=$RD/ai-draft-check
STATE=${STATE:-.cache/ai-draft-check/checked.txt}
case $STATE in /*) ;; *) STATE=$REPO/$STATE ;; esac
GUARD=${GUARD:-$REPO/ci/scripts/ai-draft-guard.sh}
USE_BRANCH=${USE_BRANCH:-ci/scripts/use-chart-branch.sh}
PR_CHECKS=${PR_CHECKS:-ci/scripts/pr-checks.sh}
PROVE=${PROVE:-ci/scripts/pr-prove.sh}
FIND_TOOL=${FIND_TOOL:-ci/scripts/find-cases.sh}; CASES_TOOL=${CASES_TOOL:-ci/scripts/check-cases.sh}
FLAKY_TOOL=${FLAKY_TOOL:-ci/scripts/flaky-check.sh}; CASES_TIMEOUT=${CASES_TIMEOUT:-900}
STARTED=${STARTED:-.cache/pr-watch/ai-drafts-started.txt}
case $STARTED in /*) ;; *) STARTED=$REPO/$STARTED ;; esac
WT=$REPO/.cache/ai-draft-check/wt
CLIN=$REPO/.cache/ai-draft-check/cluster        # what ai-draft-cluster.sh runs: todo + pr-<N>/{main,pr,cases}
SCEN_LIB=${SCEN_LIB:-$(dirname "$0")/lib/scenario.sh}

usage() { sed -n '/^# Usage/,/^# Exit of/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# ---- the shared memory of checked drafts (one writer at a time)
CHECKING_MAX=14400
known() {   # known <memory file> <N> <sha>: checked, or being checked right now
  awk -v n="$2" -v s="$3" -v now="${NOW_EPOCH:-$(date +%s)}" -v max="$CHECKING_MAX" \
    '$1 == n && $2 == s && !($3 == "CHECKING" && now - $4 > max) { f = 1 } END { exit !f }' "$1" 2>/dev/null
}
locked() {
  mkdir -p "$(dirname "$STATE")" && : >> "$STATE" || die "cannot write $STATE"
  ( flock -w 60 9 || die "$STATE is locked for more than 60 s"; "$@" ) 9> "$STATE.lock"
}
remember() {   # remember <N> <sha> [<verdict> <date>]: replace the line; without a verdict only forget it
  { awk -v n="$1" -v s="$2" '!($1 == n && $2 == s)' "$STATE"; [ $# -lt 4 ] || echo "$1 $2 $3 $4"; } > "$STATE.tmp" && mv -f "$STATE.tmp" "$STATE" || die "cannot write $STATE"
}
take() { ! known "$STATE" "$1" "$2" || exit 1; remember "$1" "$2" CHECKING "${NOW_EPOCH:-$(date +%s)}"; }

# check_cases <N> <result dir> [<chart>:<test file>]...: sets CASES_ST (ok|gaps|broken) + CASES_TXT. Runs in the work
# copy (charts/ = the PR, refs/chart-under-test/main = main). Whatever cannot be checked is gaps, never ok.
check_cases() {
  local n=$1 o=$2/cases b rc rep; shift 2
  mkdir -p "$o"; CASES_ST=gaps
  b=$(mktemp -d) && [ -d "$b" ] || { CASES_TXT="cases NOT CHECKED (no temp folder)"; return; }
  if ! g -C "$WT" archive refs/chart-under-test/main -- charts 2> "$o/find.log" | tar -x -C "$b" 2>> "$o/find.log"; then
    rm -rf "$b"; CASES_TXT="cases NOT CHECKED (main's charts not available)"; return; fi
  ( cd "$WT" && FIND_REPO=$WT timeout "$CASES_TIMEOUT" "$FIND_TOOL" "$b" "$WT" ) > "$o/cases.json" 2>> "$o/find.log"; rc=$?
  rm -rf "$b"
  case $rc in
    0) ;;
    4) CASES_ST=ok; CASES_TXT="no cases (the PR changes no values key)"; return ;;
    3) CASES_TXT="cases NOT CHECKED (the chart renders differently each time – see cases/cases.json)"; return ;;
    124|143) CASES_TXT="cases NOT CHECKED (the list took more than $CASES_TIMEOUT s)"; return ;;
    *) CASES_TXT="cases NOT CHECKED (find-cases.sh exit $rc: $(grep -v '^$' "$o/find.log" | tail -1 | cut -c1-100))"; return ;;
  esac
  rep=$WT/ci-results/validate/report.json
  if [ $# = 0 ]; then rep=$o/no-tests.json; echo '{"tests": [], "errors": []}' > "$rep"; fi   # no test at all: every case is open
  [ -f "$rep" ] || { CASES_TXT="cases NOT CHECKED (no validator report)"; return; }
  ( cd "$WT" && CASES_AFTER=$WT CASES_OUT=$o "$CASES_TOOL" "$o/cases.json" "$rep" "ci/specs/pr-$n.yaml" "$@" ) > "$o/check.log" 2>&1; rc=$?
  case $rc in
    0) CASES_ST=ok; CASES_TXT="cases OK" ;;
    3) CASES_TXT="cases WITHOUT A TEST: $(case_ids '.cases[] | select(.status == "missing" or .status == "partly") | .id + (if .status == "partly" then " (partly)" else "" end)' "$o") – $(jq -r '"\(.summary.missing + .summary.partly) of \(.summary.required)"' "$o/cases-report.json" 2>/dev/null)" ;;
    1) CASES_ST=broken; CASES_TXT="cases WRONGLY SKIPPED: $(case_ids '(.cases[] | select(.status == "skip-refused") | .id + " (a question case needs a test)"), (.unknown_skips[] | . + " (no such case)")' "$o")" ;;
    *) CASES_TXT="cases NOT CHECKED (check-cases.sh exit $rc: $(grep -m1 ERROR "$o/check.log" | cut -c1-100))" ;;
  esac
}
case_ids() { jq -r "$1" "$2/cases-report.json" 2>/dev/null | head -4 | paste -sd ',' - | sed 's/,/, /g'; }   # at most 4: one line in Slack

# check_flaky <result dir> [<chart>:<test file>]...: sets FLAKY_ST (ok|broken|error) + FLAKY_TXT
check_flaky() {
  local o=$1/flaky rc; shift
  FLAKY_ST=ok; FLAKY_TXT="no tests to repeat"; [ $# -gt 0 ] || return
  mkdir -p "$o"
  ( cd "$WT" && FLAKY_OUT=$o "$FLAKY_TOOL" "$WT" "$@" ) > "$o/flaky.log" 2>&1; rc=$?
  case $rc in
    0) FLAKY_TXT="not flaky" ;;
    1) FLAKY_ST=broken; FLAKY_TXT="FLAKY: $(flaky_names FLAKY "$o")" ;;
    3) FLAKY_ST=broken; FLAKY_TXT="always red: $(flaky_names FAILING "$o")" ;;
    *) FLAKY_ST=error; FLAKY_TXT="flaky check could not run (exit $rc: $(grep -m1 ERROR "$o/flaky.log" | cut -c1-100))" ;;
  esac
}
flaky_names() { jq -r --arg s "$1" '.tests[] | select(.status == $s) | .it' "$2/flaky-report.json" 2>/dev/null | head -2 | cut -c1-80 | paste -sd ';' - | sed 's/;/; /g'; }

# check_cluster <N> <result dir>: sets CL_ST (none|todo|gaps|broken) + CL_TXT; todo = ready to run, listed in $CLIN/todo
check_cluster() {
  local n=$1 o=$2/cluster in=$CLIN/pr-$1 f files=() bad="" origin ids p k i spec=$WT/ci/specs/pr-$1.yaml
  for f in "$WT/ci/cluster-cases/pr-$n"/*.yaml; do [ -f "$f" ] && files+=("$f"); done
  CL_ST=none; CL_TXT="no cluster test"
  if [ ${#files[@]} = 0 ]; then   # the agent's reason, as plain short text (it is only shown)
    f=$(yq -r '.cluster_tests // ""' "$WT/ci/generated/pr-$n/ai-draft.yaml" 2>/dev/null | tr -cd 'A-Za-z0-9 .,()/-' | cut -c1-100); [ -z "$f" ] || CL_TXT+=" (agent: $f)"
    return; fi
  mkdir -p "$o"; CL_ST=broken
  for f in "${files[@]}"; do
    [ "$(yq -o=json -I0 '.' "$f" 2>/dev/null | wc -l)" = 1 ] || { bad+="$(basename "$f"): one YAML document per file; "; continue; }
    [[ "$(yq -r '.id' "$f")" == "pr$n-"* ]] || bad+="$(basename "$f"): id must start with pr$n-; "
    ids=$(yq -r '.it' "$f" | grep -oE '\[spec (positive|negative|edge) [0-9]+\]')
    if [ "$(grep -c . <<<"$ids")" != 1 ]; then bad+="$(basename "$f"): it: must name exactly one spec line; "
    else k=$(awk '{print $2}' <<<"$ids"); i=$(tr -cd 0-9 <<<"$ids")
      [ "${#i}" -le 3 ] && [ "$((10#$i))" -ge 1 ] && [ "$(yq -r ".expected_behavior.$k | length" "$spec" 2>/dev/null || echo 0)" -ge "$((10#$i))" ] || bad+="$(basename "$f"): the spec has no line $ids; "; fi
    p=$(yq -r '.chart' "$f"); [[ "$p" =~ ^[a-z0-9-]+$ ]] && [ -d "$WT/charts/$p" ] || bad+="$(basename "$f"): no chart of that name; "
  done
  p=$(mktemp -d) && "$SCEN_LIB" validate "$p" "${files[@]}" > "$o/format.log" 2>&1 || { rm -rf "$p"; CL_ST=gaps; CL_TXT="cluster tests NOT CHECKED (the format check did not run)"; return; }
  rm -rf "$p"
  bad+=$(awk -F'\t' '$3 != "" { printf "%s: %s; ", $2, $3 }' "$o/format.log")
  if [ -n "$bad" ]; then printf '%s\n' "$bad" >> "$o/format.log"; CL_TXT="cluster test WRONG FORMAT: $(cut -c1-200 <<<"${bad%; }")"; return; fi
  origin=$(sed -nE 's/^  origin: +(upstream|fork) .*/\1/p' "$2/chart-under-test.txt" 2>/dev/null | head -1)
  CL_ST=gaps
  [ "$origin" = upstream ] || { CL_TXT="${#files[@]} cluster test(s) NOT RUN (only code proven to come from uptycslabs runs on a cluster)"; return; }
  if ! { rm -rf "$in"; mkdir -p "$in/main" "$in/pr" "$in/cases"; } || ! g -C "$WT" archive refs/chart-under-test/main -- charts 2> "$o/copy.log" | tar -x -C "$in/main" 2>> "$o/copy.log" \
     || ! cp -r "$WT/charts" "$in/pr/" || ! cp "${files[@]}" "$in/cases/"; then CL_TXT="cluster tests NOT RUN (the charts could not be copied)"; return; fi
  echo "$n" >> "$CLIN/todo"
  CL_ST=todo; CL_TXT="${#files[@]} cluster test(s) NOT RUN yet"
}
# cluster_result <result dir>: what ai-draft-cluster.sh left there -> CL_ST (ok|gaps|broken) + CL_TXT. No clear answer = gaps.
cluster_result() {
  local o=$1/cluster rc n; rc=$(cat "$o/rc" 2>/dev/null)
  n=$(cl_lines 'PROVED' "$o" | grep -c .); CL_ST=gaps
  case $rc in
    0) if [ "$n" -gt 0 ]; then CL_ST=ok; CL_TXT="$n cluster test(s) PROVED"; else CL_TXT="cluster tests NOT CHECKED (no result was written)"; fi ;;
    1) CL_ST=broken; CL_TXT="cluster test WRONG or a chart bug: $(cl_lines 'FAILS ON PR|PASSES ON MAIN|DIFFERS ON MAIN|INVALID' "$o" | head -3 | paste -sd ',' - | sed 's/,/, /g')" ;;
    3) CL_TXT="cluster test NOT CHECKED: $(cl_lines 'SKIPPED|INCOMPLETE' "$o" | head -3 | paste -sd ',' - | sed 's/,/, /g')" ;;
    124|137|143) CL_TXT="cluster tests NOT CHECKED (stopped at the time limit)" ;;
    *) CL_TXT="cluster tests NOT CHECKED (could not run${rc:+, exit $rc} – see cluster/run.log)" ;;
  esac
}
cl_lines() { sed -nE "s/^  ($1) +([a-z0-9-]+) .*/\\2 \\1/p" "$2/cluster-scenarios.txt" 2>/dev/null; }   # "<id> <status>"

# with_cluster: VERDICT + WHY = the draft without its cluster tests (BASE_V, BASE_WHY) and what CL_ST says
with_cluster() {
  VERDICT=$BASE_V; WHY=$BASE_WHY${CL_TXT:+, $CL_TXT}
  case $BASE_V:$CL_ST in READY:broken|GAPS:broken) VERDICT=BROKEN ;; READY:todo|READY:gaps) VERDICT=GAPS ;; esac
}

# keep_file <path in the draft> <folder>: the AI's files for the page "AI Test Review" (draft-page.sh); only after our guard allowed them
keep_file() {
  local to; case $1 in ci/specs/*) to=$2/spec.yaml ;; */ai-draft.yaml) to=$2/ai-draft.yaml ;; ci/generated/*) to=$2/tests/${1##*/} ;; ci/cluster-cases/*) to=$2/cluster/${1##*/} ;; *) return ;; esac
  mkdir -p "$(dirname "$to")" && cp "$WT/$1" "$to"
}

# check_one <N> [<expected draft commit>]: sets VERDICT, WHY, WARN, DSHA; writes $OUT/pr-<N>/
check_one() {
  local n=$1 want=${2:-} d ref parent files f rc_cb rc_spec rc_val pr_head checked
  VERDICT=ERROR; WHY=""; WARN=""; DSHA=""; CL_ST=none; CL_TXT=""
  d=$OUT/pr-$n; rm -rf "$d"; mkdir -p "$d"
  ref=refs/ai-draft/check/$n
  if ! g fetch -q --no-tags "$FORK_URL" "+refs/heads/claude/ai-tests-pr-$n:$ref" > "$d/fetch.log" 2>&1; then
    WHY="could not fetch branch claude/ai-tests-pr-$n from $FORK_URL ($(grep -m1 . "$d/fetch.log" | cut -c1-100))"; return; fi
  DSHA=$(g rev-parse -q --verify "$ref^{commit}") || { WHY="fetched, but $ref is not a commit"; return; }
  [ -z "$want" ] || [ "$want" = "$DSHA" ] || WARN="the branch moved while checking (listed ${want:0:7}, checked ${DSHA:0:7})"
  # 2. QA already committed reviewed files for this PR -> the draft is no longer needed
  if g cat-file -e "$SUITE:ci/specs/pr-$n.yaml" 2>/dev/null || [ -n "$(g ls-tree -r --name-only "$SUITE" "ci/generated/pr-$n/" 2>/dev/null)" ]; then
    VERDICT=SUPERSEDED; WHY="helm-automation already has ci/specs/pr-$n.yaml or ci/generated/pr-$n/ (QA committed them); draft not checked"; return; fi
  # 3. built on a real helm-automation commit?
  parent=$(g rev-parse -q --verify "$DSHA^" 2>/dev/null) || { VERDICT=REJECTED; WHY="the draft commit has no parent"; return; }
  if ! g merge-base --is-ancestor "$parent" "$SUITE" 2>/dev/null; then
    VERDICT=REJECTED; WHY="the draft is not built on helm-automation (its parent ${parent:0:7} is not in helm-automation's history)"; return; fi
  # 4. OUR guard, on the draft commit, on its branch name, base = its parent
  rm -rf "$WT"
  g clone -q --shared --no-checkout "$REPO" "$WT" > "$d/worktree.log" 2>&1 || { WHY="could not make a work copy ($(grep -m1 . "$d/worktree.log"))"; return; }
  g -C "$WT" checkout -q -B "claude/ai-tests-pr-$n" "$DSHA" >> "$d/worktree.log" 2>&1 || { WHY="could not check out the draft branch"; return; }
  ( cd "$WT" && BASE_REF=$parent "$GUARD" "$n" ) > "$d/guard.log" 2>&1
  case $? in
    0) ;;
    1) VERDICT=REJECTED; WHY="guard: $(grep -E '^  - ' "$d/guard.log" | head -3 | sed 's/^  - //' | cut -c1-100 | paste -sd ';' - | sed 's/;/; /g')"; return ;;
    *) WHY="the guard could not check ($(grep -m1 . "$d/guard.log" | cut -c1-100))"; return ;;
  esac
  pr_head=$(g show "$DSHA:ci/generated/pr-$n/ai-draft.yaml" 2>/dev/null | yq -r '.pr_head' 2>/dev/null)
  # 5. helm-automation + ONLY the files the draft adds
  files=$(g diff --name-only --no-renames --diff-filter=A "$parent" "$DSHA")
  g -C "$WT" checkout -q --detach "$SUITE" >> "$d/worktree.log" 2>&1 || { WHY="could not check out helm-automation in the work copy"; return; }
  g -C "$WT" branch -q -D "claude/ai-tests-pr-$n" > /dev/null 2>&1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    mkdir -p "$WT/$(dirname "$f")"
    g show "$DSHA:$f" > "$WT/$f" || { WHY="could not copy $f from the draft"; return; }
    keep_file "$f" "$d/draft"
  done <<<"$files"
  # 6. the PR's charts (+ latest main) in the work copy
  ( cd "$WT" && RESULTS_DIR=ci-results "$USE_BRANCH" "$CHART_REPO" "pr/$n" ) > "$d/chart-branch.log" 2>&1; rc_cb=$?
  cp "$WT/ci-results/chart-under-test.txt" "$d/" 2>/dev/null
  case $rc_cb in
    0) ;;
    1) VERDICT=CONFLICT; WHY="PR #$n conflicts with main – the developer must update it; then check again (DRAFT_PR=$n)"; return ;;
    *) WHY="Chart branch could not run (use-chart-branch.sh exit $rc_cb: $(grep -m1 -E 'ERROR|error' "$d/chart-branch.log" | cut -c1-100))"; return ;;
  esac
  checked=$(sed -nE 's/^  PR: +#[0-9]+ \([^)]*\) @ ([0-9a-f]{40}).*/\1/p' "$d/chart-under-test.txt" 2>/dev/null | head -1)
  if [[ "$pr_head" =~ ^[0-9a-f]{40}$ ]] && [ -n "$checked" ] && [ "$checked" != "$pr_head" ]; then
    WARN+="${WARN:+; }PR #$n moved on since the draft (draft for ${pr_head:0:7}, checked against ${checked:0:7}) – the draft may miss the newer change"; fi
  # 7 + 8. spec, then validator (both run: QA sees every problem at once)
  ( cd "$WT" && RESULTS_DIR=ci-results CHART_BRANCH="pr/$n" SPEC_FILE="ci/specs/pr-$n.yaml" "$PR_CHECKS" spec ) > "$d/spec.log" 2>&1; rc_spec=$?
  ( cd "$WT" && RESULTS_DIR=ci-results CHART_BRANCH="pr/$n" SPEC_FILE="ci/specs/pr-$n.yaml" "$PROVE" validate ) > "$d/validate.log" 2>&1; rc_val=$?
  [ -d "$WT/ci-results/validate" ] && cp -r "$WT/ci-results/validate" "$d/"
  local sp vp
  case $rc_spec in 0) sp="spec OK" ;; 1) sp="spec REJECTED" ;; 3) sp="spec INCOMPLETE" ;; *) sp="spec could not run (exit $rc_spec)" ;; esac
  case $rc_val in 0) vp="validator PASS" ;; 1) vp="validator FAIL" ;; 3) vp="validator GAPS" ;; *) vp="validator could not run (exit $rc_val)" ;; esac
  WHY="$sp, $vp"
  local why1 tests=() tf; why1=$( { grep -E '^(FAIL|REJECTED|GAP|ERROR)' "$d/spec.log" "$d/validate.log" 2>/dev/null | sed 's/^[^:]*://' | head -2 | cut -c1-100 | paste -sd ';' - | sed 's/;/; /g'; } )
  { [ "$rc_spec" = 0 ] && [ "$rc_val" = 0 ]; } || [ -z "$why1" ] || WHY+=" ($why1)"
  if [[ "$rc_spec" != [013] ]] || [[ "$rc_val" != [013] ]]; then VERDICT=ERROR; return; fi
  # 9 + 10. every case tested? every test steady?
  for tf in "$WT/ci/generated/pr-$n"/*_test.yaml; do
    [ -f "$tf" ] && tests+=("$(basename "$tf" _test.yaml):ci/generated/pr-$n/$(basename "$tf")"); done
  check_cases "$n" "$d" "${tests[@]+"${tests[@]}"}"; check_flaky "$d" "${tests[@]+"${tests[@]}"}"
  WHY+=", $CASES_TXT, $FLAKY_TXT"
  if [ "$CASES_ST" = broken ] || [ "$FLAKY_ST" = broken ]; then VERDICT=BROKEN
  elif [ "$rc_spec" = 1 ] || [ "$rc_val" = 1 ]; then VERDICT=BROKEN
  elif [ "$FLAKY_ST" != ok ]; then VERDICT=ERROR
  elif [ "$rc_spec" = 3 ] || [ "$rc_val" = 3 ]; then VERDICT=GAPS
  elif [ "$CASES_ST" != ok ]; then VERDICT=GAPS
  else VERDICT=READY; fi
  # 11. the cluster tests: format now, run later
  [ "$VERDICT" = ERROR ] || check_cluster "$n" "$d"
}

# cleanup <N>: after EVERY draft, whatever the verdict: no work copy, no local draft branch, no fetched ref left behind
cleanup() {
  rm -rf "$WT"
  g update-ref -d "refs/ai-draft/check/$1" > /dev/null 2>&1
  return 0
}

# meaning <verdict> <N>: the colour and the next step in plain words (build title, summary, Slack, JENKINS_SETUP 14)
meaning() {
  case $1 in
    READY)      echo "GREEN – the draft works: QA reviews it now (review link)" ;;
    SUPERSEDED) echo "GREEN – QA already committed files for this PR: the draft is not needed (its branch can be deleted)" ;;
    GAPS)       echo "YELLOW – the draft works but leaves spec lines or cases untested (or not checked): QA adds the missing tests while reviewing" ;;
    CONFLICT)   echo "YELLOW – the PR conflicts with main: the developer updates the PR, then check again (DRAFT_PR=$2)" ;;
    BROKEN)     echo "RED – the draft's spec or tests are wrong: QA corrects them on their own computer while approving (steps: page AI Test Review, tab Approval), or gets a new draft: delete the branch, then Helm-PR-watch with AGENT_REFIRE=$2" ;;
    REJECTED)   echo "RED – the draft broke the safety rules: do not use it; for a new draft delete branch claude/ai-tests-pr-$2, then Helm-PR-watch with AGENT_REFIRE=$2" ;;
    *)          echo "RED – could not check (tool or network problem), nothing proven: run again with DRAFT_PR=$2 (the 18:00 check also retries)" ;;
  esac
}

sev() { case $1 in ERROR) echo 4 ;; BROKEN|REJECTED) echo 3 ;; GAPS|CONFLICT) echo 2 ;; *) echo 1 ;; esac; }
rc_of() { case $1 in 4) echo 2 ;; 3) echo 1 ;; 2) echo 3 ;; *) echo 0 ;; esac; }

# save / load: everything "finish" needs to write a draft's lines again, in pr-<N>/record.json
save() {
  mkdir -p "$OUT/pr-$1" && jq -n --arg n "$1" --arg w "$2" --arg s "$DSHA" --arg v "$BASE_V" --arg y "$BASE_WHY" --arg wa "$WARN" --arg cs "$CL_ST" --arg ct "$CL_TXT" \
    '{n: $n, want: $w, sha: $s, verdict: $v, why: $y, warn: $wa, cluster: $cs, cluster_text: $ct}' > "$OUT/pr-$1/record.json" || die "cannot write $OUT/pr-$1/record.json"
}
load() {
  local f=$OUT/pr-$1/record.json; jq -e --arg n "$1" '.n == $n' "$f" > /dev/null 2>&1 || die "$f is missing or broken"
  want=$(jq -r .want "$f"); DSHA=$(jq -r .sha "$f"); BASE_V=$(jq -r .verdict "$f"); BASE_WHY=$(jq -r .why "$f"); WARN=$(jq -r .warn "$f"); CL_ST=$(jq -r .cluster "$f"); CL_TXT=$(jq -r .cluster_text "$f")
}
start_report() {
  rm -f "$OUT/slack.json" "$OUT/verdicts.txt" "$OUT/approval.txt" "$OUT/all-ask-approval"
  : > "$OUT/summary.txt"; WORST=0; LINES_OUT=()
}
# add_draft <N> <want>: this draft's line in every result file + the shared memory
add_draft() {
  local n=$1 want=$2 s line
  line=$(printf '%-10s PR #%-5s draft %s  %s' "$VERDICT" "$n" "${DSHA:0:7}" "$WHY")
  [ -z "$WARN" ] || line+="  WARNING: $WARN"
  line+="  => $(meaning "$VERDICT" "$n")"
  case $VERDICT in READY|GAPS|BROKEN|CONFLICT)
    [ -z "$FORK_WEB" ] || line+="  review: $FORK_WEB/compare/helm-automation...claude/ai-tests-pr-$n" ;; esac
  echo "$line" | tee -a "$OUT/summary.txt"; LINES_OUT+=("$line")
  s=$(sev "$VERDICT"); [ "$s" -gt "$WORST" ] && WORST=$s
  if [ "$VERDICT" != ERROR ] && [ -n "$DSHA" ]; then locked remember "$n" "$DSHA" "$VERDICT" "$(date -u +%Y-%m-%dT%H:%MZ)" || exit 2
  elif [ -n "$DSHA" ] && [ "$CMD" != finish ]; then locked remember "$n" "$DSHA" || exit 2; fi        # ERROR: free for the next run
  [ -z "$want" ] || [ "$want" = "$DSHA" ] || locked remember "$n" "$want" SUPERSEDED "$(date -u +%Y-%m-%dT%H:%MZ)" || exit 2
  [ -z "$DSHA" ] || echo "$n $DSHA $VERDICT" >> "$OUT/verdicts.txt"
  case $VERDICT in READY|GAPS) echo "$n $DSHA $VERDICT" >> "$OUT/approval.txt" ;; esac
}
end_report() {
  local overall last text count=${#LINES_OUT[@]}
  case $WORST in
    4|3) overall="RED – at least one draft is wrong or could not be checked (next step on each line)" ;;
    2)   overall="YELLOW – a PR conflicts with main, its developer must update it first (next step on each line)"
         ! grep -q ' GAPS$' "$OUT/approval.txt" 2>/dev/null || overall="YELLOW – the drafts can be reviewed, but something is missing (next step on each line)" ;;
    *)   overall="GREEN – every checked draft is ready for QA review (or not needed)" ;;
  esac
  [ ! -f "$OUT/approval.txt" ] || [ "$(wc -l < "$OUT/approval.txt")" != "$count" ] || : > "$OUT/all-ask-approval"
  last="AI DRAFT CHECK: $overall – $count draft(s): $(printf '%s\n' "${LINES_OUT[@]}" | awk '{print $1}' | sort | uniq -c | awk '{printf "%s%s %s", (NR>1?", ":""), $1, $2}')"
  echo "$last" | tee -a "$OUT/summary.txt"
  text="Helm-AI-draft-check: ${last#AI DRAFT CHECK: }"$'\n```\n'"$(printf '%s\n' "${LINES_OUT[@]}" | cut -c1-600)"$'\n```'
  [ -z "${BUILD_URL:-}" ] || text+=$'\n'"$BUILD_URL"
  jq -n --arg t "${text:0:3000}" '{text: $t}' > "$OUT/slack.json" 2>/dev/null || echo "WARNING: could not write $OUT/slack.json (no Slack message)"
  return "$(rc_of "$WORST")"
}

# run <N…> with optional "<N>=<sha>" expectations: checks each, writes summary + slack + state
run_list() {
  local item n want
  rm -rf "$CLIN"; mkdir -p "$CLIN" || die "cannot write $CLIN"
  start_report; : > "$OUT/drafts.txt"
  for item in "$@"; do
    n=${item%%=*}; want=""; [[ "$item" == *=* ]] && want=${item#*=}
    echo "== draft for PR #$n"
    check_one "$n" "$want"; cleanup "$n"
    BASE_V=$VERDICT; BASE_WHY=$WHY; with_cluster
    save "$n" "$want"; echo "$n" >> "$OUT/drafts.txt"; add_draft "$n" "$want"
  done
  end_report
}

# finish: the cluster tests ran (or not) – every draft's lines again, now with their result
finish() {
  local n want
  [ -s "$OUT/drafts.txt" ] || die "nothing to finish: no $OUT/drafts.txt (run check or auto first)"
  start_report
  while read -r n; do
    load "$n"; [ "$CL_ST" != todo ] || cluster_result "$OUT/pr-$n"
    with_cluster; save "$n" "$want"; add_draft "$n" "$want"
  done < "$OUT/drafts.txt"
  rm -rf "$CLIN"
  end_report
}

# new_drafts <memory file>: sets DUE=("<N>=<sha>" …) – draft branches of the fork whose commit is not in the file
# (lines "<N> <sha> …"), lowest PR number first, at most MAX_DRAFTS (a note names the rest). Fork not listable = exit 2.
new_drafts() {
  local mem=$1 heads n sha r skipped=0 log
  DUE=()
  log=$(mktemp)
  heads=$(g ls-remote "$FORK_URL" 'refs/heads/claude/ai-tests-pr-*' 2>"$log") || { local e; e=$(grep -m1 . "$log"); rm -f "$log"; die "could not list the draft branches of $FORK_URL ($e)"; }
  rm -f "$log"
  while read -r sha r; do
    [ -n "$sha" ] || continue
    n=${r#refs/heads/claude/ai-tests-pr-}
    if ! [[ "$n" =~ ^[1-9][0-9]{0,5}$ && "$sha" =~ ^[0-9a-f]{40}$ ]]; then echo "ignored: '$r' is not claude/ai-tests-pr-<number>" >&2; continue; fi
    if known "$mem" "$n" "$sha" || known "$STATE" "$n" "$sha"; then continue; fi
    if [ "${#DUE[@]}" -ge "$MAX_DRAFTS" ]; then skipped=$((skipped + 1)); continue; fi
    DUE+=("$n=$sha")
  done < <(sort -t- -k4,4n <<<"$heads")
  [ "$skipped" = 0 ] || echo "NOTE: $skipped more new draft(s) wait for the next run (MAX_DRAFTS=$MAX_DRAFTS)" >&2
}

due() {
  local item
  new_drafts "$STARTED"
  for item in "${DUE[@]}"; do echo "DRAFT ${item%%=*} ${item#*=}"; done
  [ "${#DUE[@]}" -gt 0 ] || echo "no new drafts"
}

mark() {
  mkdir -p "$(dirname "$STARTED")" || die "cannot write $STARTED"
  grep -q "^$1 $2\( \|$\)" "$STARTED" 2>/dev/null || echo "$1 $2" >> "$STARTED" || die "cannot write $STARTED"
}

auto() {
  local due=() item
  new_drafts "$STATE"
  for item in "${DUE[@]}"; do   # taken one by one: a run waiting for the same draft may be quicker
    locked take "${item%%=*}" "${item#*=}"
    case $? in 0) due+=("$item") ;; 1) echo "PR #${item%%=*}: another run checks this draft" ;; *) exit 2 ;; esac
  done
  if [ "${#due[@]}" = 0 ]; then echo "AI DRAFT CHECK: GREEN – nothing to check: no new AI drafts" | tee "$OUT/summary.txt"; return 0; fi
  run_list "${due[@]}"
}

# new_one <N>: is the agent's draft there? Taken for this run at once, so no second run checks it too.
new_one() {
  local out sha
  out=$(g ls-remote "$FORK_URL" "refs/heads/claude/ai-tests-pr-$1" 2>/dev/null) || die "could not list the draft branches of $FORK_URL"
  sha=${out%%[[:space:]]*}
  [ -n "$sha" ] || { echo "NONE $1"; return 0; }
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "unexpected answer from $FORK_URL: ${out:0:80}"
  locked take "$1" "$sha"
  case $? in 0) echo "DRAFT $1 $sha" ;; 1) echo "HANDLED $1 $sha" ;; *) exit 2 ;; esac
}

[[ "$MAX_DRAFTS" =~ ^([1-9]|1[0-9]|20)$ ]] || die "MAX_DRAFTS must be 1-20, got '$MAX_DRAFTS'"
g rev-parse --git-dir > /dev/null 2>&1 || die "run from the repo root of a git checkout"
[ -x "$GUARD" ] || die "guard not found: $GUARD"
[[ "$CASES_TIMEOUT" =~ ^[1-9][0-9]{0,3}$ ]] || die "CASES_TIMEOUT must be 1-9999 seconds, got '$CASES_TIMEOUT'"
command -v yq > /dev/null && command -v jq > /dev/null || die "yq and jq are needed (run in the CI tool image)"
CMD=${1:-}
case $CMD in
  due)  [ $# = 1 ] || usage; due; exit 0 ;;
  mark) [ $# = 3 ] && [[ "$2" =~ ^[1-9][0-9]{0,5}$ ]] && [[ "$3" =~ ^[0-9a-f]{40}$ ]] || usage; mark "$2" "$3"; exit 0 ;;
  new)  [ $# = 2 ] && [[ "$2" =~ ^[1-9][0-9]{0,5}$ ]] || usage; new_one "$2"; exit 0 ;;
  check|auto) ;;
  finish) [ $# = 1 ] || usage; finish; exit ;;
  *) usage ;;
esac
SUITE=$(g rev-parse -q --verify HEAD) || die "no HEAD commit"
mkdir -p "$OUT" || die "cannot write $OUT"
rm -f "$OUT/summary.txt" "$OUT/slack.json" "$OUT/verdicts.txt" "$OUT/approval.txt" "$OUT/all-ask-approval" "$OUT/drafts.txt"
rm -rf "$CLIN"
case $1 in
  check) { [ $# = 2 ] || { [ $# = 3 ] && [[ "$3" =~ ^[0-9a-f]{40}$ ]]; }; } && [[ "$2" =~ ^[1-9][0-9]{0,5}$ ]] || usage
         run_list "$2${3:+=$3}" ;;
  auto)  [ $# = 1 ] || usage; auto ;;
esac
