#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/validate-tests.sh (plan piece 5 – does every NEW test really prove something about the PR?)
# and the validator-only parts of its libraries (lib/mutate.awk always=1, lib/branch-cov.awk bytest=).
#
# The "customer" is the PR author and the QA lead: a test the validator wrongly ACCEPTS is a fake safety net (the
# PR looks tested, a bug ships); a test it wrongly REJECTS blocks a good PR and teaches people to ignore it. A
# break wrongly marked NO OUTPUT CHANGE hides an untested change. So every rule is checked both ways, and every
# verdict must carry its reason.
#
# Offline: each test builds a small chart "app" before and after the PR in a temp folder:
#   before  values: name, mode slow, feat.enabled false, unrelated false
#           cm.yaml: name, mode, tls.crt (random, like a generated cert – chance in the output), if feat.enabled, if unrelated
#           _helpers.tpl: app.label (an if inside a helper), tests/base_test.yaml (2 existing tests)
#   after   + extra: [] read by a NEW with block (toYaml | nindent 4)        -> changed block
#           + feat.port 8080 read only when feat.enabled (new line inside the unchanged if) -> changed line
#           mode default slow -> fast                                       -> values break "set back to main"
#   spec    positive 1 extra [a] -> data.extra [a] | positive 2 mode fast by default
#           negative 1 extra [] -> no data.extra   | edge 1 feat on -> port "8080"
#
# Run (from the repo root, inside the CI tool image, ~4 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/validate-tests_test.sh          # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of validate-tests.sh, with its lib/ next to it> runs the tests against that copy
# (used by validate-tests_breaks.sh). Each test: Situation, Expect (+ why), Repro.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/validate-tests.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/validate-tests.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-validate-tests.sh}")
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
export VALIDATE_JOBS=${VALIDATE_JOBS:-4}

# ---------------------------------------------------------------- fixture ---
chart() {  # chart <dir> before|after
  local c=$1/charts/app; mkdir -p "$c/templates" "$c/tests"
  printf 'apiVersion: v2\nname: app\nversion: 0.1.0\n' > "$c/Chart.yaml"
  if [ "$2" = before ]; then
    printf 'name: demo\nmode: slow\nfeat:\n  enabled: false\nunrelated: false\n' > "$c/values.yaml"
    cat > "$c/templates/cm.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .Values.name }}
  labels:
    {{- include "app.label" . | nindent 4 }}
data:
  mode: {{ .Values.mode | quote }}
  tls.crt: {{ randAlphaNum 12 | b64enc | quote }}
{{- if .Values.feat.enabled }}
  feat: "on"
{{- end }}
{{- if .Values.unrelated }}
  u: "1"
{{- end }}
EOF
  else
    printf 'name: demo\nmode: fast\nextra: []\nfeat:\n  enabled: false\n  port: 8080\nunrelated: false\n' > "$c/values.yaml"
    cat > "$c/templates/cm.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .Values.name }}
  labels:
    {{- include "app.label" . | nindent 4 }}
data:
  mode: {{ .Values.mode | quote }}
  tls.crt: {{ randAlphaNum 12 | b64enc | quote }}
{{- with .Values.extra }}
  extra:
    {{- toYaml . | nindent 4 }}
{{- end }}
{{- if .Values.feat.enabled }}
  feat: "on"
  port: {{ .Values.feat.port | quote }}
{{- end }}
{{- if .Values.unrelated }}
  u: "1"
{{- end }}
EOF
  fi
  cat > "$c/templates/_helpers.tpl" <<'EOF'
{{- define "app.label" -}}
{{- if .Values.name }}
app: {{ .Values.name }}
{{- else }}
app: none
{{- end }}
{{- end }}
EOF
  cat > "$c/tests/base_test.yaml" <<'EOF'
suite: base
templates: [cm.yaml]
tests:
  - it: name is used
    set: {name: x}
    asserts:
      - equal: {path: metadata.name, value: x}
  - it: feat on adds feat
    set: {feat.enabled: true}
    asserts:
      - equal: {path: data.feat, value: "on"}
EOF
}
spec() {
  cat > "$T/spec.yaml" <<'EOF'
pr: 900
charts: [app]
expected_behavior:
  positive:
    - "extra [a] -> data.extra [a]"
    - "default -> mode fast"
  negative:
    - "extra [] (default) -> no data.extra"
  edge:
    - "feat enabled -> port 8080"
EOF
}
# the good tests – each proves one promise and catches breaks of the changed code
GOOD_EXTRA='  - it: "extra given [spec positive 1]"
    set: {extra: [a]}
    asserts:
      - equal: {path: data.extra, value: [a]}'
GOOD_MODE='  - it: "mode default [spec positive 2]"
    asserts:
      - equal: {path: data.mode, value: fast}'
GOOD_NOEXTRA='  - it: "no extra by default [spec negative 1] [baseline-same]"
    asserts:
      - notExists: {path: data.extra}'
GOOD_PORT='  - it: "feat on -> port [spec edge 1]"
    set: {feat.enabled: true}
    asserts:
      - equal: {path: data.port, value: "8080"}'
suite() {  # suite <name> <case>...: a new test file in $T/new/<name>_test.yaml, prints app:<path>
  local f="$T/new/$1_test.yaml"; shift; mkdir -p "$T/new"
  { printf 'suite: new\ntemplates: [cm.yaml]\ntests:\n'; printf '%s\n' "$@"; } > "$f"; echo "app:$f"
}

# ---------------------------------------------------------------- helpers ---
ERR=""; OUT=""; RC=""; J='{}'
fail_if() { ERR+="  - $1"$'\n'; }
vt() {  # vt <test file args...>: run the validator on $B $A $T/spec.yaml; OUT (stdout+stderr), RC, J (report.json)
  rm -rf "$T/out"
  OUT=$(VALIDATE_OUT="$T/out" "$SCRIPT" "$B" "$A" "$T/spec.yaml" "$@" 2>&1); RC=$?
  J=$(cat "$T/out/report.json" 2>/dev/null || echo '{}')
}
rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
want() {  # want <jq expr on report.json> <expected compact json> <why>
  local got; got=$(jq -c "$1" <<<"$J" 2>/dev/null)
  [ "$got" = "$2" ] || fail_if "$1 must be $2 ($3), got ${got:-<no json>}"
}
verdict() {  # verdict <it> <status> <check|null> <why>: the test named <it> got exactly this verdict
  want "[.tests[] | select(.it == \"$1\") | [.status, .check]]" "[[\"$2\",$3]]" "$4"
}
reason_has() {  # reason_has <it> <text>
  jq -e --arg it "$1" --arg s "$2" '[.tests[] | select(.it == $it) | .reason // ""] | any(contains($s))' <<<"$J" > /dev/null \
    || fail_if "reason of '$1' must say '$2', got: $(jq -c --arg it "$1" '[.tests[] | select(.it == $it) | .reason]' <<<"$J")"
}
brk() {  # brk <kind> <status> <why>: the break of that kind (first one) has that status
  want "[.mutations[] | select(.kind == \"$1\") | .status] | unique" "[\"$2\"]" "$3"
}
has() { grep -qF -- "$1" <<<"$OUT" || fail_if "output must contain: $1 ($2)"; }
hasnt() { ! grep -qF -- "$1" <<<"$OUT" || fail_if "output must NOT contain: $1 ($2)"; }
editA() { cat > "$A/charts/app/$1"; }
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; J='{}'; T=$(mktemp -d); B=$T/before; A=$T/after; chart "$B" before; chart "$A" after; spec
  "$fn"
  if [ -z "$ERR" ]; then echo "PASS  $name"; PASS=$((PASS + 1)); rm -rf "$T"
  else
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output (last 25 lines):"; tail -25 <<<"$OUT" | sed 's/^/    | /'; echo "  work dir kept: $T"
    FAILN=$((FAILN + 1)); FAILED+=("$name")
  fi
}
REPRO="ci/scripts/tests/validate-tests_test.sh"

# ================================================================ usage ===
u_args() { OUT=$("$SCRIPT" "$B" "$A" 2>&1); RC=$?; rc 2 "fewer than 4 arguments is a usage error"; has "Usage" "the usage text is shown"; }
t "[usage] fewer than 4 arguments -> exit 2 with the usage text" "$REPRO '[usage]'" u_args
u_spec() { OUT=$("$SCRIPT" "$B" "$A" "$T/none.yaml" app:x 2>&1); RC=$?; rc 2 "a missing spec is a usage error"; has "not found" "names the missing spec"; }
t "[usage] spec file missing -> exit 2 naming it" "$REPRO '[usage]'" u_spec
u_nopr() { printf 'charts: [app]\n' > "$T/spec.yaml"; vt "$(suite a "$GOOD_EXTRA")"; rc 2 "a spec without pr cannot be reported"; has "has no pr" "says what is missing"; }
t "[usage] spec without pr -> exit 2" "$REPRO '[usage]'" u_nopr
u_arg() { vt "nocolon.yaml"; rc 2 "an argument without <chart>: is a usage error"; has "is not <chart>:<test file>" "names the bad argument"; }
t "[usage] test argument without <chart>: -> exit 2" "$REPRO '[usage]'" u_arg

# ========================================================= check 1 format ===
f_notag() { vt "$(suite a '  - it: "extra given"
    set: {extra: [a]}
    asserts:
      - equal: {path: data.extra, value: [a]}')"
  verdict "extra given" rejected 1 "a test must name the promise it proves"; reason_has "extra given" "names no spec line"; rc 1 "a rejected test fails the run"; }
t "[format][neg] test names no spec line -> rejected (check 1)" "$REPRO '[format]'" f_notag
f_badline() { vt "$(suite a '  - it: "x [spec positive 7]"
    set: {extra: [a]}
    asserts:
      - equal: {path: data.extra, value: [a]}')"
  verdict "x [spec positive 7]" rejected 1 "the spec has 2 positive lines"; reason_has "x [spec positive 7]" "which the spec does not have"; }
t "[format][neg] [spec positive 7] that the spec does not have -> rejected (check 1)" "$REPRO '[format]'" f_badline
f_zero() { vt "$(suite a '  - it: "x [spec positive 0]"
    set: {extra: [a]}
    asserts:
      - equal: {path: data.extra, value: [a]}')"
  verdict "x [spec positive 0]" rejected 1 "lines count from 1"; }
t "[format][edge] [spec positive 0] -> rejected (lines count from 1)" "$REPRO '[format]'" f_zero
f_two() { vt "$(suite a '  - it: "x [spec positive 1] [spec edge 1]"
    set: {extra: [a]}
    asserts:
      - equal: {path: data.extra, value: [a]}')"
  verdict "x [spec positive 1] [spec edge 1]" rejected 1 "one test, one promise"; reason_has "x [spec positive 1] [spec edge 1]" "more than one spec line"; }
t "[format][neg] test names two spec lines -> rejected (one test, one promise)" "$REPRO '[format]'" f_two
f_noassert() { vt "$(suite a '  - it: "x [spec positive 1]"
    set: {extra: [a]}
    asserts: []')"
  verdict "x [spec positive 1]" rejected 1 "a test without asserts checks nothing"; reason_has "x [spec positive 1]" "no asserts"; }
t "[format][neg] test without asserts -> rejected" "$REPRO '[format]'" f_noassert
f_skip() { vt "$(suite a '  - it: "x [spec positive 1]"
    skip: {reason: later}
    set: {extra: [a]}
    asserts:
      - equal: {path: data.extra, value: [a]}')"
  verdict "x [spec positive 1]" rejected 1 "a skipped test proves nothing"; reason_has "x [spec positive 1]" "skipped"; }
t "[format][neg] skipped test -> rejected" "$REPRO '[format]'" f_skip
f_suiteskip() { local a; a=$(suite a "$GOOD_EXTRA"); sed -i '1a skip: {reason: later}' "${a#app:}"; vt "$a"
  want '[.tests[] | [.it, .status, .check]]' '[["(whole file)","rejected",1]]' "a skipped suite is rejected as a whole"; reason_has "(whole file)" "whole suite is skipped"; }
t "[format][neg] whole suite skipped -> one rejection for the file" "$REPRO '[format]'" f_suiteskip
f_notsuite() { mkdir -p "$T/new"; printf 'foo: bar\n' > "$T/new/x_test.yaml"; vt "app:$T/new/x_test.yaml"
  reason_has "(whole file)" "not a helm-unittest suite"; rc 1 "rejected"; }
t "[format][neg] YAML that is not a suite (no tests:) -> rejected" "$REPRO '[format]'" f_notsuite
f_badyaml() { mkdir -p "$T/new"; printf 'tests: [\n' > "$T/new/x_test.yaml"; vt "app:$T/new/x_test.yaml"
  reason_has "(whole file)" "not a valid YAML file"; }
t "[format][neg] broken YAML -> rejected" "$REPRO '[format]'" f_badyaml
f_tpl() { vt "$(suite a '  - it: "x [spec positive 1]"
    template: nope.yaml
    set: {extra: [a]}
    asserts:
      - equal: {path: data.extra, value: [a]}')"
  reason_has "x [spec positive 1]" "nope.yaml"; verdict "x [spec positive 1]" rejected 1 "a template the chart does not have"; }
t "[format][neg] test names a template the chart does not have -> rejected, named" "$REPRO '[format]'" f_tpl
f_bspos() { vt "$(suite a '  - it: "x [spec positive 1] [baseline-same]"
    asserts:
      - isKind: {of: ConfigMap}')"
  verdict "x [spec positive 1] [baseline-same]" rejected 1 "a positive line is new behaviour – it cannot be the same as main"; }
t "[format][neg] [baseline-same] on a positive line -> rejected" "$REPRO '[format]'" f_bspos
f_nochart() { vt "nochart:$(suite a "$GOOD_EXTRA" | cut -d: -f2-)"; reason_has "(whole file)" "does not exist in the PR code"; }
t "[format][neg] chart not in the PR code -> rejected" "$REPRO '[format]'" f_nochart

# ====================================================== check 7 duplicate ===
d_new() { mkdir -p "$T/new"; printf 'extra: [a]\n' > "$A/charts/app/tests/extra.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT" '  - it: "same, via a values file [spec positive 1]"
    values: [extra.yaml]
    asserts:
      - equal: {path: data.extra, value: [a]}')"
  verdict "same, via a values file [spec positive 1]" duplicate 7 "same inputs (set vs values file) and the same assert = same meaning"
  verdict "extra given [spec positive 1]" accepted null "the first of two duplicates is kept"; rc 0 "a duplicate is dropped, not a failure"; }
t "[dup] same meaning written another way (values file vs set) -> second DROPPED, run still passes" "$REPRO '[dup]'" d_new
d_exist() { cat >> "$A/charts/app/tests/base_test.yaml" <<'EOF'
  - it: existing extra test
    set: {extra: [a]}
    asserts:
      - equal: {path: data.extra, value: [a]}
      - isKind: {of: ConfigMap}
EOF
  vt "$(suite a "$GOOD_EXTRA")"; verdict "extra given [spec positive 1]" duplicate 7 "an existing test already makes every assert with the same inputs"
  reason_has "extra given [spec positive 1]" "existing base_test.yaml: existing extra test"; }
t "[dup] new test = subset of an existing test -> DROPPED, names the existing test" "$REPRO '[dup]'" d_exist
# Real suite size (8b, real PR 61 run): ~440 existing tests made the meanings bigger than a command line may be – jq got
# "Argument list too long", check 7 then silently found NO duplicate and check 8 errored. 1500 existing tests (> 128 KB of
# meanings, the per-argument limit) on BOTH sides: the duplicate must still be found, check 8 must still run, no error.
d_big() {
  local f i
  for side in "$B" "$A"; do
    f=$side/charts/app/tests/big_test.yaml
    { printf 'suite: big\ntemplates: [cm.yaml]\ntests:\n'
      for i in $(seq 1 1500); do printf '  - it: "big filler number %s with a long name to make the meaning large"\n    set: {name: "filler-%s"}\n    asserts:\n      - isKind: {of: ConfigMap}\n' "$i" "$i"; done
      printf '  - it: existing extra test\n    set: {extra: [a]}\n    asserts:\n      - equal: {path: data.extra, value: [a]}\n'
    } > "$f"
  done
  [ "$(wc -c < "$A/charts/app/tests/big_test.yaml")" -gt 131072 ] || fail_if "test setup: the big suite must be > 128 KB"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_MODE")"
  verdict "extra given [spec positive 1]" duplicate 7 "the duplicate of an existing test is still found with a big suite"
  want '.errors' '[]' "no error with a big existing suite (was: Argument list too long)"
  hasnt "Argument list too long" "big meanings go through files"
  want '[.existing[] | select(.chart == "app") | .active_before >= 1500]' '[true]' "check 8 compared the big suite"; }
t "[dup][big] 1500 existing tests (> 128 KB of meanings) -> duplicate still found, check 8 runs, no error" "$REPRO '[big]'" d_big
# helm-unittest applies every values file first, then set (suite, then test): a SUITE set beats a test's values file
# (checked with helm unittest 2026-12-22). The reader had the test's values file after the suite set, so this test
# meant extra [a] to the validator while helm-unittest renders extra [b] – a duplicate went unseen.
d_order() { cat >> "$A/charts/app/tests/base_test.yaml" <<'EOF2'
  - it: existing extra b test
    set: {extra: [b]}
    asserts:
      - equal: {path: data.extra, value: [b]}
EOF2
  printf 'extra: [a]\n' > "$A/charts/app/tests/extra.yaml"
  local a; a=$(suite a '  - it: "suite set beats values file [spec positive 1]"
    values: [extra.yaml]
    asserts:
      - equal: {path: data.extra, value: [b]}'); sed -i '1a set: {extra: [b]}' "${a#app:}"; vt "$a"
  verdict "suite set beats values file [spec positive 1]" duplicate 7 "it renders extra [b] like the existing test: suite set wins over the test's values file"
  reason_has "suite set beats values file [spec positive 1]" "existing base_test.yaml: existing extra b test"; }
t "[dup] suite set + test values file on the same key -> read as helm-unittest (suite set wins), duplicate found" "$REPRO '[dup]'" d_order
d_more() { vt "$(suite a "$GOOD_EXTRA" '  - it: "extra plus kind [spec positive 1]"
    set: {extra: [a]}
    asserts:
      - equal: {path: data.extra, value: [a]}
      - isKind: {of: ConfigMap}')"
  verdict "extra plus kind [spec positive 1]" accepted null "it makes an assert the first test does not – not a duplicate"; }
t "[dup][neg] same inputs but one more assert -> NOT a duplicate" "$REPRO '[dup]'" d_more
d_inputs() { vt "$(suite a "$GOOD_EXTRA" '  - it: "extra with other name [spec positive 1]"
    set: {extra: [a], name: other}
    asserts:
      - equal: {path: data.extra, value: [a]}')"
  verdict "extra with other name [spec positive 1]" accepted null "the same assert under different inputs (name: other) is another case – not a duplicate"; }
t "[dup][neg] same assert, different inputs -> NOT a duplicate" "$REPRO '[dup]'" d_inputs

# ================================================== checks 2 + 3 PR / main ===
p_failpr() { vt "$(suite a '  - it: "wrong [spec positive 1]"
    set: {extra: [a]}
    asserts:
      - equal: {path: data.extra, value: [b]}')"
  verdict "wrong [spec positive 1]" rejected 2 "the test fails on the PR's own code"; reason_has "wrong [spec positive 1]" "fails on the PR code"; }
t "[pr][neg] test fails on the PR code -> rejected (check 2)" "$REPRO '[pr]'" p_failpr
p_suiteerr() { vt "$(suite a '  - it: "bad set [spec positive 1]"
    set: {extra: [a]}
    asserts:
      - matchRegex: {path: data.extra, pattern: "("}')"
  verdict "bad set [spec positive 1]" rejected 2 "a test that errors does not prove anything"; }
t "[pr][edge] test errors on the PR code (bad regex) -> rejected (check 2)" "$REPRO '[pr]'" p_suiteerr
m_main() { vt "$(suite a '  - it: "kind only [spec positive 1]"
    set: {extra: [a]}
    asserts:
      - isKind: {of: ConfigMap}')"
  verdict "kind only [spec positive 1]" rejected 3 "it passes on main too – proves nothing about the PR"; reason_has "kind only [spec positive 1]" "passes on main too"; }
t "[main][neg] test passes on main and is not [baseline-same] -> rejected (check 3)" "$REPRO '[main]'" m_main
m_bs() { vt "$(suite a "$GOOD_NOEXTRA")"; verdict "no extra by default [spec negative 1] [baseline-same]" accepted null "baseline-same on a negative line passing on main is right"
  want '.summary.accepted_baseline_same' '1' "reported apart"; }
t "[main] [baseline-same] negative test passing on main -> accepted, counted apart" "$REPRO '[main]'" m_bs
m_bsfail() { vt "$(suite a '  - it: "mode same [spec negative 1] [baseline-same]"
    asserts:
      - equal: {path: data.mode, value: fast}')"
  verdict "mode same [spec negative 1] [baseline-same]" rejected 3 "main has mode slow – the claim 'same as main' is wrong"; reason_has "mode same [spec negative 1] [baseline-same]" "fails on main"; }
t "[main][neg] [baseline-same] test that FAILS on main -> rejected (check 3)" "$REPRO '[main]'" m_bsfail
m_newchart() { rm -rf "$B/charts/app"; vt "$(suite a "$GOOD_EXTRA")"
  verdict "extra given [spec positive 1]" accepted null "a chart new in the PR: every test is new behaviour"; }
t "[main][edge] chart created by the PR (no main code) -> counts as failing on main, accepted" "$REPRO '[main]'" m_newchart

# ======================================================= check 5 breaks ===
b_good() { vt "$(suite a "$GOOD_EXTRA" "$GOOD_MODE" "$GOOD_NOEXTRA" "$GOOD_PORT")"
  rc 0 "every test accepted, every reachable break caught, no gap"; want '.result' '"PASS"' "nothing open"
  want '[.tests[] | .status] | unique' '["accepted"]' "all four good tests accepted"
  brk with-empty KILLED "the extra test sees the block disappear"
  brk with-always KILLED "the no-extra test sees the block appear (A: condition forced true)"
  want '[.mutations[] | select(.kind == "values-revert" and (.change | startswith("mode"))) | .status]' '["KILLED"]' "mode default set back to slow is caught"
  want '[.mutations[] | select(.status == "KILLED") | .killers | length > 0] | all' 'true' "every caught break names its killer"
  want '.summary.breaks_caught == .summary.breaks' 'true' "score = caught / (caught + survived)"; }
t "[breaks] four good tests -> PASS (exit 0), every break caught with the test that caught it" "$REPRO '[breaks]'" b_good
# Situation: the PR changes two charts, the second one has fewer breaks than workers. Expect: each chart's breaks counted on
#            their own (seen with PR #30: results of the first chart were counted for the second -> ERROR).
b_twocharts() {
  local d v; for d in "$B" "$A"; do v=1; [ "$d" = "$B" ] || v=2; mkdir -p "$d/charts/zapp/templates"
    printf 'apiVersion: v2\nname: zapp\nversion: 0.1.0\n' > "$d/charts/zapp/Chart.yaml"; printf 'x: 1\n' > "$d/charts/zapp/values.yaml"
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: z\ndata:\n  fixed: "%s"\n' "$v" > "$d/charts/zapp/templates/z.yaml"; done
  sed -i 's/charts: .*/charts: [app, zapp]/; s/^  negative:/    - "zapp -> fixed 2"\n  negative:/' "$T/spec.yaml"; mkdir -p "$T/new"
  printf 'suite: z\ntemplates: [z.yaml]\ntests:\n  - it: "z [spec positive 3]"\n    asserts:\n      - equal: {path: data.fixed, value: "2"}\n' > "$T/new/z_test.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_MODE" "$GOOD_NOEXTRA" "$GOOD_PORT")" "zapp:$T/new/z_test.yaml"
  rc 0 "both charts are fully tested"; hasnt "results" "no count error"; verdict "z [spec positive 3]" accepted null "it catches the break of its chart"
  want '[.mutations[] | select(.chart == "zapp")] | length > 0 and length < 4' 'true' "the second chart has fewer breaks than workers, else this test proves nothing"; }
t "[breaks] two charts, the second with fewer breaks than workers -> each counted on its own" "$REPRO '[breaks] two charts'" b_twocharts
# Situation: main's template has no line break at the end of the file, the PR adds lines after it: git shows the last old line
#            as changed, but its text is the same (PR #30). Expect: no break of that line, so no gap nobody can explain.
b_eof() {
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: e\ndata:\n  old: "1"' > "$B/charts/app/templates/eof.yaml"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: e\ndata:\n  old: "1"\n  new: "2"\n' > "$A/charts/app/templates/eof.yaml"
  sed -i 's/^  negative:/    - "new line -> data.new"\n  negative:/' "$T/spec.yaml"; mkdir -p "$T/new"
  printf 'suite: e\ntemplates: [eof.yaml]\ntests:\n  - it: "e [spec positive 3]"\n    asserts:\n      - equal: {path: data.new, value: "2"}\n' > "$T/new/e_test.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_MODE" "$GOOD_NOEXTRA" "$GOOD_PORT")" "app:$T/new/e_test.yaml"
  rc 0 "only the new line changed, and it is tested"
  want '[.mutations[] | select(.file == "eof.yaml") | .line] | unique' '[7]' "line 6 has the same text on main"; }
t "[breaks] old last line without a line break -> not a changed line" "$REPRO '[breaks] old last line'" b_eof
b_catchnone() {  # sets mode itself: renders the same on main – proves nothing about the PR
  vt "$(suite a "$GOOD_EXTRA" '  - it: "mode set explicitly [spec positive 2]"
    set: {mode: fast}
    asserts:
      - equal: {path: data.mode, value: fast}')"
  verdict "mode set explicitly [spec positive 2]" rejected 3 "passes on main (mode set by the test) – proves nothing"; }
t "[breaks][neg] test that sets every input itself -> passes on main, rejected" "$REPRO '[breaks]'" b_catchnone
b_rej5() {  # fails on main only because its values file exists only in the PR's tests/ – asserts nothing changed
  printf 'name: demo\n' > "$A/charts/app/tests/only-pr.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT" '  - it: "kind with pr file [spec edge 1]"
    values: [only-pr.yaml]
    asserts:
      - isKind: {of: ConfigMap}')"
  verdict "kind with pr file [spec edge 1]" rejected 5 "it fails on main for a reason that is not the change and catches none of the breaks"
  reason_has "kind with pr file [spec edge 1]" "catches none of the"; rc 1 "rejected"; }
t "[breaks][neg] test that fails on main but catches no break of the changed code -> rejected (check 5)" "$REPRO '[breaks]'" b_rej5
# Situation: the PR reads a value in a way that crashes for null (PR 37); no single break removes that crash.
# Expect:    the crash test is accepted: with the PR's whole change taken out the chart renders again.
CRASH='    asserts:
      - failedTemplate: {errorPattern: "wrong type for value"}'
b_crash() {
  sed -i '1i {{- $v := trunc 63 .Values.name }}' "$A/charts/app/templates/cm.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT" '  - it: "name null -> crash [spec edge 1]"
    set: {name: null}
'"$CRASH")"
  verdict "name null -> crash [spec edge 1]" accepted null "main renders, the PR crashes – the test proves it"
  want '[.tests[] | select(.it | startswith("name null")) | .catches[0] | startswith("the whole change taken out")]' '[true]' "says what proved it"; }
t "[breaks][crash] new crash that no single break removes -> accepted" "$REPRO '[breaks][crash]'" b_crash
b_crash_old() {  # the crash is on main too; the test fails on main only because its values file is new in the PR
  sed -i '1i {{- $v := trunc 63 .Values.name }}' "$A/charts/app/templates/cm.yaml" "$B/charts/app/templates/cm.yaml"
  printf 'mode: fast\n' > "$A/charts/app/tests/only-pr.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT" '  - it: "old crash [spec edge 1]"
    values: [only-pr.yaml]
    set: {name: null}
'"$CRASH")"
  verdict "old crash [spec edge 1]" rejected 5 "the crash is there without the PR"; reason_has "old crash [spec edge 1]" "without the change too"; rc 1 "rejected"; }
t "[breaks][crash][neg] crash that main has too -> rejected (check 5)" "$REPRO '[breaks][crash]'" b_crash_old
b_crash_only() {  # a new template: counting documents fails without the PR, but says nothing about what the template renders
  printf 'kind: Extra\nmode: {{ .Values.mode | quote }}\n' > "$A/charts/app/templates/new.yaml"
  suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT" '  - it: "new file [spec edge 1]"
    templates: [new.yaml]
    set: {mode: x}
    asserts:
      - hasDocuments: {count: 1}' > /dev/null
  sed -i 's/^templates: .*/templates: [cm.yaml, new.yaml]/; s/^    set: {extra: \[a\]}/&\n    template: cm.yaml/' "$T/new/a_test.yaml"
  vt "app:$T/new/a_test.yaml"
  verdict "new file [spec edge 1]" rejected 5 "the second chance is for crash tests only"; }
t "[breaks][crash][neg] weak test of a new template -> still rejected (check 5)" "$REPRO '[breaks][crash]'" b_crash_only
b_always() { vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA")"
  want '[.tests[] | select(.it | startswith("no extra")) | .catches] | flatten' '["cm.yaml:10 with-always"]' "A: the baseline-same negative test catches exactly the forced-true break"
  verdict "no extra by default [spec negative 1] [baseline-same]" accepted null "it guards the empty side of the changed with"; }
t "[breaks] with-always break (A) caught only by the empty-side test, which is accepted" "$REPRO '[breaks]'" b_always
b_alwaysgap() { vt "$(suite a "$GOOD_EXTRA")"; brk with-always SURVIVED "no test looks at the empty side – a real gap"
  rc 3 "only gaps: exit 3"; want '.result' '"GAPS"' "gap, not failure"; }
t "[breaks][neg] nobody tests the empty side -> with-always SURVIVED, exit 3" "$REPRO '[breaks]'" b_alwaysgap
b_onlybreak() {  # every side and promise covered; the port test sets the port itself, so removing the default
  # 8080 (read by the existing "feat on" test) is caught by nobody – the ONLY gap
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_MODE" "$GOOD_NOEXTRA" '  - it: "feat on, port given [spec edge 1]"
    set: {feat.enabled: true, feat.port: 8080}
    asserts:
      - equal: {path: data.port, value: "8080"}')"
  want '[.summary | .block_sides_covered == .block_sides, .promises_covered == .promises, .breaks - .breaks_caught]' '[true,true,1]' "set-up: one surviving break is the only open item"
  want '[.mutations[] | select(.status == "SURVIVED") | .change]' '["feat.port: added key removed"]' "the default 8080 is untested"
  rc 3 "a surviving break alone is a gap: exit 3"; want '.result' '"GAPS"' "gap"; }
t "[breaks][neg] the only open item is one surviving break -> GAPS, exit 3" "$REPRO '[breaks]'" b_onlybreak
b_fmt() { vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA")"
  want '[.mutations[] | select(.kind == "number" and .line == 12) | .status]' '["NO OUTPUT CHANGE"]' "B: nindent 4 -> 6 renders the same YAML when the list renders"
  want '[.mutations[] | select(.kind == "number" and .line == 12) | .note | test("formatting only")]' '[true]' "the reason says why"
  want '.summary.breaks_no_output_change >= 1' 'true' "counted apart"
  want '[.mutations[] | select(.status == "NO OUTPUT CHANGE") | .killers] | flatten' '[]' "never counted as caught"; }
t "[equiv] reached formatting-only break (nindent 4->6) -> NO OUTPUT CHANGE, not scored, reason given" "$REPRO '[equiv]'" b_fmt
b_fmtgap() { vt "$(suite a "$GOOD_NOEXTRA" "$GOOD_MODE")"
  want '[.mutations[] | select(.kind == "number" and .line == 12) | .status]' '["SURVIVED"]' "no input set renders the list – the break is not reached, it stays a gap"; }
t "[equiv][neg] same break NOT reached by any test input -> stays SURVIVED (gap), not hidden" "$REPRO '[equiv]'" b_fmtgap
b_valeq() { vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA")"
  want '[.mutations[] | select(.kind == "values-revert" and (.change | startswith("extra"))) | .status]' '["NO OUTPUT CHANGE"]' "C: extra [] removed renders the same – [] and missing are both empty"
  want '[.mutations[] | select(.kind == "values-revert" and (.change | startswith("extra"))) | .note | test("the key is read")]' '[true]' "proved read by the probe"; }
t "[equiv] values key read but removing its empty default changes nothing -> NO OUTPUT CHANGE" "$REPRO '[equiv]'" b_valeq
b_valunread() { for d in "$B" "$A"; do sed -i '/- it: feat on adds feat/,$d' "$d/charts/app/tests/base_test.yaml"; done
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE")"
  want '[.mutations[] | select(.kind == "values-revert" and (.change | startswith("feat.port"))) | .status]' '["SURVIVED"]' "feat.port is read only when feat is on and no test turns feat on with the default port – a real gap"; }
t "[equiv][neg] values key no input set reads (feat.port, feat off) -> stays SURVIVED, not hidden" "$REPRO '[equiv]'" b_valunread
b_valread() { vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT")"
  want '[.mutations[] | select(.kind == "values-revert" and (.change | startswith("feat.port"))) | .status]' '["KILLED"]' "the port test uses the default 8080"; }
t "[equiv] values key read by a test and its removal changes output -> KILLED" "$REPRO '[equiv]'" b_valread
b_existinputs() { cat >> "$A/charts/app/tests/base_test.yaml" <<'EOF'
  - it: existing feat port
    set: {feat.enabled: true}
    asserts:
      - exists: {path: data.feat}
EOF
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE")"
  want '[.mutations[] | select(.kind == "values-revert" and (.change | startswith("feat.port"))) | .status]' '["SURVIVED"]' "an existing test's inputs read the key and the output changes – SURVIVED, never NO OUTPUT CHANGE"; }
t "[equiv][edge] existing test inputs reach the key, output changes -> SURVIVED (not hidden)" "$REPRO '[equiv]'" b_existinputs
b_existreach() {  # only an EXISTING test (through its values file) renders the list – that reaches the nindent break
  printf 'extra: [a]\n' > "$A/charts/app/tests/extra-on.yaml"
  cat >> "$A/charts/app/tests/base_test.yaml" <<'EOF2'
  - it: existing extra on
    values: [extra-on.yaml]
    asserts:
      - exists: {path: data.extra}
EOF2
  vt "$(suite a "$GOOD_NOEXTRA" "$GOOD_MODE")"
  want '[.mutations[] | select(.kind == "number" and .line == 12) | .status]' '["NO OUTPUT CHANGE"]' "the existing test's inputs (values file) are an input set: the break is reached and renders the same YAML"; }
t "[equiv][edge] existing tests' inputs (values files too) are input sets – they can reach the code" "$REPRO '[equiv]'" b_existreach
b_chance() { vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA")"
  want '[.mutations[] | select(.status == "NO OUTPUT CHANGE")] | length > 0' 'true' "random tls.crt (chance) in the output must not stop the comparison"
  want '[.mutations[] | select(.kind == "with-empty") | .status]' '["KILLED"]' "and chance never makes a real change look equal"; }
t "[equiv][edge] random output (randAlphaNum) is masked, real changes still seen" "$REPRO '[equiv]'" b_chance

# ======================================================= check 4 blocks ===
k_sides() { vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT")"
  want '[.blocks[] | select(.line == 10) | [.side, .status]] | sort' '[["1","covered"],["N","covered"]]' "both sides of the new with are taken"
  want '[.blocks[] | select(.line == 14) | .why]' '["holds changed line 16"]' "the new port line sits inside the unchanged if: only its side is needed"
  want '[.blocks[] | select(.line == 14) | .status]' '["covered"]' "the port test takes it"; }
t "[blocks] changed block: every side; changed line in an unchanged block: the side holding it" "$REPRO '[blocks]'" k_sides
k_gap() { vt "$(suite a "$GOOD_EXTRA")"   # every accepted test sets extra (any test rendering the default would take side N)
  want '[.blocks[] | select(.line == 10 and .side == "N") | .status]' '["NOT COVERED"]' "no accepted test renders without extra"
  rc 3 "an uncovered side is a gap"; }
# Situation: a good test expects a chart CRASH on a changed line (sub: null -> nil pointer), next to the good tests.
# Expect:    PASS with the test accepted – once every such test ended in ERROR "branch coverage self-check failed" (PR #62).
k_crash() {
  printf '  sub: {x: 1}\n' > "$T/sub"; sed -i "/^  port: 8080/r $T/sub" "$A/charts/app/values.yaml"
  sed -i 's/^  port: .*/&\n  deep: {{ .Values.feat.sub.x | quote }}/' "$A/charts/app/templates/cm.yaml"
  vt "$(suite n "$GOOD_EXTRA" "$GOOD_MODE" "$GOOD_NOEXTRA" "$GOOD_PORT" '  - it: "sub null -> crash [spec edge 1]"
    set: {feat.enabled: true, feat.sub: null}
    asserts:
      - failedTemplate: {errorPattern: "nil pointer"}' '  - it: "deep rendered [spec edge 1]"
    set: {feat.enabled: true}
    asserts:
      - equal: {path: data.deep, value: "1"}')"
  want '.errors' '[]' "a crash a test expects is no tool error"
  want '[.tests[] | select(.it | startswith("sub null")) | .status]' '["accepted"]' "the crash test proves today's behaviour"
  rc 0 "all good tests"
}
t "[blocks] accepted test that expects a chart crash (nil pointer) -> measured, no ERROR" "$REPRO '[blocks]'" k_crash
# Situation: the same with a crash helm-unittest prints on one line (len of null, PR #62 groups: null). Expect: PASS too.
k_crash_line() {
  printf '  sub: {x: 1}\n' > "$T/sub"; sed -i "/^  port: 8080/r $T/sub" "$A/charts/app/values.yaml"
  sed -i 's/^  port: .*/&\n  deep: {{ len .Values.feat.sub | quote }}/' "$A/charts/app/templates/cm.yaml"
  vt "$(suite n "$GOOD_EXTRA" "$GOOD_MODE" "$GOOD_NOEXTRA" "$GOOD_PORT" '  - it: "sub null -> len fails [spec edge 1]"
    set: {feat.enabled: true, feat.sub: null}
    asserts:
      - failedTemplate: {errorPattern: "error calling len"}' '  - it: "deep rendered [spec edge 1]"
    set: {feat.enabled: true}
    asserts:
      - equal: {path: data.deep, value: "1"}')"
  want '.errors' '[]' "a crash a test expects is no tool error"
  want '[.tests[] | select(.it | startswith("sub null")) | .status]' '["accepted"]' "the crash test proves today's behaviour"
  rc 0 "all good tests"
}
t "[blocks] accepted test that expects a one-line crash (len of null) -> measured, no ERROR" "$REPRO '[blocks]'" k_crash_line
t "[blocks][neg] side of a changed block no accepted test takes -> NOT COVERED, exit 3" "$REPRO '[blocks]'" k_gap
k_onlyside() {  # a changed COMMENT inside the unchanged unrelated block: nothing to break, but its side must be taken
  sed -i 's|^  u: "1"$|  u: "1"\n{{- /* reviewed */}}|' "$A/charts/app/templates/cm.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_MODE" "$GOOD_NOEXTRA" "$GOOD_PORT")"
  want '[.blocks[] | select(.line == 18) | [.side, .status]]' '[["1","NOT COVERED"]]' "no test sets unrelated: the side holding the changed line is not taken"
  want '[.summary | .breaks == .breaks_caught, .promises_covered == .promises]' '[true,true]' "set-up: the block side is the only open item"
  rc 3 "an uncovered side alone is a gap: exit 3"; want '.result' '"GAPS"' "gap"; }
t "[blocks][neg] changed line with nothing to break (comment), side not taken -> the only gap, exit 3" "$REPRO '[blocks]'" k_onlyside
k_only() { vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT")"
  want '[.blocks[] | select(.line == 18 or .file == "_helpers.tpl")]' '[]' "D: unchanged blocks (if unrelated, the helper's if) are not listed"; }
t "[blocks][neg] blocks the PR did not touch are NOT listed (D)" "$REPRO '[blocks]'" k_only
k_rejected() { vt "$(suite a "$GOOD_EXTRA" '  - it: "no extra [spec negative 1]"
    asserts:
      - notExists: {path: data.extra}')"
  want '[.blocks[] | select(.line == 10 and .side == "N") | .status]' '["NOT COVERED"]' "a rejected test (passes on main, no baseline-same) does not count for coverage"; }
t "[blocks][neg] only ACCEPTED tests count for block coverage" "$REPRO '[blocks]'" k_rejected

# ===================================================== check 6 promises ===
q_cov() { vt "$(suite a "$GOOD_EXTRA" '  - it: "kind [spec edge 1]"
    asserts:
      - isKind: {of: ConfigMap}')"
  want '[.promises[] | select(.kind == "positive" and .n == 1) | .covered]' '[true]' "covered by an accepted test"
  want '[.promises[] | select(.kind == "edge" and .n == 1) | [.covered, .named_by_rejected]]' '[[false,["kind [spec edge 1]"]]]' "named only by a rejected test = still a gap, and that test is shown"
  want '[.promises[] | select(.kind == "positive" and .n == 2) | .covered]' '[false]' "no test names it"; }
t "[promises] covered only by an accepted test; named by a rejected one = GAP" "$REPRO '[promises]'" q_cov

# ===================================================== check 8 existing ===
e_deleted() { cat > "$A/charts/app/tests/base_test.yaml" <<'EOF'
suite: base
templates: [cm.yaml]
tests:
  - it: name is used
    set: {name: x}
    asserts:
      - equal: {path: metadata.name, value: x}
EOF
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT")"
  want '[.existing[].cases[] | [.it, .result, .issues]]' '[["feat on adds feat","WEAKENED",["deleted"]]]' "the PR deleted an existing test"
  rc 1 "a weakened existing test fails the run"; }
t "[existing][neg] PR deletes an existing test -> WEAKENED, exit 1" "$REPRO '[existing]'" e_deleted
e_loose() { sed -i 's/      - equal: {path: data.feat, value: "on"}/      - exists: {path: data.feat}/' "$A/charts/app/tests/base_test.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT")"
  want '[.existing[].cases[] | .result]' '["WEAKENED"]' "equal -> exists is a looser assert"
  want '[.existing[].cases[] | .issues[] | test("loosened: equal -> exists")]' '[true]' "named"; rc 1 "weakened"; }
t "[existing][neg] assert loosened (equal -> exists) -> WEAKENED" "$REPRO '[existing]'" e_loose
e_skip() { sed -i 's/  - it: feat on adds feat/  - it: feat on adds feat\n    skip: {reason: x}/' "$A/charts/app/tests/base_test.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT")"
  want '[.existing[].cases[] | [.result, .issues]]' '[["WEAKENED",["skipped"]]]' "skipping an existing test weakens the suite"; }
t "[existing][neg] existing test skipped -> WEAKENED" "$REPRO '[existing]'" e_skip
e_changed() { sed -i 's/value: "on"}/value: "yes"}/' "$A/charts/app/tests/base_test.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT")"
  want '[.existing[].cases[] | .result]' '["CHANGED"]' "a new expected value is a change to review, not a weakening"
  want '.summary.existing_weakened' '0' "not weakened"; }
t "[existing] expected value changed -> CHANGED (named), not WEAKENED" "$REPRO '[existing]'" e_changed
e_renamed() { sed -i 's/  - it: feat on adds feat/  - it: feat turns on the feat key/' "$A/charts/app/tests/base_test.yaml"
  vt "$(suite a "$GOOD_EXTRA" "$GOOD_NOEXTRA" "$GOOD_MODE" "$GOOD_PORT")"
  want '[.existing[].cases[]]' '[]' "same file, same inputs, same asserts – only the name changed"; rc 0 "nothing weakened"; }
t "[existing][edge] existing test renamed, same meaning -> not reported" "$REPRO '[existing]'" e_renamed
# 8b (real PR 61): an existing test that loads a values file of the CHART (../gke.yaml) which the PR changes is NOT an
# edited test – the file counts by path in check 8. A values file under tests/ or outside the chart still counts by content.
e_chartfile() {
  for side in "$B" "$A"; do
    printf 'suite: g\ntemplates: [cm.yaml]\ntests:\n  - it: uses the chart file\n    values: [../gke.yaml]\n    asserts:\n      - isKind: {of: ConfigMap}\n' > "$side/charts/app/tests/g_test.yaml"
  done
  echo 'name: g-before' > "$B/charts/app/gke.yaml"; printf 'name: g-before\nextra: [x]\n' > "$A/charts/app/gke.yaml"   # the PR changes its chart file
  vt "$(suite a "$GOOD_EXTRA")"
  want '[.existing[].cases[] | select(.it == "uses the chart file")]' '[]' "the PR changing its own chart file is not an edit of the test"
  # Jenkins #73: the tool image's realpath is busybox (no -m) – one error line per values file in the log
  ! grep -q 'realpath' <<<"$OUT" || fail_if "validator output has realpath errors (busybox realpath has no -m): $(grep -m1 realpath <<<"$OUT")"; }
t "[existing][edge] existing test loads a chart file (../gke.yaml) the PR changes -> NOT reported as changed, no realpath errors" "$REPRO '[existing]'" e_chartfile
e_testsfile() {
  for side in "$B" "$A"; do
    printf 'suite: g\ntemplates: [cm.yaml]\ntests:\n  - it: uses a tests values file\n    values: [v.yaml]\n    asserts:\n      - isKind: {of: ConfigMap}\n' > "$side/charts/app/tests/g_test.yaml"
  done
  echo 'name: one' > "$B/charts/app/tests/v.yaml"; echo 'name: two' > "$A/charts/app/tests/v.yaml"
  vt "$(suite a "$GOOD_EXTRA")"
  want '[.existing[].cases[] | select(.it == "uses a tests values file") | .result]' '["CHANGED"]' "a values file under tests/ is part of the test: still compared by content"
  mkdir -p "$B/ci" "$A/ci"; for side in "$B" "$A"; do sed -i 's#values: \[v.yaml\]#values: [../../../ci/o.yaml]#' "$side/charts/app/tests/g_test.yaml"; done
  echo 'name: one' > "$B/ci/o.yaml"; echo 'name: two' > "$A/ci/o.yaml"
  vt "$(suite a "$GOOD_EXTRA")"
  want '[.existing[].cases[] | select(.it == "uses a tests values file") | .result]' '["CHANGED"]' "a values file OUTSIDE the chart (ci/ profiles) is still compared by content"; }
t "[existing] values file under tests/ or outside the chart differs -> still CHANGED (only chart files count by path)" "$REPRO '[existing]'" e_testsfile

# =============================================================== report ===
r_out() { vt "$(suite a "$GOOD_EXTRA")"
  [ -s "$T/out/report.json" ] && [ -s "$T/out/report.txt" ] || fail_if "VALIDATE_OUT must hold report.json and report.txt"
  want '.summary | has("breaks_no_output_change") and has("breaks_not_scored") and has("breaks_caught")' 'true' "caught / no output change / not scored are kept apart"
  has "NO OUTPUT CHANGE (not scored)" "report text shows the excluded breaks apart"
  has "no output change, not scored:" "summary line counts them apart"; }
t "[report] VALIDATE_OUT writes report.json + report.txt; caught, survived and no-output-change kept apart" "$REPRO '[report]'" r_out

# ======================================================== library parts ===
l_always() { printf '{{- with .Values.a }}\nx: 1\n{{- end }}\n{{- with $v := .Values.b }}\ny: 1\n{{- end }}\n' > "$T/m.tpl"
  local on off; on=$(awk -v file=m.tpl -v mode=list -v always=1 -f "$(dirname "$SCRIPT")/lib/mutate.awk" "$T/m.tpl" | awk -F'\t' '$6 == "with-always" {print $8 "|" $9}')
  off=$(awk -v file=m.tpl -v mode=list -f "$(dirname "$SCRIPT")/lib/mutate.awk" "$T/m.tpl" | grep -c with-always)
  [ "$on" = '(.Values.a) | default (dict "mut" "mut")|.Values.a
(.Values.b) | default (dict "mut" "mut")|.Values.b' ] || fail_if "always=1 must wrap X (the value after := for a declaration), got: $on"
  [ "$off" = 0 ] || fail_if "without always=1 no with-always mutant may be listed (coverage numbers must not change), got $off"; }
t "[lib] mutate.awk with-always only with always=1; keeps X, wraps the value of := declarations" "$REPRO '[lib]'" l_always

# ================================================================= done ===
echo
echo "Validator tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
