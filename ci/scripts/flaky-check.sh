#!/usr/bin/env bash
# =============================================================================
# flaky-check.sh – does every NEW test give the same answer every time? (AI-test accuracy, step 4 – not wired into
# Jenkins or the AI draft yet.) Same code, same test, sometimes green and sometimes red = FLAKY: nobody can trust it.
# The charts really have output that changes per run: the kubequery hostname holds the current time when no cluster
# name is set, and the webhooks get new random certificates each time.
#
# Every new test file runs on the PR's code (temporary copies, nothing in the repo is changed):
#   alone   FLAKY_RUNS times (default 3), one after the other, at least 1 s apart (the chart's clock counts seconds).
#           All these runs share ONE copy: helm-unittest writes a missing snapshot in the first run and compares in
#           the next ones – with a fresh copy per run a snapshot of a random value would always pass.
#   full    once together with all tests of the chart (at the same time, in its own copy): does it depend on others?
#
# Decided per TEST, never from the total (two tests that swap green and red keep the same total):
#   STABLE    green in every run
#   FAILING   red in every run – a real failure, not flaky
#   FLAKY     green in one run, red in another (says which, + the message of the first red run)
#   ERROR     did not run in some run (skipped, broken suite, time limit, no result) – never counted as green or red
#
# Usage: ci/scripts/flaky-check.sh <after-dir> <chart>:<test file> ...
#   after-dir            the PR's code, with charts/<chart>/
#   <chart>:<test file>  a new helm-unittest suite for that chart (values paths relative to the chart's tests/)
# Output: report on stdout; FLAKY_OUT=<dir> also writes flaky-report.json + flaky-report.txt there.
# Exit: 0 STABLE · 1 FLAKY (at least one) · 3 FAILING (none flaky) · 2 ERROR (something could not be measured; flaky
#   and failing tests are still listed).
# Env: FLAKY_RUNS (2-10, default 3), FLAKY_GAP (whole seconds between runs, 1-60, default 1 – always + 0.1),
#      FLAKY_TIMEOUT (s per run, default 120)
# Not found: a test that breaks only much later (a certificate that expires in a year), cluster tests.
# Needs: bash, jq, yq (v4), awk, helm + helm-unittest (the CI tool image).
# =============================================================================
set -uo pipefail
REPO=$(pwd)
usage() { sed -n '/^# Usage/,/^#   <chart>:<test file>/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die() { echo "ERROR: $*" >&2; exit 2; }
[ $# -ge 2 ] || usage
AFTER_ARG=$1; AFTER=$(cd "$1" 2>/dev/null && pwd) || die "folder $1 not found"; shift
for t in jq yq awk helm; do command -v $t > /dev/null || die "$t not found – run inside the CI tool image"; done
RUNS=${FLAKY_RUNS:-3}; GAP=${FLAKY_GAP:-1}; TIMEOUT=${FLAKY_TIMEOUT:-120}
[[ $RUNS =~ ^([2-9]|10)$ ]] || die "FLAKY_RUNS must be 2-10, got '$RUNS'"
[[ $GAP =~ ^([1-9]|[1-5][0-9]|60)$ ]] || die "FLAKY_GAP must be whole seconds 1-60, got '$GAP' (below 1 s the chart's clock may not move)"
[[ $TIMEOUT =~ ^[1-9][0-9]{0,3}$ ]] || die "FLAKY_TIMEOUT must be whole seconds 1-9999, got '$TIMEOUT'"
T=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
ERRORS=()

# ---- install every new file in both copies; each test gets an ID as its name (two tests may have the same name)
mkdir -p "$T/alone/charts" "$T/full/charts"; ln -s "$REPO/ci" "$T/alone/ci"; ln -s "$REPO/ci" "$T/full/ci"
: > "$T/tests.jsonl"; CHARTS=(); no=0
for arg in "$@"; do
  c=${arg%%:*}; src=${arg#*:}; no=$((no + 1))
  [ "$c" != "$arg" ] && [[ $c =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { ERRORS+=("argument '$arg' is not <chart>:<test file>"); continue; }
  [ -f "$AFTER/charts/$c/Chart.yaml" ] || { ERRORS+=("chart $c does not exist in $AFTER_ARG"); continue; }
  [ -f "$src" ] || { ERRORS+=("test file $src not found"); continue; }
  # one line per YAML document: exactly one suite with a list of tests
  n=$(yq -r '.tests | select(tag == "!!seq") | length' "$src" 2>/dev/null) || n=""
  [[ $n =~ ^[1-9][0-9]*$ ]] || { ERRORS+=("test file $src is not one helm-unittest suite with tests"); continue; }
  if [ ! -d "$T/alone/charts/$c" ]; then
    cp -R "$AFTER/charts/$c" "$T/alone/charts/$c" && cp -R "$AFTER/charts/$c" "$T/full/charts/$c" || die "cannot copy chart $c"
    mkdir -p "$T/alone/charts/$c/tests" "$T/full/charts/$c/tests"; CHARTS+=("$c")
  fi
  yq -o=json "$src" | jq -c --arg c "$c" --arg f "$src" --arg n "$no" \
    '.tests | to_entries[] | {id: "flk\($n).\(.key)", chart: $c, file: $f, it: (.value.it // "(test \(.key + 1), no name)")}' >> "$T/tests.jsonl"
  # only the names change – the rest of the file stays as written
  N=$no yq '.tests |= (to_entries | map(.value.it = "flk" + strenv(N) + "." + (.key | tostring) | .value))' "$src" \
    > "$T/alone/charts/$c/tests/flk${no}_test.yaml" || { ERRORS+=("test file $src cannot be read"); continue; }
  cp "$T/alone/charts/$c/tests/flk${no}_test.yaml" "$T/full/charts/$c/tests/"
done

# ---- run
# one <copy> <chart> <run name> [-f <file>]... -> $T/res.<chart>.<run>: id, run, pass|fail|notrun, message (tabs)
one() {
  local tree=$1 c=$2 run=$3 o="$T/run.$2.$3" rc=0; shift 3
  (cd "$tree/charts" && timeout "$TIMEOUT" helm unittest -t JUnit -o "$o.xml" "$@" "$c") > "$o.log" 2>&1 || rc=$?
  awk -v run="$run" '
    function out() { if (cur ~ /^flk[0-9]+\.[0-9]+$/) print cur "\t" run "\t" st "\t" m; cur = "" }
    /<testcase / { cur = $0; sub(/.* name="/, "", cur); sub(/".*/, "", cur); st = "pass"; m = "" }
    /<testcase .*\/>[ \t]*$/ { out() }
    /<failure|<error/ && cur != "" && st != "fail" {
      st = "fail"; m = $0; sub(/.*<(failure|error)[^>]*>/, "", m); sub(/<\/(failure|error)>.*/, "", m); gsub(/\t/, " ", m) }
    /<skipped/ && cur != "" { st = "notrun"; m = "skipped" }
    /<\/testcase>/ && cur != "" { out() }' "$o.xml" 2>/dev/null > "$T/res.$c.$run"
  case $rc in
    124|143) echo "chart $c, run $run: stopped at the time limit of $TIMEOUT s" > "$T/err.$c.$run" ;;
    0) ;;
    *) # alone only our tests run: a red exit code without one red or missing test = a result we do not understand
       if [ "$run" != full ] && ! awk -F'\t' '$3 != "pass" { f = 1 } END { exit !f }' "$T/res.$c.$run"; then
         echo "chart $c, run $run: helm unittest failed (exit $rc) without a failed test: $(grep -v '^[[:space:]]*$' "$o.log" | tail -3 | tr '\n\t' '  ' | cut -c1-300)" > "$T/err.$c.$run"
       fi ;;
  esac
}
alone() {
  local c=$1 r f fargs=()
  for f in "$T/alone/charts/$c/tests"/flk*_test.yaml; do fargs+=(-f "tests/$(basename "$f")"); done
  for ((r = 1; r <= RUNS; r++)); do
    [ "$r" = 1 ] || sleep "$GAP.1"
    one "$T/alone" "$c" "$r" "${fargs[@]}"
  done
}
echo "== Flaky check: $(wc -l < "$T/tests.jsonl" | tr -d ' ') new test(s), $RUNS runs alone + 1 with the full suite"
for c in "${CHARTS[@]+"${CHARTS[@]}"}"; do
  alone "$c" & one "$T/full" "$c" full &
done
wait
for f in "$T"/err.*; do [ -f "$f" ] && ERRORS+=("$(<"$f")"); done
[ -s "$T/tests.jsonl" ] || [ ${#ERRORS[@]} -gt 0 ] || ERRORS+=("no test was read")

# ---- decide, per test
cat "$T"/res.* 2>/dev/null | jq -R -s -c 'split("\n") | map(select(. != "") | split("\t") | {id: .[0], run: .[1], res: .[2], msg: (.[3] // "")})' > "$T/res.json"
jq -n --slurpfile ts "$T/tests.jsonl" --slurpfile rs "$T/res.json" --argjson runs "$RUNS" --arg after "$AFTER_ARG" \
  --argjson errs "$(printf '%s\n' "${ERRORS[@]+"${ERRORS[@]}"}" | jq -R -s -c 'split("\n") | map(select(. != ""))')" '
def unxml: gsub("&lt;"; "<") | gsub("&gt;"; ">") | gsub("&#34;|&quot;"; "\"") | gsub("&#39;|&apos;"; "\u0027") | gsub("&amp;"; "&");
([range(1; $runs + 1) | tostring] + ["full"]) as $names
| [$ts[] | . as $t
   | [$names[] as $n | ([$rs[0][] | select(.id == $t.id and .run == $n)] | first) as $r | {run: $n, res: ($r.res // "notrun"), msg: ($r.msg // "")}] as $all
   | ([$all[].res] | unique) as $u
   | ([$all[] | select(.run != "full") | .res] | unique) as $alone
   | {chart, file, it, runs: ($all | map({(.run): .res}) | add),
      status: (if ($u | index("pass")) and ($u | index("fail")) then "FLAKY"
               elif ($u | index("notrun")) then "ERROR"
               elif $u == ["fail"] then "FAILING" else "STABLE" end)}
   | .reason = (if .status == "FLAKY" then
                  (if $alone == ["pass"] then "green alone, red with the full suite – it depends on the other tests"
                   elif $alone == ["fail"] then "red alone, green with the full suite – it depends on the other tests"
                   else "same code, different answer" end)
                elif .status == "ERROR" then "did not run in: \([$all[] | select(.res == "notrun") | .run + (if .msg != "" then " (\(.msg))" else "" end)] | join(", "))"
                elif .status == "FAILING" then "red in every run – a real failure, not flaky" else "" end)
   | .first_red = (([$all[] | select(.res == "fail")] | first | .msg // "") | unxml | gsub("[[:space:]]+"; " ") | ltrimstr(" ") | .[0:300])
   | .repro = (if .status == "STABLE" then "" else "FLAKY_RUNS=5 ci/scripts/flaky-check.sh \($after) \(.chart):\(.file)" end)] as $tests
| {errors: $errs, runs_alone: $runs, tests: $tests,
   summary: (reduce $tests[] as $t ({STABLE: 0, FLAKY: 0, FAILING: 0, ERROR: 0}; .[$t.status] += 1))}
| .result = (if .errors != [] or .summary.ERROR > 0 then "ERROR" elif .summary.FLAKY > 0 then "FLAKY"
             elif .summary.FAILING > 0 then "FAILING" else "STABLE" end)' > "$T/report.json" || die "could not compare the runs (jq failed)"

jq -r '
  (.tests[] | "\(.status + (" " * (8 - (.status | length))))  \(.it)  [\(.chart): \(.file)]",
     (if .status != "STABLE" then "          runs: \(.runs | to_entries | map("\(.key)=\(.value)") | join(" "))", "          why:  \(.reason)",
        (if .first_red != "" then "          first red run: \(.first_red)" else empty end), "          Repro: \(.repro)" else empty end)),
  (.errors[] | "ERROR  \(.)"),
  "",
  (.summary | "tests \(.STABLE + .FLAKY + .FAILING + .ERROR): stable \(.STABLE), flaky \(.FLAKY), failing \(.FAILING), not measured \(.ERROR)"),
  "FLAKY CHECK: \(.result)"' "$T/report.json" > "$T/report.txt" || die "could not write the report"
cat "$T/report.txt"
if [ -n "${FLAKY_OUT:-}" ]; then
  mkdir -p "$FLAKY_OUT" && cp "$T/report.json" "$FLAKY_OUT/flaky-report.json" && cp "$T/report.txt" "$FLAKY_OUT/flaky-report.txt" || die "cannot write to FLAKY_OUT=$FLAKY_OUT"
fi
case $(jq -r .result "$T/report.json") in STABLE) exit 0;; FLAKY) exit 1;; FAILING) exit 3;; *) exit 2;; esac
