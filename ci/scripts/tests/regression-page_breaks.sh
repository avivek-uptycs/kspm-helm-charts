#!/usr/bin/env bash
# =============================================================================
# Proves the regression-page tests can FAIL: breaks regression-page.sh, test-report.sh, its page template or the pipeline on
# purpose, one break at a time (in a copy – the real files are never touched), and runs the tests that must notice it.
# Every break must be CAUGHT.
#
# Run (from the repo root, ~2 min; parts: PARTS=4 PART=0..3):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/regression-page_breaks.sh
# =============================================================================
# shellcheck disable=SC2016  # the break texts are literal script text, never expanded
set -uo pipefail
TESTS=ci/scripts/tests/regression-page_test.sh; LIBDIR=$PWD/ci/scripts/lib
[ -f "$TESTS" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()
# shellcheck source=ci/scripts/lib/parts.sh
. ci/scripts/lib/parts.sh
shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
miss() { echo "$1"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$2"); }

# brk <page|report|html|job> <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the file (plain text, no regex).
brk() {
  mine || return 0
  local kind=$1 what=$2 filter=$3 old=$4 new=$5 file var copy src rest n=0 rc
  case $kind in page) file=ci/scripts/regression-page.sh; var=RUN_PAGE ;; report) file=ci/scripts/test-report.sh; var=RUN_SCRIPT ;;
    html) file=ci/scripts/lib/test-report-html.jq; var=TEST_REPORT_LIB ;; job) file=ci/jenkins/regression.Jenkinsfile; var=RUN_JENKINSFILE ;; esac
  src=$(<"$file"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  [ "$n" = 1 ] || { miss "ERROR   break text found $n times (must be exactly 1): $what" "$what (text found $n times)"; return; }
  copy=$TMP/${file##*/}
  if [ $kind = html ]; then rm -rf "${TMP:?}/lib"; cp -r "$LIBDIR" "$TMP/lib"; copy=$TMP/lib/${file##*/}; fi
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"; chmod +x "$copy"
  [ $kind != html ] || copy=$TMP/lib
  env "$var=$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then miss "ERROR   no test gave a result for '$filter': $what" "$what (no test ran)"
  elif [ "$rc" = 0 ]; then miss "MISSED  $what   (tests '$filter' all passed)" "$what"
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- which results are read
brk report "repeated runs read instead of the first" "[edge] repeated" 'sort -V | head -1); [ -z "$d" ]' 'sort -V | tail -1); [ -z "$d" ]'
brk report "run 12 taken before run 2" "[edge] repeated" '2>/dev/null | sort -V | head -1)' '2>/dev/null | sort | head -1)'
brk report "runs on older commits read" "[edge] repeated" '"$RD/runs/$m-$c-"*/' '"$RD/runs/"*"-$c-"*/'
brk report "cluster tests not read" "[good] PASS" ' "$RD"/clusters/*/junit-*.xml)' ')'
brk report "upgrade tests not read" "[good] PASS" 'XMLS=("$RD"/upgrade-matrix/junit-*.xml ' 'XMLS=('
# ---- the verdict
brk report "page green although Slack is red" "[all]" '*"problem found"*) V=FAIL' '*"problem found"*) V=PASS'
brk report "stopped run not called INCOMPLETE" "[stopped]" '*"did not finish"*) V=INCOMPLETE' '*"did not finish"*) V=FAIL'
brk report "failed test behind 'all good' shown as PASS" "[never]" '[ "$V" = PASS ] && jq' '[ "$V" = NEVER ] && jq'
# ---- failed / needs a look / passed
brk report "flaky test called failed" "[flaky]" 'and $s == "FLAKY" then' 'and $s == "NONE" then'
brk report "changed output called failed" "[behind]" 'and $s == "BEHIND" then' 'and $s == "NONE" then'
brk report "images not copied called failed" "[yellow]" '|images (pulled|pre-loaded)' ''
brk report "no cluster called failed" "[yellow]" '.name == "cluster created" or' 'false or'
brk report "broken case file called failed" "[yellow]" 'test("^INVALID|image could' 'test("^NONE|image could'
brk report "image not downloaded called failed" "[yellow]" '|image could not be downloaded")))' '")))'
brk report "not tested shown as skipped" "[yellow]" 'test("^(INCOMPLETE|SKIPPED|REFUSED)")) then .status' 'test("^(NONE)")) then .status'
brk report "skipped unit tests need a look" "[edge] known" '($p | IN("fresh", "scenarios", "features", "upgrade")) and' 'true and'
brk report "check that stopped halfway shown as passed" "[infra]" 'select(.status != "PASS" or (any' 'select(false or (any'
brk report "cluster step that did not end not shown" "[stopped]" 'select(. != "off" and (. != "passed" or' 'select(. != "off" and (. == "none" or'
brk report "switched off test shown as missing" "[off]" 'select(. != "off" and' 'select(true and'
brk report "missing part called failed" "[stopped]" 'status: "REVIEW", why: $why' 'status: "FAIL", why: $why'
brk report "nothing saved: checks not listed" "[page] nothing" 'then ["lint", "unit", "snapshots", "schemas", "catalog", "coverage"] else' 'then [] else'
# ---- the cause, links and words
brk report "PR link to the wrong page" "[broken] the PR" 'web: $web, suite' 'web: "https://x", suite'
brk html "cause not on Needs attention" "[broken] the PR" 'must decide on.</p>\($cause)' 'must decide on.</p>'
brk html "cause not on the Overview" "[broken] the PR" '  $cause,' '  "",'
brk report "'cannot run' told as 'fails'" "[broken] a check that cannot" 'then "cannot run since" else' 'then "fails since" else'
brk report "empty PR number" "[broken][edge]" 'if $n != "" then "PR #\($n)" else "that change" end' '"PR #\($n)"'
brk report "Helm-add-to-suite without a PR number" "[broken][edge]" '(if $n != "" then "QA: check the change, then run' '(if true then "QA: check the change, then run'
brk html "flaky: heading names a change" "[flaky]" 'then "Which change caused it" else "Why, and what to do next" end' 'then "Which change caused it" else "Which change caused it" end'
brk html "our suite's commit shown as main's" "[good] PASS" 'ext($g.main_url; $g.main[0:7]) end)</dd>"' '$g.suite end)</dd>"'
brk report "last merged PR missing" "[good] PASS" 'subject: $subj, last_pr: $last,' 'subject: $subj, last_pr: "",'
brk html "AI tab shown" "[good] nothing" '(if $rg then "" else "<a href=\"#ai\">' '(if false then "" else "<a href=\"#ai\">'
brk html "wrong order of the steps" "[good] nothing" '[0,1,2,3,4,5,6,11,10,12,9]' '[0,1,2,3,4,5,6,9,10,11,12]'
brk html "claims every merged PR is tested on a cluster" "[good] nothing" ' PRs without a saved cluster test are covered by the chart checks only.' ''
brk report "merged PR not named" "[good] nothing" '.name = "PR #\($m.n): ' '.name = "'
brk report "repeat commands test the wrong charts" "[good] repeat" 'first_step: (if $reg[0] then' 'first_step: (if false then'
brk report "merged PRs: repeat command of a PR build" "[good] repeat" '| .repro = "git fetch' '| .x = "git fetch'
brk html "switched off tests not said" "[off]" '"<p><b>Switched off for this run:</b>' '"<p><b>x:</b>'
brk html "parts without a result not said in the summary" "[stopped]" 'if $rg and $nr>0 then' 'if false then'
brk html "not all problems counted" "[page] nothing" 'select(.gi!=4 or .norun)' 'select(.gi!=4)'
brk html "PR text used as markup" "[security]" 'else (.who|h) end)' 'else .who end)'
# ---- Slack and the pipeline
brk page "crash of the page not said in Slack" "[page] page cannot" "could not be made this time" "x"
brk page "half page stays" "[page] page cannot" 'rm -f "$OUT"/test-cases.{txt,html,css,json} ;;' ';;'
brk page "incomplete page not said" "[page] a result file" '  3) note=' '  9) note='
brk page "page made as for a PR build" "[good] PASS" 'REPORT_KIND=regression ' ''
brk job "page made after the message was sent" "[jenkinsfile]" "ci/scripts/regression-page.sh'" "ci/scripts/regression-page.sh' // moved"
brk job "no page when Slack is switched off" "[jenkinsfile]" "        String msg = 'ci-results/regression/slack.json'" "        if (params.SLACK_NOTIFY == false) { return }; String msg = 'ci-results/regression/slack.json'"
brk job "a state is not passed to the page" "[jenkinsfile]" '-e BUILD_URL -e UM_STATE -e FRESH_STATE -e FEATURES_STATE -e CASES_STATE -e MAIN_REPO -e TOOL_IMAGE' '-e BUILD_URL -e UM_STATE -e FEATURES_STATE -e CASES_STATE -e MAIN_REPO -e TOOL_IMAGE'

echo; parts_line
echo "regression-page breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
