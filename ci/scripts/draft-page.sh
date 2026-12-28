#!/usr/bin/env bash
# =============================================================================
# draft-page.sh – the page "AI Test Review" of every AI draft that ai-draft-check.sh checked: can we trust the AI's tests, is
# anything missing, and who does what now? For people who never saw the pipeline. The verdict is the one ai-draft-check.sh
# recorded; the page never decides anything. Runs after the check (and after "finish"), before the Slack message is sent.
#
# Reads per draft $RESULTS_DIR/ai-draft-check/pr-<N>/: record.json, draft/ (the AI's files, saved after our guard allowed them),
#   validate/report.json, cases/, flaky/, cluster/, chart-under-test.txt, chart-branch.log, spec.log
# Writes there: review.html + review.css (Jenkins blocks styles inside a page, but allows a style file of the same build);
#   and the text of slack.json: per draft the result and the next step in the words of its page, with the links (only with
#   BUILD_URL). A draft without a page: the line the check wrote. Not possible at all: slack.json stays as the check wrote it.
# Page and results do not fit together (READY, but something is missing or wrong) -> the page says so, never "ready".
#
# Usage (repo root, CI tool image):  ci/scripts/draft-page.sh
# Env: RESULTS_DIR (ci-results) · BUILD_URL · FORK_URL, REPO_SLUG (as for approved-tests.sh) · DRAFT_PAGE_LIB (tests: page template)
# Exit: 0 every page made · 1 a page could not be made (none is left half) · 3 a page and its results do not fit together ·
#       2 nothing was checked / usage. It never changes the result of the check.
# =============================================================================
set -uo pipefail
[ $# = 0 ] || { sed -n '/^# Usage/,/^# Exit/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd); LIB=${DRAFT_PAGE_LIB:-$HERE/lib}
OUT=${RESULTS_DIR:-ci-results}/ai-draft-check
FORK=${FORK_URL:-https://github.com/avivek-uptycs/kspm-helm-charts.git}; SLUG=${REPO_SLUG:-uptycslabs/kspm-helm-charts}
[ -s "$OUT/drafts.txt" ] || { echo "ERROR: no $OUT/drafts.txt – nothing was checked" >&2; exit 2; }
TMP=$(mktemp -d) || exit 2; trap 'rm -rf "$TMP"' EXIT
rc=0; TEXT=""
js()  { if [ -s "$1" ] && jq -e . "$1" > /dev/null 2>&1; then cat "$1"; else echo null; fi; }        # a JSON file, or null
yj()  { yq -o=json -I0 '.' "$1" 2>/dev/null | jq -c -s '.[0]' 2>/dev/null || echo null; }              # a YAML file as JSON, or null
raw() { if [ -f "$1" ]; then jq -R -s . < "$1"; else echo '""'; fi; }                                  # a text file as a JSON string

page() {   # page <N>: $TMP/page.html from that draft's results
  local d=$OUT/pr-$1 f cl=""
  jq -e --arg n "$1" '.n == $n and (.verdict | type == "string")' "$d/record.json" > /dev/null 2>&1 || { echo "ERROR: $d/record.json is missing or broken" >&2; return 1; }
  : > "$TMP/tests"; : > "$TMP/clusters"
  for f in "$d"/draft/tests/*_test.yaml; do [ -f "$f" ] || continue
    jq -c -n --arg f "$(basename "$f")" --argjson doc "$(yj "$f")" --argjson t "$(raw "$f")" '{file: $f, text: $t, tests: [$doc.tests[]?.it // empty]}' >> "$TMP/tests" || return 1; done
  for f in "$d"/draft/cluster/*.yaml; do [ -f "$f" ] || continue; cl=1
    jq -c -n --arg f "$(basename "$f")" --argjson doc "$(yj "$f")" --argjson t "$(raw "$f")" '{file: $f, text: $t, id: ($doc.id // $f | tostring), it: ($doc.it // $f | tostring)}' >> "$TMP/clusters" || return 1; done
  "$HERE/approved-tests.sh" commands "$1" $cl > "$TMP/cmds" || return 1
  js "$d/record.json" > "$TMP/rec"; yj "$d/draft/spec.yaml" > "$TMP/spec"; yj "$d/draft/ai-draft.yaml" > "$TMP/ai"
  js "$d/validate/report.json" > "$TMP/val"; js "$d/cases/cases-report.json" > "$TMP/cases"; js "$d/cases/cases.json" > "$TMP/found"; js "$d/flaky/flaky-report.json" > "$TMP/flaky"
  cat "$d/chart-under-test.txt" "$d/chart-branch.log" 2>/dev/null > "$TMP/chart"; grep -hE '^(FAIL|REJECTED|ERROR)' "$d/spec.log" 2>/dev/null | head -8 > "$TMP/speclog"
  cat "$d/cluster/cluster-scenarios.txt" 2>/dev/null > "$TMP/cltxt"
  render page > "$TMP/page.html" && [ -s "$TMP/page.html" ] && render slack > "$TMP/part" && [ -s "$TMP/part" ]
}
render() {   # render page | slack: from the files page() prepared
  jq -n -r -L "$LIB" --arg want "$1" --slurpfile rec "$TMP/rec" --slurpfile spec "$TMP/spec" --slurpfile ai "$TMP/ai" --slurpfile val "$TMP/val" --slurpfile cases "$TMP/cases" \
    --slurpfile found "$TMP/found" --slurpfile flaky "$TMP/flaky" --slurpfile files "$TMP/tests" --slurpfile clusters "$TMP/clusters" --rawfile chart "$TMP/chart" \
    --rawfile speclog "$TMP/speclog" --rawfile cltxt "$TMP/cltxt" --rawfile cmds "$TMP/cmds" --rawfile css "$TMP/css" --rawfile logo "$LIB/test-report-logo.svg" \
    --arg pr "https://github.com/$SLUG/pull/$(jq -r .n "$TMP/rec")" --arg fork "${FORK%.git}" --arg build "${BUILD_URL:-}" --arg date "$(TZ=IST-5:30 date '+%-d %B %Y, %H:%M IST')" \
    -f "$LIB/draft-page.jq"
}

line_of() { local l; l=$(grep -E "^[A-Z]+ +PR #$1 " "$OUT/summary.txt" 2>/dev/null | tail -1 | cut -c1-600 | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'); echo "${l:-nothing readable, see the build log}"; }

cat "$LIB/test-report.css" "$LIB/draft-page.css" > "$TMP/css" || { echo "ERROR: page style not found in $LIB" >&2; exit 1; }
while read -r n; do
  [[ "$n" =~ ^[1-9][0-9]{0,5}$ ]] || { echo "ERROR: unexpected line in $OUT/drafts.txt" >&2; exit 2; }
  if page "$n" && cp "$TMP/css" "$OUT/pr-$n/review.css" && cp "$TMP/page.html" "$OUT/pr-$n/review.html"; then
    echo "PR #$n: page $OUT/pr-$n/review.html"
    TEXT+=$(cat "$TMP/part")
    [ -z "${BUILD_URL:-}" ] || TEXT+=$'\n'"<${BUILD_URL}artifact/ci-results/ai-draft-check/pr-$n/review.html|See the AI's tests and what to do now>"
    if grep -q '<body class="odd">' "$TMP/page.html"; then echo "WARNING: PR #$n: verdict and results do not fit together – the page says so" >&2; [ $rc = 1 ] || rc=3; fi
  else rm -f "$OUT/pr-$n/review.html" "$OUT/pr-$n/review.css"; echo "ERROR: PR #$n: the page could not be made (the result of the check is not affected)" >&2; rc=1
    TEXT+=":warning: *PR #$n: the page could not be made.* The check wrote:"$'\n'"$(line_of "$n")"; fi
  TEXT+=$'\n\n'
done < "$OUT/drafts.txt"
if [ -n "$TEXT" ] && [ -f "$OUT/slack.json" ]; then
  if [ -n "${BUILD_URL:-}" ]; then b=${BUILD_URL%/}; TEXT+="<$BUILD_URL|Build #${b##*/}> of Helm-AI-draft-check"; fi
  jq --arg t "$TEXT" '.text = ($t | rtrimstr("\n\n"))' "$OUT/slack.json" > "$TMP/slack" && cp "$TMP/slack" "$OUT/slack.json" || { echo "ERROR: could not write the message to $OUT/slack.json" >&2; rc=1; }
fi
exit $rc
