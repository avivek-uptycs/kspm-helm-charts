#!/usr/bin/env bash
# =============================================================================
# regression-page.sh – the page "Helm Regression Test Report" of a Helm-regression run: every test case, its result and which PR
# broke it. Runs after regression-message.sh (the page takes its verdict from that message) and before the message is sent.
# The page itself is made by test-report.sh (REPORT_KIND=regression); here only: what the Slack message says about it.
#   page made        -> link "See all test cases" (added by test-report.sh when BUILD_URL is set)
#   page incomplete  -> the link + one line that some results could not be read
#   no page          -> one line that says so; no half page stays behind
# It never changes the result of the run.
#
# Usage (repo root, CI tool image):  ci/scripts/regression-page.sh
# Env: OUT (ci-results/regression) · BUILD_URL · UM_STATE, FRESH_STATE, FEATURES_STATE, CASES_STATE, MAIN_REPO (as for
#   regression-message.sh) · TOOL_IMAGE (named in the repeat commands) · PAGE_CMD (tests only: replaces test-report.sh)
# Exit: 0 page made, or the message says why not · 2 the message could not be changed (it stays as it was)
# =============================================================================
set -uo pipefail
OUT=${OUT:-ci-results/regression}; MSG=$OUT/slack.json
rc=0; REPORT_KIND=regression RESULTS_DIR=$OUT "${PAGE_CMD:-ci/scripts/test-report.sh}" || rc=$?
case $rc in
  0) exit 0 ;;
  3) note="Note: some results could not be read, so the page of all test cases is incomplete." ;;
  *) note="Note: the page of all test cases could not be made this time. The results above are not affected."
     rm -f "$OUT"/test-cases.{txt,html,css,json} ;;
esac
echo "Report page: test-report.sh ended with $rc"
jq --arg n "$note" '.text += "\n" + $n' "$MSG" > "$MSG.new" && mv -f "$MSG.new" "$MSG" || { rm -f "$MSG.new"; echo "ERROR: could not change $MSG" >&2; exit 2; }
