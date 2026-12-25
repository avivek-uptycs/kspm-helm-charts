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
  catalog "1"   # the catalog the workspace checkout has (no state file -> merge-watch rebuilds its memory from it)
}
# catalog "<feature prs>" ["<not_features prs>"]: write the workspace's ci/features/catalog.yaml listing those PRs
catalog() {
  local p; mkdir -p "$WS/ci/features"
  { echo "features:"; echo "  - id: k8sosquery.image"; echo "    prs: [$(echo "$1" | tr ' ' ',')]"
    echo "not_features:"; for p in ${2:-}; do echo "  - {pr: $p, reason: docs only}"; done; } > "$WS/ci/features/catalog.yaml"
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
  catalog "10 11"; run plan
  want_rc 0; want_merged 0
  want_text "WARNING: no state file – memory rebuilt from the catalog ci/features/catalog.yaml: 2 merged PR(s) listed there = already handled (baseline), 0 not listed = to start"
  want_state "10 $a baseline"; want_state "11 $b baseline"
}
t "first run: merges the catalog lists (made before the watcher existed) are remembered, none started" \
  "merge-watch.sh plan with no .cache/merge-watch/state, catalog prs [10, 11]" t_first_baseline

t_first_empty() {
  local a; list; run plan
  want_rc 0; want_merged 0; [ -f "$STATEF" ] || fail_if "state file must exist after the first run (else every run is a first run)"
  a=$(merge 12); list "12 $a merged"; run plan
  want_rc 0; want_merged 1; want_text "MERGED pr/12 $a PR 12 title"
}
t "first run with no merged PRs: state file created, the next merge IS started" \
  "merge-watch.sh plan twice, a merge in between" t_first_empty

# ---------------------------------------------------------------- H2: state lost (workspace wiped) -> rebuilt from the catalog
# Before H2 a missing state file meant "first run": every merged PR became baseline, so merges made while the state was
# lost were never started (silently). Now only what the catalog lists is baseline; the rest is started.
t_wipe() {
  local a b; a=$(merge 10); list "10 $a merged 2026-12-01T00:00:00Z"; catalog "10"; run plan; want_rc 0; want_merged 0
  b=$(merge 70); rm -rf "$WS/.cache"          # PR 70 merged, then the workspace is wiped before the watcher saw it
  list "10 $a merged 2026-12-01T00:00:00Z" "70 $b merged 2026-12-19T10:00:00Z main Add node selector"; run plan
  want_rc 0; want_merged 1; want_text "MERGED pr/70 $b Add node selector"; want_no_text "MERGED pr/10 "
  want_text "WARNING: no state file – memory rebuilt from the catalog ci/features/catalog.yaml: 1 merged PR(s) listed there = already handled (baseline), 1 not listed = to start"
  want_state "10 $a baseline"; want_no_state 70
  mark 70 "$b"; run plan; want_rc 0; want_merged 0; want_no_text "WARNING: no state file"
}
t "[H2] workspace wiped, PR 70 merged meanwhile (not in catalog) -> PR 70 STARTED, catalogued PR 10 baseline, WARNING printed; once marked never again" \
  "merge-watch.sh plan; rm -rf .cache; merge 70; plan" t_wipe

t_wipe_notfeat() {
  local a b; a=$(merge 20); b=$(merge 21); list "20 $a merged" "21 $b merged"; catalog "1" "20 21"; run plan
  want_rc 0; want_merged 0; want_state "20 $a baseline"; want_state "21 $b baseline"
}
t "[H2] no state: PRs in not_features count as handled (baseline, not started)" \
  "catalog not_features [20, 21], no state" t_wipe_notfeat

t_wipe_partial() {
  local a b c; a=$(merge 30); b=$(merge 31); c=$(merge 32)
  list "30 $a merged 2026-12-01T00:00:00Z" "31 $b merged 2026-12-02T00:00:00Z" "32 $c merged 2026-12-03T00:00:00Z"; catalog "1 31"
  run plan; want_rc 0; want_merged 2; want_text "MERGED pr/30 $a"; want_text "MERGED pr/32 $c"; want_no_text "MERGED pr/31 "
  want_state "31 $b baseline"
}
t "[H2] no state: only the catalog decides – listed PR 31 baseline, unlisted 30 + 32 started (oldest first)" \
  "catalog prs [1, 31], merges 30 31 32" t_wipe_partial

t_wipe_max() {
  local a b c; a=$(merge 40); b=$(merge 41); c=$(merge 42); MAXS=1
  list "40 $a merged 2026-12-01T00:00:00Z" "41 $b merged 2026-12-02T00:00:00Z" "42 $c merged 2026-12-03T00:00:00Z"
  run plan; want_rc 0; want_merged 1; want_text "MERGED pr/40 $a"; [ -f "$STATEF" ] || fail_if "state file must be written after the rebuild"
  mark 40 "$a"; run plan; want_rc 0; want_merged 1; want_text "MERGED pr/41 $b"; want_no_text "WARNING: no state file"
  mark 41 "$b"; run plan; want_merged 1; want_text "MERGED pr/42 $c"
}
t "[H2] no state, 3 unlisted merges, MAX_START=1 -> one per run, the others NOT lost (next runs start them)" \
  "MAX_START=1, catalog prs [1], merges 40 41 42" t_wipe_max

t_wipe_offmain() {
  local a; a=$(offmain 50); list "50 $a merged"; run plan
  want_rc 0; want_merged 0; want_text "PR #50: merge commit ${a:0:7} is not on main yet"; want_no_state 50
}
t "[H2] no state, unlisted merge whose commit is not on main yet -> not started, not baseline (tried again later)" \
  "catalog prs [1], PR 50 merge commit on a side branch" t_wipe_offmain

t_cat_missing() {
  local a; a=$(merge 60); list "60 $a merged"; rm -f "$WS/ci/features/catalog.yaml"; run plan
  want_rc 2; want_merged 0; want_text "no state file and no catalog"; [ ! -f "$STATEF" ] || fail_if "no state file may be written (else the next run trusts a guess)"
}
t "[H2][fail-closed] no state and no catalog -> exit 2, nothing started, NO state written" "rm ci/features/catalog.yaml; plan" t_cat_missing

t_cat_broken() {
  local a; a=$(merge 61); list "61 $a merged"; printf 'features: [\n  - id: x\n' > "$WS/ci/features/catalog.yaml"; run plan
  want_rc 2; want_merged 0; want_text "catalog ci/features/catalog.yaml cannot be read"; [ ! -f "$STATEF" ] || fail_if "no state file may be written"
}
t "[H2][fail-closed] no state and a broken catalog YAML -> exit 2, nothing started, NO state written" "catalog.yaml not valid YAML" t_cat_broken

t_cat_empty() {
  local a; a=$(merge 62); list "62 $a merged"; printf 'features: []\n' > "$WS/ci/features/catalog.yaml"; run plan
  want_rc 2; want_merged 0; want_text "lists no PR"; [ ! -f "$STATEF" ] || fail_if "no state file may be written"
}
t "[H2][fail-closed] no state and a catalog that lists no PR -> exit 2 (never 'start every merge'), NO state written" "catalog features: []" t_cat_empty

t_cat_strange() {
  local a; a=$(merge 63); list "63 $a merged"; catalog "1 abc"; run plan
  want_rc 2; want_merged 0; want_text "not numbers: abc"; [ ! -f "$STATEF" ] || fail_if "no state file may be written"
}
t "[H2][fail-closed] no state and a catalog PR entry that is not a number -> exit 2, NO state written" "catalog prs [1, abc]" t_cat_strange

t_state_ignores_catalog() {
  local a; baseline; a=$(merge 64); printf 'features: [\n' > "$WS/ci/features/catalog.yaml"; list "64 $a merged"; run plan
  want_rc 0; want_merged 1; want_text "MERGED pr/64 $a"; want_no_text "WARNING: no state file"
}
t "[H2] state file present -> the catalog is not read (a broken catalog does not stop normal runs)" \
  "baseline, break catalog.yaml, merge 64, plan" t_state_ignores_catalog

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
  local a; a=$(merge 10); list "10 $a merged"; catalog "10"; run plan
  run plan; want_rc 0; want_merged 0; want_text "PR #10: baseline before – nothing to do"
}
t "baseline PR listed again -> nothing to do" "plan twice with the same list (catalog prs [10])" t_baseline_again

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
  local a; a=$(merge 10); list "10 $a merged"; catalog "10"; run plan
  mark 70 0123456789abcdef0123456789abcdef01234567
  want_state "10 $a baseline"; want_state "70 0123456789abcdef0123456789abcdef01234567 started"
}
t "mark keeps the other PRs in the state" "mark after a baseline (catalog prs [10])" t_mark_keeps_others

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

# ---------------------------------------------------------------- reading GitHub (lib/github-list.sh, shared with pr-watch)
# A curl stand-in logs its arguments / stdin and answers FC_CODE / FC_REMAIN / FC_RESET (full cases: pr-watch_test [github]).
FAKECURL="$TMPROOT/fakecurl"
cat > "$FAKECURL" <<'FC'
#!/usr/bin/env bash
h=""; o=""; cfg=""; all="$*"
while [ $# -gt 0 ]; do case $1 in -D) h=$2; shift ;; -o) o=$2; shift ;; --config) cfg=$2; shift ;; esac; shift; done
printf 'ARGV %s\n' "$all" >> "$FC_LOG"
[ "$cfg" != - ] || printf 'STDIN %s\n' "$(cat)" >> "$FC_LOG"
{ printf 'HTTP/2 %s\r\n' "${FC_CODE:-200}"; [ -z "${FC_REMAIN:-}" ] || printf 'x-ratelimit-remaining: %s\r\n' "$FC_REMAIN"; } > "$h"
printf '%s' "${FC_BODY:-[]}" > "$o"; printf '%s' "${FC_CODE:-200}"
FC
chmod +x "$FAKECURL"
ghrun() { LOG="$TMPROOT/fc-$RANDOM.log"; : > "$LOG"
  OUT=$(cd "$WS" && env REPO_URL="file://$UP" REPO_SLUG=$SLUG CURL="$FAKECURL" FC_LOG="$LOG" "$@" "$SCRIPT" plan 2>&1); RC=$?; }
t_gh_token() { ghrun GH_READ_TOKEN=github_pat_11XYZ_secret9; want_rc 0
  grep -qF 'STDIN header = "Authorization: Bearer github_pat_11XYZ_secret9"' "$LOG" || fail_if "the token must reach curl on stdin (--config -)"
  ! grep -qF github_pat_11XYZ_secret9 <<<"$(grep '^ARGV' "$LOG")" || fail_if "the token is in curl's arguments"; }
t "[github] read token goes to curl on stdin only; the closed-PR list is read" "GH_READ_TOKEN=… CURL=<stand-in> plan" t_gh_token
t_gh_limit() { baseline; local before; before=$(cat "$STATEF"); ghrun FC_CODE=403 FC_REMAIN=0; want_rc 2
  want_text "could not list closed PRs from https://api.github.com/repos/uptycslabs/kspm-helm-charts/pulls?state=closed&base=main&sort=updated&direction=desc&per_page=50 (nothing started, state unchanged): GitHub's hourly limit for requests without login (60 requests an hour per IP address) is used up"
  want_merged 0; [ "$(cat "$STATEF")" = "$before" ] || fail_if "state changed after a failed read"; }
t "[github] limit used up -> plain 'hourly limit' reason for closed PRs, nothing started, state unchanged" "FC_CODE=403 FC_REMAIN=0 plan" t_gh_limit

echo
echo "merge-watch tests: $PASS passed, $FAILN failed"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
