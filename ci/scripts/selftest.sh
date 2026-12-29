#!/usr/bin/env bash
# =============================================================================
# selftest.sh – runs the framework's own self-tests (ci/scripts/tests/*_test.sh) and planted-bug suites
# (*_breaks.sh) and gives ONE verdict. Review item H1 (job Helm-selftest, ci/jenkins/selftest.Jenkinsfile).
#
#   selftest.sh run  <quick|full>   run the files of that tier; exit 0 GREEN, 1 RED, 2 could not run
#   selftest.sh plan <quick|full>   only print which files the tier runs and why (nothing is run)
#   selftest.sh syntax              bash -n on every shell script of ci/ (exit 0 / 1)
#
# Tiers
#   quick (every push): every *_test.sh except the SLOW ones; a slow one still runs when something it uses changed
#         since BASE_REF (its script, its test/breaks files, a script either of them names, ci/scripts/lib/, the
#         fakes / fixtures, charts/, ci/cluster*/, Jenkinsfile, ci/jenkins/). No BASE_REF or an unknown one -> the
#         slow ones run too (never silently less). No breaks.
#   full  (nightly): every *_test.sh and every *_breaks.sh.
#
# Each file runs on its OWN copy of the repo (it cannot disturb the others or the workspace), at most JOBS at a time,
# in its own process group (a timeout kills everything it started). Verdict per file – GREEN only when ALL hold:
#   it finished in time (TEST_TIMEOUT / BREAKS_TIMEOUT) · it printed its summary line ("N passed, M failed" /
#   "N caught, M missed") · N > 0 · M = 0 and no FAIL / MISSED / ERROR line · exit code 0 · the number of PASS / CAUGHT
#   lines equals N (a summary that does not match its own lines is not trusted). A *_breaks.sh without its *_test.sh
#   is RED. There is no retry: a flaky test stays red, with its repro command.
#
# Output in $RESULTS_DIR/selftest/: <file>.log (full output), summary.txt (one line per file + repro), junit.xml
# (one row per test / break, class selftest.<file>; a file that did not run completely gets a red row
# "<file>: ran completely"). The Slack message is made from summary.txt by selftest-message.sh (the job calls it).
# Last line: "SELFTEST: GREEN – …" or "SELFTEST: RED – …".
#
# Long files run in PARTS at the same time (SPLIT, "<file>:<parts>"; lib/parts.sh), each part with the file's time limit.
# Afterwards the parts are joined to ONE log and ONE row per file. Fail closed: a part without result, a file that ignores
# PART, or parts that do not add up to every test of the file = RED.
#
# Shellcheck row (H1 gate): when SHELLCHECK_RC is set, the job has run shellcheck (SHELLCHECK_IMAGE, -S warning -f gcc)
# on the scripts listed in SHELLCHECK_FILES (default $RESULTS_DIR/shellcheck/files.txt), output in SHELLCHECK_OUT
# (default $RESULTS_DIR/shellcheck/out.txt). selftest.sh adds one row "shellcheck", in every tier and with ONLY too.
# Fail closed – GREEN only when: the exit code is 0, the output is empty, and the list is exactly the repo's tracked
# ci/*.sh files (not empty). Exit 1 with findings = RED with the findings; anything else (exit 0 with output, exit 1
# with no readable finding, exit 2-4 / other, a code that is not a number, a missing file, a list that differs) = RED
# "not trusted". SHELLCHECK_RC not set (a run by hand) = no row.
#
# Env: JOBS (1-8, default 3) · ONLY (part of a file name: run only matching files, any tier) · BASE_REF (git ref of
# the last tested commit, quick tier) · TEST_TIMEOUT (s, default 1800) · BREAKS_TIMEOUT (s, default 5400) ·
# SPLIT (see above; empty = no parts) · SLOW (default "fresh-install cluster-scenarios pr-checks cluster-features upgrade-matrix") · SELFTEST_DIR (default ci/scripts/tests) ·
# RESULTS_DIR (default ci-results) · TOOL_IMAGE (only for the repro lines).
# Run from the repo root. Needs bash, git, tar, setsid (all in the CI tool image).
# =============================================================================
set -uo pipefail
SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
REPO=$(pwd)
DIR=${SELFTEST_DIR:-ci/scripts/tests}
RD=${RESULTS_DIR:-ci-results}
OUT=$RD/selftest
JOBS=${JOBS:-3}
SLOW=${SLOW:-fresh-install cluster-scenarios pr-checks cluster-features upgrade-matrix}
SPLIT=${SPLIT-pr-checks_test:4 fresh-install_breaks:6 cluster-scenarios_breaks:4 pr-watch_breaks:3}
TEST_TIMEOUT=${TEST_TIMEOUT:-1800}
BREAKS_TIMEOUT=${BREAKS_TIMEOUT:-5400}
IMAGE=${TOOL_IMAGE:-bparekhuptycs/kspm:helm-ci-tools-1.1}
# the shellcheck image of the H1 gate – pinned by digest (a re-pushed tag cannot change the result); the job uses the same
SC_IMAGE=${SHELLCHECK_IMAGE:-koalaman/shellcheck:v0.10.0@sha256:2097951f02e735b613f4a34de20c40f937a6c8f18ecb170612c88c34517221fb}
SC_OUT=${SHELLCHECK_OUT:-$RD/shellcheck/out.txt}
SC_FILES=${SHELLCHECK_FILES:-$RD/shellcheck/files.txt}
SHARED='^(ci/scripts/lib/|ci/scripts/tests/fake-|ci/scripts/tests/fixtures/|charts/|ci/cluster/|ci/cluster-cases/|Jenkinsfile$|ci/jenkins/)'

usage() { sed -n '4,8p' "$SELF" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die()   { echo "ERROR: $*" >&2; exit 2; }

repro() {  # repro <file name>
  echo "docker run --rm -u \$(id -u):\$(id -g) -e HOME=/tmp -v \$PWD:/workspace -w /workspace $IMAGE $DIR/$1"
}

sc_repro() {
  echo "docker run --rm --network=none -v \$PWD:/workspace:ro -w /workspace $SC_IMAGE -S warning -f gcc \$(git ls-files 'ci/*.sh')"
}

# ------------------------------------------------------------------ which files
is_slow() { [[ " $SLOW " == *" $1 "* ]]; }

# uses_changed <name> <changed paths>: does the slow test <name> use something that changed?
uses_changed() {
  local n=$1 changed=$2 own refs p
  own="ci/scripts/$n.sh"
  refs=$(cat "$own" "$DIR/${n}_test.sh" "$DIR/${n}_breaks.sh" 2>/dev/null \
         | grep -oE '[A-Za-z0-9_-]+\.sh' | sort -u | sed 's|^|ci/scripts/|')
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ "$p" = "$own" ] || [[ "$p" == "$DIR/${n}_"* ]] || [[ "$p" =~ $SHARED ]] || grep -qxF -- "$p" <<<"$refs"; then
      WHY="$p changed"; return 0
    fi
  done <<<"$changed"
  return 1
}

# plan <tier>: fills FILES (to run, slowest first) and prints one line per file
plan() {
  local tier=$1 f n changed="" base_ok=1 why
  FILES=(); PLAN_RED=()
  [ -d "$DIR" ] || die "$DIR not found – run from the repo root"
  if [ "$tier" = quick ] && [ -z "${ONLY:-}" ]; then
    if [ -z "${BASE_REF:-}" ]; then base_ok=0; why="no BASE_REF (first build?)"
    elif ! git rev-parse -q --verify "${BASE_REF}^{commit}" >/dev/null 2>&1; then base_ok=0; why="BASE_REF $BASE_REF not found"
    elif ! changed=$(git diff --name-only "$BASE_REF" HEAD 2>/dev/null); then base_ok=0; why="git diff $BASE_REF failed"; fi
  fi
  local -a slow_first=() rest=()
  for f in "$DIR"/*_test.sh "$DIR"/*_breaks.sh; do
    [ -e "$f" ] || continue
    f=$(basename "$f")
    n=${f%_test.sh}; n=${n%_breaks.sh}
    if [ -n "${ONLY:-}" ]; then [[ "$f" == *"$ONLY"* ]] || continue
    elif [[ "$f" == *_breaks.sh ]] && [ "$tier" = quick ]; then continue
    elif [[ "$f" == *_test.sh ]] && [ "$tier" = quick ] && is_slow "$n"; then
      if [ "$base_ok" = 0 ]; then echo "RUN   $f   (slow, runs: $why)"
      elif WHY=""; uses_changed "$n" "$changed"; then echo "RUN   $f   (slow, runs: $WHY since ${BASE_REF:0:12})"
      else echo "LATER $f   (slow, nothing it uses changed since ${BASE_REF:0:12} – runs in the nightly full tier)"; continue; fi
      slow_first+=("$f"); continue
    fi
    if [[ "$f" == *_breaks.sh ]] && [ ! -e "$DIR/${n}_test.sh" ]; then
      echo "RED   $f   (no ${n}_test.sh – a breaks file needs the tests it breaks)"; PLAN_RED+=("$f"); continue
    fi
    echo "RUN   $f"
    if is_slow "$n" || [[ "$f" == *_breaks.sh ]]; then slow_first+=("$f"); else rest+=("$f"); fi
  done
  FILES=("${slow_first[@]}" "${rest[@]}")
  [ "${#FILES[@]}" -gt 0 ] || [ "${#PLAN_RED[@]}" -gt 0 ] || die "no self-test file to run (tier $tier${ONLY:+, ONLY=$ONLY})"
}

# ------------------------------------------------------------------ run one file
now_ms() { local t=${EPOCHREALTIME//[.,]/}; echo $((t / 1000)); }   # not $SECONDS: whole seconds could stop a file up to 1 s early
# parts_of <file>: in how many parts it runs (1 = whole)
parts_of() { local e; for e in $SPLIT; do [ "${e%:*}.sh" != "$1" ] || { echo "${e##*:}"; return; }; done; echo 1; }

# one <file> <part> <parts>: runs it on its own copy of the repo; writes $OUT/<file>.log, .rc, .secs, .timeout (when killed);
# a part writes $OUT/<file>.part<part>.log, … (joined by join_parts)
one() {
  local f=$1 part=$2 parts=$3 to=$TEST_TIMEOUT w pid start rc id=$1
  local -a penv=(-u PART -u PARTS)
  [ "$parts" = 1 ] || { id="$f.part$part"; penv=("PART=$part" "PARTS=$parts"); }
  [[ "$f" == *_breaks.sh ]] && to=$BREAKS_TIMEOUT
  w=$(mktemp -d) || { echo 2 > "$OUT/$id.rc"; echo "could not make a temp folder" > "$OUT/$id.log"; return; }
  # .cache IS copied: the kubeconform schema cache (else every schema check downloads every schema again, 1-2 min each)
  if ! tar -C "$REPO" --exclude=./ci-results -cf - . 2>"$OUT/$id.log" | tar -C "$w" -xf - 2>>"$OUT/$id.log"; then
    echo 2 > "$OUT/$id.rc"; echo "could not copy the repo for $id" >> "$OUT/$id.log"; rm -rf "$w"; return
  fi
  start=$(date +%s)
  # selftest's OWN settings are not passed on: the scripts under test read RESULTS_DIR / ONLY / JOBS / BASE_REF too
  # (SHELLCHECK_* only belong to the shellcheck row)
  # (RESULTS_DIR=/x for selftest made ~70 tests look in /x instead of ci-results and fail, 2026-12-21)
  ( cd "$w" && exec env -u RESULTS_DIR -u ONLY -u JOBS -u BASE_REF -u SHELLCHECK_RC -u SHELLCHECK_OUT -u SHELLCHECK_FILES -u SHELLCHECK_IMAGE "${penv[@]}" setsid bash "$DIR/$f" ) > "$OUT/$id.log" 2>&1 &
  pid=$!
  # the watchdog sleeps 1 s at a time, never the whole time limit: a long sleep could outlive it (killed at the wrong
  # moment) and keep our output open, so whoever reads it waited up to TEST_TIMEOUT for nothing (night run 2026-12-25)
  ( t0=$(now_ms); k=0
    while kill -0 "$pid" 2>/dev/null; do
      if [ $(( $(now_ms) - t0 )) -ge $((to * 1000)) ]; then
        [ "$k" != 0 ] || { : > "$OUT/$id.timeout"; kill -TERM -- "-$pid" 2>/dev/null; }
        k=$((k + 1)); [ "$k" -le 10 ] || { kill -KILL -- "-$pid" 2>/dev/null; break; }   # ~10 s to stop by itself
      fi
      sleep 1
    done ) &
  local dog=$!
  wait "$pid"; rc=$?
  kill "$dog" 2>/dev/null; wait "$dog" 2>/dev/null
  kill -KILL -- "-$pid" 2>/dev/null   # nothing it started may outlive it
  echo "$rc" > "$OUT/$id.rc"; echo $(( $(date +%s) - start )) > "$OUT/$id.secs"
  rm -rf "$w"
}

# join_parts <file> <parts>: one log / rc / secs (longest part) / timeout for the file; $OUT/<file>.parts = why the parts
# cannot be trusted (empty = every test of the file ran exactly once)
join_parts() {
  local f=$1 n=$2 p i log line s good bad all="" sum=0 g=0 b=0 rc=0 secs=0 x why="" pos=passed neg=failed
  [[ "$f" != *_breaks.sh ]] || { pos=caught; neg=missed; }
  : > "$OUT/$f.log"
  for ((p = 0; p < n; p++)); do
    i="$OUT/$f.part$p"; log="$i.log"
    echo "== part $((p + 1)) of $n (PARTS=$n PART=$p)" >> "$OUT/$f.log"
    grep -vE "^[A-Z][^:]*: [0-9]+ $pos, [0-9]+ $neg, [0-9]+ total$" "$log" >> "$OUT/$f.log" 2>/dev/null
    [ ! -e "$i.timeout" ] || : > "$OUT/$f.timeout"
    x=$(cat "$i.secs" 2>/dev/null || echo 0); [ "$x" -le "$secs" ] || secs=$x
    x=$(cat "$i.rc" 2>/dev/null || echo 2); [ "$rc" != 0 ] || rc=$x
    s=$(grep -E ": [0-9]+ $pos, [0-9]+ $neg" "$log" 2>/dev/null | tail -1)
    line=$(grep -E "^PART $p/$n: [0-9]+ of [0-9]+$" "$log" 2>/dev/null | tail -1)
    if [ -z "$s" ]; then why=${why:-"no summary line in part $((p + 1)) of $n – it crashed or stopped early (exit $x)"}
    elif [ -z "$line" ]; then why=${why:-"part $((p + 1)) of $n does not say which tests it ran (lib/parts.sh not used?)"}
    else
      good=$(sed -E "s/.*: ([0-9]+) $pos, .*/\\1/" <<<"$s"); bad=$(sed -E "s/.* $pos, ([0-9]+) $neg.*/\\1/" <<<"$s")
      g=$((g + good)); b=$((b + bad))
      line=${line#*: }; sum=$((sum + ${line% of *})); all=${all:-${line#* of }}
      [ "$((good + bad))" = "${line% of *}" ] || why=${why:-"part $((p + 1)) of $n ran ${line% of *} but reports $((good + bad)) results"}
      [ "$all" = "${line#* of }" ] || why=${why:-"the parts do not agree how many tests the file has ($all, ${line#* of })"}
    fi
    rm -f "$i".{log,rc,secs,timeout}
  done
  [ -n "$why" ] || [ "$sum" = "$all" ] || why="the $n parts ran $sum of $all"
  printf '%s' "$why" > "$OUT/$f.parts"
  echo "$f, $n parts together: $g $pos, $b $neg, $((g + b)) total" >> "$OUT/$f.log"
  echo "$rc" > "$OUT/$f.rc"; echo "$secs" > "$OUT/$f.secs"
}

# ------------------------------------------------------------------ verdict of one file
# judge <file>: sets V (GREEN|RED), N (tests or breaks counted), WHY (reason when RED)
judge() {
  local f=$1 log="$OUT/$1.log" rc s pos neg okre badre lines
  rc=$(cat "$OUT/$f.rc" 2>/dev/null || echo "?")
  if [[ "$f" == *_breaks.sh ]]; then pos=caught; neg=missed; okre='^CAUGHT  '; badre='^(MISSED|ERROR) '
  else pos=passed; neg=failed; okre='^PASS  '; badre='^FAIL  '; fi
  V=RED; N=0; WHY=""
  if [ -e "$OUT/$f.timeout" ]; then
    [[ "$f" == *_breaks.sh ]] && WHY="TIMEOUT after ${BREAKS_TIMEOUT}s (killed)" || WHY="TIMEOUT after ${TEST_TIMEOUT}s (killed)"; return; fi
  if [ -s "$OUT/$f.parts" ]; then WHY=$(cat "$OUT/$f.parts"); return; fi
  s=$(grep -E ": [0-9]+ $pos, [0-9]+ $neg" "$log" 2>/dev/null | tail -1)
  if [ -z "$s" ]; then WHY="no summary line ('N $pos, M $neg') – it crashed or stopped early (exit $rc)"; return; fi
  N=$(grep -oE "[0-9]+ $pos" <<<"$s" | head -1 | grep -oE '^[0-9]+')
  local m; m=$(grep -oE "[0-9]+ $neg" <<<"$s" | head -1 | grep -oE '^[0-9]+')
  lines=$(grep -cE "$okre" "$log")
  local bad; bad=$(grep -cE "$badre" "$log")
  if [ "$N" = 0 ] && [ "$m" = 0 ]; then WHY="0 $( [ $pos = passed ] && echo tests || echo breaks ) ran"; return; fi
  if [ "$m" != 0 ] || [ "$bad" != 0 ]; then
    WHY="$m $neg: $(grep -E "$badre" "$log" | head -3 | sed -E 's/^(FAIL|MISSED|ERROR) +//' | cut -c1-90 | paste -sd ';' - | sed 's/;/; /g')"; return; fi
  if [ "$rc" != 0 ]; then WHY="exit $rc although the summary says all $pos"; return; fi
  if [ "$lines" != "$N" ]; then WHY="summary says $N $pos but there are $lines result lines – not trusted"; return; fi
  V=GREEN
}

# ------------------------------------------------------------------ verdict of the shellcheck gate
# judge_sc: sets SC_V (GREEN|RED), SC_N (scripts checked), SC_WHY. Fail closed: GREEN only with proof.
SC_V=""; SC_N=0; SC_WHY=""
judge_sc() {
  local rc=$SHELLCHECK_RC n files want got
  SC_V=RED; SC_N=0; SC_WHY=""
  [[ "$rc" =~ ^[0-9]+$ ]] || { SC_WHY="shellcheck could not run: exit code '$rc' is not a number – not trusted"; return; }
  [ -f "$SC_FILES" ] && [ -r "$SC_FILES" ] || { SC_WHY="no list of checked scripts ($SC_FILES, exit $rc) – not trusted"; return; }
  [ -f "$SC_OUT" ] && [ -r "$SC_OUT" ] || { SC_WHY="shellcheck could not run: no output file $SC_OUT (exit $rc) – not trusted"; return; }
  SC_N=$(grep -c . "$SC_FILES")
  [ "$SC_N" -gt 0 ] || { SC_WHY="the list of checked scripts is empty – nothing was checked"; return; }
  want=$(git ls-files 'ci/*.sh' 2>/dev/null | sort); got=$(grep . "$SC_FILES" | sort)
  [ -n "$want" ] && [ "$want" = "$got" ] || {
    SC_WHY="checked $SC_N script(s), but the repo has $(grep -c . <<<"$want") tracked ci/*.sh – the list differs ($( { grep -vxF -f <(echo "$got") <<<"$want" | sed 's/^/missing /'; grep -vxF -f <(echo "$want") <<<"$got" | sed 's/^/extra /'; } | head -3 | paste -sd ';' - | sed 's/;/; /g')) – not trusted"; return; }
  n=$(grep -cE '^[^:]+:[0-9]+:[0-9]+: (error|warning|note|style): ' "$SC_OUT")
  case $rc in
    0) if grep -q '[^[:space:]]' "$SC_OUT"; then SC_WHY="exit 0 but it printed output ($(grep -m1 . "$SC_OUT" | cut -c1-90)) – not trusted"
       else SC_V=GREEN; fi ;;
    1) if [ "$n" -gt 0 ]; then
         files=$(grep -oE '^[^:]+:[0-9]+:[0-9]+: (error|warning|note|style): ' "$SC_OUT" | cut -d: -f1 | sort -u | wc -l)
         SC_WHY="$n finding(s) in $files file(s): $(grep -E '^[^:]+:[0-9]+:[0-9]+: (error|warning|note|style): ' "$SC_OUT" | head -3 | cut -c1-110 | paste -sd ';' - | sed 's/;/; /g')"
       else SC_WHY="exit 1 but no finding could be read ($(grep -m1 . "$SC_OUT" | cut -c1-90)) – not trusted"; fi ;;
    *) SC_WHY="shellcheck could not run (exit $rc): $(grep -m1 . "$SC_OUT" | cut -c1-110)" ;;
  esac
}

# ------------------------------------------------------------------ JUnit
write_junit() {
  # shellcheck source=lib/junit.sh
  . "$(dirname "$SELF")/lib/junit.sh"
  junit_open "$OUT/junit.xml" selftest
  local f cls
  for f in "${PLAN_RED[@]}"; do junit_fail "selftest.${f%.sh}" "$f: ran completely" "no ${f%_breaks.sh}_test.sh"; done
  for f in "${FILES[@]}"; do
    cls="selftest.${f%.sh}"
    # one row per result line; a failure carries its indented details (reason, Repro, output)
    while IFS=$'\t' read -r kind name details; do
      case $kind in
        ok)  junit_pass "$cls" "$name" ;;
        bad) junit_fail "$cls" "$name" "$(cut -c1-200 <<<"$name")" "$(printf '%b' "$details")"$'\n'"File repro: $(repro "$f")" ;;
      esac
    done < <(awk '
      function flush() { if (k != "") { gsub(/\t/, " ", n); printf "%s\t%s\t%s\n", k, n, d }; k = ""; d = "" }
      /^(PASS|CAUGHT)  / { flush(); k = "ok";  n = $0; sub(/^(PASS|CAUGHT) +/, "", n); next }
      /^(FAIL|MISSED|ERROR) / { flush(); k = "bad"; n = $0; sub(/^(FAIL|MISSED|ERROR) +/, "", n); next }
      /^ / && k == "bad" { gsub(/\\/, "\\\\"); gsub(/\t/, " "); d = d $0 "\\n"; next }
      { if (k == "bad") flush() }
      END { flush() }' "$OUT/$f.log")
    judge "$f"
    if [ "$V" = GREEN ]; then junit_pass "$cls" "$f: ran completely"
    else junit_fail "$cls" "$f: ran completely" "$WHY" "$(tail -40 "$OUT/$f.log")"$'\n'"Repro: $(repro "$f")"; fi
  done
  if [ -n "$SC_V" ]; then
    if [ "$SC_V" = GREEN ]; then junit_pass selftest.shellcheck "shellcheck: every tracked ci/*.sh clean (-S warning)"
    else junit_fail selftest.shellcheck "shellcheck: every tracked ci/*.sh clean (-S warning)" "$SC_WHY" \
           "$(head -40 "$SC_OUT" 2>/dev/null)"$'\n'"Repro: $(sc_repro)"; fi
  fi
  junit_close
}

# ------------------------------------------------------------------ run a tier
run() {
  local tier=$1 f red=() total=0 nfiles=0 secs n p
  [[ "$JOBS" =~ ^[1-8]$ ]] || die "JOBS must be 1-8, got '$JOBS'"
  [[ "$TEST_TIMEOUT" =~ ^[1-9][0-9]*$ ]] && [[ "$BREAKS_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "TEST_TIMEOUT / BREAKS_TIMEOUT must be whole seconds"
  local e; for e in $SPLIT; do [[ "$e" =~ ^[A-Za-z0-9_-]+_(test|breaks):[2-9]$ ]] || die "SPLIT: '$e' is not <name>_test:<2-9> or <name>_breaks:<2-9>"; done
  command -v setsid >/dev/null || die "setsid not found (run in the CI tool image)"
  rm -rf "$OUT"; mkdir -p "$OUT" || die "cannot write $OUT"
  echo "== self-tests, tier $tier${ONLY:+ (ONLY=$ONLY)}, $JOBS at a time"
  plan "$tier" | tee "$OUT/plan.txt"
  plan "$tier" > /dev/null   # FILES / PLAN_RED in this shell (tee ran plan in a subshell)
  for f in "${FILES[@]}"; do
    n=$(parts_of "$f")
    for ((p = 0; p < n; p++)); do
      while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n; done
      echo "[$(date +%H:%M:%S)] start $f$([ "$n" = 1 ] || echo " (part $((p + 1)) of $n)")"
      one "$f" "$p" "$n" &
    done
  done
  wait
  for f in "${FILES[@]}"; do n=$(parts_of "$f"); [ "$n" = 1 ] || join_parts "$f" "$n"; done
  : > "$OUT/summary.txt"
  for f in "${PLAN_RED[@]}"; do red+=("$f (no ${f%_breaks.sh}_test.sh)"); echo "RED    $f   no ${f%_breaks.sh}_test.sh" >> "$OUT/summary.txt"; done
  for f in "${FILES[@]}"; do
    judge "$f"; secs=$(cat "$OUT/$f.secs" 2>/dev/null || echo "?"); nfiles=$((nfiles + 1)); total=$((total + N))
    if [ "$V" = GREEN ]; then n=$(parts_of "$f"); printf 'GREEN  %-40s %5s  %ss%s\n' "$f" "$N" "$secs" "$([ "$n" = 1 ] || echo " (longest of $n parts)")" >> "$OUT/summary.txt"
    else red+=("$f ($WHY)"); printf 'RED    %-40s %5s  %ss  %s\n         Repro: %s\n' "$f" "$N" "$secs" "$WHY" "$(repro "$f")" >> "$OUT/summary.txt"; fi
  done
  local scnote="" scrow=0
  if [ -n "${SHELLCHECK_RC+x}" ]; then
    judge_sc; scrow=1
    if [ "$SC_V" = GREEN ]; then printf 'GREEN  %-40s %5s  scripts clean\n' shellcheck "$SC_N" >> "$OUT/summary.txt"; scnote=", shellcheck clean ($SC_N scripts)"
    else red+=("shellcheck ($SC_WHY)"); printf 'RED    %-40s %5s  %s\n         Repro: %s\n' shellcheck "$SC_N" "$SC_WHY" "$(sc_repro)" >> "$OUT/summary.txt"; fi
  fi
  write_junit
  local jrow=0   # a file Jenkins cannot read = an empty Test Result page and a yellow build nobody understands (#19)
  if ! yq -p xml --xml-strict-mode -o json '.' "$OUT/junit.xml" > /dev/null 2>&1; then
    jrow=1; WHY="Jenkins cannot read the result file (junit.xml is not valid XML)"
    red+=("junit.xml ($WHY)"); printf 'RED    %-40s %5s  %ss  %s\n         Repro: %s\n' junit.xml 0 0 "$WHY" "yq -p xml --xml-strict-mode '.' $OUT/junit.xml" >> "$OUT/summary.txt"; fi
  echo; cat "$OUT/summary.txt"; echo
  local last
  if [ "${#red[@]}" = 0 ]; then last="SELFTEST: GREEN – $nfiles file(s), $total tests/breaks$scnote, tier $tier"
  else last="SELFTEST: RED – ${#red[@]} of $((nfiles + ${#PLAN_RED[@]} + scrow + jrow)) file(s): $(printf '%s; ' "${red[@]}" | sed 's/; $//')"; fi
  echo "$last" | tee -a "$OUT/summary.txt"
  [ "${#red[@]}" = 0 ]
}

syntax() {
  local f bad=0 n=0
  while IFS= read -r f; do
    n=$((n + 1))
    if ! out=$(bash -n "$f" 2>&1); then echo "FAIL  $f"; sed 's/^/      /' <<<"$out"; bad=$((bad + 1)); fi
  done < <(find ci -name '*.sh' -type f | sort)
  [ "$n" -gt 0 ] || die "no shell script found under ci/ – run from the repo root"
  [ "$bad" = 0 ] && { echo "SYNTAX: OK – $n shell scripts parse (bash -n)"; return 0; }
  echo "SYNTAX: FAILED – $bad of $n shell scripts do not parse"; return 1
}

case "${1:-}" in
  run)    [[ "${2:-}" =~ ^(quick|full)$ ]] && [ $# = 2 ] || usage; run "$2"; exit $? ;;
  plan)   [[ "${2:-}" =~ ^(quick|full)$ ]] && [ $# = 2 ] || usage; plan "$2"; exit 0 ;;
  syntax) [ $# = 1 ] || usage; syntax; exit $? ;;
  *)      usage ;;
esac
