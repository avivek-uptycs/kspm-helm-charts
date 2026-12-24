#!/usr/bin/env bash
# =============================================================================
# Proves the upgrade-matrix tests can FAIL: breaks ci/scripts/upgrade-matrix.sh on purpose, one break at a time (in a
# copy next to copies of lib/ and image-gate.sh – the real script is never touched), and runs the tests that must
# notice it. Every break must be CAUGHT.
#
# Run (from the repo root, inside the CI tool image, ~15 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/upgrade-matrix_breaks.sh        # all;  add a part of a break's description to run only those
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/upgrade-matrix.sh; TESTS=ci/scripts/tests/upgrade-matrix_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
ONLY=${1:-}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/lib"; cp ci/scripts/lib/junit.sh ci/scripts/lib/kind.sh "$TMP/lib/"; cp ci/scripts/image-gate.sh "$TMP/"
CAUGHT=0; MISSED=0; MISSED_LIST=()
# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
brk() {
  local what=$1 filter=$2 copy="$TMP/upgrade-matrix.sh"
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  BN=$((${BN:-0} + 1)); [ $((BN % ${PARTS:-1})) = "${PART:-0}" ] || return 0   # PARTS/PART: split the breaks
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"; chmod +x "$copy"
  env -u PARTS -u PART "$VAR=$copy" timeout 600 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 600 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- which versions
brk "pre-releases used as 'from' versions" "[versions]" \
    "grep -E '^[0-9]+\.[0-9]+\.[0-9]+ [0-9a-f]{64} [^ ]+\$'" "grep -E '^[0-9]+\.[0-9]+\.[0-9]+[^ ]* [0-9a-f]{64} [^ ]+\$'"
brk "text order instead of version order (1.3.9 above 1.3.13)" "[versions]" \
    "sort -t' ' -k1,1 -V -r" "sort -t' ' -k1,1 -r"
brk "minor lines grouped by major version (one line only)" "[versions]" \
    'line=${ver%.*}' 'line=${ver%%.*}'
# (not a break: '[ "$i" -le "$LINES_N" ] || break' only stops reading early – the cluster loop and the report both stop
#  at UM_LINES themselves, so removing it changes nothing anyone can see; UM_LINES itself is covered by the 'UM_LINES=1' test)
brk "clusters not deleted before the next one is made" "3 newest minor lines" \
    'kind_delete "$CL"; CLUSTERS=("${CLUSTERS[@]/$CL}")' ':'
# ---- packages
brk "downloaded package not checked against the index's sha256" "sha256" \
    'if [ "$(sha256sum "$PKG.part" | cut -d'"' '"' -f1)" != "$d" ]; then' 'if false; then'
brk "cached package used without its digest check" "[cache]" \
    '[ -s "$PKG" ] && [ "$(sha256sum "$PKG" | cut -d'"' '"' -f1)" = "$d" ] && return 0' '[ -s "$PKG" ] && return 0'
brk "index download failure read as 'nothing to do' (no INCOMPLETE)" "index cannot be downloaded" \
    '  incomplete upgrade.setup "released versions from the Helm repo" "$idx_err"' '  :'
# ---- images (C1b)
brk "released version's images not checked" "released version renders an image" \
    'if ! images_ok "$PKG" "$c" "released $c $ver"; then' 'if false; then'
brk "this build's images not checked" "this build renders an image" \
    'if ! images_ok "$CD/$c" "$c" "this build'"'"'s $c"; then' 'if false; then'
# ---- install / health
brk "released version that does not install counted as FAIL (blames this build)" "does not install" \
    'incomplete "$cls" "install $ver" "the released $c $ver does not install' 'fail "$cls" "install $ver" "the released $c $ver does not install'
brk "settle re-check skipped (one lucky read = healthy)" "settle re-check" \
    '  healthy_now "$1" || { HEALTH="healthy, but not $SETTLE s later: $HEALTH"; return 1; }' '  :'
brk "pods not ready counted as healthy" "pods not ready after the upgrade" \
    'any((.status.containerStatuses // [])[]; .ready != true)' 'false'
brk "unhealthy old release: upgrade still tried" "not healthy before the upgrade" \
    'incomplete "$cls" "healthy before upgrade" "the released $c $ver is not healthy here (not this build'"'"'s fault): $HEALTH"; continue; fi' 'incomplete "$cls" "healthy before upgrade" "the released $c $ver is not healthy here (not this build'"'"'s fault): $HEALTH"; fi'
# ---- upgrade
brk "upgrade without --reset-then-reuse-values (customer's values lost)" "calls:" \
    'out=$(tool helm4 upgrade "$c" "$CD/$c" -n default --reset-then-reuse-values --wait --timeout "${WAIT}s" 2>&1); rc=$?' 'out=$(tool helm4 upgrade "$c" "$CD/$c" -n default --wait --timeout "${WAIT}s" 2>&1); rc=$?'
brk "any conflict taken as known bug #12 (and forced)" "not a ComplianceRule" \
    "&& grep -qi 'compliancerule' <<<\"\$out\"" ""
brk "bug #12: rollback without --force-conflicts" "bug #12" \
    '--timeout "${WAIT}s" "${force[@]+"${force[@]}"}" 2>&1)' '--timeout "${WAIT}s" 2>&1)'
brk "only 'deployed' checked, not the version" "still runs the released version" \
    '[[ "$DEP" == "deployed $2-$3 rev "* ]]' '[[ "$DEP" == "deployed "* ]]'
brk "objects left from the old release not reported" "stays in the cluster" \
    '[ -z "$got" ] || left+=' 'true || left+='
brk "resource-policy: keep objects reported as left over" "resource-policy: keep" \
    "select(.kind != null and (.metadata.annotations.\"helm.sh/resource-policy\" // \"\") != \"keep\")" "select(.kind != null)"
brk "CRD difference hidden (counted as PASS)" "CRD differs" \
    '          1) warn "$cls" "CRDs up to date"' '          1) pass "$cls" "CRDs up to date"; : '
brk "kubectl diff error counted as PASS" "kubectl diff does not run" \
    '          *) incomplete "$cls" "CRDs up to date" "kubectl diff did not run' '          *) pass "$cls" "CRDs up to date"; : "kubectl diff did not run'
# ---- customer settings
brk "a lost customer setting ignored" "renamed a values key" \
    '|| miss+="$s "' '|| true'
brk "customer settings never given to the install" "every released line installs" \
    'A=("${b[@]}" -f "$WORK/customer-$1.yaml")' 'A=("${b[@]}")'
brk "our own --set hostname wins over the customer's" "every released line installs" \
    'then prev=""; continue; fi' 'then :; fi'
brk "unreadable live objects = nothing lost" "live objects cannot be read" \
    '{ incomplete "$1" "$2" "the live objects of $3 cannot be read"; return; }' '{ pass "$1" "$2"; return; }'
brk "settings the old version never had demanded after the rollback" "does not know a setting yet" \
    'after rollback" "$c" "$before"' 'after rollback" "$c" "$all"'
brk "settings after the rollback not checked" "gone after the rollback" \
    '      [ "$CUSTOMER" = 0 ] || settings_kept "$cls" "customer settings still used after rollback" "$c" "$before"' '      :'
# ---- rollback
brk "no rollback after a failed upgrade" "upgrade fails" \
    'fail "$cls" "upgrade to this build ($tgt)" "helm4 upgrade from the released $ver failed: $(tail -3 <<<"$out" | tr '"'"'\n'"'"' '"'"' '"'"')"' 'fail "$cls" "upgrade to this build ($tgt)" "helm4 upgrade from the released $ver failed: $(tail -3 <<<"$out" | tr '"'"'\n'"'"' '"'"' '"'"')"; continue'
brk "rollback version not checked" "stays on this build" \
    'elif ! deployed "$c" "$c" "$ver"; then' 'elif false; then'
brk "health after rollback not checked" "after the rollback" \
    'if healthy "$c"; then pass "$cls" "healthy after rollback"; else' 'if true; then pass "$cls" "healthy after rollback"; else'
brk "UM_CHARTS_DIR ignored (always charts/)" "UM_CHARTS_DIR" \
    'CD=${UM_CHARTS_DIR:-charts}; CD=${CD%/}' 'CD=charts'
brk "UM_CHARTS_DIR with '..' accepted (outside the Docker mount)" "UM_CHARTS_DIR" \
    '[[ "/$CD/" != *"/../"* ]]' 'true'
brk "Slack message also when green" "UM_SLACK" \
    'if [ "${UM_SLACK:-0}" = 1 ] && [ $((FAILS + INCOMPLETE)) -gt 0 ]; then' 'if [ "${UM_SLACK:-0}" = 1 ]; then'
brk "Slack message never written" "UM_SLACK" \
    'if [ "${UM_SLACK:-0}" = 1 ] && [ $((FAILS + INCOMPLETE)) -gt 0 ]; then' 'if false; then'
brk "last night's Slack message kept" "UM_SLACK" \
    'rm -f "$RESULTS_DIR/slack.json"
if [ "${UM_SLACK:-0}" = 1 ]' 'if [ "${UM_SLACK:-0}" = 1 ]'
brk "redirects not followed (no -L: GitHub release downloads are empty)" "redirect" \
    'CURL_GET=(curl -fsSL --proto-redir' 'CURL_GET=(curl -fsS --proto-redir'
brk "empty download reported as a digest mismatch" "EMPTY file" \
    '  if [ ! -s "$PKG.part" ]; then' '  if false; then'
# ---- verdict
brk "INCOMPLETE gives exit 0 (looks green)" "[incomplete]" \
    '[ "$INCOMPLETE" -gt 0 ] && exit 3' ':'
brk "a FAIL gives exit 0" "[fail]" \
    '[ "$FAILS" -gt 0 ] && exit 1' ':'
brk "preflight failure ignored (runs without Docker)" "Docker not reachable" \
    'if [ -n "$PRE" ]; then
  junit_fail upgrade.setup' 'if false; then
  junit_fail upgrade.setup'

echo
echo "upgrade-matrix breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
