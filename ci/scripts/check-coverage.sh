#!/usr/bin/env bash
# =============================================================================
# check-coverage.sh – D5b: measure how much of each chart the unit tests really reach.
#
# Usage (from the repo root, inside the CI tool image):
#   ci/scripts/check-coverage.sh keys [chart ...]       # default: k8sosquery kubequery
#   ci/scripts/check-coverage.sh branches [chart ...]   # branch coverage – see lib/coverage-branches.sh
#   ci/scripts/check-coverage.sh mutations [chart ...]  # mutation testing – see lib/coverage-mutations.sh
#
# Measure "mutations" – when the chart is broken on purpose (one small break at a time: condition forced
#   true/false, eq<->ne, default/quote/trim removed, loop emptied, line deleted, value changed ...), does a unit
#   test fail? KILLED = yes; also KILLED when the snapshot check shows it (a profile's output changes); SURVIVED = nothing notices it;
#   INVALID = the chart no longer renders with default values (not scored); TIMEOUT (not scored).
#   Score = killed / (killed + survived). Baseline must pass in every work copy, a survivor must pass a second
#   run done the other way; otherwise exit 2 and no score (also in report-only mode).
#   Exceptions: {measure: mutations, chart: .., item: "<file>: <line or action text> [<kind> <orig> -> <new>]"}
#   Env: MUTATION_JOBS (workers, default CPU count), MUTATION_TIMEOUT (s per suite, default 120),
#        MUTATION_ONLY="<file>:<line> ..." (only those lines – reproduce a survivor in seconds),
#        MUTATION_BASE=<git ref> (only breaks on template lines changed vs that ref; not with MUTATION_ONLY)
#
# Measure "branches" – does an active test take EVERY side of every {{ if }} / {{ with }} / {{ range }}?
#   Runs the unit tests on a marked copy of the chart (charts/ is never changed) and reports per block:
#   covered | NOT COVERED (missing side) | NOT REACHED (dead helper / never rendered) | NOT MEASURED (inside
#   a helper whose output is used as a value) | EXCEPTION | STALE. A self-check proves the markers changed
#   nothing; if it fails, no numbers are reported and the exit code is 2 (also in report-only mode).
#   Exceptions: {measure: branches, chart: .., item: "<file>: <action text>", category: .., reason: ..}
#
# Measure "keys" – values-key coverage:
#   Question: does at least one unit test CHANGE every setting a customer can set?
#   Settings ("keys") of a chart =
#     - every leaf key of values.yaml (and gke-values.yaml for k8sosquery). A leaf is a plain value,
#       a list (counted as one key – the list is set as a whole) or an empty map like podAnnotations: {}
#     - every .Values.x.y the templates read that values.yaml does not declare ("undeclared": a customer
#       can still set it, so a test must cover it too)
#   A key is COVERED when an active test (not skipped) gives it a value DIFFERENT from its default in
#   values.yaml – via set: (suite or test level) or via a values: file (profile, gke-values.yaml).
#   Setting the default again proves nothing, so it does not count. Setting a key deeper inside a list
#   or empty map key (podAnnotations.foo) covers that key.
#   Limit: a covered key is set by a test – whether the test also CHECKS its effect is measured by
#   mutation testing (check-coverage.sh mutations), not here.
#
# Exceptions – ci/coverage/exceptions.yaml, the only allowed gaps:
#   exceptions:
#     - {measure: keys, chart: k8sosquery, item: daemonset.foo, category: cluster-only, reason: "..."}
#   category: cluster-only | known-bug | equivalent | intent-question | unreachable | tool-limit;  reason must not be empty.
#   An exception for a key that is covered now, or that does not exist, is STALE (remove it).
#
# Result per key: covered | EXCEPTION | NOT COVERED.  Summary: covered/(keys - exceptions) in %.
#
# Env:  COVERAGE_GATE=1   exit 1 when a key is NOT COVERED or an exception is STALE (default: report only)
#       COVERAGE_VERBOSE=1 also list covered keys with the test that covers them
#       EXCEPTIONS        exceptions file (default ci/coverage/exceptions.yaml; a missing file = none)
#       JUNIT_FILE        write a JUnit report: covered = pass, exception = skipped,
#                         not covered = skipped (report only) or failure (gate)
# Exit codes: 0 = ok (or report only), 1 = gate failed or exceptions file wrong, 2 = usage / setup error.
# =============================================================================
set -uo pipefail

EXCEPTIONS=${EXCEPTIONS:-ci/coverage/exceptions.yaml}
GATE=${COVERAGE_GATE:-0}
VERBOSE=${COVERAGE_VERBOSE:-0}
CATEGORIES="cluster-only known-bug equivalent intent-question unreachable tool-limit"
US=$(printf '\037'); export US   # field separator of the exceptions list (see below)
# shellcheck source=lib/junit.sh
. "$(dirname "$0")/lib/junit.sh"

usage() { echo "Usage: $0 keys|branches|mutations [k8sosquery|kubequery ...]   (env COVERAGE_GATE, COVERAGE_VERBOSE, EXCEPTIONS, JUNIT_FILE)" >&2; exit 2; }
[ $# -ge 1 ] || usage
MEASURE=$1; shift
case $MEASURE in keys|branches|mutations) ;; *) echo "ERROR: unknown measure '$MEASURE' (known: keys, branches, mutations)" >&2; usage ;; esac
CHARTS=${*:-k8sosquery kubequery}
[ -d charts ] && [ -d ci/scripts ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
for c in $CHARTS; do
  case $c in k8sosquery|kubequery) ;; *) echo "ERROR: unknown chart '$c'" >&2; usage ;; esac
  [ -f "charts/$c/values.yaml" ] || { echo "ERROR: charts/$c/values.yaml not found" >&2; exit 2; }
done

TMP=$(mktemp -d); KEEP_TMP=0; trap '[ "$KEEP_TMP" = 1 ] && echo "work dir kept for debugging: $TMP (inside Docker it is gone when the container ends – to keep it, add -e TMPDIR=/workspace/.cov-debug and mkdir .cov-debug first)" >&2 || rm -rf "$TMP"' EXIT
RC=0
junit_open "${JUNIT_FILE:-}" "coverage.$MEASURE"

# leaf keys of a YAML document as "path<TAB>json value" (stops at lists: a list is one key)
FLAT='.. | select(path | length > 0) | select((path | map(select(tag == "!!int")) | length) == 0)
          | select(tag != "!!map" or length == 0) | (path | join(".")) + "\t" + (. | to_json(0))'
flat() { yq -r "$FLAT" "$1"; }

# ------------------------------------------------------------ exceptions file ---
EXC="$TMP/exceptions.tsv"; : > "$EXC"
if [ -f "$EXCEPTIONS" ]; then
  if ! yq -e '.exceptions | tag == "!!seq"' "$EXCEPTIONS" >/dev/null 2>&1; then
    echo "FAIL  $EXCEPTIONS is not valid YAML or has no 'exceptions:' list"
    echo "      fix: exceptions: [] when there are none"; exit 1
  fi
  # fields separated by $US (ASCII unit separator): it never occurs in YAML text, while "|" does (an item
  # like "{{ .x | trim }}" or "with include .. | fromYaml" was cut apart); bash read keeps empty fields with it
  # (a tab would merge them). Line breaks inside a field become spaces: one exception = one line. An empty
  # list makes yq print one empty line: dropped (a real exception always has the separators in its line).
  yq -r '.exceptions[] | [.measure, .chart, .item, .category, .reason] | map((. // "") | tostring | sub("\n"; " ")) | join(strenv(US))' \
    "$EXCEPTIONS" | sed '/^$/d' > "$EXC"
  bad_exc=0; n=0
  while IFS="$US" read -r m c item cat reason; do
    n=$((n + 1))
    what="exception #$n ($m $c ${item:-?})"
    if [ -z "$m" ] || [ -z "$c" ] || [ -z "$item" ] || [ -z "$cat" ] || [ -z "${reason// }" ]; then
      echo "FAIL  $what: every exception needs measure, chart, item, category and a reason"; bad_exc=1; continue
    fi
    # shellcheck disable=SC2194  # the constant list is the subject on purpose: "is $m one of these words?"
    case " keys branches mutations " in *" $m "*) ;; *) echo "FAIL  $what: unknown measure '$m' (known: keys, branches, mutations)"; bad_exc=1 ;; esac
    case $c in k8sosquery|kubequery) ;; *) echo "FAIL  $what: unknown chart '$c'"; bad_exc=1 ;; esac
    case " $CATEGORIES " in *" $cat "*) ;; *) echo "FAIL  $what: unknown category '$cat' (known: $CATEGORIES)"; bad_exc=1 ;; esac
  done < "$EXC"
  dup=$(cut -d"$US" -f1-3 "$EXC" | sort | uniq -d | tr "$US" " ")
  [ -z "$dup" ] || { echo "FAIL  duplicate exceptions: $dup"; bad_exc=1; }
  [ "$bad_exc" = 0 ] || { echo "FAILED: fix $EXCEPTIONS"; exit 1; }
fi

# ------------------------------------------------------------ mutations measure ---
if [ "$MEASURE" = mutations ]; then
  # shellcheck source=lib/coverage-mutations.sh
  . "$(dirname "$0")/lib/coverage-mutations.sh"
  mutations_main; RC=$?
  echo "Summary:"; printf '  %s\n' "${TOTAL_LINE[@]}"
  if [ "$RC" = 2 ]; then echo "FAILED: the baseline or the measurement itself failed – mutation score is not reported (see above)."
  elif [ "$RC" = 1 ]; then echo "FAILED: add a test that fails for each SURVIVED mutant, or list it in $EXCEPTIONS with a reason (equivalent = the break changes nothing)."
  elif [ "$GATE" = 1 ]; then echo "PASSED: every mutant is killed or a listed exception."
  else echo "REPORT ONLY: survivors above do not fail the run (set COVERAGE_GATE=1 to make them fail)."; fi
  junit_close
  exit "$RC"
fi

# ------------------------------------------------------------- branches measure ---
if [ "$MEASURE" = branches ]; then
  # shellcheck source=lib/coverage-branches.sh
  . "$(dirname "$0")/lib/coverage-branches.sh"
  branches_main; RC=$?
  echo "Summary:"; printf '  %s\n' "${TOTAL_LINE[@]}"
  if [ "$RC" = 2 ]; then echo "FAILED: the self-check failed – branch coverage is not reported (see above)."
  elif [ "$RC" = 1 ]; then echo "FAILED: cover the blocks marked NOT COVERED / NOT REACHED with a test, or list them in $EXCEPTIONS with a reason."
  elif [ "$GATE" = 1 ]; then echo "PASSED: every side of every measured block is covered or a listed exception."
  else echo "REPORT ONLY: gaps above do not fail the run (set COVERAGE_GATE=1 to make them fail)."; fi
  junit_close
  exit "$RC"
fi

# ------------------------------------------------------------------ per chart ---
TOTAL_LINE=()
for chart in $CHARTS; do
  dir="charts/$chart"
  # 1. keys: declared leaves (values.yaml first, then keys only gke-values.yaml has) + undeclared refs
  flat "$dir/values.yaml" | awk -F'\t' '{print $1 "\t" $2 "\tdeclared"}' > "$TMP/keys.tsv"
  if [ -f "$dir/gke-values.yaml" ]; then
    flat "$dir/gke-values.yaml" | awk -F'\t' 'NR==FNR {seen[$1]=1; next} !($1 in seen) {print $1 "\t(absent)\tdeclared (gke-values.yaml only)"}' \
      "$TMP/keys.tsv" - >> "$TMP/keys.tsv"
  fi
  # every .Values.x.y a template reads, with the helper (define) it sits in ("-" = a template itself);
  # a .tpl helper runs from its define line to the next define. Helpers no template calls (directly or
  # through other helpers) are "unused": a key read only there has no effect on the output.
  awk '
    FNR == 1 { cur = "-"; tpl = (FILENAME ~ /\.tpl$/) }
    { line = $0
      if (tpl && match(line, /define[ \t]+"[^"]+"/)) { d = substr(line, RSTART, RLENGTH); sub(/^define[ \t]+"/, "", d); sub(/"$/, "", d); cur = d }
      rest = line
      while (match(rest, /(include|template)[ \t]+"[^"]+"/)) {
        c = substr(rest, RSTART, RLENGTH); sub(/^(include|template)[ \t]+"/, "", c); sub(/"$/, "", c)
        print "CALL\t" cur "\t" c; rest = substr(rest, RSTART + RLENGTH) }
      rest = line
      while (match(rest, /\.Values(\.[A-Za-z_][A-Za-z0-9_]*)+/)) {
        r = substr(rest, RSTART + 8, RLENGTH - 8); print "REF\t" cur "\t" r; rest = substr(rest, RSTART + RLENGTH) } }
  ' "$dir"/templates/* \
  | awk -F'\t' '
    $1 == "CALL" { calls[$2] = calls[$2] " " $3; next }
    { ref[++n] = $3; in_def[n] = $2 }
    END {
      used["-"] = 1; changed = 1
      while (changed) { changed = 0
        for (d in used) { m = split(calls[d], cs, " "); for (i = 1; i <= m; i++) if (!(cs[i] in used)) { used[cs[i]] = 1; changed = 1 } } }
      for (i = 1; i <= n; i++) print ref[i] "\t" in_def[i] "\t" ((in_def[i] in used) ? 1 : 0) }
  ' | sort -u > "$TMP/refs.tsv"      # ref <TAB> helper <TAB> 1 = live, 0 = only in an unused helper

  # undeclared: read by a template but not in values.yaml (only the top-most of a family is listed)
  cut -f1 "$TMP/refs.tsv" | sort -u \
    | awk -F'\t' 'NR==FNR {k[$1]=1; next}
        { r=$0; known=0
          for (x in k) if (x == r || index(x, r ".") == 1 || index(r, x ".") == 1) { known=1; break }
          if (known) next
          for (i in u) if (index(r, u[i] ".") == 1) next     # input is sorted: parents come first
          u[++nu]=r; print r "\t(absent)\tundeclared (read by a template, not in values.yaml)" }' "$TMP/keys.tsv" - \
    >> "$TMP/keys.tsv"

  # effect of each key: does a live template line read it (itself, a parent or a child)?
  awk -F'\t' -v OFS='\t' '
    FILENAME == ARGV[1] { r[++n] = $1; h[n] = $2; live[n] = $3; next }
    { k = $1; anylive = 0; dead = ""
      for (i = 1; i <= n; i++) if (r[i] == k || index(k, r[i] ".") == 1 || index(r[i], k ".") == 1) {
        if (live[i]) anylive = 1; else if (index(" " dead " ", " " h[i] " ") == 0) dead = dead (dead == "" ? "" : " ") h[i] }
      eff = anylive ? "-" : (dead != "" ? "no effect: read only by helper " dead ", which no template calls" : "no effect: no template reads it")
      print $1, $2, $3, eff }
  ' "$TMP/refs.tsv" "$TMP/keys.tsv" > "$TMP/keys2.tsv" && mv "$TMP/keys2.tsv" "$TMP/keys.tsv"

  # 2. what every active test sets: "path<TAB>json<TAB>file<TAB>test name<TAB>(via values file)"
  : > "$TMP/ovr.tsv"
  for tf in "$dir"/tests/*_test.yaml; do
    [ -f "$tf" ] || continue
    base=$(basename "$tf")
    # path is counted from the top of the test file, so cut it at the set: block ($b) before
    # applying the "stop at lists" rule (otherwise the 0 in tests.0.set hides every entry).
    # Outer ( (A), (B) ): in yq "," binds looser than "|", without them B would run on the whole file.
    if ! yq -r '(.set // {}) as $ss | (.values // []) as $sv | has("skip") as $sskip
           | (.tests // [])[] | select((has("skip") or $sskip) | not) | .it as $it
           | ( ( ($ss, (.set // {})) | (path | length) as $b | .. | (path | .[$b:]) as $p
               | select($p | length > 0) | select(($p | map(select(tag == "!!int")) | length) == 0)
               | select(tag != "!!map" or length == 0)
               | "S\t" + $it + "\t" + ($p | join(".")) + "\t" + (. | to_json(0)) ),
             ( ($sv + (.values // []))[] | "V\t" + $it + "\t" + . ) )' "$tf" > "$TMP/raw.tsv" 2> "$TMP/yq.err"; then
      echo "ERROR: cannot read $tf: $(head -1 "$TMP/yq.err")" >&2; exit 2
    fi
    while IFS=$'\t' read -r kind it a b; do
        if [ "$kind" = S ]; then printf '%s\t%s\t%s\t%s\t\n' "$a" "$b" "$base" "$it"
        else
          vf=$(realpath "$dir/tests/$a" 2>/dev/null || echo "$dir/tests/$a")   # busybox realpath: no -m
          cache="$TMP/flat.$(echo "$vf" | md5sum | cut -c1-12)"
          [ -f "$cache" ] || { [ -f "$vf" ] && flat "$vf" > "$cache" || : > "$cache"; }
          awk -F'\t' -v f="$base" -v it="$it" -v src="$(basename "$vf")" '{print $1 "\t" $2 "\t" f "\t" it "\t (via " src ")"}' "$cache"
        fi
    done < "$TMP/raw.tsv" >> "$TMP/ovr.tsv"
  done

  # 3. compare: first test that sets each key to a non-default value
  awk -F'\t' -v OFS='\t' '
    FILENAME == ARGV[1] { order[++n]=$1; def[$1]=$2; kind[$1]=$3; eff[$1]=$4; next }
    { p=$1; v=$2
      for (i=1; i<=n; i++) { k=order[i]; if (k in by) continue
        if ((p == k && v != def[k]) || index(p, k ".") == 1) by[k]=$3 ": \"" $4 "\"" $5 } }
    END { for (i=1; i<=n; i++) { k=order[i]; print k, def[k], kind[k], eff[k], (k in by ? by[k] : "-") } }   # "-" = none: bash read merges empty tab fields
  ' "$TMP/keys.tsv" "$TMP/ovr.tsv" > "$TMP/result.tsv"

  # 4. report
  echo "== $chart: values-key coverage (does a test change every setting?)"
  nk=0; ncov=0; nexc=0; nmiss=0; nstale=0; nnoeff=0
  while IFS=$'\t' read -r key def kind eff by; do
    [ "$eff" = - ] && eff=""; [ "$by" = - ] && by=""
    nk=$((nk + 1))
    exc=$(awk -F"$US" -v c="$chart" -v k="$key" '$1=="keys" && $2==c && $3==k {print $4 ": " $5; exit}' "$EXC")
    note=""; [ "$kind" = declared ] || note="  [$kind]"
    [ -z "$eff" ] || note="$note  [$eff]"
    if [ -n "$by" ]; then
      ncov=$((ncov + 1))
      [ "$VERBOSE" = 1 ] && echo "  covered      $key  <- $by"
      if [ -n "$eff" ]; then
        nnoeff=$((nnoeff + 1))
        echo "  NO EFFECT    $key – set by $by, but [$eff]"
        echo "               keep a test that checks the output is unchanged, and ask the chart owners (intent question)"
      fi
      if [ -n "$exc" ]; then
        nstale=$((nstale + 1))
        echo "  STALE        $key – listed as exception ($exc) but covered now by $by"
        echo "               fix: remove it from $EXCEPTIONS"
        [ "$GATE" = 1 ] && junit_fail "coverage.keys.$chart" "$key" "stale exception: covered now" "remove it from $EXCEPTIONS" \
                        || junit_pass "coverage.keys.$chart" "$key"
      else
        junit_pass "coverage.keys.$chart" "$key"
      fi
    elif [ -n "$exc" ]; then
      nexc=$((nexc + 1))
      echo "  EXCEPTION    $key – $exc"
      junit_skip "coverage.keys.$chart" "$key" "EXCEPTION $exc"
    else
      nmiss=$((nmiss + 1))
      echo "  NOT COVERED  $key (default: $def)$note"
      echo "               no active test sets it to another value. Repro: grep -rn '$key' $dir/tests ci/values-profiles/$chart"
      [ -z "$eff" ] || echo "               setting it changes nothing today: cover it with a negative test (set it -> output unchanged) and ask the chart owners"
      msg="NOT COVERED: no active test sets $key to a value other than its default ($def)$note"
      if [ "$GATE" = 1 ]; then junit_fail "coverage.keys.$chart" "$key" "$msg"
      else junit_skip "coverage.keys.$chart" "$key" "$msg (report only)"; fi
    fi
  done < "$TMP/result.tsv"
  # exceptions naming keys that do not exist
  while IFS="$US" read -r m c item cat reason; do
    [ "$m" = keys ] && [ "$c" = "$chart" ] || continue
    if ! awk -F'\t' -v k="$item" '$1 == k {f=1} END {exit !f}' "$TMP/result.tsv"; then   # not grep -q in a pipe: SIGPIPE + pipefail
      nstale=$((nstale + 1))
      echo "  STALE        $item – listed as exception but $chart has no such key"
      echo "               fix: remove it from $EXCEPTIONS (or fix the spelling)"
      [ "$GATE" = 1 ] && junit_fail "coverage.keys.$chart" "$item" "stale exception: no such key" "remove it from $EXCEPTIONS"
    fi
  done < "$EXC"
  need=$((nk - nexc))
  pct=$(awk -v a="$ncov" -v b="$need" 'BEGIN { printf "%.1f", (b > 0 ? 100 * a / b : 100) }')
  line="$chart keys: $ncov/$need covered ($pct%) – $nk keys, $nexc exceptions, $nmiss not covered, $nstale stale, $nnoeff covered with no effect"
  echo "$line"; echo
  TOTAL_LINE+=("$line")
  if [ "$GATE" = 1 ] && [ $((nmiss + nstale)) -gt 0 ]; then RC=1; fi
done

echo "Summary:"; printf '  %s\n' "${TOTAL_LINE[@]}"
if [ "$RC" = 0 ]; then
  if [ "$GATE" = 1 ]; then echo "PASSED: every key is covered or a listed exception."
  else echo "REPORT ONLY: gaps above do not fail the run (set COVERAGE_GATE=1 to make them fail)."; fi
else
  echo "FAILED: cover the keys marked NOT COVERED with a test, or list them in $EXCEPTIONS with a reason."
fi
junit_close
exit "$RC"
