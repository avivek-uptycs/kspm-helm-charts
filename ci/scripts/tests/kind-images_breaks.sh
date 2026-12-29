#!/usr/bin/env bash
# =============================================================================
# Proves the kind-images tests can FAIL: breaks ci/scripts/lib/kind.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, seconds):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/kind-images_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/lib/kind.sh; TESTS=ci/scripts/tests/kind-images_test.sh; VAR=RUN_SCRIPT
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

brk "on without being asked" "[off]" '${KIND_PRELOAD:-0}' '${KIND_PRELOAD:-1}'
brk "downloaded again for every cluster" "[copy] first" '"$DOCKER" image inspect "$i" >/dev/null 2>&1 && continue' ':'
brk "not copied into the nodes" "[copy] first" '[ "${#imgs[@]}" = 0 ] || kind_images_load "$n" "${imgs[@]}" || return 1' ':'
brk "only the first node" "[copy] first" '  for n in $nodes; do' '  for n in ${nodes%%[[:space:]]*}; do'
brk "extra image forgotten" "[copy] an extra" ' ${KIND_EXTRA_IMAGES:-}"' '"'
brk "no second try" "[download] refused" $'    sleep "${KIND_PULL_WAIT:-20}"\n    err=$("$DOCKER" pull -q "$i" 2>&1) && continue' ''
brk "cluster made although an image is missing" "[download] Docker" 'kind_images_get "${imgs[@]}" || return 1' 'kind_images_get "${imgs[@]}"'
brk "limit not named" "[download] Docker" "grep -qiE 'toomanyrequests|too many requests|rate limit'" "grep -qiE 'xx'"
brk "Docker's other wording of the limit not known" "[download] Docker" '|too many requests|' '|'
brk "every problem called the limit" "[download] another" "grep -qiE 'toomanyrequests|too many requests|rate limit'" "grep -qiE ''"
brk "failed import hidden" "[copy] import into" '|| { echo "ERROR: images not copied into node' '|| true || { echo "ERROR: images not copied into node'
brk "failed docker save hidden" "[copy] import into" 'set -o pipefail; ' 'set +o pipefail; '
brk "node not asked" "[copy] import says" 'crictl inspecti -q "$i" >/dev/null 2>&1 ||' 'crictl inspecti -q "$i" >/dev/null 2>&1 || true ||'
brk "no nodes is fine" "[copy] import says" '[ -n "$nodes" ] ||' 'true ||'

echo
echo "kind-images breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
