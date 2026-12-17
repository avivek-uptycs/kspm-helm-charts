#!/usr/bin/env bash
# =============================================================================
# analyze-pr.sh – plan piece 4: what BEHAVIOUR does a chart PR change? Rules only (no AI), every answer explained.
#
# Compares the charts before and after a PR and answers, with a reason for every item:
#   charts           charts whose behaviour files changed (not tests/, *.md, .helmignore); a chart whose only change
#                    is Chart.yaml version/icon/description/... is METADATA ONLY (listed apart, not a behaviour change)
#   values_keys      keys declared in values.yaml that the PR changes        } a key is changed when the PR
#   profile_keys     keys declared only in a profile file (gke-values.yaml), } adds / removes it or changes its
#                    or changed only there                                   } default, when a changed template line
#   undeclared_keys  keys a template reads but no values file declares       } reads it (directly or through a
#                    template variable), or – for a changed line that reads no key itself, not even through a helper
#                    it includes – when it is in a condition around that line (it must be set to see the change).
#                    Not counted: lines that only moved (same text and same conditions elsewhere in the PR); keys read
#                    inside a NEW block (its opening line added) – the block belongs to the keys of its condition; keys
#                    of a chart the PR creates (all new).
#   feature          the catalog feature the PR changes, "new" when it adds keys no existing feature has, or
#                    "ambiguous" (feature_candidates lists them) – never a silent pick
#   templates_changed, metadata_only, explain {charts, keys, feature}
#
# Usage: ci/scripts/analyze-pr.sh <before-dir> <after-dir>      (each with charts/<chart>/...)
#   ANALYZER_CATALOG  JSON list of catalog features [{id, chart, title, values}] (the benchmark passes only features
#                     that existed before the PR); default: ci/features/catalog.yaml next to this script
#   ANALYZER_PR_TEXT  file with the PR title / description / commit messages (only used to pick a feature when no
#                     key decides)
# Output: one JSON object on stdout. Exit: 0 = done, 2 = usage / tool missing.
# Needs: bash, git, jq, yq, awk (the CI tool image).
# =============================================================================
set -uo pipefail
B=${1:-}; A=${2:-}
[ $# -eq 2 ] && [ -d "$B" ] && [ -d "$A" ] || { sed -n '/^# Usage/,/^# Needs/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
for t in git jq yq awk; do command -v $t > /dev/null || { echo "ERROR: $t not found – run inside the CI tool image" >&2; exit 2; }; done
HERE=$(cd "$(dirname "$0")" && pwd); AWK=${ANALYZE_AWK:-$HERE/lib/template-lines.awk}   # ANALYZE_AWK: tests run a copy
META_KEYS='version icon description home sources keywords maintainers appVersion'
T=$(mktemp -d); [ "${ANALYZE_KEEP:-0}" = 1 ] && echo "(work folder kept: $T)" >&2 || trap 'rm -rf "$T"' EXIT

# ------------------------------------------------------------------ charts ---
files() { (cd "$1" 2>/dev/null && find charts -type f 2>/dev/null | LC_ALL=C sort); }
changed_files=$( { files "$B"; files "$A"; } | LC_ALL=C sort -u | while IFS= read -r f; do
  cmp -s "$B/$f" "$A/$f" 2>/dev/null || echo "$f"; done | grep -vE '^charts/[^/]+/(tests/|\.helmignore$)|\.md$')
leaves() {  # leaves <yaml> -> "<path>\t<json value>" (a list or an empty map is one leaf)
  [ -f "$1" ] && yq -o=json '[.. | select((tag != "!!map" or length == 0) and (path | length) > 0)
    | select(path | map(tag == "!!int") | any | not) | {"k": (path | join(".")), "v": (. | to_json(0))}]' "$1" 2>/dev/null \
    | jq -r '.[] | "\(.k)\t\(.v)"' 2>/dev/null; return 0; }
declare -A CH_META
CHARTS=""
for c in $(sed -nE 's|^charts/([^/]+)/.*|\1|p' <<<"$changed_files" | LC_ALL=C sort -u); do
  cf=$(grep "^charts/$c/" <<<"$changed_files" | sed "s|^charts/$c/||")
  if [ "$cf" = Chart.yaml ] && [ -f "$B/charts/$c/Chart.yaml" ] && [ -f "$A/charts/$c/Chart.yaml" ]; then
    mk=$(LC_ALL=C comm -3 <(leaves "$B/charts/$c/Chart.yaml" | LC_ALL=C sort) <(leaves "$A/charts/$c/Chart.yaml" | LC_ALL=C sort) | sed 's/^\t//' | cut -f1 | sed 's/\..*//' | LC_ALL=C sort -u)
    if [ -n "$mk" ] && ! grep -qvxF -f <(tr ' ' '\n' <<<"$META_KEYS") <<<"$mk"; then CH_META[$c]=$(tr '\n' ',' <<<"$mk" | sed 's/,$//'); continue; fi
  fi
  CHARTS+="$c "
done

# --------------------------------------------------- per chart: annotate code ---
# tsv2json <tsv> <file> -> {file, lines: {"<n>": {...}}, frames: {...}, vars: {...}}
tsv2json() { jq -R -s --arg f "$2" '
  def l(s): s | split(",") | map(select(. != ""));
  split("\n") | map(select(. != "") | split("\t")) as $r
  | {file: $f,
     lines: ([$r[] | select(.[0] == "L") | {key: .[1], value: {n: (.[1] | tonumber), frames: l(.[2] // "" | gsub(";"; ",")), keys: l(.[3] // ""), incl: l(.[4] // ""), vars: l(.[5] // ""), struct: (.[6] == "1"), norm: (.[7] // ""), doc: (.[8] // "0"), raw: (.[9] // "")}}] | from_entries),
     frames: (reduce ($r[] | select(.[0] == "F")) as $x ({}; .[$x[1]] |= (if . == null then {line: ($x[2] | tonumber), kind: $x[3], keys: l($x[4] // ""), incl: l($x[5] // ""), vars: l($x[6] // ""), norm: ($x[7] // ""), raw: ($x[8] // "")}
                 else .keys += l($x[4] // "") | .incl += l($x[5] // "") | .vars += l($x[6] // "") | .norm += ($x[7] // "") | .raw += " / " + ($x[8] // "") end))),
     kinds: ([$r[] | select(.[0] == "K") | {key: .[1], value: .[2]}] | from_entries),
     names: ([$r[] | select(.[0] == "N") | {key: .[1], value: .[2]}] | from_entries),
     defines: ([$r[] | select(.[0] == "D") | {key: .[1], value: .[2]}] | from_entries),
     ends: ([$r[] | select(.[0] == "E") | {key: .[1], value: (.[2] | tonumber)}] | from_entries),
     vars: (reduce ($r[] | select(.[0] == "V")) as $x ({}; .[$x[1]] += [{at: ($x[5] // "0" | tonumber), keys: l($x[2] // ""), incl: l($x[3] // ""), vars: l($x[4] // "")}]))}' "$1"; }
changed_lines() {  # changed_lines <old> <new> -> {"old": [n...], "new": [n...]} (git diff -U0; a missing file = every line)
  local o=$1 n=$2
  [ -f "$o" ] || o=/dev/null; [ -f "$n" ] || n=/dev/null
  git diff --no-index -U0 --no-color "$o" "$n" 2>/dev/null | sed -nE 's/^@@ -([0-9]+)(,([0-9]+))? \+([0-9]+)(,([0-9]+))? @@.*/\1 \3 \4 \6/p' \
    | jq -R -s '[split("\n")[] | select(. != "") | split(" ") | {os: (.[0] | tonumber), oc: (if .[1] == "" then 1 else (.[1] | tonumber) end),
                  ns: (.[2] | tonumber), nc: (if .[3] == "" then 1 else (.[3] | tonumber) end)}]
                | {old: [.[] | select(.oc > 0) | range(.os; .os + .oc)], new: [.[] | select(.nc > 0) | range(.ns; .ns + .nc)],
                   hunks: [.[] | {old: [range(.os; .os + .oc)], new: [range(.ns; .ns + .nc)]}]}'
}
declared() {  # declared <chart> -> "<V|G> <P|L> <path>" for values.yaml (V) / <name>-values.yaml (G), before + after
  for side in "$B" "$A"; do for f in "$side/charts/$1/values.yaml" "$side"/charts/"$1"/*-values.yaml; do [ -f "$f" ] || continue
    case $(basename "$f") in values.yaml) v=V;; *) v=G;; esac
    yq -r '.. | select((path | length) > 0) | select(path | map(tag == "!!int") | any | not)
      | (if (tag == "!!seq" or (tag == "!!map" and length == 0)) then "L" else "P" end) + " " + (path | join("."))' "$f" 2>/dev/null | sed "s|^|$v |"
  done; done | LC_ALL=C sort -u; }
r1() {  # r1 <chart> -> [{file, kind: V|G, key, change: added|removed|changed, old, new}]
  local c=$1 f o n
  for f in values.yaml $( (cd "$A/charts/$c" 2>/dev/null && ls *-values.yaml 2>/dev/null; cd "$B/charts/$c" 2>/dev/null && ls *-values.yaml 2>/dev/null) | sort -u); do
    o=$(leaves "$B/charts/$c/$f" | jq -R -s 'split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: .[1]}) | from_entries')
    n=$(leaves "$A/charts/$c/$f" | jq -R -s 'split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: .[1]}) | from_entries')
    jq -cn --arg f "$f" --argjson o "$o" --argjson n "$n" '
      [(($o | keys) + ($n | keys) | unique)[] | . as $k | select($o[$k] != $n[$k])
       | {file: $f, kind: (if $f == "values.yaml" then "V" else "G" end), key: $k,
          change: (if $o[$k] == null then "added" elif $n[$k] == null then "removed" else "changed" end), old: $o[$k], new: $n[$k]}]'
  done | jq -cs 'add // []'
}

CJSON=()
for c in $CHARTS; do
  D=$T/$c; mkdir -p "$D"
  created=false; [ -d "$B/charts/$c" ] || created=true
  for side in before after; do
    root=$([ $side = before ] && echo "$B" || echo "$A")/charts/$c
    (cd "$root" 2>/dev/null && find templates -type f 2>/dev/null) | LC_ALL=C sort | while IFS= read -r f; do
      mkdir -p "$D/$side/$(dirname "$f")"; awk -f "$AWK" "$root/$f" > "$D/$side/$f.tsv"; tsv2json "$D/$side/$f.tsv" "$f"
    done | jq -cs 'map({key: .file, value: .}) | from_entries' > "$D/$side.json"
  done
  tf=$(grep "^charts/$c/templates/" <<<"$changed_files" | sed "s|^charts/$c/||")
  for f in $tf; do jq -cn --arg f "$f" --argjson d "$(changed_lines "$B/charts/$c/$f" "$A/charts/$c/$f")" '{key: $f, value: $d}'; done \
    | jq -cs 'from_entries' > "$D/changed.json"
  declared "$c" | jq -R -s 'split("\n") | map(select(. != "") | split(" ") | {v: .[0], k: .[1], p: .[2]})' > "$D/declared.json"
  r1 "$c" > "$D/r1.json"
  jq -cn --arg c "$c" --argjson created "$created" --slurpfile b "$D/before.json" --slurpfile a "$D/after.json" \
     --slurpfile ch "$D/changed.json" --slurpfile dec "$D/declared.json" --slurpfile r1 "$D/r1.json" \
     --arg files "$(grep "^charts/$c/" <<<"$changed_files" | sed "s|^charts/$c/||")" '
  # ---------------- helpers: keys a define reads (transitively through the helpers it includes)
  def helpers($side): [$side[] | . as $f | $f.lines | to_entries[] | .value as $l
      | ([$l.frames[] | select($f.defines[.] != null)] | last) as $d | select($d != null)
      | {name: $f.defines[$d], keys: $l.keys, incl: $l.incl, vars: [$l.vars[] | . as $v | ((($f.vars[$v | split(".")[0]] // []) | [.[] | select(.at <= $l.n)] | last) // {keys: [], incl: []}) | .keys[], .incl[]]}]
    | group_by(.name) | map({key: .[0].name, value: {keys: ([.[].keys[]] | unique), incl: ([.[].incl[]] + [.[].vars[]] | unique)}}) | from_entries;
  def closure($h): reduce range(0; 6) as $_ ($h; . as $m | with_entries(.value.keys = ((.value.keys + [.value.incl[] | ($m[.] // {keys: []}).keys[]]) | unique)
                                                           | .value.incl = ((.value.incl + [.value.incl[] | ($m[.] // {incl: []}).incl[]]) | unique)));
  def hkeys($h; $names): [$names[] | ($h[.] // {keys: []}).keys[]] | unique;
  # a variable read ("pi.enabled"): one key path + field when the variable is one .Values path, else every key behind it
  # $hl = true: also through the helpers the variable was built from (conditions); false: .Values only (reads)
  # (variables built from variables are followed, up to 6 steps: $versionMap <- $versionString <- $imageTag <- .Values...)
  def vdef($f; $name; $at): ($f.vars[$name] // []) as $ds | if $ds == [] then null else ([$ds[] | select(.at <= $at)] | last) // $ds[0] end;
  def vk($f; $h; $v; $hl; $depth; $at): ($v | split(".")) as $p | vdef($f; $p[0]; $at) as $d
    | if $d == null or $depth > 6 then []
      elif ($d.keys | length) == 1 and ($d.incl | length) == 0 and ($d.vars | length) == 0 then [$d.keys[0] + (if ($p | length) > 1 then "." + ($p[1:] | join(".")) else "" end)]
      else ($d.keys + (if $hl then hkeys($h; $d.incl) else [] end) + [$d.vars[] | select(split(".")[0] != $p[0]) | vk($f; $h; .; $hl; $depth + 1; $d.at)[]]) | unique end;
  def vkeys($f; $h; $v; $hl; $at): vk($f; $h; $v; $hl; 0; $at);
  def own($f; $h; $x): ($x.n // $x.line // 0) as $at | ($x.keys + [$x.vars[] | vkeys($f; $h; .; false; $at)[]]) | unique;        # keys a line reads itself (directly or via a variable)
  def via($f; $h; $x): ($x.n // $x.line // 0) as $at | ($x.keys + [$x.vars[] | vkeys($f; $h; .; true; $at)[]] + hkeys($h; $x.incl)) | unique;   # ... or through a helper
  def same($e; $g): ($e == $g) or ($g | startswith($e + ".")) or ($e | startswith($g + "."));
  def root: gsub("(\\$[A-Za-z0-9_]*|\\.global|\\.root|\\.context)\\.Values"; ".Values");
  def gatetext($f; $l): [$l.frames[] | $f.frames[.] | select(.kind != "define" and .kind != "block") | .norm | root] | join("|");
  closure(helpers($b[0])) as $hb | closure(helpers($a[0])) as $ha
  # ---------------- every changed line, both sides
  | [ ($ch[0] | to_entries[] | .key as $file
        | (.value.old[] | . as $n | $b[0][$file] as $f | select($f != null) | {side: "before", f: $f, h: $hb, n: $n, l: $f.lines[$n | tostring]}),
          (.value.new[] | . as $n | $a[0][$file] as $f | select($f != null) | {side: "after", f: $f, h: $ha, n: $n, l: $f.lines[$n | tostring]}))
      | select(.l != null)
      | . as $x
      | {side, file: .f.file, n, struct: .l.struct, norm: (.l.norm | root), gate: gatetext(.f; .l), raw: .l.raw,
         object: (([$x.l.frames[] | $x.f.defines[.] | select(. != null)] | last) as $dn
                  | if $dn != null then "helper \"\($dn)\"" else ((($x.f.kinds[$x.l.doc] // "?") + " " + ($x.f.names[$x.l.doc] // "")) | rtrimstr(" ")) end),
         own: own(.f; .h; .l), via: via(.f; .h; .l)} ] as $raw
  # the blocks around each line, with the keys their conditions read (own side: file + helpers)
  | [ $raw[] | . as $r | (if .side == "before" then $b[0][$r.file] else $a[0][$r.file] end) as $f | (if .side == "before" then $hb else $ha end) as $h
      | $f.lines[$r.n | tostring] as $l
      | .frames = [$l.frames[] as $id | $f.frames[$id] | select(.kind != "define" and .kind != "block") | {id: $id, line, end: ($f.ends[$id] // .line), keys: via($f; $h; .), raw}] ] as $recs
  # the hunk of each changed line, and the hunks whose lines read a key (directly or through a helper) per condition
  | [ $recs[] | . as $r | .hunk = ([$ch[0][$r.file].hunks | to_entries[] | select(.value[if $r.side == "before" then "old" else "new" end] | index($r.n)) | .key] | first) ] as $recs
  # formatting-only hunks: the same text on both sides once all whitespace is removed ("-\n  name:" vs "- name:")
  | [ $recs | group_by("\(.file)\u0001\(.hunk)") | .[] | select(([.[] | select(.side == "before") | .norm] | join("")) == ([.[] | select(.side == "after") | .norm] | join("")))
      | "\(.[0].file)\u0001\(.[0].hunk)" ] as $format_hunks
  | [ $recs[] | "\(.file)\u0001\(.hunk)" as $hk | select(($format_hunks | index($hk)) == null) ] as $recs
  | [ $recs[] | select((.struct | not) and .via != []) | "\(.file)\u0001\(.hunk)\u0001\(.gate)" ] as $keyed_hunks
  | [ $recs[] | select(.side == "before") | "\(.norm)\u0001\(.gate)" ] as $oldsig
  | [ $recs[] | select(.side == "after") | "\(.norm)\u0001\(.gate)" ] as $newsig
  | ($ch[0] | with_entries(.value = {old: (.value.old | map(tostring)), new: (.value.new | map(tostring))})) as $chs
  | ([$b[0][] | .lines[] | .keys[]] | unique) as $read_before
  | ([$a[0][] | .lines[] | .keys[]] | unique) as $read_after
  | [ $recs[] | select(.struct | not)
      | . as $r
      | (if .side == "before" then $newsig else $oldsig end) as $other
      | (("\(.norm)\u0001\(.gate)") as $s | ($other | index($s)) != null) as $moved
      # inside a NEW block (its opening line added, and at least 80 % of its lines; its condition reads a key – git
      # may pair a common line such as {{- end }} with an old one): the keys the block only reuses (read before the
      # PR too) belong to that condition; new keys still count
      # (and mirrored: inside a REMOVED block, keys still read after the PR were only reused by it)
      | (($chs[$r.file][if $r.side == "after" then "new" else "old" end]) // []) as $added
      | ([.frames[] | (.line | tostring) as $open | select(.keys != [] and ($added | index($open)) != null
            and ([range(.line; .end + 1) | tostring | select(. as $x | $added | index($x))] | length) * 5 >= (.end - .line + 1) * 4)] | length > 0) as $newblock
      | select($moved | not)
      | (if $r.side == "after" then $read_before else $read_after end) as $reused
      | (if $newblock then [.own[] | . as $k | select([$reused[] | select(same($k; .))] == [])] else .own end) as $own
      | if $newblock and $own == [] then empty
        elif $own != [] then ($own[] | {key: ., why: "\($r.file):\($r.n) \(if $r.side == "after" then "reads it (line added or changed)" else "read it (line removed or changed)" end)"})
        # a keyless line replaced by (or replacing) a line that reads a key, in the same hunk and under the same
        # conditions, is one changed line that reads that key: its conditions do not count
        elif .via == [] and ("\($r.file)\u0001\($r.hunk)\u0001\($r.gate)" as $hk | $keyed_hunks | index($hk)) == null then
          ([.frames[] | select(.keys != [])] | last // {keys: []} | .keys[] | {key: ., why: "nearest condition around \($r.file):\($r.n) (a changed line that reads no key)"})
        else empty end ] as $r2
  # WHAT changed, hunk by hunk (moves and formatting left out): the object, the conditions around it, the lines
  | [ $recs[] | select(.struct | not) | . as $r | (if .side == "before" then $newsig else $oldsig end) as $other
      | "\(.norm)\u0001\(.gate)" as $s | select(($other | index($s)) == null) ] as $chg
  | ($chg | group_by("\(.file)\u0001\(.hunk)") | map(
      def cap($l): if ($l | length) > 12 then $l[0:12] + ["... (+\($l | length - 12) more lines)"] else $l end;
      {file: .[0].file, object: ([.[].object] | unique | join(", ")),
       condition: ([.[].frames[]] | unique_by(.id) | sort_by(.line) | map(.raw)),
       added: cap([.[] | select(.side == "after") | .raw]), removed: cap([.[] | select(.side == "before") | .raw]),
       keys: ([.[].own[]] | unique)})) as $changes
  | ($r1[0]) as $r1
  | [ $r1[] | {key, kind, why: "\(.file): \(.change)\(if .change == "changed" then " (\(.old) -> \(.new))" else "" end)"} ] as $r1k
  | ($dec[0]) as $dec
  | def present($e; $v): any($dec[] | select(.v == $v); . as $h | $h.p == $e or ($h.p | startswith($e + ".")) or ($h.k == "L" and ($e | startswith($h.p + "."))));
    def classify($k): if present($k; "V") then "values" elif present($k; "G") then "profile" else "undeclared" end;
    def short($w): if ($w | length) > 120 then $w[0:117] + "..." else $w end;
  # R1 keys changed only in a profile file are profile keys even when values.yaml declares them
  ([$r1k[] | select(.kind == "V") | .key]) as $r1v
  | (if $created then [] else
      [ ($r1k[] | .key as $kk | {key, list: (if .kind == "V" then "values" elif ($r1v | index($kk)) != null then "values" else "profile" end), why}),
        ($r2[] | {key, list: classify(.key), why}) ] end) as $all
  | ($all | group_by(.key) | map({key: .[0].key, list: (map(.list) | if index("values") then "values" elif index("profile") then "profile" else "undeclared" end),
                                  why: (map(.why) | unique | .[0:3] | join("; "))})) as $keys
  | {chart: $c, created: $created,
     files: ($files | split("\n") | map(select(. != ""))),
     keys: $keys, changes: $changes,
     # keys the PR adds: added to a values file, or read by a template now and by none before
     added: (([$b[0][] | .lines[] | .keys[]] | unique) as $before_reads
             | ([$r1[] | select(.change == "added") | .key] + [$keys[] | .key as $k | select([$before_reads[] | select(same($k; .))] == []) | $k]) | unique),
     new_files: [$ch[0] | to_entries[] | select(.value.old == []) | .key]}
  ' 2> "$D/jq.err" > "$D/result.json" || { echo "ERROR: analysis of chart $c failed: $(head -3 "$D/jq.err")" >&2; exit 1; }
  CJSON+=("$D/result.json")
done

# ---------------------------------------------------------------- feature ---
CAT=${ANALYZER_CATALOG:-}
if [ -z "$CAT" ]; then CAT=$T/catalog.json; yq -o=json '.features' "$HERE/../features/catalog.yaml" 2>/dev/null | jq '[.[] | {id, chart, title, values: (.values // [])}]' > "$CAT" 2>/dev/null || echo '[]' > "$CAT"; fi
PRTEXT=$(cat "${ANALYZER_PR_TEXT:-/dev/null}" 2>/dev/null)
meta=$(for c in "${!CH_META[@]}"; do jq -cn --arg c "$c" --arg k "${CH_META[$c]}" '{key: $c, value: ($k | split(","))}'; done | jq -cs 'from_entries')
cat "${CJSON[@]}" /dev/null | jq -s --slurpfile cat "$CAT" --argjson meta "$meta" --arg text "$PRTEXT" '
  def same($e; $f): ($e == $f) or ($f | startswith($e + ".")) or ($e | startswith($f + "."));
  def words(s): [s | ascii_downcase | gsub("[^a-z0-9]+"; " ") | split(" ")[] | select(length >= 4) | sub("s$"; "")]
    - ["chart", "with", "from", "that", "this", "when", "into", "only", "uptycs", "value", "default", "customer", "added", "update", "change", "merge", "pull", "request", "branch", "helm", "k8sosquery", "kubequery", "osquery", "kubernete", "file", "then", "have", "will", "also", "each", "every", "should"];
  . as $ch | $cat[0] as $cat
  | [$ch[] | .chart as $c | .keys[] | . + {chart: $c}] as $keys
  # every catalog feature of a changed chart, with the found keys it covers
  | [$cat[] | . as $f | select([$ch[].chart] | index($f.chart))
       | {id, hits: [$keys[] | select(.chart == $f.chart) | .key as $k | select(any($f.values[]; same(.; $k))) | .key] | unique}
       | select(.hits != [])] as $matched
  # keys the PR adds that no existing feature covers -> a new feature
  | [$ch[] | .chart as $c | .added[] | . as $k | select([$cat[] | select(.chart == $c) | .values[] | select(same(.; $k))] == []) | "\($c):\($k)"] as $unmatched_added
  | ($matched | map(.hits | length) | max // 0) as $best
  | [$matched[] | select((.hits | length) == $best) | .id] as $top
  | (if $unmatched_added != [] and $top != [] then
       {feature: "ambiguous", candidates: ($top + ["new"]), why: "keys \($unmatched_added | join(", ")) are new (no existing feature covers them) while \($top | join(", ")) also matches \($best) found key(s)"}
     elif $unmatched_added != [] then
       {feature: "new", candidates: ["new"], why: "keys \($unmatched_added | join(", ")) are added and no existing catalog feature covers them"}
     elif ($top | length) == 1 then
       # keys point to one feature; when the PR has a text and it never names that feature, the PR may add a new
       # behaviour on the keys of that feature (e.g. new RBAC rules gated by an existing flag): say so, do not pick
       (words($text) | unique) as $w | [$cat[] | select(.id == $top[0])][0] as $tf
       | ([words("\($tf.id) \($tf.title)")[] | select(. as $x | $w | index($x))] | length) as $tn
       | if ($w | length) > 0 and $tn == 0 then
           {feature: "ambiguous", candidates: ($top + ["new"]), why: "found keys \([$matched[] | select(.id == $top[0]) | .hits[]] | join(", ")) belong to \($top[0]) (\($tf.title)), but the PR text never mentions it – the PR may add a new behaviour on those keys"}
         else {feature: $top[0], candidates: $top, why: "found keys \([$matched[] | select(.id == $top[0]) | .hits[]] | join(", ")) belong to \($top[0])\(if $tn > 0 then " (the PR text names it too)" else "" end)"} end
     elif ($top | length) > 1 then
       # a tie on keys: the PR text may break it (one candidate shares more words with it), else ambiguous
       (words($text) | unique) as $w
       | [$cat[] | . as $f | select($top | index($f.id)) | {id, n: ([words("\(.id) \(.title)")[] | select(. as $x | $w | index($x))] | unique | length)}] as $tw
       | ($tw | map(.n) | max // 0) as $twb | [$tw[] | select(.n == $twb) | .id] as $twt
       | if $twb > 0 and ($twt | length) == 1 then
           {feature: $twt[0], candidates: $top, why: "\($top | join(", ")) each cover \($best) found key(s); the PR text shares \($twb) word(s) with \($twt[0]) only"}
         else {feature: "ambiguous", candidates: $top, why: "\($top | join(", ")) each cover \($best) found key(s) and the PR text does not single one out"} end
     else
       (words($text) | unique) as $w
       | [$cat[] | .chart as $cc | select([$ch[].chart] | index($cc)) | {id, n: ([words("\(.id) \(.title)")[] | select(. as $x | $w | index($x))] | unique | length)} | select(.n > 0)] as $tm
       | ($tm | map(.n) | max // 0) as $tb | [$tm[] | select(.n == $tb) | .id] as $tt
       | if ($tt | length) == 1 then {feature: $tt[0], candidates: $tt, why: "no key decides; the PR text shares \($tb) word(s) with \($tt[0])"}
         elif ($tt | length) > 1 then {feature: "ambiguous", candidates: $tt, why: "no key decides; the PR text matches \($tt | join(", ")) equally"}
         else {feature: "ambiguous", candidates: [], why: "no key and no PR text matches an existing catalog feature (new feature or not in the catalog?)"} end
     end) as $fe
  | def lst(l): [$ch[] | .chart as $c | {key: $c, value: [.keys[] | select(.list == l) | .key]}] | map(select(.value != [] or l == "values")) | from_entries;
  {charts: [$ch[].chart],
   values_keys: lst("values"), profile_keys: lst("profile"), undeclared_keys: lst("undeclared"),
   feature: $fe.feature, feature_candidates: $fe.candidates,
   metadata_only: $meta,
   templates_changed: ([$ch[] | {key: .chart, value: [.files[] | select(startswith("templates/"))]}] | from_entries),
   changes: ([$ch[] | {key: .chart, value: .changes}] | from_entries),
   explain: {charts: ([$ch[] | {key: .chart, value: (if .created then "new chart (every key new, none listed)" else "changed: " + (.files | join(", ")) end)}] | from_entries),
             keys: ([$keys[] | {key: "\(.chart):\(.key)", value: .why}] | from_entries),
             feature: $fe.why,
             metadata_only: ($meta | with_entries(.value = "only Chart.yaml " + (.value | join(", ")) + " changed: metadata, not behaviour"))}}'
