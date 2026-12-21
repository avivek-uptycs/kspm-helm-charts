#!/usr/bin/env bash
# =============================================================================
# watch-state.sh – review item H2 part 2: Helm-PR-watch's memory lives OUTSIDE its workspace, so a wiped workspace
# (new node, "Wipe Out Current Workspace", disk cleanup) does not make it forget what it already started.
#
# The memory files (written by the scripts the watcher runs, in its workspace):
#   .cache/pr-watch/state                  pr-watch.sh     PR commits already started   (lost: every open PR re-tested)
#   .cache/merge-watch/state               merge-watch.sh  merged PRs already handled   (lost: rebuilt from the catalog)
#   .cache/pr-watch/ai-drafts-started.txt  ai-draft-check  AI drafts already checked    (lost: every draft re-checked)
#   .cache/pr-watch/ai-fired.txt           ai-agent-fire   PRs the cloud agent was started for (lost: the agent is
#                                                          started AGAIN for every PR – agent runs, duplicate drafts)
#
#   restore <store dir>  first thing in a watcher run: copy each file the store has into the workspace (the store is
#                        the truth: it is saved at the end of every run). A file the store does not have yet is left
#                        as it is in the workspace (first run after this was switched on: saved at the end). The store
#                        folder is made (mode 700) if missing. Any doubt -> exit 2: the watcher must NOT run on with a
#                        memory it could not read (it would start things twice) – it goes red, nothing is started.
#   save <store dir>     at the end of every run (only when restore worked – else a stale workspace copy could
#                        overwrite good memory): copy each workspace file to the store, atomically (temporary file in
#                        the store folder, then mv – a crash leaves the old or the new file, never half of one). A file
#                        missing in the workspace never deletes the store's copy. Failure -> exit 2 (watcher: UNSTABLE).
#
# Runs on the agent itself (the store is on the Jenkins machine, not inside the tool image). Needs only cp, mv, mkdir.
# Usage (repo root = the watcher's workspace):  ci/scripts/watch-state.sh restore|save "$JENKINS_HOME/helm-watch-state"
# Output: one "memory: ..." line per file. Exit codes: 0 ok · 2 usage error or a file could not be copied.
# =============================================================================
set -uo pipefail

# workspace path -> name in the store (fixed list: nothing else is ever copied in or out)
FILES=".cache/pr-watch/state:pr-watch.state
.cache/merge-watch/state:merge-watch.state
.cache/pr-watch/ai-drafts-started.txt:ai-drafts-started.txt
.cache/pr-watch/ai-fired.txt:ai-fired.txt"

die() { echo "ERROR: $*" >&2; exit 2; }
say() { echo "memory: $*"; }

[ $# = 2 ] || die "usage: $0 restore|save <store dir (absolute)>"
CMD=$1; DIR=${2%/}
case $CMD in restore|save) ;; *) die "usage: $0 restore|save <store dir (absolute)> – got '$CMD'" ;; esac
[[ "$DIR" == /?* ]] || die "the store folder must be an absolute path, got '$2' (JENKINS_HOME not set?)"
[[ "/$DIR/" != *"/../"* ]] || die "the store folder must not contain '..', got '$2'"
[ -d .cache ] || mkdir -p .cache || die "cannot make .cache in $(pwd)"
WS=$(cd . && pwd -P)
if [ ! -d "$DIR" ]; then   # made here: only the Jenkins user may read it; an existing folder's mode is left as set
  mkdir -p "$(dirname "$DIR")" 2>/dev/null && mkdir -m 700 "$DIR" 2>/dev/null || die "cannot make the store folder $DIR"
fi
REAL=$(cd "$DIR" 2>/dev/null && pwd -P) || die "cannot open the store folder $DIR"
case "$REAL/" in "$WS/"*) die "the store folder $DIR is inside the workspace – a wiped workspace would lose it" ;; esac
[ -w "$REAL" ] && [ -r "$REAL" ] || die "the store folder $DIR is not readable and writable by $(id -un 2>/dev/null || id -u)"

bad=0
while IFS=: read -r ws name; do
  st="$REAL/$name"
  if [ "$CMD" = restore ]; then
    if [ -e "$st" ] || [ -L "$st" ]; then
      [ -f "$st" ] && [ ! -L "$st" ] && [ -r "$st" ] || { echo "ERROR: $st is not a readable plain file" >&2; bad=1; continue; }
      mkdir -p "$(dirname "$ws")" && cp "$st" "$ws.restore.$$" && mv -f "$ws.restore.$$" "$ws" \
        || { rm -f "$ws.restore.$$"; echo "ERROR: could not copy $st to $ws" >&2; bad=1; continue; }
      say "$ws restored from the store ($(wc -l < "$ws" | tr -d ' ') line(s))"
    elif [ -f "$ws" ]; then
      say "$ws: none in the store yet – the workspace copy is used and saved at the end"
    else
      say "$ws: none (first run, or never written yet)"
    fi
  else
    if { [ -e "$st" ] || [ -L "$st" ]; } && { [ ! -f "$st" ] || [ -L "$st" ]; }; then
      echo "ERROR: $st is not a plain file – not overwritten" >&2; bad=1
    elif [ -f "$ws" ]; then
      cp "$ws" "$REAL/.$name.tmp.$$" && mv -f "$REAL/.$name.tmp.$$" "$st" \
        || { rm -f "$REAL/.$name.tmp.$$"; echo "ERROR: could not save $ws to $st" >&2; bad=1; continue; }
      say "$ws saved ($(wc -l < "$st" | tr -d ' ') line(s))"
    else
      say "$ws: not in the workspace – the store's copy (if any) is kept"
    fi
  fi
done <<<"$FILES"
[ "$bad" = 0 ] || { echo "ERROR: memory $CMD incomplete (see above)" >&2; exit 2; }
exit 0
