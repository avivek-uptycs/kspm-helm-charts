#!/usr/bin/env bash
# =============================================================================
# check-cases.sh – does every FIND case have an ACCEPTED test? (AI-test accuracy, step 2 – used by
# ai-draft-check.sh.) Plain code decides which case a test covers – never a test name, never the writer's claim.
#
# Inputs: cases.json from find-cases.sh, the validator's report.json (validate-tests.sh, VALIDATE_OUT) – only tests it
# ACCEPTED count (they pass on the PR and catch a break of the change) – and the PR's spec (its untested_cases).
#
# A case needs tests when the PR changes its output (pr_changes_output). It is COVERED when, for every template the
# case changes (any profile), an accepted test of that chart
#   - renders that template (its template / templates, or the suite's; none named = all templates), and
#   - sets the key to one of the case's inputs. What a test sets is read by lib/test-meaning.jq (the validator's
#     reader; as helm-unittest: all values files, then set – suite first, then the test; "a.b: 1" = "a: {b: 1}"); not set
#     anywhere = unset (the chart default). Values match EXACTLY, or by KIND when the case's input is made up:
#     any other non-empty text = text, text with a space or colon = text-special, a positive number = one, a negative
#     number = minus-one, a list of 2+ = list-two, a non-empty map = map-one. true/false, "true"/"false", "", null,
#     0, "1", [], {} and unset always match exactly. A list key with real items (FIND: list-real, list-real-several,
#     list-without-<field>) matches by SHAPE: 1 item / 2+ items as in the case, and the items fill in the same fields with
#     the same type (a field no real item has is ignored; empty or null is neither filled in nor left out).
#     An element set by index (a.b[0].x) matches nothing. A key whose PARENT is null (a: null for a.b) matches nothing, also
#     when a.b is set too: the chart usually stops at the parent, so the case itself was not exercised. Every match says which (exact / by kind).
# A template marked "collateral" by FIND (it only came back or went away because the whole chart failed on one side) needs
# no test; the failure itself (RENDER-FAILED) does. A template the case changes that no such test renders = PARTLY covered; none = MISSING.
# untested_cases (spec): a case listed there with a reason is SKIPPED – except a QUESTION case (FIND: text vs real
# value, or ""/null): its behaviour must be locked by a test until the developer answers -> SKIP REFUSED. A listed ID
# that is not in cases.json = UNKNOWN SKIP (stale or typo). A listed case that is covered anyway = a warning.
#
# Usage: ci/scripts/check-cases.sh <cases.json> <report.json> <spec | -> <chart>:<test file> ...
#   the <chart>:<test file> list = the one given to validate-tests.sh (report.json names tests by that path)
#   CASES_AFTER   the PR's code (charts/<chart>/tests/ holds the values files the suites name); default: .
#   CASES_OUT     also write cases-report.json + cases-report.txt to this folder
# Output: report on stdout. Exit: 0 PASS (every case covered or skipped) · 3 MISSING (a case or template without an
#   accepted test) · 1 FAIL (skip refused / unknown skip) · 2 ERROR (bad input, unstable FIND run, unreadable test).
# Needs: bash, jq, yq (v4) (the CI tool image).
# =============================================================================
set -uo pipefail
usage() { sed -n '/^# Usage/,/^#   CASES_OUT/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[ $# -ge 3 ] || usage
CJ=$1; RJ=$2; SPEC=$3; shift 3
for t in jq yq; do command -v $t > /dev/null || { echo "ERROR: $t not found – run inside the CI tool image" >&2; exit 2; }; done
HERE=$(cd "$(dirname "$0")" && pwd); LIB=${CASES_LIB:-$HERE/lib}
AFTER=$(cd "${CASES_AFTER:-.}" 2>/dev/null && pwd) || { echo "ERROR: CASES_AFTER folder not found" >&2; exit 2; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
ERRORS=()
jq -e '.keys | type == "array"' "$CJ" > /dev/null 2>&1 || { echo "ERROR: $CJ is not a find-cases.sh cases.json" >&2; exit 2; }
jq -e '.tests | type == "array"' "$RJ" > /dev/null 2>&1 || { echo "ERROR: $RJ is not a validate-tests.sh report.json" >&2; exit 2; }
[ "$(jq '.unstable // [] | length' "$CJ")" = 0 ] || ERRORS+=("cases.json has unstable renders – its cases cannot be trusted (run FIND again)")
[ "$(jq -r '.errors // [] | length' "$RJ")" = 0 ] || ERRORS+=("report.json has validator errors – its accepted tests cannot be trusted")

# ---- skips from the spec
SKIPS='[]'
if [ "$SPEC" != - ]; then
  [ -f "$SPEC" ] || { echo "ERROR: spec $SPEC not found" >&2; exit 2; }
  SKIPS=$(yq -o=json -I=0 '.untested_cases // []' "$SPEC" 2>/dev/null) || { echo "ERROR: spec $SPEC is not valid YAML" >&2; exit 2; }
fi

# ---- what every given test sets (the validator's reader)
meanings() {  # meanings <suite file> <values dir> <name in report> -> JSON list (as validate-tests.sh)
  local f=$1 d=$2 vf='{}' p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ -f "$d/$p" ]; then vf=$(jq -c --arg p "$p" --argjson v "$(yq -o=json -I0 . "$d/$p" 2>/dev/null || echo '{}')" '.[$p] = ($v // {})' <<<"$vf")
    else vf=$(jq -c --arg p "$p" '.[$p] = {"__missing__": $p}' <<<"$vf"); fi
  done < <(yq -r '[.values[]?, .tests[]?.values[]?] | unique | .[]' "$f" 2>/dev/null)
  yq -o=json "$f" 2>/dev/null | jq -c --argjson vf "$vf" --arg file "$3" -f "$LIB/test-meaning.jq"
}
echo '[]' > "$T/m.json"
for arg in "$@"; do
  c=${arg%%:*}; src=${arg#*:}
  [ "$c" != "$arg" ] && [ -n "$c" ] || { ERRORS+=("argument '$arg' is not <chart>:<test file>"); continue; }
  [ -f "$src" ] || { ERRORS+=("test file $src not found"); continue; }
  m=$(meanings "$src" "$AFTER/charts/$c/tests" "$src") || m=""
  [ -n "$m" ] || { ERRORS+=("test file $src cannot be read (not a helm-unittest suite?)"); continue; }
  jq -c --arg c "$c" --argjson m "$m" '. + [$m[] | . + {chart: $c}]' "$T/m.json" > "$T/m2" && mv "$T/m2" "$T/m.json"
done

# ---- decide
jq -n --slurpfile cj "$CJ" --slurpfile rj "$RJ" --slurpfile ms "$T/m.json" --argjson skips "$SKIPS" \
  --argjson errs "$(printf '%s\n' "${ERRORS[@]+"${ERRORS[@]}"}" | jq -R -s -c 'split("\n") | map(select(. != ""))')" '
def kind:   # the input name a test value counts as (FIND slugs); "unset" when absent
  if . == {"__unset__": true} then "unset" elif . == {"__null_parent__": true} then "null-parent" elif . == {"__by_index__": true} then "by-index"
  elif . == null then "null" elif type == "boolean" then tostring
  elif type == "string" then (if . == "" then "empty" elif . == "true" then "text-true" elif . == "false" then "text-false"
                              elif . == "1" then "text-one" elif test("[[:space:]:]") then "text-special" else "text" end)
  elif type == "number" then (if . == 0 then "zero" elif . < 0 then "minus-one" else "one" end)
  elif type == "array" then (if length == 0 then "list-empty" elif length == 1 then "list-one" else "list-two" end)
  elif type == "object" then (if length == 0 then "map-empty" else "map-one" end) else "other" end;
def fieldkind: if . == null or . == "" or . == {} or . == [] then "empty" elif type == "boolean" then tostring else type end;
def shape($f):   # which of the known fields each item fills in, and with what type (order and repeats do not matter)
  [.[] | . as $i | if type == "object" then [$f[] | . as $x | select($i | has($x)) | [$x, ($i[$x] | fieldkind)]] else "no fields" end] | unique;
def sameshape($f; $o): type == "array" and length > 0 and (length == 1) == ($o | length == 1) and shape($f) == ($o | shape($f));
def valueof($k):   # the key in a flat values map: exact, or a map built from "k.x" entries; under a null parent: no case
  . as $v
  | if ([($k | split(".")) as $p | range(1; $p | length) | $p[:.] | join(".") | . as $pp | select(($v | has($pp)) and $v[$pp] == null)] | length) > 0 then {"__null_parent__": true}
    elif any(keys[]; startswith($k + "[")) then {"__by_index__": true}
    elif has($k) then $v[$k]
    elif ([keys[] | select(startswith($k + "."))] | length) > 0
      then reduce ([to_entries[] | select(.key | startswith($k + "."))][]) as $e ({}; setpath($e.key[($k | length) + 1:] | split("."); $e.value))
    else {"__unset__": true} end;
def tplname: sub("^[^/]+/templates/"; "");
($rj[0].tests | map(select(.status == "accepted") | {file, it})) as $acc
| [$ms[0][] | select(.skip | not) | . as $m | select(any($acc[]; .file == $m.file and .it == $m.it))] as $tests
| ($skips | map({(.case): .reason}) | add // {}) as $skipmap
| [$cj[0].keys[] | .chart as $c | .key as $k | .real_items.fields as $fields | .cases[]
   | . as $case
   | ([.inputs[] | {slug, value: (if .slug == "unset" then {"__unset__": true} else (.value | try fromjson catch .) end)}]) as $ins
   | ([.changed_by_pr[].templates[] | select(.collateral == null) | .template | select(. != "CHART-ABSENT") | if . == "RENDER-FAILED" then "*" else tplname end] | unique) as $need
   | (([.changed_by_pr[].templates[] | select(.collateral != null) | .template | tplname] | unique) - $need) as $coll
   | ([$tests[] | select(.chart == $c) | . as $t | ($t.inputs.values | valueof($k)) as $v | ($v | kind) as $kd
       | ($ins | map(select(.slug == $kd or ($fields != null and (.slug | test("^list-(real|without-)"))
                              and (.value as $o | $v | sameshape($fields; $o))))) | first) as $hit | select($hit != null)
       | {test: $t.it, file: $t.file, templates: $t.inputs.templates,
          value: (if $v == {"__unset__": true} then "(not set – chart default)" else $v end),
          match: (if $v == $hit.value or $kd == "unset" then "exact" elif $hit.slug != $kd then "by shape (\($hit.slug))" else "by kind (\($kd))" end)}]) as $by
   | ([$need[] as $n | select(any($by[]; (.templates | length) == 0 or $n == "*" or (.templates | index($n)))) | $n]) as $have
   | (.status == "question") as $q
   | {id, chart: $c, key: $k, inputs: [.inputs[].label], slugs: [.inputs[].slug], question: $q, find_status: .status,
      required: .pr_changes_output, templates_needed: $need, templates_collateral: $coll, templates_covered: $have, templates_missing: ($need - $have),
      covered_by: $by, repro, skip_reason: $skipmap[.id]}
   | .status = (if (.required | not) then "not-required"
                elif (.templates_missing | length) == 0 then "covered"
                elif .skip_reason != null and .question then "skip-refused"
                elif .skip_reason != null then "skipped"
                elif (.templates_covered | length) > 0 then "partly"
                else "missing" end)] as $cases
| ([$cases[].id]) as $ids
| ([$skips[] | .case | select(. as $s | $ids | index($s) | not)]) as $unknown
| {errors: $errs, cases: $cases, unknown_skips: $unknown,
   warnings: [$cases[] | select(.status == "covered" and .skip_reason != null) | "\(.id) is in untested_cases but covered – remove it from the list"],
   summary: {cases: ($cases | length), required: ([$cases[] | select(.required)] | length),
             covered: ([$cases[] | select(.status == "covered")] | length), partly: ([$cases[] | select(.status == "partly")] | length),
             missing: ([$cases[] | select(.status == "missing")] | length), skipped: ([$cases[] | select(.status == "skipped")] | length),
             skip_refused: ([$cases[] | select(.status == "skip-refused")] | length), unknown_skips: ($unknown | length),
             accepted_tests_read: ($tests | length)}}
| .result = (if .errors != [] then "ERROR"
             elif .summary.skip_refused > 0 or .summary.unknown_skips > 0 then "FAIL"
             elif .summary.missing > 0 or .summary.partly > 0 then "MISSING" else "PASS" end)' > "$T/report.json" \
  || { echo "ERROR: could not compare cases and tests (jq failed)" >&2; exit 2; }

jq -r '
  "== Case check: every FIND case needs an accepted test",
  (.cases[] | select(.required) |
     "\(.status | ascii_upcase | .[0:12] | . + (" " * (12 - length)))  \(.id)\(if .question then "  (question)" else "" end)  inputs: \(.inputs | join(" , "))",
     (.covered_by[] | "      <- \(.test)  [\(.file)] value \(.value | tojson) \(.match)"),
     (if .templates_missing != [] and (.status != "skipped") then "      needs: an accepted test setting \(.key) to \(.inputs | join(" or "))\(if any(.slugs[]; IN("text", "text-special", "one", "minus-one", "list-one", "list-two", "map-one")) then " (or another value of the same kind)" elif any(.slugs[]; test("^list-(real|without-)")) then " (value: see the Repro; other texts are fine when the items have the same fields)" else "" end) on \(.templates_missing | join(", "))\n      Repro: \(.repro)" else empty end),
     (if .templates_collateral != [] then "      no test asked for \(.templates_collateral | join(", ")): only there / gone because the chart fails on one side" else empty end),
     (if .status == "skipped" then "      skipped: \(.skip_reason)" else empty end),
     (if .status == "skip-refused" then "      skip refused: a question case must be locked by a test until the developer answers (reason given: \(.skip_reason))" else empty end)),
  (.unknown_skips[] | "UNKNOWN SKIP  \(.) – not a case of cases.json (stale or typo)"),
  (.warnings[] | "WARNING  \(.)"),
  (.errors[] | "ERROR  \(.)"),
  "",
  (.summary | "cases \(.cases) (need tests \(.required)): covered \(.covered), partly \(.partly), missing \(.missing), skipped \(.skipped), skip refused \(.skip_refused), unknown skips \(.unknown_skips) – accepted tests read \(.accepted_tests_read)"),
  "CASE CHECK: \(.result)"' "$T/report.json" | tee "$T/report.txt"
if [ -n "${CASES_OUT:-}" ]; then mkdir -p "$CASES_OUT" && cp "$T/report.json" "$CASES_OUT/cases-report.json" && cp "$T/report.txt" "$CASES_OUT/cases-report.txt"; fi
case $(jq -r .result "$T/report.json") in PASS) exit 0;; MISSING) exit 3;; FAIL) exit 1;; *) exit 2;; esac
