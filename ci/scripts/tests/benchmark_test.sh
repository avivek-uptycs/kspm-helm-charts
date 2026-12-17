#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/benchmark.sh (plan piece 3 – the independent ruler) and ci/benchmark/analyzers/baseline.sh
#
# The "customer" is whoever judges the PR automation (QA lead, us after pieces 4 and 7): the benchmark must give
# the RIGHT score for every measure, with its denominator, from the hand-written answer key only – never from
# what the analyzer or generator say about themselves – and must refuse to score when the answer key is wrong.
#
# Offline and fast: every test builds a small fake upstream repo (bare git, PRs as refs/pull/<N>/head) with a
# demo chart that has two planted bugs, hand-written specs and answer key, a known-bug test file, and FAKE
# analyzer / generator scripts whose output each test sets exactly – so each expected score is known.
#   PR 1: adds values key count (template forgets quote = BUG 1), merged with a merge commit
#   PR 2: template reads .Values.mode without a default (BUG 2, no values.yaml key) + chart "other" gets only
#         a new Chart.yaml version and icon (metadata only), squash-merged
#   PR 3: changes the default of greeting
#
# Run (from the repo root, inside the CI tool image):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/benchmark_test.sh            # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of benchmark.sh> / RUN_ANALYZER=<copy of baseline.sh> run the tests against that copy
# (used by benchmark_breaks.sh).
# Each test: Situation, Expect (+ why), Repro.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/benchmark.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/benchmark.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-ci/scripts/benchmark.sh}")
ANALYZER_REAL=$(cd "$(dirname "${RUN_ANALYZER:-$REPO/ci/benchmark/analyzers/baseline.sh}")" && pwd)/$(basename "${RUN_ANALYZER:-baseline.sh}")
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"

# ---------------------------------------------------------------- fixture ---
# build_fixture <dir>: upstream.git, specs/, kb/, key.yaml, fake/ (analyzer.sh, generator.sh, outputs)
build_fixture() {
  local F=$1 w=$1/work
  mkdir -p "$w" "$F/specs" "$F/kb/demo/tests" "$F/fake" "$F/fixes"
  git init -q -b main "$w"; cd "$w" || exit 1
  mkdir -p charts/demo/templates charts/other/templates
  printf 'apiVersion: v2\nname: demo\nversion: 0.1.0\n' > charts/demo/Chart.yaml
  printf 'greeting: hello\nlabels: {}\n' > charts/demo/values.yaml
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: demo\ndata:\n  greeting: {{ .Values.greeting | quote }}\n' > charts/demo/templates/cm.yaml
  printf 'apiVersion: v2\nname: other\nversion: 1.0.0\n' > charts/other/Chart.yaml
  printf 'x: 1\n' > charts/other/values.yaml
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: other\ndata:\n  x: "{{ .Values.x }}"\n' > charts/other/templates/cm.yaml
  echo 0 > charts/demo/PR.md
  git add -A; git commit -qm base; B0=$(git rev-parse HEAD)
  # PR 1 (merge commit): count key, template without quote = BUG 1
  git checkout -qb pr1; echo 1 > charts/demo/PR.md
  printf 'greeting: hello\nlabels: {}\ncount: "4"\n' > charts/demo/values.yaml
  printf '  count: {{ .Values.count }}\n' >> charts/demo/templates/cm.yaml
  git commit -qam pr1; P1=$(git rev-parse HEAD)
  git checkout -q main; git merge -q --no-ff -m "merge pr1" pr1
  # PR 2 (squash): .Values.mode without default = BUG 2, other: version + icon only
  B2=$(git rev-parse HEAD); git checkout -qb pr2; echo 2 > charts/demo/PR.md
  # four lines between count and mode: the two fixes' diff contexts must not overlap (every fix applies with the others)
  printf '  f1: "1"\n  f2: "2"\n  f3: "3"\n  f4: "4"\n  mode: {{ .Values.mode | quote }}\n' >> charts/demo/templates/cm.yaml
  printf 'apiVersion: v2\nname: other\nversion: 1.0.1\nicon: https://example.com/i.png\n' > charts/other/Chart.yaml
  git commit -qam pr2; P2=$(git rev-parse HEAD)
  git checkout -q main; git checkout -q pr2 -- charts; git commit -qm "pr2 (squashed)"
  # PR 3: greeting default
  B3=$(git rev-parse HEAD); git checkout -qb pr3; echo 3 > charts/demo/PR.md
  sed -i 's/greeting: hello/greeting: hi/' charts/demo/values.yaml
  git commit -qam pr3; P3=$(git rev-parse HEAD)
  git checkout -q main; git merge -q --no-ff -m "merge pr3" pr3; MAINC=$(git rev-parse HEAD)
  git clone -q --bare "$w" "$F/upstream.git"
  git -C "$F/upstream.git" update-ref refs/pull/1/head "$P1"; git -C "$F/upstream.git" update-ref refs/pull/2/head "$P2"
  git -C "$F/upstream.git" update-ref refs/pull/3/head "$P3"
  # fixes (against main)
  cp -r "$w" "$F/fx"; cd "$F/fx" || exit 1
  sed -i 's/  count: {{ .Values.count }}/  count: {{ .Values.count | quote }}/' charts/demo/templates/cm.yaml; git diff > "$F/fixes/bug-1.patch"; git checkout -q -- .
  sed -i 's/  mode: {{ .Values.mode | quote }}/  mode: {{ .Values.mode | default "auto" | quote }}/' charts/demo/templates/cm.yaml; git diff > "$F/fixes/bug-2.patch"
  cd "$REPO" || exit 1; rm -rf "$F/fx" "$w"
  cat > "$F/kb/demo/tests/known_bugs_test.yaml" <<'EOF'
suite: demo known bugs
templates: [templates/cm.yaml]
tests:
  - it: "[BUG] count must stay the string 4"
    skip: {reason: "KNOWN BUG 1"}
    asserts:
      - equal: {path: data.count, value: "4"}
  - it: "[BUG] mode defaults to auto"
    skip: {reason: "KNOWN BUG 2"}
    asserts:
      - equal: {path: data.mode, value: auto}
  - it: "greeting is rendered (not a bug, passes everywhere)"
    asserts:
      - exists: {path: data.greeting}
EOF
  cat > "$F/key.yaml" <<EOF
repo: file://$F/upstream.git
main: $MAINC
prs:
  - {pr: 1, before: $B0, after: $P1, merged: merge-commit, metadata_only: []}
  - {pr: 2, before: $B2, after: $P2, merged: squash-or-rebase, metadata_only: [other]}
  - {pr: 3, before: $B3, after: $P3, merged: merge-commit, metadata_only: []}
bugs:
  - id: 1
    title: "count not quoted"
    pr: 1
    evidence: "fixture"
    fix: fixes/bug-1.patch
    tests: ["demo: [BUG] count must stay the string 4"]
  - id: 2
    title: "mode has no default"
    pr: 2
    evidence: "fixture"
    fix: fixes/bug-2.patch
    tests: ["demo: [BUG] mode defaults to auto"]
not_testable:
  - {id: 9, reason: "needs a real cluster"}
EOF
  spec 1 feature demo.count count    2 1 1
  spec 2 bugfix  demo.mode  mode     1 1 0
  spec 3 feature demo.greet greeting 1 0 1
  # fake analyzer: answer per PR from fake/analysis-<N>.json (PR number from charts/demo/PR.md, *.md is ignored
  # by every rule); fake/analysis-<N>.crash -> exit 1
  cat > "$F/fake/analyzer.sh" <<'EOF'
#!/usr/bin/env bash
n=$(cat "$2/charts/demo/PR.md"); d=$(dirname "$0")
[ -f "$d/analysis-$n.crash" ] && { echo "boom" >&2; exit 1; }
cat "$d/analysis-$n.json"
EOF
  # fake generator: copies fake/gen-<N>-<chart>.yaml to OUT_DIR/<chart>_test.yaml; fake/gen-<N>.rc = exit code,
  # fake/gen-<N>.sleep = seconds to sleep first (timeout test)
  cat > "$F/fake/generator.sh" <<'EOF'
#!/usr/bin/env bash
d=$(dirname "$0"); n=$(yq .pr "$1")
[ -f "$d/gen-$n.sleep" ] && sleep "$(cat "$d/gen-$n.sleep")"
mkdir -p "$OUT_DIR"
for f in "$d"/gen-"$n"-*.yaml; do [ -f "$f" ] || continue; c=${f##*/gen-$n-}; cp "$f" "$OUT_DIR/${c%.yaml}_test.yaml"; done
[ -f "$d/gen-$n.rc" ] && { echo "ERROR: fake generator failed for PR $n"; exit "$(cat "$d/gen-$n.rc")"; }
echo "DONE"
EOF
  chmod +x "$F/fake/analyzer.sh" "$F/fake/generator.sh"
  # default: the analyzer is right everywhere
  echo '{"charts":["demo"],"values_keys":{"demo":["count"]},"feature":"demo.count"}' > "$F/fake/analysis-1.json"
  echo '{"charts":["demo"],"values_keys":{"demo":["mode"]},"feature":"demo.mode"}' > "$F/fake/analysis-2.json"
  echo '{"charts":["demo"],"values_keys":{"demo":["greeting"]},"feature":"demo.greet"}' > "$F/fake/analysis-3.json"
  # default generated tests: PR 1 -> one catching, one lock-in, one broken, one neutral (all tagged);
  # PR 2 -> one test that passes everywhere (misses bug 2); PR 3 -> none
  cat > "$F/fake/gen-1-demo.yaml" <<'EOF'
suite: gen pr-1
templates: [templates/cm.yaml]
# a tag outside an it: line does not count: [spec negative 1]
tests:
  - it: "count set -> string [spec positive 1]"
    set: {count: "4"}
    asserts:
      - equal: {path: data.count, value: "4"}
  - it: "count as rendered today [spec positive 2]"
    set: {count: "4"}
    asserts:
      - equal: {path: data.count, value: 4}
  - it: "broken test [spec positive 1]"
    asserts:
      - equal: {path: data.nothere, value: x}
  - it: "greeting there [spec edge 1] [spec edge 9]"
    asserts:
      - exists: {path: data.greeting}
EOF
  cat > "$F/fake/gen-2-demo.yaml" <<'EOF'
suite: gen pr-2
templates: [templates/cm.yaml]
tests:
  - it: "mode key exists [spec negative 1]"
    asserts:
      - exists: {path: data.greeting}
EOF
}
# spec <N> <type> <feature> <values key> <#positive> <#negative> <#edge>  (lists in flow style: ["p1", "p2"])
spec() {
  ylist() { local i out=""; for i in $(seq 1 "$2"); do out+="${out:+, }\"$1$i\""; done; echo "[$out]"; }
  { echo "pr: $1"; echo "jira: none"; echo "type: $2"; echo "title: \"fixture PR $1\""; echo "charts: [demo]"
    echo "feature: $3"; echo "values_keys:"; echo "  demo: [$4]"; echo "expected_behavior:"
    echo "  positive: $(ylist p "$5")"; echo "  negative: $(ylist n "$6")"; echo "  edge: $(ylist e "$7")"; } > "$F/specs/pr-$1.yaml"
}

FIX0=$(mktemp -d); F=$FIX0; build_fixture "$FIX0" > /dev/null 2>&1 || { echo "ERROR: could not build the fixture" >&2; exit 2; }
trap 'rm -rf "$FIX0"' EXIT

# ---------------------------------------------------------------- helpers ---
bench() {  # bench <args...>: runs the script against the fixture copy $F
  OUT=$(cd "$REPO" && BENCH_FILE=$F/key.yaml SPEC_DIR=$F/specs BENCH_KB_DIR=$F/kb BENCH_REPO=$F/upstream.git \
        ANALYZER=$F/fake/analyzer.sh GENERATOR=$F/fake/generator.sh BENCH_OUT=$F/out BENCH_JOBS=2 "$SCRIPT" "$@" 2>&1); RC=$?
  J=$F/out/benchmark.json
}
jqv()          { jq -r "$1" "$J" 2>/dev/null; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_jq()      { local got; got=$(jqv "$1"); [ "$got" = "$2" ] || ERR+="  - $1: expected $2, got ${got:-<nothing>}"$'\n'; }
want_no_result() { [ ! -e "$F/out/benchmark.json" ] || ERR+="  - nothing may be scored, but $F/out/benchmark.json exists"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; F=$(mktemp -d); cp -a "$FIX0/." "$F/"
  sed -i "s|file://$FIX0/|file://$F/|" "$F/key.yaml"
  "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output (last 25 lines):"; tail -25 <<<"$OUT" | sed 's/^/    | /'
  fi
  rm -rf "$F"
}

# ============================================================ ANSWER KEY ===

# Situation: a correct answer key. Expect: check proves it (both bugs fail on main and with only that bug,
# pass with every fix), exit 0, nothing scored.
test_check_ok() {
  bench check
  want_rc 0; want_text "ok    3 PRs with a spec, 2 known bugs"; want_text "metadata-only charts match the code (1 found)"
  want_text "2 bugs: every bug test fails on main and with only its bug present, and passes with every fix"
  want_text "ANSWER KEY OK – nothing scored"; want_no_result
}
t "[key] correct answer key -> check exit 0, both bugs proven, nothing scored" "benchmark.sh check" test_check_ok

# Situation: spec for PR 2 missing / says pr: 7. Expect: exit 2, nothing scored (a score without its answer is wrong).
test_spec_missing() { rm "$F/specs/pr-2.yaml"; bench run; want_rc 2; want_text "spec $F/specs/pr-2.yaml missing"; want_no_result; }
t "[key][neg] spec of a pinned PR missing -> exit 2, nothing scored" "rm ci/specs/pr-2.yaml; benchmark.sh run" test_spec_missing
test_spec_wrong_pr() { sed -i 's/^pr: 2/pr: 7/' "$F/specs/pr-2.yaml"; bench run; want_rc 2; want_text "needs pr: 2"; want_no_result; }
t "[key][neg] spec file pr-2.yaml says pr: 7 -> exit 2" "edit pr: in a spec; benchmark.sh run" test_spec_wrong_pr

# Situation: a pinned commit is not in the upstream repo (history rewritten). Expect: exit 2 'must be re-pinned'.
test_pin_missing() {
  local p1; p1=$(yq '.prs[0].after' "$F/key.yaml"); sed -i "s/after: $p1/after: $(printf 'a%.0s' {1..40})/" "$F/key.yaml"
  bench run; want_rc 2; want_text "pinned commit(s) not in"; want_text "must be re-pinned"; want_no_result
}
t "[key][neg] pinned commit not in upstream -> exit 2 're-pinned'" "set an after: to a commit that does not exist" test_pin_missing

# Situation: pinned metadata_only of PR 2 says [] but the code changes only version + icon of chart other.
# Expect: exit 2 – the recorded metadata-only charts must match the code (requirement 4: recorded, checked).
test_metadata_pin_wrong() {
  sed -i 's/metadata_only: \[other\]/metadata_only: []/' "$F/key.yaml"
  bench run; want_rc 2; want_text 'PR 2: pinned metadata_only [], the code says ["other"]'; want_no_result
}
t "[key][neg][meta] pinned metadata_only differs from the code -> exit 2" "metadata_only: [] for PR 2" test_metadata_pin_wrong

# Situation: the bug's test name points at a test that PASSES on main (not a bug). Expect: exit 2, the key is
# wrong – a bug that cannot be shown would make 'caught' meaningless.
test_bug_test_passes_on_main() {
  sed -i 's/"demo: \[BUG\] mode defaults to auto"/"demo: greeting is rendered (not a bug, passes everywhere)"/' "$F/key.yaml"
  bench run; want_rc 2; want_text "bug 2: \"demo: greeting is rendered (not a bug, passes everywhere)\" must FAIL on main, FAIL with only bug 2 present and PASS with every fix – got pass / pass / pass"
  want_no_result
}
t "[key][neg][bugs] bug test passes on the buggy chart -> exit 2, key wrong" "point a bug at a passing test" test_bug_test_passes_on_main

# Situation: the fix does not fix (empty patch). Expect: exit 2 (test still fails with every fix).
test_fix_does_not_fix() {
  sed -i 's/default "auto"/default "manual"/' "$F/fixes/bug-2.patch"
  bench run; want_rc 2; want_text "got fail / fail / fail"; want_no_result
}
t "[key][neg][bugs] fix does not make the bug test pass -> exit 2" "change the fix so the test still fails" test_fix_does_not_fix

# Situation: a fix does not apply to main. Expect: exit 2 naming the fix.
test_fix_not_applying() {
  sed -i 's/greeting: {{ .Values.greeting | quote }}/greeting: SOMETHING ELSE/' "$F/fixes/bug-1.patch"
  printf -- '--- a/charts/demo/templates/cm.yaml\n+++ b/charts/demo/templates/cm.yaml\n@@ -1,1 +1,1 @@\n-nothing like this\n+x\n' > "$F/fixes/bug-1.patch"
  bench run; want_rc 2; want_text "fix fixes/bug-1.patch does not apply to main"; want_no_result
}
t "[key][neg][bugs] fix does not apply -> exit 2" "a patch whose context is not in main" test_fix_not_applying

# Situation: bug test name does not exist in the known-bug file. Expect: exit 2 (got missing).
test_bug_test_missing() {
  sed -i 's/count must stay the string 4"\]/count must stay the string FOUR"]/' "$F/key.yaml"
  bench run; want_rc 2; want_text "got missing / missing / missing"; want_no_result
}
t "[key][neg][bugs] bug test name not in the known-bug file -> exit 2" "misspell a test name" test_bug_test_missing

# Situation: answer key shape errors. Expect: exit 2 with every problem listed.
test_key_shape() {
  sed -i 's/{pr: 3,/{pr: 1,/; s/^  - id: 2$/  - id: 1/; s/^    pr: 2$/    pr: 5/' "$F/key.yaml"
  bench run; want_rc 2; want_text "prs: PR 1 is listed twice"; want_text "bugs: id 1 is listed twice"; want_text "names PR 5, which is not in prs"
  want_text "the answer key is wrong – nothing scored"; want_no_result
}
t "[key][neg] duplicate PR / duplicate bug / bug of an unknown PR -> exit 2, all listed" "edit key.yaml" test_key_shape
test_bad_bench_prs() { BENCH_PRS="1 8" bench run; want_rc 2; want_text "BENCH_PRS: PR 8 is not in the answer key"; }
t "[key][neg] BENCH_PRS names a PR that is not in the key -> exit 2" "BENCH_PRS='1 8'" test_bad_bench_prs
test_usage() {
  bench; want_rc 2; want_text "Usage"; bench nonsense; want_rc 2; bench run extra; want_rc 2
  BENCH_MUTATIONS=yes bench run; want_rc 2; want_text "BENCH_MUTATIONS must be 0 or 1"
}
t "[neg] no mode / unknown mode / extra argument / bad BENCH_MUTATIONS -> exit 2" "benchmark.sh" test_usage

# ============================================================== SCORING ===

# Situation: analyzer right everywhere, default generated tests. Expect: every measure exactly:
#   1a 3/3, 1b 3/3, 2 3/3; 3 spec lines: PR1 has [spec positive 1] [positive 2] [edge 1] (edge 9 out of range,
#   positive 1 twice = once) -> 3, PR2 [negative 1] -> 1, PR3 none: 4 of 8; 4 known bugs: bug 1 caught (one test
#   fails with only bug 1, passes fixed), 1 lock-in, 1 broken; bug 2 missed: 1/2; 5 not run; 6 and 7 N/A.
test_all_measures() {
  bench run
  want_rc 0
  want_jq '.measures["1a charts"] | "\(.value)/\(.of)"' "3/3"
  want_jq '.measures["1b values keys (PRs exactly right)"] | "\(.value)/\(.of) \(.keys_found)/\(.keys_expected) extra \(.extra_keys)"' "3/3 3/3 extra 0"
  want_jq '.measures["2 feature"] | "\(.value)/\(.of)"' "3/3"
  want_jq '.measures["3 spec lines with a test"] | "\(.value)/\(.of)"' "4/8"
  want_jq '.measures["3 spec lines with a test"].by_kind | "\(.positive.covered)/\(.positive.total) \(.negative.covered)/\(.negative.total) \(.edge.covered)/\(.edge.total)"' "2/4 1/2 1/2"
  want_jq '.measures["4 known bugs caught"] | "\(.value)/\(.of) lock-in \(.lock_in_tests) broken \(.broken_tests)"' "1/2 lock-in 1 broken 1"
  want_jq '.bugs[0].catching[0]' "demo: count set -> string [spec positive 1]"
  want_jq '.bugs[0].lock_in[0]' "demo: count as rendered today [spec positive 2]"
  want_jq '.bugs[1].caught' "false"
  want_jq '.measures["5 changed-code mutations caught by generated tests"].status' "n/a"
  want_jq '.measures["6 bad tests rejected by the validator"].status' "n/a"
  want_jq '.measures["7 wrong PASS on live PRs"].status' "n/a"
  want_jq '.measures["4 known bugs caught"].not_testable[0].id' "9"
  want_text "1a charts right                    3/3 (100%)"; want_text "4  known bugs caught               1/2 (50%)"
  want_text "bug  1 (PR 1): CAUGHT by 1 test(s); 1 generated test(s) FAIL on the fixed chart and PASS with the bug (they lock the bug in); 1 fail on both (broken tests)"
  want_text "bug  2 (PR 2): missed – 1 generated tests, none fails on the bug and passes on the fix"
  want_text "5  changed-code mutations caught   N/A – not run (BENCH_MUTATIONS=1)"
  want_text "6  bad tests rejected              N/A – no validator yet (piece 5)"
  want_text "7  wrong PASS on live PRs          N/A – measured in the live dry run (piece 10)"
  want_text "N/A (no unit test): bug 9"
  want_text "there is no overall score"; want_no_text "overall score:"
}
t "[score] analyzer right, default tests -> every measure exact (3/3 3/3 3/3, lines 4/8, bugs 1/2, 5-7 N/A)" "benchmark.sh run on the fixture" test_all_measures

# Situation: the analyzer names an extra chart for PR 3. Expect: 1a 2/3, PR 3 listed as wrong; other measures
# unchanged (each measure on its own).
test_wrong_chart() {
  echo '{"charts":["demo","other"],"values_keys":{"demo":["greeting"]},"feature":"demo.greet"}' > "$F/fake/analysis-3.json"
  bench run
  want_jq '.measures["1a charts"] | "\(.value)/\(.of) \(.wrong)"' "2/3 [3]"
  want_jq '.measures["2 feature"].value' "3"
  want_text "wrong: PR 3 (spec demo, found demo,other)"
}
t "[score][charts] extra chart on PR 3 -> charts 2/3, PR 3 wrong, feature still 3/3" "analysis-3.json with charts demo,other" test_wrong_chart

# Situation: PR 1 analyzer misses count and adds 'colour'; PR 3 reports greeting.text (a deeper key of the spec
# key greeting – counts as found). Expect: keys found 2/3, extra 1, PRs exactly right 2/3 (PR 1 wrong).
test_keys() {
  echo '{"charts":["demo"],"values_keys":{"demo":["colour"]},"feature":"demo.count"}' > "$F/fake/analysis-1.json"
  echo '{"charts":["demo"],"values_keys":{"demo":["greeting.text"]},"feature":"demo.greet"}' > "$F/fake/analysis-3.json"
  bench run
  want_jq '.measures["1b values keys (PRs exactly right)"] | "\(.value)/\(.of) \(.keys_found)/\(.keys_expected) extra \(.extra_keys)"' "2/3 2/3 extra 1"
  want_jq '.prs[0].keys.missing[0]' "demo:count"; want_jq '.prs[0].keys.extra[0]' "demo:colour"
  want_jq '.prs[2].keys.ok' "true"
  want_text "keys missing: demo:count"; want_text "keys extra:   demo:colour"
}
t "[score][keys] missed key + extra key + deeper key -> found 2/3, extra 1, 2/3 PRs right" "analysis files with colour / greeting.text" test_keys

# Situation: spec of PR 3 lists no key, analyzer reports greeting. Expect: PR 3 keys wrong (extra), listed under
# PRs whose spec lists no key; keys_expected 2.
test_no_keys_in_spec() {
  sed -i '/^  demo: \[greeting\]$/d; s/^values_keys:$/values_keys: {}/' "$F/specs/pr-3.yaml"
  bench run
  want_jq '.measures["1b values keys (PRs exactly right)"] | "\(.value)/\(.of) \(.keys_expected) \(.prs_without_keys_in_spec)"' "2/3 2 [3]"
  want_jq '.prs[2].keys.extra[0]' "demo:greeting"
}
t "[score][keys][edge] spec lists no key, analyzer reports one -> PR wrong, denominator 2 keys" "values_keys: {} in pr-3.yaml" test_no_keys_in_spec

# Situation: the analyzer crashes on PR 2. Expect: PR 2 wrong in 1a, 1b, 2 with the error recorded; PRs 1 and 3
# still right; no crash of the benchmark.
test_analyzer_crash() {
  touch "$F/fake/analysis-2.crash"; bench run
  want_rc 0
  want_jq '.measures["1a charts"].value' "2"; want_jq '.measures["2 feature"].value' "2"
  want_jq '.prs[1].analyzer_error | startswith("analyzer gave no valid result")' "true"
  want_jq '.prs[0].charts.ok' "true"
}
t "[score][neg] analyzer crashes on one PR -> that PR wrong everywhere, error recorded, others scored" "analysis-2.crash" test_analyzer_crash
test_analyzer_garbage() {
  # only charts is wrong (a string): values_keys and feature are fine, so the charts check alone must reject it
  echo '{"charts":"demo","values_keys":{"demo":["mode"]},"feature":"demo.mode"}' > "$F/fake/analysis-2.json"; bench run
  want_rc 0; want_jq '.prs[1].analyzer_error | startswith("analyzer gave no valid result")' "true"
}
t "[score][neg] analyzer prints JSON of the wrong shape (charts a string) -> treated as no result" "analysis-2.json with \"charts\":\"demo\"" test_analyzer_garbage

# Situation: the generator fails for PR 1 (exit 1) but wrote its tests. Expect: generator status failed with its
# ERROR line; the known-bug result still comes from the tests (bug 1 caught) – the answer key decides, not the
# generator's exit code.
test_generator_failed_tests_still_run() {
  echo 1 > "$F/fake/gen-1.rc"; bench run
  want_jq '.prs[0].generator | "\(.status) \(.error)"' "failed ERROR: fake generator failed for PR 1"
  want_jq '.bugs[0].caught' "true"; want_jq '.bugs[0].generator' "failed"
  want_text "PR 1 failed"
}
t "[score][bugs] generator exits 1 but wrote tests -> status failed, tests still judged (bug 1 caught)" "gen-1.rc = 1" test_generator_failed_tests_still_run

# Situation: the generator writes nothing for PR 1. Expect: bug 1 missed – 'no test generated'; 0/2.
test_no_tests_generated() {
  rm "$F/fake/gen-1-demo.yaml"; bench run
  want_jq '.measures["4 known bugs caught"].value' "0"; want_text "bug  1 (PR 1): missed – no test generated"
}
t "[score][bugs] no test generated for the bug's PR -> missed 'no test generated'" "remove gen-1-demo.yaml" test_no_tests_generated

# Situation: the only catching test is changed to pass on both (not a catch). Expect: bug 1 missed.
test_pass_both_is_not_a_catch() {
  sed -i 's/      - equal: {path: data.count, value: "4"}/      - exists: {path: data.count}/' "$F/fake/gen-1-demo.yaml"; bench run
  want_jq '.bugs[0].caught' "false"; want_jq '.bugs[0].catching | length' "0"
}
t "[score][bugs][neg] test passes with and without the bug -> NOT caught" "catching assert -> exists" test_pass_both_is_not_a_catch

# Situation: generator hangs on PR 3 (sleep 5, BENCH_TIMEOUT=1). Expect: status timeout, benchmark still finishes.
test_generator_timeout() {
  echo 5 > "$F/fake/gen-3.sleep"; BENCH_TIMEOUT=1 bench run
  want_rc 0; want_jq '.prs[2].generator.status' "timeout"; want_jq '.prs[2].generator.error' "timeout after 1s"
}
t "[score][edge] generator hangs -> timeout recorded, run completes" "gen-3.sleep=5, BENCH_TIMEOUT=1" test_generator_timeout

# Situation: PR 2 changes chart other only in version + icon. Expect: recorded in the JSON and the report as
# metadata only (not behaviour); the spec's charts [demo] stay the answer, so a correct analyzer scores 3/3.
test_metadata_recorded() {
  bench run
  want_jq '.prs[1].charts.metadata_only.other | join(",")' "icon,version"
  want_jq '.prs[1].charts.changed_in_code | join(",")' "demo,other"
  want_text "metadata-only (recorded, not behaviour): PR 2 other (icon, version)"
}
t "[score][meta] version+icon-only chart -> recorded as metadata only, not counted as behaviour" "PR 2 of the fixture" test_metadata_recorded

# Situation: two identical runs. Expect: identical JSON (reproducible baseline – requirement 5).
test_reproducible() {
  bench run; cp "$J" "$F/first.json"; bench run
  cmp -s "$F/first.json" "$J" || fail_if "two runs on the same inputs gave different JSON: $(diff "$F/first.json" "$J" | head -5)"
  want_jq '.inputs.answer_key | length' "64"; want_jq '.inputs.analyzer_sha256 | length' "64"
}
t "[score] same inputs twice -> byte-identical JSON with input digests" "run twice, cmp" test_reproducible

# Situation: BENCH_PRS=1 2. Expect: partial marked, PR 3 not scored, bug 1 and 2 scored (their PRs are in).
test_partial() {
  BENCH_PRS="1 2" bench run
  want_jq '.partial' "true"; want_jq '.prs | length' "2"; want_text "PARTIAL RUN (BENCH_PRS)"
}
t "[score][edge] BENCH_PRS subset -> marked partial, only those PRs" "BENCH_PRS='1 2'" test_partial

# Situation: BENCH_MUTATIONS=1 with a stand-in check-coverage.sh printing the real summary format for two charts.
# Expect: unit = sum of 'by a unit test', denominator = unit + snapshot-only + survived (snapshot kills do NOT
# count for the generated tests), summary lines kept.
test_mutations_parse() {
  local C; C=$(mktemp -d); tar -C "$REPO" -cf - ci | tar -C "$C" -xf -
  cat > "$C/ci/scripts/check-coverage.sh" <<'EOF'
#!/usr/bin/env bash
echo "demo mutations: 4/5 killed (80.0%) – 5 mutants, 3 by a unit test, 1 by the snapshot check only (1 YAML, 0 formatting), 1 survived, 0 exceptions, 0 stale, 0 invalid (not scored), 0 timeout"
EOF
  chmod +x "$C/ci/scripts/check-coverage.sh"; cp "$SCRIPT" "$C/ci/scripts/benchmark.sh"
  OUT=$(cd "$C" && BENCH_MUTATIONS=1 BENCH_FILE=$F/key.yaml SPEC_DIR=$F/specs BENCH_KB_DIR=$F/kb BENCH_REPO=$F/upstream.git \
        ANALYZER=$F/fake/analyzer.sh GENERATOR=$F/fake/generator.sh BENCH_OUT=$F/out ci/scripts/benchmark.sh run 2>&1); RC=$?
  J=$F/out/benchmark.json; rm -rf "$C"
  want_rc 0
  want_jq '.measures["5 changed-code mutations caught by generated tests"] | "\(.value)/\(.of) snap \(.snapshot_only) surv \(.survived) prs \(.prs_measured)"' "9/15 snap 3 surv 3 prs 3"
  want_jq '.prs[0].mutations.summary[0] | startswith("demo mutations: 4/5 killed")' "true"
}
t "[score][mutations] summary lines parsed; snapshot-only kills not credited to generated tests" "stand-in check-coverage.sh" test_mutations_parse

# Situation: spec keys missing from the PR's own values files – PR 2's template reads mode without declaring it
# (default fixture), and in the second run PR 3's spec also lists colour, which PR 3's code does not have (a spec
# written for later code). Expect: ANSWER-KEY NOTE lists exactly those PRs and keys – never greeting or count.
test_spec_keys_not_in_pr_values() {
  bench run
  want_jq '.answer_key_notes.spec_keys_not_in_pr_values | map("\(.pr):\(.keys | join(","))") | join(" ")' "2:demo:mode"
  want_text "ANSWER-KEY NOTE: 1 spec(s) name values keys missing from the values files of that PR"
  sed -i 's/^  demo: \[greeting\]$/  demo: [greeting, colour]/' "$F/specs/pr-3.yaml"
  bench run
  want_jq '.answer_key_notes.spec_keys_not_in_pr_values | map("\(.pr):\(.keys | join(","))") | join(" ")' "2:demo:mode 3:demo:colour"
  want_text "PR 2 (demo:mode); PR 3 (demo:colour)"
}
t "[key][note] spec keys missing from the PR's own values files (undeclared / later code) -> ANSWER-KEY NOTE lists exactly those" \
  "default fixture, then values_keys demo: [greeting, colour] in pr-3.yaml" test_spec_keys_not_in_pr_values
# Situation: spec of PR 3 lists greeting.sub – a key UNDER greeting, which is a plain value (the path greeting
# exists, greeting.sub does not); spec of PR 1 lists count[].x (list-item form of the spec format).
# PR 3 also lists labels.team under labels: {} (an empty map holds keys a customer adds).
# Expect: the note lists PR 3 greeting.sub only (an existing parent alone does not make a key exist, an empty map
# does); count[].x is read
# as the list key count – present, not listed, and matched by an analyzer that reports count.
test_note_parent_and_list() {
  sed -i 's/^  demo: \[greeting\]$/  demo: [greeting.sub, labels.team]/' "$F/specs/pr-3.yaml"
  sed -i 's/^  demo: \[count\]$/  demo: ["count[].x"]/' "$F/specs/pr-1.yaml"
  bench run
  want_jq '.answer_key_notes.spec_keys_not_in_pr_values | map("\(.pr):\(.keys | join(","))") | join(" ")' "2:demo:mode 3:demo:greeting.sub"
  want_jq '.prs[0].keys | "\(.expected | join(",")) \(.ok)"' "demo:count true"
}
t "[key][note][score][keys][list] key under a plain value -> listed, under an empty map -> present; count[].x read as count" \
  "values_keys greeting.sub / count[].x" test_note_parent_and_list

test_no_note_when_aligned() {
  sed -i 's/^greeting: hello$/greeting: hello/' "$F/specs/pr-2.yaml"; sed -i 's/^  demo: \[mode\]$/  demo: []/' "$F/specs/pr-2.yaml"
  bench run; want_jq '.answer_key_notes.spec_keys_not_in_pr_values | length' "0"; want_no_text "ANSWER-KEY NOTE"
}
t "[key][note] every spec key in its PR's values files -> no ANSWER-KEY NOTE" "pr-2.yaml without the undeclared key" test_no_note_when_aligned

# ============================================================== COMPARE ===

# Situation: baseline, then a better analyzer (feature right), then a worse one (charts wrong on PR 3).
# Expect: better -> exit 0 'better'; worse -> exit 1, 'WORSE' and 'PR 3 charts: right -> wrong <- REGRESSION'.
test_compare() {
  echo '{"charts":["demo"],"values_keys":{"demo":["count"]},"feature":""}' > "$F/fake/analysis-1.json"
  bench run; cp "$J" "$F/a.json"
  echo '{"charts":["demo"],"values_keys":{"demo":["count"]},"feature":"demo.count"}' > "$F/fake/analysis-1.json"
  bench run; cp "$J" "$F/b.json"
  bench compare "$F/a.json" "$F/b.json"; want_rc 0; want_text "better  2 feature: 2/3 -> 3/3"; want_text "PR 1 feature: wrong -> right"
  want_text "RESULT: no measure got worse."
  echo '{"charts":["demo","other"],"values_keys":{"demo":["greeting"]},"feature":"demo.greet"}' > "$F/fake/analysis-3.json"
  bench run; cp "$J" "$F/c.json"
  bench compare "$F/b.json" "$F/c.json"; want_rc 1; want_text "WORSE   1a charts: 3/3 -> 2/3"
  want_text "PR 3 charts: right -> wrong   <- REGRESSION"; want_text "RESULT: 1 measure(s) got WORSE."
}
t "[compare] better run -> exit 0; worse run -> exit 1 with the regressed PR named" "run, change analyzer, run, compare" test_compare

# Situation: compare a full run with a partial one / with a run on a changed answer key / with a non-result.
# Expect: exit 3 NOT COMPARABLE (with the reason) / exit 2.
test_compare_not_comparable() {
  bench run; cp "$J" "$F/a.json"
  BENCH_PRS="1 2" bench run; cp "$J" "$F/p.json"
  bench compare "$F/a.json" "$F/p.json"; want_rc 3; want_text "one run is partial"; want_text "the PR set differs"
  sed -i 's/^  positive: \[/  positive: ["p9", /' "$F/specs/pr-3.yaml"
  bench run; cp "$J" "$F/k.json"
  bench compare "$F/a.json" "$F/k.json"; want_rc 3; want_text "the answer key changed"
  echo '{}' > "$F/x.json"; bench compare "$F/a.json" "$F/x.json"; want_rc 2
}
t "[compare][neg] partial / changed answer key -> exit 3 NOT COMPARABLE; not a result file -> exit 2" "compare a full run with BENCH_PRS / edited spec" test_compare_not_comparable

# ============================================================ ANALYZER ===
# baseline.sh – today's rules, so the baseline numbers mean what they say.
an() { OUT=$("$ANALYZER_REAL" "$@" 2>&1); RC=$?; }
mkcharts() { mkdir -p "$1/charts/c1/templates" "$1/charts/c2"; printf 'a: 1\nb: {c: x}\nl: [1, 2]\nm: {}\n' > "$1/charts/c1/values.yaml"
  echo "kind: X" > "$1/charts/c1/templates/t.yaml"; printf 'version: 1.0.0\n' > "$1/charts/c2/Chart.yaml"; }
test_analyzer_rules() {
  local B A; B=$(mktemp -d); A=$(mktemp -d); mkcharts "$B"; mkcharts "$A"
  an "$B" "$A"; want_rc 0; [ "$OUT" = '{"charts":[],"values_keys":{},"feature":""}' ] || fail_if "no change must give nothing, got $OUT"
  mkdir -p "$A/charts/c1/tests"; echo x > "$A/charts/c1/tests/x_test.yaml"; echo d > "$A/charts/c1/README.md"; echo x > "$A/charts/c1/.helmignore"
  an "$B" "$A"; [ "$(jq -c .charts <<<"$OUT")" = '[]' ] || fail_if "tests/, *.md, .helmignore must not count, got $OUT"
  printf 'a: 2\nb: {c: x, d: new}\nl: [1]\nm: {}\n' > "$A/charts/c1/values.yaml"; printf 'version: 1.0.1\n' > "$A/charts/c2/Chart.yaml"
  an "$B" "$A"
  [ "$(jq -c .charts <<<"$OUT")" = '["c1","c2"]' ] || fail_if "charts must be c1,c2 (version-only change still counts today), got $(jq -c .charts <<<"$OUT")"
  [ "$(jq -c .values_keys.c1 <<<"$OUT")" = '["a","b.d","l"]' ] || fail_if "keys must be a, b.d (added), l (list = one key), got $(jq -c .values_keys.c1 <<<"$OUT")"
  [ "$(jq -r .feature <<<"$OUT")" = "" ] || fail_if "feature must be empty"
  printf 'a: 1\nb: {c: x}\nm: {}\n' > "$A/charts/c1/values.yaml"; an "$B" "$A"
  [ "$(jq -c .values_keys.c1 <<<"$OUT")" = '["l"]' ] || fail_if "a removed key counts, got $(jq -c .values_keys.c1 <<<"$OUT")"
  an "$B"; want_rc 2
  rm -rf "$B" "$A"
}
t "[analyzer] baseline rules: tests/ *.md .helmignore ignored, version-only counts, added/changed/removed keys, list = one key" "ci/benchmark/analyzers/baseline.sh <before> <after>" test_analyzer_rules

# ---------------------------------------------------------------- summary ---
echo
echo "Benchmark tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
