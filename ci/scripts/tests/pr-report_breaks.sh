#!/usr/bin/env bash
# =============================================================================
# Proves the report tests can FAIL: breaks ci/scripts/pr-report.sh on purpose, one
# rule at a time, in a COPY (the real files are never touched), and runs the tests that must notice it.
# Every break must be CAUGHT.
#
# Run (from the repo root, ~10 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/pr-report_breaks.sh          # add a part of a break description to run only those
# =============================================================================
set -uo pipefail
TESTS=ci/scripts/tests/pr-report_test.sh
[ -f ci/scripts/pr-report.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
ONLY=${1:-}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()
# brk <what it breaks> <tests to run (name part)> <pr-report.sh> <exact old text> <new text>
brk() {
  local what=$1 filter=$2 file=$3 old=$4 new=$5 src rest n=0
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  rm -rf "$TMP/s"; mkdir -p "$TMP/s"; cp ci/scripts/pr-report.sh "$TMP/s/"
  src=$(<"ci/scripts/$file"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$TMP/s/$file"
  RUN_SCRIPT="$TMP/s/pr-report.sh" timeout 900 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter': $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   ($(grep -m1 '^FAIL  ' "$TMP/out" | cut -c7-))"; CAUGHT=$((CAUGHT + 1)); fi
}
R=pr-report.sh
# --- result order
brk "FAIL no longer beats INCOMPLETE" "[result]" $R 'if   [ "${#FAILS[@]}" -gt 0 ]; then R=FAIL; RC=1' 'if   [ "${#FAILS[@]}" -gt 0 ] && [ "${#INCS[@]}" = 0 ]; then R=FAIL; RC=1'
brk "INCOMPLETE no longer beats limitations" "[result]" $R 'elif [ "${#INCS[@]}" -gt 0 ];  then R=INCOMPLETE; RC=3' 'elif [ "${#INCS[@]}" -gt 0 ] && [ "${#LIMS[@]}" = 0 ];  then R=INCOMPLETE; RC=3'
brk "limitations ignored (PASS instead of PASS WITH LIMITATIONS)" "[section 5]" $R 'elif [ "${#LIMS[@]}" -gt 0 ];  then R="PASS WITH LIMITATIONS"; RC=4' 'elif false; then :'
brk "PWL exit code 0 (Jenkins would stay green)" "[result] snapshot" $R 'R="PASS WITH LIMITATIONS"; RC=4' 'R="PASS WITH LIMITATIONS"; RC=0'
# --- stages
brk "missing STAGE line counted as passed" "STAGE line (killed)" $R '"")  inc "stage $s: did not finish' '"")  STAGE_LINES+=("x"); continue; inc "stage $s: did not finish'
brk "PASSED without JUnit accepted" "without a JUnit" $R 'if [ "$jn" = 0 ]; then inc "stage $s: log says PASSED but it wrote no JUnit report' 'if false; then inc "x'
brk "log/JUnit contradiction ignored" "results disagree" $R 'elif [ "$nf" -gt 0 ]; then inc "stage $s: log says PASSED but its JUnit' 'elif false; then inc "stage $s: log says PASSED but its JUnit'
brk "unreadable JUnit ignored" "malformed JUnit" $R '[ -z "$jbad" ] || inc "stage $s: unreadable JUnit report:$jbad"' ':'
brk "JUnit with zero cases accepted" "zero test cases" $R '| if length == 0 then error("no test case") else . end' '| .'
brk "unknown STAGE word passes" "unknown STAGE" $R '*) inc "stage $s: unknown result' '*) lim "stage $s: unknown result'
brk "spec INCOMPLETE no longer incomplete" "no spec" $R 'if [ "$s" = spec ]; then inc "spec: no spec' 'if [ "$s" = spec ]; then lim "spec: no spec'
brk "snapshot change on helm-automation not a failure" "on helm-automation itself" $R 'if [ -z "$CB" ]; then fail "snapshots: chart output changed on helm-automation itself"; fi' ':'
brk "changed snapshot profiles not named" "naming the profiles" $R 'lim "snapshots: chart output changed in $nf profile(s) – review the diff: $ch"' 'lim "snapshots: chart output changed"'
brk "catalog on a PR is a failure again" "not its fault" $R 'if [ "$s" = catalog ] && [ -n "$CB" ] && grep' 'if false && grep'
brk "failing tests no longer named" "names test + repro" $R 'if [ "$nf" -gt 0 ]; then while IFS= read -r l; do fail "$l"; done < <(list_fails "$jall" "$s")' 'if false; then :'
brk "repro dropped from failure lines" "repro" $R '+ (if .repro != "" then " | \(.repro)" else "" end)' ''
brk "no '+N more' after 10 failures" "55 failing" $R '[ "$n" -le 10 ] || echo "$2: +$((n - 10)) more failing – see the Test Result page"' ':'
brk "conflict with main not a failure" "conflicts with main" $R "grep -qiE 'conflict' \"\$CUT\" && fail" "grep -qiE 'conflict' \"\$CUT\" && lim"
brk "missing chart-under-test accepted" "chart-under-test.txt" $R 'if [ ! -s "$CUT" ]; then inc' 'if [ ! -s "$CUT" ]; then lim'
brk "fresh install asked but missing accepted" "FRESH_INSTALL_TESTS" $R '[ "$any" = 1 ] || { inc "$label: asked for' '[ "$any" = 1 ] || { lim "$label: asked for'
brk "empty folder passes" "empty results folder" $R '|| inc "no result files in $RD – nothing ran"' '|| true'
# --- proof (decision 2)
brk "PR without validator passes" "validator not run" $R '  inc "new behaviour not proven: $why"; SECT[new]' '  lim "new behaviour not proven: $why"; SECT[new]'
brk "skip reason not shown" "skipped with a reason (validate" $R 'why=$(head -1 "$RD/validate/skipped.txt" 2>/dev/null | clean); why=${why:-' 'why=""; why=${why:-'
brk "planned cluster row without scenarios accepted" "cluster row but no scenario" $R '[ "$PLAN_CLUSTER" -gt 0 ] && inc' '[ "$PLAN_CLUSTER" -gt 0 ] && lim'
brk "origin not shown" "origin line" $R '[ -z "$ORIG" ] || SECT[cluster]+=" · origin $ORIG"' ':'
brk "tests/docs-only PR still needs proof" "only tests/docs" $R 'grep -q '"'"'no chart file changed'"'"' "$RD/spec.log" 2>/dev/null && grep -q '"'"'^STAGE spec: PASSED'"'"' "$RD/spec.log" && CHANGE=no' ':'
brk "C2: missing AI plan required again" "[C2]" $R 'then SECT[ai]="not used (no ai/result.json – optional, C2)"' 'then inc "new behaviour not proven: no scenario plan"; SECT[ai]="not used (no ai/result.json – optional, C2)"'
brk "C2: missing AI plan made a limitation" "[C2]" $R 'then SECT[ai]="not used (no ai/result.json – optional, C2)"' 'then lim "no AI plan"; SECT[ai]="not used (no ai/result.json – optional, C2)"'
brk "C2: AI section not shown when missing" "[C2]" $R 'then SECT[ai]="not used (no ai/result.json – optional, C2)"' 'then SECT[ai]=""'
brk "C2: present AI result skipped (treated as missing)" "[C2]" $R 'AJ=$RD/ai/result.json; PLAN_CLUSTER=0' 'AJ=$RD/ai/none.json; PLAN_CLUSTER=0'
brk "C2: validator PASS not enough (PASS case made incomplete)" "[C2]" $R '      PASS) ;;' '      PASS) inc "validator PASS is not enough" ;;'
brk "C1b: image refusal labelled as origin refusal" "[C1b] fresh install refused" $R 'case $why in "image check REFUSED"*) STAGE_LINES+=("$2: REFUSED (image not allowed, C1b)") ;;' 'case $why in NEVER*) ;;'
brk "C1b: image refusal accepted as limitation" "[C1b]" $R '  inc "$why – the asked-for test did not run"' '  lim "$why – the asked-for test did not run"'
brk "validator GAPS accepted" "GAPS" $R 'GAPS) while IFS= read -r l; do inc "$l"; done' 'GAPS) while IFS= read -r l; do lim "$l"; done'
brk "validator FAIL not a failure" "sc-01 fails on the PR" $R 'FAIL) while IFS= read -r l; do fail "$l"; done' 'FAIL) while IFS= read -r l; do lim "$l"; done'
brk "validator ERROR accepted" "validator ERROR" $R '*) inc "validator: $vr' '*) lim "validator: $vr'
brk "malformed validator report accepted" "malformed validator" $R 'inc "validator: $VJ is not a valid validator report"' 'lim "x"'
brk "validator for another PR accepted" "another PR" $R '|| inc "validator: report is for PR' '|| lim "validator: report is for PR'
brk "AI schema not checked" "schema 1" $R 'if ! jq -e '"'"'.schema == 1 and' 'if ! jq -e '"'"'true or'
brk "stale AI result accepted" "another commit" $R '|| inc "AI: result is for commit' '|| lim "AI: result is for commit'
brk "AI limit reached accepted" "cost limit" $R 'limit_reached) inc "AI:' 'limit_reached) lim "AI:'
brk "AI rows not written accepted" "row not written" $R '< <(jq -r '"'"'.rows[] | select(.status == "not_written")' '< <(true; jq -r '"'"'.rows[] | select(.status == "NONE")'
brk "description mismatch not a failure" "contradicts the description" $R 'do fail "$l"; done < <(jq -r '"'"'(.description_mismatch' 'do lim "$l"; done < <(jq -r '"'"'(.description_mismatch'
brk "undeclared behaviour change not a failure" "does not say so" $R 'select(.declared != true) | "this PR changes' 'select(.declared == "never") | "this PR changes'
brk "scenario failures accepted" "FAILS ON PR" $R '*) fail "cluster scenario $nm: $stt' '*) lim "cluster scenario $nm: $stt'
brk "scenario INCOMPLETE accepted" "kind cluster fails" $R 'INCOMPLETE) inc "cluster scenario' 'INCOMPLETE) lim "cluster scenario'
brk "scenario SKIPPED ignored" "fork" $R 'SKIPPED) lim "cluster scenario $nm not run: $why" ;;' 'SKIPPED) ;;'
brk "scenario count not checked" "count does not match" $R 'if [ -z "$n" ] || [ "$got" != "$n" ] || [ "$n" = 0 ]; then inc' 'if [ -z "$n" ] || [ "$n" = 0 ]; then inc'
# --- Jenkins result only worse
brk "Jenkins FAILURE improved" "says FAILURE" $R 'FAILURE) [ "${#FAILS[@]}" -gt 0 ] || fail' 'FAILURE) [ "${#FAILS[@]}" -gt 0 ] || lim'
brk "Jenkins UNSTABLE turned green" "says UNSTABLE" $R 'UNSTABLE) [ $(( ${#FAILS[@]} + ${#INCS[@]} + ${#LIMS[@]} )) -gt 0 ] || inc' 'UNSTABLE) true || inc'
brk "ABORTED accepted" "ABORTED" $R 'ABORTED) inc "build was aborted" ;;' 'ABORTED) ;;'
brk "unknown Jenkins result accepted" "unknown Jenkins" $R '*) inc "unknown Jenkins result' '*) lim "unknown Jenkins result'
brk "superseded build still reported" "NOT_BUILT" $R 'if [ "$JR" = NOT_BUILT ]; then echo' 'if false; then echo'
brk "old slack.json kept" "old report files" $R 'rm -f "$RD/report.txt" "$RD/report.json" "$RD/report-result.txt" "$RD/slack.json"' 'rm -f "$RD/report.txt" "$RD/report.json" "$RD/report-result.txt"'
# --- Slack payload
brk "Slack: < > not escaped" "[slack]" $R 'gsub("<"; "&lt;") | gsub(">"; "&gt;")' '.'
brk "Slack: @channel can ping" "hostile PR title" $R 'gsub("@"; "@\u200b")' '.'
brk "Slack: backticks kept" "hostile PR title" $R 'gsub("`"; "\u0027")' '.'
brk "Slack: failure lines not made safe" "hostile test name" $R '(plain | cut($c) | esc)' '(plain | cut($c))'
brk "Slack: cut after escaping (half &amp;)" "lines full of &" $R '(plain | cut($c) | esc)' '(plain | esc | cut($c))'
brk "Slack: no size limit" "lines full of &" $R 'select(length <= 2800)' 'select(true)'
brk "Slack: left-out failures not said" "ten very long" $R '(if length > $n then "… +\(length - $n) more in the build" else empty end)' 'empty'
brk "Slack: cut line does not say so" "ten very long" $R '.[:$n] + "…"' '.[:$n]'
brk "Slack: Repro command in the message" "failing test on helm-automation" $R 'def plain: split(" | Repro")[0]' 'def plain: .'
brk "Slack: failures not listed" "failing test on helm-automation" $R '($rep[0].failures | list(":x: *Failed*"; $n; $c)),' ''
brk "Slack: unchecked things not listed" "validator did not run" $R '($rep[0].incomplete | list(":warning: *Could not be checked*"; $n; $c)),' ''
brk "Slack: things to look at not listed" "exact short message" $R '($rep[0].limitations | list(":eyes: *Please look*"; $n; $c)),' ''
brk "Slack: INCOMPLETE called passed" "no verdict yet" $R '"INCOMPLETE": "not finished, no verdict yet"' '"INCOMPLETE": "everything passed"'
brk "Slack: FAIL shown yellow" "failing test on helm-automation" $R ', "FAIL": ":red_circle:"}' '}'
brk "Slack: failed tests with a check mark" "failing test on helm-automation" $R 'if $uf > 0 then ":x:"' 'if false then ":x:"'
brk "Slack: no unit results shown as 0 failed" "no unit test results" $R 'if $up + $uf == 0 then' 'if false then'
brk "Slack: untested behaviour not said" "validator did not run" $R 'elif $change == "yes" then ":white_circle: New behaviour: not tested"' 'elif false then ""'
brk "Slack: rejected / gaps with a check mark" "'New tests'" $R '"FAIL": ":x:"}[$v.r] // ":warning:")' '"FAIL": ":white_check_mark:"}[$v.r] // ":white_check_mark:")'
brk "Slack: fresh install counted though not asked" "not asked for or refused" $R 'yes_ "${FRESH_INSTALL_TESTS:-}" && [ ! -f' '[ ! -f'
brk "Slack: refused fresh install counted as run" "not asked for or refused" $R '[ ! -f "$RD/fresh-install-refused.txt" ] && ' ''
brk "Slack: fresh install without images counted as run" "not asked for or refused" $R '[ ! -f "$RD/fresh-install-not-tested.txt" ] && ' ''
brk "images: missing images not reported" "[images]" $R '|| no_images || opt_junit' '|| opt_junit'
brk "images: a real failure hidden" "[images]" $R '&& [ "$(count "$j" fail)" -gt 0 ]; then
    while' '&& false; then
    while'
brk "Slack: refused upgrade matrix counted as run" "not asked for or refused" $R '[ ! -f "$RD/upgrade-matrix-refused.txt" ] && ' ''
brk "Slack: QA cluster run not named" "each one named" $R '&& ran+=("QA cluster")' '&& :'
brk "Slack: changed setups not counted per chart" "both charts" $R 'group_by(split("/")[0])' '[.]'
brk "Slack: no link to the build" "exact short message" $R '"<\($url)|Open the build>"' 'empty'
brk "helm-automation PASS sent to Slack" "every stage passed" $R '{ [ -n "$CB" ] || [ "$R" = FAIL ]; }' 'true'
brk "helm-automation FAIL not sent" "helm-automation FAIL is sent" $R '{ [ -n "$CB" ] || [ "$R" = FAIL ]; }' '[ -n "$CB" ]'
brk "SLACK_NOTIFY ignored" "SLACK_NOTIFY" $R 'if yes_ "${SLACK_NOTIFY:-true}" && {' 'if {'
# C1 (origin-gate.sh refusals)
brk "C1: refused fresh install ignored (generic 'no result' instead of the reason)" "[C1] fresh install" $R $'  local f="$RD/$1-refused.txt"\n  [ -f "$f" ] || return 1' '  return 1'
brk "C1: refused fresh install + stray junit = PASS" "[C1] fresh install" $R 'refused fresh-install "fresh install" || no_images' 'refused fresh-install "fresh install"; no_images'
brk "C1: refused upgrade ignored (check passed -> PASS)" "[C1] UPGRADE_TESTS" $R 'if yes_ "${UPGRADE_TESTS:-}"; then refused upgrade' 'if false; then refused upgrade'
brk "C1: refusal is only a limitation (PWL), not INCOMPLETE" "[C1] fresh install" $R '  inc "$why – the asked-for test did not run"' '  lim "$why – the asked-for test did not run"'
brk "C1: refusal files read even when not asked" "not asked" $R 'if yes_ "${FRESH_INSTALL_TESTS:-}"; then refused fresh-install' 'refused fresh-install "x" || true; if yes_ "${FRESH_INSTALL_TESTS:-}"; then refused fresh-install'
brk "C1: reason not cleaned / not cut" "control characters" $R 'why=$(head -c 400 "$f" | clean)' 'why=$(cat "$f")'

# --- H4 upgrade matrix (upgrade-matrix.txt lines, not JUnit)
brk "[H4] upgrade matrix not read at all" "[H4]" $R 'if yes_ "${UPGRADE_MATRIX:-}"; then refused upgrade-matrix "upgrade matrix" || upgrade_matrix; fi' ':'
brk "[H4] missing upgrade-matrix.txt read as passed" "no upgrade-matrix.txt" $R '[ -f "$f" ] || { inc "upgrade matrix: asked for' '[ -f "$f" ] || { return; inc "upgrade matrix: asked for'
brk "[H4] FAIL line ignored" "upgrade check FAILED" $R 'FAIL) gf=$((gf + 1)); fail "upgrade matrix: ${rest#upgrade.}" ;;' 'FAIL) gf=$((gf + 1)) ;;'
brk "[H4] INCOMPLETE line ignored (skipped JUnit read as passed)" "could not run (INCOMPLETE line)" $R 'INCOMPLETE) gi=$((gi + 1)); inc "upgrade matrix: ${rest#upgrade.} – not checked" ;;' 'INCOMPLETE) gi=$((gi + 1)) ;;'
brk "[H4] WARNING counted as a failure" "CRD warning shown" $R 'WARNING) nw=$((nw + 1)) ;;' 'WARNING) nw=$((nw + 1)); fail "upgrade matrix: warning" ;;'
brk "[H4] summary not cross-checked with its lines" "summary not matching" $R 'if [ -z "${nf:-}" ] || [ "$nf" != "$gf" ] || [ "$ni" != "$gi" ] || [ $((np + gf + gi + nw)) = 0 ]; then' 'if [ -z "${nf:-}" ]; then'
brk "[H4] refused upgrade matrix read as its (stray) result" "upgrade matrix REFUSED" $R 'refused upgrade-matrix "upgrade matrix" || upgrade_matrix' 'upgrade_matrix'

# --- cluster features (cluster-features.txt lines, not JUnit)
brk "[features] not read at all" "[features]" $R 'if yes_ "${CLUSTER_FEATURES:-}"; then refused cluster-features "cluster features" || cluster_features; fi' ':'
brk "[features] missing result read as passed" "no cluster-features.txt" $R '[ -f "$f" ] || { inc "cluster features: asked for' '[ -f "$f" ] || { return; inc "cluster features: asked for'
brk "[features] FAIL line ignored" "[features] a check FAILED" $R 'fail "cluster features: $rest" ;;' ';;'
brk "[features] INCOMPLETE line ignored" "a group could not run" $R 'inc "cluster features: $rest – not checked" ;;' ';;'
brk "[features] open question counted as a failure" "an open question and a skip" $R 'OPEN) no=$((no + 1)) ;;' 'OPEN) no=$((no + 1)); fail "open" ;;'
brk "[features] summary not cross-checked with its lines" "[features] garbage" $R 'if [ "$sum" != "-- $np passed' 'if [ -z "$sum" ] && [ "$sum" != "-- $np passed'
brk "[features] image refusal without its reason" "[features] image not allowed" $R "if l=\$(grep -m1 '^INCOMPLETE  images allowed: ' \"\$f\"); then" 'if false; then'
brk "[features] refused code read as its (stray) result" "[features] image not allowed" $R 'refused cluster-features "cluster features" || cluster_features' 'cluster_features'
brk "[features] refused run named in Slack" "[slack][features]" $R '[ ! -f "$RD/cluster-features-refused.txt" ] && ' ''

echo
echo "Report breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
