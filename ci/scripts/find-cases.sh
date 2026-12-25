#!/usr/bin/env bash
# =============================================================================
# find-cases.sh – FIND: which test cases does a chart PR create? Found by RENDERING the chart, not by imagination.
#
# For every values key the PR changes (from analyze-pr.sh, or FIND_KEYS), the chart is rendered on main (before)
# and on the PR (after) with a type-aware list of inputs, once per values profile (profiles.yaml):
#   true/false key (default is true/false, or the key is used as a condition: if / not / and / or / with)
#                 unset (chart default) · true · false · "true" · "false" · "" · null
#   text key      unset · "" · null · "some-text" · "text with spaces: and colon"
#   number key    unset · 0 · 1 · -1 · "1" · null
#   list key      unset · [] · null, and
#                 - a REAL item is known (items with fields: the chart's default in values.yaml, else the first profile that
#                   has some): [real item] (the one with the most fields) · [real items] (the whole list, 2+ items) ·
#                   [real item without <field>] once per field. At most FIND_ITEM_FIELDS fields per key and
#                   FIND_ITEM_FIELDS_TOTAL per run; fields not tried are listed (real_items.left_out + a note)
#                 - else made-up texts: [one item] · [two items] (with a note when no real item exists anywhere)
#   map key       unset · {} · {one entry} · null
#   (a key without a default is a list when a profile sets it to a list; else its type is unclear: true/false AND text inputs)
# "unset" = the key is removed from the profile, so the chart's own default (values.yaml) applies.
# "null"  = the key is set to null, which in Helm removes the chart default too.
#
# Inputs that render EXACTLY the same (before and after, in every profile) are one case. Its ID is stable, named after
# its first input: <chart>.<key>:<input name> (unset, true, false, text-true, text-false, empty, null, text, text-special,
# zero, one, minus-one, text-one, list-empty, list-one, list-two, list-real, list-real-several, list-without-<field>,
# map-empty, map-one) – never a number. Each case says what the
# PR changes in the rendered output (template + changed lines), per profile, with a Repro command.
# FIND only shows what renders. It NEVER decides what is correct: every case carries
#   decision: "not decided"   and   status: observed | question | unchanged-by-pr
#   question = a developer has to say what is intended:
#     - text "false"/"true"/"1" renders differently from the real false/true/1
#     - the case is only "" / null (empty values are rarely designed for)
#   (questions only for cases whose output the PR changes; a render error is an output too: RENDER-FAILED)
# When the whole chart fails on one side only, every template "appears" or "disappears". Those that need no test of their
# own carry "collateral": "<why>" (check-cases.sh does not ask for them); RENDER-FAILED itself is never collateral:
#   - main fails, the PR renders: each template main has is rendered from main ALONE (with the helper files, without the
#     template that fails). Same output as the PR = collateral; other output = the real changed lines are listed; not
#     possible alone, or new in the PR = listed as new output, as before (when in doubt a test is asked for).
#   - main renders, the PR fails: nothing is rendered any more, so every other template is collateral.
# Both sides fail for the same reason (same expression and message; only the line number or the helpers on the way
# there differ) = not a change: the installer sees the same failure, no test can tell the two apart (PR 37, PR 64).
# Notes: the chart default is a placeholder (_LIKE_THIS_) that reaches the rendered output.
#
# Impact map per key: where it is defined (file, line, default, before and after), every template line of every
# chart that reads it (in a condition or not), the templates whose output it changes (rendered), templates that read
# it but were never rendered by any profile (not checked by rendering – listed so nobody thinks they were), the
# existing tests and profiles that mention it.
#
# Usage: ci/scripts/find-cases.sh <before-dir> <after-dir>      (each with charts/<chart>/...)
#   FIND_KEYS          "chart:key chart:a.b" – these keys instead of asking analyze-pr.sh
#   FIND_PROFILES      profiles list (default ci/values-profiles/profiles.yaml); profile files are read from the
#                      folder next to it. FIND_ONLY_PROFILES "default protect-admission" = only these profiles.
#   FIND_REPO          repo whose charts/<chart>/tests and profiles are searched for the impact map (default: .)
#   FIND_ANALYZER      analyzer script (default: analyze-pr.sh next to this script)
#   FIND_ITEM_FIELDS   (6) / FIND_ITEM_FIELDS_TOTAL (20): most "[real item without <field>]" inputs per key / per run
#   FIND_JOBS          (4) renders at the same time (1-32)
#   FIND_KEEP=1        keep the work folder (printed on stderr)
# Output: cases.json on stdout. Exit: 0 = done · 3 = incomplete (a render was not stable: the same input rendered
#   twice gave different output – listed under "unstable", never compared) · 4 = nothing to find (the analyzer finds
#   no changed values keys – no cases.json) · 2 = usage / tool missing / FIND_KEYS empty / analyzer failed /
#   a render or the result could not be written (never an empty list with exit 0).
# Needs: bash, helm, yq (v4), jq, awk, diff, md5sum (the CI tool image).
# =============================================================================
set -uo pipefail
B=${1:-}; A=${2:-}
[ $# -eq 2 ] && [ -d "$B/charts" ] && [ -d "$A/charts" ] || { sed -n '/^# Usage/,/^# Needs/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
for t in helm yq jq awk diff md5sum; do command -v $t > /dev/null || { echo "ERROR: $t not found – run inside the CI tool image" >&2; exit 2; }; done
B=$(cd "$B" && pwd); A=$(cd "$A" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "${FIND_REPO:-.}" && pwd)
PROFILES=${FIND_PROFILES:-$REPO/ci/values-profiles/profiles.yaml}
[ -f "$PROFILES" ] || { echo "ERROR: profiles list $PROFILES not found" >&2; exit 2; }
PDIR=$(cd "$(dirname "$PROFILES")" && pwd)
ITEM_FIELDS=${FIND_ITEM_FIELDS:-6}; ITEM_LEFT=${FIND_ITEM_FIELDS_TOTAL:-20}   # each field = 4 renders per profile
[[ "$ITEM_FIELDS" =~ ^[0-9]{1,3}$ && "$ITEM_LEFT" =~ ^[0-9]{1,3}$ ]] || { echo "ERROR: FIND_ITEM_FIELDS / FIND_ITEM_FIELDS_TOTAL must be 0-999" >&2; exit 2; }
JOBS=${FIND_JOBS:-4}; [[ "$JOBS" =~ ^[1-9][0-9]?$ ]] && [ "$JOBS" -le 32 ] || { echo "ERROR: FIND_JOBS must be 1-32, got '$JOBS'" >&2; exit 2; }
T=$(mktemp -d); if [ "${FIND_KEEP:-0}" = 1 ]; then echo "(work folder kept: $T)" >&2; else trap 'rm -rf "$T"' EXIT; fi
# Same mask as render-profiles.sh: kubequery makes a new webhook certificate on every render.
MASK='s/^([[:space:]]*(tls\.crt|tls\.key|caBundle):).*/\1 "<MASKED: random cert generated on every render>"/'
PLACEHOLDER='^_[A-Z0-9_]+_$'

# ------------------------------------------------------------------- keys ---
if [ -n "${FIND_KEYS:-}" ]; then KEYS=$FIND_KEYS
else
  an=$("${FIND_ANALYZER:-$HERE/analyze-pr.sh}" "$B" "$A") || { echo "ERROR: analyze-pr.sh failed – cannot tell which keys the PR changes" >&2; exit 2; }
  KEYS=$(jq -r '.values_keys // {} | to_entries[] | .key as $c | .value[] | "\($c):\(.)"' <<<"$an" | tr '\n' ' ')
fi
if [ -z "${KEYS// /}" ]; then
  [ -n "${FIND_KEYS+x}" ] && { echo "ERROR: FIND_KEYS is empty – name at least one chart:key" >&2; exit 2; }
  echo "NOTE: the PR changes no values keys – nothing to find" >&2; exit 4
fi

# ---------------------------------------------------------------- helpers ---
yqpath() { printf '.%s' "$1" | sed 's/\./"."/g; s/^"\."/./; s/$/"/; s/^\./."/'; }   # a.b -> ."a"."b"
kre() { printf '%s' "$1" | sed 's/\./\\./g'; }                                       # key as a regex
# split <render file> <dir>: one file per template (# Source:), "---" lines dropped
split_render() { mkdir -p "$2"; awk -v d="$2" '
  /^# Source: /{ f=substr($0, 11); gsub("/", "__", f); next }
  $0 == "---" { next }
  f != "" { print > (d "/" f) }' "$1"; }
sig() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r md5sum | md5sum | cut -c1-32); }

# input list per type: lines "<label>\t<yaml value | UNSET>"
inputs_for() {  # inputs_for <type>
  case $1 in
    flag)   printf '%s\t%s\n' unset UNSET true true false false '"true"' '"true"' '"false"' '"false"' '""' '""' null null ;;
    string) printf '%s\t%s\n' unset UNSET '""' '""' null null '"some-text"' '"some-text"' \
              '"text with spaces: and colon"' '"text with spaces: and colon"' ;;
    number) printf '%s\t%s\n' unset UNSET 0 0 1 1 -1 -1 '"1"' '"1"' null null ;;
    list-real) printf '%s\t%s\n' unset UNSET '[]' '[]'
            jq -r --argjson try "$ITEM_TRY" '. as $all | max_by(length) as $i | ["[real item]", ([$i] | tojson)],
              (if ($all | length) > 1 then ["[real items]", ($all | tojson)] else empty end),
              ($try[] | . as $f | ["[real item without \($f)]", ([$i | del(.[$f])] | tojson)]) | join("\t")' <<<"$ITEMS"
            printf '%s\t%s\n' null null ;;
    list)   printf '%s\t%s\n' unset UNSET '[]' '[]' '[one item]' '["item-1"]' '[two items]' '["item-1", "item-2"]' null null ;;
    map)    printf '%s\t%s\n' unset UNSET '{}' '{}' '{one entry}' '{"key-1": "value-1"}' null null ;;
  esac
}

# slug <input label> -> the stable name used in case IDs (never a number: numbers shift when a PR changes)
slug() { case $1 in
  unset|true|false|null) echo "$1" ;; '"true"') echo text-true ;; '"false"') echo text-false ;; '""') echo empty ;;
  '"some-text"') echo text ;; '"text with spaces: and colon"') echo text-special ;; 0) echo zero ;; 1) echo one ;;
  -1) echo minus-one ;; '"1"') echo text-one ;; '[]') echo list-empty ;; '[one item]') echo list-one ;;
  '[two items]') echo list-two ;; '[real item]') echo list-real ;; '[real items]') echo list-real-several ;;
  '[real item without '*) sed -E 's/^.*without (.*)\]$/\1/; s/([a-z0-9])([A-Z])/\1-\2/g; s/[^A-Za-z0-9]+/-/g; s/^/list-without-/' <<<"$1" | tr 'A-Z' 'a-z' ;; '{}') echo map-empty ;; '{one entry}') echo map-one ;;
  *) echo "input-$(md5sum <<<"$1" | cut -c1-6)" ;; esac; }

# real_items <chart> <key path> <values.yaml of the PR>: ITEMS (JSON list whose items all have fields, or ""), ITEM_SRC,
# LIST_SEEN=1 when any of these files sets the key to a list with something in it
real_items() { local c=$1 p=$2 f v; ITEMS=""; ITEM_SRC=""; LIST_SEEN=0
  while IFS=$'\t' read -r src f; do [ -f "$f" ] || continue
    v=$(yq -o=json -I=0 "$p" "$f" 2>/dev/null); jq -e 'type == "array" and length > 0' > /dev/null 2>&1 <<<"$v" || continue
    LIST_SEEN=1
    if jq -e 'all(.[]; type == "object" and length > 0)' > /dev/null <<<"$v"; then ITEMS=$v; ITEM_SRC=$src; return; fi
  done < <(printf 'values.yaml\t%s\n' "$3"; yq ".\"$c\".profiles[].file" "$PROFILES" | while IFS= read -r f; do printf 'profile %s\t%s\n' "$f" "$PDIR/$f"; done); }

# prep <chart> <profile index> <key> <dir>: profile facts + the profile without the key, once per key x profile
prep() { local c=$1 i=$2 k=$3 d=$4 p=".\"$1\".profiles[$2]"
  yq "$p.base" "$PROFILES" > "$d/base"; yq "$p.file" "$PROFILES" > "$d/file"
  yq "$p.namespace // .\"$c\".namespace" "$PROFILES" > "$d/ns"; yq "$p.helmArgs // \"\"" "$PROFILES" > "$d/args"
  yq "del($(yqpath "$k"))" "$PDIR/$(cat "$d/file")" > "$d/prof.yaml"; }
# render <dir> <chart> <profile-prep dir> <override file> <out-dir>
render() {
  local dir=$1 c=$2 pd=$3 ov=$4 out=$5 raw="$T/raw.$BASHPID"
  rm -rf "$out"; mkdir -p "$out"
  if [ ! -d "$dir/charts/$c" ]; then echo "chart not in this version" > "$out/CHART-ABSENT"; return; fi
  # shellcheck disable=SC2046  # helmArgs must split into words
  if helm template "$c" "$dir/charts/$c" -n "$(cat "$pd/ns")" -f "$dir/charts/$c/$(cat "$pd/base")" -f "$pd/prof.yaml" -f "$ov" \
       $(cat "$pd/args") > "$raw" 2> "$raw.err"; then
    sed -E "$MASK" "$raw" > "$raw.m"; split_render "$raw.m" "$out"
  else sed "s|$dir|<chart>|g; s|$T|<work>|g" "$raw.err" | head -5 > "$out/RENDER-FAILED"; fi
}

# crash <render dir> -> why the render failed, without line numbers and the include chain that led there
crash() { sed -E '1{s/^.*: executing "[^"]*" at </at </; s/(yaml: line )[0-9]+/\1N/}' "$1/RENDER-FAILED"; }

repro() {  # repro <chart> <profile index> <key> <label> <yaml value|UNSET> -> one command line (PR checkout)
  local c=$1 i=$2 k=$3 v=$5 p base file ns args set
  p=".\"$c\".profiles[$i]"
  base=$(yq "$p.base" "$PROFILES"); file=$(yq "$p.file" "$PROFILES")
  ns=$(yq "$p.namespace // .\"$c\".namespace" "$PROFILES"); args=$(yq "$p.helmArgs // \"\"" "$PROFILES")
  case $v in
    UNSET) printf 'helm template %s charts/%s -n %s -f charts/%s/%s -f <(yq '"'"'del(%s)'"'"' ci/values-profiles/%s)%s' \
             "$c" "$c" "$ns" "$c" "$base" "$(yqpath "$k")" "$file" "${args:+ $args}"; return ;;
    null|true|false|-1|0|1) set="--set $k=$v" ;;
    \"*\") set="--set-string $k='$(yq -r <<<"$v")'" ;;
    *) v=$(yq -p=json -o=json -I=0 <<<"$v"); set="--set-json '$k=${v//\'/\'\\\'\'}'" ;;
  esac
  printf 'helm template %s charts/%s -n %s -f charts/%s/%s -f <(yq '"'"'del(%s)'"'"' ci/values-profiles/%s) %s%s' \
    "$c" "$c" "$ns" "$c" "$base" "$(yqpath "$k")" "$file" "$set" "${args:+ $args}"
}

# diff_lines <before-dir> <after-dir> -> JSON [{template, lines:[...], truncated}]
diff_lines() { local b=$1 a=$2 f out='[]' d n
  for f in $( { ls "$b"; ls "$a"; } 2>/dev/null | LC_ALL=C sort -u); do
    cmp -s "$b/$f" "$a/$f" 2>/dev/null && continue
    d=$(diff -U0 "$( [ -f "$b/$f" ] && echo "$b/$f" || echo /dev/null)" "$( [ -f "$a/$f" ] && echo "$a/$f" || echo /dev/null)" 2>/dev/null \
      | grep -E '^[+-]' | grep -vE '^(\+\+\+|---) ')   # a side without this output = empty file
    [ -f "$b/$f" ] || d="(new template output)"$'\n'"$d"
    [ -f "$a/$f" ] || d="(template output removed)"$'\n'"$d"
    n=$(grep -c . <<<"$d"); d=$(grep . <<<"$d" | head -30)
    out=$(jq -c --arg t "${f//__//}" --rawfile d <(printf '%s' "$d") --argjson n "$n" \
      '. + [{template: $t, lines: ($d | split("\n") | map(select(. != "")) | .[:30]), truncated: ([$n - 30, 0] | max)}]' <<<"$out")
  done; echo "$out"; }
differ_templates() { local x=$1 y=$2 f; for f in $( { ls "$x"; ls "$y"; } 2>/dev/null | LC_ALL=C sort -u); do
  cmp -s "$x/$f" "$y/$f" 2>/dev/null || echo "${f//__//}"; done | jq -R -s -c 'split("\n") | map(select(. != ""))'; }

# alone <chart> <profile-prep dir> <override file> <before-dir> <after-dir> <new dir>: main fails, the PR renders ->
# <new dir>/out = main's output as far as each template of <after-dir> can be rendered alone (+ main's RENDER-FAILED)
alone() {
  local c=$1 pd=$2 ov=$3 b=$4 a=$5 o=$6 f rel one
  mkdir -p "$o/out"; cp "$b/RENDER-FAILED" "$o/out/"
  for f in "$a"/*; do f=${f##*/}; rel=${f#"${c}__templates__"}; [ "$rel" != "$f" ] || continue; rel=${rel//__//}   # subcharts: not alone
    [ -f "$B/charts/$c/templates/$rel" ] || continue                                                       # new in the PR
    one="$T/alone/$c/$f"
    if [ ! -d "$one" ]; then mkdir -p "$one/charts"; cp -R "$B/charts/$c" "$one/charts/"
      find "$one/charts/$c/templates" -type f ! -name '_*' -delete
      cp "$B/charts/$c/templates/$rel" "$one/charts/$c/templates/$rel"; fi
    while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n; done
    render "$one" "$c" "$pd" "$ov" "$o/one/$f" &
  done; wait
  for f in "$a"/*; do f=${f##*/}; [ -f "$o/one/$f/$f" ] && cp "$o/one/$f/$f" "$o/out/"; done; return 0
}

# --------------------------------------------------------------- per key ---
# Big JSON goes to jq as a file (<(...)), never as an argument: Linux allows 128 KB per argument, real diffs are bigger.
: > "$T/all.jsonl"; NKEYS=0; UNSTABLE='[]'
for ck in $KEYS; do
  c=${ck%%:*}; k=${ck#*:}; KR=$(kre "$k"); P=$(yqpath "$k")
  [ -d "$A/charts/$c" ] || { echo "ERROR: chart $c not found in $A" >&2; exit 2; }
  W="$T/$c.$k"; mkdir -p "$W"
  # ---- type
  tag=$(yq "$P | tag" "$A/charts/$c/values.yaml" 2>/dev/null); default=$(yq -o=json -I=0 "$P" "$A/charts/$c/values.yaml" 2>/dev/null)
  cond=$(grep -rhE "\.Values\.$KR([^A-Za-z0-9_.]|$)" "$A/charts/$c/templates" 2>/dev/null \
    | grep -E '\{\{-?[[:space:]]*(if|else if|with)[[:space:]]|\((not|and|or)[[:space:]]|[[:space:]](not|and|or)[[:space:]]' \
    | grep -vcE "(eq|ne|semverCompare|contains|hasPrefix|hasSuffix|regexMatch|lt|gt|le|ge)[[:space:]]+[^}]*\.Values\.$KR")
  case $tag in
    '!!bool') types="flag"; why="default is true/false" ;;
    '!!str') if [ "$cond" -gt 0 ]; then types="flag string"; why="default is text and templates use it as a condition"
             else types="string"; why="default is text"; fi ;;
    '!!int'|'!!float') types="number"; why="default is a number"; [ "$cond" -gt 0 ] && types="number flag" ;;
    '!!seq') types="list"; why="default is a list" ;;
    '!!null'|'') real_items "$c" "$P" "$A/charts/$c/values.yaml"
      if [ "$LIST_SEEN" = 1 ]; then types="list"; why="no default in values.yaml, a profile sets a list"
      else types="flag string"; why="no default in values.yaml – type unclear, true/false and text inputs"; fi ;;
    '!!map') types="map"; why="default is a map" ;;
    *) types="flag string"; why="no default in values.yaml – type unclear, true/false and text inputs" ;;
  esac
  ITEMS=""; ITEM_TRY='[]'; REAL=null; ITEM_NOTE=""; in_types=$types
  if [ "$types" = list ]; then real_items "$c" "$P" "$A/charts/$c/values.yaml"
    if [ -n "$ITEMS" ]; then in_types=list-real
      lim=$ITEM_FIELDS; [ "$ITEM_LEFT" -ge "$lim" ] || lim=$ITEM_LEFT
      ITEM_TRY=$(jq -c --argjson n "$lim" 'max_by(length) | keys_unsorted | .[:$n]' <<<"$ITEMS")
      ITEM_LEFT=$((ITEM_LEFT - $(jq length <<<"$ITEM_TRY")))
      REAL=$(jq -c --arg s "$ITEM_SRC" --argjson try "$ITEM_TRY" '{source: $s, fields: ([.[] | keys[]] | unique), left_out: ((max_by(length) | keys_unsorted) - $try)}' <<<"$ITEMS")
      ITEM_NOTE=$(jq -r 'if .left_out == [] then "" else "The real item was not tried without these fields (limit reached): \(.left_out | join(", "))." end' <<<"$REAL")
    elif [ "$LIST_SEEN" = 0 ]; then ITEM_NOTE="Only made-up text items were tried: neither the chart defaults nor the profiles have a real item for this list."; fi
  fi
  IN=$(for t in $in_types; do inputs_for "$t"; done | awk -F'\t' '!s[$1]++')
  # ---- render
  NP=$(yq ".\"$c\".profiles | length" "$PROFILES")
  PROFS=(); for i in $(seq 0 $((NP - 1))); do
    nm=$(yq ".\"$c\".profiles[$i].name" "$PROFILES")
    if [ -n "${FIND_ONLY_PROFILES:-}" ] && ! grep -qwF -- "$nm" <<<"$FIND_ONLY_PROFILES"; then continue; fi
    PROFS+=("$i:$nm"); done
  [ ${#PROFS[@]} -gt 0 ] || { echo "ERROR: no profile of $c selected" >&2; exit 2; }
  for pe in "${PROFS[@]}"; do mkdir -p "$W/prof/${pe#*:}"; prep "$c" "${pe%%:*}" "$k" "$W/prof/${pe#*:}"; done
  n=0; LABELS=(); declare -A VAL=() SIG=()
  while IFS=$'\t' read -r label v; do
    n=$((n + 1)); LABELS+=("$label"); VAL[$label]=$v; echo "$n" > "$W/idx.$(md5sum <<<"$label" | cut -c1-8)"
    if [ "$v" = UNSET ]; then echo '{}' > "$W/ov.$n.yaml"; else V=$v yq -n "$P = env(V)" > "$W/ov.$n.yaml"; fi
    for pe in "${PROFS[@]}"; do nm=${pe#*:}
      for side in before after; do d=$B; [ $side = after ] && d=$A
        while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n; done
        { render "$d" "$c" "$W/prof/$nm" "$W/ov.$n.yaml" "$W/$n/$nm/$side"
          render "$d" "$c" "$W/prof/$nm" "$W/ov.$n.yaml" "$W/$n/$nm/$side.2"; } &
      done; done
  done <<<"$IN"
  wait
  # ---- compare: same input twice = same output?
  n=0
  for label in "${LABELS[@]}"; do n=$((n + 1)); s=""
    for pe in "${PROFS[@]}"; do nm=${pe#*:}
      for side in before after; do
        [ -d "$W/$n/$nm/$side" ] && [ -d "$W/$n/$nm/$side.2" ] || { echo "ERROR: $c.$k input $label, profile $nm: not rendered" >&2; exit 2; }
        if [ "$(sig "$W/$n/$nm/$side")" != "$(sig "$W/$n/$nm/$side.2")" ]; then
          UNSTABLE=$(jq -c --arg c "$c" --arg k "$k" --arg l "$label" --arg p "$nm" --arg s $side \
            --argjson t "$(differ_templates "$W/$n/$nm/$side" "$W/$n/$nm/$side.2")" \
            '. + [{chart: $c, key: $k, input: $l, profile: $p, side: $s, templates: $t}]' <<<"$UNSTABLE")
        fi
        s+="$(sig "$W/$n/$nm/$side")"
      done; done
    SIG[$label]=$s
  done
  idx() { cat "$W/idx.$(md5sum <<<"$1" | cut -c1-8)"; }
  # ---- group into cases (first input of a group names the order)
  declare -A GROUP=(); ORDER=()
  for l in "${LABELS[@]}"; do g=${SIG[$l]}; [ -n "${GROUP[$g]:-}" ] || ORDER+=("$g"); GROUP[$g]+="$l"$'\n'; done
  declare -A CASE_OF=() CASE_ID=(); cn=0; : > "$W/cases.jsonl"
  for g in "${ORDER[@]}"; do cn=$((cn + 1)); gid="$c.$k:$(slug "$(grep -m1 . <<<"${GROUP[$g]}")")"
    while IFS= read -r l; do [ -n "$l" ] && { CASE_OF[$l]=$cn; CASE_ID[$l]=$gid; }; done <<<"${GROUP[$g]}"; done
  for g in "${ORDER[@]}"; do
    mapfile -t mem < <(grep . <<<"${GROUP[$g]}"); first=${mem[0]}; fi_=$(idx "$first"); id=${CASE_ID[$first]}
    changes='[]'; rep=""
    for pe in "${PROFS[@]}"; do i=${pe%%:*}; nm=${pe#*:}
      bd="$W/$fi_/$nm/before"; ad="$W/$fi_/$nm/after"; coll='[]'; why=""
      if [ -f "$bd/RENDER-FAILED" ] && [ -f "$ad/RENDER-FAILED" ] && [ "$(crash "$bd")" = "$(crash "$ad")" ]; then continue; fi
      if [ -f "$bd/RENDER-FAILED" ] && [ ! -f "$ad/RENDER-FAILED" ]; then
        alone "$c" "$W/prof/$nm" "$W/ov.$fi_.yaml" "$bd" "$ad" "$W/$fi_/$nm/alone"; bd="$W/$fi_/$nm/alone/out"
        why="main fails for this input, the PR does not; this template itself is the same"
        coll=$(for f in "$ad"/*; do f=${f##*/}; cmp -s "$bd/$f" "$ad/$f" && echo "${f//__//}"; done | jq -R -s -c 'split("\n") | map(select(. != ""))')
      fi
      dl=$(diff_lines "$bd" "$ad")
      if [ -f "$ad/RENDER-FAILED" ] && [ ! -f "$bd/RENDER-FAILED" ]; then
        dl=$(jq -c 'map(if .template == "RENDER-FAILED" or .template == "CHART-ABSENT" then . else . + {collateral: "the PR makes the chart fail for this input, so nothing is rendered"} end)' <<<"$dl"); fi
      [ "$coll" = '[]' ] || dl=$(jq -c --argjson co "$coll" --arg w "$why" '. + [$co[] | {template: ., lines: [], truncated: 0, collateral: $w}] | sort_by(.template)' <<<"$dl")
      [ -n "$dl" ] || { echo "ERROR: $c.$k input $first, profile $nm: changed lines could not be read" >&2; exit 2; }
      [ "$dl" = '[]' ] && continue
      [ -n "$rep" ] || rep=$(repro "$c" "$i" "$k" "$first" "${VAL[$first]}")
      changes=$(jq -c --arg p "$nm" --slurpfile t <(printf '%s' "$dl") '. + [{profile: $p, templates: $t[0]}]' <<<"$changes")
    done
    [ -n "$rep" ] || { pe=${PROFS[0]}; rep=$(repro "$c" "${pe%%:*}" "$k" "$first" "${VAL[$first]}"); }
    qs='[]'; notes='[]'
    # question: text vs real value
    for m in "${mem[@]}"; do case $m in '"true"') r=true ;; '"false"') r=false ;; '"1"') r=1 ;; *) continue ;; esac
      [ -n "${CASE_OF[$r]:-}" ] || continue; [ "${CASE_OF[$r]}" = "${CASE_OF[$m]}" ] && continue
      ri=$(idx "$r"); mi=$(idx "$m"); where='[]'
      for pe in "${PROFS[@]}"; do nm=${pe#*:}; dt=$(differ_templates "$W/$ri/$nm/after" "$W/$mi/$nm/after")
        [ "$dt" = '[]' ] || where=$(jq -c --arg p "$nm" --argjson t "$dt" '. + [{profile: $p, templates: $t}]' <<<"$where"); done
      qs=$(jq -c --arg m "$m" --arg r "$r" --arg rc "${CASE_ID[$r]}" --argjson w "$where" \
        '. + [{kind: "text-vs-typed", question: "Text \($m) renders differently from the real \($r) (case \($rc)). Which one is intended – or should both behave the same?", differs_in: $w}]' <<<"$qs")
    done
    # question: empty / null only
    if ! grep -qvxE '""|null' <<<"$(printf '%s\n' "${mem[@]}")"; then
      ui=$(idx unset 2>/dev/null || echo ""); where='[]'
      if [ -n "$ui" ]; then for pe in "${PROFS[@]}"; do nm=${pe#*:}; dt=$(differ_templates "$W/$ui/$nm/after" "$W/$fi_/$nm/after")
        [ "$dt" = '[]' ] || where=$(jq -c --arg p "$nm" --argjson t "$dt" '. + [{profile: $p, templates: $t}]' <<<"$where"); done; fi
      qs=$(jq -c --arg m "$(printf '%s / ' "${mem[@]}" | sed 's| / $||')" --argjson w "$where" \
        '. + [{kind: "empty-or-null", question: "Value \($m): what should the chart render? Not assumed – a developer has to say. Differs from leaving it unset in: see differs_from_unset.", differs_from_unset: $w}]' <<<"$qs")
    fi
    # note: placeholder default reaches the output
    if grep -qx unset <<<"$(printf '%s\n' "${mem[@]}")"; then
      dv=$(yq -r <<<"${default:-null}" 2>/dev/null)
      if [[ "$dv" =~ $PLACEHOLDER ]] && grep -rqF -- "$dv" "$W/$fi_/"*/after 2>/dev/null; then
        notes=$(jq -c --arg d "$dv" '. + ["Unset: the chart default is the placeholder \($d) and it reaches the rendered output (templates/values only replace it at install time if the installer does)."]' <<<"$notes")
      fi
    fi
    # note: what the list items could not show (on the case of the real item / of the made-up item)
    if [ -n "$ITEM_NOTE" ] && grep -qxF -e '[real item]' -e '[one item]' <<<"$(printf '%s\n' "${mem[@]}")"; then
      notes=$(jq -c --arg n "$ITEM_NOTE" '. + [$n]' <<<"$notes"); fi
    [ "$changes" = '[]' ] && qs='[]'   # a question is about what the PR changes – none here
    if [ "$changes" = '[]' ]; then st=unchanged-by-pr; elif [ "$qs" != '[]' ]; then st=question; else st=observed; fi
    inj=$(for m in "${mem[@]}"; do jq -n -c --arg l "$m" --arg v "${VAL[$m]}" \
      --arg sl "$(slug "$m")" '{label: $l, slug: $sl, value: (if $v == "UNSET" then "(key removed – chart default applies)" else $v end)}'; done | jq -s -c .)
    jq -n -c --arg id "$id" --arg c "$c" --arg k "$k" --arg st "$st" --arg rep "$rep" --argjson in "$inj" \
      --slurpfile chf <(printf '%s' "$changes") --argjson q "$qs" --argjson no "$notes" \
      '$chf[0] as $ch | {id: $id, chart: $c, key: $k, inputs: $in, status: $st, decision: "not decided – FIND only shows what renders",
             pr_changes_output: ($ch | length > 0), changed_by_pr: $ch, questions: $q, notes: $no, repro: $rep}' >> "$W/cases.jsonl" \
      || { echo "ERROR: case $id could not be written" >&2; exit 2; }
  done
  # ---- impact map
  defined='[]'; for side in before after; do d=$B; [ $side = after ] && d=$A
    for vf in "$d/charts/$c"/*values*.yaml; do [ -f "$vf" ] || continue
      ln=$(yq "$P | line" "$vf" 2>/dev/null); [ -n "$ln" ] && [ "$ln" != 0 ] || continue
      defined=$(jq -c --arg s $side --arg f "charts/$c/${vf##*/}" --argjson l "$ln" --arg v "$(yq -o=json -I=0 "$P" "$vf")" \
        '. + [{side: $s, file: $f, line: $l, default: ($v | fromjson? // $v)}]' <<<"$defined"); done; done
  uses=$( (cd "$A" && grep -rnE "\.Values\.$KR([^A-Za-z0-9_.]|$)" charts/*/templates 2>/dev/null) | while IFS= read -r m; do
    f=${m%%:*}; r=${m#*:}; l=${r%%:*}; tx=${r#*:}
    ic=false; grep -qE '\{\{-?[[:space:]]*(if|else if|with)[[:space:]]|(not|and|or)[[:space:]]' <<<"$tx" && ic=true
    jq -n -c --arg f "$f" --argjson l "$l" --arg t "$(sed -E 's/^[[:space:]]+//' <<<"$tx" | cut -c1-160)" --argjson ic $ic \
      '{file: $f, line: $l, in_condition: $ic, text: $t}'; done | jq -s -c 'sort_by(.file, .line)')   # grep order is not stable
  # a template is changed by the key when, in one profile, two inputs render it differently (absent counts)
  affected=$(for pe in "${PROFS[@]}"; do nm=${pe#*:}
      for f in $(for x in $(seq 1 "$n"); do ls "$W/$x/$nm/after"; done 2>/dev/null | LC_ALL=C sort -u); do
        s=$(for x in $(seq 1 "$n"); do if [ -f "$W/$x/$nm/after/$f" ]; then md5sum < "$W/$x/$nm/after/$f"; else echo absent; fi; done | sort -u | wc -l)
        [ "$s" -gt 1 ] && echo "${f//__//}"; done; done | LC_ALL=C sort -u | jq -R -s -c 'split("\n") | map(select(. != ""))')
  rendered=$(for pe in "${PROFS[@]}"; do nm=${pe#*:}; for x in $(seq 1 "$n"); do ls "$W/$x/$nm/after"; done; done 2>/dev/null | sed 's|__|/|g' | sed -E 's|^[^/]+/||' | LC_ALL=C sort -u)
  never=$(jq -r --arg c "$c" '.[] | select(.file | startswith("charts/\($c)/")) | .file' <<<"$uses" | sed "s|^charts/$c/||" | LC_ALL=C sort -u \
    | while IFS= read -r f; do grep -qxF -- "$f" <<<"$rendered" || echo "$f"; done | jq -R -s -c 'split("\n") | map(select(. != ""))')
  tests=$( { (cd "$REPO" && grep -rnwF -- "${k##*.}" "charts/$c/tests" --include='*.yaml' 2>/dev/null | grep -v '/snapshots/' | sed 's|^|repo:|')
             (cd "$A" && grep -rnwF -- "${k##*.}" "charts/$c/tests" --include='*.yaml' 2>/dev/null | grep -v '/snapshots/' | sed 's|^|pr:|'); } \
    | cut -d: -f2-3 | LC_ALL=C sort -u \
    | jq -R -s -c 'split("\n") | map(select(. != "") | split(":") | {file: .[0], line: (.[1] | tonumber)})')
  profs=$( (cd "$PDIR" && grep -rlE "(^|[[:space:]])${KR##*\\.}:" "$c" 2>/dev/null) | LC_ALL=C sort | jq -R -s -c 'split("\n") | map(select(. != ""))')
  other=$(jq -c --arg c "$c" '[.[] | select(.file | startswith("charts/\($c)/") | not) | .file] | unique' <<<"$uses")
  jq -n -c --arg c "$c" --arg k "$k" --arg ty "$types" --arg why "$why" --argjson in "$n" \
    --argjson pr "$(printf '%s\n' "${PROFS[@]}" | sed 's/^[0-9]*://' | jq -R -s -c 'split("\n") | map(select(. != ""))')" \
    --slurpfile cases "$W/cases.jsonl" --argjson def "$defined" --slurpfile usesf <(printf '%s' "$uses") --argjson aff "$affected" --argjson nev "$never" \
    --argjson te "$tests" --argjson pf "$profs" --argjson ot "${other:-[]}" --argjson real "$REAL" \
    '{chart: $c, key: $k, types: ($ty | split(" ")), type_reason: $why, inputs_tried: $in, profiles: $pr, real_items: $real,
      impact: {defined: $def, templates_reading_key: $usesf[0], templates_changed_by_key_rendered: $aff,
               read_but_never_rendered: $nev, other_charts_reading_key: $ot, existing_tests: $te, profiles_setting_key: $pf},
      cases: $cases}' >> "$T/all.jsonl" || { echo "ERROR: the cases of $c.$k could not be written" >&2; exit 2; }
  NKEYS=$((NKEYS + 1))
  unset VAL SIG GROUP CASE_OF CASE_ID
done

jq -n --slurpfile keys "$T/all.jsonl" --slurpfile unf <(printf '%s' "$UNSTABLE") --argjson nk "$NKEYS" '$unf[0] as $un
  | if ($keys | length) != $nk then error("keys lost") else . end | {
  tool: "find-cases.sh", schema: 1,
  summary: {keys: ($keys | length), cases: ([$keys[].cases[]] | length),
            pr_changes_output: ([$keys[].cases[] | select(.pr_changes_output)] | length),
            questions: ([$keys[].cases[] | select(.status == "question")] | length), unstable_renders: ($un | length)},
  not_covered_yet: ["combinations of two changed keys used in the same condition", "version boundaries (semverCompare on image tags)",
                    "map keys with real entries (only one simple entry is tried)", "kinds of list items that no chart default or profile has (new in the PR)", "behaviour on a real cluster"],
  keys: $keys, unstable: $un}' || { echo "ERROR: cases.json could not be written" >&2; exit 2; }
[ "$UNSTABLE" = '[]' ] || exit 3
