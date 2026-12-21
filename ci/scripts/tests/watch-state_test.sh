#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/watch-state.sh (review item H2 part 2 – Helm-PR-watch's memory kept outside its workspace)
#
# Each test makes a fake watcher workspace and a fake store folder ($JENKINS_HOME/helm-watch-state) in a temp folder.
# Run (repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/watch-state_test.sh
# One test: add a part of its name, e.g.  ... watch-state_test.sh "wiped"
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/watch-state.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
SCRIPT=${RUN_SCRIPT:-$REPO/ci/scripts/watch-state.sh}   # RUN_SCRIPT: a broken copy (watch-state_breaks.sh)
PASS=0; FAILN=0; FAILED=()
TMPROOT=$(mktemp -d); trap 'chmod -R u+rwx "$TMPROOT" 2>/dev/null; rm -rf "$TMPROOT"' EXIT

PW=.cache/pr-watch/state; MW=.cache/merge-watch/state; AD=.cache/pr-watch/ai-drafts-started.txt; AF=.cache/pr-watch/ai-fired.txt
fail_if() { ERR+="  - $1"$'\n'; }
# ws <path> <content>: a file in the fake workspace
ws() { mkdir -p "$(dirname "$WS/$1")"; printf '%s\n' "$2" > "$WS/$1"; }
# st <name> <content>: a file in the fake store
st() { mkdir -p "$STORE"; printf '%s\n' "$2" > "$STORE/$1"; }
run() { OUT=$(cd "$WS" && "$SCRIPT" "$@" 2>&1); RC=$?; }
rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
has() { grep -qF -- "$1" <<<"$OUT" || fail_if "output must contain: $1 ($2)"; }
same() { [ "$(cat "$1" 2>/dev/null)" = "$2" ] || fail_if "$1 must be '$2' ($3), got '$(cat "$1" 2>/dev/null)'"; }
t() {
  local name=$1 fn=$2
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""
  T=$(mktemp -d "$TMPROOT/t.XXXXXX"); WS=$T/ws; STORE=$T/jenkins/helm-watch-state; mkdir -p "$WS"
  "$fn"
  if [ -z "$ERR" ]; then echo "PASS  $name"; PASS=$((PASS + 1))
  else
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/watch-state_test.sh '$name'"
    echo "  Output (last 20 lines):"; tail -20 <<<"$OUT" | sed 's/^/    | /'; FAILN=$((FAILN + 1)); FAILED+=("$name")
  fi
}

# ---------------------------------------------------------------- normal ---
# Situation: a normal run – the store has all 4 files, the workspace has older copies.
# Expect: restore makes every workspace file equal to the store's (the store is the truth), exit 0.
n_restore() {
  st pr-watch.state "66 aaa"; st merge-watch.state "61 bbb started"; st ai-drafts-started.txt "66 ccc"; st ai-fired.txt "66 ddd 1 t -"
  ws $PW "old"; ws $MW "old"; ws $AD "old"; ws $AF "old"
  run restore "$STORE"; rc 0 "all restored"
  same "$WS/$PW" "66 aaa" "pr-watch"; same "$WS/$MW" "61 bbb started" "merge-watch"; same "$WS/$AD" "66 ccc" "drafts"; same "$WS/$AF" "66 ddd 1 t -" "fired"
  has "memory: $PW restored from the store (1 line(s))" "said per file"
}
t "[normal] restore: the store's 4 memory files replace the workspace's copies" n_restore
# Situation: end of a run – the scripts wrote new lines.  Expect: save copies all 4 into the store.
n_save() {
  ws $PW "66 aaa"; ws $MW "61 bbb started"; ws $AD "66 ccc"; ws $AF "66 ddd 1 t -"; st pr-watch.state "old"
  run save "$STORE"; rc 0 "all saved"
  same "$STORE/pr-watch.state" "66 aaa" "overwritten"; same "$STORE/merge-watch.state" "61 bbb started" "new"
  same "$STORE/ai-drafts-started.txt" "66 ccc" "new"; same "$STORE/ai-fired.txt" "66 ddd 1 t -" "new"
  [ -z "$(find "$STORE" -name '.*tmp*')" ] || fail_if "no temporary file may stay in the store"
}
t "[normal] save: the workspace's 4 memory files go to the store, no temporary file left" n_save
# THE point of H2: the workspace is wiped between two runs.
n_wiped() {
  ws $PW "66 aaa"; ws $MW "61 bbb started"; ws $AF "66 ddd 1 t -"; run save "$STORE"; rc 0 "save"
  rm -rf "$WS"; mkdir -p "$WS"                                       # wiped workspace (new node / Wipe Out)
  run restore "$STORE"; rc 0 "restore"
  same "$WS/$PW" "66 aaa" "pr-watch memory back"; same "$WS/$MW" "61 bbb started" "merge-watch memory back"
  same "$WS/$AF" "66 ddd 1 t -" "agent-fired memory back (else the cloud agent is started again for every PR)"
}
t "[normal] workspace wiped between two runs -> restore brings the whole memory back" n_wiped
# Situation: first run after H2 part 2 is switched on: no store yet, the workspace has its memory.
# Expect: restore keeps the workspace copy (never empties it), makes the store folder (mode 700); save fills it.
n_first() {
  ws $PW "66 aaa"; ws $MW "61 bbb started"
  run restore "$STORE"; rc 0 "first run"
  same "$WS/$PW" "66 aaa" "workspace copy kept"; has "none in the store yet – the workspace copy is used and saved at the end" "said"
  has "memory: $AD: none (first run, or never written yet)" "missing in both said"
  [ -d "$STORE" ] || fail_if "the store folder must be made"
  [ "$(stat -c %a "$STORE" 2>/dev/null)" = 700 ] || fail_if "the store folder must be mode 700 (only the Jenkins user), got $(stat -c %a "$STORE")"
  [ ! -e "$WS/$AD" ] || fail_if "a file in neither place must not be made up"
  run save "$STORE"; rc 0 "save"; same "$STORE/pr-watch.state" "66 aaa" "saved"
}
t "[normal] first run (no store yet) -> workspace copy kept, store made with mode 700, filled by save" n_first
# Expect: a file the workspace no longer has never deletes the store's copy.
n_keep() { st ai-fired.txt "66 ddd"; ws $PW "x"; run save "$STORE"; rc 0 "save"
  same "$STORE/ai-fired.txt" "66 ddd" "store copy kept"; has "memory: $AF: not in the workspace – the store's copy (if any) is kept" "said"; }
t "[normal] save: a file missing in the workspace never deletes the store's copy" n_keep
# Expect: an empty memory file is memory too (restored / saved as empty, not skipped).
n_empty() { st merge-watch.state ""; : > "$STORE/merge-watch.state"; ws $MW "stale"; run restore "$STORE"; rc 0 "restore"
  [ -f "$WS/$MW" ] && [ ! -s "$WS/$MW" ] || fail_if "an empty store file must make the workspace file empty"; }
t "[edge] an empty memory file in the store is restored as empty" n_empty
# Expect: a trailing slash in the store path is fine; only the 4 known files are copied.
n_only4() { ws $PW "a"; ws .cache/pr-watch/pulls.json "[]"; ws .cache/other "x"; run save "$STORE/"; rc 0 "save"
  [ "$(find "$STORE" -type f | wc -l)" = 1 ] || fail_if "only the 4 memory files may go to the store, got: $(ls -A "$STORE")"
  st junk.txt "x"; run restore "$STORE"; [ ! -e "$WS/junk.txt" ] && [ ! -e "$WS/.cache/junk.txt" ] || fail_if "an unknown store file must not be copied in"; }
t "[edge] only the 4 memory files are copied (pulls.json, other files and unknown store files are not); trailing / ok" n_only4

# ------------------------------------------------------------- negative ---
# Fail closed: the watcher must not run on with a memory it could not read.
x_usage() {
  run; rc 2 "no args"; run restore; rc 2 "no dir"; run load "$STORE"; rc 2 "unknown command"
  run restore relative/dir; rc 2 "relative dir"; has "must be an absolute path" "said"
  run restore ""; rc 2 "empty dir (JENKINS_HOME not set)"
  run restore "/tmp/../$STORE"; rc 2 "'..'"
}
t "[negative] usage: no / unknown command, relative or empty store path (JENKINS_HOME unset), '..' -> exit 2" x_usage
x_inside() { run restore "$WS/state-store"; rc 2 "store inside the workspace"; has "is inside the workspace" "said"
  run save "$WS"; rc 2 "store = the workspace"; }
t "[negative] store folder inside the workspace (lost with it) -> exit 2" x_inside
x_unreadable() {
  [ "$(id -u)" = 0 ] && { echo "  (skipped as root)"; return; }
  st pr-watch.state "66 aaa"; chmod 000 "$STORE/pr-watch.state"; ws $PW "old"
  run restore "$STORE"; rc 2 "a store file cannot be read"; has "is not a readable plain file" "said"
  same "$WS/$PW" "old" "the workspace file is not touched by a failed copy"
}
t "[negative] a store file that cannot be read -> exit 2 (watcher red, nothing started), workspace file untouched" x_unreadable
x_notfile() { mkdir -p "$STORE/ai-fired.txt"; run restore "$STORE"; rc 2 "a folder in place of a file"
  ln -s /etc/passwd "$STORE/pr-watch.state" 2>/dev/null; rm -rf "$STORE/ai-fired.txt"; run restore "$STORE"; rc 2 "a link in place of a file"
  [ ! -e "$WS/$PW" ] || fail_if "a link must not be followed into the workspace"; }
t "[negative] a folder or a symlink in place of a store file -> exit 2, nothing copied" x_notfile
x_nodir() {
  [ "$(id -u)" = 0 ] && { echo "  (skipped as root)"; return; }
  mkdir -p "$T/ro"; chmod 500 "$T/ro"; run restore "$T/ro/helm-watch-state"; rc 2 "store cannot be made"; has "cannot make the store folder" "said"
  mkdir -p "$STORE"; chmod 500 "$STORE"; ws $PW "a"
  run restore "$STORE"; rc 2 "store not writable: red at the START (else the run starts things it cannot remember)"
  has "is not readable and writable" "said"
  run save "$STORE"; rc 2 "store not writable"; chmod 700 "$STORE"
}
t "[negative] store folder cannot be made / is not writable -> exit 2" x_nodir
x_savefail() {
  [ "$(id -u)" = 0 ] && { echo "  (skipped as root)"; return; }
  st pr-watch.state "good"; ws $PW "new"; ws $MW "m"; chmod 000 "$WS/$PW"
  run save "$STORE"; rc 2 "a workspace file cannot be read"; has "could not save $PW" "said"
  same "$STORE/pr-watch.state" "good" "the store's good copy is kept (atomic: never half a file)"
  same "$STORE/merge-watch.state" "m" "the other files are still saved"
  [ -z "$(find "$STORE" -name '.*tmp*')" ] || fail_if "no temporary file may stay after a failed save"
}
t "[negative] save fails for one file -> exit 2, store keeps its good copy, the others saved, no temp file" x_savefail
# Situation: the copy dies half-way (disk full): a fake cp writes half a file, then fails.
# Expect: the store still has its whole good copy (written to a temp file, then mv), no temp file stays, exit 2.
x_halfcopy() {
  mkdir -p "$T/bin"; printf '#!/bin/sh
for a; do last=$a; done
echo HALF > "$last"; exit 1
' > "$T/bin/cp"; chmod +x "$T/bin/cp"
  st pr-watch.state "good"; ws $PW "new"
  OUT=$(cd "$WS" && PATH="$T/bin:$PATH" "$SCRIPT" save "$STORE" 2>&1); RC=$?
  rc 2 "the copy failed"; same "$STORE/pr-watch.state" "good" "never half a file in the store (atomic save)"
  [ -z "$(find "$STORE" -name '.*tmp*')" ] || fail_if "the half-written temp file must be removed, got: $(ls -A "$STORE")"
  OUT=$(cd "$WS" && PATH="$T/bin:$PATH" "$SCRIPT" restore "$STORE" 2>&1); RC=$?
  rc 2 "restore copy failed"; same "$WS/$PW" "new" "never half a file in the workspace either"
  [ -z "$(find "$WS/.cache" -name '*.restore.*')" ] || fail_if "the half-written restore temp file must be removed"
}
t "[negative] copy dies half-way (disk full) -> store / workspace keep their whole file, no temp file, exit 2" x_halfcopy
x_dirsave() { mkdir -p "$STORE/ai-fired.txt"; ws $AF "66 ddd"; ws $PW "a"; run save "$STORE"; rc 2 "a folder where a store file belongs"
  has "is not a plain file – not overwritten" "said"; [ -z "$(ls -A "$STORE/ai-fired.txt")" ] || fail_if "nothing may be moved INTO that folder"
  same "$STORE/pr-watch.state" "a" "the other files are still saved"; }
t "[negative] save: a folder where a store file belongs -> exit 2, nothing moved into it, the others saved" x_dirsave

echo
echo "watch-state tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
