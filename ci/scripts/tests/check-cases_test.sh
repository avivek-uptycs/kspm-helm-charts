#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/check-cases.sh (does every FIND case have an ACCEPTED test?).
#
# The "customer" is QA and the AI-draft check: a case reported covered that no accepted test really exercises is a
# hole nobody sees (PR #66: ""/null had no test); a case reported missing that IS covered blocks a good draft; a skip
# that hides a question case loses the developer's answer. So every rule is checked both ways – and the case a test
# covers is decided from what the test SETS, never from its name.
#
# Offline and fast: each test writes a small cases.json (as find-cases.sh writes it), a validator report.json and
# helm-unittest suites by hand in a temp folder – no helm needed. Chart "app", key "p" (and "a.b" for dotted keys).
# Plus one test on the REAL PR #66 (FIND + our reviewed tests; skipped when git refs are missing).
#
# Run (from the repo root, inside the CI tool image, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/check-cases_test.sh            # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of check-cases.sh> runs the tests against that copy (used by check-cases_breaks.sh).
# Each test: Situation, Expect (+ why), Repro.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/check-cases.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/check-cases.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-check-cases.sh}")
export CASES_LIB=$REPO/ci/scripts/lib
FILTER=${1:-}
PASS=0; FAILN=0; SKIPN=0; FAILED=()

# ---------------------------------------------------------------- fixture ---
# case <slug list> <status> <changed templates, comma> [pr_changes_output] [key] – one case of chart app
#   slug list "false" or "empty,null"; values come from the slug; templates like configmap.yaml (RENDER-FAILED too)
case_json() {
  local slugs=$1 st=$2 tpls=$3 ch=${4:-true} key=${5:-p}
  jq -n -c --arg s "$slugs" --arg st "$st" --arg t "$tpls" --argjson ch "$ch" --arg k "$key" '
    {"unset": ["unset", "(key removed – chart default applies)"], "true": ["true", "true"], "false": ["false", "false"],
     "text-true": ["\"true\"", "\"true\""], "text-false": ["\"false\"", "\"false\""], "empty": ["\"\"", "\"\""], "null": ["null", "null"],
     "text": ["\"some-text\"", "\"some-text\""], "text-special": ["\"text with spaces: and colon\"", "\"text with spaces: and colon\""],
     "one": ["1", "1"], "list-two": ["[two items]", "[\"item-1\", \"item-2\"]"], "map-one": ["{one entry}", "{\"key-1\": \"value-1\"}"],
     "map-empty": ["{}", "{}"]} as $v
    | ($s | split(",")) as $sl
    | {id: "app.\($k):\($sl[0])", chart: "app", key: $k, status: $st, decision: "not decided – FIND only shows what renders",
       inputs: [$sl[] | {label: $v[.][0], slug: ., value: $v[.][1]}],
       pr_changes_output: $ch,
       changed_by_pr: (if $ch then [{profile: "default", templates: [$t | split(",")[] | {template: (if . == "RENDER-FAILED" then . else "app/templates/\(.)" end), lines: ["+x"], truncated: 0}]}] else [] end),
       questions: [], notes: [], repro: "helm template app charts/app (\($sl[0]))"}'
}
cases() {  # cases <case json>... -> $T/cases.json (one key p, or the key of the cases)
  printf '%s\n' "$@" | jq -s -c '{tool: "find-cases.sh", schema: 1, keys: (group_by(.key) | map({chart: "app", key: .[0].key, cases: .})), unstable: []}' > "$T/cases.json"
}
suite() {  # suite <name> (YAML on stdin) -> $T/<name>_test.yaml
  cat > "$T/$1_test.yaml"
}
report() {  # report <file>:<it>:<status> ... -> $T/report.json (file = the suite name as given)
  local a; for a in "$@"; do printf '%s\n' "$a"; done | jq -R -s -c --arg d "$T" '{pr: 1, errors: [],
    tests: (split("\n") | map(select(. != "") | split(":") | {chart: "app", file: "\($d)/\(.[0])_test.yaml", it: .[1], status: .[2]}))}' > "$T/report.json"
}
SPEC=-
spec() { mkdir -p "$T/specs"; cat > "$T/specs/pr-1.yaml"; SPEC=$T/specs/pr-1.yaml; }

# ---------------------------------------------------------------- helpers ---
ERR=""; OUT=""; RC=""; J=""
fail_if() { ERR+="  - $1"$'\n'; }
run() {  # run <suite names>... : check-cases on $T/cases.json $T/report.json $SPEC app:<suite>...
  local a=() n; for n in "$@"; do a+=("app:$T/${n}_test.yaml"); done
  OUT=$(CASES_AFTER="$T/after" CASES_OUT="$T/out" "$SCRIPT" "$T/cases.json" "$T/report.json" "$SPEC" "${a[@]}" 2>&1); RC=$?
  J=$(cat "$T/out/cases-report.json" 2>/dev/null || echo '{}')
}
want() {  # want <jq expr on cases-report.json> <expected compact json> <why>
  local got; got=$(jq -c "$1" <<<"$J" 2>/dev/null)
  [ "$got" = "$2" ] || fail_if "$1 must be $2 ($3), got ${got:-<no json>}"
}
want_rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
st() { printf '[.cases[] | select(.id == "app.%s") | .status]' "$1"; }   # status of case app.<key:slug>
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; J=""; SKIP=""; SPEC=-; T=$(mktemp -d); mkdir -p "$T/after/charts/app/tests"
  "$fn"
  if [ -n "$SKIP" ]; then SKIPN=$((SKIPN + 1)); echo "SKIP  $name ($SKIP)"
  elif [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output (last 15 lines):"; tail -15 <<<"$OUT" | sed 's/^/    | /'
  fi
  rm -rf "$T"
}
R="ci/scripts/check-cases.sh <cases.json> <report.json> <spec|-> app:<suite>   (fixture: see the test)"

REALC() {  # cases.json of a list key with real items (as find-cases.sh writes it): one, several, without sel
  jq -n -c '{tool: "find-cases.sh", schema: 1, unstable: [], keys: [{chart: "app", key: "a.b",
    real_items: {source: "values.yaml", fields: ["name", "res", "sel"], left_out: []}, cases: (
    {"list-real": [{name: "big", sel: {t: "x"}, res: {cpu: 1}}], "list-real-several": [{name: "small"}, {name: "big", sel: {t: "x"}, res: {cpu: 1}}],
     "list-without-sel": [{name: "big", res: {cpu: 1}}]} | to_entries | map({id: "app.a.b:\(.key)", chart: "app", key: "a.b", status: "observed",
     inputs: [{label: "[\(.key)]", slug: .key, value: (.value | tojson)}], pr_changes_output: true, questions: [], notes: [], repro: "helm x",
     changed_by_pr: [{profile: "default", templates: [{template: "app/templates/g.yaml", lines: ["+x"], truncated: 0}]}]}))}]}' > "$T/cases.json"
}
ONE() {  # ONE <list value (YAML flow)> -> statuses of the 3 real-item cases for one accepted test setting a.b to it
  suite s <<<$'templates: [templates/g.yaml]\ntests:\n  - it: t1\n    set: {a.b: '"$1"'}'; report s:t1:accepted; run s
}

# ================================================================= USAGE ===

# Situation: too few arguments, a file that is no cases.json / report.json, a missing suite, an argument without
# chart. Expect: exit 2 every time – a caller mistake must never look like PASS or MISSING.
test_usage() {
  cases "$(case_json false observed configmap.yaml)"; report; suite s <<<'tests: []'
  OUT=$("$SCRIPT" "$T/cases.json" "$T/report.json" 2>&1); [ $? = 2 ] || fail_if "2 arguments must exit 2"
  echo '{}' > "$T/bad.json"
  OUT=$("$SCRIPT" "$T/bad.json" "$T/report.json" - 2>&1); [ $? = 2 ] || fail_if "a file that is no cases.json must exit 2"
  OUT=$("$SCRIPT" "$T/cases.json" "$T/bad.json" - 2>&1); [ $? = 2 ] || fail_if "a file that is no report.json must exit 2"
  OUT=$("$SCRIPT" "$T/cases.json" "$T/report.json" - "app:$T/none_test.yaml" 2>&1); [ $? = 2 ] || fail_if "a missing suite must exit 2"
  grep -q "none_test.yaml not found" <<<"$OUT" || fail_if "the missing suite must be named"
  OUT=$("$SCRIPT" "$T/cases.json" "$T/report.json" - "$T/s_test.yaml" 2>&1); [ $? = 2 ] || fail_if "an argument without <chart>: must exit 2"
  OUT=$("$SCRIPT" "$T/cases.json" "$T/report.json" "$T/nospec.yaml" 2>&1); [ $? = 2 ] || fail_if "a missing spec must exit 2"
}
t "[usage] too few args, not cases.json/report.json, missing suite/spec, no chart: -> exit 2" "$R" test_usage

# Situation: cases.json from an unstable FIND run, or a report.json with validator errors.
# Expect: ERROR (exit 2) – neither side can be trusted, so no verdict.
test_untrusted() {
  cases "$(case_json false observed configmap.yaml)"; jq -c '.unstable = [{"input": "false"}]' "$T/cases.json" > "$T/c" && mv "$T/c" "$T/cases.json"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: t1\n    set: {p: false}'
  report s:t1:accepted; run s; want_rc 2 "unstable FIND"; want '.result' '"ERROR"' "unstable"
  cases "$(case_json false observed configmap.yaml)"; jq -c '.errors = ["boom"]' "$T/report.json" > "$T/r" && mv "$T/r" "$T/report.json"
  run s; want_rc 2 "validator errors"; want '.errors | length' '1' "named"
}
t "[usage] unstable FIND run or validator errors -> ERROR, exit 2" "$R (cases.json unstable / report.json errors)" test_untrusted

# ================================================================ COVERAGE ===

# Situation: PR-#66-like: cases unset, true(+"true"), false (2 templates), text-false (question); one accepted test
# per input and template. Expect: PASS, every case covered, each covered_by names the test and its value.
test_all_covered() {
  cases "$(case_json unset observed configmap.yaml)" "$(case_json true,text-true observed configmap.yaml)" \
        "$(case_json false observed configmap.yaml,clusterrole.yaml)" "$(case_json text-false question configmap.yaml)"
  suite s <<'EOF'
templates: [templates/configmap.yaml]
tests:
  - it: unset
  - it: t-true
    set: {p: true}
  - it: false-cm
    set: {p: false}
  - it: false-cr
    template: templates/clusterrole.yaml
    set: {p: false}
  - it: text-false
    set: {p: "false"}
EOF
  report s:unset:accepted s:t-true:accepted s:false-cm:accepted s:false-cr:accepted s:text-false:accepted
  run s; want_rc 0 "all covered"; want '.result' '"PASS"' "all covered"
  want '[.cases[].status] | unique' '["covered"]' "every case"
  want "[.cases[] | select(.id == \"app.p:false\") | .covered_by[] | {test, value, match}]" '[{"test":"false-cm","value":false,"match":"exact"},{"test":"false-cr","value":false,"match":"exact"}]' "who covers it"
  want "[.cases[] | select(.id == \"app.p:unset\") | .covered_by[].value]" '["(not set – chart default)"]' "unset shown as chart default"
}
t "[cover] every case has an accepted test per template -> PASS, covered_by names test + value" "$R" test_all_covered

# Situation: the only test for a case was REJECTED by the validator (or dropped as duplicate). Expect: MISSING – only
# accepted tests prove something about the change.
test_accepted_only() {
  cases "$(case_json false observed configmap.yaml)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: t1\n    set: {p: false}\n  - it: t2\n    set: {p: false}'
  report s:t1:rejected s:t2:duplicate; run s; want_rc 3 "missing"; want "$(st p:false)" '["missing"]' "rejected/duplicate do not count"
  want '.summary.accepted_tests_read' '0' "none accepted"
}
t "[cover][neg] only a rejected / duplicate test for the case -> MISSING" "$R (report: rejected, duplicate)" test_accepted_only

# Situation: a test NAMED for the case ("[case false]") that sets another value. Expect: MISSING – names never count.
test_name_never_counts() {
  cases "$(case_json false observed configmap.yaml)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: "[case app.p:false] p false"\n    set: {p: true}'
  jq -n -c --arg f "$T/s_test.yaml" '{pr: 1, errors: [], tests: [{chart: "app", file: $f, it: "[case app.p:false] p false", status: "accepted"}]}' > "$T/report.json"
  run s; want "$(st p:false)" '["missing"]' "the test sets true, its name does not matter"
}
t "[cover][neg] test named for the case but setting another value -> MISSING (names never count)" "$R" test_name_never_counts

# Situation: the case changes 2 templates; the accepted test renders only one. Expect: PARTLY, the missing template
# named with what a test needs and the Repro, exit 3.
test_partly() {
  cases "$(case_json false observed configmap.yaml,clusterrole.yaml)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: t1\n    set: {p: false}'
  report s:t1:accepted; run s; want_rc 3 "partly"; want "$(st p:false)" '["partly"]' "one of 2 templates"
  want "[.cases[] | .templates_missing]" '[["clusterrole.yaml"]]' "the missing template"
  grep -q 'needs: an accepted test setting p to false on clusterrole.yaml' <<<"$OUT" || fail_if "the report must say what a test needs"
  grep -q 'Repro: helm template app charts/app (false)' <<<"$OUT" || fail_if "the report must carry the case's Repro"
}
t "[cover] test renders 1 of the 2 templates the case changes -> PARTLY, missing template + needs + Repro" "$R" test_partly

# Situation: templates named at suite level only; and a suite that names no template at all (renders all).
# Expect: suite templates count for its tests; no template named = every template.
test_templates_scope() {
  cases "$(case_json false observed configmap.yaml,clusterrole.yaml)"
  suite s <<<$'tests:\n  - it: all\n    set: {p: false}'
  report s:all:accepted; run s; want "$(st p:false)" '["covered"]' "no template named = all templates"
  suite s <<<$'templates: [templates/clusterrole.yaml]\ntests:\n  - it: all\n    set: {p: false}'
  run s; want "$(st p:false)" '["partly"]' "suite template only clusterrole"
  want "[.cases[] | .templates_covered]" '[["clusterrole.yaml"]]' "suite level counts"
}
t "[cover] suite-level templates count; no template named = all" "$R" test_templates_scope

# Situation: main crashed, the PR fixes it: FIND marks unchanged templates "collateral". Expect: no test asked for them
# (named in the report); the changed template and the crash still need one – also when a template is collateral in one
# profile but really changed in another.
test_collateral() {
  cases "$(case_json false observed RENDER-FAILED,configmap.yaml,secret.yaml)"
  jq -c '.keys[0].cases[0].changed_by_pr[0].templates[2].collateral = "same"' "$T/cases.json" > "$T/c" && mv "$T/c" "$T/cases.json"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: t1\n    set: {p: false}'; report s:t1:accepted; run s
  want "$(st p:false)" '["covered"]' "secret.yaml is not asked for"; want '.cases[0].templates_collateral' '["secret.yaml"]' "but named"
  grep -q 'no test asked for secret.yaml' <<<"$OUT" || fail_if "the report must name it"
  report; run s; want "$(st p:false)" '["missing"]' "the crash fix itself needs a test"
  jq -c '.keys[0].cases[0].changed_by_pr += [{profile: "b", templates: [{template: "app/templates/secret.yaml", lines: ["+x"]}]}]' "$T/cases.json" > "$T/c" && mv "$T/c" "$T/cases.json"
  report s:t1:accepted; run s; want '.cases[0].templates_missing' '["secret.yaml"]' "really changed in another profile"
}
t "[cover] collateral template needs no test; the crash and a real change in another profile do" "$R" test_collateral

# Situation: the case's output is a render error (RENDER-FAILED). Expect: any accepted test with the input covers it.
test_render_failed() {
  cases "$(case_json list-two observed RENDER-FAILED)"
  suite s <<<$'templates: [templates/users.yaml]\ntests:\n  - it: t1\n    set: {p: [x, y, z]}'
  report s:t1:accepted; run s; want "$(st p:list-two)" '["covered"]' "a failing render is covered by any test with the input"
}
t "[cover] render-error case -> covered by any accepted test with the input" "$R" test_render_failed

# Situation: a case the PR does not change (unchanged-by-pr). Expect: not-required, PASS with no test at all.
test_not_required() {
  cases "$(case_json null unchanged-by-pr configmap.yaml false)"; suite s <<<'tests: []'; report
  run s; want_rc 0 "nothing required"; want "$(st p:null)" '["not-required"]' "PR does not change it"
}
t "[cover][neg] case the PR does not change -> not-required, PASS without tests" "$R" test_not_required

# Situation: a matching test of ANOTHER chart, and a skipped helm test (skip: true). Expect: neither counts.
test_other_chart_and_skip() {
  cases "$(case_json false observed configmap.yaml)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: t1\n    set: {p: false}\n    skip: {reason: later}'
  report s:t1:accepted; run s; want "$(st p:false)" '["missing"]' "a skipped helm test proves nothing"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: t1\n    set: {p: false}'
  jq -c '.tests[0].chart = "other"' "$T/report.json" > "$T/r" && mv "$T/r" "$T/report.json"
  OUT=$(CASES_OUT="$T/out" "$SCRIPT" "$T/cases.json" "$T/report.json" - "other:$T/s_test.yaml" 2>&1); RC=$?; J=$(cat "$T/out/cases-report.json")
  want "$(st p:false)" '["missing"]' "a test of another chart does not cover app"
}
t "[cover][neg] skipped helm test / test of another chart -> does not count" "$R" test_other_chart_and_skip

# ================================================================== VALUES ===

# Situation: key a.b: suite sets true; tests set false dotted / nested, or name a values file with false, or nothing.
# Expect: dotted and nested count as false; the values-file test and the suite-only test stay TRUE – helm-unittest
# applies values files first, then set (suite, then test), so the suite set beats a test's values file (checked
# with helm unittest). Without a suite set the values file counts.
test_values_forms() {
  cases "$(case_json false observed configmap.yaml true a.b)"
  printf 'a:\n  b: false\n' > "$T/after/charts/app/tests/v.yaml"
  suite s <<'EOF'
templates: [templates/configmap.yaml]
set: {a.b: true}
tests:
  - it: dotted
    set: {a.b: false}
  - it: nested
    set: {a: {b: false}}
  - it: file
    values: [v.yaml]
    set: {}
  - it: suite-only
EOF
  report s:dotted:accepted s:nested:accepted s:file:accepted s:suite-only:accepted; run s
  want "[.cases[] | .covered_by[].test]" '["dotted","nested"]' "as helm-unittest: the suite set (true) beats the test's values file (false); suite-only stays true"
  suite s <<'EOF'
templates: [templates/configmap.yaml]
tests:
  - it: file
    values: [v.yaml]
EOF
  report s:file:accepted; run s; want "[.cases[] | .covered_by[].test]" '["file"]' "values file read relative to the chart's tests/"
}
t "[values] a.b dotted / nested / values file; suite set beats a test values file (as helm-unittest)" "$R" test_values_forms

# Situation: test never sets p; test sets p: null; a test sets a.b: null / only its parent a: null.
# Expect:    unset != null. A null PARENT covers neither a.b null nor a.b unset: the chart usually stops at the parent already
#            (nil pointer on .Values.a.b), another output than a.b: null. PR #62: nodeGroups: null was counted for the
#            question case nodeGroups.groups: null, whose own test was rejected – a hole shown as covered.
test_unset_vs_null() {
  cases "$(case_json unset observed configmap.yaml)" "$(case_json null question configmap.yaml)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: none\n  - it: nul\n    set: {p: null}'
  report s:none:accepted s:nul:accepted; run s
  want "[.cases[] | {id, by: [.covered_by[].test]}]" '[{"id":"app.p:unset","by":["none"]},{"id":"app.p:null","by":["nul"]}]' "unset and null are different inputs"
  cases "$(case_json null question configmap.yaml true a.b)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: own\n    set: {a.b: null}'
  report s:own:accepted; run s; want "$(st a.b:null)" '["covered"]' "a.b itself set to null"
  cases "$(case_json null question configmap.yaml true a.b)" "$(case_json unset observed configmap.yaml true a.b)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: parent\n    set: {a: null}'
  report s:parent:accepted; run s; want "$(st a.b:null)" '["missing"]' "a: null is not a.b: null"
  want "$(st a.b:unset)" '["missing"]' "a: null is not the chart default of a.b"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: parent\n    values: [v.yaml]\n    set: {a: null}'
  mkdir -p "$T/after/charts/app/tests"; echo 'a: {b: null}' > "$T/after/charts/app/tests/v.yaml"
  report s:parent:accepted; run s; want "$(st a.b:null)" '["missing"]' "a: null after a values file with a.b: the parent wins"
}
t "[values] not set = unset, set null = null, parent null = neither" "$R" test_unset_vs_null

# Situation: a map key (labels): the test sets labels: {team: qa, tier: "1"}; another sets labels: {}. Expect: the
# reader flattens maps (labels.team ...), so the map is rebuilt: map-one by kind, and {} exactly map-empty.
test_map_key() {
  cases "$(case_json map-one observed configmap.yaml true labels)" "$(case_json map-empty observed configmap.yaml true labels)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: full\n    set: {labels: {team: qa, tier: "1"}}\n  - it: none\n    set: {labels: {}}'
  report s:full:accepted s:none:accepted; run s; want_rc 0 "both covered"
  want '[.cases[] | .covered_by[] | {test, value, match}]' '[{"test":"full","value":{"team":"qa","tier":"1"},"match":"by kind (map-one)"},{"test":"none","value":{},"match":"exact"}]' "map rebuilt from labels.team / labels.tier"
}
t "[values] map key: {team, tier} rebuilt from the flat reader -> map-one by kind; {} -> map-empty exact" "$R" test_map_key

# Situation: made-up FIND inputs vs real test values: "high-prio" (text), "my value: x" (text-special), 5 (one),
# [a, b, c] (list-two). Expect: matched BY KIND and said so; exact values say exact.
test_kind_match() {
  cases "$(case_json text observed configmap.yaml)" "$(case_json text-special observed configmap.yaml)" \
        "$(case_json one observed configmap.yaml)" "$(case_json list-two observed configmap.yaml)"
  suite s <<'EOF'
templates: [templates/configmap.yaml]
tests:
  - it: t
    set: {p: high-prio}
  - it: ts
    set: {p: "my value: x"}
  - it: n
    set: {p: 5}
  - it: l
    set: {p: [a, b, c]}
EOF
  report s:t:accepted s:ts:accepted s:n:accepted s:l:accepted; run s; want_rc 0 "all covered by kind"
  want '[.cases[] | .covered_by[] | .match]' '["by kind (text)","by kind (text-special)","by kind (one)","by kind (list-two)"]' "match by kind, said so"
}
t "[values] real values match made-up inputs by kind (text, text-special, number, list) – said so" "$R" test_kind_match

# Situation: text "false" vs real false, text "true" vs real true, "" vs null. Expect: never mixed – these are the
# PR #66 questions; a test of one must never cover the other.
test_kind_strict() {
  cases "$(case_json false observed configmap.yaml)" "$(case_json text-false question configmap.yaml)" "$(case_json empty question configmap.yaml)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: textfalse\n    set: {p: "false"}\n  - it: nul\n    set: {p: null}\n  - it: texttrue\n    set: {p: "true"}'
  report s:textfalse:accepted s:nul:accepted s:texttrue:accepted; run s
  want "[.cases[] | {id, s: .status}]" '[{"id":"app.p:false","s":"missing"},{"id":"app.p:text-false","s":"covered"},{"id":"app.p:empty","s":"missing"}]' \
    "\"false\" does not cover false, null does not cover \"\" (case empty holds only \"\" here), \"true\" covers nothing"
}
t "[values][neg] text \"false\" never covers false, null never covers \"\", \"true\" covers neither" "$R" test_kind_strict

# =================================================================== SKIPS ===

# Situation: spec untested_cases skips a covered-nowhere observed case with a reason; the rest is covered.
# Expect: SKIPPED with the reason, PASS.
test_skip_ok() {
  cases "$(case_json false observed configmap.yaml)" "$(case_json text observed configmap.yaml)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: f\n    set: {p: false}'
  report s:f:accepted
  spec <<<$'untested_cases:\n  - case: app.p:text\n    reason: same branch as true, only the flag text differs'
  run s; want_rc 0 "skipped with a reason is fine"; want "$(st p:text)" '["skipped"]' "skipped"
  grep -q 'skipped: same branch as true' <<<"$OUT" || fail_if "the reason must be shown for QA"
}
t "[skip] observed case in untested_cases with a reason -> SKIPPED, PASS" "$R (spec untested_cases)" test_skip_ok

# Situation: the spec skips a QUESTION case (""/null). Expect: SKIP REFUSED, FAIL (exit 1) – until the developer
# answers, today's behaviour must be locked by a test.
test_skip_question() {
  cases "$(case_json empty,null question configmap.yaml)"; suite s <<<'tests: []'; report
  spec <<<$'untested_cases:\n  - case: app.p:empty\n    reason: nobody sets an empty value in practice'
  run s; want_rc 1 "a question case may not be skipped"; want "$(st p:empty)" '["skip-refused"]' "refused"
  grep -q 'skip refused: a question case must be locked by a test' <<<"$OUT" || fail_if "the refusal must say why"
}
t "[skip][neg] question case in untested_cases -> SKIP REFUSED, FAIL" "$R (spec untested_cases on a question case)" test_skip_question

# Situation: the spec skips an ID cases.json does not have (stale after a PR change, or a typo). Expect: FAIL.
test_skip_unknown() {
  cases "$(case_json false observed configmap.yaml)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: f\n    set: {p: false}'
  report s:f:accepted; spec <<<$'untested_cases:\n  - case: app.p:list-one\n    reason: the PR only reads the first item anyway'
  run s; want_rc 1 "unknown skip"; want '.unknown_skips' '["app.p:list-one"]' "named"
}
t "[skip][neg] untested_cases names a case that does not exist -> UNKNOWN SKIP, FAIL" "$R" test_skip_unknown

# Situation: the spec skips a case that is covered anyway. Expect: covered + a warning to remove it (not a failure).
test_skip_covered() {
  cases "$(case_json false observed configmap.yaml)"
  suite s <<<$'templates: [templates/configmap.yaml]\ntests:\n  - it: f\n    set: {p: false}'
  report s:f:accepted; spec <<<$'untested_cases:\n  - case: app.p:false\n    reason: we thought no test was needed here'
  run s; want_rc 0 "covered"; want "$(st p:false)" '["covered"]' "covered wins"
  want '.warnings' '["app.p:false is in untested_cases but covered – remove it from the list"]' "warning"
}
t "[skip] skipped case that is covered anyway -> covered + warning" "$R" test_skip_covered

# ================================================================ REAL PR 66 ===

# Situation: the real PR #66: FIND on origin/pr/66 vs main, our REVIEWED tests (all 12 accepted by Jenkins – the
# report is built from that, since the Jenkins report.json is not in the repo). Expect: unset, true, false and text
# "false" covered; ""/null (question), text and text-special MISSING – the hole our own review left.
test_real_pr66() {
  if ! git -C "$REPO" rev-parse -q --verify origin/pr/66 > /dev/null || ! git -C "$REPO" rev-parse -q --verify origin/main > /dev/null; then
    SKIP="git refs origin/pr/66 or origin/main missing – git fetch origin pull/66/head:refs/remotes/origin/pr/66"; return; fi
  local mb tf=ci/generated/pr-66/kubequery_test.yaml; mb=$(git -C "$REPO" merge-base origin/main origin/pr/66); mkdir -p "$T/b" "$T/a"
  git -C "$REPO" archive "$mb" charts | tar -x -C "$T/b"; git -C "$REPO" archive origin/pr/66 charts | tar -x -C "$T/a"
  (cd "$REPO" && FIND_ONLY_PROFILES="default protect-admission" ci/scripts/find-cases.sh "$T/b" "$T/a" > "$T/cases.json" 2>/dev/null) \
    || { fail_if "FIND failed on PR 66"; return; }
  yq -o=json "$REPO/$tf" | jq -c --arg f "$REPO/$tf" '{pr: 66, errors: [], tests: [.tests[] | {chart: "kubequery", file: $f, it, status: "accepted"}]}' > "$T/report.json"
  OUT=$(CASES_AFTER="$T/a" CASES_OUT="$T/out" "$SCRIPT" "$T/cases.json" "$T/report.json" "$REPO/ci/specs/pr-66.yaml" "kubequery:$REPO/$tf" 2>&1); RC=$?
  J=$(cat "$T/out/cases-report.json" 2>/dev/null || echo '{}')
  want_rc 3 "our reviewed suite leaves cases open"
  want '[.cases[] | {id: (.id | sub("kubequery.uptycsProtectDisabled:"; "")), s: .status}]' \
    '[{"id":"unset","s":"covered"},{"id":"true","s":"covered"},{"id":"false","s":"covered"},{"id":"text-false","s":"covered"},{"id":"empty","s":"missing"},{"id":"text","s":"missing"},{"id":"text-special","s":"missing"}]' \
    "4 covered, \"\"/null and the 2 text cases missing"
}
t "[pr66-real] real PR #66 + our reviewed tests -> 4 covered, \"\"/null + 2 text cases MISSING" \
  "FIND on PR 66, report built from the 12 accepted tests, ci/scripts/check-cases.sh cases.json report.json ci/specs/pr-66.yaml kubequery:ci/generated/pr-66/kubequery_test.yaml" test_real_pr66

# =========================================================== REAL LIST ITEMS ===
RS='[.cases[] | select(.status == "covered") | .id | sub(".*:"; "")]'

# Situation: a list key with real-item cases; tests set other names / numbers. Expect: a test covers the case whose
# item has the same fields filled in (made-up texts may differ), only that case, and the report says "by shape".
test_shape() {
  REALC; ONE '[{name: other, sel: {k: v}, res: {mem: 2}}]'; want "$RS" '["list-real"]' "same fields, other values"
  want '[.cases[].covered_by[].match]' '["by shape (list-real)"]' "says how it matched"
  ONE '[{name: other, res: {mem: 2}}]'; want "$RS" '["list-without-sel"]' "sel left out"
  ONE '[{name: a}, {name: b, sel: {k: v}, res: {m: 1}}, {name: c}]'; want "$RS" '["list-real-several"]' "2+ items, same two kinds of item"
  ONE '[{name: big, sel: {t: x}, res: {cpu: 1}}]'; want '[.cases[].covered_by[].match]' '["exact"]' "the very value is exact"
  ONE '[{name: o, sel: {k: v}, res: {m: 1}, extra: 1}]'; want "$RS" '["list-real"]' "a field no real item has does not matter"
}
t "[items] test covers the case with the same item fields (other texts are fine), says 'by shape'" "$R (a.b: list of {name, sel, res})" test_shape

# Situation: lists that look similar but are not the case. Expect: no case covered – a made-up text item, a missing
# second field, sel empty / null (renders like neither), sel as a list instead of a map, two full groups, [].
test_shape_neg() {
  REALC; local v; for v in '["item-1"]' '["item-1", "item-2"]' '[{name: x}]' '[{name: x, sel: {}, res: {c: 1}}]' '[{name: x, sel: null, res: {c: 1}}]' \
      '[{name: x, sel: [{t: x}], res: {c: 1}}]' '[{name: x, sel: {a: b}, res: {c: 1}}, {name: y, sel: {a: b}, res: {c: 1}}]' '[]' 'null'; do
    ONE "$v"; want "$RS" '[]' "a.b: $v is none of the cases"; want_rc 3 "missing"; done
  grep -q 'items have the same fields' <<<"$OUT" || fail_if "the report must say what a real-item test needs"
}
t "[items][neg] text item, missing / empty / null field, other type, other item mix -> MISSING" "$R (a.b: see the list in the test)" test_shape_neg

# Situation: a test sets one element by index (a.b[0].name). Expect: it does NOT count as "a.b not set", nor for any
# other case – what the whole list then is depends on the values below it.
test_index_set() {
  cases "$(case_json unset observed g.yaml true a.b)"
  suite s <<<$'templates: [templates/g.yaml]\ntests:\n  - it: t1\n    set: {"a.b[0].name": x}'; report s:t1:accepted; run s
  want "$(st a.b:unset)" '["missing"]' "a.b[0].name sets a.b"
}
t "[items][neg] a.b[0].name set by index -> not counted as a.b unset" "$R (set: a.b[0].name)" test_index_set

# ---------------------------------------------------------------- summary ---
echo
echo "Case check tests: $PASS passed, $FAILN failed, $SKIPN skipped, $((PASS + FAILN + SKIPN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
