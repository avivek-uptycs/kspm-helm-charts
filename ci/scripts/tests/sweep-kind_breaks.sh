#!/usr/bin/env bash
# =============================================================================
# Proves the sweep-kind tests can FAIL: breaks ci/scripts/sweep-kind.sh on purpose, one break at a time (in a
# copy – the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
# A break that is NOT caught means a test is missing or too weak.
#
# Run (from the repo root, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/sweep-kind_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/sweep-kind.sh; TESTS=ci/scripts/tests/sweep-kind_test.sh; VAR=RUN_SCRIPT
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
  env "$VAR=$copy" timeout 120 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 120 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- what is removed, and how
brk "volumes left behind (docker rm -f without -v – the E5 leak)" "[normal]" \
    'd rm -f -v "${ids[@]}"' 'd rm -f "${ids[@]}"'
brk "only the first node of a cluster removed" "2 nodes" \
    'd rm -f -v "${ids[@]}"' 'd rm -f -v "${ids[0]}"'
brk "dry run removes anyway" "SWEEP_DRY_RUN" \
    'if [ "$DRY" = 1 ]; then' 'if false; then'
# ---- age
brk "young clusters removed too (age check gone)" "[normal]" \
    'if [ "$youngest" -le "$MIN_AGE" ]; then' 'if false; then'
brk "boundary: exactly 6 h removed (< instead of <=)" "boundary" \
    'if [ "$youngest" -le "$MIN_AGE" ]; then' 'if [ "$youngest" -lt "$MIN_AGE" ]; then'
brk "OLDEST node decides (a re-created young node ignored)" "one old and one young" \
    '[ "$age" -lt "$youngest" ]; then youngest=$age' '[ "$age" -gt "$youngest" ]; then youngest=$age'
brk "hours read as minutes" "[age]" \
    'MIN_AGE=$((HOURS * 3600))' 'MIN_AGE=$((HOURS * 60))'
brk "SWEEP_HOURS ignored (always 6)" "SWEEP_HOURS=10" \
    'HOURS=${SWEEP_HOURS:-6}' 'HOURS=6'
brk "SWEEP_HOURS 0/1 accepted (would hit running builds)" "refused" \
    '[ "$((10#$HOURS))" -lt 2 ]' '[ "$((10#$HOURS))" -lt 0 ]'
brk "SWEEP_HOURS nonsense not refused" "refused" \
    '! [[ "$HOURS" =~ ^[0-9]+$ ]] ||' 'false ||'
brk "creation time in the future treated as old" "in the future" \
    'if [ "$t" -gt "$NOW" ]; then why=' 'if false; then why='
brk "unknown creation time not caught" "garbage" \
    'if [ -z "$t" ]; then why=' 'if false; then why='
brk "time without fraction not understood" "without fractional" \
    '(\.[0-9]+)?Z$' '(\.[0-9]+)Z$'
# ---- which clusters
brk "any kind cluster swept (prefix check gone)" "other people" \
    'p=$(pfx "${cl:-}") || continue' 'p=x'
brk "prefix without the dash (helm-e2 matches helm-e2x…)" "look-alike" \
    'PREFIXES="helm-e2- helm-sc- helm-um- helm-cf-"' 'PREFIXES="helm-e2 helm-sc- helm-um- helm-cf-"'
brk "container name not checked" "not named helm-e2" \
    '[[ "$name" == "$p"* ]] || BAD[$cl]=1' 'true'
brk "helm-sc- clusters not swept (piece 8b)" "helm-sc cluster" \
    'PREFIXES="helm-e2- helm-sc- helm-um- helm-cf-"' 'PREFIXES="helm-e2- helm-um- helm-cf-"'
brk "helm-sc- look-alike swept (prefix without the dash)" "helm-sc look-alike" \
    'PREFIXES="helm-e2- helm-sc- helm-um- helm-cf-"' 'PREFIXES="helm-e2- helm-sc helm-um- helm-cf-"'
brk "helm-um- clusters not swept (H4)" "helm-um cluster" \
    'PREFIXES="helm-e2- helm-sc- helm-um- helm-cf-"' 'PREFIXES="helm-e2- helm-sc- helm-cf-"'
brk "helm-um- look-alike swept (prefix without the dash)" "helm-um look-alike" \
    'PREFIXES="helm-e2- helm-sc- helm-um- helm-cf-"' 'PREFIXES="helm-e2- helm-sc- helm-um helm-cf-"'
brk "helm-cf- clusters not swept" "helm-cf cluster" \
    'PREFIXES="helm-e2- helm-sc- helm-um- helm-cf-"' 'PREFIXES="helm-e2- helm-sc- helm-um-"'
brk "helm-cf- look-alike swept (prefix without the dash)" "helm-cf cluster" \
    'PREFIXES="helm-e2- helm-sc- helm-um- helm-cf-"' 'PREFIXES="helm-e2- helm-sc- helm-um- helm-cf"'
brk "mixed prefixes in one cluster accepted" "mixed prefixes" \
    'IDS[$cl]+="$id:$name "; PFX[$cl]=$p' 'IDS[$cl]+="$id:$name "; PFX[$cl]=$p; p=helm-'
brk "containers without kind's label considered" "without kind's label" \
    '--filter "label=$LABEL"' '--filter "name=helm-e2-"'
# ---- failures never fail the build
brk "Docker down fails the build" "not reachable" \
    'nothing swept"; exit 0; fi' 'nothing swept"; exit 1; fi'
brk "docker ps failure reported as 'nothing to sweep'" "'docker ps' fails" \
    'warn "could not list kind containers' 'ORDER=(); say "nothing to sweep" #'
brk "docker rm failure stops the sweep" "'docker rm' fails" \
    'try again next build"; KEPT=$((KEPT + 1))' 'try again next build"; exit 0'
brk "no timeout on docker calls (a hang blocks the build)" "hangs" \
    'd()    { timeout "$CT" "$DOCKER" "$@"; }' 'd()    { "$DOCKER" "$@"; }'
brk "arguments silently ignored" "[usage]" \
    'if [ $# -gt 0 ]; then' 'if false; then'

echo
echo "Sweep-kind breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
