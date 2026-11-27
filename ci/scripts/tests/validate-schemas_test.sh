#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/validate-schemas.sh (B4 – schema validation)
#
# The "customer" of this check is a developer opening a chart PR, and behind them the end customer
# whose "helm install" Kubernetes would reject. Every test copies the repo to a temp folder, makes ONE
# change a developer could make, runs the check there and verifies the exit code and the message.
# Your working copy is never touched. The copy includes .cache/kubeconform, so warm up once first by
# running ci/scripts/validate-schemas.sh (needs internet the first time only).
#
# Run (from the repo root):
#   docker run --rm --network=host -u $(id -u):$(id -g) -v $PWD:/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/validate-schemas_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... validate-schemas_test.sh "offline"
#
# Each test: Situation = what the developer did, Expect = what the check must do + why,
#            Repro = how to see it yourself by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/validate-schemas.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
CHECK="ci/scripts/validate-schemas.sh"
NPROF=$(yq '[.[].profiles | length] | .[0] + .[1]' ci/values-profiles/profiles.yaml)   # number of profiles
NOINTERNET="HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9"                # every download fails at once

# ---------------------------------------------------------------- helpers ---
fresh_copy() {   # new temp copy of the repo (without .git), cd into it
  WORK=$(mktemp -d)
  tar -C "$REPO" --exclude=./.git --exclude=./.debug -cf - . | tar -C "$WORK" -xf -
  cd "$WORK" || exit 1
}
run_check() { OUT=$(env "$@" "$CHECK" 2>&1); RC=$?; }       # run_check [VAR=value ...]
want_rc()        { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()      { grep -qF -- "$1" <<<"$OUT" || ERR+="  - message should contain: $1"$'\n'; }
want_no_text()   { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - message must NOT contain: $1"$'\n'; }
fail_if()        { ERR+="  - $1"$'\n'; }
# insert_after <file> <line text> <new text> – add lines after the first line containing <line text>
insert_after()   { local n; n=$(grep -n -m1 -F -- "$2" "$1" | cut -d: -f1)
                   [ -n "$n" ] || { fail_if "test setup: '$2' not found in $1"; return 1; }
                   printf '%s\n' "$3" > ins.tmp; sed -i "${n}r ins.tmp" "$1"; rm ins.tmp; }
replace_first()  { local n; n=$(grep -n -m1 -F -- "$2" "$1" | cut -d: -f1)
                   [ -n "$n" ] || { fail_if "test setup: '$2' not found in $1"; return 1; }
                   sed -i "${n}s|$2|$3|" "$1"; }
fix_bug9() {     # what the chart fix for Bug 9 would look like, in one chart
  insert_after "charts/$1/templates/security-context-constraints.yaml" 'readOnlyRootFilesystem: false' \
    $'priority: null\ndefaultAddCapabilities: []\nrequiredDropCapabilities: []'
}

t() {   # t "<name>" "<repro>" <function>
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""
  fresh_copy; "$fn"; cd "$REPO" || exit 1; rm -rf "$WORK"
  if [ -z "$ERR" ]; then
    PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"
    printf '%s' "$ERR"
    echo "  Repro: $repro"
    echo "  Output of the check (first 25 lines):"; head -25 <<<"$OUT" | sed 's/^/    | /'
  fi
}

# ================================================================ POSITIVE ===

# Situation: PR does not touch the charts.
# Expect:    passes on both default Kubernetes versions; only Bug 9 shows as "known"; no false alarms.
test_no_change() {
  run_check
  want_rc 0; want_text "PASSED: $((NPROF * 2)) profile/version checks for Kubernetes 1.29.0 1.33.0"
  want_text "known k8sosquery/openshift  (known chart bug #9"; want_text "known kubequery/openshift  (known chart bug #9"
  want_text "ok    kubequery/default"; want_no_text "FAIL"
}
t "[schema] PR changes nothing -> PASSES for every profile on K8s 1.29.0 and 1.33.0, OpenShift shown as known bug #9" \
  "ci/scripts/validate-schemas.sh" test_no_change

# Situation: Jenkins job parameter K8S_VERSIONS set to a single version.
# Expect:    only that version is checked (one check per profile).
test_one_version() {
  run_check K8S_VERSIONS=1.33.0
  want_rc 0; want_text "PASSED: $NPROF profile/version checks for Kubernetes 1.33.0"; want_no_text "== Kubernetes 1.29.0"
}
t "[schema] K8S_VERSIONS=1.33.0 -> only Kubernetes 1.33.0 checked" \
  "K8S_VERSIONS=1.33.0 ci/scripts/validate-schemas.sh" test_one_version

# Situation: Jenkins agent has the schema cache from an earlier build but GitHub is down.
# Expect:    still passes – the cache makes the check independent of the internet.
test_offline_warm_cache() {
  # shellcheck disable=SC2086
  run_check $NOINTERNET
  want_rc 0; want_text "PASSED"
}
t "[schema][cache] schemas cached from an earlier run, no internet -> still PASSES" \
  "run once normally, then: HTTPS_PROXY=http://127.0.0.1:9 ci/scripts/validate-schemas.sh" test_offline_warm_cache

# Situation: brand-new Jenkins agent (empty cache) and no internet.
# Expect:    FAILS saying the schema could not be found – never a silent PASS without validating.
test_offline_cold_cache() {
  # shellcheck disable=SC2086
  run_check $NOINTERNET SCHEMA_CACHE=empty-cache K8S_VERSIONS=1.33.0
  want_rc 1; want_text "could not find schema"; want_no_text "PASSED"
}
t "[schema][cache] empty cache and no internet -> FAILS 'could not find schema', never PASSED" \
  "HTTPS_PROXY=http://127.0.0.1:9 SCHEMA_CACHE=/tmp/empty ci/scripts/validate-schemas.sh" test_offline_cold_cache

# Situation: GKE Autopilot and Protect+Gatekeeper profiles contain kinds without a usable schema.
# Expect:    pass, and the skip is VISIBLE ("Skipped: 1") so nobody thinks they were validated.
test_skipped_kinds_visible() {
  run_check K8S_VERSIONS=1.33.0
  want_rc 0
  want_text "not schema-checked: CustomResourceDefinition,AllowlistSynchronizer"
  grep -q "ok    k8sosquery/gke-autopilot .*Skipped: 1" <<<"$OUT" || fail_if "gke-autopilot line should show Skipped: 1"
  grep -q "ok    kubequery/protect-admission .*Skipped: 1" <<<"$OUT" || fail_if "protect-admission line should show Skipped: 1"
}
t "[schema] GKE AllowlistSynchronizer + Gatekeeper CRD -> pass with 'Skipped: 1' shown, not hidden" \
  "K8S_VERSIONS=1.33.0 ci/scripts/validate-schemas.sh | grep Skipped" test_skipped_kinds_visible

# Situation: one chart fixes Bug 9 (kubequery), the other (k8sosquery) not yet.
# Expect:    passes – the k8sosquery entry is still needed, kubequery is now "ok"... but the
#            kubequery entry is stale, so the check must FAIL and ask to delete exactly that entry.
test_bug9_fixed_one_chart() {
  fix_bug9 kubequery
  run_check K8S_VERSIONS=1.33.0
  want_rc 1
  want_text "ok    kubequery/openshift"; want_text "known k8sosquery/openshift"
  want_text "FAIL  known bug #9 (kubequery/openshift)"; want_no_text "FAIL  known bug #9 (k8sosquery/openshift)"
}
t "[schema][known-bug] Bug 9 fixed in kubequery only -> kubequery ok, FAILS asking to delete the kubequery entry only" \
  "add priority/defaultAddCapabilities/requiredDropCapabilities to charts/kubequery/templates/security-context-constraints.yaml, run the check" \
  test_bug9_fixed_one_chart

# Situation: Bug 9 fixed in both charts AND both entries deleted from known-failures.yaml.
# Expect:    clean PASS – proves the fix really is what the schema wants.
test_bug9_fixed_and_removed() {
  fix_bug9 kubequery; fix_bug9 k8sosquery
  printf 'known: []\n' > ci/schemas/known-failures.yaml
  run_check
  want_rc 0; want_text "ok    k8sosquery/openshift"; want_text "ok    kubequery/openshift"; want_text "0 only show known chart bugs"
}
t "[schema][known-bug] Bug 9 fixed in both charts + entries removed -> clean PASS, OpenShift profiles ok" \
  "add the 3 fields to both SCC templates, set known-failures.yaml to 'known: []', run the check" test_bug9_fixed_and_removed

# Situation: a known bug's review date has passed.
# Expect:    still passes, but prints a WARNING with Jira and owner so someone re-checks it.
test_review_date_passed() {
  replace_first ci/schemas/known-failures.yaml 'review_by: "2026-12-31"' 'review_by: "2020-01-01"'
  run_check K8S_VERSIONS=1.33.0
  want_rc 0; want_text "WARNING: known bug #9 review date 2020-01-01 has passed"; want_text "owner: unassigned"
}
t "[schema][known-bug] review_by date in the past -> PASSES with WARNING naming jira and owner" \
  "set review_by: \"2020-01-01\" in ci/schemas/known-failures.yaml, run the check" test_review_date_passed

# ================================================================ NEGATIVE ===

# Situation: developer misspells a field (kubequery Deployment "replicas" -> "replica").
# Expect:    FAILS naming the Deployment and the bad field – Kubernetes would reject the install.
test_misspelled_field() {
  replace_first charts/kubequery/templates/deployment.yaml 'replicas: 1' 'replica: 1'
  run_check K8S_VERSIONS=1.33.0
  want_rc 1; want_text "FAIL  kubequery/default on Kubernetes 1.33.0"
  want_text "Deployment kubequery is invalid"; want_text "additional properties 'replica' not allowed"
  want_text "Repro one profile:"
}
t "[schema] kubequery Deployment 'replicas' misspelled 'replica' -> FAILS 'additional properties replica not allowed'" \
  "in charts/kubequery/templates/deployment.yaml change 'replicas: 1' to 'replica: 1', run the check" test_misspelled_field

# Situation: developer quotes a number (containerPort "8443") – same class as known Bug 6 (env "4").
# Expect:    FAILS with the type error – Kubernetes rejects a string where a number is required.
test_wrong_type() {
  replace_first charts/kubequery/templates/deployment.yaml 'containerPort: 8443' 'containerPort: "8443"'
  run_check K8S_VERSIONS=1.33.0
  want_rc 1; want_text "Deployment kubequery is invalid"; want_text "got string, want integer"
}
t "[schema] kubequery containerPort quoted \"8443\" -> FAILS 'got string, want integer'" \
  "in charts/kubequery/templates/deployment.yaml change 'containerPort: 8443' to 'containerPort: \"8443\"', run the check" test_wrong_type

# Situation: new mistake in an OpenShift-only resource that ALREADY has the known Bug 9.
# Expect:    FAILS – a new problem must never hide behind a known bug.
test_new_error_next_to_known_bug() {
  replace_first charts/k8sosquery/templates/security-context-constraints.yaml 'allowHostPorts: true' 'allowHostPortz: true'
  run_check K8S_VERSIONS=1.33.0
  want_rc 1; want_text "FAIL  k8sosquery/openshift on Kubernetes 1.33.0"; want_text "additional properties 'allowHostPortz' not allowed"
  want_no_text "known k8sosquery/openshift"
}
t "[schema][known-bug] new typo allowHostPortz in the SCC that has Bug 9 -> FAILS, not hidden as 'known'" \
  "in charts/k8sosquery/templates/security-context-constraints.yaml change allowHostPorts to allowHostPortz, run the check" \
  test_new_error_next_to_known_bug

# Situation: developer adds an API version that Kubernetes removed (FlowSchema v1beta3, removed in 1.32).
# Expect:    ok on 1.29.0, FAILS on 1.33.0 – customers on new clusters could not install.
test_removed_api_version() {
  printf 'apiVersion: flowcontrol.apiserver.k8s.io/v1beta3\nkind: FlowSchema\nmetadata:\n  name: kq-test\nspec:\n  priorityLevelConfiguration:\n    name: global-default\n' \
    > charts/kubequery/templates/flowschema.yaml
  run_check
  want_rc 1
  want_text "ok    kubequery/default"; want_text "FAIL  kubequery/default on Kubernetes 1.33.0"
  want_text "could not find schema for FlowSchema"; want_no_text "FAIL  kubequery/default on Kubernetes 1.29.0"
}
t "[schema][k8s-version] FlowSchema v1beta3 (removed in K8s 1.32) added -> ok on 1.29.0, FAILS on 1.33.0" \
  "create charts/kubequery/templates/flowschema.yaml with apiVersion flowcontrol.apiserver.k8s.io/v1beta3, run the check" \
  test_removed_api_version

# Situation: developer adds a custom kind nobody has a schema for.
# Expect:    FAILS 'could not find schema' and tells where to add one – never skipped silently.
test_unknown_kind() {
  printf 'apiVersion: example.uptycs.com/v1\nkind: Widget\nmetadata:\n  name: w\n' > charts/kubequery/templates/widget.yaml
  # offline: asking GitHub for a schema that does not exist can hang for minutes (see next test)
  # shellcheck disable=SC2086
  run_check $NOINTERNET K8S_VERSIONS=1.33.0
  # offline kubeconform says "failed downloading schema", online "could not find schema" – both name Widget
  want_rc 1; want_text "FAIL  kubequery/default on Kubernetes 1.33.0"; want_text "Widget w failed validation"
  want_text "add its schema to ci/schemas/"; want_no_text "PASSED"
}
t "[schema] new custom kind Widget without a schema -> FAILS 'Widget w failed validation', says add it to ci/schemas/" \
  "create charts/kubequery/templates/widget.yaml with kind Widget, run the check" test_unknown_kind

# Situation: someone "fixes" a failing check by telling kubeconform to skip kinds it has no schema for.
# Expect:    this test fails – a new kind must be listed in SKIP_KINDS with a reason, never skipped
#            silently. (Checked in the script text because an offline test cannot produce the clean
#            "not found" answer from GitHub that this flag ignores.)
test_no_ignore_missing() {
  OUT=$(grep -n -- '-ignore-missing-schemas' "$CHECK" | grep -v '^[0-9]*:[[:space:]]*#'); RC=$?
  [ "$RC" = 1 ] || fail_if "validate-schemas.sh uses -ignore-missing-schemas: $OUT"
}
t "[schema] script never uses -ignore-missing-schemas -> kinds without schema cannot be skipped silently" \
  "grep -n -- -ignore-missing-schemas ci/scripts/validate-schemas.sh   (must only show comments)" test_no_ignore_missing

# Situation: developer breaks the template (unknown value path).
# Expect:    FAILS saying the chart does not render, with Helm's error – never PASSED.
test_template_broken() {
  sed -i '1s/^/{{ .Values.nope.nope }}\n/' charts/kubequery/templates/serviceaccount.yaml
  run_check K8S_VERSIONS=1.33.0
  want_rc 1; want_text "helm template failed for kubequery/"; want_text "a profile does not render"; want_no_text "PASSED"
}
t "[schema] kubequery template does not render -> FAILS 'a profile does not render' with Helm's error" \
  "add '{{ .Values.nope.nope }}' to the top of charts/kubequery/templates/serviceaccount.yaml, run the check" test_template_broken

# Situation: a schema download hangs (GitHub slow) – simulated with a fake kubeconform that sleeps.
# Expect:    FAILS with "a schema download hung" and what to do, instead of blocking the PR job for ever.
test_download_hangs() {
  mkdir fakebin; printf '#!/bin/sh\nexec sleep 30\n' > fakebin/kubeconform; chmod +x fakebin/kubeconform
  run_check PATH="$PWD/fakebin:$PATH" CHECK_TIMEOUT=1 K8S_VERSIONS=1.33.0
  want_rc 1; want_text "a schema download hung"; want_text "raw.githubusercontent.com"; want_no_text "PASSED"
}
t "[schema][cache] schema check hangs (time limit reached) -> FAILS 'a schema download hung', job does not block" \
  "put a kubeconform that runs 'sleep 30' first in PATH, then CHECK_TIMEOUT=1 ci/scripts/validate-schemas.sh" test_download_hangs

# ==================================================== SETUP / USAGE ERRORS ===

# Situation: Jenkins parameter typed as "1.33" instead of "1.33.0".
# Expect:    exit 2 naming the bad value (kubeconform would otherwise fail with a confusing 404).
test_bad_version() {
  run_check K8S_VERSIONS="1.29.0 1.33"
  want_rc 2; want_text "'1.33' is not a full version like 1.33.0"
}
t "[schema][usage] K8S_VERSIONS='1.29.0 1.33' -> exit 2 \"'1.33' is not a full version\"" \
  "K8S_VERSIONS='1.29.0 1.33' ci/scripts/validate-schemas.sh" test_bad_version

# Situation: Jenkins parameter left as blanks.
# Expect:    exit 2 – checking zero versions must not count as PASSED.
test_blank_versions() {
  run_check K8S_VERSIONS="   "
  want_rc 2; want_text "K8S_VERSIONS is empty"; want_no_text "PASSED"
}
t "[schema][usage] K8S_VERSIONS only blanks -> exit 2 'K8S_VERSIONS is empty', never PASSED" \
  "K8S_VERSIONS='   ' ci/scripts/validate-schemas.sh" test_blank_versions

# Situation: someone passes an option, expecting it to work like check-snapshots.sh.
# Expect:    exit 2 explaining settings are environment variables.
test_unknown_argument() {
  OUT=$("$CHECK" --update 2>&1); RC=$?
  want_rc 2; want_text "unknown argument '--update'"; want_text "environment variables"
}
t "[schema][usage] argument --update -> exit 2 'unknown argument', settings are environment variables" \
  "ci/scripts/validate-schemas.sh --update" test_unknown_argument

# Situation: script started from a sub-folder.
# Expect:    exit 2 "run from the repo root".
test_wrong_folder() {
  cd ci || return; OUT=$(scripts/validate-schemas.sh 2>&1); RC=$?; cd ..
  want_rc 2; want_text "run from the repo root"
}
t "[schema][usage] started from ci/ instead of repo root -> exit 2 'run from the repo root'" \
  "cd ci && scripts/validate-schemas.sh" test_wrong_folder

# Situation: someone adds a known bug without a Jira ticket field.
# Expect:    exit 2 naming the missing field – every exception needs an owner and a ticket.
test_known_entry_missing_field() {
  local n; n=$(grep -n -m1 -F '  jira: none yet' ci/schemas/known-failures.yaml | cut -d: -f1); sed -i "${n}d" ci/schemas/known-failures.yaml
  run_check K8S_VERSIONS=1.33.0
  want_rc 2; want_text "entry 1 has no 'jira'"
}
t "[schema][known-bug] known-failures entry without 'jira' -> exit 2 naming the missing field" \
  "delete the first 'jira:' line in ci/schemas/known-failures.yaml, run the check" test_known_entry_missing_field

# Situation: review date typed as 31-12-2026.
# Expect:    exit 2 – a wrong date format would make the review warning never fire.
test_known_entry_bad_date() {
  replace_first ci/schemas/known-failures.yaml 'review_by: "2026-12-31"' 'review_by: "31-12-2026"'
  run_check K8S_VERSIONS=1.33.0
  want_rc 2; want_text "review_by '31-12-2026' must be YYYY-MM-DD"
}
t "[schema][known-bug] review_by '31-12-2026' -> exit 2 'must be YYYY-MM-DD'" \
  "set review_by: \"31-12-2026\" in ci/schemas/known-failures.yaml, run the check" test_known_entry_bad_date

# Situation: known-failures.yaml deleted or broken.
# Expect:    exit 2 – never PASSED and never "all known bugs hidden".
test_known_file_missing() {
  rm ci/schemas/known-failures.yaml
  run_check K8S_VERSIONS=1.33.0
  want_rc 2; want_text "known-failures.yaml not found"
}
t "[schema][known-bug] known-failures.yaml deleted -> exit 2 'not found'" \
  "rm ci/schemas/known-failures.yaml, run the check" test_known_file_missing

test_known_file_invalid() {
  printf 'known: [\n' > ci/schemas/known-failures.yaml
  run_check K8S_VERSIONS=1.33.0
  want_rc 2; want_text "is not valid YAML"; want_no_text "PASSED"
}
t "[schema][known-bug] known-failures.yaml invalid YAML -> exit 2 'is not valid YAML'" \
  "echo 'known: [' > ci/schemas/known-failures.yaml, run the check" test_known_file_invalid

# Situation: the pinned OpenShift schema file is deleted.
# Expect:    OpenShift profiles FAIL (no schema) – the check must not quietly skip them.
test_pinned_schema_missing() {
  rm ci/schemas/securitycontextconstraints_security.openshift.io_v1.json
  # shellcheck disable=SC2086
  run_check $NOINTERNET K8S_VERSIONS=1.33.0
  want_rc 1; want_text "FAIL  k8sosquery/openshift"; want_text "FAIL  kubequery/openshift"
  want_text "SecurityContextConstraints uptycs-osquery-privileged failed validation"; want_no_text "PASSED"
}
t "[schema] pinned OpenShift SCC schema deleted -> both OpenShift profiles FAIL (SCC cannot be validated)" \
  "rm ci/schemas/securitycontextconstraints_*.json, run the check" test_pinned_schema_missing

# ================================================================= SUMMARY ===
echo
echo "Schema check tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
