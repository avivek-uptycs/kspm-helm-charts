#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/check-catalog.sh (D1 – feature catalog)
#
# The "customer" is whoever keeps the catalog (us now, the PR pipeline later): when a PR is merged
# without being catalogued, a test is renamed or deleted, or the catalog has a typo, the check must
# go red and say exactly which line to fix. A feature nobody tests must be listed as a gap, never hidden.
#
# Every test copies the repo to a temp folder WITHOUT .git and builds a fake "main" there: one empty
# commit per real commit subject of origin/main (so the PR list is the real one, offline). Then it makes
# ONE change and runs the check. Your working copy and your git history are never touched.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/check-catalog_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... check-catalog_test.sh "renamed"
#
# Each test: Situation = what happened, Expect = what the check must do + why, Repro = by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/check-catalog.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
CHECK="ci/scripts/check-catalog.sh"
CAT=ci/features/catalog.yaml
G=(git -c safe.directory='*' -c user.name=ci -c user.email=ci@example.invalid)

SUBJECTS=$(mktemp)
"${G[@]}" -C "$REPO" log origin/main --reverse --format=%s > "$SUBJECTS" 2>/dev/null
[ -s "$SUBJECTS" ] || { echo "ERROR: origin/main not found in $REPO – run 'git fetch origin main' first" >&2; exit 2; }
trap 'rm -f "$SUBJECTS"' EXIT

# ---------------------------------------------------------------- helpers ---
fresh_copy() {
  WORK=$(mktemp -d)
  tar -C "$REPO" --exclude=./.git --exclude=./.debug --exclude=./ci-results -cf - . | tar -C "$WORK" -xf -
  cd "$WORK" || exit 1
  "${G[@]}" init -q -b main . && while IFS= read -r s; do "${G[@]}" commit -q --allow-empty -m "$s"; done < "$SUBJECTS"
}
merge_pr() { "${G[@]}" commit -q --allow-empty -m "$1"; }       # pretend a PR was merged to main
run_check() { OUT=$(env MAIN_REF=main "$@" "$REPO/$CHECK" 2>&1); RC=$?; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - message should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - message must NOT contain: $1"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }
edit()         { yq -i "$1" "$CAT" || fail_if "test setup: yq '$1' failed"; }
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

# Situation: catalog as committed, main as it is today.
# Expect:    PASSED, all 4 checks ok, every one of the real PRs counted, coverage table + gaps shown.
test_real_catalog() {
  run_check
  want_rc 0; want_text "PASSED: catalog is complete"
  want_text "ok    catalog has"; want_text "ok    every tests: entry"; want_text "ok    every profiles: entry"
  want_text "ok    every PR merged to main is in the catalog"
  want_text "Coverage by feature"; want_text "Known gaps"
  want_text "k8sosquery.protect-inspector"; want_no_text "FAIL"
}
t "[catalog] catalog as committed -> PASSED, every PR on main listed, coverage table and gaps shown" \
  "MAIN_REF=origin/main ci/scripts/check-catalog.sh" test_real_catalog

# Situation: Jenkins asks for a JUnit report.
# Expect:    valid XML; 4 checks + one coverage case per feature; features nobody tests are SKIPPED
#            (visible on the Test Result page), not passed. Since D2 every real feature is tested, so the
#            test empties kubequery.compliance-rules (tests + profiles) to create an untested one.
test_junit() {
  edit '(.features[] | select(.id == "kubequery.compliance-rules") | (.tests, .profiles)) = []'
  run_check JUNIT_FILE=out/junit-catalog.xml
  want_rc 0
  [ -f out/junit-catalog.xml ] || { fail_if "out/junit-catalog.xml not written"; return; }
  valid_xml out/junit-catalog.xml
  local nfeat ncase nskip
  nfeat=$(yq '.features | length' "$CAT")
  ncase=$(grep -c '<testcase' out/junit-catalog.xml)
  [ "$ncase" = $((nfeat + 4)) ] || fail_if "expected $((nfeat + 4)) test cases (4 checks + $nfeat features), got $ncase"
  nskip=$(grep -c '<skipped' out/junit-catalog.xml)
  [ "$nskip" = "$(grep -c 'NONE' <<<"$OUT")" ] || fail_if "skipped cases ($nskip) differ from features with coverage NONE"
  [ "$nskip" = 1 ] || fail_if "expected exactly 1 skipped case (the emptied feature), got $nskip"
  grep -q 'name="kubequery.compliance-rules"><skipped' out/junit-catalog.xml || fail_if "kubequery.compliance-rules (no tests) not reported as skipped"
}
t "[catalog][junit] JUNIT_FILE set -> valid XML, 4 checks + 1 case per feature, untested features skipped" \
  "JUNIT_FILE=out/junit-catalog.xml ci/scripts/check-catalog.sh" test_junit

# Situation: a new PR was merged and the catalog was updated in the same change.
# Expect:    PASSED – adding the PR to an existing feature is enough.
test_new_pr_catalogued() {
  merge_pr "feat(k8sosquery): something new (#99)"
  edit '(.features[] | select(.id == "k8sosquery.daemonset") | .prs) += [99]'
  run_check
  want_rc 0; want_text "PASSED"
}
t "[catalog] new PR #99 merged and added to a feature -> PASSED" \
  "add 99 to prs: of a feature, then ci/scripts/check-catalog.sh" test_new_pr_catalogued

# Situation: a PR that changes no chart behaviour (docs, CI).
# Expect:    PASSED when it is in not_features with a reason.
test_not_feature() {
  merge_pr "docs: fix typo (#98)"
  edit '.not_features += [{"pr": 98, "reason": "docs only"}]'
  run_check
  want_rc 0
}
t "[catalog] docs-only PR #98 listed in not_features -> PASSED" \
  "add {pr: 98, reason: ...} to not_features" test_not_feature

# ================================================================ NEGATIVE ===

# Situation: a PR was squash-merged ("... (#99)") and nobody added it to the catalog.
# Expect:    FAIL naming PR 99 – otherwise its feature would never get tests (D6 relies on this).
test_squash_pr_missing() {
  merge_pr "feat(kubequery): new flag (#99)"
  run_check
  want_rc 1; want_text "missing from the catalog: 99"; want_text "fix: add each PR"
}
t "[catalog] squash-merged PR (#99) not in catalog -> FAIL naming PR 99" \
  "git commit --allow-empty -m 'x (#99)' on a test main, MAIN_REF=<it> ci/scripts/check-catalog.sh" test_squash_pr_missing

# Situation: PR merged with GitHub's merge button ("Merge pull request #97 from ...").
# Expect:    FAIL naming PR 97.
test_merge_pr_missing() {
  merge_pr "Merge pull request #97 from someone/branch"
  run_check
  want_rc 1; want_text "missing from the catalog: 97"
}
t "[catalog] merge-button PR #97 not in catalog -> FAIL naming PR 97" \
  "git commit --allow-empty -m 'Merge pull request #97 from x/y'" test_merge_pr_missing

# Situation: someone deletes an existing PR from not_features.
# Expect:    FAIL naming it – the check uses the real PR list, not the catalog's own list.
test_not_feature_removed() {
  edit 'del(.not_features[] | select(.pr == 51))'
  run_check
  want_rc 1; want_text "missing from the catalog: 51"
}
t "[catalog] PR #51 removed from not_features -> FAIL naming PR 51" \
  "delete the pr: 51 line, run the check" test_not_feature_removed

# Situation: typo in a PR number (640 instead of 64).
# Expect:    FAIL "not on main: 640" – and 64 is reported missing too.
test_pr_typo() {
  edit '(.features[] | select(.id == "k8sosquery.protect-inspector") | .prs) = [640]'
  run_check
  want_rc 1; want_text "not on main: 640"; want_text "missing from the catalog: 64"
}
t "[catalog] PR number typo 640 -> FAIL 'not on main: 640' and '64 missing'" \
  "change prs: [64] to [640]" test_pr_typo

# Situation: a unit test was renamed and no longer contains the catalog's match text.
# Expect:    FAIL naming the feature, file and text – a feature must never lose its tests silently.
test_test_renamed() {
  sed -i 's/\[command\]/[cmd]/g' charts/k8sosquery/tests/daemonset_test.yaml
  run_check
  want_rc 1; want_text "k8sosquery.command-args: no test in charts/k8sosquery/tests/daemonset_test.yaml has '[command]'"
}
t "[catalog] test renamed [command] -> [cmd] -> FAIL naming feature, file and text" \
  "rename a test, run the check" test_test_renamed

# Situation: a whole test file was deleted.
# Expect:    FAIL "does not exist" for every feature that pointed to it.
test_test_file_deleted() {
  rm charts/kubequery/tests/notes_test.yaml
  run_check
  want_rc 1; want_text "kubequery.notes: test file charts/kubequery/tests/notes_test.yaml does not exist"
  want_text "kubequery.cluster-name: test file charts/kubequery/tests/notes_test.yaml does not exist"
}
t "[catalog] notes_test.yaml deleted -> FAIL for every feature using it" \
  "rm charts/kubequery/tests/notes_test.yaml" test_test_file_deleted

# Situation: match text looks like a pattern (".*").
# Expect:    taken literally, so it matches nothing -> FAIL (a pattern must never match every test).
test_match_is_literal() {
  edit '(.features[] | select(.id == "kubequery.image") | .tests[0].match) = ".*"'
  run_check
  want_rc 1; want_text "kubequery.image: no test in"
}
t "[catalog] match '.*' -> taken literally, matches nothing -> FAIL" \
  "set match: \".*\"" test_match_is_literal

# Situation: profile name typo.
# Expect:    FAIL naming the feature and the profile.
test_profile_typo() {
  edit '(.features[] | select(.id == "k8sosquery.gke") | .profiles) = ["gke-standard"]'
  run_check
  want_rc 1; want_text "k8sosquery.gke: profile 'gke-standard' does not exist for k8sosquery"
}
t "[catalog] profile typo gke-standard -> FAIL naming feature and profile" \
  "set profiles: [gke-standard]" test_profile_typo

# Situation: profile of the OTHER chart.
# Expect:    FAIL – profiles are per chart.
test_profile_other_chart() {
  edit '(.features[] | select(.id == "k8sosquery.gke") | .profiles) = ["agentless"]'
  run_check
  want_rc 1; want_text "profile 'agentless' does not exist for k8sosquery"
}
t "[catalog] kubequery profile on a k8sosquery feature -> FAIL" \
  "set profiles: [agentless] on a k8sosquery feature" test_profile_other_chart

# Situation: the same id twice (copy-paste).
# Expect:    FAIL naming the id.
test_duplicate_id() {
  edit '(.features[] | select(.id == "kubequery.image") | .id) = "kubequery.probes"'
  run_check
  want_rc 1; want_text "duplicate feature ids: kubequery.probes"
}
t "[catalog] duplicate id kubequery.probes -> FAIL" "copy a feature without changing its id" test_duplicate_id

# Situation: a feature without the gaps field.
# Expect:    FAIL naming the feature and listing the required fields.
test_missing_field() {
  edit 'del(.features[] | select(.id == "kubequery.rbac") | .gaps)'
  run_check
  want_rc 1; want_text "features with missing fields: kubequery.rbac"; want_text "use [] when empty"
}
t "[catalog] feature without gaps: -> FAIL naming it" "delete gaps: of a feature" test_missing_field

# Situation: chart name typo.
# Expect:    FAIL "unknown chart".
test_bad_chart() {
  edit '(.features[] | select(.id == "kubequery.rbac") | .chart) = "kube-query"'
  run_check
  want_rc 1; want_text "unknown chart in: kubequery.rbac"
}
t "[catalog] chart kube-query -> FAIL 'unknown chart'" "set chart: kube-query" test_bad_chart

# Situation: id with capitals / not starting with its chart.
# Expect:    FAIL naming the ids.
test_bad_id() {
  edit '(.features[] | select(.id == "kubequery.rbac") | .id) = "kubequery.RBAC"'
  edit '(.features[] | select(.id == "kubequery.irsa") | .id) = "k8sosquery.irsa"'
  run_check
  want_rc 1; want_text "id must be <chart>.<lower-case-name>:"
  grep -qF "kubequery.RBAC" <<<"$(grep -E '^FAIL  id must be' <<<"$OUT")" || fail_if "kubequery.RBAC not named"
  grep -qF "k8sosquery.irsa" <<<"$(grep -E '^FAIL  id must be' <<<"$OUT")" || fail_if "k8sosquery.irsa not named"
}
t "[catalog] ids kubequery.RBAC and k8sosquery.irsa (wrong chart) -> FAIL naming both" \
  "set id: kubequery.RBAC" test_bad_id

# Situation: catalog is broken YAML.
# Expect:    FAIL at once with a clear message (no confusing follow-up errors), JUnit report still written.
test_broken_yaml() {
  echo "features: [ {id: x" > "$CAT"
  run_check JUNIT_FILE=out/j.xml
  want_rc 1; want_text "catalog is not valid YAML or has no features"
  [ -f out/j.xml ] && valid_xml out/j.xml || fail_if "no JUnit report for a broken catalog"
}
t "[catalog] broken YAML -> FAIL 'not valid YAML', JUnit report still written" \
  "break the YAML, run the check" test_broken_yaml

# Situation: catalog with no features.
# Expect:    FAIL – an empty catalog must never pass.
test_empty() {
  echo "features: []" > "$CAT"
  run_check
  want_rc 1; want_text "has no features"
}
t "[catalog] empty features list -> FAIL" "echo 'features: []' > ci/features/catalog.yaml" test_empty

# Situation: MAIN_REF does not exist (e.g. Jenkins clone without main).
# Expect:    FAIL with how to fix – never silently skip the PR check.
test_main_missing() {
  run_check MAIN_REF=nosuch/main
  want_rc 1; want_text "branch nosuch/main not found"; want_text "set MAIN_REF"
}
t "[catalog] MAIN_REF nosuch/main -> FAIL with fix hint (PR check never skipped)" \
  "MAIN_REF=nosuch/main ci/scripts/check-catalog.sh" test_main_missing

# ==================================================================== EDGE ===

# Situation: a feature is only tested by a known-bug test (skipped until fixed) and shown in a profile.
# Expect:    coverage "snapshot only" – skipped tests check nothing, so they must not count.
test_known_bug_not_counted() {
  edit '(.features[] | select(.id == "kubequery.go-memory") | .tests) = [{"file": "known_bugs_test.yaml", "match": "GOMEMLIMIT"}]'
  run_check
  want_rc 0
  grep -qE '^  kubequery.go-memory +snapshot only' <<<"$OUT" || fail_if "kubequery.go-memory should be 'snapshot only'"
}
t "[catalog][edge] feature tested only by a skipped known-bug test -> coverage 'snapshot only'" \
  "leave only the known_bugs_test.yaml entry in tests:" test_known_bug_not_counted

# Situation: a feature with no tests and no profile (test empties kubequery.compliance-rules).
# Expect:    coverage NONE, listed in the summary count, but the run still passes (it is a report).
test_none_is_report() {
  edit '(.features[] | select(.id == "kubequery.compliance-rules") | (.tests, .profiles)) = []'
  run_check
  want_rc 0
  grep -qE '^  kubequery.compliance-rules +NONE' <<<"$OUT" || fail_if "kubequery.compliance-rules should be NONE"
  want_text "1 none"
}
t "[catalog][edge] feature with no tests/profiles -> coverage NONE in report, run still PASSED" \
  "set tests: [] and profiles: [] for kubequery.compliance-rules, then ci/scripts/check-catalog.sh | grep NONE" test_none_is_report

# Situation: counting – one match text used by several tests.
# Expect:    every matching test counted, summed over ALL tests: entries of the feature
#            (protect-inspector: the [protect] tests + the generated [gen pr-64] tests).
test_counts() {
  run_check
  local want=0 f m n
  while IFS=$'\t' read -r f m; do
    n=$(grep -E '^\s*- it: ' "charts/k8sosquery/tests/$f" | grep -cF -- "$m"); want=$((want + n))
  done < <(yq -r '.features[] | select(.id == "k8sosquery.protect-inspector") | .tests[] | [.file, .match] | join("\t")' ci/features/catalog.yaml)
  [ "$want" -gt 19 ] || fail_if "expected more than 19 matching tests (19 [protect] + 2 [gen pr-64]), counted $want"
  grep -qE "^  k8sosquery.protect-inspector +unit \($want tests\)" <<<"$OUT" || fail_if "protect-inspector should show unit ($want tests)"
}
t "[catalog][edge] match '[protect]' -> every matching test counted" \
  "grep -c '\\[protect\\]' charts/k8sosquery/tests/protect_inspector_test.yaml" test_counts

# Situation: a commit mentions a PR in the middle of its subject ("revert (#12) part").
# Expect:    only "(#N)" at the END or "Merge pull request #N" count as merged PRs.
test_pr_in_middle_ignored() {
  merge_pr "chore: follow-up to (#96) cleanup"
  run_check
  want_rc 0; want_no_text "96"
}
t "[catalog][edge] '(#96)' in the middle of a subject -> not counted as a merged PR" \
  "git commit --allow-empty -m 'x (#96) y'" test_pr_in_middle_ignored

# Situation: wrong usage.
# Expect:    exit 2 with usage text (setup error, not a catalog failure).
test_usage() {
  run_check; true
  OUT=$("$REPO/$CHECK" extra 2>&1); RC=$?
  want_rc 2; want_text "Usage:"
  OUT=$(CATALOG=nope.yaml "$REPO/$CHECK" 2>&1); RC=$?
  want_rc 2; want_text "catalog nope.yaml not found"
  OUT=$(cd /tmp && "$REPO/$CHECK" 2>&1); RC=$?
  want_rc 2; want_text "run from the repo root"
}
t "[catalog][usage] extra argument / missing catalog / wrong folder -> exit 2 with message" \
  "ci/scripts/check-catalog.sh extra" test_usage

# ================================================================= SUMMARY ===
echo
echo "Catalog check tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
