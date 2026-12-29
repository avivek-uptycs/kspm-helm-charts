#!/usr/bin/env bash
# =============================================================================
# Proves the regression-clusters tests can FAIL: breaks ci/scripts/regression-clusters.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, seconds):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/regression-clusters_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/regression-clusters.sh; TESTS=ci/scripts/tests/regression-clusters_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
brk() {
  # shellcheck disable=SC2155  # basename cannot fail
  local what=$1 filter=$2 copy="$TMP/$(basename "$SCRIPT")"
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"
  chmod +x "$copy"
  env "$VAR=$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 300 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

brk "our charts tested instead of main's" "[run]" 'g archive "$SHA" charts' 'g archive "$SHA" ci'
brk "work folder left behind" "[run]" "trap 'rm -rf \"\$W\";" "trap ':;"
brk "work folder outside the mounted folder" "[run]" 'unset CF_WORK' 'unset XX_WORK'
brk "kind downloaded every night" "[run]" '${KIND_CACHE_DIR:-$ROOT/.cache/kind}' '${KIND_CACHE_DIR:-$W/kind}'
brk "cases of PRs not merged yet are run" "[cases] only" 'if grep -qE "^Merge pull request #$n |\(#$n\)\$" <<<"$subjects"' 'if true'
brk "squash merges not seen" "[cases] only" '|\(#$n\)\$"' '"'
brk "a PR only mentioned counts as merged" "[cases] only" '"^Merge pull request #$n |\(#$n\)\$"' '"#$n"'
brk "[baseline-same] left in" "[cases] only" 'sed -i' 'true'
brk "[baseline-same] taken out of the real file" "[cases] only" '"$f"; files+=' '"$f" "ci/cluster-cases/pr-$n/c.yaml"; files+='
brk "main compared with itself" "[cases] only" 'cluster-scenarios.sh empty .' 'cluster-scenarios.sh . .'
brk "no case found is green" "[cases] no case" 'not_tested "cases found" "no cluster case of a merged PR in ci/cluster-cases"' 'exit 0'
brk "left-out cases not told" "[cases]" "printf '%s' \"\$LEFT\"; cat" "cat"
brk "class shown as the name" "[report] every" 'index(s, " " key "=\"")' 'index(s, key "=\"")'
brk "escaped text not readable" "[report] every" 'gsub(/&lt;/, "<", s);' ''
brk "a gap shown as skipped" "[report]" '/^(INCOMPLETE|SKIPPED|REFUSED)/' '/^(XX)/'
brk "open question shown as skipped" "[report] every" '(KNOWN BUG|OPEN)' '(KNOWN BUG)'
brk "no cluster blamed on the chart" "[report] machine" 'name == "cluster created" ||' ''
brk "that rule used for every step" "[report] machine" 'step == "fresh-install" && ' ''
brk "download problem blamed on the chart" "[report] machine" '|| index(why, "image could not be downloaded")' ''
brk "broken case file blamed on the chart" "[report] machine" 'why ~ /^INVALID/ ||' ''
brk "green with a failure" "[never] exit" '0) [ "$f" = 0 ] && ' '0) '
brk "green with a gap" "[never] exit" '[ "$i" = 0 ] && [ "$p" -gt 0 ]' '[ "$p" -gt 0 ]'
brk "green without one passed check" "[never] exit" '[ "$i" = 0 ] && [ "$p" -gt 0 ]' '[ "$i" = 0 ]'
brk "red without a failure" "[never] exit" '1) [ "$f" -gt 0 ] && exit 1;' '1) exit 1;'
brk "yellow without a gap" "[never] exit" '3) [ "$f" = 0 ] && [ "$i" -gt 0 ] && exit 3' '3) exit 3'
brk "old report kept" "[never] no report" 'rm -rf "$RAW" "$REPORT" "$W"' 'rm -rf "$W"'
brk "stopped run taken as a failure" "[never] no report" "grep -q 'name=\"run finished\"><failure' \"\$RAW/\$XML\" && die" "false && die"
brk "every cluster downloads again" "[images] downloaded" 'KIND_PRELOAD=${KIND_PRELOAD:-1}' 'KIND_PRELOAD=${KIND_PRELOAD:-0}'
brk "KIND_PRELOAD=0 ignored" "[images] downloaded" '"$STEP:$KIND_PRELOAD" = fresh-install:1' '"$STEP" = fresh-install'
brk "install test downloads itself" "[images] downloaded" 'export FRESH_PRELOAD_IMAGES=1;' ''
brk "install test started without its images" "[images] Docker" 'not_tested "images downloaded" "$why"; }' '}'
brk "download limit not on the report page" "[images] Docker" 'junit_skip fresh.setup "images downloaded" "INCOMPLETE: $why";' ''
brk "pause image forgotten" "[images]" ' registry.k8s.io/pause:3.10)' ')'
brk "not tested is green" "[images] Docker" '| tee "$REPORT"; exit 3; }' '| tee "$REPORT"; exit 0; }'
brk "images not copied blamed on the chart" "[images] images" ' || name ~ /^images (pulled|pre-loaded)/' ''
brk "main not fetched not noticed" "[never] wrong" '|| die "$REF not found (main was not fetched)"' '|| SHA=HEAD'

echo
echo "regression-clusters breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
