# shellcheck shell=bash
# =============================================================================
# coverage-mutations.sh – D5b step 3, sourced by check-coverage.sh: measure "mutations".
#
# Question: when the chart is broken on purpose, does a unit test notice? One break ("mutant") at a time
# – a condition forced true/false, eq<->ne, a default/quote/trim removed, a loop emptied, a plain line
# deleted or its value changed ... (full list: lib/mutate.awk). KILLED = at least one test fails.
# SURVIVED = every test still passes: no test protects that piece of the chart.
#
# How (nothing in charts/ is changed – all work happens in temporary copies):
#   1. List every mutant of every template (mutate.awk). Code in helpers no template calls is skipped
#      (it never runs – branch coverage reports it as NOT REACHED).
#   2. BASELINE – the measurement is only trusted when the unchanged copy passes every test and renders
#      with default values; else exit 2 (no numbers).
#   3. MUTATION_JOBS workers (default: CPU count), each with its own copy (the baseline runs in every copy
#      with the same command). Per mutant: apply it (refused when the file does not hold the listed text),
#      run every unit test, put the file back. (helm-unittest -q/--failfast is not used: v1.2.1 reports a
#      false failure with it on an UNCHANGED chart, which made every mutant look killed.)
#        test fails     -> helm template with default values fails too? INVALID (chart does not even
#                          render – every test fails, proves nothing, NOT scored) : KILLED
#        all tests pass -> run them once more, whole chart in one call: still passing = SURVIVED, else FLAKY
#                          (error, no numbers)
#        too slow       -> TIMEOUT (MUTATION_TIMEOUT seconds, default 120; not scored, listed)
#   4. Mutants every unit test misses: render every values profile with the mutant and compare with the
#      unchanged chart's render (what the snapshot check does on every run):
#        the YAML of a profile changes ("snapshot-only")      -> KILLED by the snapshot check
#        only the text/formatting changes ("same-yaml")       -> KILLED by the snapshot check (it compares text)
#        no profile output changes ("unseen")                 -> SURVIVED: nothing in the pipeline notices it
#      (D5b step 4, agreed 2026-12-07: the snapshot check fails the run on any output change, so a break it
#      shows IS caught; copying the snapshots into "golden" unit tests would only add a second copy to update.)
# Score = KILLED (unit tests + snapshot check) / (KILLED + SURVIVED), exceptions (equivalent mutants etc.) not counted.
# Exception item: "<file>: <line text> [<kind> <original> -> <replacement>]" (survives line shifts). The same line
# text on several lines = one item for all of them: STALE only when every one of those breaks is killed.
# Env: MUTATION_JOBS, MUTATION_TIMEOUT, MUTATION_ONLY="<file>:<line> ..." (only mutants on those lines –
#      to reproduce one survivor quickly).
#      MUTATION_BASE=<git ref>: only breaks on template lines changed vs that ref (Jenkins MUTATION=changed);
#      nothing changed = "nothing to measure", exit 0. Not together with MUTATION_ONLY.
# =============================================================================

# big fixed-content files: mutated per object (delete a document, change its kind, rename it), not line by
# line (agreed design B: 19 compliance rules = 490 lines of Rego, the Gatekeeper CRD = 315 lines of schema).
# Named gap: a change INSIDE one rule or the schema is seen by the snapshots only where a profile renders it.
MUT_BLOBS="compliance_rule_default_config.yaml templates.gatekeeper.sh_constrainttemplate.yaml"

# dead helpers = defined but not reachable from a template (same rule as branch coverage)
_mut_dead_helpers() {   # $1 = chart dir, $2 = work dir
  local f lib; lib=$(dirname "${BASH_SOURCE[0]}")
  : > "$2/calls.tsv"; : > "$2/pass1.tsv"
  for f in "$1"/templates/*; do
    awk -v file="$(basename "$f")" -v first=1 -v mode=list -v table="$2/pass1.tsv" -v calls="$2/calls.tsv" \
      -f "$lib/branch-instrument.awk" "$f" || return 2
  done
  awk -F'\t' '
    FILENAME == ARGV[1] { calls[$1] = calls[$1] " " $2; next }
    { def[$0] = 1 }
    END { live["-"] = 1; changed = 1
          while (changed) { changed = 0
            for (h in live) { n = split(calls[h], c, " "); for (i = 1; i <= n; i++) if (!(c[i] in live)) { live[c[i]] = 1; changed = 1 } } }
          for (d in def) if (!(d in live)) print d }' "$2/calls.tsv" \
    <(cat "$1"/templates/* | grep -o 'define[[:space:]]*"[^"]*"' | sed 's/^define[[:space:]]*"//; s/"$//' | sort -u) | sort
}

# one worker: run the mutants in $W/todo.<n>, write results to $W/res.<n>
_mut_worker() {   # $1 = worker number
  local n=$1 lib; lib=$(dirname "${BASH_SOURCE[0]}")
  local C="$W/w$n/charts" id file ln off len kind helper repl orig ctx tf rc out first last=""
  while IFS=$'\t' read -r id file ln _ off len kind helper repl orig ctx; do
    [ "$repl" = - ] && repl=""
    tf="$C/$chart/templates/$file"
    if ! MUT_REPL="$repl" MUT_ORIG="$orig" awk -v file="$file" -v mode=apply -v off="$off" -v len="$len" \
          -f "$lib/mutate.awk" "$W/orig/$file" > "$tf.new" 2> "$W/w$n.err"; then
      printf '%s\tHARNESS\t%s\n' "$id" "$(head -1 "$W/w$n.err")" >> "$W/res.$n"; cp "$W/orig/$file" "$tf"; continue
    fi
    if cmp -s "$tf.new" "$W/orig/$file"; then printf '%s\tHARNESS\tmutant changed nothing\n' "$id" >> "$W/res.$n"; continue; fi
    mv "$tf.new" "$tf"
    out="$W/w$n.out"; rc=0
    _mut_tests "$C" "$out" "$(_mut_order "$file" "$last")" || rc=$?
    [ -n "$MUT_KILLER" ] && [ "$rc" = 1 ] && last=$MUT_KILLER
    if [ "$rc" = 143 ] || [ "$rc" = 124 ]; then printf '%s\tTIMEOUT\t-\n' "$id" >> "$W/res.$n"
    elif [ "$rc" != 0 ]; then
      if (cd "$C" && helm template "$chart" > /dev/null 2>&1); then
        first=$(awk '/^ FAIL / {s = $0; sub(/^ FAIL +/, "", s); sub(/\t.*/, "", s)} /^\t- / && s != "" {t = $0; sub(/^\t- /, "", t); print s ": " t; exit}' "$out"); printf '%s\tKILLED\t%s\n' "$id" "${first:--}" >> "$W/res.$n"
      else printf '%s\tINVALID\t-\n' "$id" >> "$W/res.$n"; fi
    else
      # confirm with the other way of running: the whole chart in one helm unittest call (a survivor must
      # pass both ways), then ask the snapshots
      if ! (cd "$C" && timeout "$TIMEOUT" helm unittest "$chart") > "$out" 2>&1; then printf '%s\tFLAKY\tpassed once, failed when run again\n' "$id" >> "$W/res.$n"
      else printf '%s\tSURVIVED\t%s\n' "$id" "$(_mut_snap_kind "$W/w$n")" >> "$W/res.$n"; fi
    fi
    cp "$W/orig/$file" "$tf"
  done < "$W/todo.$n"
}
# the ONE way the tests are run – baseline and every mutant use it: one suite at a time, in the order given
# ($3, space-separated; default all), stop at the first suite that fails (KILLED needs only one). The output
# of the failing suite is left in $2; MUT_KILLER = that suite. Exit: 0 all pass, 1 a suite failed, 124/143
# timeout. (helm-unittest -q/--failfast is NOT used: v1.2.1 reports a false failure with it on an
# UNCHANGED chart – name_override_test.yaml – which made every mutant look killed.)
_mut_tests() {
  local s rc; MUT_KILLER=""
  for s in ${3:-$SUITES}; do
    rc=0; (cd "$1" && timeout "$TIMEOUT" helm unittest -f "tests/$s" "$chart") > "$2" 2>&1 || rc=$?
    if [ "$rc" != 0 ]; then MUT_KILLER=$s; return "$rc"; fi
  done
  return 0
}
# suite order for a mutant in file $1: the suite that killed the last mutant, suites naming the file, the rest
_mut_order() {
  local s first
  # shellcheck disable=SC2046  # one file name per suite (names have no spaces)
  first=$(grep -lF "$1" $(printf "$W/suites/%s " $SUITES) 2>/dev/null | sed "s|.*/||" | tr "\n" " ")
  for s in $2 $first $SUITES; do echo "$s"; done | awk "!seen[\$0]++" | tr "\n" " "
}
# what the snapshots would say about a survivor (render every values profile with the mutant):
#   snapshot-only = the YAML of a profile changes (or a profile no longer renders): the snapshot check sees it
#   same-yaml     = only text/formatting changes, the parsed YAML is identical in every profile (probably an
#                   equivalent mutant – review it, then list it as an exception)
#   unseen        = no profile output changes at all
_mut_snap_kind() {   # $1 = worker dir
  local f a b snap="$W/basesnap/$chart" text=0   # the UNCHANGED chart's render, not the saved snapshots: on a
  # chart-branch run the branch itself already changed the output, so every break would look "snapshot-only"
  (cd "$1" && rm -rf snap && RENDER_CHARTS="$chart" "$ROOT/ci/scripts/render-profiles.sh" "$1/snap" > /dev/null 2>&1) || { echo snapshot-only; return; }
  for f in "$1/snap/$chart"/*.yaml; do
    diff -q "$f" "$snap/$(basename "$f")" > /dev/null 2>&1 && continue
    text=1
    a=$(yq -o json -I0 . "$f" 2>/dev/null) || a="unparsable mutant output"
    b=$(yq -o json -I0 . "$snap/$(basename "$f")" 2>/dev/null) || b="unparsable snapshot"
    [ "$a" = "$b" ] || { echo snapshot-only; return; }
  done
  [ "$text" = 1 ] && echo same-yaml || echo unseen
}

# MUTATION_BASE=<git ref>: only breaks on template lines the working tree changed compared with that ref (Jenkins:
# the main the chart branch was merged with). Added / changed lines of the new file count; a break counts when ANY
# of the lines it spans changed (a whole compliance rule, a multi-line condition). Removed lines cannot be broken.
# Writes $W/sel.tsv (may be empty) and prints what changed.
_mut_changed() {   # $1 = chart dir
  local g=(git -c safe.directory="$ROOT")
  if ! "${g[@]}" rev-parse --verify -q "$MUTATION_BASE^{commit}" > /dev/null 2>&1; then
    echo "ERROR: MUTATION_BASE '$MUTATION_BASE' is not a commit in this repo (Jenkins: is CHART_BRANCH set and the Chart branch stage run?)" >&2
    return 1
  fi
  "${g[@]}" diff -U0 --no-color --no-renames "$MUTATION_BASE" -- "$1/templates" > "$W/changed.diff" \
    || { echo "ERROR: git diff against $MUTATION_BASE failed" >&2; return 1; }
  awk '
    /^\+\+\+ / { f = ($2 == "/dev/null") ? "" : $2; sub(/^.*\//, "", f); next }
    /^@@ / { split($3, a, ","); s = substr(a[1], 2) + 0; n = (2 in a) ? a[2] + 0 : 1
             for (j = s; j < s + n; j++) if (f != "") print f "\t" j
             split($2, b, ","); o = (2 in b) ? b[2] + 0 : 1; if (o > n) removed += o - n }   # lines really gone (a changed line is not "removed")
    END { print removed + 0 > "/dev/stderr" }' "$W/changed.diff" > "$W/changed.tsv" 2> "$W/removed.n"
  # git diff does not show files git does not track yet – a NEW template of the chart branch (use-chart-branch.sh
  # copies it into the workspace) would be missed: every line of such a file is new. (--others without
  # --exclude-standard: an ignore rule must not hide a template either.)
  local nf
  while IFS= read -r nf; do
    [ -f "$nf" ] && awk -v f="$(basename "$nf")" '{print f "\t" NR}' "$nf" >> "$W/changed.tsv"
  done < <("${g[@]}" ls-files --others -- "$1/templates")
  awk -F'\t' '
    function unesc(t,   r, i, c) { r = ""; for (i = 1; i <= length(t); i++) { c = substr(t, i, 1)
        if (c == "\\" && i < length(t)) { i++; c = substr(t, i, 1); r = r (c == "n" ? "\n" : c) } else r = r c } return r }
    FILENAME == ARGV[1] { ch[$1 ":" $2] = 1; next }
    { o = unesc($10); n = gsub(/\n/, "\n", o); if (o ~ /\n$/) n--          # lines the break spans: $3 .. $3+n
      for (j = $3; j <= $3 + n; j++) if (($2 ":" j) in ch) { print; next } }' "$W/changed.tsv" "$W/mutants.tsv" > "$W/sel.tsv"
  echo "changed vs $MUTATION_BASE: $(wc -l < "$W/changed.tsv") template lines added/changed in $(cut -f1 "$W/changed.tsv" | sort -u | wc -l) files ($(cat "$W/removed.n") removed – nothing to break there); $(wc -l < "$W/sel.tsv") breaks on them"
}

mutations_chart() {   # $1 = chart; writes $W/result.tsv
  chart=$1; W="$TMP/mu.$1"; ROOT=$PWD
  local dir="charts/$chart" lib f n; lib=$(dirname "${BASH_SOURCE[0]}")
  rm -rf "$W"; mkdir -p "$W/orig"
  cp "$dir"/templates/* "$W/orig/"
  local dead; dead=$(_mut_dead_helpers "$dir" "$W" | tr '\n' ' ') || { echo "ERROR: cannot read the templates of $chart" >&2; return 2; }
  # 1. list
  : > "$W/all.tsv"
  for f in "$dir"/templates/*; do
    local blob=0; case " $MUT_BLOBS " in *" $(basename "$f") "*) blob=1 ;; esac
    awk -v file="$(basename "$f")" -v mode=list -v dead="$dead" -v blob="$blob" -f "$lib/mutate.awk" "$f" >> "$W/all.tsv" \
      || { echo "ERROR: cannot list the mutants of $f (see above)" >&2; return 2; }
  done
  awk -F'\t' -v OFS='\t' '{print NR, $0}' "$W/all.tsv" > "$W/mutants.tsv"
  if [ -n "${MUTATION_ONLY:-}" ]; then
    awk -F'\t' -v only=" $MUTATION_ONLY " 'index(only, " " $2 ":" $3 " ") > 0' "$W/mutants.tsv" > "$W/sel.tsv"
  elif [ -n "${MUTATION_BASE:-}" ]; then
    _mut_changed "$dir" || return 2
    [ -s "$W/sel.tsv" ] || return 3            # nothing changed (or no break on a changed line): no run, no score
  else cp "$W/mutants.tsv" "$W/sel.tsv"; fi
  local total; total=$(wc -l < "$W/sel.tsv")
  mkdir -p "$W/suites"; cp "$dir"/tests/*_test.yaml "$W/suites/" 2>/dev/null
  SUITES=$(cd "$W/suites" && ls 2>/dev/null | tr "\n" " ")
  [ -n "$SUITES" ] || { echo "ERROR: $dir/tests has no *_test.yaml – nothing could kill a mutant" >&2; return 2; }
  # 2. workers + baseline
  local jobs=${MUTATION_JOBS:-$(nproc)}; [ "$jobs" -gt "$total" ] && jobs=$total; [ "$jobs" -ge 1 ] || jobs=1
  for n in $(seq 1 "$jobs"); do
    mkdir -p "$W/w$n/charts"; ln -s "$ROOT/ci" "$W/w$n/ci"; cp -r "$dir" "$W/w$n/charts/"
  done
  # every worker copy, with the exact command the mutants use
  for n in $(seq 1 "$jobs"); do ( _mut_tests "$W/w$n/charts" "$W/baseline.$n.out" || echo "$n" > "$W/baseline.$n.fail" ) & done; wait
  if ls "$W"/baseline.*.fail > /dev/null 2>&1; then
    echo "BASELINE FAIL  $chart: the unit tests fail on the UNCHANGED chart – fix them first (see $(ls "$W"/baseline.*.fail | head -1 | sed 's/fail$/out/'))"; KEEP_TMP=1; return 2
  fi
  if ! (cd "$W/w1/charts" && helm template "$chart" > /dev/null 2> "$W/baseline.err"); then
    echo "BASELINE FAIL  $chart: helm template with default values fails on the UNCHANGED chart: $(head -1 "$W/baseline.err")"; KEEP_TMP=1; return 2
  fi
  # every profile of the unchanged copy: what each surviving break is compared with
  if ! (cd "$W/w1" && RENDER_CHARTS="$chart" "$ROOT/ci/scripts/render-profiles.sh" "$W/basesnap" > "$W/basesnap.err" 2>&1); then
    echo "BASELINE FAIL  $chart: the values profiles do not render on the UNCHANGED chart: $(grep -m1 -i error "$W/basesnap.err")"; KEEP_TMP=1; return 2
  fi
  echo "baseline ok: every test passes and the chart renders on the unchanged copy; $total mutants, $jobs workers"
  for f in $MUT_BLOBS; do [ -f "$dir/templates/$f" ] && echo "per object only (not line by line): $f"; done
  # 3. run (mutant i goes to worker (i-1) % jobs + 1)
  for n in $(seq 1 "$jobs"); do awk -v n="$n" -v j="$jobs" '(NR - 1) % j + 1 == n' "$W/sel.tsv" > "$W/todo.$n"; : > "$W/res.$n"; done
  local t0=$SECONDS
  for n in $(seq 1 "$jobs"); do _mut_worker "$n" & done
  wait
  echo "ran $total mutants in $((SECONDS - t0))s"
  cat "$W"/res.* | sort -n > "$W/res.tsv"
  if [ "$(wc -l < "$W/res.tsv")" != "$total" ]; then
    echo "ERROR: $total mutants, but $(wc -l < "$W/res.tsv") results – a worker stopped early (work dir kept: $W)" >&2; KEEP_TMP=1; return 2
  fi
  # result: mutant columns + status + detail
  awk -F'\t' -v OFS='\t' 'NR == FNR {st[$1] = $2; dt[$1] = $3; next} {print $0, st[$1], dt[$1]}' "$W/res.tsv" "$W/sel.tsv" > "$W/result.tsv"
  if awk -F'\t' '$12 == "HARNESS" || $12 == "FLAKY" {f=1} END {exit !f}' "$W/result.tsv"; then
    echo "ERROR: the measurement itself went wrong for some mutants – no numbers reported:"
    awk -F'\t' '$12 == "HARNESS" || $12 == "FLAKY" {print "  " $12 "  " $2 ":" $3 " " $7 ": " $13}' "$W/result.tsv" | head -10
    # shellcheck disable=SC2034  # read by the caller's EXIT trap
    KEEP_TMP=1; return 2
  fi
}

mutations_main() {
  local chart RC_M=0 lines=() line
  TIMEOUT=${MUTATION_TIMEOUT:-120}
  if [ -n "${MUTATION_ONLY:-}" ] && [ -n "${MUTATION_BASE:-}" ]; then
    echo "ERROR: set MUTATION_ONLY or MUTATION_BASE, not both" >&2; TOTAL_LINE=("mutations: NOT MEASURED (MUTATION_ONLY and MUTATION_BASE both set)"); return 2
  fi
  for chart in $CHARTS; do
    echo "== $chart: mutation testing (does a test fail when the chart is broken on purpose?)"
    mutations_chart "$chart"; local rc=$?
    if [ "$rc" = 3 ]; then
      line="$chart mutations: nothing to measure – no break on a line changed vs $MUTATION_BASE"; echo "$line"; echo; lines+=("$line")
      junit_pass "coverage.mutations.$chart" "nothing to measure (no break on a line changed vs $MUTATION_BASE)"; continue
    fi
    if [ "$rc" != 0 ]; then
      RC_M=2; line="$chart mutations: NOT MEASURED (see the error above)"; echo "$line"; lines+=("$line")
      junit_fail "coverage.mutations.$chart" "measurement" "NOT MEASURED: the baseline or the measurement itself failed – no score (see the stage log)"; continue
    fi
    local W="$TMP/mu.$chart" nk=0 ns=0 nks=0 nso=0 nsy=0 ni=0 nt=0 nexc=0 nstale=0
    local id file ln off len kind helper repl orig ctx status detail item exc change
    # JUnit: one test case per template file. Per file: counts and the first problems in words.
    local -A fseen=() fk=() fbad=() fexc=() finv=() fmsg=(); local files=() f
    # an exception item names a line by its TEXT, so it can name several breaks (the same line text on several
    # lines): it is STALE only when every break it names is killed – kexc = item -> first killed file:line
    local -A kexc=() sexc=()
    _mut_seen() { [ -n "${fseen[$1]:-}" ] || { fseen[$1]=1; files+=("$1"); }; }
    _mut_bad() {   # _mut_bad <file> <problem text>: one more problem in this file (survivor, timeout, stale)
      _mut_seen "$1"; fbad[$1]=$(( ${fbad[$1]:-0} + 1 ))
      [ "${fbad[$1]}" -le 5 ] && fmsg[$1]+="${fmsg[$1]:+; }$2"
      return 0
    }
    while IFS=$'\t' read -r id file ln _ off len kind helper repl orig ctx status detail; do
      [ "$repl" = - ] && repl=""; [ "$helper" = - ] && helper=""
      # what changed, in words (a deleted line is shown by its text)
      if [ "$kind" = line-delete ]; then change="line deleted"; item="$file: $ctx [line-delete]"
      else change="$orig -> ${repl:-(removed)}"; item="$file: $ctx [$kind $orig -> $repl]"; fi
      exc=$(awk -F"$US" -v c="$chart" -v k="$item" '$1=="mutations" && $2==c && $3==k {print $4 ": " $5; exit}' "$EXC")
      _mut_seen "$file"
      # a break the snapshot check shows (profile YAML or text changes) is caught: KILLED by the snapshot check
      if [ "$status" = SURVIVED ] && { [ "$detail" = snapshot-only ] || [ "$detail" = same-yaml ]; }; then
        status=KILLED; nks=$((nks + 1)); [ "$detail" = snapshot-only ] && nso=$((nso + 1)) || nsy=$((nsy + 1))
        detail="snapshot check ($([ "$detail" = snapshot-only ] && echo "profile YAML changes" || echo "only text/formatting changes"))"
      fi
      case $status in
        KILLED)
          nk=$((nk + 1)); fk[$file]=$(( ${fk[$file]:-0} + 1 )); [ "$VERBOSE" = 1 ] && echo "  killed       $file:$ln $kind: $change  <- $detail"
          if [ -n "$exc" ] && [ -z "${kexc[$item]:-}" ]; then kexc[$item]="$file:$ln:$exc"; fi ;;
        SURVIVED)
          if [ -n "$exc" ]; then sexc[$item]=1; nexc=$((nexc + 1)); fexc[$file]=$(( ${fexc[$file]:-0} + 1 )); echo "  EXCEPTION    $file:$ln $item – $exc"; continue; fi
          _mut_bad "$file" "line $ln $kind: $change${ctx:+ [$ctx]} ($detail)"
          ns=$((ns + 1))
          echo "  SURVIVED     $file:$ln${helper:+ (helper $helper)}  $kind: $change"
          echo "               in: $ctx"
          echo "               every unit test still passes and no profile output changes – nothing notices this break"
          echo "               Repro: MUTATION_ONLY=$file:$ln ci/scripts/check-coverage.sh mutations $chart" ;;
        INVALID) ni=$((ni + 1)); finv[$file]=$(( ${finv[$file]:-0} + 1 )); [ "$VERBOSE" = 1 ] && echo "  invalid      $file:$ln $kind: $change (chart does not render with default values)" ;;
        TIMEOUT) nt=$((nt + 1)); _mut_bad "$file" "line $ln $kind: $change (TIMEOUT)"; echo "  TIMEOUT      $file:$ln $kind: $change (a test suite ran over ${TIMEOUT}s)" ;;
      esac
    done < "$W/result.tsv"
    local it2 kf kl ke
    for it2 in "${!kexc[@]}"; do
      [ -n "${sexc[$it2]:-}" ] && continue
      kf=${kexc[$it2]%%:*}; kl=${kexc[$it2]#*:}; ke=${kl#*:}; kl=${kl%%:*}
      nstale=$((nstale + 1)); echo "  STALE        $it2 – listed as exception ($ke) but killed now"; _mut_bad "$kf" "line $kl stale exception (killed now)"
    done
    # exceptions naming no mutant at all (typo, or the line is gone) – only when every mutant was run
    if [ -z "${MUTATION_ONLY:-}" ] && [ -z "${MUTATION_BASE:-}" ]; then
      local m c it
      while IFS="$US" read -r m c it _ _; do
        [ "$m" = mutations ] && [ "$c" = "$chart" ] || continue
        if ! awk -F"\t" -v k="$it" '{ r = ($9 == "-" ? "" : $9); i = ($7 == "line-delete") ? $2 ": " $11 " [line-delete]" : $2 ": " $11 " [" $7 " " $10 " -> " r "]"; if (i == k) f = 1 } END { exit !f }' "$W/result.tsv"; then
          nstale=$((nstale + 1)); echo "  STALE        $it – listed as exception but there is no such mutant (fix the text, or remove it from $EXCEPTIONS)"
          _mut_bad "${it%%:*}" "stale exception (no such mutant): $it"
        fi
      done < "$EXC"
    fi
    local need=$((nk + ns)) pct
    pct=$(awk -v a="$nk" -v b="$need" 'BEGIN { printf "%.1f", (b > 0 ? 100 * a / b : 100) }')
    line="$chart mutations: $nk/$need killed ($pct%) – $(wc -l < "$W/result.tsv") mutants, $((nk - nks)) by a unit test, $nks by the snapshot check only ($nso YAML, $nsy formatting), $ns survived, $nexc exceptions, $nstale stale, $ni invalid (not scored), $nt timeout"
    echo "$line"; echo; lines+=("$line")
    for f in "${files[@]}"; do
      local counts="${fk[$f]:-0} killed, ${fbad[$f]:-0} to fix (survived/timeout/stale), ${fexc[$f]:-0} exceptions, ${finv[$f]:-0} invalid"
      if [ "${fbad[$f]:-0}" = 0 ]; then junit_pass "coverage.mutations.$chart" "$f"
      else
        local msg="$counts – ${fmsg[$f]}"; [ "${fbad[$f]}" -gt 5 ] && msg+="; ... $((fbad[$f] - 5)) more in the stage log"
        if [ "$GATE" = 1 ]; then junit_fail "coverage.mutations.$chart" "$f" "$msg"
        else junit_skip "coverage.mutations.$chart" "$f" "$msg (report only)"; fi
      fi
    done
    if [ "$GATE" = 1 ] && [ $((ns + nt + nstale)) -gt 0 ] && [ "$RC_M" = 0 ]; then RC_M=1; fi
  done
  # shellcheck disable=SC2034  # printed by the caller (check-coverage.sh)
  TOTAL_LINE=("${lines[@]}")
  return "$RC_M"
}
