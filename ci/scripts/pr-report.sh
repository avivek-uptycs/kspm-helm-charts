#!/usr/bin/env bash
# =============================================================================
# pr-report.sh – plan piece 8: ONE result for the whole build, from the files the build wrote in $RESULTS_DIR.
#
#   PASS                   everything that should run ran and passed, no open gap        (Jenkins green)
#   PASS WITH LIMITATIONS  everything that ran passed; what could not run is NAMED       (Jenkins yellow)
#   INCOMPLETE             the run could not finish its job – NO verdict                  (Jenkins yellow)
#   FAIL                   a real failure                                                (Jenkins red)
# Order: FAIL > INCOMPLETE > PASS WITH LIMITATIONS > PASS – every reason is listed, not only the winning one.
#
# Never a false PASS: PASS needs POSITIVE proof for every input it expects (a stage log ending in "STAGE x: PASSED"
# whose JUnit report is readable and has no failure, ...). A missing, empty, unreadable or contradicting input is
# INCOMPLETE, never "nothing wrong". The Jenkins result so far (JENKINS_RESULT) can only make the report worse.
#
# Inputs (all optional files; which ones are EXPECTED follows from the build parameters below):
#   <stage>.log + junit-<stage>*.xml   ci/scripts/pr-checks.sh stages (spec generate lint unit snapshots schemas
#                                      catalog coverage mutation)
#   chart-under-test.txt               ci/scripts/use-chart-branch.sh (PR / branch, commit, conflict with main)
#   generated/NEEDS_REVIEW             draft tests generated, not in the suite yet
#   junit-fresh-install.xml            FRESH_INSTALL_TESTS      junit-cluster-*.xml   CLUSTER_TESTS / UPGRADE_TESTS
#   upgrade-matrix.txt                 UPGRADE_MATRIX (H4: lines, not JUnit – an INCOMPLETE check is a skipped JUnit case)
#   validate/report.json               ci/scripts/validate-tests.sh (piece 5)
#   cluster-scenarios.txt              ci/scripts/cluster-scenarios.sh (piece 6)
#   ai/result.json                     AI planner (piece 7) – schema 1, documented in ci/PR_AUTOMATION_PLAN.md section 17
# Rule (decision 2026-12-18, changed by C2 2026-12-20): a PR / branch build that changes chart files must PROVE its
# new behaviour with validator PASS, else INCOMPLETE ("new behaviour not proven"). The AI plan is OPTIONAL: checked
# like every other input when ai/result.json is there, shown as "not used" when it is not (never a reason by itself).
#
# 8b: validate/skipped.txt and cluster-scenarios-skipped.txt (ci/scripts/pr-prove.sh) give the reason a step did not
# run; the "origin:" line of chart-under-test.txt is shown with the cluster line.
# Usage (repo root, in the CI tool image: bash, jq, yq):  ci/scripts/pr-report.sh
# Environment: RESULTS_DIR (ci-results) · CHART_BRANCH · SPEC_FILE · FRESH_INSTALL_TESTS · CLUSTER_TESTS ·
#   UPGRADE_TESTS (true/false) · JENKINS_RESULT (SUCCESS/UNSTABLE/FAILURE/ABORTED/NOT_BUILT; empty = local run) ·
#   BUILD_URL · SLACK_NOTIFY (true: default)
# Output: report.txt (also stdout), report.json, report-result.txt (one line: the result) and – only when Slack must
#   be told (PR / branch builds always; helm-automation builds only on FAIL) – slack.json for the pipeline's sendSlack().
# Exit: 0 PASS · 1 FAIL · 3 INCOMPLETE · 4 PASS WITH LIMITATIONS · 5 superseded (NOT_BUILT: no report, no Slack) ·
#       2 usage / the report itself broke (Jenkins: yellow, never green)
# =============================================================================
set -uo pipefail
RD=${RESULTS_DIR:-ci-results}
for t in jq yq; do command -v $t >/dev/null || { echo "ERROR: $t not found – run inside the CI tool image" >&2; exit 2; }; done
[ $# -eq 0 ] || { sed -n '/^# Usage/,/^# Exit/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
mkdir -p "$RD" || exit 2
rm -f "$RD/report.txt" "$RD/report.json" "$RD/report-result.txt" "$RD/slack.json"
yes_() { case ${1:-} in true|1|yes) return 0;; *) return 1;; esac; }
clean() { tr -d '\000-\010\013-\037\177' | tr '\n\t' '  ' | sed 's/  */ /g; s/^ //; s/ $//'; }   # one safe line
JR=${JENKINS_RESULT:-}
if [ "$JR" = NOT_BUILT ]; then echo "Report: superseded by a newer commit (NOT_BUILT) – no report, no Slack."; exit 5; fi

FAILS=(); INCS=(); LIMS=()
fail() { FAILS+=("$(printf '%s' "$1" | clean)"); }
inc()  { INCS+=("$(printf '%s' "$1" | clean)"); }
lim()  { LIMS+=("$(printf '%s' "$1" | clean)"); }
declare -A SECT=()   # report lines per section

# ------------------------------------------------------------ JUnit reader ---
# junit <file> -> JSON list [{class,name,st: pass|fail|skip,msg,repro}] ; exit 1 = missing / unreadable / no test case
junit() {
  local j
  [ -s "$1" ] || return 1
  j=$(yq -p=xml -o=json '.' "$1" 2>/dev/null) || return 1
  jq -ce 'def arr: if type == "array" then . elif . == null then [] else [.] end;
    def txt: if type == "object" then ((.["+@message"] // "") + "\n" + (.["+content"] // "")) elif type == "string" then . else "" end;
    [(.testsuites.testsuite // .testsuite) | arr | .[] | .testcase | arr | .[]
     | {class: (.["+@classname"] // ""), name: (.["+@name"] // ""),
        st: (if has("failure") or has("error") then "fail" elif has("skipped") then "skip" else "pass" end),
        msg: (((.failure // .error) | txt | split("\n") | map(select(. != "")) | first) // ""),
        repro: ((((.failure // .error) | txt | split("\n") | map(select(test("Repro"))) | first) // "") | sub("^ *"; ""))}]
    | if length == 0 then error("no test case") else . end' <<<"$j" 2>/dev/null
}
count() { jq -r --arg s "$2" '[.[] | select(.st == $s)] | length' <<<"$1"; }
# list_fails <junit json> <label> : FAIL lines, first 10 + "+N more"
list_fails() {
  local n; n=$(count "$1" fail)
  jq -r '[.[] | select(.st == "fail")] | .[:10][] | "\(.name)" + (if .msg != "" then " – \(.msg)" else "" end) + (if .repro != "" then " | \(.repro)" else "" end)' <<<"$1" \
    | while IFS= read -r l; do printf '%s: %s\n' "$2" "$l"; done
  [ "$n" -le 10 ] || echo "$2: +$((n - 10)) more failing – see the Test Result page"
}

# ------------------------------------------------------------ what to expect --
CB=${CHART_BRANCH:-}; SF=${SPEC_FILE:-}
STAGES="lint unit snapshots schemas catalog coverage mutation"
{ [ -n "$CB" ] || [ -n "$SF" ]; } && STAGES="spec $STAGES"
[ -n "$SF" ] && STAGES="${STAGES/spec/spec generate}"

# ------------------------------------------------------------ header ---------
WHAT="helm-automation (no CHART_BRANCH)"; COMMIT=""; SUBJECT=""; PRN=""
if [ -n "$CB" ]; then
  WHAT="branch $CB"; [[ "$CB" =~ ^pr/([0-9]+)$ ]] && { PRN=${BASH_REMATCH[1]}; WHAT="PR #$PRN"; }
  CUT=$RD/chart-under-test.txt
  if [ ! -s "$CUT" ]; then inc "chart branch: $CUT missing – the code under test is not known (fetch failed or stage did not run)"
  else
    l=$(grep -m1 -E '^  (PR|branch): ' "$CUT")
    COMMIT=$(sed -nE 's/.* @ ([0-9a-f]{7,40}).*/\1/p' <<<"$l" | head -1)
    SUBJECT=$(sed -nE 's/.*@ [0-9a-f]+ +"(.*)"$/\1/p' <<<"$l" | head -1 | clean)
    [ -n "$COMMIT" ] || inc "chart branch: no tested commit in $CUT"
    grep -qiE 'conflict' "$CUT" && fail "chart branch: conflicts with main – $(grep -iE -m3 'conflict|^ +charts/' "$CUT" | clean)"
  fi
fi

# ------------------------------------------------------------ pr-checks stages --
STAGE_LINES=()
for s in $STAGES; do
  log=$RD/$s.log; line=""
  [ -f "$log" ] && line=$(grep -E "^STAGE $s: " "$log" | tail -1)
  rep=$(grep -A1 -E "^STAGE $s: " "$log" 2>/dev/null | sed -nE 's/^ +Repro: (.*)/\1/p' | tail -1)
  # every JUnit report of this stage, merged
  jall='[]'; jbad=""; jn=0
  for f in "$RD/junit-$s.xml" "$RD/junit-$s-"*.xml; do
    [ -e "$f" ] || continue; jn=$((jn + 1))
    if j=$(junit "$f"); then jall=$(jq -c --argjson a "$jall" '$a + .' <<<"$j"); else jbad+=" $(basename "$f")"; fi
  done
  nf=$(count "$jall" fail); np=$(count "$jall" pass); nk=$(count "$jall" skip)
  st=${line#"STAGE $s: "}
  case $st in
    "")  inc "stage $s: did not finish (no 'STAGE $s:' line in $s.log – timeout, abort or crash)"; STAGE_LINES+=("$s: did not finish") ; continue ;;
  esac
  [ -z "$jbad" ] || inc "stage $s: unreadable JUnit report:$jbad"
  case $st in
    PASSED*)
      if [ "$jn" = 0 ]; then inc "stage $s: log says PASSED but it wrote no JUnit report – not proven"
      elif [ "$nf" -gt 0 ]; then inc "stage $s: log says PASSED but its JUnit report has $nf failure(s) – results disagree"; fi
      STAGE_LINES+=("$s: passed ($np passed, $nk skipped)") ;;
    INCOMPLETE*)
      if [ "$s" = spec ]; then inc "spec: no spec – the change's new behaviour is not tested yet${rep:+ | Repro: $rep}"
      else inc "stage $s: INCOMPLETE"; fi
      STAGE_LINES+=("$s: INCOMPLETE") ;;
    "OUTPUT CHANGED"*)
      if [ -z "$CB" ]; then fail "snapshots: chart output changed on helm-automation itself"; fi
      if [ "$jn" = 0 ] || [ -n "$jbad" ] || [ "$nf" = 0 ]; then inc "snapshots: output changed but the changed profiles are not known (JUnit report missing or without a failure)"
      else
        ch=$(jq -r '[.[] | select(.st == "fail") | "\(.class | sub("^snapshots\\."; ""))/\(.name)"] | join(", ")' <<<"$jall")
        lim "snapshots: chart output changed in $nf profile(s) – review the diff: $ch"
      fi
      STAGE_LINES+=("$s: output changed ($nf of $((np + nf)) profiles)") ;;
    FAILED*)
      if [ "$s" = catalog ] && [ -n "$CB" ] && grep -q 'needs updating' <<<"$st"; then
        lim "catalog: the feature catalog on helm-automation needs updating – not caused by the PR"
        STAGE_LINES+=("$s: needs updating (ours, not the PR's)")
      else
        if [ "$nf" -gt 0 ]; then while IFS= read -r l; do fail "$l"; done < <(list_fails "$jall" "$s")
        else fail "stage $s: FAILED${rep:+ | Repro: $rep}"; fi
        STAGE_LINES+=("$s: FAILED ($nf failed, $np passed)")
      fi ;;
    *) inc "stage $s: unknown result '$(printf '%s' "$st" | clean)'"; STAGE_LINES+=("$s: unknown") ;;
  esac
done
[ -f "$RD/generated/NEEDS_REVIEW" ] && lim "generate: draft tests were generated – not in the suite until reviewed and committed"

# unit numbers for the summary line
UJ='[]'; for f in "$RD"/junit-unit*.xml; do [ -e "$f" ] && j=$(junit "$f") && UJ=$(jq -c --argjson a "$UJ" '$a + .' <<<"$j"); done
SECT[existing]="$(count "$UJ" pass) passed, $(count "$UJ" fail) failed ($(count "$UJ" skip) known-bug skips)"

# ------------------------------------------------------------ cluster stages --
opt_junit() {  # opt_junit <label> <glob...>
  local label=$1 f any=0 j; shift
  for f in "$@"; do
    [ -e "$f" ] || continue; any=1
    if ! j=$(junit "$f"); then inc "$label: unreadable JUnit report $(basename "$f")"; continue; fi
    if [ "$(count "$j" fail)" -gt 0 ]; then while IFS= read -r l; do fail "$l"; done < <(list_fails "$j" "$label")
    else STAGE_LINES+=("$label: passed ($(count "$j" pass) passed, $(count "$j" skip) skipped)"); fi
  done
  [ "$any" = 1 ] || { inc "$label: asked for, but no result (junit) – did not run or did not finish"; STAGE_LINES+=("$label: no result"); }
}
# C1: ci/scripts/origin-gate.sh refused to put this code on a real cluster -> <step>-refused.txt holds the reason.
# C1b: the image check (ci/scripts/image-gate.sh, in fresh-install.sh / cluster-upgrade.sh) writes the same file,
# its lines starting "image check REFUSED"; for the upgrade, a release can be refused while the others were tested.
# The asked-for test did not run: INCOMPLETE with that reason (never "passed", never a silent gap).
refused() {  # refused <step> <label> – true when the step was refused (reported)
  local f="$RD/$1-refused.txt"
  [ -f "$f" ] || return 1
  local why; why=$(head -c 400 "$f" | clean)
  inc "$why – the asked-for test did not run"
  case $why in "image check REFUSED"*) STAGE_LINES+=("$2: REFUSED (image not allowed, C1b)") ;; *) STAGE_LINES+=("$2: REFUSED (not proven uptycslabs code)") ;; esac
}
if yes_ "${FRESH_INSTALL_TESTS:-}"; then refused fresh-install "fresh install" || opt_junit "fresh install" "$RD/junit-fresh-install.xml"; fi
{ yes_ "${CLUSTER_TESTS:-}" || yes_ "${UPGRADE_TESTS:-}"; } && opt_junit "QA cluster" "$RD"/junit-cluster-[!s]*.xml
if yes_ "${UPGRADE_TESTS:-}"; then refused upgrade "QA cluster upgrade" || true; fi
# H4: ci/scripts/upgrade-matrix.sh writes upgrade-matrix.txt – one line per check "  <STATUS> upgrade.<chart>-<from> |
# <check>[: why]" and "-- <F> failed, <I> could not be checked, <W> warning(s) …". Read from there, NOT from the JUnit file:
# an INCOMPLETE check is a skipped JUnit case there, which opt_junit would count as "passed".
upgrade_matrix() {
  local f=$RD/upgrade-matrix.txt nf ni np=0 nw=0 gf=0 gi=0 l st rest
  [ -f "$f" ] || { inc "upgrade matrix: asked for, but no result (upgrade-matrix.txt) – did not run or did not finish"; STAGE_LINES+=("upgrade matrix: no result"); return; }
  read -r nf ni < <(sed -nE 's/^-- ([0-9]+) failed, ([0-9]+) could not be checked, .*/\1 \2/p' "$f" | tail -1)
  while IFS= read -r l; do
    [[ "$l" =~ ^\ \ (PASS|FAIL|INCOMPLETE|WARNING)\ +(upgrade\..*)$ ]] || continue
    st=${BASH_REMATCH[1]}; rest=${BASH_REMATCH[2]}
    case $st in
      PASS) np=$((np + 1)) ;;
      WARNING) nw=$((nw + 1)) ;;
      FAIL) gf=$((gf + 1)); fail "upgrade matrix: ${rest#upgrade.}" ;;
      INCOMPLETE) gi=$((gi + 1)); inc "upgrade matrix: ${rest#upgrade.} – not checked" ;;
    esac
  done < "$f"
  if [ -z "${nf:-}" ] || [ "$nf" != "$gf" ] || [ "$ni" != "$gi" ] || [ $((np + gf + gi + nw)) = 0 ]; then
    inc "upgrade matrix: upgrade-matrix.txt unreadable (summary says ${nf:-?} failed / ${ni:-?} not checked, lines show $gf / $gi)"
    STAGE_LINES+=("upgrade matrix: unreadable result"); return
  fi
  if [ "$gf" -gt 0 ]; then STAGE_LINES+=("upgrade matrix: $gf FAILED, $np passed")
  elif [ "$gi" -gt 0 ]; then STAGE_LINES+=("upgrade matrix: $gi not checked, $np passed")
  else STAGE_LINES+=("upgrade matrix: passed ($np checks, $nw warning(s) / known bug(s) – see upgrade-matrix.txt)"); fi
}
if yes_ "${UPGRADE_MATRIX:-}"; then refused upgrade-matrix "upgrade matrix" || upgrade_matrix; fi

# ------------------------------------------------------------ chart change? ---
# A PR / branch build changes behaviour unless the spec stage proved "no chart file changed".
CHANGE=no
if [ -n "$CB" ]; then
  CHANGE=yes; grep -q 'no chart file changed' "$RD/spec.log" 2>/dev/null && grep -q '^STAGE spec: PASSED' "$RD/spec.log" && CHANGE=no
fi

# ------------------------------------------------------------ validator (piece 5) --
VJ=$RD/validate/report.json
if [ -f "$VJ" ]; then
  if ! jq -e '(.result | type == "string") and (.summary | type == "object") and (.tests | type == "array")' "$VJ" >/dev/null 2>&1; then
    inc "validator: $VJ is not a valid validator report"; SECT[new]="unreadable"
  else
    vr=$(jq -r .result "$VJ"); vpr=$(jq -r '.pr // ""' "$VJ")
    [ -z "$PRN" ] || [ "$vpr" = "$PRN" ] || inc "validator: report is for PR $vpr, this build tests PR #$PRN"
    SECT[new]=$(jq -r '.summary | "\(.accepted) accepted, \(.rejected) rejected, \(.duplicates) duplicate(s) dropped"' "$VJ")
    SECT[code]=$(jq -r '.summary | "block sides \(.block_sides_covered)/\(.block_sides) covered · breaks \(.breaks_caught)/\(.breaks) caught (\(.breaks_no_output_change) no output change)"' "$VJ")
    case $vr in
      PASS) ;;
      FAIL) while IFS= read -r l; do fail "$l"; done < <(jq -r '
              (.tests[] | select(.status == "rejected") | "new test rejected (check \(.check)): \(.file | split("/") | last): \(.it) – \(.reason // "")"),
              (.existing[]?.cases[]? | select(.result == "WEAKENED") | "existing test weakened: \(.file): \(.it) – \(.issues | join("; "))")' "$VJ" | head -10)
            [ "${#FAILS[@]}" -gt 0 ] || fail "validator: FAIL" ;;
      GAPS) while IFS= read -r l; do inc "$l"; done < <(jq -r '
              (.mutations[] | select(.status == "SURVIVED") | "gap: break survived – \(.chart) \(.file)\(if .line then ":\(.line)" else "" end) \(.kind): \(.change)"),
              (.blocks[] | select(.status == "NOT COVERED") | "gap: no test takes \(.chart) \(.file):\(.line) {{ \(.condition) }} side \(.side)"),
              (.promises[] | select(.covered | not) | "gap: promise without a test – [spec \(.kind) \(.n)] \(.line)")' "$VJ" | head -10) ;;
      *) inc "validator: $vr – $(jq -r '(.errors // []) | join("; ")' "$VJ")" ;;
    esac
    jq -e '[.existing[]?.cases[]? | select(.result == "CHANGED")] | length > 0' "$VJ" >/dev/null 2>&1 && \
      while IFS= read -r l; do lim "$l"; done < <(jq -r '.existing[].cases[] | select(.result == "CHANGED") | "existing test changed: \(.file): \(.it)"' "$VJ")
  fi
elif [ "$CHANGE" = yes ]; then
  why=$(head -1 "$RD/validate/skipped.txt" 2>/dev/null | clean); why=${why:-"validator did not run in this build (Validate stage missing, aborted or timed out)"}
  inc "new behaviour not proven: $why"; SECT[new]="not run: $why"
else SECT[new]="none (no chart change)"; fi

# ------------------------------------------------------------ AI plan (piece 7, schema 1) --
AJ=$RD/ai/result.json; PLAN_CLUSTER=0
if [ -f "$AJ" ]; then
  if ! jq -e '.schema == 1 and (.status | IN("done","limit_reached","error")) and (.rows | type == "array")
              and all(.rows[]; (.id | type == "string") and (.level | IN("render","cluster")) and (.status | IN("written","not_written","not_checkable")))' "$AJ" >/dev/null 2>&1; then
    inc "AI: $AJ does not follow schema 1 (ci/PR_AUTOMATION_PLAN.md section 17)"; SECT[ai]="unreadable result"
  else
    ac=$(jq -r '.commit // ""' "$AJ")
    [ -z "$COMMIT" ] || [[ "$ac" == "$COMMIT"* ]] || [[ "$COMMIT" == "$ac"* ]] || inc "AI: result is for commit ${ac:-?}, this build tests $COMMIT (stale)"
    SECT[ai]=$(jq -r '"model \(.model // "?"), \(.rounds // 0) round(s), \(.status)" + (if .status == "limit_reached" then " (\(.limit // "?") limit)" else "" end)' "$AJ")
    case $(jq -r .status "$AJ") in
      error) inc "AI: error – $(jq -r '.error // "?"' "$AJ")" ;;
      limit_reached) inc "AI: $(jq -r '.limit // "?"' "$AJ") limit reached" ;;
    esac
    while IFS= read -r l; do inc "$l"; done < <(jq -r '.rows[] | select(.status == "not_written") | "scenario \(.id) not written: \(.scenario // "") \(if .reason then "– \(.reason)" else "" end)"' "$AJ")
    while IFS= read -r l; do lim "$l"; done < <(jq -r '.rows[] | select(.status == "not_checkable") | "scenario \(.id) not checkable here: \(.reason // .scenario // "")"' "$AJ")
    while IFS= read -r l; do fail "$l"; done < <(jq -r '(.description_mismatch // [])[] | "code does not do what the description says: \(.claim) – \(.finding)"' "$AJ")
    while IFS= read -r l; do fail "$l"; done < <(jq -r '(.behaviour_changes // [])[] | select(.declared != true) | "this PR changes existing behaviour (not said in the description): \(.test) – \(.note // "")"' "$AJ")
    while IFS= read -r l; do lim "$l"; done < <(jq -r '(.behaviour_changes // [])[] | select(.declared == true) | "existing test \(.test) changed on purpose – \(.note // "")"' "$AJ")
    PLAN_CLUSTER=$(jq -r '[.rows[] | select(.level == "cluster" and .status == "written")] | length' "$AJ")
    SECT[scen]=$(jq -r '[.rows[] | {t: (.type // "?"), ok: (.status == "written")}] | group_by(.t) | map("\(.[0].t) \([.[] | select(.ok)] | length)/\(length)") | join(" · ")' "$AJ")
  fi
elif [ "$CHANGE" = yes ]; then SECT[ai]="not used (no ai/result.json – optional, C2)"   # proof = validator PASS (C2)
else SECT[ai]="not needed (no chart change)"; fi

# ------------------------------------------------------------ cluster scenarios (piece 6) --
CS=$RD/cluster-scenarios.txt
if [ -f "$CS" ]; then
  n=$(sed -nE 's/^== Cluster scenarios \(([0-9]+),.*/\1/p' "$CS" | head -1)
  RX='^  (PROVED|FAILS ON PR|PASSES ON MAIN|DIFFERS ON MAIN|INVALID|SKIPPED|INCOMPLETE) +(.*)$'
  got=0; lines=()
  while IFS= read -r l; do
    if [[ "$l" =~ $RX ]]; then got=$((got + 1)); stt=${BASH_REMATCH[1]}; nm=$(printf '%s' "${BASH_REMATCH[2]}" | clean)
      IFS= read -r why; why=$(printf '%s' "$why" | clean); lines+=("$nm $stt")
      case $stt in
        PROVED) ;;
        SKIPPED) lim "cluster scenario $nm not run: $why" ;;
        INCOMPLETE) inc "cluster scenario $nm: no verdict – $why" ;;
        *) fail "cluster scenario $nm: $stt – $why" ;;
      esac
    fi
  done < <(sed -n '/^== Cluster scenarios/,/^-- summary/p' "$CS")
  if [ -z "$n" ] || [ "$got" != "$n" ] || [ "$n" = 0 ]; then inc "cluster scenarios: $CS unreadable (expected ${n:-?} scenario(s), found $got)"; fi
  SECT[cluster]=$(printf '%s · ' "${lines[@]+"${lines[@]}"}" | sed 's/ · $//')
else
  why=$(head -1 "$RD/cluster-scenarios-skipped.txt" 2>/dev/null | clean); SECT[cluster]="not run${why:+: $why}"
  [ "$PLAN_CLUSTER" -gt 0 ] && inc "cluster scenarios: the plan has $PLAN_CLUSTER cluster scenario(s), but none ran${why:+ – $why}"
fi
ORIG=$(sed -nE 's/^  origin: +((upstream|fork) .*)$/\1/p' "$RD/chart-under-test.txt" 2>/dev/null | head -1 | clean)
[ -z "$ORIG" ] || SECT[cluster]+=" · origin $ORIG"

# ------------------------------------------------------------ Jenkins result so far --
case $JR in
  ""|SUCCESS) ;;
  FAILURE) [ "${#FAILS[@]}" -gt 0 ] || fail "Jenkins marked the build FAILURE for a reason not in the result files – see the console log" ;;
  UNSTABLE) [ $(( ${#FAILS[@]} + ${#INCS[@]} + ${#LIMS[@]} )) -gt 0 ] || inc "Jenkins marked the build UNSTABLE for a reason not in the result files – see the console log" ;;
  ABORTED) inc "build was aborted" ;;
  *) inc "unknown Jenkins result '$(printf '%s' "$JR" | clean)'" ;;
esac
# no expected input at all = nothing proven
# shellcheck disable=SC2010  # our own file names (no spaces / newlines)
[ -n "$(ls -A "$RD" 2>/dev/null | grep -vE '^(report|slack)')" ] || inc "no result files in $RD – nothing ran"

# ------------------------------------------------------------ result ---------
if   [ "${#FAILS[@]}" -gt 0 ]; then R=FAIL; RC=1
elif [ "${#INCS[@]}" -gt 0 ];  then R=INCOMPLETE; RC=3
elif [ "${#LIMS[@]}" -gt 0 ];  then R="PASS WITH LIMITATIONS"; RC=4
else R=PASS; RC=0; fi

TITLE="$WHAT${SUBJECT:+ \"$SUBJECT\"}${COMMIT:+ @ ${COMMIT:0:7}}"
{
  printf '%s        RESULT: %s\n' "$TITLE" "$R"
  printf '  %-15s %s\n' "existing tests" "${SECT[existing]}" "new tests" "${SECT[new]}" \
    "scenarios" "${SECT[scen]:-not planned (no AI plan)}" "changed code" "${SECT[code]:-not measured in this build}" \
    "cluster" "${SECT[cluster]}" "AI" "${SECT[ai]}"
  printf '  %-15s %s\n' "stages" "$(printf '%s · ' "${STAGE_LINES[@]+"${STAGE_LINES[@]}"}" | sed 's/ · $//')"
  sect() { local h=$1; shift; [ $# -gt 0 ] || { printf '  %-15s none\n' "$h"; return; }; printf '  %s (%d)\n' "$h" "$#"; printf '    - %s\n' "$@"; }
  sect "failures" "${FAILS[@]+"${FAILS[@]}"}"
  sect "incomplete" "${INCS[@]+"${INCS[@]}"}"
  sect "limitations" "${LIMS[@]+"${LIMS[@]}"}"
  [ -z "${BUILD_URL:-}" ] || printf '  %-15s %s\n' "build" "$BUILD_URL"
} > "$RD/report.txt"
arr() { printf '%s\n' "$@" | jq -R -s -c 'split("\n") | map(select(. != ""))'; }
jq -n --arg r "$R" --arg title "$TITLE" --arg pr "$PRN" --arg commit "$COMMIT" --arg branch "$CB" --arg url "${BUILD_URL:-}" \
  --argjson f "$(arr "${FAILS[@]+"${FAILS[@]}"}")" --argjson i "$(arr "${INCS[@]+"${INCS[@]}"}")" --argjson l "$(arr "${LIMS[@]+"${LIMS[@]}"}")" \
  --argjson st "$(arr "${STAGE_LINES[@]+"${STAGE_LINES[@]}"}")" \
  '{result: $r, title: $title, pr: (if $pr == "" then null else ($pr | tonumber) end), commit: $commit, chart_branch: $branch,
    build_url: $url, failures: $f, incomplete: $i, limitations: $l, stages: $st}' > "$RD/report.json" || exit 2
echo "$R" > "$RD/report-result.txt"
cat "$RD/report.txt"

# ------------------------------------------------------------ Slack payload ---
# PR / branch builds always; helm-automation builds only on FAIL (decision 2026-12-18). Text written by others
# (PR title, test names) is escaped: & < > – so no @channel, no hidden link. At most ~3000 characters.
if yes_ "${SLACK_NOTIFY:-true}" && { [ -n "$CB" ] || [ "$R" = FAIL ]; }; then
  esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }
  icon=$(case $R in PASS) echo ":large_green_circle:";; FAIL) echo ":red_circle:";; *) echo ":large_yellow_circle:";; esac)
  body=$(esc < "$RD/report.txt")
  if [ "${#body}" -gt 2800 ]; then body="${body:0:2800}"$'\n'"… cut – full report in the build"; fi
  head="$icon *$(printf '%s' "$R" | esc)* – $(printf '%s' "$TITLE" | esc)"
  jq -n --arg t "$head"$'\n```\n'"$body"$'\n```' '{text: $t}' > "$RD/slack.json" || exit 2
  echo "(Slack message written: $RD/slack.json)"
else
  echo "(no Slack message: $([ "${SLACK_NOTIFY:-true}" = false ] && echo "SLACK_NOTIFY off" || echo "helm-automation build, result $R"))"
fi
exit "$RC"
