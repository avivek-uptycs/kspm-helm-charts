#!/usr/bin/env bash
# =============================================================================
# Proves the FIND tests can FAIL: breaks ci/scripts/find-cases.sh on purpose, one rule at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT – a rule that no
# test guards could silently merge, miss or "decide" a case.
#
# Run (from the repo root, ~5 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/find-cases_breaks.sh
# In parts, at the same time: -e PARTS=4 -e PART=0 ... PART=3 (every part must pass).
# =============================================================================
# shellcheck disable=SC2016  # the break texts are literal script text, never expanded
set -uo pipefail
TESTS=ci/scripts/tests/find-cases_test.sh
SCRIPT=ci/scripts/find-cases.sh
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()
PARTS=${PARTS:-1}; PART=${PART:-0}; K=-1
[[ "$PARTS" =~ ^[1-9][0-9]?$ && "$PART" =~ ^[0-9]+$ ]] && [ "$PART" -lt "$PARTS" ] || { echo "ERROR: PARTS must be 1-99 and PART 0..PARTS-1" >&2; exit 2; }
mine() { K=$((K + 1)); [ $((K % PARTS)) = "$PART" ]; }

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once (plain text, no regex).
brk() {
  mine || return 0
  local what=$1 filter=$2 old=$3 new=$4 copy="$TMP/find-cases.sh" src rest n=0
  src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"; chmod +x "$copy"
  RUN_SCRIPT=$copy FIND_ANALYZER=$PWD/ci/scripts/analyze-pr.sh timeout 600 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

brk "no changed keys exits 2 like an error" "[keys] PR changes no" \
    'echo "NOTE: the PR changes no values keys – nothing to find" >&2; exit 4' 'exit 2'
# ---- inputs and grouping
brk "every input its own case (no merging of same output)" "[pr66]" \
    'SIG[$label]=$s' 'SIG[$label]=$label'
brk "text \"false\" left out of the true/false inputs" "[pr66]" \
    "'\"false\"' '\"false\"' '\"\"' '\"\"' null null ;;" "'\"\"' '\"\"' null null ;;"
brk "unset does not remove the key from the profile (profile value used)" "[pr66] unset" \
    'yq "del($(yqpath "$k"))" "$PDIR/$(cat "$d/file")"' 'cat "$PDIR/$(cat "$d/file")"'
brk "text default used as a condition treated as text only" "[types]" \
    "'!!str') if [ \"\$cond\" -gt 0 ]; then types=\"flag string\"" "'!!str') if false; then types=\"flag string\""
brk "list input with two items dropped" "[types]" \
    " '[two items]' '[\"item-1\", \"item-2\"]'" ""
brk "case ID is a number again" "[ids]" \
    'gid="$c.$k:$(slug "$(grep -m1 . <<<"${GROUP[$g]}")")"' 'gid="$c.$k.c$cn"'
# ---- real list items
brk "made-up items although a real item is known" "[items] real item" \
    'in_types=list-real' 'in_types=list'
brk "real item = the first one, not the one with the most fields" "[items] real item" \
    '. as $all | max_by(length) as $i' '. as $all | .[0] as $i'
brk "items without a field not tried" "[items] real item" \
    '($try[] | . as $f | ["[real item without' '($try[:0][] | . as $f | ["[real item without'
brk "profiles searched before the chart default" "[items] chart default" \
    "printf 'values.yaml\\t%s\\n' \"\$3\"; yq" "yq"
brk "no note that only made-up items were tried" "[items][neg] no real" \
    'elif [ "$LIST_SEEN" = 0 ]; then ITEM_NOTE=' 'elif false; then ITEM_NOTE='
brk "made-up note also for lists of plain texts" "[items][neg] no real" \
    'elif [ "$LIST_SEEN" = 0 ]; then ITEM_NOTE=' 'else ITEM_NOTE='
brk "left-out fields not listed (looks complete)" "[items] field limits" \
    'left_out: ((max_by(length) | keys_unsorted) - $try)' 'left_out: []'
brk "field limit per run ignored" "[items] field limits" \
    'ITEM_LEFT=$((ITEM_LEFT - ' ': $((ITEM_LEFT - '
brk "key without a default never seen as a list" "[items] no default" \
    'if [ "$LIST_SEEN" = 1 ]; then types="list"' 'if false; then types="list"'
brk "quote in a value breaks the repro" "[items][repro]" \
    "'\$k=\${v//\\'/\\'\\\\\\'\\'}'" "'\$k=\$v'"
# ---- questions and decision
brk "text-vs-typed question never raised" "[pr66] text" \
    'kind: "text-vs-typed"' 'kind: "text-vs-typed", drop: true} | {x: 1'
brk "empty/null question never raised" "[pr66] \"\"" \
    'kind: "empty-or-null"' 'kind: "empty-or-null", drop: true} | {x: 1'
brk "a case with a question reported as observed" "[pr66]" \
    'st=question' 'st=observed'
brk "questions kept for cases the PR does not change" "[neg]" \
    "[ \"\$changes\" = '[]' ] && qs='[]'" ': '
brk "FIND decides: decision says accepted" "[decision]" \
    'decision: "not decided – FIND only shows what renders"' 'decision: "accepted", expected: true'
brk "placeholder note never written" "[pr66] unset" \
    'placeholder \($d)' 'default \($d)'
# ---- rendered differences
brk "profiles without a change also listed (empty diffs)" "[neg]" \
    "[ \"\$dl\" = '[]' ] && continue" ': '
brk "a side without the output not diffed against an empty file (error lines lost)" "[render]" \
    'echo /dev/null)" "$(' 'echo /nonexistent)" "$('
# ---- impact map
brk "template impact counted across profiles (deployment listed)" "[impact]" \
    '[ "$s" -gt 1 ] && echo' '[ "$s" -gt 0 ] && echo'
brk "read-but-never-rendered list always empty" "[impact]" \
    'grep -qxF -- "$f" <<<"$rendered" || echo "$f"' 'true'
brk "template reading lines in grep order (not sorted)" "[impact]" \
    "jq -s -c 'sort_by(.file, .line)')" "jq -s -c 'reverse')"
# ---- stability
brk "random certificate not masked" "[stable] random webhook" \
    'sed -E "$MASK" "$raw" > "$raw.m"' 'cp "$raw" "$raw.m"'
brk "unstable render not recorded" "[stable] random output" \
    'UNSTABLE=$(jq -c --arg c' 'true || UNSTABLE=$(jq -c --arg c'
brk "unstable render exits 0 (looks complete)" "[stable] random output" \
    "[ \"\$UNSTABLE\" = '[]' ] || exit 3" 'exit 0'
# ---- templates that only came back / went away (chart fails on one side)
brk "unchanged templates not told apart after a crash fix" "[collateral] main crashes" \
    'cmp -s "$bd/$f" "$ad/$f" && echo' 'false && echo'
brk "every template collateral after a crash fix" "[collateral] main crashes" \
    'cmp -s "$bd/$f" "$ad/$f" && echo' 'echo'
brk "in doubt collateral (cannot be rendered alone)" "[collateral][neg]" \
    'cmp -s "$bd/$f" "$ad/$f" && echo' '{ [ ! -f "$bd/$f" ] || cmp -s "$bd/$f" "$ad/$f"; } && echo'
brk "helper files missing when rendered alone" "[collateral] main crashes" \
    "-type f ! -name '_*' -delete" '-type f -delete'
brk "refused input: gone templates still ask for tests" "[collateral] the PR refuses" \
    '. + {collateral: "the PR makes' '. + {note: "the PR makes'
brk "refused input: the failure itself needs no test" "[collateral] the PR refuses" \
    'if .template == "RENDER-FAILED" or .template == "CHART-ABSENT"' 'if .template == "CHART-ABSENT"'
# ---- size and parallel renders
brk "changed lines passed as one argument (128 KB limit)" "[big] changed" \
    '--slurpfile chf <(printf '"'%s'"' "$changes")' '--argjson chf "[$changes]"'
brk "one template's changed lines passed as one argument" "[big] changed" \
    '--rawfile d <(printf '"'%s'"' "$d")' '--arg d "$d"'
brk "failed last step exits 0 with an empty list" "[big][neg]" \
    '|| { echo "ERROR: cases.json could not be written" >&2; exit 2; }' ''
brk "parallel renders share one temp file" "[jobs]" \
    'raw="$T/raw.$BASHPID"' 'raw="$T/raw.$$"'
# ---- both sides crash
brk "same crash on both sides listed as a change" "[same-crash]" \
    '&& [ "$(crash "$bd")" = "$(crash "$ad")" ]; then continue; fi' '&& false; then continue; fi'
brk "any crash on both sides counts as the same" "[same-crash]" \
    '[ "$(crash "$bd")" = "$(crash "$ad")" ]' 'true'
brk "same crash through another helper listed as a change" "[same-crash]" \
    's/^.*: executing "[^"]*" at </at </; ' ''
brk "same YAML error on another line listed as a change" "[same-crash]" \
    '; s/(yaml: line )[0-9]+/\1N/' ''
# ---- profiles
brk "FIND_ONLY_PROFILES ignored (all profiles rendered)" "[render]" \
    'grep -qwF -- "$nm" <<<"$FIND_ONLY_PROFILES"; then continue; fi' 'false; then continue; fi'

echo
echo "FIND breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
