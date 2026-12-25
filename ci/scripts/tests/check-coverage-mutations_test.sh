#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/check-coverage.sh mutations (D5b step 3 – mutation testing of the chart templates)
#
# The "customer" is whoever reads the mutation report to decide which tests are still missing (us now, the
# Jenkins gate later). The report must be EXACT:
#   - a break no unit test notices must never show as killed (false score – this happened once: helm-unittest
#     -q reported failures on an UNCHANGED chart, so every break looked killed)
#   - a break a test does notice must never show as survived (noise nobody trusts)
#   - a break only the snapshot check shows counts as KILLED "by the snapshot check" (D5b step 4, agreed
#     2026-12-07: that check fails the run on any output change) – compared with the UNCHANGED chart's render
#   - when the measurement itself could be wrong (baseline fails, a break could not be applied, a survivor
#     fails when run again), it must STOP with exit 2 and report no score at all
#
# Most tests use a probe chart: the k8sosquery templates and tests of the COPY are replaced by one small
# template with known breaks and three tests, so the expected result of every break is known in advance
# (worked out by hand – see PROBE below). Every test works in a copy of charts/ and ci/ in a temp folder;
# your working copy is never touched.
#
# Run (from the repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.0 \
#     ci/scripts/tests/check-coverage-mutations_test.sh
# Run one test:  add a part of its name as argument, e.g.  ... check-coverage-mutations_test.sh "TIMEOUT"
#
# Each test: Situation = what happened, Expect = what the check must do + why, Repro = by hand.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/check-coverage.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
CHECK="ci/scripts/check-coverage.sh"
EXC=ci/coverage/exceptions.yaml
CH=charts/k8sosquery
MUT=ci/scripts/lib/mutate.awk
REAL_HELM=$(command -v helm)

# ---------------------------------------------------------------- helpers ---
fresh_copy() {
  WORK=$(mktemp -d)
  tar -C "$REPO" -cf - charts ci | tar -C "$WORK" -xf -
  cd "$WORK" || exit 1
}
run_check() { OUT=$(env "$@" "$WORK/$CHECK" mutations k8sosquery 2>&1); RC=$?; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_line()    { grep -qE -- "$1" <<<"$OUT" || ERR+="  - output should have a line matching: $1"$'\n'; }
want_no_line() { ! grep -qE -- "$1" <<<"$OUT" || ERR+="  - output must NOT have a line matching: $1"$'\n'; }
want_after()   { grep -qF -- "$2" <<<"$(grep -A3 -E -- "$1" <<<"$OUT" | tail -n +2)" || ERR+="  - after the line matching $1 expected: $2"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }
exceptions()   { mkdir -p ci/coverage; printf '%s\n' "$1" > "$EXC"; }

# PROBE – template lines and the expected result of each break (17 breaks):
#   1 probe: start          line-delete, value                         KILLED (test "default" checks probe)
#   2 {{- if .Values.pa }}  cond-true (a appears by default)           KILLED ("default": a must not exist)
#                           cond-false (a never appears)               KILLED ("pa on" checks a)
#   3 a: A1                 line-delete, value                         KILLED ("pa on")
#   5 checked: C1           line-delete, value                         KILLED ("default")
#   6 unchecked: U1         line-delete, value                         KILLED by the snapshot check (no test; every profile's YAML shows it)
#   7 spaced: {{ " v" | trim }}  line-delete, string " v" -> " v-mut"   KILLED ("default" checks spaced = v)
#                           pipe-drop | trim -> "spaced:  v"           KILLED by the snapshot check (formatting: YAML value is still v,
#                                                                      but the text changes and the check compares text)
#   8 {{- if .Values.rare }} cond-true (rare appears everywhere)       KILLED by the snapshot check (YAML)
#                           cond-false (rare never appears)            SURVIVED unseen (no profile sets rare)
#   9 rare: R1              line-delete, value                         SURVIVED unseen (test "rare" checks nothing about it)
#  11 comment with {{ }}    no breaks; helper probe.dead (never called): no breaks
# Score: 14 killed / 17 = 82.4% (10 by a unit test + 4 by the snapshot check: 3 YAML, 1 formatting); 3 survived.
PROBE_LINE="k8sosquery mutations: 14/17 killed (82.4%) – 17 mutants, 10 by a unit test, 4 by the snapshot check only (3 YAML, 1 formatting), 3 survived, 0 exceptions, 0 stale, 0 invalid (not scored), 0 timeout"
probe_chart() {
  rm -f "$CH"/templates/* "$CH"/tests/*_test.yaml
  exceptions "exceptions: []"   # the real charts' exceptions name lines the probe does not have (would be STALE)
  cat > "$CH/templates/zz-probe.yaml" <<'EOF'
probe: start
{{- if .Values.pa }}
a: A1
{{- end }}
checked: C1
unchecked: U1
spaced: {{ " v" | trim }}
{{- if .Values.rare }}
rare: R1
{{- end }}
{{- /* a comment {{ with braces }} is not mutated */}}
EOF
  cat > "$CH/templates/_helpers.tpl" <<'EOF'
{{- define "probe.dead" -}}
dead: {{ .Values.x | default "d" }}
{{- end }}
EOF
  cat > "$CH/tests/zz_probe_test.yaml" <<'EOF'
suite: mutation probe
templates: [templates/zz-probe.yaml]
tests:
  - it: "default"
    asserts:
      - equal: {path: probe, value: start}
      - equal: {path: checked, value: C1}
      - equal: {path: spaced, value: v}
      - notExists: {path: a}
  - it: "pa on"
    set: {pa: true}
    asserts:
      - equal: {path: a, value: A1}
  - it: "rare"
    set: {rare: true}
    asserts:
      - equal: {path: probe, value: start}
EOF
  probe_snapshots
}
# snapshots of the probe chart (the copy's own; the real ones belong to the real templates)
probe_snapshots() {
  local out; out=$(mktemp -d)
  RENDER_CHARTS=k8sosquery ci/scripts/render-profiles.sh "$out" > /dev/null || fail_if "probe profiles do not render"
  cp "$out"/k8sosquery/*.yaml "$CH/tests/snapshots/"; rm -rf "$out"
}
# fake helm first in PATH: $1 = shell code run before the real helm (sees "$@" and the chart in the cwd)
fake_helm() {
  mkdir -p "$WORK/fakebin"
  printf '#!/bin/sh\n%s\nexec %s "$@"\n' "$1" "$REAL_HELM" > "$WORK/fakebin/helm"; chmod +x "$WORK/fakebin/helm"
  export PATH="$WORK/fakebin:$PATH"
}

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""
  local oldpath=$PATH
  fresh_copy; "$fn"; cd "$REPO" || exit 1; rm -rf "$WORK"; PATH=$oldpath
  if [ -z "$ERR" ]; then
    PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name")
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output (last 25 lines):"; tail -25 <<<"$OUT" | sed 's/^/    | /'
  fi
}

# ============================================================ PROBE: EXACT ===
# Situation: the probe chart – every break's result is known in advance (see PROBE).
# Expect:    exactly that score, every survivor listed with its file:line, every killed break with what killed it
#            (the test, or the snapshot check and why), killed breaks never listed as survivors. A wrong count or
#            label = the report cannot be trusted.
test_probe_exact() {
  probe_chart
  run_check COVERAGE_VERBOSE=1
  want_rc 0
  want_text "baseline ok: every test passes and the chart renders on the unchanged copy; 17 mutants"
  want_text "$PROBE_LINE"
  want_line "killed       zz-probe\.yaml:6 line-delete: line deleted  <- snapshot check \(profile YAML changes\)$"
  want_line "killed       zz-probe\.yaml:6 value: U1 -> U1-mut  <- snapshot check \(profile YAML changes\)$"
  want_line "killed       zz-probe\.yaml:7 pipe-drop: \| trim -> \(removed\)  <- snapshot check \(only text/formatting changes\)$"
  want_line "killed       zz-probe\.yaml:8 cond-true: \.Values\.rare -> true  <- snapshot check \(profile YAML changes\)$"
  want_line "SURVIVED     zz-probe\.yaml:8  cond-false: \.Values\.rare -> false"
  want_after "SURVIVED     zz-probe\.yaml:8  cond-false" "no profile output changes – nothing notices this break"
  want_line "SURVIVED     zz-probe\.yaml:9  line-delete: line deleted"
  want_line "SURVIVED     zz-probe\.yaml:9  value: R1 -> R1-mut"
  want_after "SURVIVED     zz-probe\.yaml:9  value" "Repro: MUTATION_ONLY=zz-probe.yaml:9 ci/scripts/check-coverage.sh mutations k8sosquery"
  want_line "killed       zz-probe\.yaml:2 cond-true: \.Values\.pa -> true  <- mutation probe: default$"
  want_line "killed       zz-probe\.yaml:2 cond-false: \.Values\.pa -> false  <- mutation probe: pa on$"
  want_line "killed       zz-probe\.yaml:7 string: \" v\" -> \" v-mut\""
  want_no_line "SURVIVED     zz-probe\.yaml:(1|2|3|5|6|7) "
  want_no_line "zz-probe\.yaml:8 cond-false.*<-"   # unseen break never shown as killed
  want_no_line "_helpers\.tpl"           # dead helper: no breaks
  want_no_line "zz-probe\.yaml:11"       # comment: no breaks
  want_text "REPORT ONLY"
}
t "[mutations][probe] 17 known breaks -> 10 killed by a test + 4 by the snapshot check (3 YAML, 1 formatting), 3 survived (unseen)" \
  "replace k8sosquery templates+tests by the probe in a copy, COVERAGE_VERBOSE=1 ci/scripts/check-coverage.sh mutations k8sosquery" test_probe_exact

# Situation: the same probe run with 1 worker and with 5 workers.
# Expect:    identical results – the split over workers must not change any result.
test_workers_same_result() {
  probe_chart
  run_check MUTATION_JOBS=1 COVERAGE_VERBOSE=1; local one; one=$(grep -E '^  (killed|SURVIVED|invalid)' <<<"$OUT" | sort)
  want_text "17 mutants, 1 workers"
  run_check MUTATION_JOBS=5 COVERAGE_VERBOSE=1; local five; five=$(grep -E '^  (killed|SURVIVED|invalid)' <<<"$OUT" | sort)
  want_text "17 mutants, 5 workers"
  [ -n "$one" ] && [ "$one" = "$five" ] || fail_if "results differ between 1 and 5 workers:"$'\n'"$(diff <(echo "$one") <(echo "$five") | head -6)"
}
t "[mutations][probe] 1 worker vs 5 workers -> identical results" \
  "MUTATION_JOBS=1 vs MUTATION_JOBS=5 ci/scripts/check-coverage.sh mutations k8sosquery (probe)" test_workers_same_result

# Situation: one worker runs breaks of TWO files one after the other: first zz-a.yaml (keep: K1, checked by a
#            test, so its breaks are killed), then zz-probe.yaml:9 (no test and no profile shows it, its breaks survive).
# Expect:    zz-probe.yaml:9 still SURVIVES – every break is put back before the next one; a break left in
#            zz-a.yaml would make the next file's breaks look killed.
test_break_put_back() {
  probe_chart
  printf 'keep: K1\n' > "$CH/templates/zz-a.yaml"
  printf 'suite: keep\ntemplates: [templates/zz-a.yaml]\ntests:\n  - it: "keep"\n    asserts: [{equal: {path: keep, value: K1}}]\n' > "$CH/tests/zz_a_test.yaml"
  probe_snapshots
  run_check MUTATION_JOBS=1 MUTATION_ONLY="zz-a.yaml:1 zz-probe.yaml:9" COVERAGE_VERBOSE=1
  want_rc 0
  want_line "killed       zz-a\.yaml:1 value: K1 -> K1-mut  <- keep: keep$"
  want_line "SURVIVED     zz-probe\.yaml:9  line-delete"
  want_line "SURVIVED     zz-probe\.yaml:9  value: R1 -> R1-mut"
  want_text "2/4 killed (50.0%) – 4 mutants, 2 by a unit test, 0 by the snapshot check only (0 YAML, 0 formatting), 2 survived"
}
t "[mutations][safety] one worker, breaks in two files -> each break put back before the next (no carry-over)" \
  "add zz-a.yaml 'keep: K1' + a test, MUTATION_JOBS=1 MUTATION_ONLY='zz-a.yaml:1 zz-probe.yaml:9' ... mutations k8sosquery" test_break_put_back

# ========================================================= CHANGED LINES ===
# the copy as a git repo with the probe committed: the "main" a chart branch is compared with
git_base() {
  git init -q . && git add -A charts ci && git -c user.name=t -c user.email=t@t commit -qm base || fail_if "git setup failed"
}

# Situation: MUTATION_BASE=HEAD; the "branch" changed probe lines 6 (U1 -> U2) and 9 (R1 -> R2) and removed the
#            comment line 11.
# Expect:    only the 4 breaks of lines 6 and 9 run; the removed line is counted, not broken. The snapshot
#            comparison uses the CHANGED chart's own render: line 6's breaks change the YAML -> killed by the snapshot
#            check; line 9's change no profile output -> SURVIVED (comparing with the old saved snapshots would call
#            them killed, because the branch change itself already differs – a false kill).
test_changed_lines() {
  probe_chart; git_base
  sed -i 's/^unchecked: U1$/unchecked: U2/; s/^rare: R1$/rare: R2/; /a comment/d' "$CH/templates/zz-probe.yaml"
  run_check MUTATION_BASE=HEAD COVERAGE_VERBOSE=1
  want_rc 0
  want_text "changed vs HEAD: 2 template lines added/changed in 1 files (1 removed – nothing to break there); 4 breaks on them"
  want_text "k8sosquery mutations: 2/4 killed (50.0%) – 4 mutants, 0 by a unit test, 2 by the snapshot check only (2 YAML, 0 formatting), 2 survived"
  want_line "killed       zz-probe\\.yaml:6 value: U2 -> U2-mut  <- snapshot check \\(profile YAML changes\\)$"
  want_line "SURVIVED     zz-probe\\.yaml:9  line-delete"
  want_line "SURVIVED     zz-probe\\.yaml:9  value: R2 -> R2-mut"
  want_no_line "zz-probe\\.yaml:(1|2|3|5|7|8) "
}
t "[mutations][changed] MUTATION_BASE=HEAD, two lines changed + one removed -> only their 4 breaks, labels vs the changed chart" \
  "git commit the probe copy, change line 6, MUTATION_BASE=HEAD ... mutations k8sosquery" test_changed_lines

# Situation: the branch changed one line in the MIDDLE of the 2nd document of a per-object file
#            (compliance_rule_default_config.yaml), and added a new template file git does not track yet (what
#            use-chart-branch.sh leaves in the Jenkins workspace – git diff alone does not show it).
# Expect:    the 2nd document's doc-delete runs (it spans the changed line); its kind/name breaks do not (their
#            lines did not change); every break of the new file runs (all its lines are new).
test_changed_span_and_new_file() {
  probe_chart
  printf 'kind: R\nmetadata:\n  name: one\nspec: a\n---\nkind: R\nmetadata:\n  name: two\nspec: b\nextra: x\n' \
    > "$CH/templates/compliance_rule_default_config.yaml"
  git_base
  sed -i 's/^spec: b$/spec: B/' "$CH/templates/compliance_rule_default_config.yaml"
  printf 'newkey: N1\n' > "$CH/templates/zz-new.yaml"
  run_check MUTATION_BASE=HEAD COVERAGE_VERBOSE=1
  want_rc 0
  want_text "changed vs HEAD: 2 template lines added/changed in 2 files (0 removed – nothing to break there); 3 breaks on them"
  want_line "compliance_rule_default_config\.yaml:6 +doc-delete"
  want_no_line "compliance_rule_default_config\.yaml:(1|3|6|8)  value"
  want_line "zz-new\.yaml:1 +line-delete"
  want_line "zz-new\.yaml:1 +value: N1 -> N1-mut"
}
t "[mutations][changed] change inside a document -> its doc-delete runs; new file -> all its breaks run" \
  "per-object file with 2 documents + new file, MUTATION_BASE=HEAD ... mutations k8sosquery" test_changed_span_and_new_file

# Situation: MUTATION_BASE=HEAD and nothing in the templates changed (only a test file did).
# Expect:    "nothing to measure", exit 0, no baseline run, no score – a branch that changes no template has
#            nothing for mutation testing to check.
test_changed_nothing() {
  probe_chart; git_base
  echo "# comment" >> "$CH/tests/zz_probe_test.yaml"
  run_check MUTATION_BASE=HEAD
  want_rc 0
  want_text "changed vs HEAD: 0 template lines added/changed in 0 files (0 removed – nothing to break there); 0 breaks on them"
  want_text "k8sosquery mutations: nothing to measure – no break on a line changed vs HEAD"
  want_no_text "baseline ok"
}
t "[mutations][changed] no template line changed -> 'nothing to measure', exit 0" \
  "MUTATION_BASE=HEAD with unchanged templates ... mutations k8sosquery" test_changed_nothing

# Situation: MUTATION_BASE names no commit; MUTATION_ONLY and MUTATION_BASE both set.
# Expect:    exit 2 with the reason, no score – never silently measure everything or nothing.
test_changed_bad_input() {
  probe_chart; git_base
  run_check MUTATION_BASE=refs/nope
  want_rc 2; want_text "MUTATION_BASE 'refs/nope' is not a commit in this repo"; want_text "NOT MEASURED (see the error above)"
  run_check MUTATION_BASE=HEAD MUTATION_ONLY=zz-probe.yaml:6
  want_rc 2; want_text "set MUTATION_ONLY or MUTATION_BASE, not both"
}
t "[mutations][changed] unknown base / both MUTATION_ONLY and MUTATION_BASE -> exit 2" \
  "MUTATION_BASE=refs/nope ... mutations k8sosquery" test_changed_bad_input

# Situation: MUTATION_ONLY names two probe lines.
# Expect:    only the breaks on those lines run (repro of one survivor in seconds), no stale check.
test_only_lines() {
  probe_chart
  run_check MUTATION_ONLY="zz-probe.yaml:6 zz-probe.yaml:2" COVERAGE_VERBOSE=1
  want_rc 0
  want_text "k8sosquery mutations: 4/4 killed (100.0%) – 4 mutants, 2 by a unit test, 2 by the snapshot check only (2 YAML, 0 formatting), 0 survived"
  want_no_line "zz-probe\.yaml:(1|3|5|7|8|9) "
}
t "[mutations][only] MUTATION_ONLY='zz-probe.yaml:6 zz-probe.yaml:2' -> only those 4 breaks" \
  "MUTATION_ONLY='zz-probe.yaml:6 zz-probe.yaml:2' ci/scripts/check-coverage.sh mutations k8sosquery (probe)" test_only_lines

# Situation: a break makes the chart fail to render with default values (deleting the line "  b]" leaves
#            an unclosed flow list "list: [a," -> invalid YAML); a test renders that template.
# Expect:    INVALID, not KILLED and not in the score – every test fails on it, so it proves nothing.
test_invalid_not_scored() {
  probe_chart
  printf 'list: [a,\n  b]\n' > "$CH/templates/zz-invalid.yaml"
  printf 'suite: invalid probe\ntemplates: [templates/zz-invalid.yaml]\ntests:\n  - it: "list"\n    asserts: [{lengthEqual: {path: list, count: 2}}]\n' > "$CH/tests/zz_invalid_test.yaml"
  probe_snapshots
  run_check MUTATION_ONLY="zz-invalid.yaml:2" COVERAGE_VERBOSE=1
  want_rc 0
  want_line "invalid      zz-invalid\.yaml:2 line-delete: line deleted \(chart does not render with default values\)"
  want_text "0/0 killed (100.0%) – 1 mutants, 0 by a unit test, 0 by the snapshot check only (0 YAML, 0 formatting), 0 survived"
  want_text "1 invalid (not scored)"
}
t "[mutations][invalid] break that stops the default render -> INVALID, not counted as killed" \
  "add a template 'list: [a, / b]' + a test of it, MUTATION_ONLY=zz-invalid.yaml:2 ... mutations k8sosquery" test_invalid_not_scored

# ======================================================= MEASUREMENT GUARDS ===
# Situation: a probe test fails on the UNCHANGED chart (the -q bug of helm-unittest looked exactly like this).
# Expect:    exit 2, BASELINE FAIL, no score – otherwise every break would look killed (false 100%).
test_baseline_tests_fail() {
  probe_chart
  sed -i 's/value: C1}/value: WRONG}/' "$CH/tests/zz_probe_test.yaml"
  run_check
  want_rc 2
  want_text "BASELINE FAIL  k8sosquery: the unit tests fail on the UNCHANGED chart"
  want_text "k8sosquery mutations: NOT MEASURED"
  want_no_text "killed ("
}
t "[mutations][baseline] a test fails on the unchanged chart -> exit 2, no score" \
  "make a probe assert wrong, ci/scripts/check-coverage.sh mutations k8sosquery" test_baseline_tests_fail

# Situation: the tests pass, but the chart does not render with its default values (needed to tell INVALID).
# Expect:    exit 2, BASELINE FAIL with helm's message.
test_baseline_template_fails() {
  probe_chart
  printf 'need: {{ required "need is required" .Values.need }}\n' > "$CH/templates/zz-need.yaml"
  run_check
  want_rc 2
  want_text "BASELINE FAIL  k8sosquery: helm template with default values fails on the UNCHANGED chart"
  want_text "need is required"
}
t "[mutations][baseline] chart does not render with default values -> exit 2" \
  "add a template with required .Values.need, ci/scripts/check-coverage.sh mutations k8sosquery" test_baseline_template_fails

# Situation: a break makes a test suite hang (fake helm sleeps when the break R1-mut is in the chart).
# Expect:    TIMEOUT listed, not killed, not survived – a hang proves nothing either way (the line-delete of the
#            same line is an ordinary survivor).
test_timeout() {
  probe_chart
  fake_helm 'grep -rqs "R1-mut" k8sosquery/templates && sleep 6'
  run_check MUTATION_ONLY="zz-probe.yaml:9" MUTATION_TIMEOUT=2
  want_rc 0
  want_line "TIMEOUT      zz-probe\.yaml:9 value: R1 -> R1-mut \(a test suite ran over 2s\)"
  want_text "0/1 killed (0.0%) – 2 mutants, 0 by a unit test, 0 by the snapshot check only (0 YAML, 0 formatting), 1 survived"
  want_text "1 timeout"
}
t "[mutations][timeout] a break makes the tests hang -> TIMEOUT, not scored" \
  "fake helm that sleeps on R1-mut, MUTATION_TIMEOUT=2 MUTATION_ONLY=zz-probe.yaml:9 ... mutations k8sosquery" test_timeout

# Situation: a survivor passes per suite, but fails when the whole chart is run in one call (fake helm).
# Expect:    FLAKY -> exit 2, no score: a result that changes between runs cannot be reported.
test_flaky() {
  probe_chart
  fake_helm 'case " $* " in *" -f "*) ;; *) grep -rqs "U1-mut" k8sosquery/templates && [ "$1" = unittest ] && exit 1 ;; esac'
  run_check MUTATION_ONLY="zz-probe.yaml:6"
  want_rc 2
  want_text "ERROR: the measurement itself went wrong for some mutants – no numbers reported:"
  want_line "FLAKY  zz-probe\.yaml:6 value: passed once, failed when run again"
  want_text "k8sosquery mutations: NOT MEASURED"
}
t "[mutations][flaky] survivor fails when run the other way -> exit 2, no score" \
  "fake helm failing whole-chart runs on U1-mut, MUTATION_ONLY=zz-probe.yaml:6 ... mutations k8sosquery" test_flaky

# Situation: the chart has no test suites at all.
# Expect:    exit 2 – nothing could kill a break, a score of 0% would be meaningless.
test_no_suites() {
  probe_chart
  rm -f "$CH"/tests/*_test.yaml
  run_check
  want_rc 2
  want_text "has no *_test.yaml – nothing could kill a mutant"
}
t "[mutations][baseline] no test suites -> exit 2" "rm charts/k8sosquery/tests/*_test.yaml; ... mutations k8sosquery" test_no_suites

# Situation: the run is over.
# Expect:    the chart in charts/ (here: of the copy) is byte for byte unchanged, nothing left behind.
test_chart_untouched() {
  probe_chart
  local before; before=$(cd "$CH" && find . -type f | sort | xargs md5sum)
  run_check
  local after; after=$(cd "$CH" && find . -type f | sort | xargs md5sum)
  [ "$before" = "$after" ] || fail_if "charts/k8sosquery changed during the run"
}
t "[mutations][safety] after a run charts/ is unchanged (all breaks happen in temp copies)" \
  "md5sum charts/k8sosquery before and after ... mutations k8sosquery" test_chart_untouched

# ============================================================== EXCEPTIONS ===
# Situation: a survivor is listed as exception; a break a unit test kills is listed too; so is one the snapshot
#            check kills (the trim removal – an exception written before step 4 counted it); a fourth names no
#            break at all (typo).
# Expect:    EXCEPTION (not in the score), STALE for both killed ones and for the one that names nothing.
test_exceptions() {
  probe_chart
  exceptions "exceptions:
  - {measure: mutations, chart: k8sosquery, item: 'zz-probe.yaml: rare: R1 [value R1 -> R1-mut]', category: intent-question, reason: \"is rare used?\"}
  - {measure: mutations, chart: k8sosquery, item: 'zz-probe.yaml: {{ \" v\" | trim }} [pipe-drop | trim -> ]', category: equivalent, reason: \"only whitespace\"}
  - {measure: mutations, chart: k8sosquery, item: 'zz-probe.yaml: checked: C1 [value C1 -> C1-mut]', category: equivalent, reason: \"wrong\"}
  - {measure: mutations, chart: k8sosquery, item: 'zz-probe.yaml: nothing here [value x -> y]', category: equivalent, reason: \"typo\"}"
  run_check
  want_rc 0
  want_line "EXCEPTION    zz-probe\.yaml:9 .*– intent-question: is rare used\?"
  want_line "STALE        zz-probe\.yaml: \{\{ \" v\" \| trim \}\} \[pipe-drop \| trim -> \] – listed as exception \(equivalent: only whitespace\) but killed now"
  want_line "STALE        zz-probe\.yaml: checked: C1 \[value C1 -> C1-mut\] – listed as exception .* but killed now"
  want_line "STALE        zz-probe\.yaml: nothing here \[value x -> y\] – listed as exception but there is no such mutant"
  want_text "14/16 killed (87.5%) – 17 mutants, 10 by a unit test, 4 by the snapshot check only (3 YAML, 1 formatting), 2 survived, 1 exceptions, 3 stale"
}
t "[mutations][exceptions] listed survivor -> EXCEPTION; killed (by a test or the snapshot check) or unknown item -> STALE" \
  "add the 3 exceptions to ci/coverage/exceptions.yaml, ... mutations k8sosquery (probe)" test_exceptions

# Situation: the same line text "twin: T1" on two lines of one file: in the pa block (test "pa on" checks it ->
#            killed) and in the rare block (nothing checks it, no profile sets rare -> survives). One exception
#            names both (an item names a line by its text). Then a test checks the rare one too.
# Expect:    EXCEPTION for the survivor and NOT stale while one break it names still survives; once both are
#            killed: STALE, reported once (not once per line).
test_exception_same_text_two_lines() {
  probe_chart
  sed -i 's/^a: A1$/a: A1\ntwin: T1/; s/^rare: R1$/rare: R1\ntwin: T1/' "$CH/templates/zz-probe.yaml"
  sed -i 's/^      - equal: {path: a, value: A1}$/      - equal: {path: a, value: A1}\n      - equal: {path: twin, value: T1}/' "$CH/tests/zz_probe_test.yaml"
  grep -qx 2 <<<"$(grep -c '^twin: T1$' "$CH/templates/zz-probe.yaml")" || fail_if "probe setup: twin line not added twice"
  probe_snapshots
  exceptions "exceptions:
  - {measure: mutations, chart: k8sosquery, item: 'zz-probe.yaml: twin: T1 [value T1 -> T1-mut]', category: intent-question, reason: \"twin\"}"
  run_check MUTATION_ONLY="zz-probe.yaml:4 zz-probe.yaml:11" COVERAGE_VERBOSE=1
  want_rc 0
  want_line "killed       zz-probe\.yaml:4 value: T1 -> T1-mut  <- mutation probe: pa on$"
  want_line "EXCEPTION    zz-probe\.yaml:11 zz-probe\.yaml: twin: T1 \[value T1 -> T1-mut\] – intent-question: twin"
  want_no_text "STALE"
  sed -i '/^    set: {rare: true}$/{n;s/$/\n      - equal: {path: twin, value: T1}/}' "$CH/tests/zz_probe_test.yaml"   # test "rare" only
  run_check MUTATION_ONLY="zz-probe.yaml:4 zz-probe.yaml:11"
  want_rc 0
  [ "$(grep -c "STALE        zz-probe.yaml: twin: T1 \[value T1 -> T1-mut\] – listed as exception (intent-question: twin) but killed now" <<<"$OUT")" = 1 ] \
    || fail_if "both killed: expected exactly one STALE line for the item"
  want_text "0 exceptions, 1 stale"
}
t "[mutations][exceptions] same line text on two lines: one survives -> EXCEPTION, not stale; both killed -> STALE once" \
  "probe with 'twin: T1' in the pa and rare blocks + one exception, MUTATION_ONLY='zz-probe.yaml:4 zz-probe.yaml:11' ... mutations k8sosquery" test_exception_same_text_two_lines

# Situation: COVERAGE_GATE=1 with survivors; then with every survivor listed as exception.
# Expect:    exit 1 "FAILED" while a survivor is not explained; exit 0 "PASSED" when all are.
test_gate() {
  probe_chart
  run_check COVERAGE_GATE=1 MUTATION_ONLY="zz-probe.yaml:9 zz-probe.yaml:5"
  want_rc 1; want_text "FAILED: add a test that fails for each SURVIVED mutant"
  exceptions "exceptions:
  - {measure: mutations, chart: k8sosquery, item: 'zz-probe.yaml: rare: R1 [line-delete]', category: intent-question, reason: \"r\"}
  - {measure: mutations, chart: k8sosquery, item: 'zz-probe.yaml: rare: R1 [value R1 -> R1-mut]', category: intent-question, reason: \"r\"}"
  run_check COVERAGE_GATE=1 MUTATION_ONLY="zz-probe.yaml:9 zz-probe.yaml:5"
  want_rc 0; want_text "PASSED: every mutant is killed or a listed exception."
  # a break only the snapshot check shows passes the gate (line 6: no unit test, every profile shows it)
  rm -f "$EXC"; run_check COVERAGE_GATE=1 MUTATION_ONLY="zz-probe.yaml:6"
  want_rc 0; want_text "2/2 killed (100.0%)"
}
t "[mutations][gate] COVERAGE_GATE=1: survivor -> exit 1; all survivors explained -> exit 0; snapshot-killed only -> exit 0" \
  "COVERAGE_GATE=1 MUTATION_ONLY='zz-probe.yaml:9 zz-probe.yaml:5' (then :6) ... mutations k8sosquery (probe)" test_gate

# ================================================================== JUNIT ===
# Situation: probe chart with 2 more lines in the rare block (rare2, rare3: 4 more unseen breaks -> 7 survivors) +
#            zz-ok.yaml whose 2 breaks are both killed; JUNIT_FILE set. Then the same with
#            COVERAGE_GATE=1; then nothing changed vs MUTATION_BASE; then a baseline that fails.
# Expect:    ONE test case per template file (Jenkins "Test Result": classname coverage.mutations.<chart>):
#            zz-ok.yaml passes; zz-probe.yaml is skipped (report only) / a failure (gate) with its counts and the
#            first 5 problems in words + "2 more"; a file with no breaks (_helpers.tpl, dead helper) has no case.
#            Nothing to measure = one passing case saying so; NOT MEASURED = one failing case "measurement"
#            (never an empty or green report when no score exists).
test_junit() {
  local j="$WORK/junit.xml"
  probe_chart
  sed -i 's/^rare: R1$/rare: R1\nrare2: R2\nrare3: R3/' "$CH/templates/zz-probe.yaml"
  printf 'ok: K\n' > "$CH/templates/zz-ok.yaml"
  printf 'suite: ok\ntemplates: [templates/zz-ok.yaml]\ntests:\n  - it: "ok"\n    asserts: [{equal: {path: ok, value: K}}]\n' > "$CH/tests/zz_ok_test.yaml"
  probe_snapshots
  run_check JUNIT_FILE="$j"
  want_rc 0
  [ -f "$j" ] || { fail_if "no JUnit file written"; return; }
  local x; x=$(cat "$j")
  grep -q 'tests="2" failures="0" errors="0" skipped="1"' <<<"$x" || fail_if "suite counts: expected tests=2 failures=0 skipped=1, got: $(grep '<testsuite ' <<<"$x")"
  grep -qF '<testcase classname="coverage.mutations.k8sosquery" name="zz-ok.yaml"></testcase>' <<<"$x" || fail_if "zz-ok.yaml must be a passing case"
  grep -qF '<testcase classname="coverage.mutations.k8sosquery" name="zz-probe.yaml"><skipped message="14 killed, 7 to fix (survived/timeout/stale), 0 exceptions, 0 invalid – line 8 cond-false: .Values.rare -&gt; false [{{- if .Values.rare }}] (unseen); line 9 line-delete: line deleted [rare: R1] (unseen); line 9 value' <<<"$x" \
    || fail_if "zz-probe.yaml must be skipped with its counts and the first problem"
  grep -qF '; ... 2 more in the stage log (report only)"/>' <<<"$x" || fail_if "the 2 problems over 5 must be counted, not listed"
  grep -qF '_helpers.tpl' <<<"$x" && fail_if "a file with no breaks must have no test case"
  run_check JUNIT_FILE="$j" COVERAGE_GATE=1
  want_rc 1
  grep -q 'tests="2" failures="1" errors="0" skipped="0"' "$j" || fail_if "gate: zz-probe.yaml must be a failure"
  git_base
  run_check JUNIT_FILE="$j" MUTATION_BASE=HEAD
  want_rc 0
  grep -qF 'name="nothing to measure (no break on a line changed vs HEAD)"></testcase>' "$j" || fail_if "nothing to measure must be one passing case"
  sed -i 's/value: C1}/value: WRONG}/' "$CH/tests/zz_probe_test.yaml"
  run_check JUNIT_FILE="$j"
  want_rc 2
  grep -qF 'name="measurement"><failure message="NOT MEASURED' "$j" || fail_if "a failed baseline must be one failing case 'measurement'"
}
t "[mutations][junit] one case per template file: pass / skipped (report only) / failure (gate); nothing to measure; NOT MEASURED" \
  "JUNIT_FILE=/tmp/j.xml ci/scripts/check-coverage.sh mutations k8sosquery (probe + zz-ok.yaml), then cat /tmp/j.xml" test_junit

# ============================================================= REAL CHARTS ===
# Situation: two lines of the real k8sosquery chart with known results: daemonset.yaml:54
#            {{- . | trim | nindent 6 }} (affinity) and :63 hostNetwork: true.
# Expect:    the other 4 are killed by unit tests; the trim removal by the snapshot check only (an empty line
#            appears, the YAML is the same). Guards against a false 100% on the real chart (the helm-unittest -q case):
#            the unit-test count must stay 4, not 5.
test_real_k8sosquery_lines() {
  run_check MUTATION_ONLY="daemonset.yaml:54 daemonset.yaml:63" COVERAGE_VERBOSE=1
  want_rc 0
  want_text "k8sosquery mutations: 5/5 killed (100.0%) – 5 mutants, 4 by a unit test, 1 by the snapshot check only (0 YAML, 1 formatting), 0 survived"
  want_line "killed       daemonset\.yaml:54 pipe-drop: \| trim -> \(removed\)  <- snapshot check \(only text/formatting changes\)$"
  want_line "killed       daemonset\.yaml:63 value: true -> false  <- k8sosquery \| DaemonSet basics"
}
t "[mutations][real] k8sosquery daemonset.yaml:54 + :63 -> 4 killed by unit tests, trim removal by the snapshot check only" \
  "MUTATION_ONLY='daemonset.yaml:54 daemonset.yaml:63' COVERAGE_VERBOSE=1 ci/scripts/check-coverage.sh mutations k8sosquery" test_real_k8sosquery_lines

# Situation: the compliance rules file of kubequery (490 lines) is broken per object (design B).
# Expect:    the first rule's document deleted / kind changed / renamed are separate breaks; no line-delete.
test_real_kubequery_blob() {
  OUT=$(MUTATION_ONLY="compliance_rule_default_config.yaml:4 compliance_rule_default_config.yaml:5 compliance_rule_default_config.yaml:12" \
        COVERAGE_VERBOSE=1 "$WORK/$CHECK" mutations kubequery 2>&1); RC=$?
  want_rc 0
  want_text "per object only (not line by line): compliance_rule_default_config.yaml"
  want_line "compliance_rule_default_config\.yaml:4 doc-delete: "
  want_line "compliance_rule_default_config\.yaml:5 value: ComplianceRule -> ComplianceRule-mut"
  want_line "compliance_rule_default_config\.yaml:12 value: compliance-rule-non-root-user -> compliance-rule-non-root-user-mut"
  want_text "3 mutants"
  want_no_text "line-delete"
}
t "[mutations][real] kubequery compliance rule = 3 per-object breaks (document, kind, name), not line by line" \
  "MUTATION_ONLY='compliance_rule_default_config.yaml:4 ...:5 ...:12' ci/scripts/check-coverage.sh mutations kubequery" test_real_kubequery_blob

# ========================================================== mutate.awk UNIT ===
# Situation: every break of BOTH real charts is applied to its file.
# Expect:    each one applies (the file holds the listed original at the listed offset) and changes the
#            file – an offset bug (multi-line action, escaped text) would make breaks land in the wrong place.
test_apply_every_real_mutant() {
  local f c b n=0 bad=0 orig_md5
  for c in k8sosquery kubequery; do
    for f in charts/$c/templates/*; do
      b=0; case $(basename "$f") in compliance_rule_default_config.yaml|templates.gatekeeper.sh_constrainttemplate.yaml) b=1 ;; esac
      orig_md5=$(md5sum < "$f")
      while IFS=$'\t' read -r file ln _ off len kind _ repl orig _; do
        n=$((n + 1)); [ "$repl" = - ] && repl=""
        if ! MUT_REPL="$repl" MUT_ORIG="$orig" awk -v file="$file" -v mode=apply -v off="$off" -v len="$len" -f "$MUT" "$f" > out.tmp 2> err.tmp \
           || [ "$(md5sum < out.tmp)" = "$orig_md5" ]; then
          bad=$((bad + 1)); [ "$bad" -le 3 ] && fail_if "$file:$ln $kind does not apply or changes nothing: $(cat err.tmp)"
        fi
      done < <(awk -v file="$(basename "$f")" -v mode=list -v blob="$b" -f "$MUT" "$f")
    done
  done
  [ "$n" -gt 1500 ] || fail_if "only $n breaks listed for both charts – expected about 1900"
  [ "$bad" = 0 ] || fail_if "$bad of $n breaks failed to apply"
}
t "[mutate.awk][apply] every break of both real charts applies at its offset and changes the file" \
  "awk -f ci/scripts/lib/mutate.awk -v mode=list ... then -v mode=apply for each" test_apply_every_real_mutant

# Situation: apply is given an original text that is not at the offset (file changed since listing).
# Expect:    exit 4 and no output – never a break in the wrong place.
test_apply_refuses_wrong_original() {
  printf 'a: 1\nb: 2\n' > t.yaml
  MUT_REPL=X MUT_ORIG="b" awk -v file=t.yaml -v mode=apply -v off=1 -v len=1 -f "$MUT" t.yaml > o.txt 2> e.txt; RC=$?
  OUT=$(cat e.txt)
  want_rc 4; want_text "does not hold the listed original text"
  MUT_REPL=X MUT_ORIG="a" awk -v file=t.yaml -v mode=apply -v off=1 -v len=1 -f "$MUT" t.yaml > o.txt; RC=$?
  want_rc 0; [ "$(cat o.txt)" = "$(printf 'X: 1\nb: 2')" ] || fail_if "correct apply gave: $(cat o.txt)"
}
t "[mutate.awk][apply] wrong original at the offset -> exit 4; right one -> exactly that replacement" \
  "MUT_ORIG=b awk -f ci/scripts/lib/mutate.awk -v mode=apply -v off=1 -v len=1 t.yaml" test_apply_refuses_wrong_original

# Situation: the kinds of break on small templates.
# Expect:    each expected break is listed (kind, replacement, original); none inside a comment, an
#            include/define name, a $var := line (deleting it would only break the render), a dead helper.
test_list_kinds() {
  cat > k.yaml <<'EOF'
{{- $x := include "h.name" . }}
{{- if and (eq .Values.a "x") (not .Values.b) }}
k: {{ .Values.c | default "d" | quote }}
{{- end }}
{{- with .Values.w }}
n: {{ . | nindent 2 }}
{{- end }}
{{- range $i, $v := .Values.l }}
- {{ $v }}
{{- end }}
v: {{ required "need r" .Values.r }}
{{/* if eq "comment" */}}
EOF
  printf '{{- define "h.dead" }}\nx: {{ eq 1 1 }}\n{{- end }}\n' > d.tpl
  OUT=$( { awk -v file=k.yaml -v mode=list -f "$MUT" k.yaml; awk -v file=d.tpl -v mode=list -v dead=h.dead -f "$MUT" d.tpl; } | cut -f2,6,8,9 ); RC=0
  want_line $'^2\tcond-true\ttrue\tand \\(eq .Values.a "x"\\) \\(not .Values.b\\)$'
  want_line $'^2\top\tor\tand$'
  want_line $'^2\top\tne\teq$'
  want_line $'^2\tstring\t"x-mut"\t"x"$'
  want_line $'^2\tnot-drop\t-\tnot $'
  want_line $'^3\tpipe-drop\t-\t\\| default "d"$'
  want_line $'^3\tpipe-drop\t-\t\\| quote$'
  want_line $'^5\twith-empty\t""\t.Values.w$'
  want_line $'^6\tnumber\t4\t2$'
  want_line $'^8\trange-empty\tlist\t.Values.l$'
  want_line $'^9\tline-delete\t-\t- \\{\\{ \\$v \\}\\}\\\\n$'
  want_line $'^11\tcall-drop\t-\trequired "need r" $'
  want_no_line $'^1\t'                   # $x := include "h.name" – no break (name, assignment line)
  want_no_line $'^12\t'                  # comment
  want_no_line 'h\.name'
  [ "$(awk -v file=d.tpl -v mode=list -v dead=h.dead -f "$MUT" d.tpl | wc -l)" = 0 ] || fail_if "dead helper h.dead got breaks"
}
t "[mutate.awk][list] every kind of break listed; none in comments, names, \$var lines, dead helpers" \
  "awk -v file=k.yaml -v mode=list -f ci/scripts/lib/mutate.awk k.yaml" test_list_kinds

# Situation: a template the tool cannot understand.
# Expect:    exit 3 with the reason – never a silent partial list.
test_list_refuses() {
  printf '{{- if .Values.a }}\nx: 1\n' > u.yaml
  OUT=$(awk -v file=u.yaml -v mode=list -f "$MUT" u.yaml 2>&1); RC=$?
  want_rc 3; want_text "unbalanced blocks"
  printf 'x: {{ .Values.a \n' > c.yaml
  OUT=$(awk -v file=c.yaml -v mode=list -f "$MUT" c.yaml 2>&1); RC=$?
  want_rc 3; want_text "unclosed action"
}
t "[mutate.awk][list] unbalanced if / unclosed action -> exit 3 with reason" \
  "printf '{{- if .Values.a }}\\nx: 1\\n' > u.yaml; awk -v file=u.yaml -v mode=list -f ci/scripts/lib/mutate.awk u.yaml" test_list_refuses

# Situation: blob mode on a 2-document file with a comment line inside the first document.
# Expect:    2 doc-delete (the comment does not split a document), kind + name changes, no line breaks.
test_list_blob() {
  printf 'kind: A\n# note\nmetadata:\n  name: one\nspec: x\n---\nkind: B\nmetadata:\n  name: two\n' > b.yaml
  OUT=$(awk -v file=b.yaml -v mode=list -v blob=1 -f "$MUT" b.yaml | cut -f2,6,8,10); RC=0
  [ "$(grep -c $'\tdoc-delete\t' <<<"$OUT")" = 2 ] || fail_if "expected 2 doc-delete, got: $(grep doc-delete <<<"$OUT" | tr '\n' ' ')"
  want_line $'^1\tdoc-delete\t-\tdocument kind=A name=one$'
  want_line $'^7\tdoc-delete\t-\tdocument kind=B name=two$'
  want_line $'^4\tvalue\tone-mut\t'
  want_line $'^7\tvalue\tB-mut\t'
  want_no_text "line-delete"
}
t "[mutate.awk][blob] blob file -> per document: delete, kind, name; a comment does not split a document" \
  "printf 'kind: A ... ---\\nkind: B ...' > b.yaml; awk -v blob=1 -v mode=list -f ci/scripts/lib/mutate.awk b.yaml" test_list_blob

# Situation: wrong usage.
test_usage() {
  OUT=$("$REPO/$CHECK" mutation 2>&1); RC=$?; want_rc 2; want_text "unknown measure 'mutation' (known: keys, branches, mutations)"
  OUT=$("$REPO/$CHECK" mutations nochart 2>&1); RC=$?; want_rc 2; want_text "unknown chart 'nochart'"
}
t "[mutations][usage] measure typo / unknown chart -> exit 2 with message" \
  "ci/scripts/check-coverage.sh mutation" test_usage

# ================================================================= SUMMARY ===
echo
echo "Mutation check tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
