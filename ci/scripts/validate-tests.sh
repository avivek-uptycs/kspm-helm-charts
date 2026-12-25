#!/usr/bin/env bash
# =============================================================================
# validate-tests.sh – plan piece 5: does every NEW test really prove something about this PR? Nothing it is
# given is trusted (rule generator now, AI later): every test is run, broken code is run against it, and the
# answer is per test, with the reason.
#
# Usage: ci/scripts/validate-tests.sh <before-dir> <after-dir> <spec> <chart>:<test file> ...
#   before-dir / after-dir  the code before the PR (main) and the PR's code, each with charts/<chart>/
#   spec                    the PR's spec (pr, expected_behavior) – tests name its lines: [spec positive 2]
#   <chart>:<test file>     a new helm-unittest suite for that chart (values paths relative to the chart's tests/)
#
# Per test case (in this order; the first check that fails decides):
#   1 format      valid suite, not skipped, every named template exists, names one spec line [spec <kind> <n>]
#                 that exists; [baseline-same] only on negative / edge lines
#   7 duplicate   same MEANING as an existing test or an earlier new one (same templates, same values once values
#                 files and set are merged – however written – same release / capabilities, and every assert
#                 already made there): DROPPED and reported, does not fail the run
#   2 PR          passes on the PR's code
#   3 main        fails on main (proves new behaviour); passing on main is accepted only for [baseline-same]
#                 (reported apart); a [baseline-same] test that FAILS on main is wrong about main: rejected
#   5 mutations   breaks of the changed code (lib/mutate.awk always=1 on changed template lines – incl. with-always,
#                 the "condition forced true" break of a with – + every changed values.yaml default set back to
#                 main's value): which tests catch each break; a test that catches none while there are breaks to
#                 catch is rejected (it proves nothing about the change) – except a crash test (only failedTemplate)
#                 that fails once the PR's templates and values are set back to main: the crash is the PR's. A break no test catches is NO OUTPUT
#                 CHANGE (not scored, listed apart) only when the parsed YAML is the same for every input set
#                 (defaults, profiles, every new and existing test's inputs; chance masked) AND some input set
#                 reaches it (template: the text changes; values: a probe value changes the output) – else SURVIVED
# Then, with the accepted tests:
#   4 blocks      every side of every changed if / with / range, and the side holding each changed line inside
#                 an unchanged block: which tests take it (lib/coverage-branches.sh, markers per test); blocks the
#                 PR does not touch are not listed
#   6 promises    an expected_behavior line is covered only by an ACCEPTED test that names it (checks 2, 3, 5)
#   8 existing    existing tests (before vs after, by meaning): deleted, skipped, assert removed or loosened
#                 (equal -> contains -> exists) = WEAKENED; expected value or inputs changed = CHANGED (named)
# Exit: 0 every test accepted, nothing left open | 1 a test rejected or an existing test weakened |
#       3 only gaps (break survived, block side or promise without a test) | 2 usage / measurement error.
# Output: report on stdout; VALIDATE_OUT=<dir> also writes report.json + report.txt there.
# Env: VALIDATE_JOBS (workers, default CPU count), VALIDATE_TIMEOUT (s per run, default 120),
#      VALIDATE_KEEP=1 keeps the work dir (path on stderr) for debugging
# Needs: bash, git, jq, yq, awk, helm + helm-unittest (CI tool image). Runs chart code only – no secrets needed.
# =============================================================================
set -uo pipefail
REPO=$(pwd); HERE=$(cd "$(dirname "$0")" && pwd); LIB=$HERE/lib
usage() { sed -n '/^# Usage/,/^#   <chart>:<test file>/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[ $# -ge 4 ] || usage
B=$(cd "$1" 2>/dev/null && pwd) || usage; A=$(cd "$2" 2>/dev/null && pwd) || usage; SPEC=$3; shift 3
[ -f "$SPEC" ] || { echo "ERROR: spec $SPEC not found" >&2; exit 2; }
for t in git jq yq awk helm; do command -v $t > /dev/null || { echo "ERROR: $t not found – run inside the CI tool image" >&2; exit 2; }; done
JOBS=${VALIDATE_JOBS:-$(nproc)}; TIMEOUT=${VALIDATE_TIMEOUT:-120}
T=$(mktemp -d); KEEP_TMP=${VALIDATE_KEEP:-0}; trap '[ "$KEEP_TMP" = 1 ] && echo "work dir kept: $T" >&2 || rm -rf "$T"' EXIT
ERRORS=()
err() { ERRORS+=("$1"); echo "ERROR: $1" >&2; }
# shellcheck source=lib/coverage-mutations.sh
. "$LIB/coverage-mutations.sh"   # _mut_dead_helpers, MUT_BLOBS
# shellcheck source=lib/coverage-branches.sh
. "$LIB/coverage-branches.sh"    # branches_chart

# ------------------------------------------------------------------- spec ---
PR=$(yq -r '.pr // ""' "$SPEC"); SPECJ=$(yq -o=json '.expected_behavior // {}' "$SPEC") || { echo "ERROR: cannot read $SPEC" >&2; exit 2; }
[ -n "$PR" ] || { echo "ERROR: $SPEC has no pr" >&2; exit 2; }

# ------------------------------------------------------------ work copies ---
copy() { mkdir -p "$2"; [ -d "$1/charts" ] && cp -r "$1/charts" "$2/"; mkdir -p "$2/charts"; ln -s "$REPO/ci" "$2/ci"; }
copy "$A" "$T/pr"; copy "$B" "$T/main"

# meanings <suite file> <tests dir for values paths> <label> [bypath] -> JSON list (lib/test-meaning.jq)
#   bypath=1 (check 8 only): a values file of the CHART itself (inside the chart, outside tests/, e.g. ../gke-values.yaml)
#   counts by its path, not its content – the PR may change its own chart files; that is not an edit of the test
#   (real PR 61: it changed gke-values.yaml and 19 untouched gke tests looked CHANGED).
# normpath <path> -> absolute path with . and .. removed by text only (symlinks NOT followed, path need not exist).
# Not realpath -m: the tool image's realpath is busybox, which has no -m (Jenkins #73 logged
# "realpath: -m: No such file or directory" once per values file, and a path that does not exist came back empty).
normpath() {
  local p=$1 s parts=()
  [[ $p == /* ]] || p=$PWD/$p
  IFS=/ read -ra _np <<<"$p"
  for s in "${_np[@]}"; do
    case $s in ''|.) ;; ..) [ ${#parts[@]} -gt 0 ] && unset 'parts[${#parts[@]}-1]' ;; *) parts+=("$s") ;; esac
  done
  local IFS=/; echo "/${parts[*]}"
}
meanings() {
  local f=$1 d=$2 vf='{}' p rp cdir
  cdir=$(normpath "$d/..")
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    rp=$(normpath "$d/$p")
    if [ "${4:-0}" = 1 ] && [[ "$rp" == "$cdir"/* && "$rp" != "$cdir"/tests/* ]]; then
      vf=$(jq -c --arg p "$p" '.[$p] = {"__chart_file__": $p}' <<<"$vf")
    elif [ -f "$d/$p" ]; then vf=$(jq -c --arg p "$p" --argjson v "$(yq -o=json -I0 . "$d/$p" 2>/dev/null || echo '{}')" '.[$p] = ($v // {})' <<<"$vf")
    else vf=$(jq -c --arg p "$p" '.[$p] = {"__missing__": $p}' <<<"$vf"); fi
  done < <(yq -r '[.values[]?, .tests[]?.values[]?] | unique | .[]' "$f" 2>/dev/null)
  yq -o=json "$f" 2>/dev/null | jq -c --argjson vf "$vf" --arg file "$3" -f "$LIB/test-meaning.jq"
}
existing_meanings() {  # existing_meanings <tree> <chart> [bypath] -> JSON list of every existing case
  local f d=$1/charts/$2/tests
  for f in "$d"/*_test.yaml; do [ -f "$f" ] && meanings "$f" "$d" "$(basename "$f")" "${3:-0}"; done | jq -cs 'add // []'
}

# =============================================================== check 1 ===
echo "== Validator: PR $PR – $# new test file(s)"
echo '[]' > "$T/cases.json"; fno=0
for arg in "$@"; do
  fno=$((fno + 1)); chart=${arg%%:*}; src=${arg#*:}
  [ "$chart" != "$arg" ] && [ -n "$chart" ] || { err "argument '$arg' is not <chart>:<test file>"; continue; }
  inst="vt${fno}_$(basename "$src" | sed 's/_test\.yaml$//; s/\.yaml$//')_test.yaml"
  tpls=$( (cd "$A/charts/$chart/templates" 2>/dev/null && ls) | jq -R -s -c 'split("\n") | map(select(. != ""))')
  if [ ! -d "$A/charts/$chart" ]; then fmt='{"file":"chart '"$chart"' does not exist in the PR code"}'
  elif ! sj=$(yq -o=json "$src" 2>/dev/null) || [ -z "$sj" ] || [ "$sj" = null ]; then fmt='{"file":"not a valid YAML file"}'
  else fmt=$(jq -c --argjson t "$tpls" --argjson sp "$SPECJ" '
      def tpl: sub("^templates/"; "");
      def lst(x): if x == null then [] elif (x | type) == "array" then x else [x] end;
      . as $s
      | if (type != "object") or ((.tests | type) != "array") or (.tests | length) == 0 then {file: "no tests: list (not a helm-unittest suite)"}
        elif has("skip") then {file: "the whole suite is skipped"}
        else {cases: [.tests | to_entries[] | .key as $i | .value as $c
          | ([lst($s.templates), lst($s.template), lst($c.templates), lst($c.template), [($c.asserts // [])[] | .template // empty]]
             | add | map(tpl) | unique | map(select(. as $x | $t | index($x) | not))) as $miss
          | (($c.it // "") | tostring) as $it
          | ([$it | scan("\\[spec (positive|negative|edge) ([0-9]+)\\]")] | map({kind: .[0], n: (.[1] | tonumber)})) as $tags
          | ($it | test("\\[baseline-same\\]")) as $bs
          | {i: $i, it: $it, tags: $tags, baseline_same: $bs,
             bad: (if ($c | type) != "object" or $it == "" then "no it: name"
                   elif $c | has("skip") then "skipped (skip:)"
                   elif (($c.asserts // []) | length) == 0 then "no asserts – checks nothing"
                   elif $miss != [] then "names templates the chart does not have: \($miss | join(", "))"
                   elif ($tags | length) == 0 then "names no spec line ([spec positive|negative|edge <n>] in it:)"
                   elif ($tags | length) > 1 then "names more than one spec line – one test, one promise"
                   elif (($sp[$tags[0].kind] // []) | length) < $tags[0].n or $tags[0].n < 1 then "names [spec \($tags[0].kind) \($tags[0].n)], which the spec does not have"
                   elif $bs and $tags[0].kind == "positive" then "[baseline-same] is allowed only on negative or edge lines (a positive line is new behaviour)"
                   else null end)}]} end' <<<"$sj") || fmt='{"file":"cannot read the suite"}'
  fi
  # shellcheck disable=SC1010  # "fi" here is a jq variable name, not the shell keyword
  jq -c --arg chart "$chart" --arg src "$src" --arg inst "$inst" --argjson fi "$fno" --argjson f "$fmt" '
    . + (if $f.file then [{vid: "VT-\($fi)-0", chart: $chart, src: $src, inst: $inst, it: "(whole file)", tags: [], baseline_same: false,
                           status: "rejected", check: 1, reason: $f.file}]
         else [$f.cases[] | {vid: "VT-\($fi)-\(.i)", idx: .i, chart: $chart, src: $src, inst: $inst, it, tags, baseline_same,
                             status: (if .bad then "rejected" else "candidate" end), check: (if .bad then 1 else null end), reason: .bad}] end)' \
    "$T/cases.json" > "$T/c.tmp" && mv "$T/c.tmp" "$T/cases.json"
done
[ "${#ERRORS[@]}" = 0 ] || exit 2
CHARTS=$(jq -r '[.[].chart] | unique | .[]' "$T/cases.json")

# =============================================================== check 7 ===
# meaning of every new case (values paths resolved in the PR chart's tests/), then: duplicate of an existing case
# or of an earlier new candidate = same inputs, every assert already there
for c in $CHARTS; do existing_meanings "$A" "$c" > "$T/exist-$c.json"; done
for row in $(jq -r '[.[] | select(.status == "candidate") | "\(.chart)|\(.src)"] | unique | .[]' "$T/cases.json"); do
  c=${row%%|*}; s=${row#*|}
  meanings "$s" "$A/charts/$c/tests" "$s" | jq -c --arg c "$c" --arg s "$s" 'to_entries | map(.value + {chart: $c, src: $s, idx: .key})'
done | jq -cs 'add // []' > "$T/newm.json"
# existing meanings go through a FILE: with the real suite (~440 tests) they are far bigger than a command line may be
# ("Argument list too long" – found on the real PR 61 run, 8b); a failure here is an error, never "no duplicates"
for c in $CHARTS; do jq -c --arg c "$c" 'map(. + {chart: $c})' "$T/exist-$c.json"; done | jq -cs 'add // []' > "$T/exall.json" \
  || err "cannot read the existing tests for the duplicate check"
if jq -c --slurpfile nm "$T/newm.json" --slurpfile exs "$T/exall.json" '
  def dup($a; $b): $a.inputs == $b.inputs and ($b.skip | not) and all($a.asserts[]; . as $x | $b.asserts | index([$x]) != null);
  $exs[0] as $ex
  |   reduce range(0; length) as $k (.;
    .[$k] as $c
    | if $c.status != "candidate" then .
      else ([$nm[0][] | select(.chart == $c.chart and .src == $c.src and .idx == $c.idx)][0]) as $m
      | . as $all
      | ([$ex[] | select(.chart == $c.chart) | select(dup($m; .)) | "existing \(.file): \(.it)"]
         + [range(0; $k) as $j | $all[$j] | select(.status == "candidate" and .chart == $c.chart)
            | . as $o | [$nm[0][] | select(.chart == $o.chart and .src == $o.src and .idx == $o.idx)][0] as $om
            | select(dup($m; $om)) | "new \($o.src): \($o.it)"]) as $d
      | if $d == [] then . else .[$k] += {status: "duplicate", check: 7, reason: "same meaning as \($d[0])"} end end)' \
  "$T/cases.json" > "$T/c.tmp"; then mv "$T/c.tmp" "$T/cases.json"
else err "duplicate check (check 7) failed – duplicates cannot be ruled out"; fi

# ------------------------------------------------ install the candidates ---
# install <tree> <status filter>: each source suite as charts/<chart>/tests/<inst>, its cases renamed to their vid,
# only the cases still in the running
install() {
  local tree=$1 row c s inst keep
  rm -f "$tree"/charts/*/tests/vt*_test.yaml
  for row in $(jq -r --arg st "$2" '[.[] | select(.status | test($st)) | "\(.chart)|\(.src)|\(.inst)"] | unique | .[]' "$T/cases.json"); do
    IFS='|' read -r c s inst <<<"$row"
    [ -d "$tree/charts/$c" ] || continue
    mkdir -p "$tree/charts/$c/tests"
    keep=$(jq -c --arg s "$s" --arg st "$2" '[.[] | select(.src == $s and (.status | test($st))) | {(.idx | tostring): .vid}] | add // {}' "$T/cases.json")
    yq -o=json "$s" | jq --argjson k "$keep" '.tests = [.tests | to_entries[] | (.key | tostring) as $i | select($k | has($i)) | .value.it = $k[$i] | .value]' \
      | yq -P > "$tree/charts/$c/tests/$inst" || err "cannot install $s"
  done
}
# runtests <tree> <chart> <out tsv> [<suite files>]: vid <TAB> pass|fail|notrun ; every vid of the installed files
runtests() {
  local tree=$1 c=$2 out=$3 files fargs=() f rc=0
  files=$(cd "$tree/charts/$c/tests" 2>/dev/null && ls vt*_test.yaml 2>/dev/null)
  : > "$out"; [ -n "$files" ] || return 0
  for f in $files; do fargs+=(-f "tests/$f"); done
  (cd "$tree/charts" && timeout "$TIMEOUT" helm unittest -t JUnit -o "$out.xml" "${fargs[@]}" "$c") > "$out.log" 2>&1 || rc=$?
  [ "$rc" = 124 ] || [ "$rc" = 143 ] && { echo TIMEOUT > "$out.rc"; } || echo "$rc" > "$out.rc"
  awk '/<testcase / { n = $0; sub(/.*name="/, "", n); sub(/".*/, "", n); st = "pass"; cur = n }
       /<failure|<error/ && cur != "" { st = "fail" }
       /<skipped/ && cur != "" { st = "notrun" }
       /<\/testcase>/ && cur != "" { print cur "\t" st; cur = "" }' "$out.xml" 2>/dev/null > "$out.res"
  for f in $files; do yq -r '.tests[].it' "$tree/charts/$c/tests/$f"; done | while IFS= read -r v; do
    r=$(awk -F'\t' -v v="$v" '$1 == v {print $2; exit}' "$out.res"); echo -e "$v\t${r:-notrun}"
  done > "$out"
}

# ========================================================== checks 2 + 3 ===
install "$T/pr" '^candidate$'; install "$T/main" '^candidate$'
for c in $CHARTS; do
  runtests "$T/pr" "$c" "$T/run-pr-$c.tsv"
  if [ -d "$T/main/charts/$c" ]; then runtests "$T/main" "$c" "$T/run-main-$c.tsv"
  else jq -r --arg c "$c" '.[] | select(.chart == $c and .status == "candidate") | "\(.vid)\tfail"' "$T/cases.json" > "$T/run-main-$c.tsv"; fi
done
cat "$T"/run-pr-*.tsv 2>/dev/null | jq -R -s -c 'split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[1]}) | add // {}' > "$T/pr.json"
cat "$T"/run-main-*.tsv 2>/dev/null | jq -R -s -c 'split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[1]}) | add // {}' > "$T/main.json"
jq -c --slurpfile p "$T/pr.json" --slurpfile m "$T/main.json" '
  map(if .status != "candidate" then .
      else ($p[0][.vid] // "notrun") as $pr | ($m[0][.vid] // "notrun") as $mn | . + {on_pr: $pr, on_main: $mn}
      | if $pr != "pass" then . + {status: "rejected", check: 2, reason: (if $pr == "notrun" then "did not run on the PR code (suite error)" else "fails on the PR code" end)}
        elif $mn == "pass" and (.baseline_same | not) then . + {status: "rejected", check: 3, reason: "passes on main too – proves nothing about this PR (mark [baseline-same] only if the line is about unchanged behaviour)"}
        elif $mn != "pass" and .baseline_same then . + {status: "rejected", check: 3, reason: "marked [baseline-same] but fails on main – main behaves differently"}
        else . end end)' "$T/cases.json" > "$T/c.tmp" && mv "$T/c.tmp" "$T/cases.json"

# =============================================================== check 5 ===
# changed lines of the PR (after side) per template file: chart <TAB> file <TAB> line
changed_lines() {  # changed_lines <chart>
  local f o
  for f in "$A/charts/$1/templates"/*; do
    [ -f "$f" ] || continue; o="$B/charts/$1/templates/$(basename "$f")"; [ -f "$o" ] || o=/dev/null
    awk 1 "$o" > "$T/cl.old"; awk 1 "$f" > "$T/cl.new"   # a line break added at the end of the file is no change of that line
    git diff --no-index -U0 --no-color "$T/cl.old" "$T/cl.new" 2>/dev/null | awk -v f="$(basename "$f")" '
      /^@@ / { split($3, a, ","); s = substr(a[1], 2) + 0; n = (2 in a) ? a[2] + 0 : 1; for (j = s; j < s + n; j++) print f "\t" j }'
  done
}
# values breaks: every values.yaml leaf the PR added (-> removed) or changed (-> main value); a list = one leaf
values_mutants() {  # values_mutants <chart> -> id-less rows: values.yaml <TAB> path json <TAB> old json|DELETE <TAB> text
  local a="$A/charts/$1/values.yaml" b="$B/charts/$1/values.yaml"
  [ -f "$a" ] || return 0
  jq -r -n --argjson a "$(yq -o=json -I0 . "$a" 2>/dev/null || echo '{}')" --argjson b "$( [ -f "$b" ] && yq -o=json -I0 . "$b" 2>/dev/null || echo '{}')" '
    def lv: [paths(true) as $p | select(all($p[]; type == "string")) | select(getpath($p) | (type != "object") or length == 0)
             | select([$p | . as $q | range(1; length) | $q[0:.]] | all(. as $pp | $a | getpath($pp) | type == "object")) | $p];
    ($a // {}) as $a | ($b // {}) as $b
    | [$a | lv[] ] as $ps
    | $ps[] | . as $p | ($a | getpath($p)) as $new | (try ($b | getpath($p)) catch null) as $old
    | select($new != $old)
    | ["values.yaml", ($p | tojson), (if $old == null then "DELETE" else ($old | tojson) end),
       ("\($p | join(".")): \(if $old == null then "added key removed" else "default set back to main (\($new | tojson) -> \($old | tojson))" end)")] | @tsv'
}
mut_apply() {  # mut_apply <chart dir> <row fields...>: apply one break in place
  local cd=$1 kind=$2; shift 2
  if [ "$kind" = values ]; then
    local p=$1 v=$2 tmp="$cd/values.yaml.tmp"
    if [ "$v" = DELETE ]; then yq -o=json "$cd/values.yaml" | jq --argjson p "$p" 'delpaths([$p])' > "$tmp"
    else yq -o=json "$cd/values.yaml" | jq --argjson p "$p" --argjson v "$v" 'setpath($p; $v)' > "$tmp"; fi && mv "$tmp" "$cd/values.yaml"
  else
    local file=$1 off=$2 len=$3 repl=$4 orig=$5 tf="$cd/templates/$1"
    [ "$repl" = - ] && repl=""
    MUT_REPL="$repl" MUT_ORIG="$orig" awk -v file="$file" -v mode=apply -v off="$off" -v len="$len" -f "$LIB/mutate.awk" "$T/morig/$CH/$file" > "$tf.new" \
      && ! cmp -s "$tf.new" "$T/morig/$CH/$file" && mv "$tf.new" "$tf"
  fi
}
# ---- no output change (B/C): a break no test catches is "NO OUTPUT CHANGE" (not scored) only when, for EVERY input
# set (chart defaults, each profile values file, the inputs of every new and existing test), the rendered output
# parsed as YAML is the same, and – for a template break – at least one input set reaches the broken code (the raw
# text changes there). Chance (certificates, timestamps) = what differs between two renders of the unbroken chart:
# those YAML leaves / text lines are left out of the comparison; output whose shape changes by chance is unusable
# and the break stays SURVIVED.
inputsets() {  # inputsets <chart> -> one JSON input set per line, duplicates removed
  local c=$1 d="$A/charts/$1/tests" f p
  { echo '{}'
    for p in "$A/charts/$c"/*-values.yaml; do [ -f "$p" ] && jq -cn --arg p "$p" '{vf: [$p]}'; done
    for f in $(jq -r --arg c "$c" '[.[] | select(.chart == $c) | .src] | unique | .[]' "$T/cases.json") "$d"/*_test.yaml; do
      [ -f "$f" ] || continue
      yq -o=json "$f" 2>/dev/null | jq -c --arg d "$d" '
        def lst(x): if x == null then [] elif (x | type) == "array" then x else [x] end;
        def pairs(x): if (x | type) == "object" then (x | to_entries | map([.key, .value])) else [] end;
        def abs: if startswith("/") then . else "\($d)/\(.)" end;
        . as $s | ($s.tests // [])[]? | select(type == "object") | . as $t
        | {vf: ([lst($s.values)[], lst($t.values)[]] | map(abs)), set: (pairs($s.set) + pairs($t.set)),
           release: (($s.release // {}) * ($t.release // {})), cap: (($s.capabilities // {}) * ($t.capabilities // {}))}
        | with_entries(select(.value != [] and .value != {}))' 2>/dev/null
    done; } | jq -c 'select(all((.vf // [])[]; true))' | awk '!seen[$0]++'
}
render_set() {  # render_set <chart dir> <input set json> <out prefix>: <out>.txt raw (or RENDER ERROR), <out>.json parsed
  local cd=$1 is=$2 o=$3 args=() a f
  for f in $(jq -r '(.vf // [])[]' <<<"$is"); do [ -f "$f" ] || { echo "RENDER ERROR: values file $f missing" > "$o.txt"; echo '"RENDER ERROR"' > "$o.json"; return; }; args+=(-f "$f"); done
  while IFS= read -r -d '' a; do args+=("$a"); done < <(jq -j '
    ((.set // [])[] | "--set-json\u0000\(.[0])=\(.[1] | tojson)\u0000"),
    "--namespace\u0000\(.release.namespace // "NAMESPACE")\u0000",
    (if .cap.majorVersion then "--kube-version\u0000v\(.cap.majorVersion).\(.cap.minorVersion // 0).0\u0000" else empty end),
    ((.cap.apiVersions // [])[] | "--api-versions\u0000\(.)\u0000")' <<<"$is")
  if timeout "$TIMEOUT" helm template "$(jq -r '.release.name // "release-name"' <<<"$is")" "$cd" "${args[@]}" > "$o.txt" 2> "$o.err"; then
    yq ea -o=json -I0 '[.] | map(select(. != null))' "$o.txt" > "$o.json" 2>/dev/null || echo '"UNPARSABLE"' > "$o.json"
  else { echo "RENDER ERROR"; head -1 "$o.err"; } > "$o.txt"; echo '"RENDER ERROR"' > "$o.json"; fi
}
eq_prepare() {  # eq_prepare <chart>: input sets + two renders of the unbroken chart each, chance masks; $T/eq-<chart>/
  local c=$1 E="$T/eq-$1" i n j
  rm -rf "$E"; mkdir -p "$E"; inputsets "$c" > "$E/sets"; n=$(wc -l < "$E/sets")
  for j in $(seq 1 "$JOBS"); do
    ( i=0; while IFS= read -r is; do i=$((i + 1)); [ $(( (i - 1) % JOBS + 1 )) = "$j" ] || continue
        render_set "$T/pr/charts/$c" "$is" "$E/o1.$i"; render_set "$T/pr/charts/$c" "$is" "$E/o2.$i"
        # chance: text lines (same count) and YAML leaves that differ between the two renders
        if [ "$(wc -l < "$E/o1.$i.txt")" = "$(wc -l < "$E/o2.$i.txt")" ]; then
          paste -d '\001' "$E/o1.$i.txt" "$E/o2.$i.txt" | awk -F'\001' '$1 != $2 {print NR}' > "$E/noise.$i"; else echo UNSTABLE > "$E/noise.$i"; fi
        jq -c -n --slurpfile a "$E/o1.$i.json" --slurpfile b "$E/o2.$i.json" '
          def shape: if type == "object" then with_entries(.value |= shape) elif type == "array" then map(shape) else null end;
          if ($a[0] | shape) != ($b[0] | shape) then "UNSTABLE"
          else [$a[0] | paths(scalars)] | map(. as $p | select(($a[0] | getpath($p)) != ($b[0] | getpath($p)))) end' > "$E/mask.$i"
      done < "$E/sets" ) &
  done; wait
  echo "$n"
}
eq_check() {  # eq_check <chart> <mutated chart dir> <tpl|values> <work prefix> [values path json] -> reason when NO OUTPUT CHANGE
  local c=$1 cd=$2 kind=$3 w=$4 vp=${5:-} E="$T/eq-$1" i=0 is reached=0 n
  n=$(wc -l < "$E/sets")
  while IFS= read -r is; do i=$((i + 1))
    grep -q UNSTABLE "$E/noise.$i" "$E/mask.$i" && return 1
    render_set "$cd" "$is" "$w"
    jq -e -n --slurpfile a "$E/o1.$i.json" --slurpfile m "$w.json" --slurpfile k "$E/mask.$i" '
      def clean($x): reduce $k[0][] as $p ($x; try setpath($p; "<chance>") catch .);
      clean($a[0]) == clean($m[0])' > /dev/null || return 1
    if [ "$reached" = 0 ]; then
      if [ "$(wc -l < "$E/o1.$i.txt")" != "$(wc -l < "$w.txt")" ]; then reached=1
      else paste -d '\001' "$E/o1.$i.txt" "$w.txt" | awk -F'\001' 'NR == FNR && FILENAME == ARGV[1] {skip[$1] = 1; next} $1 != $2 && !(FNR in skip) {f = 1} END {exit !f}' "$E/noise.$i" - && reached=1; fi
    fi
  done < "$E/sets"
  if [ "$kind" = values ]; then
    # reached = some input set reads the key: set to a probe value, the text changes there (else it stays a gap)
    yq -o=json "$cd/values.yaml" | jq --argjson p "$vp" 'setpath($p; "__vt_probe__")' > "$cd/values.yaml.tmp" && mv "$cd/values.yaml.tmp" "$cd/values.yaml" || return 1
    i=0; while IFS= read -r is; do i=$((i + 1))
      render_set "$cd" "$is" "$w.probe"
      if [ "$(wc -l < "$E/o1.$i.txt")" != "$(wc -l < "$w.probe.txt")" ]; then reached=1; break; fi
      paste -d '\001' "$E/o1.$i.txt" "$w.probe.txt" | awk -F'\001' 'NR == FNR && FILENAME == ARGV[1] {skip[$1] = 1; next} $1 != $2 && !(FNR in skip) {f = 1} END {exit !f}' "$E/noise.$i" - && { reached=1; break; }
    done < "$E/sets"
    [ "$reached" = 1 ] || return 1   # no input set reads the key: stays a gap
    echo "the key is read (a probe value changes the output) but removing / reverting it gives the same output for all $n input sets"
  elif [ "$reached" = 1 ]; then echo "reached (text changes) but the same YAML for all $n input sets – formatting only"
  else return 1; fi   # never reached: no input set runs this code -> stays a gap
}
mut_worker() {  # mut_worker <n>: run the breaks in todo.<n>; results in res.<n>: id <TAB> status <TAB> killers
  local n=$1; local cd="$T/mw$n/charts/$CH" id kind a1 a2 a3 a4 a5 rest killers why   # two locals: in ONE local, $n would still be the caller's n
  while IFS=$'\t' read -r id kind a1 a2 a3 a4 a5 rest; do
    if ! mut_apply "$cd" "$kind" "$a1" "$a2" "$a3" "$a4" "$a5"; then printf '%s\tHARNESS\t-\n' "$id" >> "$T/res.$n"
    else
      runtests "$T/mw$n" "$CH" "$T/mw$n.run"
      if [ "$(cat "$T/mw$n.run.rc")" = TIMEOUT ]; then printf '%s\tTIMEOUT\t-\n' "$id" >> "$T/res.$n"
      else
        killers=$(awk -F'\t' '$2 != "pass" {print $1}' "$T/mw$n.run" | paste -sd, -)
        if [ -z "$killers" ]; then
          if why=$(eq_check "$CH" "$cd" "$kind" "$T/mw$n.eq" "$a1"); then printf '%s\tNO OUTPUT CHANGE\t-\t%s\n' "$id" "$why" >> "$T/res.$n"
          else printf '%s\tSURVIVED\t-\n' "$id" >> "$T/res.$n"; fi
        elif (cd "$T/mw$n/charts" && helm template "$CH" > /dev/null 2>&1); then printf '%s\tKILLED\t%s\n' "$id" "$killers" >> "$T/res.$n"
        else printf '%s\tINVALID\t%s\n' "$id" "$killers" >> "$T/res.$n"; fi
      fi
    fi
    rm -rf "$cd/templates" "$cd/values.yaml"; cp -r "$T/morig/$CH" "$cd/templates"; cp "$T/morig/$CH.values.yaml" "$cd/values.yaml" 2>/dev/null
  done < "$T/todo.$n"
}
echo '[]' > "$T/mutants.json"
for CH in $CHARTS; do
  [ "$(jq --arg c "$CH" '[.[] | select(.chart == $c and .status == "candidate")] | length' "$T/cases.json")" -gt 0 ] || continue
  install "$T/pr" '^candidate$'
  changed_lines "$CH" > "$T/changed-$CH.tsv"
  dead=$(_mut_dead_helpers "$A/charts/$CH" "$T/dead-$CH" 2>/dev/null | tr '\n' ' ') || dead=""
  : > "$T/all-$CH.tsv"; mkdir -p "$T/dead-$CH"
  for f in "$A/charts/$CH"/templates/*; do
    blob=0; case " $MUT_BLOBS " in *" $(basename "$f") "*) blob=1 ;; esac
    awk -v file="$(basename "$f")" -v mode=list -v dead="$dead" -v blob="$blob" -v always=1 -f "$LIB/mutate.awk" "$f" >> "$T/all-$CH.tsv" 2>/dev/null \
      || err "cannot list the breaks of $f"
  done
  # template breaks on changed lines (a break counts when any line it spans changed); fields of mutate.awk:
  # file ln col off len kind helper repl orig ctx -> todo: id <TAB> tpl <TAB> file off len repl orig <TAB> ln kind ctx
  awk -F'\t' -v OFS='\t' '
    function unesc(t,   r, i, c) { r = ""; for (i = 1; i <= length(t); i++) { c = substr(t, i, 1)
        if (c == "\\" && i < length(t)) { i++; c = substr(t, i, 1); r = r (c == "n" ? "\n" : c) } else r = r c } return r }
    FILENAME == ARGV[1] { ch[$1 ":" $2] = 1; next }
    { o = unesc($9); n = gsub(/\n/, "\n", o); if (o ~ /\n$/) n--
      for (j = $2; j <= $2 + n; j++) if (($1 ":" j) in ch) { k++; print "T" k, "tpl", $1, $4, $5, ($8 == "" ? "-" : $8), $9, $2, $6, $10; next } }' \
    "$T/changed-$CH.tsv" "$T/all-$CH.tsv" > "$T/todo-$CH.tsv"
  values_mutants "$CH" | awk -F'\t' -v OFS='\t' '{print "V" NR, "values", $2, $3, "-", "-", "-", "-", "values-revert", $4}' >> "$T/todo-$CH.tsv"
  total=$(wc -l < "$T/todo-$CH.tsv")
  echo "== $CH: $total break(s) of the changed code ($(wc -l < "$T/changed-$CH.tsv") changed template lines)"
  [ "$total" -gt 0 ] || continue
  mkdir -p "$T/morig"; cp -r "$A/charts/$CH/templates" "$T/morig/$CH"; cp "$A/charts/$CH/values.yaml" "$T/morig/$CH.values.yaml" 2>/dev/null
  jobs=$JOBS; [ "$jobs" -gt "$total" ] && jobs=$total; [ "$jobs" -ge 1 ] || jobs=1
  rm -f "$T"/res.*   # of the chart before: with fewer workers now, an old one would be counted here
  for n in $(seq 1 "$jobs"); do
    rm -rf "$T/mw$n"; mkdir -p "$T/mw$n/charts"; ln -s "$REPO/ci" "$T/mw$n/ci"; cp -r "$T/pr/charts/$CH" "$T/mw$n/charts/"
    awk -v n="$n" -v j="$jobs" '(NR - 1) % j + 1 == n' "$T/todo-$CH.tsv" > "$T/todo.$n"; : > "$T/res.$n"
  done
  # baseline: every candidate passes on the unbroken copy and the chart renders, else the breaks prove nothing
  runtests "$T/mw1" "$CH" "$T/mbase.run"
  if awk -F'\t' '$2 != "pass" {f = 1} END {exit !f}' "$T/mbase.run" || ! (cd "$T/mw1/charts" && helm template "$CH" > /dev/null 2>&1); then
    err "$CH: baseline for the breaks failed (a candidate fails or the chart does not render) – no mutation results"; continue
  fi
  echo "== $CH: $(eq_prepare "$CH") input set(s) for the no-output-change check"
  for n in $(seq 1 "$jobs"); do mut_worker "$n" & done; wait
  cat "$T"/res.* | sort > "$T/res-$CH.tsv"
  [ "$(wc -l < "$T/res-$CH.tsv")" = "$total" ] || { err "$CH: $total breaks but $(wc -l < "$T/res-$CH.tsv") results"; continue; }
  grep -q $'\tHARNESS\t' "$T/res-$CH.tsv" && err "$CH: a break could not be applied (harness error)"
  jq -R -s -c --arg c "$CH" --rawfile res "$T/res-$CH.tsv" '
    ($res | split("\n") | map(select(. != "") | split("\t") | {(.[0]): {status: .[1], killers: (if .[2] == "-" then [] else .[2] | split(",") end), note: (.[3] // null)}}) | add // {}) as $r
    | split("\n") | map(select(. != "") | split("\t")
      | {chart: $c, id: .[0], file: (if .[1] == "values" then "values.yaml" else .[2] end), line: (if .[1] == "values" then null else (.[7] | tonumber) end),
         kind: .[8], change: (if .[1] == "values" then .[9] else "\(.[5] | if . == "-" then "" else . end | .[0:60]) <- \(.[6] | .[0:60])" end),
         context: (if .[1] == "values" then "" else .[9] end)} | . + ($r[.id] // {status: "MISSING", killers: []}))' "$T/todo-$CH.tsv" > "$T/mut-$CH.json"
  jq -c --slurpfile m "$T/mut-$CH.json" '. + $m[0]' "$T/mutants.json" > "$T/c.tmp" && mv "$T/c.tmp" "$T/mutants.json"
done
# per candidate: the breaks it catches; none while its chart has breaks to catch -> rejected (check 5)
jq -c --slurpfile m "$T/mutants.json" --slurpfile nm "$T/newm.json" '
  def crashonly: . as $c | [$nm[0][] | select(.chart == $c.chart and .src == $c.src and .idx == $c.idx) | .asserts[]]
    | length > 0 and all(.type == "failedTemplate" and (.not | not));
  ($m[0] | map(select(.status == "KILLED" or .status == "SURVIVED"))) as $sc
  | map(if .status != "candidate" then .
        else .vid as $v | .chart as $c | ([$sc[] | select(.chart == $c)] | length) as $n
        | ([$sc[] | select(.chart == $c and (.killers | index($v)))] | map("\(.file)\(if .line then ":\(.line)" else "" end) \(.kind)")) as $k
        | . + {catches: $k, breaks_in_chart: $n}
        | if $n > 0 and ($k | length) == 0 and crashonly and (.baseline_same | not) then . + {status: "crash-recheck"}
          elif $n > 0 and ($k | length) == 0 then . + {status: "rejected", check: 5, reason: "catches none of the \($n) break(s) of the changed code – it does not test what the PR changed"}
          else . + {status: "accepted"} end end)' "$T/cases.json" > "$T/c.tmp" && mv "$T/c.tmp" "$T/cases.json"
# a crash often has no single line to break (a new helper reads a null value – PR 37): take the PR's whole change out
# (main's templates and values, the PR's tests/ files). The test fails then = the PR causes the crash = accepted.
: > "$T/run-rev.tsv"
for c in $(jq -r '[.[] | select(.status == "crash-recheck") | .chart] | unique | .[]' "$T/cases.json"); do
  [ -d "$B/charts/$c" ] || continue
  R="$T/rev"; rm -rf "$R"; mkdir -p "$R/charts"; ln -s "$REPO/ci" "$R/ci"; cp -r "$A/charts/$c" "$R/charts/"
  rm -rf "$R/charts/$c/templates" "$R/charts/$c"/*values*.yaml
  cp -r "$B/charts/$c/templates" "$R/charts/$c/"; cp "$B/charts/$c"/*values*.yaml "$R/charts/$c/" 2>/dev/null
  install "$R" '^crash-recheck$'; runtests "$R" "$c" "$T/run-rev-$c.tsv"; cat "$T/run-rev-$c.tsv" >> "$T/run-rev.tsv"
done
jq -c --rawfile r "$T/run-rev.tsv" '
  ($r | split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[1]}) | add // {}) as $rev
  | map(if .status != "crash-recheck" then .
        elif $rev[.vid] == "fail" then . + {status: "accepted", catches: ["the whole change taken out (the PR causes this crash)"]}
        else . + {status: "rejected", check: 5, reason: "catches none of the \(.breaks_in_chart) break(s) of the changed code, and the crash is there without the change too – it does not test what the PR changed"} end)' \
  "$T/cases.json" > "$T/c.tmp" && mv "$T/c.tmp" "$T/cases.json"

# =============================================================== check 4 ===
echo '[]' > "$T/blocks.json"
for c in $CHARTS; do
  [ "$(jq --arg c "$c" '[.[] | select(.chart == $c and .status == "accepted")] | length' "$T/cases.json")" -gt 0 ] || continue
  R="$T/br"; rm -rf "$R"; mkdir -p "$R/charts"; ln -s "$REPO/ci" "$R/ci"; cp -r "$A/charts/$c" "$R/charts/"
  rm -f "$R/charts/$c"/tests/*_test.yaml
  install "$R" '^accepted$'
  [ -s "$T/changed-$c.tsv" ] || changed_lines "$c" > "$T/changed-$c.tsv"
  if ! (cd "$R" && TMP="$T/brt" && mkdir -p "$TMP" && branches_chart "$c" > "$T/br-$c.log" 2>&1); then
    err "$c: branch coverage self-check failed – blocks not measured (see the log: $(grep -m1 -E 'FAIL|ERROR' "$T/br-$c.log"))"; continue
  fi
  BW="$T/brt/br.$c"
  (cd "$R" && _mut_dead_helpers "charts/$c" "$T/brdead" > "$T/brdead.txt" 2>/dev/null) || : > "$T/brdead.txt"
  # needed sides: every side of a changed block (its if/else/end line changed); for a changed line inside an unchanged
  # block: the side that holds it (innermost block). Output: id file line cond side why
  awk -F'\t' -v OFS='\t' '
    function pos(lc,   a) { split(lc, a, ":"); return a[1] * 100000 + a[2] }
    FILENAME == ARGV[1] { ch[$1 ":" $2] = 1; nl[$1] = nl[$1] " " $2; next }
    { id = $1; f = $2; ln = $3; kind = $4; ns = split($5, sd, " "); ex = $7; ns2 = split($8, st, " "); en = $9; cond = $10
      # only blocks the PR touches: a changed if/else/end line, or a changed line inside (value helpers = not measured)
      hit = ((f ":" ln) in ch); split(en, e, ":"); if ((f ":" e[1]) in ch) hit = 1
      for (j = 1; j <= ns2; j++) { split(st[j], q, ":"); if ((f ":" q[1]) in ch) hit = 1 }
      if (hit) { if (ex == 1) print id, f, ln, cond, "-", "not-measured"
                 else for (j = 1; j <= ns; j++) print id, f, ln, cond, sd[j], "changed block"; next }
      # changed lines strictly inside one side: over ALL blocks, the narrowest side holding the line (innermost)
      m = split(nl[f], L, " ")
      for (i = 1; i <= m; i++) { if (L[i] == "") continue; p = pos(L[i] ":1000"); key = f ":" L[i]
        for (j = 1; j <= ns2; j++) { nx = (j < ns2) ? st[j + 1] : en
          if (p > pos(st[j]) && p < pos(nx)) { w = pos(nx) - pos(st[j]); if (!(key in best) || w < bw[key]) {
            best[key] = id OFS f OFS ln OFS cond OFS (ex == 1 ? "-" OFS "not-measured" : sd[j] OFS "holds changed line " L[i]); bw[key] = w } } } } }
    END { for (k in best) print best[k] }' "$T/changed-$c.tsv" "$BW/table.tsv" | sort -u > "$T/need-$c.tsv"
  jq -R -s -c --arg c "$c" --rawfile by "$BW/bytest.tsv" --rawfile map "$BW/map.tsv" --rawfile tbl "$BW/table.tsv" '
    ($map | split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[2]}) | add // {}) as $m
    | ($by | split("\n") | map(select(. != "") | split("\t"))) as $b
    | ($tbl | split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[5]}) | add // {}) as $helper
    | split("\n") | map(select(. != "") | split("\t") | . as $r
        | {chart: $c, block: .[0], file: .[1], line: (.[2] | tonumber), condition: .[3], side: .[4], why: .[5],
           helper: ($helper[.[0]] // "-"),
           tests: ([$b[] | select(.[0] == $r[0] and .[1] == $r[4]) | $m[.[2]] // .[2]] | unique)})
    | group_by("\(.block) \(.side)") | map(.[0] + {why: (map(.why) | unique | join("; "))})' "$T/need-$c.tsv" > "$T/blk-$c.json"
  jq -c --slurpfile x "$T/blk-$c.json" --rawfile dead "$T/brdead.txt" '. + ($x[0] | map(
      . + {status: (if (.why | test("not-measured")) then "not measured (value helper – the breaks of check 5 cover it)"
                    elif (.helper as $h | $h != "-" and (($dead | split("\n") | index($h)) != null)) then "not reached (dead helper)"
                    elif .tests == [] then "NOT COVERED" else "covered" end)}))' "$T/blocks.json" > "$T/c.tmp" && mv "$T/c.tmp" "$T/blocks.json"
done

# =============================================================== check 6 ===
jq -c --argjson sp "$SPECJ" '. as $cs
  | [("positive", "negative", "edge") as $k | ($sp[$k] // []) | to_entries[] | (.key + 1) as $n
     | {kind: $k, n: $n, line: .value,
        tests: [$cs[] | select(.status == "accepted" and any(.tags[]; .kind == $k and .n == $n)) | .it],
        named_by_rejected: [$cs[] | select(.status != "accepted" and any(.tags[]?; .kind == $k and .n == $n)) | .it]}
     | . + {covered: (.tests != [])}]' "$T/cases.json" > "$T/promises.json"

# =============================================================== check 8 ===
for c in $( (ls "$B/charts" 2>/dev/null; ls "$A/charts" 2>/dev/null) | sort -u); do
  existing_meanings "$B" "$c" 1 > "$T/eb-$c.json"; existing_meanings "$A" "$c" 1 > "$T/ea-$c.json"   # files: too big for argv
  jq -cn --arg c "$c" --slurpfile bf "$T/eb-$c.json" --slurpfile af "$T/ea-$c.json" -L "$LIB" '
    include "test-meaning-rank";
    def pth: (.params | if type == "object" then .path else null end);
    def target: [.template, .documentIndex, .documentSelector, pth];
    $bf[0] as $b | $af[0] as $a
    | [$b[] | select(.skip | not)] as $bb
    | {chart: $c, active_before: ($bb | length), active_after: ([$a[] | select(.skip | not)] | length),
       cases: [$bb[] | . as $x
         | ([$a[] | select(.file == $x.file and .it == $x.it)][0]
            // [$a[] | select(.file == $x.file and .inputs == $x.inputs)][0]
            // [$a[] | select(.it == $x.it and .inputs == $x.inputs)][0]) as $y
         | {file: $x.file, it: $x.it}
           + if $y == null then {result: "WEAKENED", issues: ["deleted"]}
             elif $y.skip then {result: "WEAKENED", issues: ["skipped"], now: "\($y.file): \($y.it)"}
             else ([ (if $y.inputs != $x.inputs then "CHANGED: inputs (values / templates / release) differ" else empty end),
                     ($x.asserts[] | . as $s | select($y.asserts | index([$s]) | not)
                      | ([$y.asserts[] | select(target == ($s | target))]) as $same
                      | if $same == [] then "WEAKENED: assert removed: \($s.type) \($s.params | tojson | .[0:80])"
                        elif all($same[]; (.type | rank) < ($s.type | rank)) then "WEAKENED: assert loosened: \($s.type) -> \($same[0].type) on \(($s | pth) // $s.template)"
                        elif any($same[]; .not != $s.not) then "CHANGED: assert negated: \($s.type) on \(($s | pth) // $s.template)"
                        else "CHANGED: expected value: \($s.type) on \(($s | pth) // $s.template)" end) ]) as $is
               | {result: (if any($is[]; startswith("WEAKENED")) then "WEAKENED" elif $is != [] then "CHANGED" else "same" end), issues: $is}
                 + (if $y.file != $x.file or $y.it != $x.it then {now: "\($y.file): \($y.it)"} else {} end) end
         | select(.result != "same")]}'
done | jq -cs '.' > "$T/existing.json" || { err "cannot compare the existing tests"; echo '[]' > "$T/existing.json"; }

# ================================================================ report ===
jq -n --arg pr "$PR" --slurpfile cs "$T/cases.json" --slurpfile mu "$T/mutants.json" --slurpfile bl "$T/blocks.json" \
  --slurpfile pm "$T/promises.json" --slurpfile ex "$T/existing.json" --argjson errs "$(printf '%s\n' "${ERRORS[@]+"${ERRORS[@]}"}" | jq -R -s -c 'split("\n") | map(select(. != ""))')" '
  $cs[0] as $c | $mu[0] as $m | $bl[0] as $b | $pm[0] as $p | $ex[0] as $e
  | {pr: ($pr | tonumber), errors: $errs,
     tests: [$c[] | {chart, file: .src, it, status, check, reason, baseline_same, catches, on_pr, on_main}],
     mutations: $m, blocks: $b, promises: $p, existing: $e,
     summary: {tests: ($c | length), accepted: ([$c[] | select(.status == "accepted")] | length),
               accepted_baseline_same: ([$c[] | select(.status == "accepted" and .baseline_same)] | length),
               rejected: ([$c[] | select(.status == "rejected")] | length), duplicates: ([$c[] | select(.status == "duplicate")] | length),
               rejected_by_check: ([$c[] | select(.status == "rejected") | .check | tostring] | group_by(.) | map({(.[0]): length}) | add // {}),
               breaks: ([$m[] | select(.status == "KILLED" or .status == "SURVIVED")] | length),
               breaks_caught: ([$m[] | select(.status == "KILLED")] | length),
               breaks_not_scored: ([$m[] | select(.status == "INVALID" or .status == "TIMEOUT")] | length),
               breaks_no_output_change: ([$m[] | select(.status == "NO OUTPUT CHANGE")] | length),
               block_sides: ([$b[] | select(.status == "covered" or .status == "NOT COVERED")] | length),
               block_sides_covered: ([$b[] | select(.status == "covered")] | length),
               promises: ($p | length), promises_covered: ([$p[] | select(.covered)] | length),
               existing_weakened: ([$e[].cases[] | select(.result == "WEAKENED")] | length),
               existing_changed: ([$e[].cases[] | select(.result == "CHANGED")] | length),
               existing_active: {before: ([$e[].active_before] | add // 0), after: ([$e[].active_after] | add // 0)}}}
  | .result = (if .errors != [] then "ERROR"
               elif .summary.rejected > 0 or .summary.existing_weakened > 0 then "FAIL"
               elif .summary.breaks_caught < .summary.breaks or .summary.block_sides_covered < .summary.block_sides
                    or .summary.promises_covered < .summary.promises then "GAPS"
               else "PASS" end)' > "$T/report.json"
jq -r '
  def tname: "\(.file | split("/") | last): \(.it)";
  "== Validator: PR \(.pr) – \(.result)",
  "", "-- tests (checks 1 format, 7 duplicate, 2 PR, 3 main, 5 breaks)",
  (.tests[] | "  \(if .status == "accepted" then (if .baseline_same then "ACCEPTED (baseline-same)" else "ACCEPTED" end)
                   elif .status == "duplicate" then "DUPLICATE (dropped)" else "REJECTED (check \(.check))" end)  [\(.chart)] \(tname)"
              + (if .reason then "\n      \(.reason)" else "" end)
              + (if (.catches // []) != [] then "\n      catches: \(.catches | join(", "))" else "" end)),
  "", "-- check 4: changed blocks – which tests take each side",
  (if .blocks == [] then "  (no changed block, or no accepted test)" else (.blocks[] | "  \(.status | if . == "covered" then "covered    " else . end)  \(.chart) \(.file):\(.line) {{ \(.condition) }} side \(.side) (\(.why))" + (if .tests != [] then " <- \(.tests | join(" ; "))" else "" end)) end),
  "", "-- check 5: breaks of the changed code – which tests catch each",
  (if .mutations == [] then "  (no break of the changed code)" else (.mutations[] | "  \(.status | if . == "SURVIVED" then "SURVIVED (gap)" elif . == "NO OUTPUT CHANGE" then "NO OUTPUT CHANGE (not scored)" else . end)  \(.chart) \(.file)\(if .line then ":\(.line)" else "" end) \(.kind): \(.change)" + (if .killers != [] and .status == "KILLED" then " <- \(.killers | join(", "))" else "" end) + (if .note then "\n      \(.note)" else "" end)) end),
  "", "-- check 6: promises (expected_behavior) – covered only by an accepted test",
  (.promises[] | "  \(if .covered then "covered" else "GAP    " end)  [spec \(.kind) \(.n)] \(.line)" + (if .tests != [] then " <- \(.tests | join(" ; "))" else "" end)),
  "", "-- check 8: existing tests (before vs after, by meaning)",
  (.existing[] | "  \(.chart): \(.active_before) active before, \(.active_after) after", (.cases[] | "    \(.result)  \(.file): \(.it)" + (if .now then " (now \(.now))" else "" end) + "\n      " + (.issues | join("; ")))),
  "", "-- summary",
  (.summary | "  tests \(.tests): accepted \(.accepted) (baseline-same \(.accepted_baseline_same)), rejected \(.rejected) \(.rejected_by_check | tojson), duplicates dropped \(.duplicates)",
              "  breaks caught \(.breaks_caught)/\(.breaks) (no output change, not scored: \(.breaks_no_output_change); invalid/timeout, not scored: \(.breaks_not_scored))   block sides covered \(.block_sides_covered)/\(.block_sides)   promises covered \(.promises_covered)/\(.promises)",
              "  existing tests: \(.existing_weakened) weakened, \(.existing_changed) changed, active \(.existing_active.before) -> \(.existing_active.after)"),
  (if .errors != [] then "", "-- errors (no verdict can be trusted)", (.errors[] | "  \(.)") else empty end)' "$T/report.json" > "$T/report.txt"
cat "$T/report.txt"
if [ -n "${VALIDATE_OUT:-}" ]; then mkdir -p "$VALIDATE_OUT" && cp "$T/report.json" "$T/report.txt" "$VALIDATE_OUT/"; fi
case $(jq -r .result "$T/report.json") in PASS) exit 0;; FAIL) exit 1;; GAPS) exit 3;; *) exit 2;; esac
