#!/usr/bin/env bash
# =============================================================================
# regression-message.sh – the ONE Slack message of a Helm-regression run, for the whole group: plain words, only facts that are
# in the recorded results. Sent after every run (all good / needs a look / problem / did not finish), so a morning without
# a message means: the job did not run, or Slack was not reachable.
#
# "All good" is written only when everything agrees: every check PASS, the upgrade report without a failure or a gap (or
# the upgrade test switched off), and Jenkins' own result SUCCESS. Anything missing or contradicting -> a red message.
#
# Usage (repo root, CI tool image, needs jq):  ci/scripts/regression-message.sh
# Reads:  OUT/result.json (regression.sh) · OUT/upgrade-matrix/upgrade-matrix.txt (upgrade-matrix.sh)
# Env:    JOB_RESULT  Jenkins' result: SUCCESS | UNSTABLE | FAILURE | ABORTED
#         UM_STATE    how the upgrade test ended: passed | yellow | red (exit 0 / 3 / 1) · error (exit 2) · started (cut
#                     off in the middle) · none (never started) · off (UPGRADE_MATRIX unticked)
#         MAIN_REPO   (optional) https://github.com/<owner>/<repo>.git: PR numbers become links · BUILD_URL (optional)
#         OUT         (ci-results/regression)
# Writes: OUT/slack.json ({"text": …}), at most 6 lines per part. Exit: 0 written · 2 could not write
# =============================================================================
set -uo pipefail
OUT=${OUT:-ci-results/regression}; MSG="$OUT/slack.json"; J="$OUT/result.json"; U="$OUT/upgrade-matrix/upgrade-matrix.txt"
JOB=${JOB_RESULT:-unknown}; UM=${UM_STATE:-none}
G=":large_green_circle:"; Y=":large_yellow_circle:"; R=":red_circle:"
mkdir -p "$OUT" && rm -f "$MSG" || { echo "ERROR: cannot write in $OUT" >&2; exit 2; }

WEB=""; [[ "${MAIN_REPO:-}" =~ ^(https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+)$ ]] && WEB=${BASH_REMATCH[1]%.git}
esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }          # text from files: no @channel, no hidden link
SEV=0; worse() { [ "$SEV" -ge "$1" ] || SEV=$1; }                 # 0 good · 1 needs a look · 2 problem
most6() { head -6 <<<"$1"; local n; n=$(grep -c . <<<"$1"); [ "$n" -le 6 ] || echo "• … and $((n - 6)) more in the build"; }
stopped() { if [ "$JOB" = ABORTED ]; then echo "the run was stopped (by a person or the time limit)"; else echo "it could not run to the end"; fi; }

# ---- the checks
what() { case "$1" in lint) echo "chart is written correctly" ;; unit) echo "our test cases" ;; snapshots) echo "YAML the charts produce" ;;
  schemas) echo "YAML is valid for Kubernetes" ;; catalog) echo "list of merged PRs" ;; coverage) echo "enough tests for the charts" ;; esac; }
CHECKS_OK=""; LINES=""; MAIN=""; PASSED=0; ALL=0
if jq -e '(.main | type == "string" and test("^[0-9a-f]{7,}$")) and (.checks | type == "array" and length > 0) and
    all(.checks[]; (.check | IN("lint", "unit", "snapshots", "schemas", "catalog", "coverage")) and
      (.status | IN("PASS", "INFRA", "FLAKY", "SUITE", "BROKEN", "BEHIND", "INCOMPLETE")))' "$J" > /dev/null 2>&1; then
  CHECKS_OK=1; MAIN=$(jq -r '.main[0:7]' "$J"); [ -z "$WEB" ] || MAIN="<$WEB/commit/$(jq -r .main "$J")|$MAIN>"
  while IFS=$'\t' read -r c st who cannot; do
    ALL=$((ALL + 1)); n=""; [[ "$who" =~ ^PR\ \#([0-9]+)$ ]] && n=${BASH_REMATCH[1]}
    pr=$(esc <<<"$who"); [ -z "$n" ] || [ -z "$WEB" ] || pr="<$WEB/pull/$n|PR #$n>"
    dev="the developer of $pr and QA"; e=$R
    case "$st" in
      PASS) PASSED=$((PASSED + 1)); continue ;;
      BROKEN) worse 2; say="fails since $pr; before it, this check passed"; [ "$cannot" = no ] || say="cannot run since $pr (for example, a chart no longer renders); before it, this check ran"
              do="$dev: is it a bug in the PR, or does our test need an update?" ;;
      BEHIND) worse 1; e=$Y
              if [ "$cannot" = yes ]; then say="cannot run since $pr (for example, a chart no longer renders)"; do="$dev: check the PR"
              else say="different since $pr, which is not in our test suite yet"
                do="QA: check the change, then update our suite"; [ -z "$n" ] || do="QA: run Helm-add-to-suite with PR_NUMBER = $n and PUBLISH ticked"; fi ;;
      FLAKY) worse 1; e=$Y; say="failed once, passed when repeated on the same code"; do="Helm-automation team: find the unstable test" ;;
      SUITE) worse 2; say="fails because of our own suite, not because of a new PR"; do="Helm-automation team: fix the suite" ;;
      INFRA) worse 2; say="could not be completed (tool or setup problem), so its result is unknown"; do="Helm-automation team: see the build log" ;;
      INCOMPLETE) worse 2; say="fails, but the PR that caused it was not found"; do="Helm-automation team: see the build log" ;;
    esac
    LINES+="• $e *$c* ($(what "$c")): $say"$'\n'"      Next: $do"$'\n'
  done < <(jq -r '.checks[] | [.check, .status, (if (.who // "") == "" then "an unknown change" else .who end),
             (if ((.detail // "") | contains("cannot run at all")) then "yes" else "no" end)] | @tsv' "$J")
  names=$(jq -r '[.checks[] | select(.status == "PASS") | .check] | join(", ")' "$J")
  checks="*Checks: $PASSED of $ALL passed*${names:+ ($names)}"
  [ -z "$LINES" ] || checks+=$'\n'"${LINES%$'\n'}"
else
  worse 2; checks="*Checks: no result* – $(stopped), so nothing is known about the latest main"
fi

# ---- the upgrade test
plain() { case "$1" in
  "upgrade to this build"*) echo "the upgrade failed" ;; "upgraded to "*) echo "the new version was not active after the upgrade" ;;
  "healthy after upgrade") echo "pods not healthy after the upgrade" ;; "nothing left from "*) echo "old objects were left behind" ;;
  "customer settings still used after upgrade") echo "customer settings were lost by the upgrade" ;;
  "customer settings still used after rollback") echo "customer settings were lost by going back to the old version" ;;
  "rollback to "*) echo "going back to the old version failed" ;; "healthy after rollback") echo "pods not healthy after going back to the old version" ;;
  *) echo "failed at: $1" ;; esac; }
up=""; f=""; i=""; w=""; from=""
if [[ "$(tail -1 "$U" 2>/dev/null)" =~ ^--\ ([0-9]+)\ failed,\ ([0-9]+)\ could\ not\ be\ checked,\ ([0-9]+)\ warning ]]; then
  f=${BASH_REMATCH[1]}; i=${BASH_REMATCH[2]}; w=${BASH_REMATCH[3]}
  from=$(sed -nE 's/^  ([a-z0-9-]+): this build ([^ ;]+); from ([^ ].*)$/• \1: from \3 to latest main/p' "$U" | sed -E 's/([0-9]) ([0-9])/\1, \2/g' | esc)
fi
problems() {   # one line per FAIL / INCOMPLETE of the report: "• <chart> from <version>: …"
  local kind cls rest cas why
  while read -r kind rest; do
    cls=${rest%% | *}; rest=${rest#* | }; cas=${rest%%: *}; why=${rest#*: }; cls=${cls#upgrade.}
    [[ "$cls" =~ ^([a-z0-9-]*[a-z0-9])-([0-9].*)$ ]] && cls="${BASH_REMATCH[1]} from ${BASH_REMATCH[2]}"
    if [ "$kind" = FAIL ]; then echo "• $R $cls: $(plain "$cas")"; else echo "• $Y $cls: not tested (at: $cas) – ${why:0:160}"; fi | esc
  done < <(grep -E '^  (FAIL|INCOMPLETE) ' "$U" | sort -s -k1,1)
}
notes() { [ "${w:-0}" = 0 ] || echo $'\n'"• $w known issue(s) / warning(s) noted (not failures), see the build"; }
case "$UM:${f:+$([ "$f" -gt 0 ] && echo red || { [ "$i" -gt 0 ] && echo yellow || echo passed; })}" in
  off:*) up="*Upgrade test: switched off for this run*" ;;
  passed:passed) if [ -n "$from" ]; then up="*Upgrade test: passed*"$'\n'"$from$(notes)"
                 else worse 2; up="*Upgrade test: no result* – the report names no version"; fi ;;
  red:red) worse 2; up="*Upgrade test: $f failed$([ "$i" = 0 ] || echo ", $i not tested")*"$'\n'"$(most6 "$(problems)")"
           up+=$'\n'"      Next: Helm-automation team: find the cause in the build log (this test cannot name the PR)" ;;
  yellow:yellow) worse 1; up="*Upgrade test: no failure, but $i could not be tested*"$'\n'"$(most6 "$(problems)")"
           up+=$'\n'"      Next: Helm-automation team: see the build log" ;;
  none:*) worse 2; up="*Upgrade test: not started*" ;;
  *) worse 2; up="*Upgrade test: no result* – $(stopped)" ;;
esac

# ---- the headline; Jenkins' own result can only make it worse
extra=""
case "$JOB:$SEV" in
  SUCCESS:0|UNSTABLE:1|FAILURE:2|ABORTED:2) ;;
  *:2) ;;
  *) worse 2; extra="The build ended $(esc <<<"$JOB"), which does not match the results above: please open the build log." ;;
esac
done_all=""; [ -n "$CHECKS_OK" ] && [[ "$UM" =~ ^(passed|yellow|red|off)$ ]] && done_all=1
case "$SEV" in
  0) head="$G *Helm-regression: all good*" ;;
  1) head="$Y *Helm-regression: something needs a look*" ;;
  *) head="$R *Helm-regression: problem found*"; [ -n "$done_all" ] || head="$R *Helm-regression: the run did not finish*" ;;
esac
text="$head"
[ -z "$MAIN" ] || text+=$'\n'"Tested: latest company main ($MAIN) with our test suite"
text+=$'\n\n'"$checks"$'\n\n'"$up"
[ -z "$extra" ] || text+=$'\n\n'"$extra"
[ -z "${BUILD_URL:-}" ] || text+=$'\n\n'"Build: $BUILD_URL"
jq -n --arg t "$text" '{text: $t}' > "$MSG" || { rm -f "$MSG"; echo "ERROR: could not write $MSG" >&2; exit 2; }
echo "Slack message written: $MSG"
