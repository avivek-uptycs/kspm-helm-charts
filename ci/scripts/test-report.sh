#!/usr/bin/env bash
# =============================================================================
# test-report.sh – one readable list of EVERY test case of a build: its name in plain words, its result, and how to
# run it again. For people outside the team ("what was tested, what passed, how do I check it myself?").
#
# It only READS what the stages already wrote and changes nothing else. It does NOT decide the build result: that is
# ci/scripts/pr-report.sh (report.txt). The header repeats report.txt's verdict so both always agree.
#
# Reads ($RESULTS_DIR):
#   junit-*.xml              every stage's JUnit report (lint, unit, snapshots, schemas, catalog, coverage, mutation,
#                            spec, cluster scenarios, fresh install, upgrade matrix, QA cluster lock / check / upgrade).
#                            A file this script does not know is still listed (group "Other results") – never dropped.
#   validate/report.json     the validator's verdict per new test and per spec promise (no JUnit of its own)
#   report.txt               first line = build title + RESULT (pr-report.sh)
#   report.json              why it is not a full pass, which stages did not finish, the PR commit (pr-report.sh)
# Kubernetes version of a cluster test: JUnit property "kubernetes" (lib/junit.sh junit_prop); not there = not shown.
# Who wrote a new test: see "who wrote it" below and ci/generated/README.md.
# Also reads the unit test files (charts/<chart>/tests/*_test.yaml, ci/generated/pr-<N>/<chart>_test.yaml) to name the
# file each unit test is in – helm-unittest can only run a whole file, so that is the finest repro there is.
#
# REPORT_KIND=regression (job Helm-regression, started by regression-page.sh, RESULTS_DIR=ci-results/regression): the results are
#   in runs/<main>-<check>-<n>/ (only the FIRST run of each check on tonight's main: later ones repeat it or search the PR),
#   upgrade-matrix/ and clusters/<step>/; result.json = which PR broke a check; slack.json (regression-message.sh) = the verdict,
#   so page and Slack always agree. Env UM_STATE, FRESH_STATE, FEATURES_STATE, CASES_STATE, MAIN_REPO as for the message.
#   "could not be tested", FLAKY and BEHIND = need a look, never failed; a part that did not finish has its own row.
#
# Writes ($RESULTS_DIR):
#   test-cases.txt    plain text: header, FAILED / NEED A LOOK / SKIPPED first, then every group (coverage as a summary)
#   test-cases.html   "Helm Automation Test Report": the same as a web page with tabs (lib/test-report-html.jq). No
#                     JavaScript: Jenkins serves archived HTML with a strict Content-Security-Policy.
#   test-cases.css    its style (lib/test-report.css) – Jenkins blocks styles inside the page but allows this file; the
#                     page also holds a copy, so a downloaded page looks right on its own
#   test-cases.json   the rows (group, sub, name, status, why, repro, k8s) + build data – what the files are made from
#   slack.json        when it exists and BUILD_URL is set: a "See all test cases" link line is added to its text
# Stdout: header + totals per group + every failed / need-a-look test with its Repro (the Jenkins console).
#
# Usage (repo root, tool image: bash, yq, jq):   ci/scripts/test-report.sh
# Env: RESULTS_DIR (ci-results) · CHART_BRANCH (a branch / PR build: changed snapshots are "need a look", not failed)
#      BUILD_URL · GIT_COMMIT · TOOL_IMAGE (in the Repro lines) · SLACK_JSON ($RESULTS_DIR/slack.json) ·
#      TEST_REPORT_LIB (lib/ beside this script: page template, style, logo)
# Exit: 0 written · 3 written, but some results could not be read or none were found (the list is incomplete) ·
#       2 could not write it (usage, tools missing)
# =============================================================================
set -uo pipefail
RD=${RESULTS_DIR:-ci-results}
IMG=${TOOL_IMAGE:-bparekhuptycs/kspm:helm-ci-tools-1.1}
SLACK=${SLACK_JSON:-$RD/slack.json}
[ $# -eq 0 ] || { echo "Usage: $0   (no arguments; env RESULTS_DIR, CHART_BRANCH, BUILD_URL, TOOL_IMAGE)" >&2; exit 2; }
for t in yq jq; do command -v "$t" >/dev/null || { echo "ERROR: $t missing – run in the tool image" >&2; exit 2; }; done
[ -d "$RD" ] || { echo "ERROR: no results folder $RD – nothing ran in this workspace" >&2; exit 2; }
OUT_TXT=$RD/test-cases.txt; OUT_HTML=$RD/test-cases.html; OUT_JSON=$RD/test-cases.json; OUT_CSS=$RD/test-cases.css
LIB=${TEST_REPORT_LIB:-$(cd "$(dirname "$0")" && pwd)/lib}
rm -f "$OUT_TXT" "$OUT_HTML" "$OUT_JSON" "$OUT_CSS"   # never leave last run's list behind
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
RC=0

# ---------------------------------------------------------------- read every JUnit file into rows (JSON lines)
# One row per test case: {file, class, name, status PASS|FAIL|SKIP, why, detail}
: > "$TMP/raw.jsonl"
FOUND=0
REG=""; [ "${REPORT_KIND:-}" != regression ] || REG=1
XMLS=("$RD"/junit-*.xml)
if [ -n "$REG" ]; then   # Helm-regression keeps its results per step; of repeated check runs only the FIRST one on tonight's main counts
  XMLS=("$RD"/upgrade-matrix/junit-*.xml "$RD"/clusters/*/junit-*.xml)
  while IFS=$'\t' read -r c m; do
    d=$(ls -d "$RD/runs/$m-$c-"*/ 2>/dev/null | sort -V | head -1); [ -z "$d" ] || XMLS+=("$d"junit-*.xml)
  done < <(jq -r '.main[0:7] as $m | .checks[] | [.check, $m] | @tsv' "$RD/result.json" 2>/dev/null)
fi
for f in "${XMLS[@]}"; do
  [ -f "$f" ] || continue
  FOUND=$((FOUND + 1)); b=$(basename "$f")
  if ! yq -p xml -o json '.' "$f" > "$TMP/x.json" 2>"$TMP/x.err" || ! jq -e 'type == "object"' "$TMP/x.json" >/dev/null 2>&1; then
    jq -nc --arg f "$b" --arg e "$(head -3 "$TMP/x.err" | tr '\n' ' ')" \
      '{file: $f, class: "other", name: "result file \($f) could NOT be read", status: "FAIL",
        why: "the file is not valid JUnit XML – its test cases are NOT in this list (\($e))", detail: ""}' >> "$TMP/raw.jsonl"
    RC=3; continue
  fi
  jq -c --arg f "$b" '
    def arr: if . == null then [] elif type == "array" then . else [.] end;
    def txt: if . == null then "" elif type == "array" then map(tostring) | join("") elif type == "object" then (.["+content"] // "" | txt) else tostring end;
    [(.testsuites // .) | .testsuite | arr[]
     | ([.properties | select(type == "object") | .property | arr[] | select(.["+@name"] == "kubernetes") | .["+@value"] // ""] | first // "") as $k
     | .testcase | arr[] | {tc: ., k: (if $k | test("^[0-9]+\\.[0-9]+$") then $k else "" end)}]
    | .[] | .k as $k | .tc | {file: $f, k8s: $k, class: (.["+@classname"] // ""), name: (.["+@name"] // "" | gsub("[\r\n\t]+"; " ")),
             status: (if .failure != null or .error != null then "FAIL" elif .skipped != null then "SKIP" else "PASS" end),
             why: ((.failure // .error // .skipped) | if . == null then "" elif type == "object" then (.["+@message"] // "") else "" end),
             detail: ((.failure // .error) | if . == null then "" else txt end)}' "$TMP/x.json" >> "$TMP/raw.jsonl" 2>"$TMP/x.err" || {
    jq -nc --arg f "$b" '{file: $f, class: "other", name: "result file \($f) could NOT be read", status: "FAIL",
        why: "unexpected layout – its test cases are NOT in this list", detail: ""}' >> "$TMP/raw.jsonl"; RC=3; }
done

# ---------------------------------------------------------------- the validator (validate/report.json)
VJ=$RD/validate/report.json
if [ -f "$VJ" ]; then
  FOUND=$((FOUND + 1))
  jq -c '
    (.tests // [])[] | {file: "validate", class: "validate.tests.\(.chart // "?")", name: "[\(.chart // "?")] \(.it // "?")",
      status: (if .status == "accepted" then "PASS" elif .status == "duplicate" then "SKIP" else "FAIL" end),
      why: (if .status == "accepted" then (if .baseline_same then "proven (same as main on purpose: negative / edge)" else "proven: passes on the PR, fails on main, catches a break" end)
            elif .status == "duplicate" then "same meaning as an existing test – dropped"
            else "rejected by check \(.check // "?"): \(.reason // "")" end), detail: "", tfile: (.file // "")}' "$VJ" >> "$TMP/raw.jsonl" 2>/dev/null &&
  jq -c '
    (.promises // [])[] | {file: "validate", class: "validate.promises", name: "spec \(.kind // "?") \(.n // "?"): \(.line // "?")",
      status: (if .covered then "PASS" else "REVIEW" end),
      why: (if .covered then "covered by: \((.tests // []) | join(" ; "))" else "no accepted test proves this promise yet" end), detail: ""},
    ((.errors // [])[] | {file: "validate", class: "validate.errors", name: "validator could not finish", status: "FAIL", why: ., detail: ""})' "$VJ" >> "$TMP/raw.jsonl" 2>/dev/null || {
    jq -nc '{file: "validate", class: "other", name: "validate/report.json could NOT be read", status: "FAIL",
             why: "not valid JSON – the validator rows are NOT in this list", detail: ""}' >> "$TMP/raw.jsonl"; RC=3; }
fi
[ "$FOUND" -gt 0 ] || RC=3

# ---------------------------------------------------------------- which file each unit test is in (repro)
# lines "<chart>\t<test name>\t<file>"; first file wins when two files use the same name
: > "$TMP/units.tsv"
for f in charts/*/tests/*_test.yaml ci/generated/pr-*/*_test.yaml; do
  [ -f "$f" ] || continue
  case $f in charts/*) c=${f#charts/}; c=${c%%/*} ;; *) c=$(basename "$f" _test.yaml) ;; esac
  # one JSON line per test: chart, name, file, the suite title (as written – the JUnit class mangles "." and "/"),
  # and the skip reason written in the test (the JUnit skip message only repeats the test name)
  yq -o json -I0 '.suite as $s | .tests[] | {"it": .it, "suite": ($s // ""), "skip": (.skip.reason // "")}' "$f" 2>/dev/null \
    | jq -c --arg c "$c" --arg f "$f" '. + {chart: $c, file: $f}' >> "$TMP/units.tsv" 2>/dev/null
done
jq -s -c 'reduce .[] as $r ({}; ($r.chart + "\u0001" + ($r.it | tostring | gsub("[\r\n\t]+"; " "))) as $k | if has($k) then . else .[$k] = $r end)' \
  "$TMP/units.tsv" > "$TMP/units.json" 2>/dev/null || echo '{}' > "$TMP/units.json"

# ---------------------------------------------------------------- who wrote it (tests of ci/generated/pr-<N>/)
# File header "# AI DRAFT …" or "# REVIEWED <date> <who> – AI draft" (written by the approve command) = AI wrote the file.
# "# added by: <name>" in the comment right above a test = that person wrote this test. A header that says "+ …" after
# "AI draft" = a person added something without marking which test: shown as "AI, file changed in review". No mark at
# all = "not recorded" (never guessed). JSON lines {file, it, by, approved}
: > "$TMP/by.jsonl"
GEN=ci/generated/pr-none; [[ "${CHART_BRANCH:-}" =~ ^pr/([0-9]+)$ ]] && GEN=ci/generated/pr-${BASH_REMATCH[1]}
for f in "$GEN"/*_test.yaml; do
  [ -f "$f" ] || continue
  hd=$(sed -n '/^[^#]/q;p' "$f"); by="not recorded"
  if grep -qE '^# (AI DRAFT|REVIEWED .*AI draft)' <<<"$hd"; then by=AI; grep -qE '^# REVIEWED .*AI draft.*\+ ' <<<"$hd" && by="AI, file changed in review"; fi
  ap=$(sed -nE 's/^# REVIEWED +([0-9]{4}-[0-9]{2}-[0-9]{2}) +([^–]*[^ –]).*$/\2, \1/p' <<<"$hd" | head -1)
  # one line per test, in file order: the name in its "added by" comment, or empty
  awk '/^ *#/ { if (match($0, /# added by: */)) m = substr($0, RSTART + RLENGTH); next } /^ *- it:/ { print m } { m = "" }' "$f" > "$TMP/marks"
  yq -o json -I0 '.tests' "$f" 2>/dev/null | jq -c --arg f "$f" --arg by "$by" --arg ap "$ap" --rawfile m "$TMP/marks" '
    ($m | split("\n")[:-1]) as $m | (if ($m | length) != length then [] else $m end) as $m
    | to_entries[] | {file: $f, it: .value.it, by: (if ($m[.key] // "") != "" then $m[.key] else $by end), approved: $ap}' >> "$TMP/by.jsonl" || echo "WARNING: could not read who wrote the tests of $f"
done
# AI tab: every new test the validator judged, with who wrote it
echo null > "$TMP/ai.json"
if [ -f "$VJ" ]; then
  jq --slurpfile b "$TMP/by.jsonl" '
    if (.tests // []) == [] then null else {pr: "#\(.pr // "?")", approved_by: ([$b[] | select(.approved != "") | .approved] | first // ""),
      tests: [.tests[] | . as $t | ((.file // "") | split("/") | last) as $n
        | ([$b[] | select(.it == $t.it and (.file == $t.file or ((.file | split("/") | last) == $n)))] | first) as $w
        | (.it // "?" | capture("\\[spec (?<k>positive|negative|edge)") // {k: "–"}) as $k
        | {name: (.it // "?" | gsub("\\[(spec|baseline-same)[^\\]]*\\] *"; "")), kind: $k.k, same: (.baseline_same == true),
           on_pr: (if .on_pr == null then null else .on_pr == "pass" end), off_pr: (if .on_main == null then null else .on_main != "pass" end),
           status: (if .status == "accepted" then "PASS" elif .status == "duplicate" then "SKIP" else "FAIL" end),
           why: (if .status == "accepted" then "" else (.reason // "") end), by: ($w.by // "not recorded")}]} end' "$VJ" > "$TMP/ai.json" 2>/dev/null || echo null > "$TMP/ai.json"
elif [ -s "$TMP/by.jsonl" ]; then
  echo '{"tests": [], "none": "This pull request has new tests, but the check that proves them did not run in this build."}' > "$TMP/ai.json"
fi

# ---------------------------------------------------------------- rows -> groups in plain words
if [ -n "$REG" ]; then
  # the same words as the Slack message (made just before this page from the same files), so both always agree
  case "$(jq -r '.text | split("\n")[0]' "$RD/slack.json" 2>/dev/null)" in *"all good"*) V=PASS ;; *"needs a look"*) V="NEEDS A LOOK" ;; *"problem found"*) V=FAIL ;; *"did not finish"*) V=INCOMPLETE ;; *) V="NO RESULT" ;; esac
  mkdir -p "$TMP/rep"; echo "Company main, nightly regression  RESULT: $V" > "$TMP/rep/report.txt"
  jq -c --slurpfile res <(cat "$RD/result.json" 2>/dev/null || echo '{}') '
    ($res[0].checks // [] | map({key: .check, value: .status}) | from_entries) as $st | .class as $cl | ($cl | split(".")[0]) as $p
    | (if $p == "unit" or $p == "lint" or $p == "schemas" or $p == "coverage" or $p == "snapshots" or $p == "catalog" then $st[$p] else null end) as $s
    | if .status == "FAIL" and $s == "FLAKY" then .status = "REVIEW" | .why = "failed once, passed when repeated on the same code. First message: \(.why)"
      elif .status == "FAIL" and $s == "BEHIND" then .status = "REVIEW" | .why = "different from what our test suite expects: the suite does not have this change yet"
      elif .status == "FAIL" and (($p == "fresh" and (.name == "cluster created" or (.name | test("^(cluster health|images (pulled|pre-loaded))")))) or ($p == "scenarios" and (.why | test("^INVALID|image could not be downloaded")))) then .status = "REVIEW" | .why = "not tested (not a chart problem): \(.why)"
      elif .status == "SKIP" and ($p | IN("fresh", "scenarios", "features", "upgrade")) and (.why | test("^(INCOMPLETE|SKIPPED|REFUSED)")) then .status = "REVIEW" | .why = "not tested: \(.why | sub("^[A-Z]+:? *"; ""))" else . end' "$TMP/raw.jsonl" > "$TMP/raw2.jsonl" && mv "$TMP/raw2.jsonl" "$TMP/raw.jsonl"
fi
if [ -n "$REG" ] && [ "$V" = PASS ] && jq -s -e 'any(.[]; .status == "FAIL" or .status == "REVIEW")' "$TMP/raw.jsonl" > /dev/null; then
  RC=3; echo "Company main, nightly regression  RESULT: INCOMPLETE" > "$TMP/rep/report.txt"; echo "WARNING: Slack says all good, but a result file has a failed test"; fi
TITLE=$(head -1 "$([ -n "$REG" ] && echo "$TMP/rep" || echo "$RD")/report.txt" 2>/dev/null | sed 's/[[:space:]]\{2,\}/  /')
[ -n "$TITLE" ] || TITLE="(report.txt missing – the build has no verdict)"
ENVB=""; [ -z "${CHART_BRANCH:-}" ] || ENVB="CHART_BRANCH=$CHART_BRANCH "; [ -z "${SPEC_FILE:-}" ] || ENVB+="SPEC_FILE=$SPEC_FILE "
jq -s -c --slurpfile u "$TMP/units.json" --arg cb "${CHART_BRANCH:-}" --arg envb "$ENVB" '
  def arrow: gsub(" -> "; " → ") | gsub("->"; "→");
  def grp($k): {spec: [1, "PR spec", "Does the PR say what it must do?"],
                lint: [2, "Lint", "Is each chart well-formed?"],
                unit: [3, "Unit Tests", "Does the chart produce the right Kubernetes objects for each setting?"],
                snapshots: [4, "Snapshots", "Is the output for each customer setup the same as the reviewed one?"],
                schemas: [5, "Schemas", "Will Kubernetes accept every object the chart makes?"],
                catalog: [6, "Feature Catalog", "Is every chart feature tracked, with tests that exist?"],
                coverage: [7, "Coverage", "Is every setting and every if/else path of the templates tested?"],
                mutation: [8, "Test Quality", "Does a test fail when the changed chart code is broken on purpose?"],
                validate: [9, "New tests of this PR (validator)", "Are the PR'"'"'s new tests real: pass on the PR, fail on main, catch breaks?"],
                scenarios: [10, "PR Tests", "Does the PR'"'"'s promise hold on a real (temporary) cluster, PR vs main?"],
                fresh: [11, "Install Tests", "Does the chart really install and work for a NEW customer (temporary kind clusters)?"],
                upgrade: [12, "Upgrade Tests", "Can customers on RELEASED versions upgrade to this build and go back (temporary kind clusters)?"],
                features: [13, "Feature Tests", "Do the options customers use really work on a cluster (temporary kind clusters)?"],
                qa: [14, "QA cluster", "Is the shared QA cluster healthy, and does upgrade + always-rollback work there?"],
                other: [99, "Other results", "Results this report does not know yet – listed by their raw names"]}[$k];
  def T: "$T";
  def classify:
    . as $r | ($r.class | split(".")) as $p
    | if $r.class == "other" then {g: "other", sub: "unreadable results", label: $r.name, repro: ""}
      elif $p[0] == "spec" then {g: "spec", sub: "spec", label: $r.name, repro: "\(T) \(if $envb != "" then "env " + $envb else "" end)ci/scripts/pr-checks.sh spec"}
      elif $p[0] == "generate" then {g: "spec", sub: "test drafts from the spec", label: $r.name, repro: "\(T) \(if $envb != "" then "env " + $envb else "" end)ci/scripts/pr-checks.sh generate"}
      elif $p[0] == "lint" then {g: "lint", sub: ($p[1] // "?"), label: "\($p[1] // "?") with \($r.name): helm lint --strict finds no problem",
                                  repro: "\(T) helm lint --strict charts/\($p[1] // "?") -f charts/\($p[1] // "?")/\($r.name)"}
      elif $p[0] == "unit" then
        ($p[1] // "?") as $c | ($u[0][$c + "\u0001" + $r.name]) as $ut | ($ut.file // null) as $tf
        | {g: "unit", sub: "\($c) › \(if ($ut.suite // "") != "" then ($ut.suite | sub("^\($c) *\\| *"; "")) else ($p[2:] | join(".")) end)",
           label: ($r.name | arrow), skipwhy: ($ut.skip // ""),
           repro: (if $tf == null then "\(T) \(if $envb != "" then "env " + $envb else "" end)ci/scripts/pr-checks.sh unit"
                   elif ($tf | startswith("ci/generated/")) then "\(T) \(if $envb != "" then "env " + $envb else "" end)ci/scripts/pr-checks.sh unit   (generated tests: \($tf))"
                   else "\(T) helm unittest -f \"tests/\($tf | split("/") | last)\" charts/\($c)   (file \($tf))" end)}
      elif $p[0] == "snapshots" then {g: "snapshots", sub: ($p[1] // "?"), label: "\($p[1] // "?"), setup \"\($r.name)\": output same as the reviewed snapshot",
                                       repro: "\(T) ci/scripts/check-snapshots.sh   (after an intended change: --update, then review git diff)"}
      elif $p[0] == "schemas" then
        ($r.class | capture("^schemas\\.k8s-(?<v>[0-9][0-9.]*[0-9])\\.(?<c>[^.]+)$") // {v: "?", c: ($p[1:] | join("."))}) as $m | $m.v as $v | $m.c as $c
        | {g: "schemas", sub: "Kubernetes \($v)", label: "\($c), setup \"\($r.name)\": every object valid for Kubernetes \($v)",
           repro: "\(T) env K8S_VERSIONS=\($v) ci/scripts/validate-schemas.sh"}
      elif $p[0] == "catalog" then {g: "catalog", sub: ($p[1] // "check"), label: (if $p[1] == "coverage" then "feature \($r.name): has tests" else $r.name end),
                                     repro: "\(T) ci/scripts/check-catalog.sh"}
      elif $p[0] == "coverage" and $p[1] == "mutations" then {g: "mutation", sub: ($p[2] // "?"), label: $r.name,
                                     repro: "\(T) env \($envb)MUTATION=changed ci/scripts/pr-checks.sh mutation"}
      elif $p[0] == "coverage" then
        ({keys: "settings (values keys): a test changes each one", branches: "template paths: a test takes every side of each if / with / range"}[$p[1]] // ($p[1] // "?")) as $what
        | {g: "coverage", sub: "\($p[2] // "?") – \($what)", label: $r.name, repro: "\(T) env COVERAGE_VERBOSE=1 ci/scripts/check-coverage.sh \($p[1] // "keys") \($p[2] // "")"}
      elif $p[0] == "validate" then {g: "validate", sub: ({tests: "new tests", promises: "spec promises", errors: "errors"}[$p[1]] // $p[1]),
                                     label: $r.name, repro: "\(T) env \($envb)VALIDATE_KEEP=1 ci/scripts/pr-prove.sh validate"}
      elif $p[0] == "scenarios" then {g: "scenarios", sub: (if $p[1] == "setup" then "set-up" else "scenarios" end), label: $r.name,
                                      repro: "\($envb)ci/scripts/pr-prove.sh scenarios   (on the host, needs Docker – not in $T)"}
      elif $p[0] == "fresh" then
        ($p[1] // "") as $k
        | ($k | capture("^k8s(?<v>[0-9]+-[0-9]+)-(?<what>.*)$") // null) as $m
        | if $m == null then {g: "fresh", sub: "set-up", label: $r.name, repro: "FRESH_K8S=1.30 FRESH_KEEP=1 ci/scripts/fresh-install.sh   (machine with Docker)"}
          else ($m.v | sub("-"; ".")) as $v
            | if ($m.what | startswith("helm")) then
                {g: "fresh", sub: "Kubernetes \($v) · Helm \($m.what | ltrimstr("helm"))", label: ($r.name | arrow),
                 repro: "FRESH_K8S=\($v) FRESH_HELM=\($m.what | ltrimstr("helm")) FRESH_KEEP=1 ci/scripts/fresh-install.sh   (machine with Docker; FRESH_KEEP=1 keeps the cluster)"}
              else {g: "fresh", sub: "Kubernetes \($v) · node groups (3-node cluster, Helm 4)", label: ($r.name | arrow),
                    repro: "FRESH_K8S=\($v) FRESH_HELM=4 FRESH_KEEP=1 ci/scripts/fresh-install.sh   (machine with Docker)"} end end
      elif $p[0] == "upgrade" then
        ($p[1:] | join(".")) as $k
        | {g: "upgrade", sub: (if $k == "setup" then "set-up" else ($k | capture("^(?<c>.*)-(?<v>[0-9][^-]*)$") // {c: $k, v: "?"} | "\(.c) \(.v) → this build") end),
           label: $r.name, repro: "KIND_KEEP=1 ci/scripts/upgrade-matrix.sh   (machine with Docker; UM_LINES=1 = newest release only)"}
      elif $p[0] == "features" then
        {g: "features", sub: ({namespace: "own namespace, webhook certificate, new CA / enroll secret", options: "customer options (scheduling, probes, labels, flags, Protect sidecar)",
                               failures: "when things go wrong (restart, wrong CA, bad probe, tainted node)", setup: "set-up"}[$p[1]] // ($p[1] // "?")), label: $r.name,
         repro: "\(if $p[1] == "setup" then "" else "CF_GROUPS=\($p[1] // "") " end)KIND_KEEP=1 ci/scripts/cluster-features.sh   (machine with Docker)"}
      elif $p[0] == "cluster" and $p[1] == "agents" then
        ({before: "now (before any upgrade)", "after-upgrade": "after the upgrade", "after-rollback": "after the rollback"}[$p[2]] // ($p[2] // "?")) as $when
        | ({config: "chart settings delivered", enrolled: "enrolled at Uptycs", feature: "features active"}[$p[3]] // ($p[3] // "?")) as $what
        | {g: "qa", sub: "agents \($when) · \($what)", label: $r.name,
           repro: "KUBECONFIG=<QA kubeconfig> ci/scripts/cluster-agents.sh \($p[2] // "before")   (read-only; AGENT_RELEASES=<ns>/<release> for one)"}
      elif $p[0] == "cluster" then
        {g: "qa", sub: ({lock: "lock (one run at a time)", check: "health check (read-only)", upgrade: "upgrade + always rollback"}[$p[1]] // ($p[1] // "?")),
         label: $r.name, repro: "LOCK_HOLDER=<you> KUBECONFIG=<QA kubeconfig> ci/scripts/cluster-run.sh check\(if $p[1] == "upgrade" then " upgrade" else "" end)   (JENKINS_SETUP section 7/9)"}
      else {g: "other", sub: "\($r.file) – \($r.class)", label: $r.name, repro: ""} end;
  [ .[] | . as $r | classify as $c
    | ($r.status | if . == "FAIL" and $c.g == "snapshots" and $cb != "" and ($r.why | test("output changed")) then "REVIEW" else . end) as $st
    | (if $st == "REVIEW" and $c.g == "snapshots" then "output CHANGED by this branch – a reviewer decides if it is intended (diff in the Snapshots stage log)"
       elif $st == "SKIP" and ($c.skipwhy // "") != "" then $c.skipwhy
       else $r.why end) as $why
    | ([$r.detail | split("\n")[] | select(test("^ *Repro: "))] | first // null | if . == null then null else sub("^ *Repro: *"; "") end) as $own
    | (if $c.g == "snapshots" then 300 else 15 end) as $max   # a changed snapshot: the page shows what changed
    | {gi: grp($c.g)[0], group: grp($c.g)[1], question: grp($c.g)[2], sub: $c.sub, name: $c.label, status: $st, why: $why,
       repro: ($own // $c.repro), detail: ($r.detail | split("\n") | map(select(test("^ *Repro: ") | not)) | .[0:$max] | join("\n")),
       more: (($r.detail | split("\n") | length) > $max), source: $r.file, k8s: ($r.k8s // "")} ]
  | sort_by(.gi)' "$TMP/raw.jsonl" > "$TMP/rows.json" || { echo "ERROR: could not build the test list" >&2; exit 2; }

echo null > "$TMP/reg.json"
if [ -n "$REG" ]; then
  WEB=""; [[ "${MAIN_REPO:-https://github.com/uptycslabs/kspm-helm-charts.git}" =~ ^(https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+)$ ]] && WEB=${BASH_REMATCH[1]%.git}
  jq -n --arg web "$WEB" --arg subj "$(sed -nE '2s/^main [0-9a-f]+ \((.*)\) · helm-automation .*$/\1/p' "$RD/summary.txt" 2>/dev/null)" --slurpfile res <(cat "$RD/result.json" 2>/dev/null || echo '{}') \
    --arg um "${UM_STATE:-none}" --arg fr "${FRESH_STATE:-none}" --arg fe "${FEATURES_STATE:-none}" --arg pc "${CASES_STATE:-none}" '
    $res[0] as $r | ($subj | (capture("^Merge pull request #(?<n>[0-9]+)") // capture("\\(#(?<n>[0-9]+)\\)$") // {n: ""}).n) as $last
    | {main: ($r.main // ""), main_url: (if $web == "" or ($r.main // "") == "" then "" else "\($web)/commit/\($r.main)" end), subject: $subj, last_pr: $last, web: $web, suite: ($r.suite // "")[0:7], base: ($r.base // "")[0:7],
       steps: {"12": $um, "11": $fr, "13": $fe, "10": $pc},
       causes: [($r.checks // [])[] | select(.status != "PASS") | ((.who // "") | capture("^PR #(?<n>[0-9]+)$") // {n: ""}).n as $n
         | {check: .check, status: .status, pr: $n, who: (.who // ""), look: (.status | IN("BEHIND", "FLAKY")),
            say: ({BROKEN: (if ((.detail // "") | contains("cannot run at all")) then "cannot run since" else "fails since" end), BEHIND: "is different since", FLAKY: "failed once, passed when repeated on the same code", SUITE: "fails because of our own test suite, not because of a new PR",
                   INFRA: "could not be completed (tool or setup problem), so its result is unknown", INCOMPLETE: "fails, but the PR that caused it was not found"}[.status]),
            next: ({BROKEN: "the developer of \(if $n != "" then "PR #\($n)" else "that change" end) and QA: is it a bug in the PR, or does our test need an update?", BEHIND: (if $n != "" then "QA: check the change, then run Helm-add-to-suite for PR #\($n)" else "QA: check the change, then update our suite" end)}[.status] // "Helm-automation team: see the build log")}]}' > "$TMP/reg.json" || exit 2
  # a step that should have run but left no results is a red row, never a gap nobody sees
  jq --arg repo "${MAIN_REPO:-https://github.com/uptycslabs/kspm-helm-charts.git}" --slurpfile g "$TMP/reg.json" --slurpfile res <(cat "$RD/result.json" 2>/dev/null || echo '{}') '
    . as $rows | def add($gi; $name; $q; $why): if any($rows[]; .gi == $gi and (.status == "FAIL" or .status == "REVIEW")) then empty
      else {gi: $gi, group: $name, question: $q, sub: "whole step", norun: true, name: "\($name): \(if any($rows[]; .gi == $gi) then "not finished, results may be only a part" else "no result" end)", status: "REVIEW", why: $why, repro: "", detail: "", more: false, source: "", k8s: ""} end;
    [.[], ({"10": "Merged PR Tests", "11": "Install Tests", "12": "Upgrade Tests", "13": "Feature Tests"} | to_entries[] | . as $e | $g[0].steps[$e.key] | select(. != "off" and (. != "passed" or (any($rows[]; .gi == ($e.key | tonumber)) | not)))
       | add($e.key | tonumber; $e.value; ""; if . == "none" then "this test did not start" else "this test did not run to its end" end)),
     (([$res[0].checks[]? | . as $k | select(.status != "PASS" or (any($rows[]; .gi == ({lint: 2, unit: 3, snapshots: 4, schemas: 5, catalog: 6, coverage: 7}[$k.check])) | not)) | .check] | if ($res[0].checks // []) == [] then ["lint", "unit", "snapshots", "schemas", "catalog", "coverage"] else . end)[] | . as $c
       | {lint: [2, "Lint"], unit: [3, "Unit Tests"], snapshots: [4, "Snapshots"], schemas: [5, "Schemas"], catalog: [6, "Feature Catalog"], coverage: [7, "Coverage"]}[$c] as $x | add($x[0]; $x[1]; ""; "this check did not start, or could not run to its end"))]
    | map(if .gi == 10 then .group = "Merged PR Tests" | .question = "Does main still do what each merged PR promised?"
            | (.name | capture("^pr(?<n>[0-9]+)-[^ ]* (?<t>.*)$") // null) as $m | if $m then .sub = "PR #\($m.n)" | .name = "PR #\($m.n): \($m.t | sub(" *\\[spec [^\\]]*\\]"; "") | gsub(" -> "; " → "))" else . end
            | .repro = "git fetch \($repo) +refs/heads/main:refs/regression/main && ci/scripts/regression-clusters.sh pr-cases   (machine with Docker; it reads company main itself)"
          elif .gi == 4 and .status == "REVIEW" and (.norun | not) then .reg = true | .why = "the chart output is not the same as the last reviewed one"
          elif .gi == 12 then .sub |= sub("→ this build"; "→ latest main") | .name |= sub("this build"; "latest main") else . end) | sort_by(.gi)' "$TMP/rows.json" > "$TMP/rows2.json" && mv "$TMP/rows2.json" "$TMP/rows.json" || exit 2
fi

RJ=$TMP/report.json; jq -e 'select(type == "object")' "$RD/report.json" > "$RJ" 2>/dev/null || echo '{}' > "$RJ"
COMMIT=$(jq -r '.commit // ""' "$RJ"); [ -n "$COMMIT" ] || COMMIT=${GIT_COMMIT:-$(git -c safe.directory='*' rev-parse HEAD 2>/dev/null)}
# What we tested (top of the page): the PR with its GitHub link, and what its spec says. Never guessed: no spec = say so.
PRN=""; [[ "${CHART_BRANCH:-}" =~ ^pr/([0-9]+)$ ]] && PRN=${BASH_REMATCH[1]}
SLUG=""; [[ "${CHART_REPO:-https://github.com/uptycslabs/kspm-helm-charts.git}" =~ github\.com[:/]([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/?$ ]] && SLUG=${BASH_REMATCH[1]%.git}
SPEC=""; SPECST=none; PRNAME=""; echo '{}' > "$TMP/spec.json"
if [ -n "$PRN" ]; then
  for f in "${SPEC_FILE:-}" "ci/specs/pr-$PRN.yaml"; do [ -n "$f" ] && [ -f "$f" ] && { SPEC=$f; break; }; done
fi
if [ -n "$SPEC" ]; then
  if yq -o=json '.' "$SPEC" 2>/dev/null | jq -e --arg n "$PRN" 'select(type == "object" and (.pr | tostring) == $n)
       | {jira: (.jira // "" | tostring), promise: (.title // "" | tostring), charts: ([.charts // [] | if type == "array" then .[] else . end | tostring])}' > "$TMP/spec.json" 2>/dev/null; then
    SPECST=ok; PRNAME=$(sed -nE "s/^#.*PR #$PRN \"(.*)\".*/\1/p" "$SPEC" | head -1)
  else SPECST=unreadable; echo '{}' > "$TMP/spec.json"; fi
fi
jq -n --arg n "$PRN" --arg slug "$SLUG" --arg name "$PRNAME" --arg st "$SPECST" --arg sha "$(jq -r '.commit // ""' "$RJ")" --slurpfile s "$TMP/spec.json" '
  if $n == "" then null else ($s[0] // {}) as $s | {number: ($n | tonumber), name: $name, url: (if $slug == "" then "" else "https://github.com/\($slug)/pull/\($n)" end),
    commit: $sha[0:7], commit_url: (if $slug == "" or ($sha | test("^[0-9a-f]{7,40}$") | not) then "" else "https://github.com/\($slug)/commit/\($sha)" end),
    spec: $st, promise: ($s.promise // ""), charts: ($s.charts // []), jira: ($s.jira // ""),
    jira_url: (if ($s.jira // "") | test("^[A-Z][A-Z0-9]*-[1-9][0-9]*$") then "https://uptycsjira.atlassian.net/browse/\($s.jira)" else "" end)} end' > "$TMP/pr.json" || echo null > "$TMP/pr.json"
jq -n --slurpfile reg "$TMP/reg.json" --slurpfile pr "$TMP/pr.json" --slurpfile r "$TMP/rows.json" --slurpfile rep "$RJ" --slurpfile ai "$TMP/ai.json" --arg commit "${COMMIT:0:7}" --arg title "$TITLE" --arg url "${BUILD_URL:-}" --arg img "$IMG" --arg cb "${CHART_BRANCH:-}" \
  --arg repo "${CHART_REPO:-https://github.com/uptycslabs/kspm-helm-charts.git}" '
  $r[0] as $rows
  | {title: $title, build_url: $url, chart_branch: $cb, pr: $pr[0], regression: $reg[0], commit: $commit, finished: (now + 19800 | strftime("%d %b %Y, %H:%M IST")), ai: $ai[0],
     report: ($rep[0] | {failures: (.failures // []), incomplete: (.incomplete // []), limitations: (.limitations // []), stages: (.stages // [])}),
     first_step: (if $reg[0] then "$T ci/scripts/use-chart-branch.sh \($repo) main   (puts the charts of company main in place, with our tests; afterwards: git checkout -- charts)" elif $cb == "" then "" else "$T ci/scripts/use-chart-branch.sh \($repo) \($cb)   (puts this branch'"'"'s charts in place, with our tests; afterwards: git checkout -- charts)" end),
     repro_prefix: "docker run --rm --network=host -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace \($img)",
     totals: {all: ($rows | length), pass: ([$rows[] | select(.status == "PASS")] | length), fail: ([$rows[] | select(.status == "FAIL")] | length),
              review: ([$rows[] | select(.status == "REVIEW")] | length), skip: ([$rows[] | select(.status == "SKIP")] | length)},
     rows: $rows}' > "$OUT_JSON" || { echo "ERROR: could not write $OUT_JSON" >&2; exit 2; }

# ---------------------------------------------------------------- text
jq -r --argjson incomplete "$([ "$RC" = 3 ] && echo true || echo false)" '
  def sym: {PASS: "PASS  ", FAIL: "FAIL  ", REVIEW: "LOOK  ", SKIP: "SKIP  "}[.];
  def counts($x): "\([$x[] | select(.status == "PASS")] | length) passed"
     + ([$x[] | select(.status == "FAIL")] | length | if . > 0 then " · \(.) FAILED" else "" end)
     + ([$x[] | select(.status == "REVIEW")] | length | if . > 0 then " · \(.) need a look" else "" end)
     + ([$x[] | select(.status == "SKIP")] | length | if . > 0 then " · \(.) skipped" else "" end);
  def item: "  \(.status | sym)[\(.group) › \(.sub)] \(.name)"
     + (if .why != "" then "\n          why:   \(.why)" else "" end)
     + (if .detail != "" and .status == "FAIL" then "\n" + (.detail | split("\n") | .[0:15] | map("          | " + .) | join("\n")) + (if .more or (.detail | split("\n") | length) > 15 then "\n          | (… more in the stage log)" else "" end) else "" end)
     + (if .repro != "" then "\n          Repro: \(.repro)" else "" end);
  . as $d
  | "HELM CHART TEST CASES – \($d.title)",
    (if $d.build_url != "" then "Build: \($d.build_url)" else empty end),
    "The build RESULT above is decided by report.txt; this file lists every test case behind it.",
    "Totals: \($d.totals.all) test cases – \($d.totals.pass) passed · \($d.totals.fail) failed · \($d.totals.review) need a look · \($d.totals.skip) skipped",
    (if $incomplete then "WARNING: some results could not be read or none were found – this list is INCOMPLETE (see \"Other results\")." else empty end),
    "Repro commands: run from the repo root; $T = \($d.repro_prefix)",
    (if $d.first_step != "" then "This build tested \($d.chart_branch). Before any Repro, first run: \($d.first_step)" else empty end),
    "Symbols: PASS = checked and right · FAIL = checked and wrong · LOOK = a person must decide · SKIP = not run here, reason given (known bugs turn red when fixed)",
    "",
    ([$d.rows[] | select(.status == "FAIL")] | if length > 0 then "==== FAILED (\(length)) – start here", (.[] | item), "" else empty end),
    ([$d.rows[] | select(.status == "REVIEW")] | if length > 0 then "==== NEED A LOOK (\(length))", (.[] | item), "" else empty end),
    ([$d.rows[] | select(.status == "SKIP" and .group != "Coverage")] | if length > 0 then "==== SKIPPED (\(length)) – each with its reason" + ([$d.rows[] | select(.status == "SKIP" and .group == "Coverage")] | length | if . > 0 then " (+\(.) coverage exceptions: see Coverage)" else "" end), (.[] | "  SKIP  [\(.group) › \(.sub)] \(.name)\n          why:   \(.why)"), "" else empty end),
    "==== EVERY TEST CASE, BY GROUP",
    ($d.rows | group_by(.gi)[] | . as $g
     | "", "== \($g[0].gi). \($g[0].group | ascii_upcase) – \($g[0].question)   (\(counts($g)))",
       if $g[0].group == "Coverage" then
         ($g | group_by(.sub)[] | "   \(.[0].sub): \(counts(.))   Repro: \(.[0].repro)",
           (.[] | select(.status == "FAIL" or .status == "REVIEW") | "     \(.status | sym)\(.name)" + (if .why != "" then " – \(.why)" else "" end))),
         "   (every coverage row, with its reason: test-cases.html)"
       else
         ($g | group_by(.sub)[] | . as $s
          | ([$s[].repro] | unique) as $rp
          | "-- \($s[0].sub)" + (if ($rp | length) == 1 and $rp[0] != "" then "      Repro: \($rp[0])" else "" end),
            ($s[] | "   \(.status | sym)\(.name)" + (if .status != "PASS" and .why != "" then "\n          why:   \(.why)" else "" end)
                    + (if ($rp | length) > 1 and .repro != "" then "\n          Repro: \(.repro)" else "" end)))
       end)' "$OUT_JSON" > "$OUT_TXT" || { echo "ERROR: could not write $OUT_TXT" >&2; exit 2; }

# ---------------------------------------------------------------- html + its style (template, style and logo: lib/)
page() {   # page css|html <style file>
  jq -r --arg part "$1" --rawfile css "$2" --rawfile logo "$LIB/test-report-logo.svg" --argjson incomplete "$([ "$RC" = 3 ] && echo true || echo false)" \
    -f "$LIB/test-report-html.jq" "$OUT_JSON"
}
{ cat "$LIB/test-report.css" && page css /dev/null; } > "$OUT_CSS" && page html "$OUT_CSS" > "$OUT_HTML" || {
  rm -f "$OUT_HTML" "$OUT_CSS"; echo "ERROR: could not write $OUT_HTML" >&2; exit 2; }

# ---------------------------------------------------------------- Slack link
if [ -n "${BUILD_URL:-}" ] && [ -f "$SLACK" ]; then
  if jq --arg l "<${BUILD_URL%/}/artifact/$RD/test-cases.html|See all test cases>" '.text += "\n" + $l' "$SLACK" > "$TMP/slack.json" 2>/dev/null; then
    cp "$TMP/slack.json" "$SLACK"
  else echo "WARNING: could not add the test case link to $SLACK (Slack message unchanged)"; fi
fi

# ---------------------------------------------------------------- console
jq -r '
  "", "==== TEST CASES – \(.title)",
  "\(.totals.all) test cases: \(.totals.pass) passed · \(.totals.fail) failed · \(.totals.review) need a look · \(.totals.skip) skipped",
  (.rows | group_by(.gi)[] | "  \(.[0].group): \(length) – \([.[] | select(.status == "PASS")] | length) passed, \([.[] | select(.status == "FAIL")] | length) failed, \([.[] | select(.status == "REVIEW")] | length) need a look, \([.[] | select(.status == "SKIP")] | length) skipped"),
  ([.rows[] | select(.status == "FAIL" or .status == "REVIEW")] | if length > 0 then "", "Failed / need a look:", (.[] | "  \(if .status == "FAIL" then "FAIL" else "LOOK" end)  [\(.group) › \(.sub)] \(.name)\n        why:   \(.why)\n        Repro: \(.repro)") else empty end)' "$OUT_JSON"
echo "Full list: $OUT_TXT · $OUT_HTML"
[ "$RC" = 3 ] && echo "WARNING: some results could not be read or none were found – the list is INCOMPLETE"
exit "$RC"
