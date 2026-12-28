#!/usr/bin/env bash
# =============================================================================
# Proves the test-report tests can FAIL: breaks ci/scripts/test-report.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/test-report_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/test-report.sh; TESTS=ci/scripts/tests/test-report_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()
# shellcheck source=ci/scripts/lib/parts.sh
. ci/scripts/lib/parts.sh
LIB=$PWD/ci/scripts/lib; PAGE=$LIB/test-report-html.jq   # the page template: pbrk breaks a copy of it

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
brk() {
  mine || return 0
  # shellcheck disable=SC2155  # basename cannot fail
  local what=$1 filter=$2 copy="$TMP/$(basename "$SCRIPT")"
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"
  chmod +x "$copy"
  env "$VAR=$copy" TEST_REPORT_LIB="$LIB" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 300 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# pbrk <what> <tests> <exact old text> <new text>: the same for the page template (the real script + a broken lib copy)
pbrk() {
  local real=$SCRIPT keep=$LIB
  rm -rf "${TMP:?}/lib"; cp -r "$keep" "$TMP/lib"; SCRIPT=$PAGE; LIB=$TMP/lib; VAR=NOT_USED
  # brk writes the broken text to $TMP/<name of $SCRIPT>; the link puts it into the lib copy
  rm -f "$TMP/lib/test-report-html.jq"; ln -s ../test-report-html.jq "$TMP/lib/test-report-html.jq"
  brk "$@"; SCRIPT=$real; LIB=$keep; VAR=RUN_SCRIPT
}

# ---- every test case is listed, with the right result
brk "a failure counted as passed" "failed test" \
    'status: (if .failure != null or .error != null then "FAIL"' 'status: (if .error != null then "FAIL"'
brk "<error> (broken test) not counted as failed" "<error>" \
    'status: (if .failure != null or .error != null then "FAIL"' 'status: (if .failure != null then "FAIL"'
brk "skipped tests shown as passed" "known-bug skip" \
    'elif .skipped != null then "SKIP" else "PASS" end),' 'else "PASS" end),'
brk "a one-case file (object, not list) is dropped" "exactly one test case" \
    'def arr: if . == null then [] elif type == "array" then . else [.] end;' 'def arr: if . == null then [] elif type == "array" then . else [] end;'
brk "line breaks kept in names (one test on two lines)" "line break" \
    'name: (.["+@name"] // "" | gsub("[\r\n\t]+"; " ")),' 'name: (.["+@name"] // ""),'
# ---- plain words + repro
brk "'->' not shown as an arrow" "arrow" \
    'def arrow: gsub(" -> "; " → ") | gsub("->"; "→");' 'def arrow: .;'
brk "unit group from the mangled JUnit class, not the suite title" "suite title" \
    'sub: "\($c) › \(if ($ut.suite // "") != "" then ($ut.suite | sub("^\($c) *\\| *"; "")) else ($p[2:] | join(".")) end)",' 'sub: "\($c) › \($p[2:] | join("."))",'
brk "unit repro does not name the test file" "repro = its test file" \
    'else "\(T) helm unittest -f \"tests/\($tf | split("/") | last)\" charts/\($c)   (file \($tf))" end)}' 'else "\(T) helm unittest charts/\($c)" end)}'
brk "known-bug reason = JUnit echo of the name" "known-bug skip" \
    '       elif $st == "SKIP" and ($c.skipwhy // "") != "" then $c.skipwhy
' ''
brk "schemas version cut at the first dot (Kubernetes 1)" "plain sentences" \
    '($r.class | capture("^schemas\\.k8s-(?<v>[0-9][0-9.]*[0-9])\\.(?<c>[^.]+)$") // {v: "?", c: ($p[1:] | join("."))}) as $m | $m.v as $v | $m.c as $c' '($p[1] // "" | sub("^k8s-"; "")) as $v | ($p[2:] | join(".")) as $c'
brk "schemas repro uses docker -e after the image (does not run)" "plain sentences" \
    '"\(T) env K8S_VERSIONS=\($v) ci/scripts/validate-schemas.sh"' '"\(T) -e K8S_VERSIONS=\($v) ci/scripts/validate-schemas.sh"'
brk "a failure's own Repro line ignored" "failed test" \
    'repro: ($own // $c.repro),' 'repro: $c.repro,'
brk "repro of a PR build loses CHART_BRANCH / SPEC_FILE" "not found in any test file" \
    '[ -z "${CHART_BRANCH:-}" ] || ENVB="CHART_BRANCH=$CHART_BRANCH "' 'true'
brk "PR build: no 'first run use-chart-branch.sh' step" "first repro step" \
    '    (if $d.first_step != "" then "This build tested \($d.chart_branch). Before any Repro, first run: \($d.first_step)" else empty end),
' ''
brk "unknown JUnit file dropped" "unknown JUnit" \
    '    | if $r.class == "other" then {g: "other", sub: "unreadable results", label: $r.name, repro: ""}' '    | if $r.class == "other" or ($p[0] == "newstage") then empty'
# ---- order / sections
brk "no FAILED section at the top" "failed test" \
    '    ([$d.rows[] | select(.status == "FAIL")] | if length > 0 then "==== FAILED (\(length)) – start here", (.[] | item), "" else empty end),
' ''
brk "changed snapshot on a PR build = FAIL (no reviewer decision)" "changed snapshot" \
    'if . == "FAIL" and $c.g == "snapshots" and $cb != ""' 'if false'
brk "changed snapshot on OUR branch = only a look (hides a real break)" "changed snapshot" \
    'if . == "FAIL" and $c.g == "snapshots" and $cb != ""' 'if . == "FAIL" and $c.g == "snapshots"'
brk "coverage exceptions flood the top SKIPPED list" "coverage" \
    '([$d.rows[] | select(.status == "SKIP" and .group != "Coverage")] | if length > 0 then "==== SKIPPED' '([$d.rows[] | select(.status == "SKIP")] | if length > 0 then "==== SKIPPED'
brk "detail not cut (a 1000-line log in the list)" "15 lines" \
    '(if $c.g == "snapshots" then 300 else 15 end) as $max' '1000 as $max'
brk "uncovered spec promise shown as passed" "validator" \
    'status: (if .covered then "PASS" else "REVIEW" end),' 'status: "PASS",'
brk "rejected validator test shown as passed" "validator" \
    'status: (if .status == "accepted" then "PASS" elif .status == "duplicate" then "SKIP" else "FAIL" end),
      why:' 'status: (if .status == "duplicate" then "SKIP" else "PASS" end),
      why:'
brk "rejected new test shown as accepted on the AI tab" "page: AI test cases" \
    'status: (if .status == "accepted" then "PASS" elif .status == "duplicate" then "SKIP" else "FAIL" end),
           why:' 'status: "PASS",
           why:'
# ---- fail closed
brk "unreadable file: exit 0 (list looks complete)" "unreadable" \
    '    RC=3; continue' '    continue'
brk "unreadable file silently skipped (no row naming it)" "unreadable" \
    '  if ! yq -p xml -o json '"'"'.'"'"' "$f" > "$TMP/x.json" 2>"$TMP/x.err" || ! jq -e '"'"'type == "object"'"'"' "$TMP/x.json" >/dev/null 2>&1; then' '  if ! yq -p xml -o json '"'"'.'"'"' "$f" > "$TMP/x.json" 2>"$TMP/x.err" || ! jq -e '"'"'type == "object"'"'"' "$TMP/x.json" >/dev/null 2>&1; then continue; fi; if false; then'
brk "no results at all: exit 0 (empty all-good list)" "no result files" \
    '[ "$FOUND" -gt 0 ] || RC=3' 'true'
brk "no INCOMPLETE warning in the list" "unreadable" \
    '    (if $incomplete then "WARNING: some results could not be read or none were found – this list is INCOMPLETE (see \"Other results\")." else empty end),
' ''
brk "old list kept when the run fails" "old test-cases" \
    'rm -f "$OUT_TXT" "$OUT_HTML" "$OUT_JSON" "$OUT_CSS"   # never leave last run'"'"'s list behind' 'true   # never leave last run'"'"'s list behind'
brk "header invents a verdict when report.txt is missing" "report.txt missing" \
    '[ -n "$TITLE" ] || TITLE="(report.txt missing – the build has no verdict)"' '[ -n "$TITLE" ] || TITLE="RESULT: PASS"'
brk "arguments accepted silently" "argument" \
    '[ $# -eq 0 ] || { echo "Usage:' '[ $# -ge 0 ] || { echo "Usage:'
# ---- HTML safety, outputs, Slack
pbrk "names not escaped in the HTML (a name can inject a <script>)" "escaped" \
    'def h: tostring | @html;' 'def h: tostring;'
brk "outputs written to ci-results whatever RESULTS_DIR says" "RESULTS_DIR" \
    'OUT_TXT=$RD/test-cases.txt;' 'OUT_TXT=ci-results/test-cases.txt;'
brk "Slack message gets no link" "Slack message gets" \
    '    cp "$TMP/slack.json" "$SLACK"' '    true'
brk "Slack link added without BUILD_URL (broken link)" "no BUILD_URL" \
    'if [ -n "${BUILD_URL:-}" ] && [ -f "$SLACK" ]; then' 'if [ -f "$SLACK" ]; then'
brk "console does not list failures" "failed test" \
    '"", "Failed / need a look:",' '"", "Failed / need a look:" | empty,'
# ---- the page: style file, versions, who wrote it, reasons
brk "style file missing (Jenkins shows a bare page)" "page: heading" \
    '&& page html "$OUT_CSS" > "$OUT_HTML" ||' '&& page html "$OUT_CSS" > "$OUT_HTML" && rm "$OUT_CSS" ||'
brk "build commit not shown" "page: heading" 'COMMIT=${GIT_COMMIT:-' 'COMMIT=${NO_COMMIT:-'
brk "PR link to the wrong page" "PR number links" '/pull/\($n)"' '/pulls/\($n)"'
brk "spec of another PR used" "PR without a spec" ' and (.pr | tostring) == $n' ''
brk "Jira link for 'none'" "PR links" 'test("^[A-Z][A-Z0-9]*-[1-9][0-9]*$")' 'test(".")'
brk "fork ignored in the PR link" "PR links" 'SLUG=${BASH_REMATCH[1]%.git}' 'SLUG=uptycslabs/kspm-helm-charts'
pbrk "PR missing in the top bar" "PR number links" '\($d|tested) · ' ''
pbrk "box 'What we tested' missing" "PR number links" '($d|testedbox), ' ''
pbrk "build without a PR not named" "build without a PR" '"helm-automation branch (no PR)"' '""'
pbrk "missing spec not said" "PR without a spec" 'Not written down yet: this PR has no spec file' 'x'
brk "Generate step under Other results" "Generate step" 'elif $p[0] == "generate" then' 'elif $p[0] == "generateX" then'
brk "Kubernetes version of cluster tests lost" "page: Kubernetes version" 'k8s: ($r.k8s // "")}' 'k8s: ""}'
pbrk "Kubernetes version guessed when not recorded" "page: Kubernetes version" 'if (.k8s // "")=="" then null else .k8s end' 'if (.k8s // "")=="" then "1.30" else .k8s end'
brk "a person's test shown as AI" "page: AI test cases" '(if ($m[.key] // "") != "" then $m[.key] else $by end)' '$by'
brk "unmarked test guessed as AI" "page: no mark" 'by="not recorded"
  if grep' 'by=AI
  if grep'
brk "person's change in an AI file hidden" "page: no mark" '&& by="AI, file changed in review"' '&& by=AI'
brk "new tests not checked: page says there are none" "page: no mark" 'elif [ -s "$TMP/by.jsonl" ]; then' 'elif false; then'
brk "changed snapshot cut after 15 lines" "why it is not a full pass" 'then 300 else 15 end' 'then 15 else 15 end'
brk "reasons of report.json not read" "why it is not a full pass" 'limitations: (.limitations // [])' 'limitations: []'
pbrk "no banner on an unfinished build" "unfinished build" 'if $v.v=="INCOMPLETE" then "<div class=\"unfin\">' 'if false then "<div class=\"unfin\">'
pbrk "INCOMPLETE without a spec shown as 'did not finish'" "unfinished build" 'any($INC[]; test("did not finish")) as $UNF' 'true as $UNF'
pbrk "FAIL without a reason" "FAIL without a failed" '<b>Why it failed</b><ul>\([.[:10][]|' '<b>Why it failed</b><ul>\([.[:0][]|'
pbrk "tab summary missing" "opens with a summary" '\(sumbox($g))' ''
pbrk "open tab not marked" "page: heading" '"body:has(#\(.):target) nav a[href=\"#\(.)\"]"' '"x\(.)"'
brk "half page left when the template is missing" "template missing" 'rm -f "$OUT_HTML" "$OUT_CSS"; echo' 'echo'
echo; parts_line
echo "test-report breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
