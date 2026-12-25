#!/usr/bin/env bash
# =============================================================================
# Proves the validator tests can FAIL: breaks ci/scripts/validate-tests.sh and the library parts it uses
# (lib/mutate.awk always=1, lib/branch-cov.awk bytest=, lib/test-meaning.jq) on purpose, one rule at a time, in a COPY of ci/scripts
# (the real scripts are never touched), and runs the tests that must notice it. Every break must be CAUGHT – a
# rule no test guards could silently accept a bad test, reject a good one or hide an untested change.
#
# Run (from the repo root, ~25 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/validate-tests_breaks.sh          # add a part of a break description to run only those
# =============================================================================
set -uo pipefail
TESTS=ci/scripts/tests/validate-tests_test.sh
[ -f ci/scripts/validate-tests.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
ONLY=${1:-}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()
# PART / PARTS: run only every PARTS-th break, e.g. PARTS=4 PART=0..3 in four containers at the same time (default: all)
PART=${PART:-0}; PARTS=${PARTS:-1}; K=0
mine() { K=$((K + 1)); [ $((K % PARTS)) = "$PART" ]; }

# brk <what it breaks, in words> <tests to run (name part)> <file under ci/scripts> <exact old text> <new text>
# The old text must occur exactly once in that file (plain text, no regex).
brk() {
  mine || return 0
  local what=$1 filter=$2 file=$3 old=$4 new=$5 src rest n=0
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  rm -rf "$TMP/s"; cp -r ci/scripts "$TMP/s"
  src=$(<"ci/scripts/$file"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$TMP/s/$file"
  RUN_SCRIPT="$TMP/s/validate-tests.sh" timeout 900 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}
V=validate-tests.sh

# ---- usage
brk "usage check removed (2 arguments accepted)" "[usage]" $V \
    '[ $# -ge 4 ] || usage' 'true || usage'
brk "spec without pr accepted" "[usage] spec without pr" $V \
    '[ -n "$PR" ] || { echo "ERROR: $SPEC has no pr" >&2; exit 2; }' 'true'
brk "argument without <chart>: accepted" "[usage] test argument" $V \
    '[ "$chart" != "$arg" ] && [ -n "$chart" ] ||' 'true ||'
# ---- check 1 format
brk "test without a spec tag accepted" "[format][neg] test names no spec line" $V \
    'elif ($tags | length) == 0 then' 'elif false then'
brk "test naming two spec lines accepted" "[format][neg] test names two" $V \
    'elif ($tags | length) > 1 then' 'elif false then'
brk "spec line the spec does not have accepted" "[format][neg] [spec positive 7]" $V \
    'elif (($sp[$tags[0].kind] // []) | length) < $tags[0].n or $tags[0].n < 1 then' 'elif false then'
brk "[spec positive 0] accepted (lines count from 1)" "[format][edge] [spec positive 0]" $V \
    ' or $tags[0].n < 1 then' ' then'
brk "[baseline-same] allowed on a positive line" "[format][neg] [baseline-same] on a positive" $V \
    'elif $bs and $tags[0].kind == "positive" then' 'elif false then'
brk "test without asserts not caught by check 1" "[format][neg] test without asserts" $V \
    'elif (($c.asserts // []) | length) == 0 then' 'elif false then'
brk "skipped test case accepted" "[format][neg] skipped test" $V \
    'elif $c | has("skip") then' 'elif false then'
brk "skipped suite not rejected as a whole" "[format][neg] whole suite skipped" $V \
    'elif has("skip") then {file: "the whole suite is skipped"}' 'elif false then {file: "the whole suite is skipped"}'
brk "missing template not caught" "[format][neg] test names a template" $V \
    'elif $miss != [] then' 'elif false then'
brk "suite without tests: accepted as a suite" "[format][neg] YAML that is not a suite" $V \
    'if (type != "object") or ((.tests | type) != "array") or (.tests | length) == 0 then' 'if false then'
brk "chart missing in the PR not caught" "[format][neg] chart not in the PR" $V \
    'if [ ! -d "$A/charts/$chart" ]; then fmt=' 'if false; then fmt='
# ---- chart crashes in the branch measurement (lib/branch-raw.awk, lib/coverage-branches.sh)
brk "chart crash not understood by the parser (every such draft: ERROR)" "chart crash" lib/branch-raw.awk \
    'if ($0 ~ /^\t\tError: [^ ]+\/templates\/' 'if (0 && $0 ~ /^\t\tError: [^ ]+\/templates\/'
brk "one-line crash not understood by the parser" "one-line crash" lib/branch-raw.awk \
    'if ($0 ~ /^\t\tError: template: ' 'if (0 && $0 ~ /^\t\tError: template: '
brk "expected crash not counted as a failure" "chart crash" lib/coverage-branches.sh \
    '{if ($1=="E" || $1=="K") e[$2]=1; next}' '{if ($1=="E") e[$2]=1; next}'
# ---- check 7 duplicates
brk "reader: test values file after the suite set again (not helm-unittest's order)" "[dup] suite set + test values file" lib/test-meaning.jq \
    'valuesof($s.values) + valuesof($c.values) + ($s.set | flatmap) + ($c.set | flatmap)' 'valuesof($s.values) + ($s.set | flatmap) + valuesof($c.values) + ($c.set | flatmap)'
brk "duplicate = same inputs only (asserts ignored)" "[dup][neg] same inputs but one more assert" $V \
    'and all($a.asserts[]; . as $x | $b.asserts | index([$x]) != null);' 'and true;'
brk "duplicate ignores inputs" "[dup][neg] same assert, different inputs" $V \
    'def dup($a; $b): $a.inputs == $b.inputs and' 'def dup($a; $b): true and'
brk "duplicates among the NEW tests not found" "[dup] same meaning written another way" $V \
    '| select(dup($m; $om)) | "new \($o.src): \($o.it)"' '| select(false) | "new \($o.src): \($o.it)"'
brk "duplicate of an EXISTING test not found" "[dup] new test = subset" $V \
    '| select(.chart == $c.chart) | select(dup($m; .)) |' '| select(.chart == $c.chart) | select(false) |'
brk "duplicate counted as a rejection (fails the run)" "[dup] same meaning written another way" $V \
    '.[$k] += {status: "duplicate", check: 7,' '.[$k] += {status: "rejected", check: 7,'
# ---- checks 2 + 3
brk "test failing on the PR code accepted" "[pr]" $V \
    'if $pr != "pass" then . + {status: "rejected", check: 2,' 'if false then . + {status: "rejected", check: 2,'
brk "test passing on main accepted" "[main][neg] test passes on main" $V \
    'elif $mn == "pass" and (.baseline_same | not) then' 'elif false then'
brk "[baseline-same] test failing on main accepted" "[main][neg] [baseline-same] test that FAILS" $V \
    'elif $mn != "pass" and .baseline_same then' 'elif false then'
brk "chart new in the PR: tests count as passing on main" "[main][edge] chart created" $V \
    '| "\(.vid)\tfail"' '| "\(.vid)\tpass"'
brk "install keeps no test (test entries read from the wrong input)" "[breaks] four good" $V \
    '(.key | tostring) as $i | select($k | has($i))' 'select($k | has(.key | tostring))'
# ---- check 5 breaks
brk "test catching no break accepted" "[breaks][neg] test that fails on main but catches no break" $V \
    'elif $n > 0 and ($k | length) == 0 then' 'elif false then'
brk "crash test never gets its second run" "[breaks][crash]" $V \
    'if $n > 0 and ($k | length) == 0 and crashonly' 'if false and crashonly'
brk "every test that catches nothing gets the second run" "[breaks][crash]" $V \
    'and crashonly and (.baseline_same' 'and (.baseline_same'
brk "a crash main has too is accepted" "[breaks][crash]" $V \
    'elif $rev[.vid] == "fail" then' 'elif true then'
brk "the PR's change is not taken out for the second run" "[breaks][crash]" $V \
    'cp -r "$B/charts/$c/templates" "$R/charts/$c/"' 'cp -r "$A/charts/$c/templates" "$R/charts/$c/"'
brk "every break counted as survived (killers ignored)" "[breaks] four good" $V \
    'if [ -z "$killers" ]; then' 'if true; then'
brk "changed values defaults not broken" "[breaks] four good" $V \
    '| select($new != $old)' '| select(false)'
brk "A: always-true break not requested by the validator" "[breaks] with-always break (A)" $V \
    '-v blob="$blob" -v always=1 -f "$LIB/mutate.awk"' '-v blob="$blob" -f "$LIB/mutate.awk"'
brk "A: mutate.awk ignores always=1" "with-always" lib/mutate.awk \
    '      if (always) {' '      if (0) {'
brk "A: := declaration wrapped whole (breaks the variable)" "[lib]" lib/mutate.awk \
    '        if (q > 0) { r = substr(cond, q + 2); rl = match(r, /[^ \t\n]/); r = substr(r, rl)' \
    '        if (0) { r = substr(cond, q + 2); rl = match(r, /[^ \t\n]/); r = substr(r, rl)'
brk "A: always-true break keeps the block skipped (no default)" "with-always" lib/mutate.awk \
    '"with-always", helper, "(" cond ") | default (dict \"mut\" \"mut\")", cond, act)' \
    '"with-always", helper, "(" cond ") | default \"\"", cond, act)'
# ---- B/C no output change
brk "B/C: no-output-change check never run" "[equiv] reached formatting" $V \
    'if why=$(eq_check "$CH" "$cd" "$kind" "$T/mw$n.eq" "$a1"); then' 'if false; then'
brk "B/C: output not compared (every survivor = no output change)" "[equiv][edge] existing test inputs reach" $V \
    "clean(\$a[0]) == clean(\$m[0])' > /dev/null || return 1" "clean(\$a[0]) == clean(\$m[0])' > /dev/null || true"
brk "B: template break never reached still called no output change" "[equiv][neg] same break NOT reached" $V \
    'else return 1; fi   # never reached' 'else echo unreached; fi   # never reached'
brk "C: values key nobody reads called no output change" "[equiv][neg] values key no input set reads" $V \
    '[ "$reached" = 1 ] || return 1   # no input set reads the key' 'true'
brk "chance (random cert) not masked in the YAML" "[equiv]" $V \
    'def clean($x): reduce $k[0][] as $p ($x; try setpath($p; "<chance>") catch .);' 'def clean($x): $x;'
brk "chance lines count as reached" "[equiv][neg] same break NOT reached" $V \
    "\"\$E/o1.\$i.txt\" \"\$w.txt\" | awk -F'\\001' 'NR == FNR && FILENAME == ARGV[1] {skip[\$1] = 1; next} \$1 != \$2 && !(FNR in skip)" \
    "\"\$E/o1.\$i.txt\" \"\$w.txt\" | awk -F'\\001' 'NR == FNR && FILENAME == ARGV[1] {skip[\$1] = 1; next} \$1 != \$2"
brk "input sets: existing tests left out" "[equiv][edge] existing tests' inputs" $V \
    "'[.[] | select(.chart == \$c) | .src] | unique | .[]' \"\$T/cases.json\") \"\$d\"/*_test.yaml; do" \
    "'[.[] | select(.chart == \$c) | .src] | unique | .[]' \"\$T/cases.json\"); do"
brk "input sets: set: values ignored" "[equiv] reached formatting" $V \
    '((.set // [])[] | "--set-json\u0000\(.[0])=\(.[1] | tojson)\u0000"),' ''
brk "input sets: values files ignored" "[equiv][edge] existing tests' inputs" $V \
    'return; }; args+=(-f "$f"); done' 'return; }; done'
brk "no output change counted as caught" "[breaks] four good" $V \
    'breaks_caught: ([$m[] | select(.status == "KILLED")] | length),' 'breaks_caught: ([$m[] | select(.status == "KILLED" or .status == "NO OUTPUT CHANGE")] | length),'
brk "no output change not reported apart in the text" "[report]" $V \
    'elif . == "NO OUTPUT CHANGE" then "NO OUTPUT CHANGE (not scored)"' 'elif . == "NO OUTPUT CHANGE" then "SURVIVED (gap)"'
# ---- check 4 blocks (D)
brk "D: every unchanged block listed" "[blocks][neg] blocks the PR did not touch" $V \
    '      if (hit) { if (ex == 1) print id, f, ln, cond, "-", "not-measured"' '      if (1) { if (ex == 1) print id, f, ln, cond, "-", "not-measured"'
brk "changed line inside an unchanged block not followed" "[blocks] changed block: every side" $V \
    'END { for (k in best) print best[k] }' 'END { }'
brk "rejected tests count for block coverage" "[blocks][neg] only ACCEPTED" $V \
    "install \"\$R\" '^accepted\$'" "install \"\$R\" '^(accepted|rejected)\$'"
brk "bytest: tests per block side not written" "[blocks] changed block: every side" lib/branch-cov.awk \
    'function all_(id, s, t) { if (bytest != ""' 'function all_(id, s, t) { if (0'
# ---- check 6 promises
brk "promise covered by a rejected test" "[promises]" $V \
    'tests: [$cs[] | select(.status == "accepted" and any(.tags[]; .kind == $k and .n == $n)) | .it],' \
    'tests: [$cs[] | select(any(.tags[]?; .kind == $k and .n == $n)) | .it],'
# ---- check 8 existing
brk "deleted existing test not reported" "[existing][neg] PR deletes" $V \
    'if $y == null then {result: "WEAKENED", issues: ["deleted"]}' 'if $y == null then {result: "same", issues: []}'
brk "loosened assert reported as CHANGED only" "[existing][neg] assert loosened" $V \
    'elif all($same[]; (.type | rank) < ($s.type | rank)) then' 'elif false then'
brk "skipped existing test not reported" "[existing][neg] existing test skipped" $V \
    'elif $y.skip then {result: "WEAKENED", issues: ["skipped"]' 'elif false then {result: "WEAKENED", issues: ["skipped"]'
brk "renamed existing test reported as deleted" "[existing][edge] existing test renamed" $V \
    '// [$a[] | select(.file == $x.file and .inputs == $x.inputs)][0]' ''
# ---- result / exit / report
brk "weakened existing test does not fail the run" "[existing][neg] PR deletes" $V \
    'elif .summary.rejected > 0 or .summary.existing_weakened > 0 then "FAIL"' 'elif .summary.rejected > 0 then "FAIL"'
brk "surviving breaks not a gap" "[breaks][neg] the only open item" $V \
    'elif .summary.breaks_caught < .summary.breaks or' 'elif false or'
brk "uncovered block side not a gap" "[blocks][neg] changed line with nothing to break" $V \
    'or .summary.block_sides_covered < .summary.block_sides' 'or false'
brk "VALIDATE_OUT not written" "[report]" $V \
    'cp "$T/report.json" "$T/report.txt" "$VALIDATE_OUT/"' 'true'

brk "results of the first chart counted for the second" "[breaks] two charts" $V \
    '  rm -f "$T"/res.*   #' '  :   #'
brk "missing line break at the end of a file read as a change" "[breaks] old last line" $V \
    'awk 1 "$o" > "$T/cl.old"; awk 1 "$f" > "$T/cl.new"' 'cp "$o" "$T/cl.old"; cp "$f" "$T/cl.new"'
# ---- 8b (real PR 61 run)
brk "check 8 compares chart files by content again" "chart file (../gke.yaml)" $V \
    'if [ "${4:-0}" = 1 ] && [[ "$rp" == "$cdir"/* && "$rp" != "$cdir"/tests/* ]]; then' 'if false; then'
brk "check 8 treats tests/ values files as chart files" "under tests/ or outside" $V \
    '[[ "$rp" == "$cdir"/* && "$rp" != "$cdir"/tests/* ]]' '[[ "$rp" == "$cdir"/* ]]'
brk "check 8 treats every values file as a chart file" "under tests/ or outside" $V \
    '[[ "$rp" == "$cdir"/* && "$rp" != "$cdir"/tests/* ]]' 'true'
brk "big existing suite via the command line again (check 8)" "[big]" $V \
    '--slurpfile bf "$T/eb-$c.json" --slurpfile af "$T/ea-$c.json"' '--argjson bf "[$(cat "$T/eb-$c.json")]" --argjson af "[$(cat "$T/ea-$c.json")]"'
brk "big existing suite via the command line again (check 7)" "[big]" $V \
    '--slurpfile exs "$T/exall.json"' '--argjson exs "[$(cat "$T/exall.json")]"'

echo
echo "Validator breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
