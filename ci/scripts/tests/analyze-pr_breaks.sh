#!/usr/bin/env bash
# =============================================================================
# Proves the analyzer tests can FAIL: breaks ci/scripts/analyze-pr.sh and ci/scripts/lib/template-lines.awk on
# purpose, one rule at a time (in a copy – the real scripts are never touched), and runs the tests that must
# notice it. Every break must be CAUGHT – a rule that no test guards could silently miss or invent keys.
#
# Run (from the repo root, ~2 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/analyze-pr_breaks.sh
# =============================================================================
set -uo pipefail
TESTS=ci/scripts/tests/analyze-pr_test.sh
[ -f ci/scripts/analyze-pr.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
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
  env "$VAR=$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

SCRIPT=ci/scripts/analyze-pr.sh; VAR=RUN_SCRIPT
# ---- charts
brk "usage check removed (one folder accepted)" "[usage]" \
    '[ $# -eq 2 ] && [ -d "$B" ] && [ -d "$A" ] ||' 'true ||'
brk "tests/ and *.md counted as chart changes" "[charts]" \
    "grep -vE '^charts/[^/]+/(tests/|\.helmignore\$)|\.md\$')" "cat)"
brk "metadata-only charts counted as changed" "[charts]" \
    'CH_META[$c]=$(tr' 'true; : $(tr'
brk "every Chart.yaml key treated as metadata" "[charts][neg]" \
    'if [ -n "$mk" ] && ! grep -qvxF' 'if [ -n "$mk" ] || ! grep -qvxF'
brk "a created chart lists its keys" "[charts] PR creates" \
    '(if $created then [] else' '(if false then [] else'
# ---- values
brk "removed values keys not counted" "[values]" \
    'change: (if $o[$k] == null then "added" elif $n[$k] == null then "removed" else "changed" end)' \
    'change: (if $o[$k] == null then "added" elif $n[$k] == null then empty else "changed" end)'
brk "a list counted per item (list.0, list.1)" "[values]" \
    "leaves() {  # leaves <yaml> -> \"<path>\\t<json value>\" (a list or an empty map is one leaf)
  [ -f \"\$1\" ] && yq -o=json '[.. | select((tag != \"!!map\" or length == 0) and (path | length) > 0)" \
    "leaves() {  # leaves <yaml> -> \"<path>\\t<json value>\" (a list or an empty map is one leaf)
  [ -f \"\$1\" ] && yq -o=json '[.. | select((tag != \"!!map\" and tag != \"!!seq\") and (path | length) > 0)"
brk "profile-only change listed as a values key" "[profile]" \
    'elif ($r1v | index($kk)) != null then "values" else "profile" end' 'else "values" end'
# ---- templates
brk "undeclared keys listed as values keys" "[template] changed line" \
    'def classify($k): if present($k; "V") then "values"' 'def classify($k): if true then "values"'
brk "variables not resolved" "[var]" \
    'def own($f; $h; $x): ($x.n // $x.line // 0) as $at | ($x.keys + [$x.vars[] | vkeys($f; $h; .; false; $at)[]]) | unique;' \
    'def own($f; $h; $x): $x.keys;'
brk "a variable takes its FIRST assignment, not the one in force" "[var]" \
    'else ([$ds[] | select(.at <= $at)] | last) // $ds[0] end;' 'else $ds[0] end;'
brk "helper keys counted as the line's own" "[helper]" \
    'vkeys($f; $h; .; false; $at)[]]) | unique;' 'vkeys($f; $h; .; false; $at)[]] + hkeys($h; $x.incl)) | unique;'
brk "keyless lines ignore their condition" "[condition]" \
    '([.frames[] | select(.keys != [])] | last // {keys: []} | .keys[] |' '([] | .[] |'
brk "keyless line takes EVERY condition around it, not the nearest" "[condition]" \
    '([.frames[] | select(.keys != [])] | last // {keys: []} | .keys[] |' '([.frames[].keys[]] | unique[] |'
brk "replaced keyless line still takes the condition (same hunk ignored)" "[condition][neg]" \
    '$keyed_hunks | index($hk)) == null then' '$keyed_hunks | index($hk)) == null or true then'
brk "moves not filtered" "[move]" '| select($moved | not)' '| .'
brk "\$.Values not normalised for moves" "[move]" \
    '.global|\\.root|\\.context)\\.Values"; ".Values");' '.global|\\.root|\\.context)\\.Values"; "$0");'
brk "formatting-only hunks not filtered" "[format]" \
    '| [ $recs[] | "\(.file)\u0001\(.hunk)" as $hk | select(($format_hunks | index($hk)) == null) ] as $recs' '| $recs as $recs'
brk "new block: reused keys listed" "[new-block]" \
    '(if $newblock then [.own[] |' '(if false then [.own[] |'
brk "new block: threshold too strict (no block is ever new)" "[new-block]" \
    '| length) * 5 >= (.end - .line + 1) * 4)' '| length) * 5 >= (.end - .line + 1) * 6)'
brk "new block: threshold dropped (a changed opening line makes any block new)" "[new-block]" \
    '| length) * 5 >= (.end - .line + 1) * 4)' '| length) * 5 >= (.end - .line + 1) * 0)'
brk "removed blocks not handled (only new ones)" "[removed-block]" \
    '(($chs[$r.file][if $r.side == "after" then "new" else "old" end]) // []) as $added' '(($chs[$r.file][if $r.side == "after" then "new" else "none" end]) // []) as $added'
# ---- feature
brk "added key with no feature still picks an existing one" "[feature]" \
    '     elif $unmatched_added != [] then' '     elif false then'
brk "new + existing silently picks the existing feature" "[feature][ambiguous]" \
    '(if $unmatched_added != [] and $top != [] then' '(if false then'
brk "tie silently picks the first candidate" "[feature][ambiguous]" \
    '     elif ($top | length) == 1 then' '     elif ($top | length) >= 1 then'
brk "a key-matched feature is picked although the PR text never mentions it" "[feature][ambiguous]" \
    '| if ($w | length) > 0 and $tn == 0 then' '| if false then'
brk "changes: the condition of a change dropped" "[changes]" \
    'condition: ([.[].frames[]] | unique_by(.id) | sort_by(.line) | map(.raw)),' 'condition: [],'
brk "changes: moved lines listed as changes" "[changes]" \
    '| "\(.norm)\u0001\(.gate)" as $s | select(($other | index($s)) == null) ] as $chg' '] as $chg'
brk "PR text ignored on a tie" "[feature][ambiguous]" \
    '| if $twb > 0 and ($twt | length) == 1 then' '| if false then'
brk "no key and no text -> a guess instead of ambiguous" "[feature] no key" \
    '{feature: "ambiguous", candidates: [], why: "no key and no PR text' '{feature: ($cat[0].id // "x"), candidates: [], why: "no key and no PR text'
# ---- explanations
brk "key reasons dropped" "[explain]" \
    'keys: ([$keys[] | {key: "\(.chart):\(.key)", value: .why}] | from_entries),' 'keys: {},'
brk "feature reason dropped" "[explain]" 'feature: $fe.why,' 'feature: "",'

SCRIPT=ci/scripts/lib/template-lines.awk; VAR=RUN_AWK
brk "string literals not blanked (\".Values.x\" read as a key)" "[template][neg] .Values inside a string" \
    's = a; gsub(/"[^"]*"/, "\"\"", s)' 's = a; gsub(/XXXX/, "\"\"", s)'
brk "{{/* */}} comments across lines read as code" "comment" \
    'line = pre; incomment = 1; break' 'break'
brk "object kind not read (changes say '?')" "[changes]" \
    'print "K", doc, text(kd)' 'print "X", doc, text(kd)'

echo
echo "Analyzer breaks: $CAUGHT caught, $MISSED missed"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
