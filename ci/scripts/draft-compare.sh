#!/usr/bin/env bash
# =============================================================================
# draft-compare.sh – what did QA do with Claude's draft? (AI-test accuracy, step 5b.) Compares the tests of an AI draft
# with the tests QA approved for the same PR. What QA changed, deleted or had to ADD is what the next draft should learn.
#
# Tests are compared by what they DO (settings, templates, checks – read by lib/test-meaning.jq, the validator's reader),
# never by name, order or spelling:
#   KEPT     an approved test does exactly the same (another name = "renamed")
#   CHANGED  its approved partner differs. Partner = same name, else same settings + templates, else same settings (the one with
#            most equal checks first). Says what differs: settings (which keys) · templates · environment (release, capabilities,
#            chart, document …) · expected value · checks added · checks removed · skip
#   DELETED  no approved partner      ADDED  an approved test without a draft partner: the draft missed it
#            (news = the settings whose value no draft test of the chart had, and those the draft tried with several
#            values but this one leaves at the chart default, each with the kind of value)
#
# Usage: ci/scripts/draft-compare.sh <N> <draft dir> <approved dir>
#   draft dir      holds ci/generated/pr-<N>/<chart>_test.yaml of the draft (git archive <draft commit> ci/generated/pr-<N>)
#   approved dir   a checkout of helm-automation after the approval: charts/<chart>/tests/pr<N>_*_test.yaml (added to the
#                  suite), else ci/generated/pr-<N>/<chart>_test.yaml. Values files of both sides are read from here.
#   COMPARE_OUT    also write compare-report.json + compare-report.txt to this folder
# Every approved file needs QA's "# REVIEWED" line and no "REVIEW BEFORE COMMITTING" (as approved-tests.sh), otherwise nothing is compared (a draft would be compared with itself).
# Exit: 0 compared · 3 not approved yet (no approved tests, or a file not fully reviewed) · 2 usage / a file that cannot be read.
# Needs: bash, jq, yq (v4) (the CI tool image).
# =============================================================================
set -uo pipefail
die() { echo "ERROR: $*" >&2; exit 2; }
usage() { sed -n '/^# Usage/,/^#   COMPARE_OUT/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[ $# = 3 ] || usage
N=$1; [[ "$N" =~ ^[1-9][0-9]*$ ]] || die "PR number expected, got '$N'"
for t in jq yq; do command -v $t > /dev/null || die "$t not found – run inside the CI tool image"; done
HERE=$(cd "$(dirname "$0")" && pwd); LIB=${COMPARE_LIB:-$HERE/lib}
D=$(cd "$2" 2>/dev/null && pwd) || die "draft folder $2 not found"
A=$(cd "$3" 2>/dev/null && pwd) || die "approved folder $3 not found"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

meanings() {  # meanings <suite file> <chart> -> JSON list (as validate-tests.sh)
  local f=$1 d="$A/charts/$2/tests" vf='{}' p v
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ -f "$d/$p" ]; then v=$(yq -o=json -I0 . "$d/$p" 2>/dev/null) || return 1
      vf=$(jq -c --arg p "$p" --argjson v "$v" '.[$p] = ($v // {})' <<<"$vf")
    else vf=$(jq -c --arg p "$p" '.[$p] = {"__missing__": $p}' <<<"$vf"); fi
  done < <(yq -r '[.values[]?, .tests[]?.values[]?] | unique | .[]' "$f" 2>/dev/null)
  yq -o=json "$f" 2>/dev/null | jq -c --argjson vf "$vf" --arg file "$(basename "$f")" -f "$LIB/test-meaning.jq"
}
read_side() {  # read_side <out file> <chart>|<file> ...
  local out=$1 e c f m; shift; : > "$out.l"
  for e in "$@"; do c=${e%%|*}; f=${e#*|}
    m=$(meanings "$f" "$c") && jq -e 'type == "array" and length > 0' > /dev/null 2>&1 <<<"$m" || die "cannot read the tests in $f"
    jq -c --arg c "$c" '.[] | . + {chart: $c}' <<<"$m" >> "$out.l"
  done; jq -s -c . "$out.l" > "$out"
}
draft=(); appr=()
for f in "$D/ci/generated/pr-$N"/*_test.yaml; do [ -f "$f" ] && draft+=("$(basename "$f" _test.yaml)|$f"); done
[ ${#draft[@]} -gt 0 ] || die "no draft tests in $D/ci/generated/pr-$N"
for f in "$A"/charts/*/tests/pr"$N"_*_test.yaml; do [ -f "$f" ] || continue; c=${f#"$A/charts/"}; appr+=("${c%%/*}|$f"); done
for f in "$A/ci/generated/pr-$N"/*_test.yaml; do [ -f "$f" ] || continue; c=$(basename "$f" _test.yaml)
  case "|${appr[*]+"${appr[*]}"}" in *"$A/charts/$c/tests/"*) ;; *) appr+=("$c|$f") ;; esac; done
[ ${#appr[@]} -gt 0 ] || { echo "NOT APPROVED YET  PR #$N: no approved tests in $3"; exit 3; }
for e in "${appr[@]}"; do grep -q '^# REVIEWED' "${e#*|}" || { echo "NOT APPROVED YET  PR #$N: ${e#*|} has no '# REVIEWED' line"; exit 3; }
  ! grep -q 'REVIEW BEFORE COMMITTING' "${e#*|}" || { echo "NOT APPROVED YET  PR #$N: ${e#*|} is still marked REVIEW BEFORE COMMITTING"; exit 3; }; done
# the approved content (not its place: moved into the suite = the same)
ID=$(for e in "${appr[@]}"; do sha1sum < "${e#*|}"; done | sort | sha1sum | cut -c1-40)
read_side "$T/d.json" "${draft[@]}"; read_side "$T/a.json" "${appr[@]}"

jq -n --argjson n "$N" --arg id "$ID" --slurpfile ds "$T/d.json" --slurpfile as "$T/a.json" '
  def env: .inputs | del(.values, .templates);
  def common($x; $y): [$x.asserts[] as $q | select($y.asserts | index([$q]) != null)] | length;
  def target: [.type, .not, .template, .documentIndex, .documentSelector, (.params | if type == "object" then .path else null end)];
  def differs($x; $y):
    ($x.asserts - $y.asserts) as $gone | ($y.asserts - $x.asserts) as $new
    | [$gone[] | target] as $gt | [$new[] | target] as $nt
    | [ (if $x.inputs.values != $y.inputs.values then "settings" else empty end),
        (if $x.inputs.templates != $y.inputs.templates then "templates" else empty end),
        (if ($x | env) != ($y | env) then "environment" else empty end),
        (if any($gt[]; . as $g | $nt | index([$g]) != null) then "expected value" else empty end),
        (if any($nt[]; . as $g | $gt | index([$g]) == null) then "checks added" else empty end),
        (if any($gt[]; . as $g | $nt | index([$g]) == null) then "checks removed" else empty end),
        (if $x.skip != $y.skip then "skip" else empty end) ];
  def keys_changed($x; $y): ($x.inputs.values) as $p | ($y.inputs.values) as $q
    | [($p + $q | keys[]) as $k | select(($p | has($k)) != ($q | has($k)) or $p[$k] != $q[$k]) | $k];
  def kind: if . == null then "null" elif . == "" then "empty" elif . == [] then "empty list" elif . == {} then "empty map"
    else {string: "text", array: "list", object: "map"}[type] // type end;
  def news($y; $d): [$d[] | select(.chart == $y.chart) | .inputs.values] as $dv | $y.inputs.values as $v
    | [($v | keys[]) as $k | select(all($dv[]; (has($k) | not) or .[$k] != $v[$k])) | {key: $k, kind: ($v[$k] | kind)}]
      + [($dv[0] // {} | keys[]) as $k | select(all($dv[]; has($k)) and ([$dv[][$k]] | unique | length) > 1 and ($v | has($k) | not)) | {key: $k, kind: "default"}];
  # match($rule): pairs what is still free; of several partners the one with the most equal checks
  def pair($how; cond): reduce range(0; .d | length) as $i (.;
    if .d[$i].partner != null then . else . as $s | .d[$i] as $x
      | ([range(0; .a | length) | . as $j | $s.a[$j] | select(.partner == null and .chart == $x.chart) | . as $y
          | select([$x, $y] | cond) | {$j, n: common($x; $y)}] | sort_by(-.n, .j) | first) as $hit
      | if $hit == null then . else .d[$i].partner = $hit.j | .d[$i].how = $how | .a[$hit.j].partner = $i end end);
  {d: $ds[0], a: $as[0]}
  | pair("same"; .[0].inputs == .[1].inputs and .[0].asserts == .[1].asserts and .[0].skip == .[1].skip and .[0].it == .[1].it)
  | pair("same"; .[0].inputs == .[1].inputs and .[0].asserts == .[1].asserts and .[0].skip == .[1].skip)
  | pair("name"; .[0].it == .[1].it)
  | pair("inputs"; .[0].inputs == .[1].inputs)
  | pair("settings"; .[0].inputs.values == .[1].inputs.values)
  | . as $s
  | [ (.d[] | . as $x | (if .partner == null then null else $s.a[.partner] end) as $y
       | {chart, test: .it} + (if $y == null then {status: "DELETED"}
           elif .how == "same" then {status: "KEPT", renamed_to: (if .it == $y.it then null else $y.it end)}
           else {status: "CHANGED", approved_test: $y.it, differs: differs($x; $y), settings: keys_changed($x; $y)} end)),
      (.a[] | select(.partner == null) | {chart, test: .it, status: "ADDED", news: news(.; $s.d), settings: (.inputs.values | keys), templates: .inputs.templates}) ] as $t
  | def cnt($st): [$t[] | select(.status == $st)] | length;
    {tool: "draft-compare.sh", pr: $n, approved_id: $id, errors: [], tests: $t,
     summary: {draft: (.d | length), approved: (.a | length), kept: cnt("KEPT"), renamed: ([$t[] | select(.renamed_to != null)] | length),
               changed: cnt("CHANGED"), deleted: cnt("DELETED"), added: cnt("ADDED"),
               changed_parts: ([$t[] | .differs[]?] | group_by(.) | map({(.[0]): length}) | add // {})}}' > "$T/report.json" \
  || die "could not compare the tests (jq failed)"

jq -r '"== PR \(.pr): the AI draft and what QA approved",
  (.tests[] | "\(.status + (" " * (8 - (.status | length))))  [\(.chart)] \(.test)",
    (if .status == "CHANGED" then "          differs: \(.differs | join(", "))" + (if .settings != [] then "  (settings: \(.settings | join(", ")))" else "" end),
       (if .approved_test != .test then "          approved as: \(.approved_test)" else empty end) else empty end),
    (if .renamed_to then "          renamed: \(.renamed_to)" else empty end),
    (if .status == "ADDED" then "          the draft missed it: \(if .news == [] then "no new setting" else .news | map("\(.key) (\(.kind))") | join(", ") end) on \(if .templates == [] then "all templates" else .templates | join(", ") end)" else empty end)),
  "",
  (.summary | "draft \(.draft) test(s): kept \(.kept) (renamed \(.renamed)), changed \(.changed), deleted \(.deleted) – QA added \(.added), approved \(.approved)")' "$T/report.json" | tee "$T/report.txt"
if [ -n "${COMPARE_OUT:-}" ]; then mkdir -p "$COMPARE_OUT" && cp "$T/report.json" "$COMPARE_OUT/compare-report.json" && cp "$T/report.txt" "$COMPARE_OUT/compare-report.txt" || die "cannot write $COMPARE_OUT"; fi
