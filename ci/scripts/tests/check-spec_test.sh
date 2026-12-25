#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/check-spec.sh (D3 – PR spec file)
#
# The "customer" is the person writing ci/specs/pr-<N>.yaml (QA) and D4, which generates tests from it:
# a complete spec must pass; every incomplete or wrong spec must be REJECTED with a message that says
# exactly what to fix – the check never guesses or fills anything in.
#
# Every test copies ci/ and the charts' values.yaml files to a temp folder, writes ONE spec there and runs
# the check. Your working copy is never touched.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/check-spec_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... check-spec_test.sh "placeholder"
#
# Each test: Situation = what the spec looks like, Expect = what the check must do + why, Repro = by hand
# (write the spec shown in the test to ci/specs/pr-<N>.yaml, then run ci/scripts/check-spec.sh on it).
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/check-spec.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()

# ---------------------------------------------------------------- helpers ---
fresh_copy() {
  WORK=$(mktemp -d)
  tar -C "$REPO" -cf - ci charts/k8sosquery/values.yaml charts/kubequery/values.yaml | tar -C "$WORK" -xf -
  cd "$WORK" || exit 1
}
spec()     { cat > "ci/specs/$1"; }                  # spec <file name>  (YAML on stdin)
good()     {   # good <N> – a complete feature spec for PR <N>, changed by later sed/yq in the test
  spec "pr-$1.yaml" <<EOF
pr: $1
jira: CON-1234
type: feature
title: "Customer can set a priority class for the osquery pods"
charts: [k8sosquery]
feature: k8sosquery.priority-class
values_keys:
  k8sosquery: [daemonset.priorityClassName]
expected_behavior:
  positive:
    - "priorityClassName high-prio -> DaemonSet pod spec has priorityClassName high-prio"
  negative:
    - "priorityClassName unset -> no priorityClassName field in the pod spec"
  edge:
    - "node groups enabled -> every node-group DaemonSet gets the same priorityClassName"
EOF
}
edit()     { yq -i "$2" "ci/specs/$1" || fail_if "test setup: yq '$2' failed"; }
run_check() { OUT=$("$WORK/ci/scripts/check-spec.sh" "$@" 2>&1); RC=$?; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - message should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - message must NOT contain: $1"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }
rejected()     { want_rc 1; want_text "FAILED: spec"; for m in "$@"; do want_text "$m"; done; }
valid_xml()    { yq -p xml --xml-strict-mode -o json '.' "$1" > /dev/null 2>&1 || fail_if "$1 is not valid XML (Jenkins would drop it)"; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""
  fresh_copy; "$fn"; cd "$REPO" || exit 1; rm -rf "$WORK"
  if [ -z "$ERR" ]; then
    PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output (last 25 lines):"; tail -25 <<<"$OUT" | sed 's/^/    | /'
  fi
}

# ================================================================ POSITIVE ===

# Situation: the committed example ci/specs/pr-60.yaml (bugfix, list-item key daemonset.volumes[].hostPath, jira none).
# Expect:    PASSED, all 5 checks ok – the example in the README must itself be valid.
test_example() {
  run_check ci/specs/pr-60.yaml
  want_rc 0; want_text "PASSED: spec ci/specs/pr-60.yaml is complete."
  [ "$(grep -c '^ok    ' <<<"$OUT")" = 5 ] || fail_if "expected 5 'ok' lines"
  want_no_text "WARNING"
}
t "[spec] committed example pr-60.yaml (bugfix, list-item key, jira none) -> PASSED, 5 checks ok" \
  "ci/scripts/check-spec.sh ci/specs/pr-60.yaml" test_example

# Situation: complete feature spec for an EXISTING catalog feature, key in values.yaml.
# Expect:    PASSED without warnings.
test_feature_existing() {
  good 70; run_check ci/specs/pr-70.yaml
  want_rc 0; want_text "PASSED"; want_no_text "WARNING"
}
t "[spec] complete feature spec, existing catalog feature -> PASSED, no warning" \
  "write the good() spec of this test to ci/specs/pr-70.yaml; ci/scripts/check-spec.sh ci/specs/pr-70.yaml" test_feature_existing

# Situation: feature spec with a NEW feature id (not in the catalog yet).
# Expect:    PASSED with a WARNING to add it to the catalog after merge (only type feature may do this).
test_feature_new() {
  good 71; edit pr-71.yaml '.feature = "k8sosquery.brand-new-thing"'
  run_check ci/specs/pr-71.yaml
  want_rc 0; want_text "WARNING: feature 'k8sosquery.brand-new-thing' is NEW"
}
t "[spec] feature with a NEW catalog id -> PASSED + WARNING 'add to catalog after merge'" \
  "set feature: k8sosquery.brand-new-thing in a feature spec" test_feature_new

# Situation: refactor (output must not change): only positive lines, values_keys {}.
# Expect:    PASSED – negative/edge are optional for refactor and regression.
test_refactor_minimal() {
  good 72; edit pr-72.yaml '.type = "refactor" | .values_keys = {} | del(.expected_behavior.negative) | del(.expected_behavior.edge)'
  run_check ci/specs/pr-72.yaml
  want_rc 0; want_text "PASSED"
}
t "[spec] refactor with only positive lines and values_keys {} -> PASSED" \
  "type: refactor, values_keys: {}, only expected_behavior.positive" test_refactor_minimal

# Situation: regression with an empty negative list and no edge list.
# Expect:    PASSED – an empty OPTIONAL list is fine.
test_regression_empty_optional() {
  good 73; edit pr-73.yaml '.type = "regression" | .expected_behavior.negative = [] | del(.expected_behavior.edge)'
  run_check ci/specs/pr-73.yaml
  want_rc 0; want_text "PASSED"
}
t "[spec] regression with empty optional negative list -> PASSED" \
  "type: regression, negative: [], no edge" test_regression_empty_optional

# Situation: PR changes both charts, keys for each, kubequery key with an empty (null) default.
# Expect:    PASSED – a key whose default is empty/null still exists in values.yaml (complianceTag:).
test_both_charts() {
  good 74; edit pr-74.yaml '.charts = ["k8sosquery", "kubequery"] | .values_keys.kubequery = ["complianceTag", "deployment.spec.containers.image_name"]'
  run_check ci/specs/pr-74.yaml
  want_rc 0; want_text "PASSED"
}
t "[spec] both charts, kubequery key with empty default (complianceTag:) -> PASSED" \
  "charts: [k8sosquery, kubequery], values_keys.kubequery: [complianceTag, ...]" test_both_charts

# Situation: key below a list that is EMPTY by default (daemonset.nodeGroups.groups[].configmap.tags).
# Expect:    PASSED – only the part before [] (daemonset.nodeGroups.groups) must exist.
test_list_item_key() {
  good 75; edit pr-75.yaml '.values_keys.k8sosquery = ["daemonset.nodeGroups.groups[].configmap.tags"]'
  run_check ci/specs/pr-75.yaml
  want_rc 0; want_text "PASSED"
}
t "[spec][edge] key below an empty-by-default list (groups[].configmap.tags) -> PASSED" \
  "values_keys.k8sosquery: [daemonset.nodeGroups.groups[].configmap.tags]" test_list_item_key

# Situation: key added by the developer branch only. Jenkins runs the Spec stage AFTER the Chart branch
#            stage has put the branch's charts into the workspace.
# Expect:    rejected while values.yaml lacks the key; PASSED once the branch's values.yaml has it.
test_key_from_branch() {
  good 76; edit pr-76.yaml '.values_keys.k8sosquery = ["daemonset.newFeatureFlag"]'
  run_check ci/specs/pr-76.yaml
  rejected "'daemonset.newFeatureFlag' is not in charts/k8sosquery/values.yaml"
  yq -i '.daemonset.newFeatureFlag = false' charts/k8sosquery/values.yaml   # what the developer branch adds
  run_check ci/specs/pr-76.yaml
  want_rc 0; want_text "PASSED"
}
t "[spec][branch] key only in the developer branch's values.yaml -> rejected before, PASSED after the branch charts are in place" \
  "CHART_BRANCH=<branch> SPEC_FILE=... in Jenkins (Spec stage runs after Chart branch)" test_key_from_branch

# Situation: spec given as SPEC_FILE env instead of an argument (how pr-checks.sh calls it).
# Expect:    same result as with the argument.
test_env_var() {
  OUT=$(SPEC_FILE=ci/specs/pr-60.yaml "$WORK/ci/scripts/check-spec.sh" 2>&1); RC=$?
  want_rc 0; want_text "PASSED: spec ci/specs/pr-60.yaml"
}
t "[spec] SPEC_FILE env instead of argument -> same check, PASSED" \
  "SPEC_FILE=ci/specs/pr-60.yaml ci/scripts/check-spec.sh" test_env_var

# Situation: Jenkins asks for JUnit (good spec, then bad spec).
# Expect:    valid XML, one case per check (5); a rejected check is a <failure> with the fix message.
test_junit() {
  JUNIT_FILE=out/ok.xml run_check ci/specs/pr-60.yaml
  valid_xml out/ok.xml
  [ "$(grep -c '<testcase' out/ok.xml)" = 5 ] || fail_if "expected 5 test cases in out/ok.xml"
  ! grep -q '<failure' out/ok.xml || fail_if "good spec must have no <failure>"
  good 77; edit pr-77.yaml '.type = "fix"'
  JUNIT_FILE=out/bad.xml run_check ci/specs/pr-77.yaml
  valid_xml out/bad.xml
  grep -q "<failure message=\"type must be one of" out/bad.xml || fail_if "bad spec: <failure> with 'type must be one of' expected"
  grep -q 'classname="spec.pr-77"' out/bad.xml || fail_if "classname spec.pr-77 expected (Test Result group 'spec')"
}
t "[spec][junit] JUNIT_FILE -> valid XML, 5 cases, failures carry the fix message" \
  "JUNIT_FILE=out/x.xml ci/scripts/check-spec.sh ci/specs/pr-60.yaml" test_junit

# ================================================================ NEGATIVE – file ===

# Situation: wrong file names / places.
# Expect:    rejected, saying the name must be pr-<N>.yaml in ci/specs/ – nothing else is read.
test_bad_names() {
  cp ci/specs/pr-60.yaml ci/specs/pr-060.yaml; run_check ci/specs/pr-060.yaml; rejected "file name must be pr-<PR number>.yaml"
  cp ci/specs/pr-60.yaml ci/specs/pr-60.yml;  run_check ci/specs/pr-60.yml;  rejected "file name must be pr-<PR number>.yaml"
  run_check ci/specs/TEMPLATE.yaml;                                            rejected "file name must be pr-<PR number>.yaml"
  cp ci/specs/pr-60.yaml ci/pr-60.yaml;       run_check ci/pr-60.yaml;       rejected "spec files live in ci/specs/"
  run_check "$WORK/ci/specs/pr-60.yaml";                                       rejected "path must be relative inside the repo"
  run_check ci/specs/../specs/pr-60.yaml;                                      rejected "without '..'"
}
t "[spec][file] pr-060 / .yml / TEMPLATE.yaml / outside ci/specs / absolute / '..' -> rejected" \
  "ci/scripts/check-spec.sh ci/specs/pr-060.yaml (etc.)" test_bad_names

# Situation: spec file not committed (typo in SPEC_FILE).
# Expect:    rejected 'file not found ... committed on helm-automation?'.
test_missing() {
  run_check ci/specs/pr-999.yaml
  rejected "file not found: ci/specs/pr-999.yaml"
}
t "[spec][file] SPEC_FILE points to a file that does not exist -> rejected 'file not found'" \
  "ci/scripts/check-spec.sh ci/specs/pr-999.yaml" test_missing

# Situation: broken YAML, a list instead of a map, an empty file.
# Expect:    rejected with the YAML error / 'must be a YAML map'.
test_bad_yaml() {
  printf 'pr: 80\ncharts: [k8sosquery\n' > ci/specs/pr-80.yaml; run_check ci/specs/pr-80.yaml; rejected "not valid YAML"
  printf -- '- pr: 81\n' > ci/specs/pr-81.yaml;               run_check ci/specs/pr-81.yaml; rejected "must be a YAML map"
  : > ci/specs/pr-82.yaml;                                    run_check ci/specs/pr-82.yaml; rejected "must be a YAML map"
}
t "[spec][file] broken YAML / list / empty file -> rejected" \
  "printf 'charts: [k8sosquery\\n' > ci/specs/pr-80.yaml; ci/scripts/check-spec.sh ci/specs/pr-80.yaml" test_bad_yaml

# Situation: the same key written twice (top level, and 'positive:' twice in expected_behavior).
# Expect:    rejected – YAML silently keeps only the LAST one, so half the spec would vanish unnoticed.
test_duplicate_keys() {
  good 83; printf 'type: bugfix\n' >> ci/specs/pr-83.yaml
  run_check ci/specs/pr-83.yaml; rejected "key written twice: type"
  good 84; printf '  positive:\n    - "a second positive block that yq would keep alone"\n' >> ci/specs/pr-84.yaml
  run_check ci/specs/pr-84.yaml; rejected "expected_behavior: key written twice: positive"
}
t "[spec][file] key written twice (type, positive) -> rejected, YAML would drop the first silently" \
  "append 'type: bugfix' to a complete spec" test_duplicate_keys

# ================================================================ NEGATIVE – fields ===

# Situation: typo in a key name (expected_behaviour), and a key left out (title).
# Expect:    rejected: unknown key + missing key, both named.
test_unknown_missing_key() {
  good 85; edit pr-85.yaml '.expected_behaviour = .expected_behavior | del(.expected_behavior) | del(.title)'
  run_check ci/specs/pr-85.yaml
  rejected "unknown key 'expected_behaviour' (typo?)" "missing key 'expected_behavior'" "missing key 'title'"
}
t "[spec][fields] typo expected_behaviour + missing title -> rejected, both named" \
  "rename expected_behavior to expected_behaviour and delete title" test_unknown_missing_key

# Situation: pr as a string, pr not matching the file name.
# Expect:    rejected.
test_pr_field() {
  good 86; edit pr-86.yaml '.pr = "86"'; run_check ci/specs/pr-86.yaml; rejected "pr must be a plain number"
  good 87; edit pr-87.yaml '.pr = 78';   run_check ci/specs/pr-87.yaml; rejected "pr: 78 does not match the file name pr-87.yaml"
}
t "[spec][fields] pr: \"86\" (string) / pr 78 in pr-87.yaml -> rejected" \
  "set pr: \"86\" or a different number than the file name" test_pr_field

# Situation: bad Jira values.
# Expect:    rejected for lower case, CON-0, empty; 'none' is the only non-key value allowed.
test_jira() {
  for j in con-12 CON-0 '' TBD; do
    good 88; edit pr-88.yaml ".jira = \"$j\""; run_check ci/specs/pr-88.yaml; rejected "jira must be a Jira key like CON-1234"
  done
}
t "[spec][fields] jira con-12 / CON-0 / empty / TBD -> rejected (only CON-1234 style or none)" \
  "set jira: con-12" test_jira

# Situation: type not in the list (case matters).
# Expect:    rejected, allowed values listed.
test_type() {
  for ty in Feature fix chore; do
    good 89; edit pr-89.yaml ".type = \"$ty\""; run_check ci/specs/pr-89.yaml; rejected "type must be one of: feature bugfix regression refactor (got '$ty')"
  done
}
t "[spec][fields] type Feature / fix / chore -> rejected, allowed types listed" \
  "set type: fix" test_type

# Situation: title too short, and a two-line title.
# Expect:    rejected.
test_title() {
  good 90; edit pr-90.yaml '.title = "fix"'; run_check ci/specs/pr-90.yaml; rejected "title must be one line of at least 10 characters"
  good 91; edit pr-91.yaml '.title = "first line of the title\nsecond line"'; run_check ci/specs/pr-91.yaml; rejected "title must be ONE line"
}
t "[spec][fields] title 'fix' / two-line title -> rejected" \
  "set title: fix" test_title

# Situation: charts empty, unknown chart, chart twice, charts as a string.
# Expect:    rejected each time.
test_charts() {
  good 92; edit pr-92.yaml '.charts = []';                           run_check ci/specs/pr-92.yaml; rejected "charts must be a list with at least one chart"
  good 93; edit pr-93.yaml '.charts = ["k8sosquery", "osquery"]';    run_check ci/specs/pr-93.yaml; rejected "charts: unknown chart 'osquery'"
  good 94; edit pr-94.yaml '.charts = ["k8sosquery", "k8sosquery"]'; run_check ci/specs/pr-94.yaml; rejected "charts: listed twice: k8sosquery"
  good 95; edit pr-95.yaml '.charts = "k8sosquery"';                 run_check ci/specs/pr-95.yaml; rejected "charts must be a list"
}
t "[spec][fields] charts [] / unknown chart / twice / string -> rejected" \
  "set charts: []" test_charts

# ================================================================ NEGATIVE – feature id ===

# Situation: bad feature ids.
# Expect:    rejected: wrong format; chart of the id not in charts; non-feature type with an id the catalog
#            does not know (a bugfix always changes an EXISTING feature).
test_feature_id() {
  good 100; edit pr-100.yaml '.feature = "PriorityClass"';            run_check ci/specs/pr-100.yaml; rejected "feature must be a catalog id <chart>.<feature-name>"
  good 101; edit pr-101.yaml '.feature = "kubequery.go-memory"';      run_check ci/specs/pr-101.yaml; rejected "belongs to chart 'kubequery', which is not in charts"
  good 102; edit pr-102.yaml '.type = "bugfix" | .feature = "k8sosquery.priorty-class"'
  run_check ci/specs/pr-102.yaml; rejected "feature 'k8sosquery.priorty-class' is not in ci/features/catalog.yaml – a bugfix changes an EXISTING feature"
}
t "[spec][feature] id 'PriorityClass' / other chart's id / bugfix with unknown (typo) id -> rejected" \
  "set feature: PriorityClass" test_feature_id

# ================================================================ NEGATIVE – values keys ===

# Situation: values key typo, key below a list without [], bad key syntax, key twice.
# Expect:    rejected, each naming the key and values.yaml.
test_values_keys() {
  good 110; edit pr-110.yaml '.values_keys.k8sosquery = ["daemonset.priorityClasName"]'
  run_check ci/specs/pr-110.yaml; rejected "'daemonset.priorityClasName' is not in charts/k8sosquery/values.yaml"
  good 111; edit pr-111.yaml '.values_keys.k8sosquery = ["daemonset.volumes.hostPath"]'
  run_check ci/specs/pr-111.yaml; rejected "'daemonset.volumes.hostPath' is not in charts/k8sosquery/values.yaml"
  good 112; edit pr-112.yaml '.values_keys.k8sosquery = ["daemonset..priorityClassName"]'
  run_check ci/specs/pr-112.yaml; rejected "'daemonset..priorityClassName' is not a values path"
  good 113; edit pr-113.yaml '.values_keys.k8sosquery = ["daemonset.priorityClassName", "daemonset.priorityClassName"]'
  run_check ci/specs/pr-113.yaml; rejected "values_keys.k8sosquery: listed twice"
}
t "[spec][values] key typo / list key without [] / 'a..b' / key twice -> rejected" \
  "set values_keys.k8sosquery: [daemonset.priorityClasName]" test_values_keys

# Situation: values_keys as a list, and keys for a chart that is not in charts.
# Expect:    rejected.
test_values_shape() {
  good 114; edit pr-114.yaml '.values_keys = ["daemonset.priorityClassName"]'
  run_check ci/specs/pr-114.yaml; rejected "values_keys must be a map chart -> list of keys"
  good 115; edit pr-115.yaml '.values_keys.kubequery = ["complianceTag"]'
  run_check ci/specs/pr-115.yaml; rejected "values_keys: chart 'kubequery' is not in charts"
}
t "[spec][values] values_keys as list / keys for a chart not in charts -> rejected" \
  "set values_keys: [daemonset.priorityClassName]" test_values_shape

# Situation: feature with values_keys {} (always-on behaviour).
# Expect:    PASSED but WARNING – D4 cannot generate tests without keys; tests must be hand-written.
test_feature_no_keys() {
  good 116; edit pr-116.yaml '.values_keys = {}'
  run_check ci/specs/pr-116.yaml
  want_rc 0; want_text "WARNING: feature without values_keys"
}
t "[spec][values][edge] feature with values_keys {} -> PASSED + WARNING 'write tests by hand'" \
  "set values_keys: {} in a feature spec" test_feature_no_keys

# ================================================================ NEGATIVE – expected behaviour ===

# Situation: required lists missing / empty for the type.
# Expect:    rejected: feature without edge, bugfix without negative, any type with positive: [].
test_required_lists() {
  good 120; edit pr-120.yaml 'del(.expected_behavior.edge)'
  run_check ci/specs/pr-120.yaml; rejected "expected_behavior.edge is missing – a feature needs: positive negative edge"
  good 121; edit pr-121.yaml '.type = "bugfix" | del(.expected_behavior.negative)'
  run_check ci/specs/pr-121.yaml; rejected "expected_behavior.negative is missing – a bugfix needs: positive negative"
  good 122; edit pr-122.yaml '.type = "refactor" | .expected_behavior.positive = []'
  run_check ci/specs/pr-122.yaml; rejected "expected_behavior.positive is empty – a refactor needs at least one positive line"
}
t "[spec][behaviour] feature w/o edge / bugfix w/o negative / refactor with positive: [] -> rejected" \
  "delete expected_behavior.edge in a feature spec" test_required_lists

# Situation: placeholder or vague lines.
# Expect:    rejected: template text '<...>', TODO, TBD, '...', a line shorter than 15 characters.
test_placeholders() {
  local l
  for l in "<customer sets X -> the chart renders Y>" "TODO describe" "tbd later when we know" "renders the field ..." "renders the fields..." "... renders the field" "sets ... in the args" "works fine"; do
    good 123; edit pr-123.yaml ".expected_behavior.negative = [\"$l\"]"
    run_check ci/specs/pr-123.yaml
    if [ "$l" = "works fine" ]; then rejected "too short to test"; else rejected "is a placeholder"; fi
  done
}
t "[spec][behaviour] '<...>' / TODO / tbd / '...' / 'works fine' -> rejected (placeholder / too short)" \
  "set expected_behavior.negative: [\"TODO describe\"]" test_placeholders

# Situation: "..." inside an example value – the line is complete (a good PR 37 draft was rejected for it).
# Expect:    accepted, in a behaviour line and in an untested_cases reason.
test_dots_in_value() {
  good 123; edit pr-123.yaml '.expected_behavior.negative = ["image from a registry with a port (host:5000/...:5.0.7) -> no memory env"] | .untested_cases = [{"case": "k8sosquery.daemonset.priorityClassName:text", "reason": "same output as host:5000/...:5.0.7, tested there"}]'
  run_check ci/specs/pr-123.yaml
  accepted
}
t "[spec][behaviour] '...' inside an example value (host:5000/...:5.0.7) -> accepted" \
  "set expected_behavior.negative: [\"image host:5000/...:5.0.7 -> no memory env\"]" test_dots_in_value

# Situation: wrong shapes: unknown list name, a number as a line, a string instead of a list, the same line twice.
# Expect:    rejected each time.
test_behaviour_shape() {
  good 124; edit pr-124.yaml '.expected_behavior.positives = ["priorityClassName set -> rendered in the pod"]'
  run_check ci/specs/pr-124.yaml; rejected "expected_behavior: unknown key 'positives'"
  good 125; edit pr-125.yaml '.expected_behavior.edge = [42]'
  run_check ci/specs/pr-125.yaml; rejected "expected_behavior.edge line 1 must be a sentence in quotes"
  good 126; edit pr-126.yaml '.expected_behavior.edge = "node groups -> same priority class"'
  run_check ci/specs/pr-126.yaml; rejected "expected_behavior.edge must be a list of sentences"
  good 127; edit pr-127.yaml '.expected_behavior.edge = .expected_behavior.positive'
  run_check ci/specs/pr-127.yaml; rejected "expected_behavior: same line written twice"
  good 128; edit pr-128.yaml '.expected_behavior = ["a list instead of a map of lists"]'
  run_check ci/specs/pr-128.yaml; rejected "expected_behavior must be a map"
}
t "[spec][behaviour] 'positives' / number line / string not list / same line twice / list not map -> rejected" \
  "set expected_behavior.edge: [42]" test_behaviour_shape

# ================================================================ NEGATIVE – whole spec ===

# Situation: TEMPLATE.yaml copied to pr-130.yaml and nothing filled in (only pr fixed).
# Expect:    rejected in EVERY area at once: jira CON-0, placeholder title/feature/key/lines.
test_template_unchanged() {
  sed 's/^pr: 0 /pr: 130 /' ci/specs/TEMPLATE.yaml > ci/specs/pr-130.yaml
  run_check ci/specs/pr-130.yaml
  rejected "jira must be a Jira key" "feature must be a catalog id" "is not a values path" "is a placeholder"
  [ "$(grep -c '^FAIL  ' <<<"$OUT")" -ge 4 ] || fail_if "expected at least 4 FAIL checks (all problems at once)"
}
t "[spec][whole] TEMPLATE.yaml copied, not filled in -> rejected in every area at once" \
  "cp ci/specs/TEMPLATE.yaml ci/specs/pr-130.yaml (set pr: 130); ci/scripts/check-spec.sh ci/specs/pr-130.yaml" test_template_unchanged

# Situation: three unrelated problems in one spec.
# Expect:    all three reported in ONE run (not fix-one-rerun-find-the-next).
test_all_errors_at_once() {
  good 131; edit pr-131.yaml '.type = "fix" | .charts = ["k8sosquery", "nope"] | .expected_behavior.edge = ["TODO"]'
  run_check ci/specs/pr-131.yaml
  rejected "type must be one of" "unknown chart 'nope'" "is a placeholder"
}
t "[spec][whole] 3 problems in different fields -> all 3 reported in one run" \
  "set type: fix, charts: [k8sosquery, nope], edge: [TODO]" test_all_errors_at_once

# ================================================================ MALICIOUS / USAGE ===

# Situation: SPEC_FILE carrying shell commands (Jenkins parameter typed by a person).
# Expect:    rejected by the file-name rule; the command never runs (marker file not created).
test_injection() {
  local marker="$WORK/pwned"
  run_check "ci/specs/pr-1.yaml; touch $marker";       rejected "file name must be pr-<PR number>.yaml"
  run_check "ci/specs/\$(touch $marker).yaml";          rejected "file name must be pr-<PR number>.yaml"
  run_check "ci/specs/pr-1.yaml\`touch $marker\`";      rejected "file name must be pr-<PR number>.yaml"
  [ ! -e "$marker" ] || fail_if "a command inside SPEC_FILE was executed"
}
t "[spec][malicious] SPEC_FILE with ';', \$(...), backticks -> rejected, nothing executed" \
  "SPEC_FILE='ci/specs/pr-1.yaml; touch /tmp/x' ci/scripts/check-spec.sh" test_injection

# ========================================================= UNTESTED CASES ===

# Situation: the spec names 2 FIND cases it does not test, each with a reason (check-cases.sh reads this list).
# Expect:    PASSED, one more ok line "untested_cases" (without the key the 5 lines stay – see the first test).
test_untested_ok() {
  good 90; edit pr-90.yaml '.untested_cases = [{"case": "k8sosquery.daemonset.priorityClassName:text", "reason": "same branch as the real value, only the text differs"}, {"case": "k8sosquery.daemonset.priorityClassName:text-special", "reason": "a class name never has spaces or colons in Kubernetes"}]'
  run_check ci/specs/pr-90.yaml
  want_rc 0; want_text "PASSED"; want_text "ok    untested_cases: every entry a case ID with a reason"
}
t "[spec][untested] untested_cases with case IDs and reasons -> PASSED, extra ok line" \
  "add untested_cases: [{case: k8sosquery.daemonset.priorityClassName:text, reason: ...}] to a good spec" test_untested_ok

# Situation: untested_cases written wrong, one way per spec. Expect: rejected, the message says what to fix – a skip
# without a real reason, or for a case that is no case ID, would let a case go untested unseen.
test_untested_wrong() {
  local m
  while IFS='|' read -r expr m; do
    good 91; edit pr-91.yaml "$expr"; run_check ci/specs/pr-91.yaml
    [ "$RC" = 1 ] || fail_if "'$expr' must be rejected (exit 1), got $RC"
    grep -qF -- "$m" <<<"$OUT" || fail_if "'$expr': message must contain: $m"
  done <<'EOF2'
.untested_cases = "app.k:text"|untested_cases must be a list
.untested_cases = ["app.k:text"]|untested_cases entry 1 must be {case
.untested_cases = [{"case": "app.k:text"}]|reason missing, too short or a placeholder
.untested_cases = [{"case": "app.k:text", "reason": "not needed"}]|reason missing, too short or a placeholder
.untested_cases = [{"case": "app.k:text", "reason": "TODO decide later on this one"}]|reason missing, too short or a placeholder
.untested_cases = [{"case": "app.k.c3", "reason": "same branch as the real true value"}]|is not a case ID
.untested_cases = [{"reason": "same branch as the real true value"}]|is not a case ID
.untested_cases = [{"case": "app.k:text", "reason": "same branch as the real true value", "ok": true}]|unknown key 'ok'
.untested_cases = [{"case": "app.k:text", "reason": "same branch as the real true value"}, {"case": "app.k:text", "reason": "again the same branch as true"}]|case 'app.k:text' written twice
.untested_case = []|unknown key 'untested_case'
EOF2
}
t "[spec][untested][neg] untested_cases: not a list / no map / no or short or TODO reason / bad ID / unknown key / twice / typo -> rejected" \
  "add the untested_cases of each line of the test to a good spec" test_untested_wrong

# Situation: called without a spec, or not from the repo root.
# Expect:    usage error, exit 2 (not a pass).
test_usage() {
  OUT=$("$WORK/ci/scripts/check-spec.sh" 2>&1); RC=$?; want_rc 2; want_text "Usage:"
  OUT=$(cd /tmp && "$WORK/ci/scripts/check-spec.sh" ci/specs/pr-60.yaml 2>&1); RC=$?; want_rc 2; want_text "run from the repo root"
}
t "[spec][usage] no spec given / not in repo root -> exit 2 with usage message" \
  "ci/scripts/check-spec.sh" test_usage

# ---------------------------------------------------------------- summary ---
echo
echo "Spec check tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
