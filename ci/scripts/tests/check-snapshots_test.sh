#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/check-snapshots.sh (Step 5 – snapshots)
#
# The "customer" of this check is a developer opening a chart PR, and behind them the end customer
# whose install would change. Every test copies the repo to a temp folder, makes ONE change a
# developer could make, runs the check there and verifies the exit code and the message.
# Your working copy is never touched.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/check-snapshots_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... check-snapshots_test.sh "typo"
#
# Each test: Situation = what the developer did, Expect = what the check must do + why,
#            Repro = how to see it yourself by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/check-snapshots.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
CHECK="ci/scripts/check-snapshots.sh"
NPROF=$(yq '[.[].profiles | length] | .[0] + .[1]' ci/values-profiles/profiles.yaml)   # number of profiles

# ---------------------------------------------------------------- helpers ---
fresh_copy() {   # new temp copy of the repo (without .git), cd into it
  WORK=$(mktemp -d)
  tar -C "$REPO" --exclude=./.git --exclude=./.debug -cf - . | tar -C "$WORK" -xf -
  cd "$WORK" || exit 1
}
run_check() { OUT=$("$CHECK" "$@" 2>&1); RC=$?; }
want_rc()        { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_rc_not()    { [ "$RC" != "$1" ] || ERR+="  - exit code: expected anything but $1, got $RC"$'\n'; }
want_text()      { grep -qF -- "$1" <<<"$OUT" || ERR+="  - message should contain: $1"$'\n'; }
want_no_text()   { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - message must NOT contain: $1"$'\n'; }
fail_if()        { ERR+="  - $1"$'\n'; }
# replace_first <file> <old> <new> – change only the first matching line (works with busybox sed)
replace_first()  { local n; n=$(grep -n -m1 -F -- "$2" "$1" | cut -d: -f1)
                   [ -n "$n" ] || { fail_if "test setup: '$2' not found in $1"; return 1; }
                   sed -i "${n}s|$2|$3|" "$1"; }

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

# Situation: PR does not touch the charts (e.g. only docs changed).
# Expect:    check passes for every profile – no false alarms that teach people to ignore it.
test_no_change() {
  run_check
  want_rc 0; want_text "PASSED: $NPROF profiles"; want_no_text "FAIL"
}
t "[snapshot] PR changes nothing in the charts -> PASSES for every profile in profiles.yaml" \
  "ci/scripts/check-snapshots.sh" test_no_change

# Situation: the same chart is rendered twice (kubequery makes a new random webhook cert each time).
# Expect:    both renders identical after masking – otherwise every PR would fail at random.
test_deterministic() {
  ci/scripts/render-profiles.sh r1 >/dev/null 2>&1; ci/scripts/render-profiles.sh r2 >/dev/null 2>&1
  OUT=$(diff -r r1 r2); RC=$?
  [ "$RC" = 0 ] || fail_if "two renders differ – some output is random and not masked"
  grep -q "MASKED: random cert" r1/kubequery/default.yaml || fail_if "webhook cert marker missing in kubequery/default"
}
t "[snapshot] same chart rendered twice -> identical output (random webhook cert masked)" \
  "ci/scripts/render-profiles.sh /tmp/a; ci/scripts/render-profiles.sh /tmp/b; diff -r /tmp/a /tmp/b" test_deterministic

# Situation: snapshots are committed to the repo and readable by everyone.
# Expect:    no private key or certificate inside them (the masked webhook cert must stay masked).
test_no_keys_committed() {
  OUT=$(grep -rlE 'PRIVATE KEY|LS0tLS1CRUdJTi' charts/*/tests/snapshots); RC=$?
  [ "$RC" = 1 ] || fail_if "certificate/private key found in snapshot files: $OUT"
}
t "[snapshot][security] snapshot files -> contain no private key or certificate" \
  "grep -rlE 'PRIVATE KEY|LS0tLS1CRUdJTi' charts/*/tests/snapshots   (must print nothing)" test_no_keys_committed

# Situation: developer only adds a comment to values.yaml.
# Expect:    passes – the rendered output is the same, nothing changes for customers.
test_comment_only() {
  sed -i '1s/^/# just a comment\n/' charts/k8sosquery/values.yaml
  run_check
  want_rc 0; want_text "PASSED"
}
t "[snapshot] only a comment added to k8sosquery values.yaml -> PASSES (output unchanged)" \
  "add a comment line to charts/k8sosquery/values.yaml, run ci/scripts/check-snapshots.sh" test_comment_only

# Situation: developer changes the chart ON PURPOSE and runs --update.
# Expect:    only the affected chart's snapshots change, kubequery snapshots untouched, check passes after.
test_update_intended() {
  cp -r charts/kubequery/tests/snapshots kq_before
  replace_first charts/k8sosquery/values.yaml 'memory: 500Mi' 'memory: 600Mi'
  run_check --update; want_rc 0
  diff -r kq_before charts/kubequery/tests/snapshots >/dev/null || fail_if "--update changed kubequery snapshots although only k8sosquery changed"
  grep -q "memory: 600Mi" charts/k8sosquery/tests/snapshots/default.yaml || fail_if "k8sosquery snapshot not updated to 600Mi"
  run_check; want_rc 0; want_text "PASSED"
}
t "[snapshot] intended change + --update -> only that chart's snapshots rewritten, then PASSES" \
  "change charts/k8sosquery/values.yaml, run ci/scripts/check-snapshots.sh --update, git diff charts/*/tests/snapshots, run the check again" test_update_intended

# Situation: developer runs --update although nothing changed.
# Expect:    snapshot files stay byte-for-byte the same (no noise in the PR).
test_update_noop() {
  cp -r charts k8s_before
  run_check --update; want_rc 0
  diff -r k8s_before/k8sosquery/tests/snapshots charts/k8sosquery/tests/snapshots >/dev/null \
    && diff -r k8s_before/kubequery/tests/snapshots charts/kubequery/tests/snapshots >/dev/null \
    || fail_if "--update without chart change modified snapshot files"
}
t "[snapshot] --update with no chart change -> snapshot files unchanged" \
  "ci/scripts/check-snapshots.sh --update; git status charts/*/tests/snapshots   (must show nothing)" test_update_noop

# ================================================================ NEGATIVE ===

# Situation: developer changes a default value by mistake (k8sosquery memory limit 500Mi -> 600Mi).
# Expect:    fails and names resource + field + old/new value, so the reviewer sees the customer impact.
test_default_value_change() {
  replace_first charts/k8sosquery/values.yaml 'memory: 500Mi' 'memory: 600Mi'
  run_check
  want_rc 1
  want_text "FAIL  k8sosquery/default"
  want_text "spec.template.spec.containers.uptycs-osquery.resources.limits.memory"
  want_text "apps/v1/DaemonSet/uptycs/uptycs-osquery"
  want_text "- 500Mi"; want_text "+ 600Mi"
}
t "[snapshot] k8sosquery memory limit changed 500Mi->600Mi -> FAILS naming DaemonSet uptycs-osquery, field and old/new value" \
  "in charts/k8sosquery/values.yaml change the first 'memory: 500Mi' to 600Mi, run ci/scripts/check-snapshots.sh" test_default_value_change

# Situation: same mistake – affects several k8sosquery profiles but no kubequery profile.
# Expect:    EVERY affected profile is listed (not only the first) and kubequery stays "ok".
test_all_failures_listed() {
  replace_first charts/k8sosquery/values.yaml 'memory: 500Mi' 'memory: 600Mi'
  run_check
  n=$(grep -c '^FAIL  k8sosquery/' <<<"$OUT")
  [ "$n" -ge 2 ] || fail_if "expected several k8sosquery profiles to fail, got $n"
  want_no_text "FAIL  kubequery/"; want_text "ok    kubequery/default"
}
t "[snapshot] one k8sosquery change -> ALL affected k8sosquery profiles listed, kubequery still ok" \
  "same as the memory test; count the FAIL lines" test_all_failures_listed

# Situation: template change accidentally drops a resource (kubequery ServiceAccount).
# Expect:    fails with "document removed" and the resource id – customers would lose the SA and RBAC.
test_resource_removed() {
  : > charts/kubequery/templates/serviceaccount.yaml
  run_check
  want_rc 1; want_text "one document removed"; want_text "v1/ServiceAccount/kubequery/kubequery-sa"
}
t "[snapshot] kubequery ServiceAccount template emptied -> FAILS 'one document removed' v1/ServiceAccount/kubequery/kubequery-sa" \
  "empty charts/kubequery/templates/serviceaccount.yaml, run ci/scripts/check-snapshots.sh" test_resource_removed

# Situation: developer adds a new resource to the chart.
# Expect:    fails with "document added" – a new object in every customer cluster must be reviewed.
test_resource_added() {
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: brand-new\n  namespace: {{ .Release.Namespace }}\ndata:\n  a: "1"\n' \
    > charts/kubequery/templates/new-cm.yaml
  run_check
  want_rc 1; want_text "one document added"; want_text "v1/ConfigMap/kubequery/brand-new"
}
t "[snapshot] new ConfigMap template added to kubequery -> FAILS 'one document added' v1/ConfigMap/kubequery/brand-new" \
  "create charts/kubequery/templates/new-cm.yaml with a ConfigMap, run ci/scripts/check-snapshots.sh" test_resource_added

# Situation: label renamed in the kubequery Deployment (app: kubequery -> app: kq).
# Expect:    fails naming the Deployment – on upgrade Kubernetes rejects a changed selector.
test_label_renamed() {
  sed -i 's/app: kubequery/app: kq/' charts/kubequery/templates/deployment.yaml
  run_check
  want_rc 1; want_text "apps/v1/Deployment/kubequery/kubequery"; want_text "+ kq"
}
t "[snapshot] kubequery Deployment label app: kubequery -> kq -> FAILS naming Deployment kubequery/kubequery" \
  "replace 'app: kubequery' with 'app: kq' in charts/kubequery/templates/deployment.yaml, run the check" test_label_renamed

# Situation: customer profile moves to an older kubequery image (5.0.5, below 5.0.6).
# Expect:    fails showing GOMEMLIMIT/GOGC removed – proves version-gated output is covered.
test_version_gate() {
  sed -i 's|uptycs/uptycs-kubequery:9.9.9|uptycs/uptycs-kubequery:5.0.5|' ci/values-profiles/kubequery/default.yaml
  run_check
  want_rc 1; want_text "FAIL  kubequery/default"; want_text "GOMEMLIMIT"
}
t "[snapshot] kubequery profile image 9.9.9 -> 5.0.5 (below 5.0.6) -> FAILS showing GOMEMLIMIT/GOGC removed" \
  "set image_name uptycs/uptycs-kubequery:5.0.5 in ci/values-profiles/kubequery/default.yaml, run the check" test_version_gate

# Situation: developer makes a typo that breaks rendering.
# Expect:    stops with Helm's error (file:line) and the exact command to reproduce, never "PASSED".
test_template_typo() {
  sed -i '1s/^/{{ .Values.nope.nope }}\n/' charts/kubequery/templates/serviceaccount.yaml
  run_check
  want_rc 1; want_text "helm template failed for kubequery/"
  want_text "serviceaccount.yaml:1"; want_text "Repro: helm template kubequery charts/kubequery"
  want_no_text "PASSED"
}
t "[snapshot] typo in kubequery template ({{ .Values.nope.nope }}) -> FAILS with Helm error file:line and Repro command" \
  "add '{{ .Values.nope.nope }}' as line 1 of charts/kubequery/templates/serviceaccount.yaml, run the check" test_template_typo

# Situation: snapshot file edited by hand instead of using --update.
# Expect:    fails – the snapshot must always equal the real chart output.
test_hand_edited_snapshot() {
  replace_first charts/k8sosquery/tests/snapshots/default.yaml 'memory: 500Mi' 'memory: 999Mi'
  run_check
  want_rc 1; want_text "FAIL  k8sosquery/default"; want_text "999Mi"
}
t "[snapshot] snapshot file edited by hand (500Mi -> 999Mi) -> FAILS" \
  "edit charts/k8sosquery/tests/snapshots/default.yaml by hand, run the check" test_hand_edited_snapshot

# ==================================================================== EDGE ===

# Situation: only the ORDER of two keys changes in a template (no behaviour change).
# Expect:    still fails (any output change needs review), with a line diff because dyff sees no
#            semantic difference – the message must never be empty.
test_key_order_only() {
  sed -i '8{h;d};9{G}' charts/kubequery/templates/clusterrolebinding.yaml   # swap roleRef apiGroup/kind
  run_check
  want_rc 1; want_text "FAIL  kubequery/default"; want_text "--- snapshot"
}
t "[snapshot] only key order changed in kubequery ClusterRoleBinding -> FAILS with a line diff (never an empty message)" \
  "swap lines 8 and 9 of charts/kubequery/templates/clusterrolebinding.yaml, run the check" test_key_order_only

# Situation: new profile added to profiles.yaml but snapshot not created.
# Expect:    fails "no snapshot yet" and says how to create it.
test_new_profile_no_snapshot() {
  cp ci/values-profiles/kubequery/agentless.yaml ci/values-profiles/kubequery/agentless2.yaml
  yq -i '.kubequery.profiles += [{"name":"agentless2","base":"values.yaml","file":"kubequery/agentless2.yaml"}]' ci/values-profiles/profiles.yaml
  run_check
  want_rc 1; want_text "FAIL  kubequery/agentless2 – no snapshot yet"; want_text "--update"
}
t "[snapshot] new profile agentless2 added without snapshot -> FAILS 'no snapshot yet' with how to create it" \
  "add a profile entry to ci/values-profiles/profiles.yaml, run the check" test_new_profile_no_snapshot

# Situation: profile removed from profiles.yaml but its snapshot left in the repo.
# Expect:    fails "no longer in profiles.yaml" – stale files would mislead reviewers.
test_stale_snapshot() {
  cp charts/kubequery/tests/snapshots/default.yaml charts/kubequery/tests/snapshots/old-profile.yaml
  run_check
  want_rc 1; want_text "FAIL  kubequery/old-profile – snapshot exists but the profile is no longer in profiles.yaml"
}
t "[snapshot] snapshot old-profile.yaml without a profile -> FAILS 'no longer in profiles.yaml'" \
  "copy any snapshot to charts/kubequery/tests/snapshots/old-profile.yaml, run the check" test_stale_snapshot

# Situation: profiles.yaml points to a values file that does not exist.
# Expect:    fails naming the missing file and the Repro command, never "PASSED".
test_missing_profile_file() {
  rm ci/values-profiles/kubequery/agentless.yaml
  run_check
  want_rc 1; want_text "agentless.yaml"; want_text "Repro:"; want_no_text "PASSED"
}
t "[snapshot] profile file kubequery/agentless.yaml deleted -> FAILS naming the missing file" \
  "delete ci/values-profiles/kubequery/agentless.yaml, run the check" test_missing_profile_file

# Situation: profiles.yaml broken (invalid YAML).
# Expect:    stops with an error – must never report PASSED on a broken setup.
test_broken_profiles_yaml() {
  printf 'k8sosquery: [\n' >> ci/values-profiles/profiles.yaml
  run_check
  want_rc_not 0; want_no_text "PASSED"
}
t "[snapshot] profiles.yaml has invalid YAML -> stops with an error, never PASSED" \
  "append 'k8sosquery: [' to ci/values-profiles/profiles.yaml, run the check" test_broken_profiles_yaml

# Situation: developer types a wrong option.
# Expect:    exit 2 with the usage line, nothing rendered or changed.
test_wrong_option() {
  run_check --fix
  want_rc 2; want_text "unknown option '--fix'"; want_text "Usage:"
}
t "[snapshot] wrong option --fix -> exit 2 with usage message" \
  "ci/scripts/check-snapshots.sh --fix" test_wrong_option

# Situation: script started from a sub-folder (e.g. inside ci/).
# Expect:    exit 2 "run from the repo root" instead of confusing helm errors.
test_wrong_folder() {
  cd ci || return; OUT=$(scripts/check-snapshots.sh 2>&1); RC=$?; cd ..
  want_rc 2; want_text "run from the repo root"
}
t "[snapshot] started from ci/ instead of repo root -> exit 2 'run from the repo root'" \
  "cd ci && scripts/check-snapshots.sh" test_wrong_folder

# ================================================================= SUMMARY ===
echo
echo "Snapshot check tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
