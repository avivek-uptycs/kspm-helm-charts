#!/usr/bin/env bash
# =============================================================================
# benchmark.sh – plan piece 3: the independent ruler for the PR test automation.
#
# Replays the 53 old chart PRs that have a hand-written HISTORICAL spec (ci/benchmark/specs/pr-<N>.yaml: what the
# PR changed in its own code; every difference from the live spec ci/specs/pr-<N>.yaml is listed with its reason
# in spec_changes) on their real code (before = where the PR branched off main, after = the PR's own commit,
# pinned in ci/benchmark/benchmark.yaml) and the 13 known bugs that have a unit test, and scores whatever analyzer
# and test generator we have. The hand-written specs, the feature catalog's PR lists and the pinned bug fixes are
# the ANSWER KEY: no score uses the analyzer's or the generator's own logic to decide whether their output is right.
#
# Seven measures, each with its own denominator, never merged into one number (plan section 9):
#   1 charts + keys          analyzer vs spec charts (metadata-only charts recorded, not behaviour), values_keys
#                            (1b: declared in values.yaml) and, separately, profile_keys (declared only in a profile
#                            file such as gke-values.yaml, or changed only there) + undeclared_keys (read by a template,
#                            declared in no values file) (1c)
#   2 feature                analyzer vs the spec feature – or "new" when the catalog says this PR created it
#                            (first PR in its prs: list). The analyzer never sees a feature created by this PR or a
#                            later one, nor any prs: list (no future information). "ambiguous" (several candidates)
#                            is never counted right; reported with whether the right one was among the candidates.
#                            Every reported chart, key and feature needs an explanation: missing ones are counted.
#   3 spec lines             expected_behavior lines a generated test names ("[spec positive 2]" in its it:)
#   4 known bugs             tests generated for the PR that introduced a bug FAIL with only that bug present
#                            (main + every other fix) and PASS on the fixed chart (main + every fix) – both
#                            directions required; tests that do the opposite LOCK THE BUG IN and are listed
#   5 changed-code mutations breaks on the PR's changed template lines caught by the generated tests alone
#                            (BENCH_MUTATIONS=1; slow – otherwise reported "not run")
#   6 validator              N/A until piece 5 (bad tests it must reject)
#   7 wrong PASS on live PRs N/A until piece 10 (dry run on live PRs)
# Before scoring, the answer key proves itself; if any check fails nothing is scored (exit 2):
#   every spec exists and matches its PR number, differs from the live spec only when listed in spec_changes
#   (with a reason), names a catalog feature that existed at that PR (or was created by it), and declares each key
#   in the right list for the PR's own code (values_keys in values.yaml, profile_keys in a profile values file,
#   undeclared_keys in none; before or after the PR); every pinned commit exists, the pinned metadata-only charts
#   match the code, every fix applies, and every bug test (skip removed) FAILS on main and with only its bug
#   present, and PASSES with every fix.
#
# Usage (repo root, inside the CI tool image; network only to fetch the upstream repo once):
#   ci/scripts/benchmark.sh run                     # full run -> $BENCH_OUT/benchmark.{txt,json}
#   ci/scripts/benchmark.sh check                   # answer-key checks only (fast)
#   ci/scripts/benchmark.sh compare OLD.json NEW.json   # measure by measure, with PRs that changed
# Env:
#   BENCH_FILE      answer key (default ci/benchmark/benchmark.yaml; fixes are relative to its folder)
#   SPEC_DIR        hand-written historical specs (default: specs: in the answer key)
#   LIVE_SPEC_DIR   the live specs the historical ones must match unless listed (default: live_specs: in the key)
#   CATALOG         feature catalog (default: catalog: in the answer key)
#   BENCH_KB_DIR    folder with <chart>/tests/known_bugs_test.yaml (default charts)
#   BENCH_REPO      local bare copy of the upstream repo (default .cache/benchmark/upstream.git; created
#                   from the answer key's repo: if missing; pinned commits missing -> fetched once)
#   ANALYZER        analyzer command: <cmd> <before-dir> <after-dir> -> JSON {charts, values_keys, feature,
#                   optional profile_keys, undeclared_keys, feature_candidates, explain: {charts: {<chart>: why},
#                   keys: {"<chart>:<key>": why}, feature: why}}; feature = a catalog id, "new" or "ambiguous".
#                   It gets ANALYZER_CATALOG (JSON: the catalog features that existed before the PR, without prs)
#                   and ANALYZER_PR_TEXT (file: the PR's commit messages). (default ci/benchmark/analyzers/baseline.sh)
#   GENERATOR       generator command, run in a folder with charts/ (the code) and ci/: <cmd> ci/specs/pr-<N>.yaml
#                   with OUT_DIR -> <OUT_DIR>/<chart>_test.yaml (default ci/scripts/generate-tests.sh)
#   BENCH_PRS       only these PR numbers (e.g. "45 48"; the result is marked partial, compare refuses it)
#   BENCH_MUTATIONS 1 = also run measure 5 (default 0)
#   BENCH_JOBS      parallel PRs (default CPU count), BENCH_TIMEOUT seconds per generator run (default 900)
#   BENCH_OUT       output folder (default ci-results/benchmark)
#   BENCH_KEEP=1    keep the work folder (generated tests, every test result) to look into a result;
#                   BENCH_WORK = where it is created (default $TMPDIR or /tmp)
# Exit codes: run/check: 0 = report written (scores are information, not a gate), 2 = answer key or setup
#   wrong (nothing scored); compare: 0 = nothing got worse, 1 = a measure got worse, 3 = not comparable
#   (answer key, PR set or measure set differ), 2 = usage.
# =============================================================================
set -uo pipefail
ROOT=$(pwd)
MODE=${1:-}
BENCH_FILE=${BENCH_FILE:-ci/benchmark/benchmark.yaml}
SPEC_DIR=${SPEC_DIR:-}
LIVE_SPEC_DIR=${LIVE_SPEC_DIR:-}
CATALOG=${CATALOG:-}
BENCH_KB_DIR=${BENCH_KB_DIR:-charts}
BENCH_REPO=${BENCH_REPO:-.cache/benchmark/upstream.git}
ANALYZER=${ANALYZER:-ci/benchmark/analyzers/baseline.sh}
GENERATOR=${GENERATOR:-ci/scripts/generate-tests.sh}
BENCH_PRS=${BENCH_PRS:-}
BENCH_MUTATIONS=${BENCH_MUTATIONS:-0}
BENCH_JOBS=${BENCH_JOBS:-$(nproc 2>/dev/null || echo 2)}
BENCH_TIMEOUT=${BENCH_TIMEOUT:-900}
BENCH_OUT=${BENCH_OUT:-ci-results/benchmark}
# Chart.yaml keys whose change is metadata only (not behaviour): recorded, never counted as a changed chart
META_KEYS='version icon description home sources keywords maintainers'

usage() { sed -n '/^# Usage/,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die()   { echo "ERROR: $*" >&2; exit 2; }
abs()   { case $1 in /*) echo "$1";; *) echo "$ROOT/$1";; esac; }
sha()   { cat "$@" 2>/dev/null | sha256sum | cut -c1-64; }

# ============================================================== compare =====
if [ "$MODE" = compare ]; then
  [ $# -eq 3 ] && [ -f "$2" ] && [ -f "$3" ] || usage
  jq -e '.schema == 1 or .schema == 2' "$2" > /dev/null 2>&1 && jq -e '.schema == 1 or .schema == 2' "$3" > /dev/null 2>&1 \
    || { echo "ERROR: both files must be benchmark.json results (schema 1 or 2)" >&2; exit 2; }
  OLD=$2 NEW=$3
  echo "Benchmark compare: $OLD -> $NEW"
  why=$(jq -rn --slurpfile a "$OLD" --slurpfile b "$NEW" '
    [ (if $a[0].schema != $b[0].schema then "the result format changed (schema \($a[0].schema) -> \($b[0].schema): measures defined differently)" else empty end),
      (if $a[0].inputs.answer_key != $b[0].inputs.answer_key then "the answer key changed (specs, pins, fixes, catalog or bug tests)" else empty end),
      (if ($a[0].partial or $b[0].partial) then "one run is partial (BENCH_PRS)" else empty end),
      (if ($a[0].prs | map(.pr)) != ($b[0].prs | map(.pr)) then "the PR set differs" else empty end) ] | .[]')
  if [ -n "$why" ]; then
    echo "NOT COMPARABLE:"; sed 's/^/  - /' <<<"$why"
    echo "Side by side, for information only (no better/worse – the ruler changed):"
    jq -rn --slurpfile a "$OLD" --slurpfile b "$NEW" '
      def v(m): if m == null then "-" elif m.status == "measured" then "\(m.value)/\(m.of)" else m.status end;
      ([$a[0].measures | keys_unsorted[]] + [$b[0].measures | keys_unsorted[]] | unique)[] as $k
      | "  \($k): \(v($a[0].measures[$k])) | \(v($b[0].measures[$k]))"'
    echo "Re-run the old analyzer/generator on the same answer key to get a baseline that can be compared."; exit 3
  fi
  # one line per measure: value/denominator old -> new; "n/a" stays n/a
  jq -rn --slurpfile a "$OLD" --slurpfile b "$NEW" '
    def v(m): if m.status == "measured" then "\(m.value)/\(m.of)" else m.status end;
    def rate(m): if m.status == "measured" and m.of > 0 then m.value / m.of else null end;
    ($a[0].measures | keys_unsorted)[] as $k
    | $a[0].measures[$k] as $o | $b[0].measures[$k] as $n
    | (if (rate($o) != null and rate($n) != null) then
         (if rate($n) < rate($o) then "WORSE " elif rate($n) > rate($o) then "better" else "same  " end)
       elif ($o.status != $n.status) then "status" else "same  " end) as $tag
    | "  \($tag)  \($k): \(v($o)) -> \(v($n))"'
  echo
  echo "PRs whose result changed (right -> wrong = regression):"
  jq -rn --slurpfile a "$OLD" --slurpfile b "$NEW" '
    [ $a[0].prs[] as $o | ($b[0].prs[] | select(.pr == $o.pr)) as $n
      | ( ["charts", $o.charts.ok, $n.charts.ok], ["values keys", $o.keys.ok, $n.keys.ok], ["feature", $o.feature.ok, $n.feature.ok] )
      | select(.[1] != .[2])
      | "  PR \($o.pr) \(.[0]): \(if .[1] then "right" else "wrong" end) -> \(if .[2] then "right" else "wrong" end)\(if .[1] then "   <- REGRESSION" else "" end)" ]
    | if length == 0 then "  (none)" else .[] end'
  jq -rn --slurpfile a "$OLD" --slurpfile b "$NEW" '
    [ $a[0].bugs[] as $o | ($b[0].bugs[] | select(.id == $o.id)) as $n | select($o.caught != $n.caught)
      | "  bug \($o.id): \(if $o.caught then "caught" else "missed" end) -> \(if $n.caught then "caught" else "missed" end)\(if $o.caught then "   <- REGRESSION" else "" end)" ]
    | if length > 0 then "Known bugs whose result changed:", .[] else empty end'
  worse=$(jq -rn --slurpfile a "$OLD" --slurpfile b "$NEW" '
    def rate(m): if m.status == "measured" and m.of > 0 then m.value / m.of else null end;
    [ ($a[0].measures | keys_unsorted)[] as $k | select(rate($a[0].measures[$k]) != null and rate($b[0].measures[$k]) != null
        and rate($b[0].measures[$k]) < rate($a[0].measures[$k])) ] | length')
  echo
  if [ "$worse" -gt 0 ]; then echo "RESULT: $worse measure(s) got WORSE."; exit 1; fi
  echo "RESULT: no measure got worse."; exit 0
fi

[ "$MODE" = run ] || [ "$MODE" = check ] || usage
[ $# -eq 1 ] || usage
for t in yq jq git helm; do command -v $t > /dev/null || die "$t not found – run inside the CI tool image"; done
[ -f "$BENCH_FILE" ] || die "answer key $BENCH_FILE not found (run from the repo root)"
KEYDIR=$(cd "$(dirname "$BENCH_FILE")" && pwd)
case $BENCH_MUTATIONS in 0|1) ;; *) die "BENCH_MUTATIONS must be 0 or 1";; esac
[[ "$BENCH_JOBS" =~ ^[1-9][0-9]?$ ]] || die "BENCH_JOBS must be 1-99"
[[ "$BENCH_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "BENCH_TIMEOUT must be a number of seconds"
[[ "$BENCH_PRS" =~ ^[0-9\ ]*$ ]] || die "BENCH_PRS must be PR numbers separated by spaces"

W=$(mktemp -d "${BENCH_WORK:-${TMPDIR:-/tmp}}/bench.XXXXXX") || die "cannot create a work folder"
if [ "${BENCH_KEEP:-0}" = 1 ]; then echo "(BENCH_KEEP=1: work folder kept: $W)"; else trap 'rm -rf "$W"' EXIT; fi
KEYJ=$W/key.json
yq -o json '.' "$BENCH_FILE" > "$KEYJ" 2>/dev/null || die "$BENCH_FILE is not valid YAML"
SPEC_DIR=${SPEC_DIR:-$(jq -r '.specs // "ci/specs"' "$KEYJ")}
LIVE_SPEC_DIR=${LIVE_SPEC_DIR:-$(jq -r '.live_specs // ""' "$KEYJ")}
CATALOG=${CATALOG:-$(jq -r '.catalog // ""' "$KEYJ")}
[ -n "$CATALOG" ] && [ -f "$CATALOG" ] || die "feature catalog ${CATALOG:-<none>} not found (catalog: in $BENCH_FILE or CATALOG=)"
yq -o json '.features' "$CATALOG" > "$W/catalog.json" 2>/dev/null && jq -e 'type == "array" and length > 0' "$W/catalog.json" > /dev/null \
  || die "$CATALOG has no features: list"

# ===================================================== answer key: shape =====
echo "== answer key: $BENCH_FILE"
problems=$(jq -r --arg prs "$BENCH_PRS" '
  def h40: type == "string" and test("^[0-9a-f]{40}$");
  [ (if (.repo | type) != "string" or (.repo | length) == 0 then "repo: missing" else empty end),
    (if (.main | h40) then empty else "main: must be a 40-character commit id" end),
    (if (.prs | type) != "array" or (.prs | length) == 0 then "prs: missing or empty" else empty end),
    (.prs[]? | select((.pr | type) != "number" or (.before | h40 | not) or (.after | h40 | not)
       or ((.merged // "") | test("^(merge-commit|squash-or-rebase)$") | not) or ((.metadata_only | type) != "array"))
       | "prs: entry \(.pr // "?") needs pr (number), before/after (40-character commit ids), merged, metadata_only (list)"),
    ([.prs[]?.pr] | group_by(.) | map(select(length > 1) | "prs: PR \(.[0]) is listed twice") | .[]),
    (.bugs[]? | select((.id | type) != "number" or (.pr | type) != "number" or (.fix | type) != "string"
       or (.tests | type) != "array" or (.tests | length) == 0)
       | "bugs: entry \(.id // "?") needs id, pr, fix, tests (non-empty list)"),
    ([.bugs[]?.id] | group_by(.) | map(select(length > 1) | "bugs: id \(.[0]) is listed twice") | .[]),
    ([.prs[]?.pr] as $p | .bugs[]? | select(.pr as $x | $p | index($x) | not) | "bugs: bug \(.id) names PR \(.pr), which is not in prs"),
    (.spec_changes[]? | select((.pr | type) != "number" or ((.why // "") | type) != "string" or ((.why // "") | length) < 10)
       | "spec_changes: entry \(.pr // "?") needs pr (number) and why (the reason, in words)"),
    ([.spec_changes[]?.pr] | group_by(.) | map(select(length > 1) | "spec_changes: PR \(.[0]) is listed twice") | .[]),
    ([.prs[]?.pr] as $p | .spec_changes[]? | select(.pr as $x | $p | index($x) | not) | "spec_changes: PR \(.pr) is not in prs"),
    (.bugs[]?.tests[]? | select(test("^(k8sosquery|kubequery|[a-z0-9-]+): .") | not) | "bugs: test \"\(.)\" must be \"<chart>: <test name>\""),
    (($prs | split(" ") | map(select(. != "") | tonumber)) as $want | [.prs[]?.pr] as $have
       | $want[] | select(. as $x | $have | index($x) | not) | "BENCH_PRS: PR \(.) is not in the answer key")
  ] | .[]' "$KEYJ" 2>&1)
[ -z "$problems" ] || { sed 's/^/  /' <<<"$problems" >&2; die "the answer key is wrong – nothing scored"; }

# the PRs of this run
if [ -n "$BENCH_PRS" ]; then PARTIAL=true; PRLIST=$(tr ' ' '\n' <<<"$BENCH_PRS" | sed '/^$/d' | sort -nu)
else PARTIAL=false; PRLIST=$(jq -r '.prs[].pr' "$KEYJ" | sort -n); fi
BUGLIST=$(jq -r --arg p "$(tr '\n' ' ' <<<"$PRLIST")" '($p | split(" ") | map(select(. != "") | tonumber)) as $w
  | .bugs[]? | select(.pr as $x | $w | index($x)) | .id' "$KEYJ" | sort -n)

# every spec: exists, valid YAML, pr matches, has charts / feature / expected_behavior / key lists; differs from the
# live spec only when spec_changes lists it; its feature is in the catalog and existed at this PR (or was created by it)
for n in $PRLIST; do
  s=$SPEC_DIR/pr-$n.yaml
  [ -f "$s" ] || { echo "  spec $s missing" >&2; bad=1; continue; }
  yq -o json '.' "$s" > "$W/spec-$n.json" 2>/dev/null || { echo "  spec $s is not valid YAML" >&2; bad=1; continue; }
  jq -e --argjson n "$n" 'def keymap(k): k == null or (k | type == "object" and all(.[]; type == "array" and all(.[]; type == "string")));
     .pr == $n and (.charts | type) == "array" and (.charts | length) > 0 and (.feature | type) == "string"
     and (.expected_behavior | type) == "object" and (.values_keys | type) == "object" and keymap(.values_keys)
     and keymap(.profile_keys) and keymap(.undeclared_keys)' "$W/spec-$n.json" > /dev/null \
    || { echo "  spec $s: needs pr: $n, charts (non-empty list), feature, expected_behavior, values_keys (map of lists; profile_keys / undeclared_keys too if given)" >&2; bad=1; continue; }
  if [ -n "$LIVE_SPEC_DIR" ]; then
    listed=$(jq --argjson n "$n" '[.spec_changes[]? | select(.pr == $n)] | length' "$KEYJ")
    if [ ! -f "$LIVE_SPEC_DIR/pr-$n.yaml" ]; then echo "  spec $s: live spec $LIVE_SPEC_DIR/pr-$n.yaml missing" >&2; bad=1
    elif ! cmp -s "$s" "$LIVE_SPEC_DIR/pr-$n.yaml" && [ "$listed" = 0 ]; then
      echo "  spec $s differs from the live spec $LIVE_SPEC_DIR/pr-$n.yaml but spec_changes does not list PR $n (every answer-key change needs its reason)" >&2; bad=1
    elif cmp -s "$s" "$LIVE_SPEC_DIR/pr-$n.yaml" && [ "$listed" != 0 ]; then
      echo "  spec_changes lists PR $n, but $s is identical to the live spec (stale entry)" >&2; bad=1; fi
  fi
  # expected feature: "new" when the catalog's first PR of the spec feature is this PR
  fe=$(jq -r --slurpfile c "$W/catalog.json" --argjson n "$n" '.feature as $f | ([$c[0][] | select(.id == $f)][0]) as $e
       | if $e == null then "ERROR the spec feature \($f) is not in the catalog"
         elif (($e.prs // []) | length) == 0 then "ERROR catalog feature \($f) has no prs: list"
         elif ($e.prs | min) > $n then "ERROR the spec feature \($f) was created by PR \($e.prs | min), after PR \($n)"
         elif ($e.prs | min) == $n then "new" else $f end' "$W/spec-$n.json")
  case $fe in ERROR*) echo "  spec $s: ${fe#ERROR }" >&2; bad=1;; *) echo "$fe" > "$W/featexp-$n";; esac
done
[ -z "${bad:-}" ] || die "the answer key is wrong (specs) – nothing scored"
for f in $(jq -r '.bugs[]?.fix' "$KEYJ"); do [ -f "$KEYDIR/$f" ] || die "fix $KEYDIR/$f not found"; done
echo "  ok    $(wc -w <<<"$PRLIST") PRs with a spec, $(wc -w <<<"$BUGLIST") known bugs$([ "$PARTIAL" = true ] && echo " (partial run: BENCH_PRS)")"

# ===================================================== upstream commits ======
REPO_URL=$(jq -r .repo "$KEYJ"); MAIN=$(jq -r .main "$KEYJ")
pins() { echo "$MAIN"; for n in $PRLIST; do jq -r --argjson n "$n" '.prs[] | select(.pr == $n) | .before, .after' "$KEYJ"; done; }
missing() { for c in $(pins | sort -u); do git -C "$BENCH_REPO" cat-file -e "$c^{commit}" 2>/dev/null || echo "$c"; done; }
if [ ! -d "$BENCH_REPO" ]; then
  echo "== fetching $REPO_URL into $BENCH_REPO (once)"
  mkdir -p "$(dirname "$BENCH_REPO")"
  git init -q --bare "$BENCH_REPO" || die "cannot create $BENCH_REPO"
fi
if [ -n "$(missing)" ]; then
  git -C "$BENCH_REPO" fetch -q "$REPO_URL" '+refs/heads/main:refs/heads/main' '+refs/pull/*/head:refs/pull/*/head' 2>"$W/fetch.err" \
    || die "could not fetch $REPO_URL: $(head -2 "$W/fetch.err")"
  m=$(missing); [ -z "$m" ] || die "pinned commit(s) not in $REPO_URL: $(tr '\n' ' ' <<<"$m")– the answer key must be re-pinned"
fi
echo "  ok    every pinned commit is in $BENCH_REPO"

export_charts() {  # export_charts <commit> <dir>: <dir>/charts/... (empty charts/ if the commit has none)
  mkdir -p "$2/charts"
  git -C "$BENCH_REPO" archive "$1" charts 2>/dev/null | tar -x -C "$2" 2>/dev/null
  return 0
}
ci_copy() {        # ci_copy <dir>: the pipeline tools the generator and the unit tests need
  mkdir -p "$1/ci"
  for d in scripts values-profiles features coverage; do [ -d "$ROOT/ci/$d" ] && cp -r "$ROOT/ci/$d" "$1/ci/"; done
  mkdir -p "$1/ci/specs"
}

# ========================================== facts: changed / metadata-only ===
# Computed here from the code, independent of the analyzer under test.
sums() { (cd "$1" && find charts -type f 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$(md5sum < "$f" | cut -c1-32)" "$f"; done); }
yleaves() { [ -f "$1" ] && yq -r '.. | select(tag != "!!map" or length == 0) | select((path | length) > 0)
  | select(path | map(tag == "!!int") | any | not) | (path | .[0]) + "	" + (. | to_json(0))' "$1" 2>/dev/null; return 0; }
facts() {  # facts <before> <after> -> {"changed":[..], "metadata_only":{"chart":["version","icon"]}}
  local ch c files keys json='{}' changed
  ch=$(LC_ALL=C comm -3 <(sums "$1" | LC_ALL=C sort) <(sums "$2" | LC_ALL=C sort) | sed -E 's/^\t//; s/^[0-9a-f]{32} //' \
       | grep -vE '^charts/[^/]+/(tests/|\.helmignore$)|\.md$' | LC_ALL=C sort -u)
  changed=$(sed -nE 's|^charts/([^/]+)/.*|\1|p' <<<"$ch" | LC_ALL=C sort -u)
  for c in $changed; do
    files=$(grep -E "^charts/$c/" <<<"$ch" | sed "s|^charts/$c/||")
    [ "$files" = Chart.yaml ] || continue
    keys=$(LC_ALL=C comm -3 <(yleaves "$1/charts/$c/Chart.yaml" | LC_ALL=C sort) <(yleaves "$2/charts/$c/Chart.yaml" | LC_ALL=C sort) \
           | sed -E 's/^\t//' | cut -f1 | LC_ALL=C sort -u)
    [ -n "$keys" ] || continue
    if ! grep -qvxF -f <(tr ' ' '\n' <<<"$META_KEYS") <<<"$keys"; then
      json=$(jq -c --arg c "$c" --arg k "$keys" '. + {($c): ($k | split("\n"))}' <<<"$json")
    fi
  done
  jq -cn --arg c "$changed" --argjson m "$json" '{changed: ($c | split("\n") | map(select(. != ""))), metadata_only: $m}'
}

for n in $PRLIST; do
  read -r before after < <(jq -r --argjson n "$n" '.prs[] | select(.pr == $n) | "\(.before) \(.after)"' "$KEYJ")
  export_charts "$before" "$W/pr-$n/before"; export_charts "$after" "$W/pr-$n/after"
  facts "$W/pr-$n/before" "$W/pr-$n/after" > "$W/pr-$n/facts.json"
  # declared keys, before or after the PR: "<V|G> <P|L> <chart>:<path>" – V = values.yaml, G = a profile values file
  # (<name>-values.yaml); P = any path, L = an empty map or a list (the only values that hold keys a customer adds
  # below them, e.g. podAnnotations: {} + podAnnotations.x)
  for side in before after; do for d in "$W/pr-$n/$side"/charts/*/; do [ -d "$d" ] || continue; c=$(basename "$d")
    for f in "$d"values.yaml "$d"*-values.yaml; do [ -f "$f" ] || continue
      case $(basename "$f") in values.yaml) v=V;; *) v=G;; esac
      yq -r '.. | select((path | length) > 0) | select(path | map(tag == "!!int") | any | not)
        | (if (tag == "!!seq" or (tag == "!!map" and length == 0)) then "L" else "P" end) + " " + (path | join("."))' "$f" 2>/dev/null \
        | sed "s|^\([LP]\) |$v \1 $c:|"
    done; done; done | LC_ALL=C sort -u > "$W/pr-$n/declared.txt"
  kbad=$(jq -r --arg d "$(cat "$W/pr-$n/declared.txt")" '
    ($d | split("\n") | map(select(. != "") | split(" ") | {v: .[0], k: .[1], p: .[2]})) as $have
    | def q(m): [(m // {}) | to_entries[] | .key as $c | .value[] | sub("\\[\\].*$"; "") | "\($c):\(.)"];
      def present($e; $v): any($have[] | select(.v == $v); . as $h | $h.p == $e or ($h.p | startswith($e + ".")) or ($h.k == "L" and ($e | startswith($h.p + "."))));
    (q(.values_keys)[] | select(present(.; "V") | not) | "values_keys \(.): not declared in values.yaml before or after the PR"),
    (q(.profile_keys)[] | select(present(.; "G") | not) | "profile_keys \(.): not in a profile values file (<name>-values.yaml) before or after the PR"),
    (q(.undeclared_keys)[] | select(present(.; "V") or present(.; "G")) | "undeclared_keys \(.): it IS declared in a values file – list it under values_keys / profile_keys")
  ' "$W/spec-$n.json" 2>&1) || kbad="could not check the key lists (fails closed): $(head -2 <<<"$kbad")"
  [ -z "$kbad" ] || mdbad+=$(sed "s|^|  PR $n: |" <<<"$kbad")$'\n'

  pinned=$(jq -c --argjson n "$n" '.prs[] | select(.pr == $n) | .metadata_only | sort' "$KEYJ")
  found=$(jq -c '.metadata_only | keys | sort' "$W/pr-$n/facts.json")
  [ "$pinned" = "$found" ] || mdbad+="  PR $n: pinned metadata_only $pinned, the code says $found"$'\n'
done
[ -z "${mdbad:-}" ] || { printf '%s' "$mdbad" >&2; die "the answer key is wrong (metadata-only charts or key lists vs the PR code) – nothing scored"; }
echo "  ok    every spec key is in the right list for its PR's own code (values / profile / undeclared)"
echo "  ok    metadata-only charts match the code ($(jq -rs '[.[].metadata_only | keys | length] | add // 0' "$W"/pr-*/facts.json) found)"

# ============================================= known bugs: prove the key =====
# junit <xml> <chart> -> "<chart>: <test name>\tpass|fail|skip" per test case
junit() {
  awk -v c="$2" '
    function unesc(s) { gsub(/&lt;/,"<",s); gsub(/&gt;/,">",s); gsub(/&quot;|&#34;/,"\"",s); gsub(/&#39;|&apos;/,"'"'"'",s); gsub(/&amp;/,"\\&",s); return s }
    /<testcase / { match($0, /[ \t]name="[^"]*"/); name = unesc(substr($0, RSTART + 7, RLENGTH - 8)); st = "pass"; open = 1 }
    open && /<(failure|error)[ >]/ { st = "fail" }
    open && /<skipped/ { st = "skip" }
    open && /<\/testcase>/ { print c ": " name "\t" st; open = 0 }' "$1" 2>/dev/null
}
# run_tests <root with charts/ and ci/> <chart> <test file> <label> -> appends results to $W/res-<label>.tsv
run_tests() {
  local x; x=$(mktemp -d "$W/ut.XXXXXX")
  mkdir -p "$x/charts"; cp -r "$1/charts/$2" "$x/charts/"; rm -rf "$x/charts/$2/tests"; mkdir -p "$x/charts/$2/tests"
  mkdir -p "$x/ci"; cp -r "$ROOT/ci/values-profiles" "$x/ci/" 2>/dev/null
  cp "$3" "$x/charts/$2/tests/bench_test.yaml"
  (cd "$x" && helm unittest -t JUnit -o "$x/r.xml" "charts/$2" > "$x/out.txt" 2>&1)
  junit "$x/r.xml" "$2" >> "$W/res-$4.tsv"
  [ -s "$x/r.xml" ] || echo "  (no JUnit result for $2 in $4: $(grep -m1 -iE 'error' "$x/out.txt"))" >&2
  rm -rf "$x"
}
status_of() { awk -F'\t' -v n="$2" '$1 == n { s = $2 } END { print (s == "" ? "missing" : s) }' "$W/res-$1.tsv" 2>/dev/null; }

if [ -n "$BUGLIST" ]; then
  # Each bug is judged ALONE, so bugs that hide each other (a duplicate key breaks the whole render) do not
  # blur the result:  fixed = main + EVERY fix;  only-<X> = main + every fix except X's  (only bug X present).
  echo "== known bugs: proving the answer key (each bug test FAILS on main $MAIN and with only that bug present, PASSES with every fix)"
  export_charts "$MAIN" "$W/main"; ci_copy "$W/main"
  with_fixes() {  # with_fixes <dir> <bug id to leave out or ""> – main + the fixes of every bug in the key
    cp -r "$W/main" "$1"
    for f in $(jq -r --arg x "$2" '.bugs[] | select((.id | tostring) != $x) | .fix' "$KEYJ"); do
      (cd "$1" && git apply -p1 "$KEYDIR/$f" 2> "$W/apply.err") || die "fix $f does not apply to main (with the other fixes): $(head -2 "$W/apply.err")"
    done
  }
  with_fixes "$W/fixed" ""
  for c in $(jq -r '.bugs[].tests[]' "$KEYJ" | sed 's/: .*//' | sort -u); do
    kb=$BENCH_KB_DIR/$c/tests/known_bugs_test.yaml
    [ -f "$kb" ] || die "known-bug tests $kb not found"
    sed -E '/^[[:space:]]*skip:[[:space:]]*\{reason:/d' "$kb" > "$W/kb-$c.yaml"
    run_tests "$W/main" "$c" "$W/kb-$c.yaml" kb-main
    run_tests "$W/fixed" "$c" "$W/kb-$c.yaml" kb-fixed
  done
  for b in $BUGLIST; do
    with_fixes "$W/only-$b" "$b"
    for c in $(jq -r --argjson b "$b" '.bugs[] | select(.id == $b) | .tests[]' "$KEYJ" | sed 's/: .*//' | sort -u); do
      run_tests "$W/only-$b" "$c" "$W/kb-$c.yaml" "kb-only-$b"
    done
    while IFS= read -r t; do
      sm=$(status_of kb-main "$t"); so=$(status_of "kb-only-$b" "$t"); sf=$(status_of kb-fixed "$t")
      [ "$sm" = fail ] && [ "$so" = fail ] && [ "$sf" = pass ] \
        || keybad+="  bug $b: \"$t\" must FAIL on main, FAIL with only bug $b present and PASS with every fix – got $sm / $so / $sf"$'\n'
    done < <(jq -r --argjson b "$b" '.bugs[] | select(.id == $b) | .tests[]' "$KEYJ")
  done
  [ -z "${keybad:-}" ] || { printf '%s' "$keybad" >&2; die "the answer key is wrong (known bugs) – nothing scored"; }
  echo "  ok    $(wc -w <<<"$BUGLIST") bugs: every bug test fails on main and with only its bug present, and passes with every fix"
fi

if [ "$MODE" = check ]; then echo; echo "ANSWER KEY OK – nothing scored (mode check)."; exit 0; fi

# ================================================= per PR: analyze + generate =
gen_run() {  # gen_run <code dir> <spec> <out dir> -> <out dir>.rc, .log
  # The generator gets the spec in the live spec format: profile_keys / undeclared_keys exist only in the answer
  # key (to score measure 1c) – the live spec checker refuses unknown fields, which would fail the generator for a
  # format reason, not a behaviour one.
  local r=$3.root; mkdir -p "$r"; cp -r "$1/charts" "$r/"; ci_copy "$r"
  yq 'del(.profile_keys) | del(.undeclared_keys)' "$2" > "$r/ci/specs/$(basename "$2")" || { echo 2 > "$3.rc"; echo "ERROR: cannot read $2" > "$3.log"; rm -rf "$r"; return; }
  (cd "$r" && OUT_DIR="$3" timeout "$BENCH_TIMEOUT" "$(abs "$GENERATOR")" "ci/specs/$(basename "$2")" > "$3.log" 2>&1); echo $? > "$3.rc"
  rm -rf "$r"
}
one_pr() {
  local n=$1; local P=$W/pr-$n   # two locals: in ONE local, $n would still be the caller's n
  # no future information: only features created BEFORE this PR, and no prs: lists
  jq -c --argjson n "$n" '[.[] | select(((.prs // []) | min // 99999) < $n) | {id, chart, title, values: (.values // [])}]' "$W/catalog.json" > "$P/catalog.json"
  read -r before after < <(jq -r --argjson n "$n" '.prs[] | select(.pr == $n) | "\(.before) \(.after)"' "$KEYJ")
  git -C "$BENCH_REPO" log --no-merges --format='%s%n%n%b' "$before..$after" > "$P/pr.txt" 2>/dev/null
  if ! ANALYZER_CATALOG=$P/catalog.json ANALYZER_PR_TEXT=$P/pr.txt "$(abs "$ANALYZER")" "$P/before" "$P/after" > "$P/analysis.raw" 2> "$P/analysis.err" \
     || ! jq -e 'def keymap(k): k == null or (k | type == "object" and all(.[]; type == "array" and all(.[]; type == "string")));
           (.charts | type) == "array" and (.values_keys | type) == "object" and keymap(.values_keys) and (.feature | type) == "string"
           and keymap(.profile_keys) and keymap(.undeclared_keys) and (.feature_candidates == null or (.feature_candidates | type) == "array")
           and (.explain == null or (.explain | type) == "object")' "$P/analysis.raw" > /dev/null 2>&1; then
    jq -cn --arg e "$(head -c 300 "$P/analysis.err"; head -c 200 "$P/analysis.raw")" '{error: ("analyzer gave no valid result: " + $e)}' > "$P/analysis.json"
  else cp "$P/analysis.raw" "$P/analysis.json"; fi
  gen_run "$P/after" "$SPEC_DIR/pr-$n.yaml" "$P/gen"
}
echo "== $(wc -w <<<"$PRLIST") PRs: analyzer $ANALYZER, generator $GENERATOR ($BENCH_JOBS at a time)"
for n in $PRLIST; do
  while [ "$(jobs -rp | wc -l)" -ge "$BENCH_JOBS" ]; do wait -n; done
  one_pr "$n" &
done
wait
# bug PRs: generate on the BUGGY code (main) – it still has every bug; then run on main and main + fix
for p in $(jq -r --arg b "$(tr '\n' ' ' <<<"$BUGLIST")" '($b | split(" ") | map(select(. != "") | tonumber)) as $w
           | [.bugs[] | select(.id as $x | $w | index($x)) | .pr] | unique | .[]' "$KEYJ"); do
  while [ "$(jobs -rp | wc -l)" -ge "$BENCH_JOBS" ]; do wait -n; done
  gen_run "$W/main" "$SPEC_DIR/pr-$p.yaml" "$W/bugpr-$p" &
done
wait

# ============================================ measure 5: mutations (opt-in) ===
mut_pr() {
  local n=$1; local M=$W/pr-$n/mut c out notests=""   # two locals (see one_pr)
  mkdir -p "$M"; cp -r "$W/pr-$n/before/charts" "$M/"; ci_copy "$M"
  (cd "$M" && git init -q && git add -A && git -c user.email=bench@local -c user.name=bench commit -qm before) || return
  rm -rf "$M/charts"; cp -r "$W/pr-$n/after/charts" "$M/"
  for c in $(jq -r '.charts[]' "$W/spec-$n.json"); do
    [ -d "$M/charts/$c" ] || continue
    rm -rf "$M/charts/$c/tests"; mkdir -p "$M/charts/$c/tests"
    if [ -f "$W/pr-$n/gen/${c}_test.yaml" ]; then cp "$W/pr-$n/gen/${c}_test.yaml" "$M/charts/$c/tests/pr${n}_generated_test.yaml"
    else
      # no generated test for this chart: every break on its changed lines must count as SURVIVED (not be left
      # out). A placeholder that only checks the default render cannot kill a scored mutant (a mutant whose
      # default render fails is INVALID, not scored).
      notests+=" $c"
      printf 'suite: benchmark placeholder – no generated test\ntests:\n  - it: "placeholder (kills nothing)"\n    asserts:\n      - notFailedTemplate: {}\n' \
        > "$M/charts/$c/tests/placeholder_test.yaml"
    fi
  done
  # shellcheck disable=SC2046  # one argument per chart
  out=$(cd "$M" && MUTATION_BASE=HEAD EXCEPTIONS=/nonexistent MUTATION_JOBS=1 ci/scripts/check-coverage.sh mutations $(jq -r '.charts[]' "$W/spec-$n.json") 2>&1)
  # "<chart> mutations: K/T killed (..) – X mutants, U by a unit test, S by the snapshot check only (...), V survived"
  sed -nE 's/^([a-z0-9-]+) mutations: [0-9]+\/[0-9]+ killed .* ([0-9]+) mutants, ([0-9]+) by a unit test, ([0-9]+) by the snapshot check only.*, ([0-9]+) survived.*/\1 \3 \4 \5/p' <<<"$out" \
    | awk '{u += $2; s += $3; v += $4} END {printf "{\"unit\": %d, \"snapshot_only\": %d, \"survived\": %d}\n", u, s, v}' \
    | jq -c --arg l "$(grep -E '^[a-z0-9-]+ mutations: ' <<<"$out")" --arg nt "$notests" \
        '. + {summary: ($l | split("\n")), charts_without_generated_tests: ($nt | split(" ") | map(select(. != "")))}' > "$W/pr-$n/mut.json"
  grep -qE 'mutations: (nothing to measure|[0-9]+/)' <<<"$out" || jq -cn --arg e "$(grep -m2 -E 'ERROR|NOT MEASURED' <<<"$out")" '{error: $e}' > "$W/pr-$n/mut.json"
}
if [ "$BENCH_MUTATIONS" = 1 ]; then
  echo "== measure 5: mutations on each PR's changed template lines, generated tests only"
  for n in $PRLIST; do
    [ "$(cat "$W/pr-$n/gen.rc")" = 0 ] || continue
    while [ "$(jobs -rp | wc -l)" -ge "$BENCH_JOBS" ]; do wait -n; done
    mut_pr "$n" &
  done
  wait
fi

# ============================================ known bugs: run generated tests ==
# tests a failed generator run still wrote are run too: the answer key decides, not the generator's exit code
for b in $BUGLIST; do
  p=$(jq -r --argjson b "$b" '.bugs[] | select(.id == $b) | .pr' "$KEYJ")
  for f in "$W/bugpr-$p"/*_test.yaml; do
    [ -f "$f" ] || continue; c=$(basename "$f" _test.yaml)
    [ -f "$W/gen-fixed-$p.done-$c" ] || { run_tests "$W/fixed" "$c" "$f" "gen-fixed-$p"; touch "$W/gen-fixed-$p.done-$c"; }
    run_tests "$W/only-$b" "$c" "$f" "gen-only-$b"
  done
done

# ======================================================= results per PR =====
tagged() { cat "$1"/*_test.yaml 2>/dev/null | grep -E '^[[:space:]]*- it:' | grep -oE '\[spec (positive|negative|edge) [0-9]+\]' | LC_ALL=C sort -u; }
for n in $PRLIST; do
  P=$W/pr-$n
  ntests=$(cat "$P"/gen/*_test.yaml 2>/dev/null | grep -cE '^[[:space:]]*- it:')
  err=$(grep -m1 -E '^(ERROR|FAILED)' "$P/gen.log" 2>/dev/null | cut -c1-240)
  rc=$(cat "$P/gen.rc"); case $rc in 124|137|143) rc=124; err="timeout after ${BENCH_TIMEOUT}s";; esac   # GNU 124, BusyBox 143/137
  jq -cn --argjson n "$n" --slurpfile s "$W/spec-$n.json" --slurpfile a "$P/analysis.json" --slurpfile f "$P/facts.json" \
     --argjson rc "$rc" --argjson nt "${ntests:-0}" --arg err "$err" --arg tags "$(tagged "$P/gen")" \
     --slurpfile mut <(cat "$P/mut.json" 2>/dev/null || echo null) --arg fe "$(cat "$W/featexp-$n")" '
    # a found key matches a spec key when equal or one lies inside the other (spec a, found a.b / spec a.b, found a)
    def same($e; $f): ($e == $f) or ($f | startswith($e + ".")) or ($e | startswith($f + "."));
    # a spec key with [] (list item, e.g. daemonset.volumes[].hostPath) is the list key itself: one key per list
    def q(m): [m | to_entries[] | .key as $c | (.value // [])[] | sub("\\[\\].*$"; "") | "\($c):\(.)"] | unique;
    def hits($ek; $fk): [$ek[] | . as $e | select(any($fk[]; (split(":")[0] == ($e | split(":")[0])) and same($e | split(":")[1:] | join(":"); split(":")[1:] | join(":"))))];
    def extras($ek; $fk): [$fk[] | . as $x | select(any($ek[]; (split(":")[0] == ($x | split(":")[0])) and same(split(":")[1:] | join(":"); $x | split(":")[1:] | join(":"))) | not)];
    # other keys (1c): "profile:<chart>:<key>" / "undeclared:<chart>:<key>" – a key in the wrong list counts as missed + extra
    def oq(m): (q(m.profile_keys // {}) | map("profile:" + .)) + (q(m.undeclared_keys // {}) | map("undeclared:" + .));
    $s[0] as $s | $a[0] as $a | $f[0] as $f
    | (q($s.values_keys // {})) as $ek | (if $a.error then [] else q($a.values_keys) end) as $fk
    | hits($ek; $fk) as $hit | extras($ek; $fk) as $extra
    | oq($s) as $eo | (if $a.error then [] else oq($a) end) as $fo | hits($eo; $fo) as $ohit | extras($eo; $fo) as $oextra
    # explanations: every reported chart, key and the feature
    | (if $a.error then [] else
        [($a.charts[] | select((($a.explain.charts // {})[.] // "") == "") | "chart " + .),
         (($fk + ($fo | map(split(":")[1:] | join(":")))) | unique[] | select((($a.explain.keys // {})[.] // "") == "") | "key " + .),
         (if (($a.explain.feature // "") == "") then "feature" else empty end)] end) as $unexplained
    | ($tags | split("\n") | map(select(. != "") | capture("\\[spec (?<c>[a-z]+) (?<i>[0-9]+)\\]") | . as $t
        | select(($t.i | tonumber) >= 1 and ((($s.expected_behavior[$t.c] // []) | length) >= ($t.i | tonumber))))) as $cov
    | {pr: $n, type: $s.type,
       charts: {expected: ($s.charts | sort), found: (if $a.error then null else ($a.charts | sort) end),
                changed_in_code: $f.changed, metadata_only: $f.metadata_only,
                ok: ($a.error == null and ($a.charts | sort) == ($s.charts | sort))},
       keys: {expected: $ek, found: (if $a.error then null else $fk end), missing: ($ek - $hit), extra: $extra,
              ok: ($a.error == null and ($ek - $hit) == [] and $extra == [])},
       other_keys: {expected: $eo, found: (if $a.error then null else $fo end), missing: ($eo - $ohit), extra: $oextra,
              ok: ($a.error == null and ($eo - $ohit) == [] and $oextra == [])},
       feature: {expected: $fe, spec_feature: $s.feature, found: (if $a.error then null else $a.feature end),
                 candidates: (if $a.error then null else ($a.feature_candidates // []) end),
                 ok: ($a.error == null and $a.feature == $fe),
                 ambiguous_with_right_candidate: ($a.error == null and $a.feature == "ambiguous" and (($a.feature_candidates // []) | index($fe)) != null)},
       unexplained: $unexplained,
       analyzer_error: ($a.error // null),
       generator: {status: (if $rc == 0 then "ok" elif $rc == 124 then "timeout" else "failed" end), tests: $nt,
                   error: (if $rc == 0 then null else $err end)},
       spec_lines: ([ "positive", "negative", "edge" ] | map(. as $k | {key: $k, value: {total: (($s.expected_behavior[$k] // []) | length),
                     covered: ([$cov[] | select(.c == $k)] | length)}}) | from_entries),
       mutations: $mut[0]}' > "$P/result.json" 2> "$P/result.err" || die "PR $n: could not score: $(head -3 "$P/result.err")"
done

for b in $BUGLIST; do
  p=$(jq -r --argjson b "$b" '.bugs[] | select(.id == $b) | .pr' "$KEYJ")
  only_res=$(cat "$W/res-gen-only-$b.tsv" 2>/dev/null); fix_res=$(cat "$W/res-gen-fixed-$p.tsv" 2>/dev/null)
  rc=$(cat "$W/bugpr-$p.rc"); case $rc in 124|137|143) rc=124;; esac
  jq -cn --argjson b "$b" --slurpfile k "$KEYJ" --argjson rc "$rc" \
     --arg gerr "$(grep -m1 -E '^(ERROR|FAILED)' "$W/bugpr-$p.log" 2>/dev/null | cut -c1-240)" \
     --arg m "$only_res" --arg f "$fix_res" '
    def tsv(s): s | split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: .[1]}) | from_entries;
    # $m = results with only this bug present, $f = with every fix
    tsv($m) as $m | tsv($f) as $f | ($k[0].bugs[] | select(.id == $b)) as $bug
    | {id: $b, pr: $bug.pr, title: $bug.title,
       generator: (if $rc == 0 then "ok" elif $rc == 124 then "timeout" else "failed" end),
       generator_error: (if $rc == 0 then null else $gerr end),
       tests: ($m | length),
       catching: [$m | to_entries[] | select(.value == "fail" and $f[.key] == "pass") | .key],
       lock_in: [$f | to_entries[] | select(.value == "fail" and $m[.key] == "pass") | .key],
       fail_both: [$m | to_entries[] | select(.value == "fail" and $f[.key] == "fail") | .key]}
    | .caught = (.catching | length > 0)' > "$W/bug-$b.json"
done

# ======================================================= the whole result ====
mkdir -p "$BENCH_OUT"
hv=$(helm version --short 2>/dev/null); uv=$(helm plugin list 2>/dev/null | awk '$1 == "unittest" {print $2}')
key_digest=$( { cat "$BENCH_FILE" "$CATALOG"; for n in $PRLIST; do cat "$SPEC_DIR/pr-$n.yaml"; done
                jq -r '.bugs[].fix' "$KEYJ" | sort -u | while read -r f; do cat "$KEYDIR/$f"; done
                for c in $(jq -r '.bugs[].tests[]' "$KEYJ" | sed 's/: .*//' | sort -u); do cat "$BENCH_KB_DIR/$c/tests/known_bugs_test.yaml"; done; } | sha256sum | cut -c1-64)
jq -s --argjson partial "$PARTIAL" --argjson mut "$BENCH_MUTATIONS" --slurpfile k "$KEYJ" \
   --arg key "$key_digest" --arg an "$ANALYZER" --arg ans "$(sha "$(abs "$ANALYZER")")" \
   --arg gen "$GENERATOR" --arg gens "$(sha "$(abs "$GENERATOR")" "$ROOT/ci/scripts/check-spec.sh")" \
   --arg helm "$hv" --arg ut "$uv" --arg specs "$SPEC_DIR" --arg cat "$CATALOG" --slurpfile bugs <(cat "$W"/bug-*.json 2>/dev/null) '
  . as $prs | ($prs | length) as $np
  | def m(v; of; extra): {status: "measured", value: v, of: of} + extra;
    def na(why): {status: "n/a", why: why};
  {schema: 2, partial: $partial,
   inputs: {answer_key: $key, specs: $specs, catalog: $cat, spec_changes: ([$k[0].spec_changes[]? | .pr] | sort),
            upstream_main: $k[0].main, analyzer: $an, analyzer_sha256: $ans,
            generator: $gen, generator_sha256: $gens, helm: $helm, helm_unittest: $ut},
   measures: {
     "1a charts": m([$prs[] | select(.charts.ok)] | length; $np;
        {wrong: [$prs[] | select(.charts.ok | not) | .pr],
         metadata_only_recorded: [$prs[] | select(.charts.metadata_only != {}) | {pr, charts: .charts.metadata_only}]}),
     "1b values keys (PRs exactly right)": m([$prs[] | select(.keys.ok)] | length; $np;
        {keys_found: ([$prs[] | (.keys.expected | length) - (.keys.missing | length)] | add),
         keys_expected: ([$prs[] | .keys.expected | length] | add),
         extra_keys: ([$prs[] | .keys.extra | length] | add),
         prs_without_keys_in_spec: [$prs[] | select(.keys.expected == []) | .pr]}),
     "1c profile + undeclared keys (PRs exactly right)": m([$prs[] | select(.other_keys.ok)] | length; $np;
        {keys_found: ([$prs[] | (.other_keys.expected | length) - (.other_keys.missing | length)] | add),
         keys_expected: ([$prs[] | .other_keys.expected | length] | add),
         extra_keys: ([$prs[] | .other_keys.extra | length] | add),
         prs_with_such_keys_in_spec: [$prs[] | select(.other_keys.expected != []) | .pr]}),
     "2 feature": m([$prs[] | select(.feature.ok)] | length; $np;
        {new_expected: [$prs[] | select(.feature.expected == "new") | .pr],
         new_right: ([$prs[] | select(.feature.expected == "new" and .feature.ok)] | length),
         existing_right: ([$prs[] | select(.feature.expected != "new" and .feature.ok)] | length),
         ambiguous: [$prs[] | select(.feature.found == "ambiguous") | {pr, right_among_candidates: .feature.ambiguous_with_right_candidate}],
         unexplained_items: ([$prs[] | .unexplained | length] | add), prs_with_unexplained: [$prs[] | select((.unexplained | length) > 0) | .pr]}),
     "3 spec lines with a test": m([$prs[] | .spec_lines[] | .covered] | add; [$prs[] | .spec_lines[] | .total] | add;
        {by_kind: ([ "positive", "negative", "edge" ] | map(. as $c | {key: $c, value: {covered: ([$prs[] | .spec_lines[$c].covered] | add),
                    total: ([$prs[] | .spec_lines[$c].total] | add)}}) | from_entries),
         generator_ok: [$prs[] | select(.generator.status == "ok") | .pr] | length,
         generator_not_ok: [$prs[] | select(.generator.status != "ok") | {pr, status: .generator.status, error: .generator.error}]}),
     "4 known bugs caught": (if ($bugs | length) == 0 then na("no known bug in this PR set")
        else m([$bugs[] | select(.caught)] | length; $bugs | length;
          {not_testable: [$k[0].not_testable[]? | {id, reason}],
           lock_in_tests: ([$bugs[] | .lock_in | length] | add), broken_tests: ([$bugs[] | .fail_both | length] | add)}) end),
     "5 changed-code mutations caught by generated tests": (if $mut == 0 then na("not run (BENCH_MUTATIONS=1)")
        else ([$prs[] | select(.mutations != null and .mutations.error == null) | .mutations]) as $ms
        | m([$ms[] | .unit] | add // 0; [$ms[] | .unit + .snapshot_only + .survived] | add // 0;
            {snapshot_only: ([$ms[] | .snapshot_only] | add // 0), survived: ([$ms[] | .survived] | add // 0),
             prs_measured: ($ms | length),
             prs_without_generated_tests: [$prs[] | select(.mutations != null and .mutations.error == null and (.mutations.charts_without_generated_tests | length) > 0) | .pr],
             prs_not_measured: [$prs[] | select(.mutations == null or .mutations.error != null)
               | {pr, why: (if .mutations == null then "generator \(.generator.status) – no tests to measure" else (.mutations.error | split("\n")[0]) end)}]}) end),
     "6 bad tests rejected by the validator": na("no validator yet (piece 5); no planted bad tests yet"),
     "7 wrong PASS on live PRs": na("measured in the live dry run (piece 10)")},
   prs: $prs, bugs: ($bugs | sort_by(.id))}' "$W"/pr-*/result.json > "$W/out.json" 2> "$W/out.err" \
  || die "could not build the result: $(head -3 "$W/out.err")"
# PRs in number order (the glob sorts as text)
jq '.prs |= sort_by(.pr)' "$W/out.json" > "$BENCH_OUT/benchmark.json"

# ================================================================ report =====
jq -r '
  def pct(v; of): if of == 0 then "-" else "\((v * 1000 / of | round) / 10)%" end;
  def line(name; m): if m.status == "measured" then "\(name)  \(m.value)/\(m.of) (\(pct(m.value; m.of)))" else "\(name)  N/A – \(m.why)" end;
  .measures as $m |
  "BENCHMARK (plan piece 3)\(if .partial then "  –  PARTIAL RUN (BENCH_PRS): not comparable with a full run" else "" end)",
  "  answer key \(.inputs.answer_key[0:12])  upstream main \(.inputs.upstream_main[0:7])  \(.prs | length) PRs  \(.bugs | length) known bugs",
  "  analyzer   \(.inputs.analyzer) (\(.inputs.analyzer_sha256[0:12]))",
  "  generator  \(.inputs.generator) (\(.inputs.generator_sha256[0:12]))   helm \(.inputs.helm), unittest \(.inputs.helm_unittest)",
  "",
  "  specs      \(.inputs.specs) (\(.inputs.spec_changes | length) differ from the live specs, each with its reason in spec_changes)   catalog \(.inputs.catalog)",
  "",
  "Each measure on its own, with its denominator – there is no overall score.",
  "",
  line("1a charts right                  "; $m["1a charts"]),
  (if ($m["1a charts"].wrong | length) > 0 then "     wrong: " + ([.prs[] | select(.charts.ok | not)
     | "PR \(.pr) (spec \(.charts.expected | join(",")), found \(.charts.found // ["analyzer error"] | join(",")))"] | join("; ")) else empty end),
  (if ($m["1a charts"].metadata_only_recorded | length) > 0 then "     metadata-only (recorded, not behaviour): " + ([$m["1a charts"].metadata_only_recorded[]
     | "PR \(.pr) " + ([.charts | to_entries[] | "\(.key) (\(.value | join(", ")))"] | join(", "))] | join("; ")) else empty end),
  line("1b values keys: PRs exactly right"; $m["1b values keys (PRs exactly right)"]),
  "     keys found \($m["1b values keys (PRs exactly right)"].keys_found)/\($m["1b values keys (PRs exactly right)"].keys_expected) (\(pct($m["1b values keys (PRs exactly right)"].keys_found; $m["1b values keys (PRs exactly right)"].keys_expected)))  extra keys reported \($m["1b values keys (PRs exactly right)"].extra_keys)  PRs whose spec lists no key: \($m["1b values keys (PRs exactly right)"].prs_without_keys_in_spec | length) (right only if none is reported)",
  line("1c profile/undeclared keys right "; $m["1c profile + undeclared keys (PRs exactly right)"]),
  ($m["1c profile + undeclared keys (PRs exactly right)"] as $x | "     keys found \($x.keys_found)/\($x.keys_expected) (\(pct($x.keys_found; $x.keys_expected)))  extra keys reported \($x.extra_keys)  PRs whose spec has such keys: \($x.prs_with_such_keys_in_spec | length)"),
  line("2  feature right                 "; $m["2 feature"]),
  ($m["2 feature"] as $x | "     new feature (created by the PR): \($x.new_right)/\($x.new_expected | length) right   existing feature: \($x.existing_right)/\((.prs | length) - ($x.new_expected | length)) right" +
     "   ambiguous: \($x.ambiguous | length)\(if ($x.ambiguous | length) > 0 then " (right one among the candidates: \([$x.ambiguous[] | select(.right_among_candidates)] | length))" else "" end)"),
  ($m["2 feature"] as $x | "     explanations missing (charts, keys, feature): \($x.unexplained_items) item(s) in \($x.prs_with_unexplained | length) PR(s)"),
  line("3  spec lines with a test        "; $m["3 spec lines with a test"]),
  "     " + ([$m["3 spec lines with a test"].by_kind | to_entries[] | "\(.key) \(.value.covered)/\(.value.total)"] | join("  ")) + "   (a test counts when its name says [spec <kind> <n>])",
  "     generator ran ok on \($m["3 spec lines with a test"].generator_ok)/\(.prs | length) PRs" +
     (if ($m["3 spec lines with a test"].generator_not_ok | length) > 0 then "; not ok: " + ([$m["3 spec lines with a test"].generator_not_ok[] | "PR \(.pr) \(.status)"] | join(", ")) else "" end),
  line("4  known bugs caught             "; $m["4 known bugs caught"]),
  (.bugs[] | "     bug \(.id | tostring | (" " * (2 - length)) + .) (PR \(.pr)): \(if .caught then "CAUGHT by \(.catching | length) test(s)" elif .tests == 0 then "missed – no test generated\(if .generator != "ok" then " (generator \(.generator) on the buggy code)" else "" end)" else "missed – \(.tests) generated tests\(if .generator != "ok" then " (generator \(.generator))" else "" end), none fails on the bug and passes on the fix" end)\(if (.lock_in | length) > 0 then "; \(.lock_in | length) generated test(s) FAIL on the fixed chart and PASS with the bug (they lock the bug in)" else "" end)\(if (.fail_both | length) > 0 then "; \(.fail_both | length) fail on both (broken tests)" else "" end)"),
  (if $m["4 known bugs caught"].status == "measured" then "     N/A (no unit test): " + ([$m["4 known bugs caught"].not_testable[] | "bug \(.id)"] | join(", ")) else empty end),
  line("5  changed-code mutations caught "; $m["5 changed-code mutations caught by generated tests"]),
  (if $m["5 changed-code mutations caught by generated tests"].status == "measured" then
     ($m["5 changed-code mutations caught by generated tests"] as $x |
      "     by the snapshot check only \($x.snapshot_only), survived \($x.survived); PRs measured \($x.prs_measured) (\($x.prs_without_generated_tests | length) with no generated test: their breaks all count as survived)",
      (if ($x.prs_not_measured | length) > 0 then "     not measured \($x.prs_not_measured | length): " + ([$x.prs_not_measured | group_by(.why)[] | "\(.[0].why) (PR \(map(.pr | tostring) | join(", ")))"] | join("; ")) else empty end)) else empty end),
  line("6  bad tests rejected            "; $m["6 bad tests rejected by the validator"]),
  line("7  wrong PASS on live PRs        "; $m["7 wrong PASS on live PRs"]),
  "",
  "Per PR (charts / keys / other keys / feature: + right, - wrong; spec lines covered/total; generator):",
  (.prs[] | "  PR \(.pr | tostring | (" " * (2 - length)) + .) \(.type | . + (" " * (10 - length)))  charts \(if .charts.ok then "+" else "-" end)  keys \(if .keys.ok then "+" else "-" end)  other keys \(if .other_keys.ok then "+" else "-" end)  feature \(if .feature.ok then "+" else "-" end)  lines \([.spec_lines[] | .covered] | add)/\([.spec_lines[] | .total] | add)  generator \(.generator.status) (\(.generator.tests) tests)" +
     (if (.keys.missing | length) > 0 then "\n         keys missing: \(.keys.missing | join(", "))" else "" end) +
     (if (.keys.extra | length) > 0 then "\n         keys extra:   \(.keys.extra | join(", "))" else "" end) +
     (if (.other_keys.missing | length) > 0 then "\n         other keys missing: \(.other_keys.missing | join(", "))" else "" end) +
     (if (.other_keys.extra | length) > 0 then "\n         other keys extra:   \(.other_keys.extra | join(", "))" else "" end) +
     (if .feature.ok | not then "\n         feature: expected \(.feature.expected), found \(.feature.found // "analyzer error")\(if (.feature.candidates // []) != [] then " (candidates \(.feature.candidates | join(", ")))" else "" end)" else "" end) +
     (if .generator.error then "\n         generator: \(.generator.error)" else "" end) +
     (if .analyzer_error then "\n         \(.analyzer_error)" else "" end))
' "$BENCH_OUT/benchmark.json" > "$BENCH_OUT/benchmark.txt" || die "could not write the report"
cat "$BENCH_OUT/benchmark.txt"
echo
echo "Written: $BENCH_OUT/benchmark.txt and $BENCH_OUT/benchmark.json (compare runs: $0 compare OLD.json NEW.json)"
