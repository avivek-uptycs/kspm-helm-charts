#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/generate-tests.sh (D4 – rule-based test generator)
#
# The "customer" is the pipeline runner (QA) who writes a spec and wants draft tests: for every values key
# the generator must find where it renders (all profiles, node-group DaemonSets, OpenShift), write tests
# that PASS on the charts they came from and FAIL when that behaviour breaks, and say clearly which keys
# it cannot handle. It must never assert random output (webhook certs, time-based names).
#
# Every test copies ci/ and charts/ to a temp folder, writes ONE spec there (and, where needed, changes the
# chart copy like a developer branch would), runs the generator and checks exit code, messages and the
# generated file. Your working copy is never touched. Takes ~5 minutes (each generator run renders all
# profiles).
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/generate-tests_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... generate-tests_test.sh "nodegroups"
#
# Each test: Situation = spec/chart, Expect = what the generator must do + why, Repro = by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/generate-tests.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()

# ---------------------------------------------------------------- helpers ---
fresh_copy() {
  WORK=$(mktemp -d)
  tar -C "$REPO" -cf - ci charts | tar -C "$WORK" -xf -
  rm -rf "$WORK/ci/generated"
  cd "$WORK" || exit 1
}
# spec <N> <type> <chart>:<key>... – writes a complete spec ci/specs/pr-<N>.yaml for the given keys
spec() {
  local n=$1 type=$2; shift 2
  local charts="" kc
  for kc in "$@"; do charts+=" ${kc%%:*}"; done
  charts=$(tr ' ' '\n' <<<"$charts" | sed '/^$/d' | sort -u | paste -sd, -)
  {
    echo "pr: $n"; echo "jira: CON-1234"; echo "type: $type"
    echo "title: \"generator test spec number $n\""
    echo "charts: [$charts]"; echo "feature: ${charts%%,*}.priority-class"
    echo "values_keys:"
    for c in ${charts//,/ }; do
      echo "  $c:"
      for kc in "$@"; do [ "${kc%%:*}" = "$c" ] && echo "    - ${kc#*:}"; done
    done
    echo "expected_behavior:"
    echo "  positive: [\"the key set by the customer is rendered where the chart uses it\"]"
    echo "  negative: [\"the key left at its default renders nothing new\"]"
    echo "  edge: [\"node groups and OpenShift profiles render the key as well\"]"
  } > "ci/specs/pr-$n.yaml"
}
gen()       { OUT=$(ci/scripts/generate-tests.sh "$@" 2>&1); RC=$?; }
# run_gen_tests <N> <chart> – run the generated tests against the charts in the temp copy
run_gen_tests() {
  cp "ci/generated/pr-$1/$2_test.yaml" "charts/$2/tests/pr$1_generated_test.yaml"
  UT=$(helm unittest -f "tests/pr$1_generated_test.yaml" "charts/$2" 2>&1); URC=$?
  rm -f "charts/$2/tests/pr$1_generated_test.yaml"
}
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - message should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - message must NOT contain: $1"$'\n'; }
want_file()    { grep -qF -- "$2" "$1" 2>/dev/null || ERR+="  - $1 should contain: $2"$'\n'; }
want_not_file(){ ! grep -qF -- "$2" "$1" 2>/dev/null || ERR+="  - $1 must NOT contain: $2"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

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

# Situation: text key with empty default that the DaemonSets use (daemonset.priorityClassName).
# Expect:    tests for profile default (main DaemonSet), nodegroups (group DaemonSets) and
#            nodegroups-no-default (catch-all group) – NOT for gke/protect/openshift, where the key lands in
#            the same place again (no duplicate tests); set -> equal marker, default -> notExists; draft passes.
test_string_key() {
  spec 70 feature k8sosquery:daemonset.priorityClassName
  gen ci/specs/pr-70.yaml
  local F=ci/generated/pr-70/k8sosquery_test.yaml
  want_rc 0; want_text "wrote $F (6 tests)"; want_text "ok    $F passes on the current charts"
  want_file "$F" "daemonset.priorityClassName set (profile default) -> rendered in DaemonSet uptycs-osquery"
  want_file "$F" "(profile nodegroups) -> rendered in DaemonSet uptycs-osquery, DaemonSet uptycs-osquery-large, DaemonSet uptycs-osquery-medium"
  want_file "$F" "(profile nodegroups-no-default) -> rendered in DaemonSet uptycs-osquery-catchall"
  want_not_file "$F" "(profile gke)"; want_not_file "$F" "(profile openshift)"
  want_file "$F" 'equal: {path: "spec.template.spec.priorityClassName", value: "gen-marker-1"}'
  want_file "$F" 'notExists: {path: "spec.template.spec.priorityClassName"}'
  want_file "$F" "REVIEW BEFORE COMMITTING"
}
t "[gen] text key daemonset.priorityClassName -> tests for default + both node-group profiles only, draft passes" \
  "spec with values_keys.k8sosquery: [daemonset.priorityClassName]; ci/scripts/generate-tests.sh ci/specs/pr-70.yaml" test_string_key

# Situation: text key with a NON-empty default (daemonset.containers.pullPolicy = IfNotPresent).
# Expect:    set-test: equal marker; default-test: equal "IfNotPresent" (the old value stays), draft passes.
test_string_key_with_default() {
  spec 78 feature k8sosquery:daemonset.containers.pullPolicy
  gen ci/specs/pr-78.yaml
  local F=ci/generated/pr-78/k8sosquery_test.yaml
  want_rc 0; want_text "passes on the current charts"
  want_file "$F" 'value: "gen-marker-1"}'
  want_file "$F" 'value: "IfNotPresent"}'
}
t "[gen] text key with non-empty default (pullPolicy IfNotPresent) -> set: marker, default: IfNotPresent kept" \
  "values_keys.k8sosquery: [daemonset.containers.pullPolicy]" test_string_key_with_default

# Situation: text key the template writes as a block (configmap.data.tags -> "osquery.tags: |"), so the
#            rendered value ends with a newline – its JSON form has a backslash escape ("gen-marker-1\n").
# Expect:    the newline is asserted as a real newline (YAML "\n"), not as a backslash + n (bug found in
#            D5 batch 1: jq @tsv doubled every backslash -> "\\n" -> the draft failed its own self-check).
test_value_with_newline() {
  spec 80 feature k8sosquery:configmap.data.tags
  gen ci/specs/pr-80.yaml
  local F=ci/generated/pr-80/k8sosquery_test.yaml
  want_rc 0; want_text "ok    $F passes on the current charts"
  want_file "$F" 'equal: {path: "data[\"osquery.tags\"]", value: "gen-marker-1\n"}'
  want_not_file "$F" 'gen-marker-1\\n'
}
t "[gen][edge] value with a newline (block text configmap.data.tags) -> newline asserted correctly, draft passes" \
  "values_keys.k8sosquery: [configmap.data.tags]; ci/scripts/generate-tests.sh ci/specs/pr-80.yaml" test_value_with_newline

# Situation: true/false key that, in profile default, only flips a word inside the long kubequery flags text
#            (admissionControllerParameters.disable_gatekeeper_controller; Protect off there), but in profile
#            protect-admission also adds the Gatekeeper webhook/Service/CRD.
# Expect:    no test without asserts for profile default (helm-unittest rejects it: "no asserts found" – bug found
#            in D5 batch 2), a WARNING that only long text changed, tests for protect-admission, draft passes.
test_only_long_text_changes() {
  spec 81 feature kubequery:admissionControllerParameters.disable_gatekeeper_controller
  gen ci/specs/pr-81.yaml
  local F=ci/generated/pr-81/kubequery_test.yaml
  want_rc 0; want_text "ok    $F passes on the current charts"
  want_text "(profile default) only changes long text"
  want_not_file "$F" "(profile default)"
  want_file "$F" "(profile protect-admission)"
}
t "[gen][edge] key that only changes long text in one profile (gatekeeper switch, Protect off) -> no empty test, WARNING, draft passes" \
  "values_keys.kubequery: [admissionControllerParameters.disable_gatekeeper_controller]; ci/scripts/generate-tests.sh ci/specs/pr-81.yaml" test_only_long_text_changes

# Situation: true/false key whose change REMOVES a resource (secrets.createNginxSecret true -> false).
# Expect:    set-test: Secret nginx-secret must NOT be rendered; default-test: it must be rendered.
test_bool_removes_doc() {
  spec 71 feature k8sosquery:secrets.createNginxSecret
  gen ci/specs/pr-71.yaml
  local F=ci/generated/pr-71/k8sosquery_test.yaml
  want_rc 0
  want_file "$F" "secrets.createNginxSecret: false"
  grep -q "not: true" <<<"$(grep -A3 'containsDocument: {kind: Secret, apiVersion: v1, name: "nginx-secret", any: true}' "$F")" \
    || fail_if "set-test must say the nginx-secret Secret is NOT rendered (containsDocument ... not: true)"
}
t "[gen] true/false key that removes a resource (createNginxSecret) -> set: Secret absent, default: Secret present" \
  "values_keys.k8sosquery: [secrets.createNginxSecret]" test_bool_removes_doc

# Situation: empty-map key that adds a label to every resource (commonLabels).
# Expect:    label gen-marker-N checked on DaemonSet, ConfigMap, Secrets...; extra tests for profiles with
#            extra resources (gke-autopilot AllowlistSynchronizer, node-group ConfigMap, OpenShift Namespace).
test_map_key() {
  spec 72 feature k8sosquery:commonLabels
  gen ci/specs/pr-72.yaml
  local F=ci/generated/pr-72/k8sosquery_test.yaml
  want_rc 0; want_text "passes on the current charts"
  want_file "$F" 'metadata.labels[\"gen-marker-1\"]'
  want_file "$F" "(profile gke-autopilot) -> rendered in AllowlistSynchronizer"
  want_file "$F" "(profile openshift)"
  want_file "$F" "capabilities: {apiVersions: [security.openshift.io/v1, config.openshift.io/v1]}"
}
t "[gen] empty-map key commonLabels -> label checked on every resource, OpenShift test gets the api-versions" \
  "values_keys.k8sosquery: [commonLabels]" test_map_key

# Situation: kubequery – webhook certificates are random on every render, hostname is time-based by default.
# Expect:    no test asserts a certificate; hostname default-test only says 'marker absent' (notMatchRegex);
#            the draft passes even though two renders differ.
test_random_fields() {
  spec 73 feature kubequery:deployment.spec.hostname kubequery:deployment.spec.hostNetwork
  gen ci/specs/pr-73.yaml
  local F=ci/generated/pr-73/kubequery_test.yaml
  want_rc 0; want_text "ok    $F passes on the current charts"
  want_not_file "$F" "tls.crt"; want_not_file "$F" "caBundle"
  want_file "$F" "notMatchRegex: {path: \"spec.template.spec.hostname\""
  want_file "$F" "deployment.spec.hostNetwork: true"
}
t "[gen][edge] kubequery random certs + time-based hostname -> never asserted, draft passes" \
  "values_keys.kubequery: [deployment.spec.hostname, deployment.spec.hostNetwork]" test_random_fields

# Situation: a developer branch adds a NEW key (daemonset.schedulerName) to values.yaml + daemonset.yaml.
# Expect:    the generator finds it in the DaemonSet; the draft passes on the branch charts and FAILS on the
#            charts without the feature (main) – the "feature tests must fail on main" rule.
test_new_key_from_branch() {
  cp -r charts charts.main
  yq -i '.daemonset.schedulerName = ""' charts/k8sosquery/values.yaml
  sed -i 's/^      serviceAccountName: uptycs-osquery$/      serviceAccountName: uptycs-osquery\n      {{- with .Values.daemonset.schedulerName }}\n      schedulerName: {{ . }}\n      {{- end }}/' charts/k8sosquery/templates/daemonset.yaml
  grep -q "schedulerName" charts/k8sosquery/templates/daemonset.yaml || { fail_if "test setup: template change failed"; return; }
  spec 74 feature k8sosquery:daemonset.schedulerName
  gen ci/specs/pr-74.yaml
  want_rc 0; want_text "passes on the current charts"
  want_file ci/generated/pr-74/k8sosquery_test.yaml 'equal: {path: "spec.template.spec.schedulerName", value: "gen-marker-1"}'
  rm -rf charts; mv charts.main charts                       # now the charts of main (no schedulerName)
  run_gen_tests 74 k8sosquery
  [ "$URC" != 0 ] || fail_if "generated tests PASS on main although main lacks the feature"
  grep -q "schedulerName set (profile default)" <<<"$UT" || fail_if "the failing test should be the 'set' test"
}
t "[gen][branch] new key added by the branch -> found, passes on branch, FAILS on main (feature not there)" \
  "add daemonset.schedulerName to values.yaml + daemonset.yaml, spec it, generate, run the draft on main" test_new_key_from_branch

# Situation: kubequery profile WITHOUT a fixed hostname -> hostname is time-based in every render; spec key
#            hostNetwork has nothing to do with it.
# Expect:    the hostNetwork tests never mention hostname (time-based value ignored), draft passes.
test_time_based_in_baseline() {
  yq -i 'del(.deployment.spec.hostname)' ci/values-profiles/kubequery/default.yaml
  spec 76 feature kubequery:deployment.spec.hostNetwork
  gen ci/specs/pr-76.yaml
  want_rc 0; want_text "passes on the current charts"
  want_not_file ci/generated/pr-76/kubequery_test.yaml "spec.template.spec.hostname"
}
t "[gen][edge] profile without fixed hostname (time-based every render) -> hostname never asserted, draft passes" \
  "remove deployment.spec.hostname from ci/values-profiles/kubequery/default.yaml, generate for hostNetwork" test_time_based_in_baseline

# Situation: a template that renders a RANDOM value only when the key is set (randAlphaNum) – the generator
#            cannot tell it is random and writes an exact value.
# Expect:    the generator's self-check runs the draft, sees it fail, and exits 1 'do not commit'.
test_selfcheck_catches_bad_draft() {
  sed -i 's/^      serviceAccountName: uptycs-osquery$/      serviceAccountName: uptycs-osquery\n      {{- with .Values.daemonset.priorityClassName }}\n      subdomain: {{ printf "%s-%s" . (randAlphaNum 6 | lower) }}\n      {{- end }}/' charts/k8sosquery/templates/daemonset.yaml
  grep -q randAlphaNum charts/k8sosquery/templates/daemonset.yaml || { fail_if "test setup: template change failed"; return; }
  spec 77 feature k8sosquery:daemonset.priorityClassName
  gen ci/specs/pr-77.yaml
  want_rc 1; want_text "the generated tests FAIL on the charts they were generated from"; want_text "do not commit"
}
t "[gen][edge] value random only when the key is set -> self-check sees the draft fail, exit 1 'do not commit'" \
  "add subdomain: <key>-<randAlphaNum> to daemonset.yaml, generate" test_selfcheck_catches_bad_draft

# ================================================================ PROOF ===

# Situation: generated priorityClassName tests, then the chart is broken: node-group DaemonSets drop the
#            field / the main DaemonSet always renders a hard-coded value.
# Expect:    the generated tests FAIL in both cases – they really guard the behaviour.
test_generated_tests_catch_breaks() {
  spec 75 feature k8sosquery:daemonset.priorityClassName
  gen ci/specs/pr-75.yaml; want_rc 0
  cp -r charts charts.good
  sed -i '/priorityClassName/d' charts/k8sosquery/templates/daemonset-nodegroups.yaml
  run_gen_tests 75 k8sosquery
  [ "$URC" != 0 ] && grep -q "(profile nodegroups)" <<<"$UT" || fail_if "break 1 (node groups lose priorityClassName) not caught"
  rm -rf charts; cp -r charts.good charts
  sed -i 's/^      serviceAccountName: uptycs-osquery$/      serviceAccountName: uptycs-osquery\n      priorityClassName: always-this/' charts/k8sosquery/templates/daemonset.yaml
  sed -i '/{{- with .Values.daemonset.priorityClassName }}/,/{{- end }}/d' charts/k8sosquery/templates/daemonset.yaml
  run_gen_tests 75 k8sosquery
  [ "$URC" != 0 ] && grep -q "left at chart default" <<<"$UT" || fail_if "break 2 (hard-coded priorityClassName) not caught by the default-test"
}
t "[gen][proof] chart broken after generating (node groups drop field / value hard-coded) -> generated tests FAIL" \
  "generate for daemonset.priorityClassName, edit the templates, run helm unittest on the draft" test_generated_tests_catch_breaks

# ================================================================ NEGATIVE ===

# Situation: spec key that no template uses (nameOverride – see D2).
# Expect:    exit 1, ERROR 'changes NOTHING in any profile', no test file for it.
test_key_renders_nowhere() {
  spec 80 feature k8sosquery:nameOverride
  gen ci/specs/pr-80.yaml
  want_rc 1; want_text "ERROR: k8sosquery: 'nameOverride' changes NOTHING in any profile (8 profiles tried)"
  [ ! -e ci/generated/pr-80/k8sosquery_test.yaml ] || fail_if "a test file was written for a key that renders nowhere"
}
t "[gen] key no template uses (nameOverride) -> exit 1 'changes NOTHING in any profile', no file" \
  "values_keys.k8sosquery: [nameOverride]" test_key_renders_nowhere

# Situation: list key (daemonset.containers.command, default []) and list-item key (daemonset.volumes[].hostPath).
# Expect:    WARNING 'write these tests by hand' for both, exit 0, 'NOTHING GENERATED' (no empty file).
test_list_keys() {
  spec 81 feature k8sosquery:daemonset.containers.command 'k8sosquery:daemonset.volumes[].hostPath'
  gen ci/specs/pr-81.yaml
  want_rc 0
  want_text "WARNING: k8sosquery: 'daemonset.containers.command' – default is a list"
  want_text "WARNING: k8sosquery: 'daemonset.volumes[].hostPath' is a list-item key"
  want_text "NOTHING GENERATED"
  [ ! -d ci/generated/pr-81 ] || fail_if "empty ci/generated/pr-81 left behind"
}
t "[gen] list key / list-item key -> WARNING 'write by hand', NOTHING GENERATED, no empty folder" \
  "values_keys.k8sosquery: [daemonset.containers.command, daemonset.volumes[].hostPath]" test_list_keys

# Situation: setting the key to a generated value breaks rendering (chart uses fail on unknown values).
#            (A profile that does not render at all is a hard ERROR instead – the charts are broken.)
# Expect:    WARNING naming the key and the helm error, the other key of the spec still generated.
test_value_breaks_render() {
  # chart accepts only known priority classes (the nodegroups profile uses ci-high-priority)
  sed -i '1i {{- with .Values.daemonset.priorityClassName }}{{ if not (has . (list "low" "high" "ci-high-priority")) }}{{ fail "priorityClassName must be one of: low, high" }}{{ end }}{{ end }}' charts/k8sosquery/templates/daemonset.yaml
  spec 82 feature k8sosquery:daemonset.priorityClassName k8sosquery:secrets.createNginxSecret
  gen ci/specs/pr-82.yaml
  want_rc 0
  want_text "WARNING: k8sosquery: 'daemonset.priorityClassName' – setting daemonset.priorityClassName=\"gen-marker-1\" breaks rendering"
  want_text "priorityClassName must be one of: low, high"
  want_file ci/generated/pr-82/k8sosquery_test.yaml "secrets.createNginxSecret set"
}
t "[gen] generated value breaks rendering (chart 'fail') -> WARNING with helm error, other keys still generated" \
  "add {{ fail }} for priorityClassName to daemonset.yaml, generate" test_value_breaks_render

# Situation: the charts themselves do not render (broken template on the branch).
# Expect:    exit 1 'profile ... does not render' with the helm error – no tests from broken charts.
test_broken_chart() {
  echo '{{ .Values.daemonset.name | nosuchfunction }}' >> charts/k8sosquery/templates/daemonset.yaml
  spec 85 feature k8sosquery:daemonset.priorityClassName
  gen ci/specs/pr-85.yaml
  want_rc 1; want_text "does not render on these charts"; want_text "nosuchfunction"
}
t "[gen] charts do not render at all -> exit 1 'does not render' with the helm error" \
  "break a template, generate" test_broken_chart

# Situation: incomplete spec (missing negative list for a feature).
# Expect:    exit 1, the spec check's messages, 'fix the spec first', nothing written.
test_bad_spec() {
  spec 83 feature k8sosquery:daemonset.priorityClassName
  yq -i 'del(.expected_behavior.negative)' ci/specs/pr-83.yaml
  gen ci/specs/pr-83.yaml
  want_rc 1; want_text "expected_behavior.negative is missing"; want_text "fix the spec first"
  [ ! -d ci/generated/pr-83 ] || fail_if "files written from an incomplete spec"
}
t "[gen] incomplete spec -> exit 1 'fix the spec first', nothing written" \
  "delete expected_behavior.negative, generate" test_bad_spec

# Situation: tests for the PR were already generated (and maybe reviewed/edited).
# Expect:    refused without --force (generate ONCE, then commit); --force regenerates.
test_no_overwrite() {
  spec 84 feature k8sosquery:daemonset.priorityClassName
  gen ci/specs/pr-84.yaml; want_rc 0
  echo "# reviewed by QA" >> ci/generated/pr-84/k8sosquery_test.yaml
  gen ci/specs/pr-84.yaml
  want_rc 1; want_text "already has generated tests"; want_text "--force"
  want_file ci/generated/pr-84/k8sosquery_test.yaml "# reviewed by QA"
  gen --force ci/specs/pr-84.yaml
  want_rc 0; want_not_file ci/generated/pr-84/k8sosquery_test.yaml "# reviewed by QA"
}
t "[gen] draft already exists -> refused without --force (reviewed file kept); --force regenerates" \
  "generate twice for the same spec" test_no_overwrite

# Situation: wrong calls.
# Expect:    usage error, exit 2.
test_usage() {
  gen; want_rc 2; want_text "Usage:"
  gen ci/specs/pr-60.yaml extra; want_rc 2
  OUT=$(cd /tmp && "$WORK/ci/scripts/generate-tests.sh" ci/specs/pr-60.yaml 2>&1); RC=$?; want_rc 2; want_text "run from the repo root"
}
t "[gen][usage] no spec / two arguments / not in repo root -> exit 2" \
  "ci/scripts/generate-tests.sh" test_usage

# Situation: a true/false key whose generated value REMOVES an object (createNginxSecret true -> false).
# Expect:    test names say what happens: "-> NOT created: Secret nginx-secret" / "-> still created: ..." – the
#            old names said "set -> rendered in Secret nginx-secret" while asserting the opposite (found D5 batch 4).
test_names_for_removed_objects() {
  spec 86 feature k8sosquery:secrets.createNginxSecret
  gen ci/specs/pr-86.yaml
  want_rc 0
  want_file ci/generated/pr-86/k8sosquery_test.yaml "secrets.createNginxSecret set (profile default) -> NOT created: Secret nginx-secret"
  want_file ci/generated/pr-86/k8sosquery_test.yaml "(profile default) -> still created: Secret nginx-secret"
  want_not_file ci/generated/pr-86/k8sosquery_test.yaml "-> rendered in Secret nginx-secret"
}
t "[gen] value removes an object (createNginxSecret=false) -> names say 'NOT created' / 'still created', never 'rendered in'" \
  "values_keys.k8sosquery: [secrets.createNginxSecret], generate, read the it: names" test_names_for_removed_objects

# Situation: the chart renders a duplicate YAML key when the generated value is set (like kubequery Bugs #4/#5):
#            helm template accepts it, helm-unittest does not, so the draft fails its self-check.
# Expect:    exit 1 with "CHART bug, not a generator bug" naming the failing tests – not "generator bug – do not
#            commit", which sent QA looking in the wrong place (found D5 batch 4).
test_chart_duplicate_key() {
  sed -i 's/^metadata:$/metadata:\n  {{- if .Values.commonLabels }}\n  labels: {dup: "1"}\n  {{- end }}/' charts/k8sosquery/templates/serviceaccount.yaml
  spec 87 feature k8sosquery:commonLabels
  gen ci/specs/pr-87.yaml
  want_rc 1
  want_text "duplicate YAML key for that profile (CHART bug, not a generator bug"
  want_text "[gen pr-87] commonLabels set"
  want_no_text "(generator bug – do not commit)"
}
t "[gen] chart renders a duplicate key for the value -> exit 1 'CHART bug, not a generator bug' with the test names" \
  "add a second 'labels:' to serviceaccount.yaml when commonLabels is set, generate for commonLabels" test_chart_duplicate_key

# Situation: in one profile the chart REFUSES the key at its default on purpose (nodegroups-no-default has a catch-all
#            group; disableDefault=false makes daemonset-nodegroups.yaml fail with an overlap message).
# Expect:    WARNING "chart refuses ... on purpose ... failedTemplate", exit 0, tests for the other profile written –
#            before, this valid negative case was a hard ERROR and the whole run FAILED (found D5 batch 6).
test_chart_refuses_on_purpose() {
  spec 88 feature k8sosquery:daemonset.nodeGroups.disableDefault
  gen ci/specs/pr-88.yaml
  want_rc 0
  want_text "WARNING: k8sosquery/nodegroups-no-default: chart refuses daemonset.nodeGroups.disableDefault at its chart default false"
  want_text "failedTemplate"
  want_no_text "ERROR:"
  want_file ci/generated/pr-88/k8sosquery_test.yaml "daemonset.nodeGroups.disableDefault set (profile nodegroups) -> NOT created: DaemonSet uptycs-osquery"
}
t "[gen] chart refuses the default on purpose in one profile -> WARNING 'failedTemplate', other profiles still generated, exit 0" \
  "values_keys.k8sosquery: [daemonset.nodeGroups.disableDefault], generate" test_chart_refuses_on_purpose

# Situation: the chart has NO tests/ folder yet (old charts, a brand-new chart) – found by the benchmark (piece 3) on
#            PR #45's original code: the self-check copied the draft into a missing folder, ran 0 tests and still
#            printed "ok ... passes" (a false pass).
# Expect:    the self-check creates tests/ and runs every written test: "Tests: 6 passed, all 6 written", exit 0.
test_chart_without_tests_dir() {
  rm -rf charts/k8sosquery/tests
  spec 89 feature k8sosquery:daemonset.priorityClassName
  gen ci/specs/pr-89.yaml
  local F=ci/generated/pr-89/k8sosquery_test.yaml
  want_rc 0; want_text "wrote $F (6 tests)"; want_text "ok    $F passes on the current charts (Tests: 6 passed, all 6 written)"
  want_no_text "can't create"; want_no_text "No such file"
}
t "[gen][edge] chart without a tests/ folder -> self-check still runs all 6 written tests (was: 0 run, 'ok')" \
  "rm -rf charts/k8sosquery/tests; generate for daemonset.priorityClassName" test_chart_without_tests_dir

# ---------------------------------------------------------------- summary ---
echo
echo "Generator tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
