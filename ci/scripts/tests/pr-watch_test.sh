#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/pr-watch.sh (P2 – which PR commits need a Helm-automation run)
#
# Never touches GitHub: a local fake "uptycslabs" repo (bare git repo whose main = this checkout incl. uncommitted
# changes) gets PRs pushed as refs/pull/<N>/head, and the PR list GitHub would return is written as a JSON file
# (PULLS_JSON). The script runs in a fresh clone (= the watcher's Jenkins workspace).
#
# Run (repo root):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/pr-watch_test.sh
# One test: add a part of its name, e.g.  ... pr-watch_test.sh "fork"
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/pr-watch.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
SCRIPT=${RUN_SCRIPT:-ci/scripts/pr-watch.sh}   # RUN_SCRIPT: a broken copy (pr-watch_breaks.sh)
PASS=0; FAILN=0; FAILED=()
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT
export HOME="$TMPROOT/home"; mkdir -p "$HOME"
git config --global user.name "Fake Developer"; git config --global user.email dev@example.com
git config --global safe.directory '*'; git config --global init.defaultBranch main
git config --global advice.detachedHead false

SRC="$TMPROOT/src"; mkdir -p "$SRC"
tar -C "$REPO" --exclude=./.debug --exclude=./ci-results --exclude=./.cache -cf - . | tar -C "$SRC" -xf -
( cd "$SRC" && git add -A && { git diff --cached --quiet || git commit -qm "test base"; } )
git clone -q --bare "$SRC" "$TMPROOT/upstream0.git"
git -C "$TMPROOT/upstream0.git" update-ref refs/heads/main "$(git -C "$SRC" rev-parse HEAD)"
git -C "$TMPROOT/upstream0.git" symbolic-ref HEAD refs/heads/main

SLUG=uptycslabs/kspm-helm-charts
new_world() {
  UP="$TMPROOT/up-$RANDOM$RANDOM.git"; cp -r "$TMPROOT/upstream0.git" "$UP"
  WS="$TMPROOT/ws-$RANDOM$RANDOM"; git clone -q --branch main "file://$UP" "$WS"
  DEV="$TMPROOT/dev-$RANDOM$RANDOM"; git clone -q "file://$UP" "$DEV"
  PULLS="$TMPROOT/pulls-$RANDOM.json"; echo '[]' > "$PULLS"
  STATEF="$WS/.cache/pr-watch/state"
}
# pr <N> <function>: developer pushes a new commit (main + <function>) as refs/pull/<N>/head; prints its sha
pr() {
  ( cd "$DEV" && git fetch -q origin && git checkout -q -B "w$1" origin/main && "$2" && git add -A \
      && git commit -q --allow-empty -m "PR $1 $RANDOM" && git push -q -f origin "HEAD:refs/pull/$1/head" ) >/dev/null 2>&1 \
    || { fail_if "test setup: could not push PR $1"; return; }
  git -C "$UP" rev-parse "refs/pull/$1/head"
}
# list "<N> <sha> [fork|branch|nullrepo] [base] [title]" ...: writes the JSON GitHub would return for these open PRs
list() {
  local e out="[" sep="" n sha from base title repo
  for e in "$@"; do
    read -r n sha from base title <<<"$e"
    case "${from:-branch}" in fork) repo='"someone/kspm-helm-charts"' ;; nullrepo) repo=null ;; *) repo="\"$SLUG\"" ;; esac
    out+="$sep{\"number\":$n,\"state\":\"open\",\"title\":\"${title:-PR $n title}\",\"base\":{\"ref\":\"${base:-main}\"},\"head\":{\"sha\":\"$sha\",\"repo\":$( [ "$repo" = null ] && echo null || echo "{\"full_name\":$repo}")}}"
    sep=","
  done
  echo "$out]" > "$PULLS"
}
run() { OUT=$(cd "$WS" && env REPO_URL="file://$UP" REPO_SLUG=$SLUG PULLS_JSON="$PULLS" ${MAXS:+MAX_START=$MAXS} "$SCRIPT" "$@" 2>&1); RC=$?; }
mark() { (cd "$WS" && "$SCRIPT" mark "$@") > /dev/null 2>&1 || fail_if "mark $* failed"; }
starts() { grep -c '^START ' <<<"$OUT"; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_starts()  { [ "$(starts)" = "$1" ] || ERR+="  - expected $1 START line(s), got $(starts)"$'\n'; }
want_state()   { grep -qxF -- "$1" "$STATEF" 2>/dev/null || ERR+="  - state should have the line: $1 (has: $(tr '\n' ';' < "$STATEF" 2>/dev/null))"$'\n'; }
want_no_state(){ ! grep -q -- "^$1 " "$STATEF" 2>/dev/null || ERR+="  - state must not have PR $1"$'\n'; }
fail_if()      { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; MAXS=""
  new_world; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
       echo "  Output (last 15 lines):"; tail -15 <<<"$OUT" | sed 's/^/    | /'; fi
  rm -rf "$UP" "$WS" "$DEV" "$PULLS"
}

grace()   { sed -i 's/terminationGracePeriodSeconds: 10/terminationGracePeriodSeconds: 30/' charts/kubequery/templates/deployment.yaml; }
grace2()  { sed -i 's/terminationGracePeriodSeconds: 10/terminationGracePeriodSeconds: 40/' charts/kubequery/templates/deployment.yaml; }
newtpl()  { printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n' > charts/k8sosquery/templates/new.yaml; }
docs()    { echo note >> charts/kubequery/README.md; echo note >> README.md; }
tests()   { echo "# x" >> charts/k8sosquery/tests/daemonset_test.yaml; echo "*.bak" >> charts/k8sosquery/.helmignore; }
nothing() { true; }

# ================================================================ starting runs

# Situation: one new PR that changes a kubequery template; first watcher run.
# Expect:    exactly one START line: pr/<N>, the full commit, 'branch', the title; not remembered until 'mark'.
test_new_pr() {
  local a; a=$(pr 7 grace); list "7 $a branch main Add grace"
  run plan
  want_rc 0; want_starts 1; want_text "START pr/7 $a branch Add grace"; want_text "# 1 run(s) to start, 1 open PR(s) into main"
  want_no_state 7
}
t "[start] new PR #7 changing a template -> 'START pr/7 <sha> branch <title>', not remembered before mark" \
  "push refs/pull/7/head, PULLS_JSON with PR 7, ci/scripts/pr-watch.sh plan" test_new_pr

# Situation: the run for PR #7 was started (mark), the watcher runs again, PR unchanged.
# Expect:    no START (no duplicate build); says started before.
test_no_duplicate() {
  local a; a=$(pr 7 grace); list "7 $a"
  run plan; mark 7 "$a"; run plan
  want_rc 0; want_starts 0; want_text "# PR #7 @ ${a:0:7}: started before – nothing to do"; want_state "7 $a started"
}
t "[start] PR #7 marked as started, next watcher run -> no START (no duplicate build)" \
  "plan, mark 7 <sha>, plan again" test_no_duplicate

# Situation: START printed but Jenkins could not start the build (no mark); next watcher run.
# Expect:    START again – a commit is never lost.
test_not_marked_again() {
  local a; a=$(pr 7 grace); list "7 $a"
  run plan; run plan
  want_starts 1; want_text "START pr/7 $a"
}
t "[start] START printed but never marked (Jenkins failed to start it) -> START again next time" \
  "plan twice without mark" test_not_marked_again

# Situation: PR #7 was started at commit A; the developer pushes commit B.
# Expect:    START for B only; after mark the state holds B.
test_new_commit() {
  local a b; a=$(pr 7 grace); list "7 $a"; run plan; mark 7 "$a"
  b=$(pr 7 grace2); list "7 $b"; run plan
  want_starts 1; want_text "START pr/7 $b"; want_no_text "START pr/7 $a"
  mark 7 "$b"; want_state "7 $b started"
}
t "[start] new commit on an already started PR -> START for the new commit only" \
  "plan, mark 7 A, push B, plan" test_new_commit

# Situation: GitHub's list still shows commit A, but refs/pull/7/head is already at B (pushed in between).
# Expect:    START for B (the newest), never for A.
test_list_behind_ref() {
  local a b; a=$(pr 7 grace); b=$(pr 7 grace2); list "7 $a"
  run plan
  want_starts 1; want_text "START pr/7 $b"; want_text "GitHub listed ${a:0:7}, its ref is already at ${b:0:7}"
}
t "[start] GitHub list shows an older commit than refs/pull/7/head -> START for the newest only" \
  "push A and B to refs/pull/7/head, list A, plan" test_list_behind_ref

# Situation: same as above, but B was already started.
# Expect:    no START.
test_list_behind_ref_started() {
  local a b; a=$(pr 7 grace); b=$(pr 7 grace2); list "7 $a"; mark 7 "$b"
  run plan
  want_starts 0; want_text "# PR #7 @ ${b:0:7}: started before – nothing to do"
}
t "[start] GitHub list behind the ref, the newest already started -> no START" \
  "push A and B, mark 7 B, list A, plan" test_list_behind_ref_started

# Situation: PR from a fork (head repo is someone else's), and one whose fork was deleted (head repo null).
# Expect:    both started, marked 'fork'.
test_fork() {
  local a b; a=$(pr 7 grace); b=$(pr 8 newtpl); list "7 $a fork" "8 $b nullrepo"
  run plan
  want_starts 2; want_text "START pr/7 $a fork"; want_text "START pr/8 $b fork"
}
t "[start] PR from a fork / from a deleted fork -> START marked 'fork'" \
  "list PR 7 with head.repo someone/..., PR 8 with head.repo null, plan" test_fork

# Situation: PR adds a new template file (not changed, added).
# Expect:    started.
test_new_file() {
  local a; a=$(pr 9 newtpl); list "9 $a"; run plan
  want_starts 1; want_text "START pr/9 $a"
}
t "[start] PR adds a new template file -> START" "PR adds charts/k8sosquery/templates/new.yaml, plan" test_new_file

# ================================================================ not started

# Situation: PRs that change no chart file: docs (README.md, charts/*/README.md), our tests/ + .helmignore, nothing.
# Expect:    no START; each remembered as 'nochart' (not looked at again).
test_no_chart_change() {
  local a b c; a=$(pr 7 docs); b=$(pr 8 tests); c=$(pr 9 nothing); list "7 $a" "8 $b" "9 $c"
  run plan
  want_rc 0; want_starts 0
  want_text "# PR #7 @ ${a:0:7}: changes no chart file – remembered, not started"
  want_state "7 $a nochart"; want_state "8 $b nochart"; want_state "9 $c nochart"
  run plan; want_text "# PR #7 @ ${a:0:7}: nochart before – nothing to do"
}
t "[skip] PRs changing only docs / tests/ + .helmignore / nothing -> no START, remembered as nochart" \
  "PRs 7 (README), 8 (tests/), 9 (empty), plan twice" test_no_chart_change

# Situation: a docs-only PR made from an older main; since then main changed a template (someone else's PR merged).
# Expect:    not started – only the PR's OWN changes count (compared from where it branched off), not main's.
test_behind_main_docs() {
  local a; a=$(pr 7 docs)
  ( cd "$DEV" && git checkout -q -B main origin/main && grace && git commit -qam "main moved on" && git push -q origin main ) >/dev/null 2>&1 \
    || fail_if "test setup: could not advance main"
  list "7 $a"; run plan
  want_starts 0; want_text "# PR #7 @ ${a:0:7}: changes no chart file"
}
t "[skip] docs-only PR behind main, main changed a template since -> not started (only the PR's own changes count)" \
  "PR 7 docs, then push a template change to main, plan" test_behind_main_docs

# Situation: a docs-only PR gets a new commit that changes a template.
# Expect:    START for the new commit (nochart is per commit, not per PR).
test_nochart_then_chart() {
  local a b; a=$(pr 7 docs); list "7 $a"; run plan
  b=$(pr 7 grace); list "7 $b"; run plan
  want_starts 1; want_text "START pr/7 $b"
}
t "[skip] docs-only PR later changes a template -> START for the new commit" "PR 7 docs, plan, push grace, plan" test_nochart_then_chart

# Situation: an open PR into another base branch (e.g. release-1.x).
# Expect:    ignored (no START, not in the state).
test_other_base() {
  local a; a=$(pr 7 grace); list "7 $a branch release-1.x"; run plan
  want_starts 0; want_no_state 7; want_text "# 0 run(s) to start, 0 open PR(s) into main"
}
t "[skip] PR into another base branch -> ignored" "list PR 7 with base release-1.x, plan" test_other_base

# Situation: 3 PRs need a run, MAX_START=2.
# Expect:    2 STARTs, the third waits; after marking the two, the next run starts the third.
test_max_start() {
  local a b c; a=$(pr 7 grace); b=$(pr 8 newtpl); c=$(pr 9 grace2); list "7 $a" "8 $b" "9 $c"
  MAXS=2; run plan
  want_starts 2; want_text "waits for the next run (at most 2 starts per run)"
  local s; for s in $(grep '^START ' <<<"$OUT" | awk '{print $2 "/" $3}'); do mark "$(cut -d/ -f2 <<<"$s")" "$(cut -d/ -f3 <<<"$s")"; done
  run plan; want_starts 1
}
t "[limit] 3 PRs, MAX_START=2 -> 2 started now, the third on the next run" "MAX_START=2 plan, mark both, plan" test_max_start

# Situation: MAX_START=0 / abc.
# Expect:    exit 2, nothing started.
test_max_start_bad() {
  MAXS=0; run plan; want_rc 2; want_text "MAX_START must be 1-99"; want_starts 0
  MAXS=abc; run plan; want_rc 2
}
t "[limit] MAX_START=0 or abc -> exit 2" "MAX_START=0 ci/scripts/pr-watch.sh plan" test_max_start_bad

# ================================================================ closed / merged

# Situation: PR #7 was started, then closed or merged (no longer in the open list).
# Expect:    forgotten (state shrinks), said in the output.
test_closed() {
  local a b; a=$(pr 7 grace); b=$(pr 8 newtpl); list "7 $a" "8 $b"; run plan; mark 7 "$a"; mark 8 "$b"
  list "8 $b"; run plan
  want_text "# PR #7 is no longer open (closed or merged) – forgotten"; want_no_state 7; want_state "8 $b started"
}
t "[closed] started PR no longer open -> forgotten, the others kept" "mark 7 and 8, list only 8, plan" test_closed

# ================================================================ errors: nothing started, state unchanged

# Situation: the GitHub API cannot be reached.
# Expect:    exit 2 'could not list open PRs', no START, state file unchanged.
test_api_down() {
  local a; a=$(pr 7 grace); mark 7 "$a"; local before; before=$(cat "$STATEF")
  OUT=$(cd "$WS" && env REPO_URL="file://$UP" GITHUB_API=http://127.0.0.1:9 "$SCRIPT" plan 2>&1); RC=$?
  want_rc 2; want_text "could not list open PRs from http://127.0.0.1:9/repos/uptycslabs/kspm-helm-charts/pulls?state=open&base=main&per_page=100"
  want_starts 0; [ "$(cat "$STATEF")" = "$before" ] || fail_if "state changed after an API error"
}
t "[error] GitHub API unreachable -> exit 2, nothing started, state unchanged" \
  "GITHUB_API=http://127.0.0.1:9 ci/scripts/pr-watch.sh plan" test_api_down

# ================================================================ reading GitHub: token + plain reasons (lib/github-list.sh)
# A stand-in for curl (CURL=…): logs its arguments (ARGV) and, with --config -, what it read on stdin (STDIN), then
# answers like GitHub: FC_CODE (200), FC_REMAIN / FC_RESET (rate-limit headers), FC_BODY ([]), FC_RC (curl exit 0).
FAKECURL="$TMPROOT/fakecurl"
cat > "$FAKECURL" <<'FC'
#!/usr/bin/env bash
h=""; o=""; cfg=""; all="$*"
while [ $# -gt 0 ]; do case $1 in -D) h=$2; shift ;; -o) o=$2; shift ;; --config) cfg=$2; shift ;; esac; shift; done
printf 'ARGV %s\n' "$all" >> "$FC_LOG"
[ "$cfg" != - ] || printf 'STDIN %s\n' "$(cat)" >> "$FC_LOG"
[ "${FC_RC:-0}" = 0 ] || { echo "curl: (7) Failed to connect to api.github.com" >&2; exit "$FC_RC"; }
if [ "${FC_401_TOKEN:-}" = 1 ] && [ "$cfg" = - ]; then printf 'HTTP/2 401\r\n' > "$h"; printf '{"message":"Bad credentials"}' > "$o"; printf 401; exit 0; fi
{ printf 'HTTP/2 %s\r\n' "${FC_CODE:-200}"
  [ -z "${FC_REMAIN:-}" ] || printf 'x-ratelimit-remaining: %s\r\n' "$FC_REMAIN"
  [ -z "${FC_RESET:-}" ] || printf 'X-RateLimit-Reset: %s\r\n' "$FC_RESET"; } > "$h"
printf '%s' "${FC_BODY:-[]}" > "$o"
printf '%s' "${FC_CODE:-200}"
FC
chmod +x "$FAKECURL"
TOK=github_pat_11ABCDEF0_secretPART42
RESET=1766318400; RESET_HM=$(date -u -d "@$RESET" +%H:%M)
# ghrun [VAR=value ...]: plan reading the PR list through the stand-in (no PULLS_JSON)
ghrun() { LOG="$TMPROOT/fc-$RANDOM.log"; : > "$LOG"
  OUT=$(cd "$WS" && env REPO_URL="file://$UP" REPO_SLUG=$SLUG CURL="$FAKECURL" FC_LOG="$LOG" "$@" "$SCRIPT" plan 2>&1); RC=$?; }
want_log()    { grep -qF -- "$1" "$LOG" || ERR+="  - curl stand-in should have seen: $1 (log: $(tr '\n' ';' < "$LOG"))"$'\n'; }
want_no_log() { ! grep -qF -- "$1" "$LOG" || ERR+="  - curl stand-in must NOT have seen: $1"$'\n'; }
keep_state()  { local a; a=$(pr 7 grace); mark 7 "$a"; BEFORE=$(cat "$STATEF"); }
same_state()  { [ "$(cat "$STATEF")" = "$BEFORE" ] || fail_if "state changed after a failed read"; want_starts 0; }

# Situation: Jenkins gives the read token (GH_READ_TOKEN = credential helm-bot-github-token).
# Expect:    curl gets it ONLY on stdin as 'header = "Authorization: Bearer …"' with --config -, never in its arguments.
t_gh_token() { ghrun GH_READ_TOKEN=$TOK; want_rc 0; want_text "0 run(s) to start"
  want_log "STDIN header = \"Authorization: Bearer $TOK\""; want_log "--config -"; ! grep -qF "$TOK" <<<"$(grep '^ARGV' "$LOG")" || fail_if "the token is in curl's arguments (visible in ps / logs)"; }
t "[github] read token goes to curl on stdin only (never in its arguments); the list is read" "GH_READ_TOKEN=… CURL=<stand-in> plan" t_gh_token
# Situation: no token (credential missing, or run by hand).  Expect: read without login, no --config, no stdin.
t_gh_none() { ghrun; want_rc 0; want_text "0 run(s) to start"; want_no_log "--config"; want_no_log "STDIN"; }
t "[github] no token -> read without login (no --config, nothing on stdin)" "CURL=<stand-in> plan" t_gh_none
# Situation: GitHub's hourly limit is used up (403 + x-ratelimit-remaining: 0 + reset time).
# Expect:    exit 2, the limit said in plain words with the refill time (HH:MM UTC) and which limit; nothing started.
t_gh_limit() { keep_state; ghrun FC_CODE=403 FC_REMAIN=0 FC_RESET=$RESET; want_rc 2
  want_text "could not list open PRs from https://api.github.com/repos/uptycslabs/kspm-helm-charts/pulls?state=open&base=main&per_page=100 (nothing started, state unchanged): GitHub's hourly limit for requests without login (60 requests an hour per IP address) is used up – it refills at $RESET_HM UTC"
  same_state; }
t "[github] 403 + limit used up, no token -> plain 'hourly limit … without login … refills at HH:MM UTC', nothing started" "FC_CODE=403 FC_REMAIN=0 plan" t_gh_limit
t_gh_limit_tok() { keep_state; ghrun GH_READ_TOKEN=$TOK FC_CODE=429 FC_REMAIN=0 FC_RESET=$RESET; want_rc 2
  want_text "GitHub's hourly limit for requests with the token helm-bot-github-token (5000 requests an hour) is used up – it refills at $RESET_HM UTC"; same_state; }
t "[github] 429 + limit used up with the token -> says the token's limit (5000) and the refill time" "GH_READ_TOKEN=… FC_CODE=429 FC_REMAIN=0 plan" t_gh_limit_tok
t_gh_limit_noreset() { ghrun FC_CODE=403 FC_REMAIN=0; want_rc 2; want_text "it refills at the full hour UTC"; }
t "[github] limit used up but no reset header -> 'refills at the full hour'" "FC_CODE=403 FC_REMAIN=0 (no reset) plan" t_gh_limit_noreset
# Situation: a 403 that is NOT the limit (remaining 42).  Expect: exit 2 with the HTTP code + GitHub's text, no limit claim.
t_gh_403() { keep_state; ghrun FC_CODE=403 FC_REMAIN=42 FC_BODY='{"message":"Resource protected"}'; want_rc 2
  want_text 'HTTP 403: {"message":"Resource protected"}'; want_no_text "hourly limit"; same_state; }
t "[github] 403 with requests left -> 'HTTP 403: <GitHub's text>', never claimed as the limit" "FC_CODE=403 FC_REMAIN=42 plan" t_gh_403
# Situation: the token is expired / revoked (401). Expect: read again WITHOUT login (PR runs keep starting), exit 0,
#            "# WARNING: GitHub refused the read token … renew … helm-bot-github-token" for Jenkins (yellow).
# The stand-in answers 401 only when it got the token on stdin (FC_401_TOKEN=1), so the retry without login gets 200.
t_gh_401() { local a; a=$(pr 7 grace); list "7 $a"; ghrun GH_READ_TOKEN=$TOK FC_401_TOKEN=1 FC_BODY="$(cat "$PULLS")"; want_rc 0
  want_text "# WARNING: GitHub refused the read token (HTTP 401: wrong, expired or revoked) – the open PRs were read without login instead (60 requests an hour); renew the Jenkins credential helm-bot-github-token"
  want_starts 1; [ "$(grep -c '^ARGV' "$LOG")" = 2 ] || fail_if "expected 2 reads (token refused, then without login), got $(grep -c '^ARGV' "$LOG")"
  [ "$(grep '^ARGV' "$LOG" | tail -1 | grep -c -- '--config')" = 0 ] || fail_if "the second read must be without the token"; }
t "[github] 401 (token expired) -> read again without login, PR still started, WARNING to renew helm-bot-github-token" "GH_READ_TOKEN=… 401 plan" t_gh_401
t_gh_401_limit() { keep_state; ghrun GH_READ_TOKEN=$TOK FC_401_TOKEN=1 FC_CODE=403 FC_REMAIN=0; want_rc 2
  want_text "GitHub's hourly limit for requests without login (60 requests an hour per IP address) is used up"; same_state; }
t "[github] 401 and the retry without login hits the limit -> exit 2 with the limit reason, nothing started" "GH_READ_TOKEN=… 401 then 403 plan" t_gh_401_limit
t_gh_500() { ghrun FC_CODE=500 FC_BODY='Server Error'; want_rc 2; want_text "HTTP 500: Server Error"; }
t "[github] 500 -> exit 2 'HTTP 500: …'" "FC_CODE=500 plan" t_gh_500
t_gh_net() { keep_state; ghrun FC_RC=7; want_rc 2; want_text "could not reach GitHub (curl exit 7: curl: (7) Failed to connect to api.github.com"; same_state; }
t "[github] curl cannot connect -> exit 2 'could not reach GitHub (curl exit 7 …)', nothing started" "FC_RC=7 plan" t_gh_net
# Situation: the token value has characters no GitHub token has (space, quote, newline – could break the config line).
# Expect:    exit 2 'it was NOT sent', curl never called.
t_gh_badtok() { local v
  for v in 'abc def' 'abc"def' $'abc\ndef' 'abc\def'; do ghrun "GH_READ_TOKEN=$v"
    [ "$RC" = 2 ] && grep -qF "GH_READ_TOKEN has characters no GitHub token has – it was NOT sent" <<<"$OUT" && [ ! -s "$LOG" ] \
      || fail_if "token '$v': must exit 2 'it was NOT sent' without calling curl (rc $RC)"; done; }
t "[github] token with space / quote / newline / backslash -> NOT sent, curl not called, exit 2" "GH_READ_TOKEN='abc def' plan" t_gh_badtok

# Situation: the API answers something else than a list (rate-limit message object, HTML, empty).
# Expect:    exit 2, no START, state unchanged (an error message is never read as "no open PRs").
test_api_garbage() {
  local a; a=$(pr 7 grace); mark 7 "$a"; local before body; before=$(cat "$STATEF")
  for body in '{"message":"API rate limit exceeded"}' '<html>oops</html>' ''; do
    printf '%s' "$body" > "$PULLS"; run plan
    want_rc 2; want_starts 0
    [ "$(cat "$STATEF")" = "$before" ] || fail_if "state changed after a bad answer: $body"
  done
  want_text "the PR list is not what GitHub returns"
}
t "[error] API answer is a rate-limit object / HTML / empty -> exit 2, nothing started, state unchanged (not read as 'no PRs')" \
  "PULLS_JSON with {\"message\":...}, plan" test_api_garbage

# Situation: the list names PR #7, but refs/pull/7/head does not exist (yet); PR #8 is fine.
# Expect:    WARNING for #7 (tried again next time, not remembered), #8 started.
test_ref_missing() {
  local b; b=$(pr 8 grace); list "7 $(printf 'a%.0s' {1..40})" "8 $b"
  run plan
  want_rc 0; want_text "# WARNING: PR #7: refs/pull/7/head could not be fetched – tried again next time"
  want_starts 1; want_text "START pr/8 $b"; want_no_state 7
}
t "[error] PR listed but its ref missing -> warning, not remembered; the other PR still started" \
  "list PR 7 (no ref) and PR 8, plan" test_ref_missing

# Situation: the repo URL is wrong (main cannot be fetched).
# Expect:    exit 2, no START, state unchanged.
test_repo_wrong() {
  local a; a=$(pr 7 grace); list "7 $a"
  OUT=$(cd "$WS" && env REPO_URL="file://$TMPROOT/nope.git" PULLS_JSON="$PULLS" "$SCRIPT" plan 2>&1); RC=$?
  want_rc 2; want_text "could not fetch main"; want_starts 0
}
t "[error] repo URL wrong -> exit 2 'could not fetch main', nothing started" "REPO_URL=file:///nope.git plan" test_repo_wrong

# Situation: the state file has broken lines (half written, edited by hand).
# Expect:    WARNING per broken line, good lines kept, broken ones dropped on save.
test_state_broken() {
  local a; a=$(pr 7 grace); list "7 $a"
  mkdir -p "$(dirname "$STATEF")"; printf '7 %s started\ngarbage\n8 abc started\n' "$a" > "$STATEF"
  run plan
  want_rc 0; want_text "# WARNING: ignored a broken line in"; want_text "garbage"; want_starts 0
  ! grep -q garbage "$STATEF" || fail_if "broken line kept in the state"
}
t "[state] broken lines in the state file -> warned, dropped; good lines kept" "write garbage into .cache/pr-watch/state, plan" test_state_broken

# Situation: mark with wrong arguments.
# Expect:    exit 2, state unchanged.
test_mark_bad() {
  local e
  for e in "7" "07 $(printf 'a%.0s' {1..40})" "7 abc" "x $(printf 'a%.0s' {1..40})" "7 $(printf 'A%.0s' {1..40})"; do
    OUT=$(cd "$WS" && "$SCRIPT" mark $e 2>&1); RC=$?
    want_rc 2
  done
  want_no_state 7
}
t "[state] mark with missing / non-digit / leading-zero PR or short / upper-case commit -> exit 2" "ci/scripts/pr-watch.sh mark 7 abc" test_mark_bad

# Situation: plan / mark called wrongly (no mode, unknown mode, extra argument).
# Expect:    exit 2 with the usage line.
test_usage() {
  OUT=$(cd "$WS" && "$SCRIPT" 2>&1); RC=$?; want_rc 2; want_text "Usage:"
  OUT=$(cd "$WS" && "$SCRIPT" start 2>&1); RC=$?; want_rc 2
  OUT=$(cd "$WS" && "$SCRIPT" plan x 2>&1); RC=$?; want_rc 2
}
t "[usage] no mode / unknown mode / plan with an argument -> exit 2 'Usage:'" "ci/scripts/pr-watch.sh" test_usage

# Situation: a title with tabs and newlines.
# Expect:    one START line, title on it.
test_title_tabs() {
  local a; a=$(pr 7 grace); list "7 $a"
  sed -i 's/"title":"PR 7 title"/"title":"Line1\\tTab\\nLine2"/' "$PULLS"; run plan
  want_starts 1; [ "$(grep -c . <<<"$(grep -A1 '^START' <<<"$OUT" | grep -v '^#')")" = 1 ] || fail_if "title broke the START line"
  want_text "START pr/7 $a branch Line1 Tab Line2"
}
t "[start] title with tab and newline -> still one START line" "title \"Line1\\tTab\\nLine2\", plan" test_title_tabs

# ================================================================ SAVED PR LIST (for the stage "AI queue")

# Situation: a normal plan run with two open PRs.
# Expect:    .cache/pr-watch/pulls.json holds exactly the list GitHub returned (same JSON), no temp file left over.
test_pulls_saved() {
  local a b; a=$(pr 7 grace); b=$(pr 8 grace); list "7 $a" "8 $b"
  run plan
  local f="$WS/.cache/pr-watch/pulls.json"
  want_rc 0
  [ -f "$f" ] || { fail_if "plan did not save the PR list to .cache/pr-watch/pulls.json"; return; }
  [ "$(jq -S . "$f" 2>/dev/null)" = "$(jq -S . "$PULLS")" ] || fail_if "saved list differs from the list GitHub returned"
  [ -z "$(find "$WS/.cache/pr-watch" -name 'pulls.json.*')" ] || fail_if "temp file left next to pulls.json"
}
t "[queue] valid PR list -> saved to .cache/pr-watch/pulls.json unchanged, no temp file left" \
  "list PR 7 + 8, plan, jq -S . .cache/pr-watch/pulls.json" test_pulls_saved

# Situation: PULLS_OUT points somewhere else (Jenkins could move it).
# Expect:    the list is saved there.
test_pulls_out_env() {
  local a; a=$(pr 7 grace); list "7 $a"
  OUT=$(cd "$WS" && env REPO_URL="file://$UP" REPO_SLUG=$SLUG PULLS_JSON="$PULLS" PULLS_OUT=other/list.json "$SCRIPT" plan 2>&1); RC=$?
  want_rc 0
  [ "$(jq -S . "$WS/other/list.json" 2>/dev/null)" = "$(jq -S . "$PULLS")" ] || fail_if "PULLS_OUT ignored"
}
t "[queue] PULLS_OUT=other/list.json -> list saved there" "PULLS_OUT=other/list.json ci/scripts/pr-watch.sh plan" test_pulls_out_env

# Situation: a good run saved the list; then the API is down, then it answers garbage (rate-limit object, HTML, empty).
# Expect:    exit 2 each time and the last GOOD list stays exactly as it was (never overwritten, never deleted) –
#            the AI queue must never be emptied because GitHub had a bad minute.
test_pulls_kept_on_error() {
  local a body; a=$(pr 7 grace); list "7 $a"; run plan
  local f="$WS/.cache/pr-watch/pulls.json" good; good=$(cat "$f" 2>/dev/null)
  [ -n "$good" ] || { fail_if "first plan did not save the list"; return; }
  OUT=$(cd "$WS" && env REPO_URL="file://$UP" GITHUB_API=http://127.0.0.1:9 "$SCRIPT" plan 2>&1); RC=$?
  want_rc 2; [ "$(cat "$f" 2>/dev/null)" = "$good" ] || fail_if "API down changed or removed the saved list"
  for body in '{"message":"API rate limit exceeded"}' '<html>oops</html>' ''; do
    printf '%s' "$body" > "$PULLS"; run plan
    want_rc 2; [ "$(cat "$f" 2>/dev/null)" = "$good" ] || fail_if "bad answer changed the saved list: $body"
  done
}
t "[queue] API down / rate-limit / HTML / empty -> exit 2, last good saved list unchanged" \
  "plan (saves), then GITHUB_API=http://127.0.0.1:9 plan, compare .cache/pr-watch/pulls.json" test_pulls_kept_on_error

# Situation: the list cannot be saved (the target is a directory).
# Expect:    exit 2 'could not save the PR list', nothing started, state unchanged.
test_pulls_save_fails() {
  local a; a=$(pr 7 grace); list "7 $a"; mkdir -p "$WS/.cache/pr-watch/pulls.json"
  run plan
  want_rc 2; want_text "could not save the PR list"; want_starts 0; want_no_state 7
}
t "[queue] saving the list fails -> exit 2, nothing started, state unchanged" \
  "mkdir .cache/pr-watch/pulls.json, plan" test_pulls_save_fails

# ================================================================ JENKINSFILE (Helm-PR-watch)

# Situation: someone edits ci/jenkins/pr-watch.Jenkinsfile.
# Expect:    09:00 IST on weekdays, one run at a time, pinned node, plan in the tool image, every START validated, the run
#            queued (no waiting, no cancelling) BEFORE the commit is marked, DRY_RUN starts and marks nothing,
#            no credentials used, CHART_BRANCH=pr/<N> + PR_SHA passed.
test_watch_jenkinsfile() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/pr-watch.Jenkinsfile}"   # RUN_JENKINSFILE: a broken copy (pr-watch_breaks.sh)
  [ -f "$J" ] || { fail_if "ci/jenkins/pr-watch.Jenkinsfile missing"; return; }
  grep -qF "triggers { cron('''TZ=Asia/Kolkata" "$J" && grep -qxF "0 9 * * 1-5''') }" "$J" \
    || fail_if "timer must be once a weekday at 09:00 IST: TZ=Asia/Kolkata + 0 9 * * 1-5"
  grep -qE "cron\\('H/[0-9]+ " "$J" && fail_if "no every-N-minutes timer (too noisy: PRs come 1-3 a month)"
  grep -qF "disableConcurrentBuilds()" "$J"                          || fail_if "two watcher runs at once could start the same commit twice"
  grep -qF "agent { label \"\${params.WATCH_NODE ?: 'built-in'}\" }" "$J" || fail_if "watcher not pinned to one node (its state lives in the workspace)"
  grep -qF 'ci/scripts/pr-watch.sh"' "$J" && grep -qF "String out = readGitHub(run, 'pr-watch.sh', 'Watch PRs')" "$J" || fail_if "plan not read from pr-watch.sh (through readGitHub)"
  grep -qF "if (!(ref ==~ /pr\/[1-9][0-9]*/) || !(sha ==~ /[0-9a-f]{40}/))" "$J" || fail_if "START lines not validated before use"
  grep -qF "build job: params.TARGET_JOB, wait: false," "$J"         || fail_if "run not queued without waiting"
  grep -qF "parameters: [string(name: 'CHART_BRANCH', value: ref), string(name: 'PR_SHA', value: sha)]" "$J" || fail_if "CHART_BRANCH / PR_SHA not passed"
  # the first mark after the queued build must belong to the same stage (before stage 'Watch merges')
  local b m w; b=$(grep -n "build job: params.TARGET_JOB" "$J" | cut -d: -f1); w=$(grep -n "stage('Watch merges')" "$J" | cut -d: -f1)
  m=$(grep -n 'sh "${run} mark ${n} ${sha}"' "$J" | cut -d: -f1 | awk -v b="${b:-0}" '$1 > b' | head -1)
  [ -n "$b" ] && [ -n "$m" ] && { [ -z "$w" ] || [ "$m" -lt "$w" ]; } || fail_if "the commit must be marked AFTER its run was queued (else a failed start is lost)"
  grep -qF 'if (params.DRY_RUN) { echo "DRY RUN' "$J" && grep -A0 'if (params.DRY_RUN)' "$J" | grep -F 'continue }' >/dev/null || fail_if "DRY_RUN must start and mark nothing"
  local code; code=$(sed 's|//.*$||' "$J" | awk "/stage\\('AI queue'\\)/{exit} 1")   # code only, before stage 'AI queue'
  ! grep -qE 'withCredentials|credentials\(|GH_TOKEN' <<<"$code"    || fail_if "no credential in the stages before 'AI queue' – only readGitHub (the plan read) may get the read token"
  ! grep -qiE 'abort|cancel|stop\(|interrupt' <<<"$code"            || fail_if "the watcher must never cancel or abort another build"
  grep -qF "if (!(max ==~ /[1-9][0-9]?/))" "$J"                     || fail_if "MAX_START not checked before it goes into the shell line"
}
t "[jenkinsfile] Helm-PR-watch: once a weekday (09:00 IST), one at a time, pinned node, validated START, queued before marked, DRY_RUN inert, no credentials before 'AI queue', never cancels" \
  "grep -n 'cron\|disableConcurrentBuilds\|build job\|mark\|DRY_RUN' ci/jenkins/pr-watch.Jenkinsfile" test_watch_jenkinsfile

# Situation: the watcher reads GitHub with the bot token (decided 2026-12-21: 60 requests an hour without login ran out).
# Expect:    function readGitHub: checks pr-watch.sh / merge-watch.sh + lib/github-list.sh are unchanged BEFORE the token;
#            exactly one withCredentials, helm-bot-github-token as GH_READ_TOKEN, passed to docker by NAME only for the
#            plan step; credential missing -> unstable + read without login (never red); a failed read stays red.
#            Used exactly twice (Watch PRs, Watch merges); mark never gets the token.
test_read_token_jenkinsfile() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/pr-watch.Jenkinsfile}" fn
  fn=$(sed 's|//.*$||' "$J" | awk '/^String readGitHub\(String run, String script, String stageName\) \{/{f=1} f{print} f&&/^\}/{exit}')
  [ -n "$fn" ] || { fail_if "function readGitHub(run, script, stage) missing"; return; }
  local d w; d=$(grep -n "diff --quiet HEAD -- ci/scripts/\${script} ci/scripts/lib/github-list.sh" <<<"$fn" | cut -d: -f1); w=$(grep -n withCredentials <<<"$fn" | cut -d: -f1)
  [ -n "$d" ] && [ -n "$w" ] && [ "$d" -lt "$w" ] || fail_if "the script and lib/github-list.sh must be checked unchanged BEFORE the token is given out"
  [ "$(grep -c withCredentials <<<"$fn")" = 1 ] && grep -qF "withCredentials([string(credentialsId: 'helm-bot-github-token', variable: 'GH_READ_TOKEN')])" <<<"$fn" \
    || fail_if "exactly one withCredentials: helm-bot-github-token as GH_READ_TOKEN"
  grep -qF "run.replace('docker run --rm ', 'docker run --rm -e GH_READ_TOKEN ') + ' plan'" <<<"$fn" || fail_if "the token must reach docker by NAME (-e GH_READ_TOKEN), for plan only"
  ! grep -qE '\$\{?(env\.)?GH_READ_TOKEN|GH_READ_TOKEN=' <<<"$fn"        || fail_if "the token value must never be put into a command line"
  grep -qF 'if (gotToken) { throw err }' <<<"$fn"                        || fail_if "a failed read must stay red (only a missing credential falls back)"
  grep -qF 'unstable("${stageName}: the Jenkins credential helm-bot-github-token is missing' <<<"$fn" && grep -qF 'out = sh(returnStdout: true, script: "${run} plan")' <<<"$fn" \
    || fail_if "credential missing -> YELLOW + read without login (never red, never silent)"
  [ "$(sed 's|//.*$||' "$J" | grep -c 'readGitHub(run, ')" = 2 ] || fail_if "readGitHub must be used exactly twice (Watch PRs, Watch merges)"
  ! grep -qF 'GH_READ_TOKEN' <<<"$(sed 's|//.*$||' "$J" | awk '/^String readGitHub/{exit} 1')" || fail_if "GH_READ_TOKEN may appear only inside readGitHub (mark and other stages never get it)"
  grep -qF "if (out.contains('# WARNING: GitHub refused the read token')) {" <<<"$fn" && grep -qF 'unstable("${stageName}: GitHub refused the token helm-bot-github-token (expired or revoked)' <<<"$fn" \
    || fail_if "token refused (script read without login) -> YELLOW with 'renew it', never silent"
  grep -qF "(currentBuild.description ? ', ' + currentBuild.description.replaceFirst(/^, /, '') : '')" "$J" \
    || fail_if "Watch PRs must keep the title note readGitHub set (credential missing) instead of overwriting the title"
}
t "[jenkinsfile] read token: readGitHub checks scripts unchanged, then helm-bot-github-token as GH_READ_TOKEN by name for plan only; missing -> yellow + no login; used twice" \
  "awk '/^String readGitHub/,/^}/' ci/jenkins/pr-watch.Jenkinsfile" test_read_token_jenkinsfile

# Piece 9: stage "Watch merges" (merge-watch.sh) starts Helm-add-to-suite once per merged PR.
# Expect:    ON by default (WATCH_MERGES – the 10-minute runs only use defaults), plan from merge-watch.sh, every MERGED
#            line validated, ADD_JOB queued without waiting with PR_NUMBER + MERGE_SHA and PUBLISH = PUBLISH_MERGES (off by default: a
#            practice run; the watcher never saves without the switch), the merge marked only AFTER that, DRY_RUN starts and
#            marks nothing.
test_watch_merges_jenkinsfile() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/pr-watch.Jenkinsfile}"   # RUN_JENKINSFILE: a broken copy (pr-watch_breaks.sh) st
  st=$(awk "/stage\\('Watch merges'\\)/{f=1; print; next} /stage\\('/{f=0} f" "$J")   # this stage only (up to the next stage)
  [ -n "$st" ] || { fail_if "stage 'Watch merges' missing"; return; }
  grep -qF "booleanParam(name: 'WATCH_MERGES', defaultValue: true," "$J" || fail_if "WATCH_MERGES must exist and be ON by default (scheduled runs use the defaults)"
  grep -qF "when { expression { params.WATCH_MERGES } }" <<<"$st"      || fail_if "the stage must only run with WATCH_MERGES"
  grep -qF 'ci/scripts/merge-watch.sh"' <<<"$st" && grep -qF "String out = readGitHub(run, 'merge-watch.sh', 'Watch merges')" <<<"$st" || fail_if "plan not read from merge-watch.sh (through readGitHub)"
  grep -qF "!(f[1] ==~ /pr\/[1-9][0-9]*/) || !(f[2] ==~ /[0-9a-f]{40}/)" <<<"$st" || fail_if "MERGED lines not validated before use"
  grep -qF "build job: params.ADD_JOB, wait: false," <<<"$st"         || fail_if "Helm-add-to-suite not queued without waiting"
  grep -qF "parameters: [string(name: 'PR_NUMBER', value: n), string(name: 'MERGE_SHA', value: sha)," <<<"$st" || fail_if "PR_NUMBER / MERGE_SHA not passed"
  local bl; bl=$(awk '/build job: params.ADD_JOB/{f=1} f{print} f&&/\]/{exit}' <<<"$st")
  grep -qF "booleanParam(name: 'PUBLISH', value: params.PUBLISH_MERGES == true)" <<<"$bl" || fail_if "Helm-add-to-suite must get PUBLISH from PUBLISH_MERGES (parameter not known yet = off)"
  grep -qF "booleanParam(name: 'PUBLISH_MERGES', defaultValue: false," "$J" || fail_if "PUBLISH_MERGES must be off by default (practice runs until the user switches it on)"
  ! grep -qiE "PUBLISH'?, *value: *true|PUBLISH=true" "$J" || fail_if "the watcher must never save without the switch"
  local b m d; b=$(grep -n "build job: params.ADD_JOB" <<<"$st" | cut -d: -f1); m=$(grep -n 'sh "${run} mark ${n} ${sha}"' <<<"$st" | cut -d: -f1)
  d=$(grep -n 'if (params.DRY_RUN) {' <<<"$st" | cut -d: -f1)
  [ -n "$b" ] && [ -n "$m" ] && [ "$b" -lt "$m" ] || fail_if "the merge must be marked AFTER its run was queued (else a failed start is lost)"
  [ -n "$d" ] && [ "$d" -lt "$b" ] && grep 'if (params.DRY_RUN) {' <<<"$st" | grep -F 'continue }' >/dev/null || fail_if "DRY_RUN must start and mark nothing"
}
t "[jenkinsfile] Watch merges: on by default, validated MERGED, Helm-add-to-suite queued (saves only with PUBLISH_MERGES, off by default) before marked, DRY_RUN inert" \
  "awk \"/stage\\\\('Watch merges'/,0\" ci/jenkins/pr-watch.Jenkinsfile" test_watch_merges_jenkinsfile

# Stage "Approved tests": tests approved after the draft check stopped waiting (no new PR commit) are started once.
# Expect:    on by default, after Watch PRs + Watch merges (they decide what is started already), before any token stage, no
#            credential; lines validated; remembered (claim) BEFORE the start, given back when the start fails; DRY_RUN
#            starts nothing and works on a copy of the memory; unreadable = yellow; the Slack line is sent in post.
test_approved_jenkinsfile() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/pr-watch.Jenkinsfile}" st order c b r post
  order=$(grep -o "stage('[^']*')" "$J" | paste -sd ' ' -)
  [[ "$order" == *"stage('Watch PRs') stage('Watch merges') stage('Approved tests') stage('AI drafts') stage('AI queue')"* ]] || fail_if "order of the stages: $order"
  st=$(sed 's|//.*$||' "$J" | sed -n "/stage('Approved tests')/,/stage('AI drafts')/p")
  grep -qF "booleanParam(name: 'APPROVED_TESTS', defaultValue: true," "$J" && grep -qF "params.APPROVED_TESTS != false" <<<"$st" || fail_if "must be on by default"
  ! grep -q withCredentials <<<"$st" || fail_if "no credential in this stage (our fork is public)"
  grep -qF "!(f[2] ==~ /[0-9a-f]{40}/) || !(f[3] ==~ /[0-9a-f]{40}/) || !(f[4] ==~ /[A-Za-z0-9 ._-]+/)) { error(" <<<"$st" || fail_if "APPROVED lines must be validated before use"
  c=$(grep -n 'claim ${n} ${sha} ${f\[3\]}' <<<"$st" | cut -d: -f1); b=$(grep -n 'build job: params.TARGET_JOB, wait: false,' <<<"$st" | cut -d: -f1); r=$(grep -n 'release ${n} ${sha} queued' <<<"$st" | cut -d: -f1)
  [ -n "$c" ] && [ -n "$b" ] && [ -n "$r" ] && [ "$c" -lt "$b" ] && [ "$b" -lt "$r" ] || fail_if "claim, then start, release when the start failed"
  grep -qF 'if (crc == 1) {' <<<"$st" && grep -F 'if (crc == 1) {' <<<"$st" | grep -F 'continue }' > /dev/null || fail_if "claimed by another job -> not started"
  grep -F 'if (params.DRY_RUN) {' <<<"$st" | grep -F 'continue }' > /dev/null && grep -qF "RUNS=\${params.DRY_RUN ? '/tmp' : '/state'}/approved-runs.txt" <<<"$st" || fail_if "DRY_RUN must start and remember nothing"
  grep -qF "unstable('Approved tests: could not be read" <<<"$st" || fail_if "unreadable -> yellow"
  grep -qF 'env.STARTED_NOW = "${env.STARTED_NOW ?: '"''"'} ${n}".trim()' "$J" || fail_if "Watch PRs must tell which PRs it has just started (one run covers a new commit + the approval)"
  post=$(sed -n '/^  post {/,$p' "$J")
  grep -qF "if (env.LATE_APPROVED && params.SLACK_NOTIFY != false) {" <<<"$post" && grep -qF 'sendSlack(".cache/approved/slack-${n}.json")' <<<"$post" || fail_if "Slack must be told about a late approval, in post"
  sed -n "/stage('AI drafts')/,/stage('AI queue')/p" "$J" | grep -F -- '-e STATE=/state/ai-drafts-checked.txt' > /dev/null || fail_if "AI drafts must use the shared memory of checked drafts"
  st=$(sed -n "/stage('AI agent')/,/^  post {/p" "$J" | sed -n '/if (frc == 0) {/,/else {/p')
  grep -qF "build job: params.DRAFT_JOB, wait: false," <<<"$st" && grep -qF "booleanParam(name: 'WAIT_FOR_DRAFT', value: true)" <<<"$st" || fail_if "agent started -> Helm-AI-draft-check must be started with WAIT_FOR_DRAFT"
}
t "[jenkinsfile] Approved tests: late approvals started once (claim, start, release on failure), no credential, DRY_RUN inert, Slack in post; agent started -> draft check waits" \
  "sed -n \"/stage('Approved tests')/,/stage('AI drafts')/p\" ci/jenkins/pr-watch.Jenkinsfile" test_approved_jenkinsfile

# Piece 7: stage "AI queue" writes the open PRs to branch ai-queue of our fork for the cloud agent.
# Expect:    AI_QUEUE param ON by default; the stage is LAST (PR runs and merges are started before any token exists);
#            it runs exactly 'ai-queue-export.sh sync .cache/pr-watch/pulls.json' in the tool image; the token is the
#            only credential, helm-bot-github-token, passed to docker by NAME (-e GH_TOKEN, never its value in the
#            command), and only after 'git diff --quiet HEAD -- ci/scripts/ai-queue-export.sh'; DRY_RUN runs the export
#            with DRY_RUN=1 and NO credential; a failure makes the run UNSTABLE, never red (no error()).
test_ai_queue_jenkinsfile() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/pr-watch.Jenkinsfile}"   # RUN_JENKINSFILE: a broken copy (pr-watch_breaks.sh) st code
  st=$(awk "/stage\\('AI queue'\\)/{f=1; print; next} /stage\\('/{f=0} f" "$J")   # this stage only
  [ -n "$st" ] || { fail_if "stage 'AI queue' missing"; return; }
  code=$(sed 's|//.*$||' <<<"$st")
  grep -qF "booleanParam(name: 'AI_QUEUE', defaultValue: true," "$J"      || fail_if "AI_QUEUE must exist and be ON by default (scheduled runs use the defaults)"
  grep -qF "when { expression { params.AI_QUEUE } }" <<<"$code"           || fail_if "the stage must only run with AI_QUEUE"
  local after; after=$(grep -o "stage('[^']*')" "$J" | awk "f{print} /stage\\('AI queue'\\)/{f=1}" | paste -sd ' ' -)
  [ "$after" = "stage('AI agent')" ] || fail_if "only stage 'AI agent' (the other credential stage) may come after 'AI queue' – PR runs, merges and AI drafts start before any token exists (after it: '$after')"
  # the case lists (AI-test accuracy step 3c): on, and they always fit into the job's time limit (15 min for the rest)
  local fm ft jt own; fm=$(sed -nE 's/.* -e FIND_MAX=([0-9]+).*/\1/p' <<<"$code"); ft=$(sed -nE 's/.* -e FIND_TIMEOUT=([0-9]+).*/\1/p' <<<"$code")
  jt=$(sed -nE "s/^    timeout\(time: ([0-9]+), unit: 'MINUTES'\).*/\1/p" "$J" | head -1)
  grep -qF -- ' -e FIND_CASES=1 ' <<<"$code" || fail_if "FIND_CASES=1 missing: the agent would get no checklist"
  [ -n "$fm" ] && [ -n "$ft" ] && [ -n "$jt" ] && [ $((fm * ft)) -le $(((jt - 15) * 60)) ] || fail_if "FIND_MAX x FIND_TIMEOUT (${fm:-?} x ${ft:-?} s) must fit into the job limit (${jt:-?} min) minus 15 min – else the watcher is killed"
  for own in ci/scripts/find-cases.sh ci/scripts/analyze-pr.sh ci/scripts/lib ci/values-profiles; do
    grep -F 'diff --quiet HEAD -- ' <<<"$code" | grep -F -- "$own" > /dev/null || fail_if "$own runs beside the token: it must be checked as unchanged first"; done
  grep -qF 'ci/scripts/ai-queue-export.sh sync .cache/pr-watch/pulls.json"' <<<"$code" || fail_if "must run ai-queue-export.sh sync on the list Watch PRs saved"
  [ "$(grep -c 'withCredentials' <<<"$code")" = 1 ] && grep -qF "withCredentials([string(credentialsId: 'helm-bot-github-token', variable: 'GH_TOKEN')])" <<<"$code" \
    || fail_if "exactly one withCredentials, helm-bot-github-token as GH_TOKEN"
  grep -qF "' -e GH_TOKEN'" <<<"$code"                                    || fail_if "the token must reach docker by NAME (-e GH_TOKEN)"
  ! grep -qE '\$\{?(env\.)?GH_TOKEN|GH_TOKEN=' <<<"$code"                || fail_if "the token value must never be put into a command line"
  local d w; d=$(grep -n "diff --quiet HEAD -- ci/scripts/ai-queue-export.sh" <<<"$code" | cut -d: -f1); w=$(grep -n 'withCredentials' <<<"$code" | cut -d: -f1)
  [ -n "$d" ] && [ -n "$w" ] && [ "$d" -lt "$w" ] || fail_if "the export script must be checked unchanged BEFORE the token is given out"
  grep -qF "(params.DRY_RUN ? ' -e DRY_RUN=1' : ' -e GH_TOKEN')" <<<"$code" || fail_if "DRY_RUN must run the export with DRY_RUN=1 instead of the token"
  local dl; dl=$(awk '/if \(params.DRY_RUN\) \{/{f=1} f{print} f&&/\} else \{/{exit}' <<<"$code")
  grep -qF 'rc = sh(returnStatus: true, script: export)' <<<"$dl" && ! grep -q withCredentials <<<"$dl" || fail_if "the DRY_RUN branch must run the export without any credential"
  grep -qF 'unstable(' <<<"$code" && ! grep -qE '\berror\(' <<<"$code"    || fail_if "a failed export must make the run UNSTABLE, never red"
}
t "[jenkinsfile] AI queue: on by default, LAST stage, export sync of the saved list, helm-bot token by name after an unchanged-script check, DRY_RUN without credential, failure = UNSTABLE" \
  "awk \"/stage\\\\('AI queue'/,0\" ci/jenkins/pr-watch.Jenkinsfile" test_ai_queue_jenkinsfile

# Piece 7: stage "AI drafts" starts Helm-AI-draft-check once per new AI draft commit on the fork.
# Expect:    AI_DRAFTS ON by default, DRAFT_JOB default Helm-AI-draft-check; the stage sits BEFORE 'AI queue' (no token
#            exists yet) and uses no credential; it runs 'ai-draft-check.sh due' in the tool image; DRAFT lines are
#            validated (number + 40-hex) before use; the check is queued (wait: false, DRAFT_PR + DRAFT_SHA) BEFORE
#            'mark' (a failed start is retried); DRY_RUN starts and marks nothing; listing / start failures = UNSTABLE.
test_ai_drafts_jenkinsfile() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/pr-watch.Jenkinsfile}" st code
  st=$(awk "/stage\\('AI drafts'\\)/{f=1} /stage\\('AI queue'\\)/{f=0} f" "$J")
  [ -n "$st" ] || { fail_if "stage 'AI drafts' missing (or not before 'AI queue')"; return; }
  code=$(sed 's|//.*$||' <<<"$st")
  grep -qF "booleanParam(name: 'AI_DRAFTS', defaultValue: true," "$J"     || fail_if "AI_DRAFTS must exist and be ON by default (timer runs use the defaults)"
  grep -qF "string(name: 'DRAFT_JOB', defaultValue: 'Helm-AI-draft-check'," "$J" || fail_if "DRAFT_JOB must default to Helm-AI-draft-check"
  grep -qF "when { expression { params.AI_DRAFTS } }" <<<"$code"          || fail_if "the stage must only run with AI_DRAFTS"
  ! grep -qE 'withCredentials|credentials\(|GH_TOKEN' <<<"$code"          || fail_if "no credential in 'AI drafts' (the fork is public)"
  grep -qF 'ci/scripts/ai-draft-check.sh"' <<<"$code" && grep -qF '${run} due > .cache/pr-watch/ai-drafts-due.txt' <<<"$code" || fail_if "must list new drafts with ai-draft-check.sh due"
  grep -qF "if (f.length != 3 || !(f[1] ==~ /[1-9][0-9]{0,5}/) || !(f[2] ==~ /[0-9a-f]{40}/))" <<<"$code" || fail_if "DRAFT lines must be validated before use"
  grep -qF "build job: params.DRAFT_JOB, wait: false," <<<"$code"         || fail_if "the check must be queued without waiting"
  grep -qF "parameters: [string(name: 'DRAFT_PR', value: n), string(name: 'DRAFT_SHA', value: sha)]" <<<"$code" || fail_if "DRAFT_PR / DRAFT_SHA must be passed"
  local b m; b=$(grep -n "build job: params.DRAFT_JOB" <<<"$code" | cut -d: -f1); m=$(grep -n 'sh "${run} mark ${n} ${sha}"' <<<"$code" | cut -d: -f1)
  [ -n "$b" ] && [ -n "$m" ] && [ "$m" -gt "$b" ] || fail_if "the draft commit must be marked AFTER its check was queued"
  grep -qF 'catch (e)' <<<"$(grep -A3 'build job: params.DRAFT_JOB' <<<"$code")" && grep -qF 'continue' <<<"$(grep -A3 'catch (e)' <<<"$code")" || fail_if "a failed start must not be marked (catch -> unstable -> continue)"
  grep -qF 'continue }' <<<"$(grep -F 'if (params.DRY_RUN)' <<<"$code")" || fail_if "DRY_RUN must start and mark nothing"
  grep -qF "unstable('AI drafts: the fork" <<<"$code"                       || fail_if "a failed listing must make the run UNSTABLE (never red: PR runs were started)"
}
t "[jenkinsfile] AI drafts: on by default, before 'AI queue', no credential, due -> validated DRAFT lines -> Helm-AI-draft-check queued before mark, DRY_RUN inert, failures UNSTABLE" \
  "awk \"/stage\\\\('AI drafts'/,/stage\\\\('AI queue'/\" ci/jenkins/pr-watch.Jenkinsfile" test_ai_drafts_jenkinsfile

# Piece 7: LAST stage "AI agent" starts the cloud agent (no schedule) for PRs that still need a draft.
# Expect:    AI_AGENT on by default; AGENT_FIRE_URL empty = a note, nothing started; anything but the exact
#            api.anthropic.com task URL = UNSTABLE and the token is never used; plan without credential; FIRE lines
#            validated; the token (claude-ai-drafts-fire-token, the only credential here) only after an unchanged-script
#            check, passed by NAME; DRY_RUN uses no credential; a failed start / missing credential / unreadable queue /
#            STUCK = UNSTABLE with the reason, never red; WAITING = a note only; the title starts with the colour's meaning.
test_ai_agent_jenkinsfile() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/pr-watch.Jenkinsfile}" st code
  st=$(awk "/stage\\('AI agent'\\)/{f=1; print; next} /stage\\('|^  post /{f=0} f" "$J")
  [ -n "$st" ] || { fail_if "stage 'AI agent' missing"; return; }
  code=$(sed 's|//.*$||' <<<"$st")
  local last; last=$(grep -o "stage('[^']*')" "$J" | tail -1)
  [ "$last" = "stage('AI agent')" ] || fail_if "stage 'AI agent' must be the LAST stage (got $last)"
  grep -qF "booleanParam(name: 'AI_AGENT', defaultValue: true," "$J" || fail_if "AI_AGENT must exist and be ON by default"
  grep -qF "string(name: 'AGENT_FIRE_URL', defaultValue: 'https://api.anthropic.com/v1/claude_code/routines/trig_017tGp5F4YyLbfQs8Pck8V3R/fire'," "$J" \
    || fail_if "AGENT_FIRE_URL must default to the task's fire URL (timed runs use defaults; a Configure value is reset by the Jenkinsfile)"
  grep -qF "when { expression { params.AI_AGENT } }" <<<"$code"       || fail_if "the stage must only run with AI_AGENT"
  grep -qF "if (!url) {" <<<"$code" && grep -qF "AI agent not set up (no AGENT_FIRE_URL)" <<<"$code" || fail_if "empty AGENT_FIRE_URL = a note, nothing started"
  grep -qF 'if (!(url ==~ /https:\/\/api\.anthropic\.com\/v1\/claude_code\/routines\/[A-Za-z0-9_-]+\/fire/))' <<<"$code" || fail_if "AGENT_FIRE_URL must be checked to be exactly the api.anthropic.com task URL"
  local u w; u=$(grep -n 'url ==~' <<<"$code" | cut -d: -f1); w=$(grep -n 'withCredentials' <<<"$code" | cut -d: -f1)
  [ -n "$u" ] && [ -n "$w" ] && [ "$u" -lt "$w" ] || fail_if "the URL must be checked BEFORE the token is given out"
  grep -qF 'ci/scripts/ai-agent-fire.sh"' <<<"$code" && grep -qF '${plan} plan > .cache/pr-watch/ai-agent-plan.txt 2>&1' <<<"$code" || fail_if "must run ai-agent-fire.sh plan (no credential)"
  grep -qF "if (f.length != 3 || !(f[1] ==~ /pr\/[1-9][0-9]{0,5}/) || !(f[2] ==~ /[0-9a-f]{40}/))" <<<"$code" || fail_if "FIRE lines must be validated before use"
  [ "$(grep -c 'withCredentials' <<<"$code")" = 1 ] && grep -qF "withCredentials([string(credentialsId: 'claude-ai-drafts-fire-token', variable: 'CLAUDE_FIRE_TOKEN')])" <<<"$code" \
    || fail_if "exactly one withCredentials: claude-ai-drafts-fire-token as CLAUDE_FIRE_TOKEN"
  grep -qF -- '-e CLAUDE_FIRE_TOKEN -e AGENT_FIRE_URL' <<<"$code"     || fail_if "the token + URL must reach docker by NAME"
  ! grep -qE '\$\{?(env\.)?CLAUDE_FIRE_TOKEN|CLAUDE_FIRE_TOKEN=' <<<"$code" || fail_if "the token value must never be put into a command line"
  local d; d=$(grep -n "diff --quiet HEAD -- ci/scripts/ai-agent-fire.sh" <<<"$code" | cut -d: -f1)
  [ -n "$d" ] && [ -n "$w" ] && [ "$d" -lt "$w" ] || fail_if "ai-agent-fire.sh must be checked unchanged BEFORE the token is given out"
  local dr; dr=$(grep -n 'if (params.DRY_RUN) {' <<<"$code" | cut -d: -f1)
  [ -n "$dr" ] && [ "$dr" -lt "$w" ] && grep -qF 'continue }' <<<"$(grep -F 'if (params.DRY_RUN) {' <<<"$code")" || fail_if "DRY_RUN must start nothing and use no credential"
  grep -qF "unstable('AI agent: the Jenkins credential claude-ai-drafts-fire-token is missing" <<<"$code" || fail_if "missing credential = UNSTABLE with a plain reason"
  grep -qF 'unstable("AI agent: ${why} – tried again next run")' <<<"$code" || fail_if "a failed start = UNSTABLE with the script's reason"
  grep -qF "unstable('AI agent: the AI queue / draft branches could not be read" <<<"$code" || fail_if "unreadable queue = UNSTABLE"
  grep -qF "if (f[0] == 'STUCK') {" <<<"$code" && grep -qF 'unstable("AI agent: PR #${n}: agent started ${mins.intdiv(60)} h ago, still no draft – open the task' <<<"$code" || fail_if "STUCK (no draft after 2 h) = UNSTABLE with the next step"
  grep -qF 'notes.add("PR #${n}: agent started ${mins} min ago, no draft yet")' <<<"$code" || fail_if "WAITING (< 2 h) = a note only, not yellow"
  grep -qE '\berror\("AGENT_REFIRE' <<<"$code" || fail_if "AGENT_REFIRE must be validated"
  [ "$(grep -cE '\berror\(' <<<"$code")" = 3 ] || fail_if "only bad input may be red here (AGENT_REFIRE, unexpected lines) – start problems are yellow"
  grep -qF "GREEN – all done, nothing needs a person" "$J" && grep -qF "YELLOW – PR runs were started as usual, but one step needs a look" "$J" \
    && grep -qF "RED – the watcher could not read GitHub / git or hit an error" "$J" || fail_if "the build title must start with the colour's meaning in plain words"
}
t "[jenkinsfile] AI agent: LAST stage, URL checked exactly before the token, plan without credential, token by name after unchanged-script check, failures/STUCK yellow, WAITING a note, plain-words title" \
  "awk \"/stage\\\\('AI agent'/,0\" ci/jenkins/pr-watch.Jenkinsfile" test_ai_agent_jenkinsfile

# H2 part 2: the watcher's memory is kept in $JENKINS_HOME/helm-watch-state (ci/scripts/watch-state.sh).
# Expect:    stage 'Memory' is the FIRST stage (before anything is started) and runs watch-state.sh restore into
#            $JENKINS_HOME/helm-watch-state, red (plain sh, not returnStatus) when it fails, and refuses an unset
#            JENKINS_HOME; post ALWAYS saves, but only when 'Memory' worked (WATCH_STATE_RESTORED) – before the title is
#            written; a failed save = YELLOW + title note; merge-watch's rebuild WARNING turns the run YELLOW once.
test_memory_jenkinsfile() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/pr-watch.Jenkinsfile}"
  local first; first=$(grep -o "stage('[^']*')" "$J" | head -1)
  [ "$first" = "stage('Memory')" ] || fail_if "stage 'Memory' must be the FIRST stage – the memory is needed before anything is started (got $first)"
  local mem; mem=$(sed -n "/stage('Memory')/,/stage('Watch PRs')/p" "$J")
  grep -qF "sh 'ci/scripts/watch-state.sh restore \"\$WATCH_STATE_DIR\"'" <<<"$mem" || fail_if "'Memory' must run watch-state.sh restore with a plain sh (a failure = red, nothing started)"
  grep -qF 'withEnv(["WATCH_STATE_DIR=${env.JENKINS_HOME}/helm-watch-state"])' <<<"$mem" || fail_if "the store must be \$JENKINS_HOME/helm-watch-state"
  grep -qF "if (!env.JENKINS_HOME) { error(" <<<"$mem" || fail_if "an unset JENKINS_HOME must be red, never a guessed folder"
  local after; after=$(sed -n "/sh 'ci\/scripts\/watch-state.sh restore/,\$p" <<<"$mem" | grep -c "env.WATCH_STATE_RESTORED = 'yes'")
  [ "$after" = 1 ] || fail_if "WATCH_STATE_RESTORED may only be set AFTER the restore worked"
  local post; post=$(sed -n '/^  post {/,$p' "$J")
  grep -qF "if (env.WATCH_STATE_RESTORED == 'yes') {" <<<"$post" || fail_if "post must save only when 'Memory' worked (a stale workspace copy must not overwrite good memory)"
  grep -qF "src = sh(returnStatus: true, script: 'ci/scripts/watch-state.sh save \"\$WATCH_STATE_DIR\"')" <<<"$post" || fail_if "post must run watch-state.sh save (returnStatus: a failed save must not hide the run's result)"
  grep -qE "^            unstable\('Memory: could not be saved" <<<"$(sed -n '/if (src != 0) {/,/^          }/p' <<<"$post")" \
    && grep -qF "', YELLOW: memory NOT saved outside the workspace (see the log)'" <<<"$post" || fail_if "a failed save (src != 0) = YELLOW (unstable, unconditionally) with a title note"
  local s h; s=$(grep -n "watch-state.sh save" <<<"$post" | head -1 | cut -d: -f1); h=$(grep -n "String head = r ==" <<<"$post" | cut -d: -f1)
  [ -n "$s" ] && [ -n "$h" ] && [ "$s" -lt "$h" ] || fail_if "the save must come before the title is written (its YELLOW must show in the title)"
  grep -qF "always {" <<<"$post" || fail_if "the save must be in post { always } (also after a red / aborted run)"
  local wm; wm=$(sed -n "/stage('Watch merges')/,/stage('AI drafts')/p" "$J")
  grep -qF "if (out.contains('# WARNING: no state file – memory rebuilt from the catalog')) {" <<<"$wm" \
    && grep -qF "unstable('Watch merges: the merge memory was missing" <<<"$wm" || fail_if "merge-watch's rebuild WARNING must turn the run YELLOW"
  grep -qF '# WARNING: no state file – memory rebuilt from the catalog' "$REPO/ci/scripts/merge-watch.sh" || fail_if "merge-watch.sh no longer prints the rebuild WARNING the job looks for"
}
t "[jenkinsfile] Memory (H2): first stage restores \$JENKINS_HOME/helm-watch-state (red if not), post always saves only after a good restore, before the title; rebuild WARNING yellow" \
  "grep -n 'Memory\\|watch-state\\|WATCH_STATE' ci/jenkins/pr-watch.Jenkinsfile" test_memory_jenkinsfile

echo
echo "PR watch tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
