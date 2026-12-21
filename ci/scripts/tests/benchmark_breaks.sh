#!/usr/bin/env bash
# =============================================================================
# Proves the benchmark tests can FAIL: breaks ci/scripts/benchmark.sh and ci/benchmark/analyzers/baseline.sh on
# purpose, one break at a time (in a copy – the real scripts are never touched), and runs the tests that must
# notice it. Every break must be CAUGHT – a scoring mistake that no test notices would make every later
# benchmark number (pieces 4 and 7) untrustworthy.
#
# Run (from the repo root, ~15 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/benchmark_breaks.sh
# =============================================================================
set -uo pipefail
TESTS=ci/scripts/tests/benchmark_test.sh
[ -f ci/scripts/benchmark.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# Breaks $SCRIPT (passed to the tests as $VAR). The old text must occur exactly once (plain text, no regex).
brk() {
  # shellcheck disable=SC2155  # basename cannot fail
  local what=$1 filter=$2 copy="$TMP/$(basename "$SCRIPT")"
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"; chmod +x "$copy"
  env "$VAR=$copy" timeout 600 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 600 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

SCRIPT=ci/scripts/benchmark.sh; VAR=RUN_SCRIPT
brk "generator gets the answer-key-only fields (live checker refuses them)" "[gen]" \
    "yq 'del(.profile_keys) | del(.undeclared_keys)' \"\$2\"" "yq '.' \"\$2\""
brk "generator gets an empty spec" "[gen]" \
    "yq 'del(.profile_keys) | del(.undeclared_keys)' \"\$2\"" "yq '{}' \"\$2\""
# ---- the answer key must prove itself, or nothing is scored
brk "answer-key shape problems ignored" "duplicate PR" \
    '[ -z "$problems" ] ||' 'true ||'
brk "spec whose pr: differs from its file accepted" "says pr: 7" \
    '[ -z "${bad:-}" ] ||' 'true ||'
brk "pinned metadata-only charts not compared with the code" "pinned metadata_only" \
    '[ "$pinned" = "$found" ] ||' 'true ||'
brk "icon change no longer metadata (META_KEYS)" "correct answer key" \
    "META_KEYS='version icon description" "META_KEYS='version description"
brk "known-bug proof skipped (bug test may pass on the buggy chart)" "bug test passes on the buggy" \
    '[ "$sm" = fail ] && [ "$so" = fail ] && [ "$sf" = pass ]' 'true'
brk "known-bug proof failure does not stop scoring" "fix does not make" \
    '[ -z "${keybad:-}" ] ||' 'true ||'
brk "'only bug X' built with X's fix too" "correct answer key" \
    'select((.id | tostring) != $x)' 'select(true)'
# ---- scoring: only the hand-written answer key decides
brk "charts always right" "extra chart" \
    'ok: ($a.error == null and ($a.charts | sort) == ($s.charts | sort))},' 'ok: ($a.error == null)},'
brk "charts judged against the code's changed charts, not the spec" "every measure exact" \
    'ok: ($a.error == null and ($a.charts | sort) == ($s.charts | sort))},' 'ok: ($a.error == null and ($a.charts | sort) == ($f.changed | sort))},'
brk "feature always right" "[compare] better" \
    'ok: ($a.error == null and $a.feature == $fe),' 'ok: ($a.error == null),'
brk "extra keys not counted against a PR" "spec lists no key" \
    '($ek - $hit) == [] and $extra == []' '($ek - $hit) == []'
brk "a deeper key no longer matches the spec key" "[score][keys]" \
    'def same($e; $f): ($e == $f) or ($f | startswith($e + ".")) or ($e | startswith($f + "."));' 'def same($e; $f): ($e == $f);'
brk "keys denominator taken from the analyzer's keys" "[score][keys]" \
    'keys_expected: ([$prs[] | .keys.expected | length] | add),' 'keys_expected: ([$prs[] | .keys.found // [] | length] | add),'
brk "spec-line tag beyond the spec's lines counted" "every measure exact" \
    'select(($t.i | tonumber) >= 1 and ((($s.expected_behavior[$t.c] // []) | length) >= ($t.i | tonumber)))' 'select(true)'
brk "spec-line tag outside an it: line counted" "every measure exact" \
    "grep -E '^[[:space:]]*- it:' | grep -oE" "grep -oE"
brk "catch direction reversed (passes with the bug, fails fixed)" "every measure exact" \
    'catching: [$m | to_entries[] | select(.value == "fail" and $f[.key] == "pass") | .key],' 'catching: [$m | to_entries[] | select(.value == "pass" and $f[.key] == "fail") | .key],'
brk "caught without the fixed side (fails with the bug is enough)" "NOT caught" \
    'catching: [$m | to_entries[] | select(.value == "fail" and $f[.key] == "pass") | .key],' 'catching: [$m | to_entries[] | select(.value == "fail") | .key],'
brk "lock-in tests not listed" "every measure exact" \
    'lock_in: [$f | to_entries[] | select(.value == "fail" and $m[.key] == "pass") | .key],' 'lock_in: [],'
brk "analyzer result of the wrong shape accepted" "wrong shape" \
    '(.charts | type) == "array" and (.values_keys | type) == "object" and keymap(.values_keys) and (.feature | type) == "string"' \
    '(.charts | type) != "null" and (.values_keys | type) == "object" and keymap(.values_keys) and (.feature | type) == "string"'
brk "BusyBox timeout (143) not seen as timeout" "hangs" \
    'case $rc in 124|137|143) rc=124; err' 'case $rc in 124) rc=124; err'
brk "snapshot-only kills credited to the generated tests (denominator)" "mutations" \
    '[$ms[] | .unit + .snapshot_only + .survived]' '[$ms[] | .unit + .survived]'
# ---- historical answer key: traceable, keys in the right list for the PR code, features without future
brk "historical spec may differ from the live spec without a spec_changes entry" "[key][trace]" \
    '! cmp -s "$s" "$LIVE_SPEC_DIR/pr-$n.yaml" && [ "$listed" = 0 ]' 'false'
brk "stale spec_changes entry (spec identical to live) accepted" "[key][trace]" \
    'elif cmp -s "$s" "$LIVE_SPEC_DIR/pr-$n.yaml" && [ "$listed" != 0 ]; then' 'elif false; then'
brk "spec_changes entry without a reason accepted" "[key][trace]" \
    'or ((.why // "") | length) < 10)' ')'
brk "values_keys not checked against values.yaml" "[key][class]" \
    '(q(.values_keys)[] | select(present(.; "V") | not)' '(q(.values_keys)[] | select(false)'
brk "undeclared_keys may be declared" "[key][class][neg]" \
    '(q(.undeclared_keys)[] | select(present(.; "V") or present(.; "G"))' '(q(.undeclared_keys)[] | select(false)'
brk "profile_keys not checked against the profile values file" "[key][class][neg]" \
    '(q(.profile_keys)[] | select(present(.; "G") | not)' '(q(.profile_keys)[] | select(false)'
brk "a parent map / plain value counts as having the key" "[key][class][list]" \
    'or ($h.k == "L" and ($e | startswith($h.p + "."))));' 'or ($e | startswith($h.p + ".")));'
brk "an empty map no longer holds keys below it" "[key][class][list]" \
    'or ($h.k == "L" and ($e | startswith($h.p + "."))));' ');'
brk "key-list check passes when its jq fails (must fail closed)" "[key][class]" \
    'def present($e; $v): any($have[] | select(.v == $v); . as $h | $h.p' 'def present($e; $v): any($have[] | select(.v == $v); .p == $e and . as $h | $h.p'
brk "spec feature missing from the catalog accepted" "[key][feature]" \
    'if $e == null then "ERROR the spec feature \($f) is not in the catalog"' 'if $e == null then $f'
brk "spec feature created by a later PR accepted" "[key][feature]" \
    'elif ($e.prs | min) > $n then' 'elif false then'
brk "a feature the PR created is expected by its id, not \"new\"" "[score][feature]" \
    'elif ($e.prs | min) == $n then "new" else $f end' 'else $f end'
brk "analyzer sees the feature created by this PR (future information)" "[leak]" \
    'select(((.prs // []) | min // 99999) < $n)' 'select(((.prs // []) | min // 99999) <= $n)'
brk "analyzer sees the catalog prs: lists" "[leak]" \
    '| {id, chart, title, values: (.values // [])}]' ']'
brk "analyzer gets no PR text" "[leak]" \
    "git -C \"\$BENCH_REPO\" log --no-merges --format='%s%n%n%b' \"\$before..\$after\" > \"\$P/pr.txt\"" ': > "$P/pr.txt"'
brk "ambiguous counted as right" "[score][feature]" \
    'ok: ($a.error == null and $a.feature == $fe),' 'ok: ($a.error == null and ($a.feature == $fe or $a.feature == "ambiguous")),'
brk "1c: a key in the wrong list (profile vs undeclared) not noticed" "[score][1c]" \
    '(q(m.undeclared_keys // {}) | map("undeclared:" + .))' '(q(m.undeclared_keys // {}) | map("profile:" + .))'
brk "1c: other keys not scored at all (always right)" "[score][1c]" \
    'ok: ($a.error == null and ($eo - $ohit) == [] and $oextra == [])},' 'ok: true},'
brk "missing explanations not counted" "[explain]" \
    '(if (($a.explain.feature // "") == "") then "feature" else empty end)] end) as $unexplained' '] end) as $unexplained'
brk "spec key with [] not read as the list key (scoring)" "[key][class][list]" \
    '(.value // [])[] | sub("\\[\\].*$"; "") |' '(.value // [])[] |'
brk "spec key with [] not read as the list key (key-list check)" "[key][class][list]" \
    '.value[] | sub("\\[\\].*$"; "") |' '.value[] |'
# ---- compare
brk "compare ignores a changed result format (schema)" "[compare][neg]" \
    '(if $a[0].schema != $b[0].schema then' '(if false then'
brk "compare ignores a changed answer key" "[compare][neg]" \
    '$a[0].inputs.answer_key != $b[0].inputs.answer_key' 'false'
brk "compare ignores a partial run" "[compare][neg]" \
    '(if ($a[0].partial or $b[0].partial)' '(if false'
brk "compare exits 0 when a measure got worse" "[compare] better" \
    'if [ "$worse" -gt 0 ]' 'if false'
brk "compare calls a worse measure better" "[compare] better" \
    'if rate($n) < rate($o) then "WORSE "' 'if rate($n) > rate($o) then "WORSE "'

SCRIPT=ci/benchmark/analyzers/baseline.sh; VAR=RUN_ANALYZER
# ---- baseline analyzer = today's rules exactly
brk "analyzer: *.md counted as a chart change" "[analyzer]" \
    "(tests/|\.helmignore\$)|\.md\$'" "(tests/|\.helmignore\$)'"
brk "analyzer: removed values keys not reported" "[analyzer]" \
    $'LC_ALL=C comm -3 <(leaves "$B/charts/$c/$f"' $'LC_ALL=C comm -13 <(leaves "$B/charts/$c/$f"'
brk "analyzer: list items reported as separate keys" "[analyzer]" \
    '| select(path | map(tag == "!!int") | any | not)' ''

echo
echo "Benchmark breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
