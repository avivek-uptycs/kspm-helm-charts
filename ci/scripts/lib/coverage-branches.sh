# shellcheck shell=bash
# =============================================================================
# coverage-branches.sh – D5b step 2, sourced by check-coverage.sh: measure "branches".
#
# Question: does the unit-test suite take EVERY side of every {{ if }} / {{ with }} / {{ range }} in the
# chart templates? (if: true and false / every else if / else; with: set and empty; range: list with
# items and empty list). A block is COVERED when every side was taken by at least one active test.
#
# How (nothing in charts/ is changed – all work happens in a temporary copy):
#   1. Copy the chart twice: "base" and "inst". Rename templates *.yaml -> *.txt in both: helm-unittest
#      then shows a template's raw text (matchRegexRaw), not parsed YAML, so markers stay visible.
#   2. inst only: put markers into every block (branch-instrument.awk) – not into helpers whose output is
#      used as a VALUE (eq (include ..), $x := include .., with include ..): a marker would change it.
#   3. Rewrite every active test (skipped tests are dropped) in both copies: inputs unchanged (set,
#      values, release, capabilities, kubernetesProvider), its checks replaced by one never-matching
#      matchRegexRaw per template, so every test fails and prints every template it rendered.
#   4. Run helm unittest on both copies; parse the output (branch-raw.awk).
#   5. SELF-CHECK – the measurement is only trusted when all hold, else exit 2 (no numbers):
#      - every rewritten test ran in both copies, nothing the parser did not understand
#      - inst output with the marker text removed == base output, for every test and template
#        (proves the markers changed nothing the tests render)
#      - a render stopped by {{ fail }} only in tests that expect a failure (failedTemplate), and every
#        such test stopped at the same file:line in both copies
#   6. Coverage per block from the markers (branch-cov.awk); a {{ fail }} line counts for the blocks
#      around it.
# =============================================================================

# list the chart's templates as rendered by helm (not _helpers, not .tpl)
_rendered_templates() { (cd "$1/templates" && for f in *; do case $f in _*|*.tpl) ;; *) echo "$f" ;; esac; done); }

branches_chart() {   # $1 = chart; writes $TMP/br.<chart>.result and prints the report
  local chart=$1 dir="charts/$1" W="$TMP/br.$1" lib; lib=$(dirname "${BASH_SOURCE[0]}")
  rm -rf "$W"; mkdir -p "$W/base/charts" "$W/inst/charts"
  ln -s "$PWD/ci" "$W/base/ci"; ln -s "$PWD/ci" "$W/inst/ci"   # tests reach ../../../ci/values-profiles
  cp -r "$dir" "$W/base/charts/"; cp -r "$dir" "$W/inst/charts/"
  # only the test suites are replaced; values files and anything else the tests read stay in tests/
  rm -f "$W/base/charts/$chart"/tests/*_test.yaml "$W/inst/charts/$chart"/tests/*_test.yaml
  mkdir -p "$W/base/charts/$chart/tests" "$W/inst/charts/$chart/tests"

  # --- 1+2. find value-helpers (pass 1), then instrument (pass 2)
  : > "$W/calls.tsv"; : > "$W/pass1.tsv"
  local f
  for f in "$dir"/templates/*; do
    awk -v file="$(basename "$f")" -v first=1 -v mode=list -v table="$W/pass1.tsv" -v calls="$W/calls.tsv" \
      -f "$lib/branch-instrument.awk" "$f" || { echo "ERROR: cannot read $f (see above)" >&2; return 2; }
  done
  # excluded = helpers used as a value + every helper they call (their output flows into the value)
  local exclude
  exclude=$(awk -F'\t' '
    { calls[$1] = calls[$1] " " $2; if ($3 == "value") ex[$2] = 1 }
    END { changed = 1
          while (changed) { changed = 0
            for (h in ex) { n = split(calls[h], c, " "); for (i = 1; i <= n; i++) if (!(c[i] in ex)) { ex[c[i]] = 1; changed = 1 } } }
          for (h in ex) print h }' "$W/calls.tsv" | sort | tr '\n' ' ')
  # helpers a template calls, directly or through other helpers ("-" = a template itself); a block in
  # any other helper can never run (dead code), whether or not it gets markers
  awk -F'\t' '
    { calls[$1] = calls[$1] " " $2 }
    END { live["-"] = 1; changed = 1
          while (changed) { changed = 0
            for (h in live) { n = split(calls[h], c, " "); for (i = 1; i <= n; i++) if (!(c[i] in live)) { live[c[i]] = 1; changed = 1 } } }
          for (h in live) print h }' "$W/calls.tsv" | sort > "$W/live.txt"
  : > "$W/table.tsv"
  local first=1 out
  for f in "$dir"/templates/*; do
    out="$W/inst/charts/$chart/templates/$(basename "$f")"
    awk -v file="$(basename "$f")" -v first="$first" -v mode=instrument -v table="$W/table.tsv" -v exclude="$exclude" \
      -f "$lib/branch-instrument.awk" "$f" > "$out" || { echo "ERROR: cannot instrument $f" >&2; return 2; }
    first=$(( $(wc -l < "$W/table.tsv") + 1 ))
  done
  local c
  for c in base inst; do
    for f in "$W/$c/charts/$chart"/templates/*.yaml "$W/$c/charts/$chart"/templates/*.yml; do
      [ -f "$f" ] && mv "$f" "${f%.*}.txt"
    done
  done
  local tpls; tpls=$(_rendered_templates "$W/base/charts/$chart")
  # always "templates/<file>" like the real tests: a bare name that itself starts with "templates." (the
  # Gatekeeper CRD file) is not found by helm-unittest ("not exists or not selected")
  local tpls_json; tpls_json=$(printf '%s\n' $tpls | awk 'BEGIN{printf "["} {printf "%s\"templates/%s\"", (NR>1?",":""), $0} END{printf "]"}')

  # --- 3. rewrite the active tests; map COVT-<suite>-<test> -> suite file, test name, expects failure
  : > "$W/map.tsv"
  local si=0 tf base
  for tf in "$dir"/tests/*_test.yaml; do
    [ -f "$tf" ] || continue
    si=$((si + 1)); base=$(basename "$tf")
    [ "$(yq -r 'has("skip")' "$tf")" = true ] && continue
    # a suite whose tests are all skipped would be empty – helm-unittest stops the whole run on that
    [ "$(yq -r '[.tests[] | select(has("skip") | not)] | length' "$tf")" = 0 ] && continue
    SI=$si TPLS="$tpls_json" yq -r '
      [.tests[] | select(has("skip") | not)] | to_entries[]
      | "COVT-" + strenv(SI) + "-" + (.key | tostring) + "\t" + .value.it + "\t"
        + ([.value.asserts[] | select(has("failedTemplate"))] | length | tostring)' "$tf" \
      | awk -F'\t' -v OFS='\t' -v b="$base" '{print $1, b, $2, $3}' >> "$W/map.tsv"
    SI=$si TPLS="$tpls_json" yq '
      del(.template) | del(.documentIndex) | del(.documentSelector) | .templates = (strenv(TPLS) | from_json)
      | .tests = ([.tests[] | select(has("skip") | not)] | to_entries | map(
          .value.it = "COVT-" + strenv(SI) + "-" + (.key | tostring)
          | .value |= (del(.template) | del(.templates) | del(.documentIndex) | del(.documentSelector))
          | .value.asserts = [ (strenv(TPLS) | from_json)[] | {"matchRegexRaw": {"pattern": "^@@NEVER@@$"}, "template": .} ]
          | .value))' "$tf" > "$W/base/charts/$chart/tests/$base" \
      || { echo "ERROR: cannot rewrite $tf" >&2; return 2; }
    cp "$W/base/charts/$chart/tests/$base" "$W/inst/charts/$chart/tests/$base"
  done
  local ntests; ntests=$(wc -l < "$W/map.tsv")

  # --- 4. run both copies (in parallel), parse
  (cd "$W/base/charts" && helm unittest "$chart" > "$W/base.out" 2>&1) &
  (cd "$W/inst/charts" && helm unittest "$chart" > "$W/inst.out" 2>&1) &
  wait
  awk -f "$lib/branch-raw.awk" "$W/base.out" > "$W/base.rec"
  awk -f "$lib/branch-raw.awk" "$W/inst.out" > "$W/inst.rec"

  # --- 5. self-check
  local bad=0 nb ni
  nb=$(grep -c '^T' "$W/base.rec"); ni=$(grep -c '^T' "$W/inst.rec")
  if [ "$nb" != "$ntests" ] || [ "$ni" != "$ntests" ]; then
    echo "SELF-CHECK FAIL  $chart: $ntests active tests rewritten, but base ran $nb and instrumented ran $ni"
    echo "                 see $W/base.out and $W/inst.out"; bad=1
  fi
  if grep -q '^X' "$W/base.rec" "$W/inst.rec"; then
    echo "SELF-CHECK FAIL  $chart: helm unittest output the parser does not understand:"
    grep -h '^X' "$W/base.rec" "$W/inst.rec" | head -5 | sed 's/^/                 /'; bad=1
  fi
  # remove the markers, then compare every line that has content – indentation included – exactly.
  # branch-norm.awk (same for both runs) only drops what markers or chance change: trailing and empty
  # whitespace, random certificates, a generated <tenant>-<unix time> name, the column of a {{ fail }}.
  sed -E 's/@@COV:[0-9]+:[0-9A-Z]+@@//g' "$W/inst.rec" | awk -f "$lib/branch-norm.awk" > "$W/inst.stripped"
  awk -f "$lib/branch-norm.awk" "$W/base.rec" > "$W/base.cmp"
  if ! cmp -s "$W/base.cmp" "$W/inst.stripped"; then
    echo "SELF-CHECK FAIL  $chart: the markers changed the rendered output (first differences, < base > instrumented):"
    diff "$W/base.cmp" "$W/inst.stripped" | head -12 | sed 's/^/                 /'; bad=1
  fi
  # failures only where a failure is expected, and every expected failure happened
  local unexpected missing
  unexpected=$(awk -F'\t' 'NR==FNR {want[$1]=$4; next} ($1=="E" || $1=="K") && want[$2]==0 {print $2}' "$W/map.tsv" "$W/inst.rec" | sort -u)
  missing=$(awk -F'\t' 'NR==FNR {if ($1=="E" || $1=="K") e[$2]=1; next} $4>0 && !($1 in e) {print $1}' "$W/inst.rec" "$W/map.tsv")
  if [ -n "$unexpected" ] || [ -n "$missing" ]; then
    echo "SELF-CHECK FAIL  $chart: render failures do not match the tests that expect one"
    [ -z "$unexpected" ] || echo "                 failed but not expected: $(echo $unexpected)"
    [ -z "$missing" ] || echo "                 expected a failure, none: $(echo $missing)"
    bad=1
  fi
  [ "$bad" = 0 ] || { echo "ERROR: branch coverage for $chart cannot be trusted – no numbers reported (work dir kept: $W)" >&2; KEEP_TMP=1; return 2; }

  # --- 6. coverage
  # markers from the instrumented run; {{ fail }} positions from the base run (columns of the real file)
  { grep -v '^E' "$W/inst.rec"; grep '^E' "$W/base.rec"; } > "$W/cov.rec"
  : > "$W/bytest.tsv"   # every test per block side (piece 5 validator); the coverage numbers do not use it
  awk -v bytest="$W/bytest.tsv" -f "$lib/branch-cov.awk" "$W/table.tsv" "$W/map.tsv" "$W/cov.rec" > "$W/cov.tsv"
  # shellcheck disable=SC2034  # KEEP_TMP is read by the caller's EXIT trap (check-coverage.sh)
  if grep -q '^UNMAPPED' "$W/cov.tsv"; then
    echo "ERROR: a {{ fail }} line is inside no block – cannot count it:"; grep '^UNMAPPED' "$W/cov.tsv" >&2; KEEP_TMP=1; return 2
  fi
  local nfail; nfail=$(grep -c '^[EK]' "$W/inst.rec")
  echo "self-check ok: $ntests active tests in both copies, output identical with markers removed, $nfail expected failures at the same lines"
  # result: table columns + coverage columns, joined on id
  # empty fields become "-": bash read with IFS=tab merges empty fields
  awk -F'\t' -v OFS='\t' 'NR==FNR {for (i = 3; i <= 5; i++) if ($i == "") $i = "-"; cov[$1]=$2 OFS $3 OFS $4 OFS $5; next} {print $0, cov[$1]}' \
    "$W/cov.tsv" "$W/table.tsv" > "$W/result.tsv"
}

# human text for one side of a block
side_text() {   # kind side
  case "$1:$2" in
    if:1) echo "condition true" ;;          if:E) echo "else (every condition false)" ;;
    if:N) echo "condition false (block skipped)" ;;
    if:*) echo "else-if #$(( $2 - 1 )) true" ;;
    with:1) echo "value set (not empty)" ;;  with:N|with:E) echo "value empty" ;;
    with:*) echo "else-with #$(( $2 - 1 )) set" ;;
    range:1) echo "list has items" ;;        range:N|range:E) echo "list empty" ;;
    *) echo "side $2" ;;
  esac
}

branches_main() {
  local chart RC_B=0 lines=() line
  for chart in $CHARTS; do
    echo "== $chart: branch coverage (does a test take every side of every if / with / range?)"
    branches_chart "$chart"; local rc=$?
    if [ "$rc" != 0 ]; then RC_B=2; line="$chart branches: NOT MEASURED (self-check failed)"; echo "$line"; lines+=("$line"); continue; fi
    local W="$TMP/br.$chart" nbl=0 ncov=0 nmiss=0 nnr=0 nexl=0 nexc=0 nstale=0 sides_tot=0 sides_cov=0
    local file ln kind sides helper excl cond reached seen miss by item exc
    while IFS=$'\t' read -r _ file ln kind sides helper excl _ _ cond reached seen miss by; do
      nbl=$((nbl + 1))
      [ "$seen" = - ] && seen=""; [ "$miss" = - ] && miss=""; [ "$by" = - ] && by=""; [ "$helper" = - ] && helper=""
      item="$file:$ln $cond"
      exc=$(awk -F"$US" -v c="$chart" -v f="$file" -v k="$cond" '$1=="branches" && $2==c && $3==(f ": " k) {print $4 ": " $5; exit}' "$EXC")
      local dead=0
      [ -n "$helper" ] && ! grep -qxF "$helper" "$W/live.txt" && dead=1
      if [ "$dead" = 1 ] && [ -z "$exc" ]; then
        nnr=$((nnr + 1))
        echo "  NOT REACHED  $file:$ln {{ $cond }}  (helper $helper – no template calls it, so this code never runs)"
        echo "               dead code: remove the helper, or list it in $EXCEPTIONS (intent question for the chart owners)"
        local msg="NOT REACHED: $file:$ln {{ $cond }} – helper $helper is never called"
        if [ "$GATE" = 1 ]; then junit_fail "coverage.branches.$chart" "$item" "$msg"
        else junit_skip "coverage.branches.$chart" "$item" "$msg (report only)"; fi
        continue
      fi
      # a listed exception wins over NOT MEASURED: a dead value helper is listed on purpose (intent question) and
      # must be counted as the exception it is, not hidden among the value helpers
      if [ "$excl" = 1 ] && [ -n "$exc" ] && [ "$dead" = 1 ]; then
        nexc=$((nexc + 1)); echo "  EXCEPTION    $file:$ln {{ $cond }} – $exc"
        junit_skip "coverage.branches.$chart" "$item" "EXCEPTION $exc"; continue
      fi
      if [ "$excl" = 1 ]; then
        nexl=$((nexl + 1))
        echo "  NOT MEASURED $file:$ln {{ $cond }}  (in helper $helper, whose output is used as a value – checked by mutation testing, step 3)"
        junit_skip "coverage.branches.$chart" "$item" "NOT MEASURED: inside value helper $helper (mutation testing covers it)"
        continue
      fi
      local n; n=$(echo "$sides" | wc -w); sides_tot=$((sides_tot + n)); sides_cov=$((sides_cov + $(echo "$seen" | wc -w)))
      if [ -z "$miss" ]; then
        ncov=$((ncov + 1))
        [ "$VERBOSE" = 1 ] && echo "  covered      $file:$ln {{ $cond }}  <- ${by//|/ ; }"
        if [ -n "$exc" ]; then
          nstale=$((nstale + 1)); echo "  STALE        $file:$ln {{ $cond }} – listed as exception ($exc) but covered now"
          [ "$GATE" = 1 ] && junit_fail "coverage.branches.$chart" "$item" "stale exception: covered now" || junit_pass "coverage.branches.$chart" "$item"
        else junit_pass "coverage.branches.$chart" "$item"; fi
        continue
      fi
      if [ -n "$exc" ]; then
        nexc=$((nexc + 1)); echo "  EXCEPTION    $file:$ln {{ $cond }} – $exc"
        junit_skip "coverage.branches.$chart" "$item" "EXCEPTION $exc"; continue
      fi
      local what="" s
      for s in $miss; do what="$what${what:+; }$(side_text "$kind" "$s")"; done
      if [ "$reached" = 0 ]; then
        nnr=$((nnr + 1))
        echo "  NOT REACHED  $file:$ln {{ $cond }}${helper:+  (helper $helper)}"
        echo "               no test renders this block at all – is the helper/template still used? (intent question)"
      else
        nmiss=$((nmiss + 1))
        echo "  NOT COVERED  $file:$ln {{ $cond }}${helper:+  (helper $helper)}"
        echo "               missing: $what"
        echo "               taken:   ${by//|/ ; }"
      fi
      local msg="NOT COVERED: $file:$ln {{ $cond }} – missing: $what"
      if [ "$GATE" = 1 ]; then junit_fail "coverage.branches.$chart" "$item" "$msg"
      else junit_skip "coverage.branches.$chart" "$item" "$msg (report only)"; fi
    done < "$W/result.tsv"
    local need=$((nbl - nexl - nexc)) pct
    pct=$(awk -v a="$ncov" -v b="$need" 'BEGIN { printf "%.1f", (b > 0 ? 100 * a / b : 100) }')
    line="$chart branches: $ncov/$need blocks fully covered ($pct%), sides $sides_cov/$sides_tot – $nbl blocks, $nmiss not covered, $nnr not reached, $nexc exceptions, $nstale stale, $nexl not measured (value helpers)"
    echo "$line"; echo; lines+=("$line")
    if [ "$GATE" = 1 ] && [ $((nmiss + nnr + nstale)) -gt 0 ] && [ "$RC_B" = 0 ]; then RC_B=1; fi
  done
  # shellcheck disable=SC2034  # printed by the caller (check-coverage.sh)
  TOTAL_LINE=("${lines[@]}")
  return "$RC_B"
}
