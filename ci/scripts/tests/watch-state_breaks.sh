#!/usr/bin/env bash
# =============================================================================
# Proves the watch-state tests (H2 part 2) can FAIL: breaks ci/scripts/watch-state.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/watch-state_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/watch-state.sh; TESTS=ci/scripts/tests/watch-state_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
# jbrk: the same for ci/jenkins/regression.Jenkinsfile (RUN_JENKINSFILE), with the Jenkinsfile test as the filter.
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

# ---- restore / save do their job
brk "restore copies nothing (store not the truth)" "[normal] restore" \
    'mkdir -p "$(dirname "$ws")" && cp "$st" "$ws.restore.$$" && mv -f "$ws.restore.$$" "$ws"' 'true'
brk "save copies nothing" "[normal] save: the workspace" \
    'cp "$ws" "$REAL/.$name.tmp.$$" && mv -f "$REAL/.$name.tmp.$$" "$st"' 'true'
brk "ai-fired.txt not kept (cloud agent restarted for every PR after a wipe)" "wiped" \
    '.cache/pr-watch/ai-fired.txt:ai-fired.txt"' '.cache/pr-watch/ai-fired.tx:ai-fired.txt"'
brk "merge-watch state not kept" "wiped" \
    '.cache/merge-watch/state:merge-watch.state' '.cache/merge-watch/stat:merge-watch.state'
brk "first run empties the workspace memory" "first run" \
    '    elif [ -f "$ws" ]; then
      say "$ws: none in the store yet' '    elif false; then
      say "$ws: none in the store yet'
brk "store folder made readable by everyone" "first run" \
    'mkdir -m 700 "$DIR"' 'mkdir -m 755 "$DIR"'
brk "save of a missing file deletes the store copy" "never deletes the store" \
    '      say "$ws: not in the workspace – the store'"'"'s copy (if any) is kept"' '      rm -f "$st"; say "$ws: not in the workspace"'
brk "save not atomic (written straight into the store file)" "half-way" \
    'cp "$ws" "$REAL/.$name.tmp.$$" && mv -f "$REAL/.$name.tmp.$$" "$st"' 'cp "$ws" "$st"'
brk "temp file left after a failed save" "half-way" \
    '{ rm -f "$REAL/.$name.tmp.$$"; echo "ERROR: could not save' '{ echo "ERROR: could not save'
# ---- fail closed
brk "unreadable store file ignored" "cannot be read" \
    '[ -f "$st" ] && [ ! -L "$st" ] && [ -r "$st" ] || { echo "ERROR: $st is not a readable plain file" >&2; bad=1; continue; }' ':'
brk "symlink in the store followed" "symlink" \
    '[ -f "$st" ] && [ ! -L "$st" ] && [ -r "$st" ]' '[ -f "$st" ] && [ -r "$st" ]'
brk "a failed copy still exits 0" "cannot be read" \
    '[ "$bad" = 0 ] || { echo "ERROR: memory $CMD incomplete (see above)" >&2; exit 2; }' ':'
brk "relative store path accepted (JENKINS_HOME unset)" "usage" \
    '[[ "$DIR" == /?* ]] || die' ': || die'
brk "'..' accepted in the store path" "usage" \
    '[[ "/$DIR/" != *"/../"* ]] || die' ': || die'
brk "unknown command accepted" "usage" \
    'case $CMD in restore|save) ;; *) die' 'case $CMD in *) ;; xx) die'
brk "store inside the workspace accepted" "inside the workspace" \
    'case "$REAL/" in "$WS/"*) die' 'case "$REAL/" in "$WS/NEVER"*) die'
brk "restore not atomic (written straight into the workspace file)" "half-way" \
    'cp "$st" "$ws.restore.$$" && mv -f "$ws.restore.$$" "$ws"' 'cp "$st" "$ws"'
brk "temp file left after a failed restore" "half-way" \
    '|| { rm -f "$ws.restore.$$"; echo "ERROR: could not copy' '|| { echo "ERROR: could not copy'
brk "save moves the file INTO a folder in the store" "folder where a store file belongs" \
    'if { [ -e "$st" ] || [ -L "$st" ]; } && { [ ! -f "$st" ] || [ -L "$st" ]; }; then' 'if false; then'
brk "store not writable not caught" "cannot be made" \
    '[ -w "$REAL" ] && [ -r "$REAL" ] || die' ': || die'
brk "store folder that cannot be made ignored" "cannot be made" \
    'mkdir -m 700 "$DIR" 2>/dev/null || die "cannot make the store folder $DIR"' 'mkdir -m 700 "$DIR" 2>/dev/null || true'

echo
echo "watch-state breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
