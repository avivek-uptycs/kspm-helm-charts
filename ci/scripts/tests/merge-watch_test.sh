#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/merge-watch.sh (piece 9 – which merged PRs still need their tests added to the suite)
#
# Never touches GitHub: a small local fake "uptycslabs" repo (bare git repo) gets merges on main, and the closed-PR
# list GitHub would return is written as a JSON file (PULLS_JSON). The script runs in a fresh clone (= the watcher's
# Jenkins workspace).
#
# Run (repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/merge-watch_test.sh
# One test: add a part of its name, e.g.  ... merge-watch_test.sh "first run"
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/merge-watch.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
SCRIPT=${RUN_SCRIPT:-$REPO/ci/scripts/merge-watch.sh}   # RUN_SCRIPT: a broken copy (merge-watch_breaks.sh)
PASS=0; FAILN=0; FAILED=()
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT
export HOME="$TMPROOT/home"; mkdir -p "$HOME"
git config --global user.name "Fake Developer"; git config --global user.email dev@example.com
git config --global safe.directory '*'; git config --global init.defaultBranch main
git config --global advice.detachedHead false

SLUG=uptycslabs/kspm-helm-charts
new_world() {
  UP="$TMPROOT/up-$RANDOM$RANDOM.git"; git init -q --bare "$UP"
  DEV="$TMPROOT/dev-$RANDOM$RANDOM"; git init -q "$DEV"
  ( cd "$DEV" && mkdir -p charts && echo base > charts/f && git add -A && git commit -qm "base" \
      && git push -q "file://$UP" HEAD:refs/heads/main ) || fail_if "test setup: base repo"
  WS="$TMPROOT/ws-$RANDOM$RANDOM"; git clone -q "file://$UP" "$WS"
  PULLS="$TMPROOT/pulls-$RANDOM.json"; echo '[]' > "$PULLS"
  STATEF="$WS/.cache/merge-watch/state"
}
# merge <N>: a "Merge pull request #N" commit lands on main; prints its sha
merge() {
  ( cd "$DEV" && echo "$1 $RANDOM" >> charts/f && git commit -qam "Merge pull request #$1 from dev/b$1" \
      && git push -q "file://$UP" HEAD:refs/heads/main ) >/dev/null 2>&1 || { fail_if "test setup: merge $1"; return; }
  git -C "$DEV" rev-parse HEAD
}
# offmain <N>: a commit that is NOT on main (pushed elsewhere); prints its sha
offmain() {
  ( cd "$DEV" && git checkout -q -b "x$1" && echo "x $RANDOM" >> charts/f && git commit -qam "side $1" \
      && git push -q "file://$UP" "HEAD:refs/heads/side$1" && git checkout -q main ) >/dev/null 2>&1 || fail_if "test setup: side $1"
  git -C "$DEV" rev-parse "x$1"
}
# list "<N> <merge sha|null> <merged|closed> [merged_at] [base] [title]" ...: the JSON GitHub would return
list() {
  local e out="[" sep="" n sha st at base title m ms
  for e in "$@"; do
    read -r n sha st at base title <<<"$e"
    [ "$st" = merged ] && m="\"${at:-2026-12-19T10:00:00Z}\"" || m=null
    [ "$sha" = null ] && ms=null || ms="\"$sha\""
    out+="$sep{\"number\":$n,\"state\":\"closed\",\"title\":\"${title:-PR $n title}\",\"base\":{\"ref\":\"${base:-main}\"},\"merged_at\":$m,\"merge_commit_sha\":$ms}"
    sep=","
  done
  echo "$out]" > "$PULLS"
}
run() { OUT=$(cd "$WS" && env REPO_URL="${URL:-file://$UP}" REPO_SLUG=$SLUG PULLS_JSON="$PULLS" ${MAXS:+MAX_START=$MAXS} "$SCRIPT" "$@" 2>&1); RC=$?; }
mark() { (cd "$WS" && "$SCRIPT" mark "$@") > /dev/null 2>&1 || fail_if "mark $* failed"; }
baseline() { list; run plan; [ "$RC" = 0 ] || fail_if "test setup: first (baseline) run failed: $OUT"; }
merged_lines() { grep -c '^MERGED ' <<<"$OUT"; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_merged()  { [ "$(merged_lines)" = "$1" ] || ERR+="  - expected $1 MERGED line(s), got $(merged_lines)"$'\n'; }
want_state()   { grep -qxF -- "$1" "$STATEF" 2>/dev/null || ERR+="  - state should have the line: $1 (has: $(tr '\n' ';' < "$STATEF" 2>/dev/null))"$'\n'; }
want_no_state(){ ! grep -q -- "^$1 " "$STATEF" 2>/dev/null || ERR+="  - state must not have PR $1"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; MAXS=""; URL=""
  new_world; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
       echo "  Output (last 15 lines):"; tail -15 <<<"$OUT" | sed 's/^/    | /'; fi
  rm -rf "$UP" "$WS" "$DEV" "$PULLS"
}

# ---------------------------------------------------------------- first run
t_first_baseline() {
  local a b; a=$(merge 10); b=$(merge 11)
  list "10 $a merged 2026-12-01T00:00:00Z" "11 $b merged 2026-12-02T00:00:00Z"
  run plan
  want_rc 0; want_merged 0; want_text "first run: 2 merged PR(s) remembered as already handled (baseline)"
  want_state "10 $a baseline"; want_state "11 $b baseline"
}
t "first run: merges made before the watcher existed are remembered, none started" \
  "merge-watch.sh plan with no .cache/merge-watch/state" t_first_baseline

t_first_empty() {
  local a; list; run plan
  want_rc 0; want_merged 0; [ -f "$STATEF" ] || fail_if "state file must exist after the first run (else every run is a first run)"
  a=$(merge 12); list "12 $a merged"; run plan
  want_rc 0; want_merged 1; want_text "MERGED pr/12 $a PR 12 title"
}
t "first run with no merged PRs: state file created, the next merge IS started" \
  "merge-watch.sh plan twice, a merge in between" t_first_empty

# ---------------------------------------------------------------- normal
t_new_merge() {
  local a; baseline; a=$(merge 70); list "70 $a merged 2026-12-19T10:00:00Z main Add node selector"
  run plan
  want_rc 0; want_merged 1; want_text "MERGED pr/70 $a Add node selector"; want_text "# 1 run(s) to start"
  want_no_state 70
}
t "new merge after the baseline -> one MERGED line with the merge commit and title (not remembered yet)" \
  "merge a PR, list it as merged, plan" t_new_merge

t_not_marked_again() {
  local a; baseline; a=$(merge 70); list "70 $a merged"
  run plan; want_merged 1
  run plan; want_merged 1; want_no_state 70
}
t "nothing lost: a merge whose start was not marked is offered again" \
  "plan twice without mark" t_not_marked_again

t_marked_once() {
  local a; baseline; a=$(merge 70); list "70 $a merged"
  run plan; want_merged 1; mark 70 "$a"
  run plan; want_rc 0; want_merged 0; want_text "PR #70: started before – nothing to do"; want_state "70 $a started"
}
t "no duplicate: a marked merge is never started again" \
  "plan, mark 70 <sha>, plan" t_marked_once

t_baseline_again() {
  local a; a=$(merge 10); list "10 $a merged"; run plan
  run plan; want_rc 0; want_merged 0; want_text "PR #10: baseline before – nothing to do"
}
t "baseline PR listed again -> nothing to do" "plan twice with the same list" t_baseline_again

t_never_forgets() {
  local a; baseline; a=$(merge 70); list "70 $a merged"; run plan; mark 70 "$a"
  list; run plan; want_state "70 $a started"
  list "70 $a merged"; run plan; want_merged 0
}
t "merged PRs are never forgotten (one that drops out of the API window and comes back is not restarted)" \
  "mark 70, plan with an empty list, plan with 70 listed again" t_never_forgets

t_closed_ignored() {
  local a; baseline; a=$(merge 70); list "71 null closed" "72 $a closed"
  run plan; want_rc 0; want_merged 0; want_no_state 71; want_no_state 72
}
t "closed but not merged PRs are ignored" "list PRs with merged_at null" t_closed_ignored

t_other_base() {
  local a; baseline; a=$(merge 70); list "70 $a merged 2026-12-19T10:00:00Z release-1"
  run plan; want_rc 0; want_merged 0
}
t "merged into another branch than main -> ignored" "list PR with base release-1" t_other_base

t_not_on_main() {
  local a b; baseline; a=$(offmain 70); list "70 $a merged"
  run plan; want_rc 0; want_merged 0; want_text "merge commit ${a:0:7} is not on main yet – tried again next time"; want_no_state 70
  b=$(merge 70); list "70 $b merged"; run plan; want_merged 1; want_text "MERGED pr/70 $b"
}
t "merge commit not on main yet -> not started, not remembered; started once it is on main" \
  "list a PR whose merge_commit_sha is on another branch" t_not_on_main

t_no_merge_sha() {
  baseline; list "70 null merged"
  run plan; want_rc 0; want_merged 0; want_text "PR #70 is merged but has no merge commit yet"; want_no_state 70
}
t "merged_at set but merge_commit_sha null -> warned, tried again next time" \
  "list a merged PR with merge_commit_sha null" t_no_merge_sha

t_oldest_first() {
  local a b c; baseline; a=$(merge 71); b=$(merge 72); c=$(merge 73)
  list "73 $c merged 2026-12-19T12:00:00Z" "71 $a merged 2026-12-19T10:00:00Z" "72 $b merged 2026-12-19T11:00:00Z"
  run plan; want_merged 3
  [ "$(grep '^MERGED' <<<"$OUT" | awk '{print $2}' | tr '\n' ' ')" = "pr/71 pr/72 pr/73 " ] \
    || fail_if "MERGED lines must be oldest merge first (pr/71 pr/72 pr/73)"
}
t "several merges -> oldest merge first (catalog and suite grow in merge order)" \
  "list 3 merged PRs in mixed order" t_oldest_first

t_max_start() {
  local a b c; baseline; a=$(merge 71); b=$(merge 72); c=$(merge 73)
  list "71 $a merged 2026-12-19T10:00:00Z" "72 $b merged 2026-12-19T11:00:00Z" "73 $c merged 2026-12-19T12:00:00Z"
  MAXS=2; run plan; want_merged 2; want_text "PR #73: waits for the next run (at most 2 starts per run)"
  mark 71 "$a"; mark 72 "$b"; run plan; want_merged 1; want_text "MERGED pr/73 $c"
}
t "MAX_START: at most N per run, the rest on the next run" "MAX_START=2 with 3 merges" t_max_start

t_title_clean() {
  local a; baseline; a=$(merge 70)
  printf '[{"number":70,"state":"closed","title":"a\\tb\\nc","base":{"ref":"main"},"merged_at":"2026-12-19T10:00:00Z","merge_commit_sha":"%s"}]' "$a" > "$PULLS"
  run plan; want_merged 1; want_text "MERGED pr/70 $a a b c"
}
t "title with tab / newline -> one clean line" "title \"a\\tb\\nc\"" t_title_clean

# ---------------------------------------------------------------- errors: nothing started, state unchanged
t_api_error() {
  local a before; baseline; a=$(merge 70); list "70 $a merged"; before=$(cat "$STATEF")
  echo '{"message":"API rate limit exceeded"}' > "$PULLS"
  run plan; want_rc 2; want_merged 0; want_text "not what GitHub returns"; want_text "rate limit"
  [ "$(cat "$STATEF")" = "$before" ] || fail_if "state must be unchanged after an API error"
}
t "GitHub error object (rate limit) -> exit 2, nothing started, state unchanged" \
  "PULLS_JSON = {\"message\":...}" t_api_error

t_not_json() {
  baseline; echo '<html>busy</html>' > "$PULLS"; run plan; want_rc 2; want_merged 0
  echo '' > "$PULLS"; run plan; want_rc 2
}
t "answer that is not JSON / empty -> exit 2 (never read as 'nothing merged')" "PULLS_JSON = html / empty" t_not_json

t_first_run_error() {
  echo '{"message":"Bad credentials"}' > "$PULLS"; run plan; want_rc 2
  [ ! -f "$STATEF" ] || fail_if "a failed first run must not create the state (else the baseline is skipped)"
}
t "first run with an API error -> no state written (the next run is still the baseline run)" \
  "first plan with an error answer" t_first_run_error

t_fetch_fails() {
  local a before; baseline; a=$(merge 70); list "70 $a merged"; before=$(cat "$STATEF")
  URL="file://$TMPROOT/does-not-exist.git"; run plan
  want_rc 2; want_merged 0; want_text "could not fetch main"
  [ "$(cat "$STATEF")" = "$before" ] || fail_if "state must be unchanged when main cannot be fetched"
}
t "main cannot be fetched -> exit 2, nothing started, state unchanged" "REPO_URL to a missing repo" t_fetch_fails

t_broken_state() {
  local a; baseline; a=$(merge 70); printf 'garbage line\n70 %s started\n' "$a" > "$STATEF"; list "70 $a merged"
  run plan; want_rc 0; want_merged 0; want_text "WARNING: ignored a broken line"
}
t "broken state line -> warned and ignored, good lines still used" "state with a garbage line" t_broken_state

t_mark_keeps_others() {
  local a; a=$(merge 10); list "10 $a merged"; run plan
  mark 70 0123456789abcdef0123456789abcdef01234567
  want_state "10 $a baseline"; want_state "70 0123456789abcdef0123456789abcdef01234567 started"
}
t "mark keeps the other PRs in the state" "mark after a baseline" t_mark_keeps_others

t_usage() {
  run; want_rc 2
  run plan extra; want_rc 2
  run mark 70; want_rc 2
  run mark 070 0123456789abcdef0123456789abcdef01234567; want_rc 2
  run mark 70 0123456789ABCDEF0123456789abcdef01234567; want_rc 2
  run mark 70 xyz; want_rc 2
  MAXS=0; run plan; want_rc 2
  MAXS=abc; run plan; want_rc 2
  MAXS=""; URL="-oProxyCommand=x"; run plan; want_rc 2
  [ ! -f "$STATEF" ] || [ ! -s "$STATEF" ] || fail_if "usage errors must not write state"
}
t "usage errors -> exit 2 (no args, extra args, bad PR number / sha, bad MAX_START, REPO_URL starting with -)" \
  "merge-watch.sh / mark 070 ... / MAX_START=0" t_usage

echo
echo "merge-watch tests: $PASS passed, $FAILN failed"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
