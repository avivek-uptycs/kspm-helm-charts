#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/approved-tests.sh: is a PR's AI draft approved, did the approved tests already run, Slack texts.
#
# Each test builds a fake fork (bare git repo with helm-automation + a draft branch) and a stand-in for curl that answers
# GitHub's "pull request" question from a file. Nothing leaves the machine.
#
# Run (repo root, in the CI tool image, ~30 s):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace \
#     bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/tests/approved-tests_test.sh ["part of a test name"]
# RUN_SCRIPT = a copy of approved-tests.sh to test instead (approved-tests_breaks.sh)
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f ci/scripts/approved-tests.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=${RUN_SCRIPT:-$REPO/ci/scripts/approved-tests.sh}
FILTER=${1:-}; PASS=0; FAILN=0; FAILED=()
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
G=(git -c user.name=t -c user.email=t@t -c init.defaultBranch=helm-automation -c commit.gpgsign=false -c safe.directory='*')
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
S1=1111111111111111111111111111111111111111; S2=2222222222222222222222222222222222222222
RP=ci/scripts/tests/approved-tests_test.sh

cat > "$T/curl" <<'EOS'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case $1 in -o) o=$2; shift ;; -D) : > "$2"; shift ;; http*) u=$1 ;; esac; shift; done
echo "$u" >> "$API/calls"
f=$API/${u##*/}.json; [ -f "$f" ] || { echo '{"message":"Not Found"}' > "$o"; printf 404; exit 0; }
cp "$f" "$o"; printf 200
EOS
chmod +x "$T/curl"

newenv() {
  rm -rf "$T/e"; mkdir -p "$T/e/api"; W=$T/e/w; F=$T/e/fork.git; R=$T/e/r
  "${G[@]}" init -q "$W"; mkdir -p "$W/ci/specs"; echo x > "$W/ci/specs/README.md"
  "${G[@]}" -C "$W" add -A; "${G[@]}" -C "$W" commit -qm base
  "${G[@]}" clone -q --bare "$W" "$F"; "${G[@]}" clone -q "$F" "$R" 2>/dev/null
  E=(FORK_URL="$F" API="$T/e/api" CURL="$T/curl" RUNS="$T/e/runs.txt" PULLS="$T/e/pulls.json" PR_STATE="$T/e/state" NOW_EPOCH=1000000)
}
api() { jq -n --arg s "$2" --arg h "$3" --arg t "${4:-Add priority class}" '{number:1,state:$s,title:$t,base:{ref:"main"},head:{sha:$h}}' > "$T/e/api/$1.json"; }
files() {  # files <N> <spec header> <test header>: written in the clone W
  mkdir -p "$W/ci/generated/pr-$1"
  printf '%s\npr: %s\n' "$2" "$1" > "$W/ci/specs/pr-$1.yaml"
  printf '%s\nsuite: t\ntests:\n  - it: a\n  - it: b\n' "$3" > "$W/ci/generated/pr-$1/k8sosquery_test.yaml"
}
push() { "${G[@]}" -C "$W" add -A; "${G[@]}" -C "$W" commit -qm "$1"; "${G[@]}" -C "$W" push -q "$F" "HEAD:${2:-helm-automation}" 2>/dev/null; }
approve() { files "$1" "# REVIEWED 2026-12-22 Ravi K – AI draft" "# REVIEWED 2026-12-22 Ravi K – AI draft"; push "approve $1"; }
draft() {
  "${G[@]}" -C "$W" checkout -q -B d; files "$1" "# AI DRAFT – REVIEW BEFORE COMMITTING (x)" "# AI DRAFT – REVIEW BEFORE COMMITTING (x)"
  echo "pr: $1" > "$W/ci/generated/pr-$1/ai-draft.yaml"; push draft "claude/ai-tests-pr-$1"; DSHA=$("${G[@]}" -C "$W" rev-parse HEAD)
  "${G[@]}" -C "$W" checkout -q helm-automation
}
pulls() { local a=() x; : > "$T/e/state"; for x in "$@"; do a+=("{\"number\":${x%%:*},\"state\":\"open\",\"base\":{\"ref\":\"main\"}}"); echo "${x%%:*} ${x#*:} started" >> "$T/e/state"; done
  (IFS=,; echo "[${a[*]}]") > "$T/e/pulls.json"; }
run() { OUT=$(cd "$R" && env "${E[@]}" "$SCRIPT" "$@" 2>&1); RC=$?; }
rc() { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
has() { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
no() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
text() { OUT=$(jq -r .text "$T/e/m.json"); }
t() {
  [ -n "$FILTER" ] && [[ "$1" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; newenv; "$3"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $1"
  else FAILN=$((FAILN + 1)); FAILED+=("$1"); echo "FAIL  $1"; printf '%s' "$ERR"; echo "  Repro: $RP '$2'"; sed 's/^/    | /' <<<"$OUT" | head -30; fi
}

# ================================================================ what counts as approved
a_ok() { approve 70; run look 70; rc 0; [[ "$OUT" =~ ^APPROVED\ 70\ [0-9a-f]{40}\ Ravi\ K$ ]] || ERR+="  - got: $OUT"$'\n'; }
t "[look] reviewed spec + tests pushed to helm-automation -> APPROVED with the reviewer's name" "[look] reviewed" a_ok
a_none() { run look 70; rc 0; has "WAITING 70 ci/specs/pr-70.yaml is not on helm-automation yet"; }
t "[look] nothing pushed -> WAITING" "nothing pushed" a_none
a_draft() { draft 70; run look 70; rc 0; has "WAITING 70 "; }
t "[look] only the AI's own draft branch exists -> WAITING (the AI can never approve itself)" "own draft branch" a_draft
a_marked() { files 70 "# REVIEWED 2026-12-22 Ravi" "# AI DRAFT – REVIEW BEFORE COMMITTING"; push x; run look 70; has "WAITING 70 ci/generated/pr-70/k8sosquery_test.yaml is pushed but still marked"; }
t "[look] test pushed but still marked REVIEW BEFORE COMMITTING -> WAITING, the file named" "still marked" a_marked
a_specmarked() { files 70 "# AI DRAFT – REVIEW BEFORE COMMITTING" "# REVIEWED 2026-12-22 Ravi"; push x; run look 70; has "WAITING 70 ci/specs/pr-70.yaml is pushed but still marked"; }
t "[look] spec still marked as a draft -> WAITING" "spec still" a_specmarked
a_noline() { files 70 "# REVIEWED 2026-12-22 Ravi" "# tests"; push x; run look 70; has "has no '# REVIEWED <date> <who>' line"; }
t "[look] test without a REVIEWED line -> WAITING" "without a REVIEWED" a_noline
a_name() { files 70 "# REVIEWED 2026-12-22 Your Name – AI draft" "# REVIEWED 2026-12-22 Your Name – AI draft"; push x; run look 70; has "WAITING 70 pushed, but the reviewer's name is still 'Your Name'"; }
t "[look] name in the commands not filled in -> WAITING, said so" "not filled" a_name
a_speconly() { files 70 "# REVIEWED 2026-12-22 Ravi" "x"; rm -r "$W/ci/generated"; push x; run look 70; has "WAITING 70 no test file"; }
t "[look] only the spec pushed, no tests -> WAITING" "only the spec" a_speconly
a_near() { approve 700; run look 70; has "WAITING 70"; }
t "[look] PR 700 approved does not approve PR 70" "PR 700" a_near
a_nofork() { approve 70; run look 70; E+=(FORK_URL="$T/none"); run look 70; rc 2; no APPROVED; no WAITING; }
t "[look] fork cannot be read -> exit 2, never the answer of an earlier look" "cannot be read" a_nofork

# ================================================================ go (draft check, during the 90 minutes)
g_start() { approve 70; api 70 open $S1; run go 70; rc 0; has "START 70 $S1 "; has "Ravi K"; run go 70; has "RAN 70 queued"; }
t "[go] approved + PR open -> START once; asked again -> RAN" "START once" g_start
g_closed() { approve 70; api 70 closed $S1; run go 70; rc 0; has "CLOSED 70 Ravi K"; [ ! -s "$T/e/runs.txt" ] || ERR+="  - nothing may be remembered"$'\n'; }
t "[go] approved but the PR is closed -> CLOSED, not started" "PR is closed" g_closed
g_api() { approve 70; run go 70; rc 2; no START; }
t "[go] GitHub does not answer -> exit 2, not started, not remembered" "does not answer" g_api
g_wait() { run go 70; rc 0; has "WAITING 70"; [ ! -e "$T/e/api/calls" ] || ERR+="  - GitHub must not be asked before the approval (60 requests an hour)"$'\n'; }
t "[go] not approved -> WAITING, GitHub API not used" "API not used" g_wait
g_race() { approve 70; api 70 open $S1; local _; for _ in 1 2 3 4 5 6; do (cd "$R" && env "${E[@]}" "$SCRIPT" claim 70 $S1 $S2 && echo won >> "$T/e/won") & done; wait; [ "$(wc -l < "$T/e/won")" = 1 ] || ERR+="  - $(wc -l < "$T/e/won") jobs won, expected 1"$'\n'; }
t "[memory] 6 jobs claim the same approval at the same moment -> exactly one wins" "same moment" g_race

g_lock() {   # another job holds the memory for 2 s and claims the approval in that time: this claim must wait and then lose
  ( flock 9; : > "$T/e/held"; sleep 2; echo "70 $S1 $S2 queued 1000000" >> "$T/e/runs.txt" ) 9> "$T/e/runs.txt.lock" &
  until [ -e "$T/e/held" ]; do sleep 0.1; done
  run claim 70 $S1 $S2; rc 1; wait
}
t "[memory] another job is writing the memory -> this one waits, then sees that claim" "is writing" g_lock

# ================================================================ due (the 09:00 watcher)
d_late() { approve 70; pulls 70:$S1 71:$S2; run due; rc 0; has "APPROVED 70 $S1 "; has "# PR #71: not approved"; no "APPROVED 71"; }
t "[due] late approval: no new PR commit, but approved tests -> APPROVED; the PR without approval is not" "late approval" d_late
d_once() { approve 70; pulls 70:$S1; run due; local id; id=$(awk '/^APPROVED/{print $4}' <<<"$OUT"); run claim 70 $S1 "$id"; rc 0; run due; no "APPROVED 70"; has "nothing to do"; run claim 70 $S1 "$id"; rc 1; }
t "[due] started once -> never again on the next day" "next day" d_once
d_manual() { approve 70; pulls 70:$S1; "${G[@]}" -C "$R" pull -q; run record 70 $S1 build:12; has "RECORDED 70 build:12"; run due; no "APPROVED 70"; has "build:12"; }
t "[due] a person already ran Helm-automation by hand -> not started again" "by hand" d_manual
d_closed() { approve 70; pulls 71:$S2; run due; rc 0; no "APPROVED 70"; }
t "[due] PR closed (not in the open list) -> not started" "not in the open" d_closed
d_edit() { approve 70; pulls 70:$S1; "${G[@]}" -C "$R" pull -q; run record 70 $S1 build:12; echo "  - it: c" >> "$W/ci/generated/pr-70/k8sosquery_test.yaml"; push edit; run due; has "APPROVED 70 $S1"; }
t "[due] approved tests edited later -> started again" "edited later" d_edit
d_newcommit() { approve 70; pulls 70:$S1; : > "$T/e/state"; run due; no "APPROVED 70"; has "that normal run will include"
  echo "70 $S1 nochart" > "$T/e/state"; run due; no "APPROVED 70"; }
t "[due] newest PR commit has no run yet -> left to the normal run" "no run yet" d_newcommit
d_both() { approve 70; pulls 70:$S1; E+=(STARTED_NOW="66 70"); run due; no "APPROVED 70"; has "includes the approved tests"; unset 'E[-1]'; run due; no "APPROVED 70"; }
t "[due] new commit + approval in the same watcher run -> one run, remembered" "one run" d_both
d_lost() { approve 70; pulls 70:$S1; run due; run claim 70 $S1 "$(awk '/^APPROVED/{print $4}' <<<"$OUT")"; E+=(NOW_EPOCH=1050000); run due; has "APPROVED 70"; }
t "[due] queued more than 12 h ago and never built -> started again (nothing is lost)" "never built" d_lost
d_bad() { echo '{"message":"limit"}' > "$T/e/pulls.json"; run due; rc 2; no "# 0 PR"; }
t "[due] PR list unreadable -> exit 2, never 'nothing to do'" "list unreadable" d_bad

# ================================================================ record / release (Helm-automation)
r_auto() { approve 70; "${G[@]}" -C "$R" pull -q; run record 70 $S1 build:12; run record 70 $S1 build:13 auto; rc 3; has "ALREADY 70 build:12"; run record 70 $S1 build:12 auto; rc 0; run record 70 $S2 build:14 auto; rc 0; }
t "[record] automatic build after another build ran the same tests -> exit 3; a new PR commit runs" "automatic build" r_auto
r_person() { approve 70; "${G[@]}" -C "$R" pull -q; run record 70 $S1 build:12; run record 70 $S1 build:13; rc 0; has "RECORDED 70 build:13"; }
t "[record] a person starts it again by hand -> always runs" "always runs" r_person
r_queued() { approve 70; "${G[@]}" -C "$R" pull -q; api 70 open $S1; run go 70; run record 70 $S1 build:12 auto; rc 0; has RECORDED; }
t "[record] the build the draft check queued runs (its own claim does not stop it)" "own claim" r_queued
r_none() { run record 70 $S1 build:12 auto; rc 0; has "NONE 70"; [ ! -s "$T/e/runs.txt" ] || ERR+="  - nothing may be remembered"$'\n'; }
t "[record] PR without approved tests -> NONE, runs as usual" "as usual" r_none
r_abort() { approve 70; pulls 70:$S1; "${G[@]}" -C "$R" pull -q; run record 70 $S1 build:12; run release 70 $S1 build:11; run due; no "APPROVED 70"; run release 70 $S1 build:12; rc 0; run due; has "APPROVED 70"; }
t "[release] stopped build does not count as done; another build's release changes nothing" "stopped build" r_abort

# ================================================================ Slack texts
m_ask() { draft 70; api 70 open $S1 'Add <!channel> & class'; E+=(BUILD_URL=https://j/1/); run message ask 70 "$DSHA" 1 3 30 READY "$T/e/m.json"; rc 0; text
  has "*PR #70: new tests need approval (message 1 of 3)*"; has "Add &lt;!channel&gt; &amp; class"; no "<!channel>"; has "GREEN – 2 new test(s), all valid"; has "Next reminder in 30 minutes"; has "https://j/1/"; }
t "[slack] request: PR, test count, result, next step; a PR title cannot call @channel" "[slack] request" m_ask
m_last() { draft 70; api 70 open $S1; run message ask 70 "$DSHA" 3 3 30 GAPS "$T/e/m.json"; text; has "message 3 of 3"; has "Last message"; has "CHART_BRANCH=pr/70"; has "YELLOW"; no "all valid"; no "Next reminder"; }
t "[slack] 3rd message says it is the last + how to approve later; GAPS is not called valid" "3rd message" m_last
m_almost() { draft 70; api 70 open $S1; files 70 "# REVIEWED 2026-12-22 Ravi" "# REVIEW BEFORE COMMITTING"; push x; run message ask 70 "$DSHA" 2 3 30 READY "$T/e/m.json"; text; has "*Almost approved:* ci/generated/pr-70/k8sosquery_test.yaml is pushed but still marked"; }
t "[slack] pushed but still marked as a draft -> the reminder says what is missing" "what is missing" m_almost
m_closed() { draft 70; api 70 closed $S1; run message ask 70 "$DSHA" 1 3 30 READY "$T/e/m.json"; rc 4; [ ! -e "$T/e/m.json" ] || ERR+="  - no message may be written"$'\n'; }
t "[slack] PR closed meanwhile -> exit 4, nobody is asked" "closed meanwhile" m_closed
m_run() {  # the copy-and-paste commands of the message, run exactly as they are in a reviewer's clone
  draft 70; api 70 open $S1; run message ask 70 "$DSHA" 1 3 30 READY "$T/e/m.json"; text
  sed -n '/^```$/,/^```$/p' <<<"$OUT" | grep -v '^```' > "$T/e/cmds"
  "${G[@]}" clone -q "$F" "$T/e/rev" 2>/dev/null
  (cd "$T/e/rev" && bash -e "$T/e/cmds") > /dev/null 2>&1; run look 70; has "name is still 'Your Name'"
  sed -i 's/Your Name/Ravi K/' "$T/e/cmds"; rm -rf "$T/e/rev"; "${G[@]}" -C "$F" update-ref refs/heads/helm-automation "$("${G[@]}" -C "$W" rev-parse helm-automation)"
  "${G[@]}" clone -q "$F" "$T/e/rev" 2>/dev/null
  OUT=$(cd "$T/e/rev" && bash -e "$T/e/cmds" 2>&1); RC=$?; rc 0
  run look 70; [[ "$OUT" =~ ^APPROVED\ 70\ [0-9a-f]{40}\ Ravi\ K$ ]] || ERR+="  - after the commands: $OUT"$'\n'
  OUT=$("${G[@]}" -C "$F" ls-tree -r --name-only helm-automation); no ai-draft.yaml; no .bak
}
t "[slack] the commands in the message, run as they are, approve the tests (and leave no draft note / .bak behind)" "commands in" m_run
m_cluster() {  # the draft also has a cluster test: the same commands must take it along, marked as reviewed
  draft 70; "${G[@]}" -C "$W" checkout -q d; mkdir -p "$W/ci/cluster-cases/pr-70"; printf '# AI DRAFT – REVIEW BEFORE COMMITTING (x)\nid: pr70-a\n' > "$W/ci/cluster-cases/pr-70/a.yaml"
  "${G[@]}" -C "$W" add -A; "${G[@]}" -C "$W" commit -qm c; "${G[@]}" -C "$W" push -q -f "$F" HEAD:claude/ai-tests-pr-70 2>/dev/null; DSHA=$("${G[@]}" -C "$W" rev-parse HEAD); "${G[@]}" -C "$W" checkout -q helm-automation
  api 70 open $S1; run message ask 70 "$DSHA" 1 3 30 READY "$T/e/m.json"; text; has "GREEN – 2 new test(s) and 1 cluster test(s), all valid"
  sed -n '/^```$/,/^```$/p' <<<"$OUT" | grep -v '^```' | sed 's/Your Name/Ravi K/' > "$T/e/cmds"; "${G[@]}" clone -q "$F" "$T/e/rev" 2>/dev/null
  OUT=$(cd "$T/e/rev" && bash -e "$T/e/cmds" 2>&1); RC=$?; rc 0; run look 70; has "APPROVED 70"
  OUT=$("${G[@]}" -C "$F" show helm-automation:ci/cluster-cases/pr-70/a.yaml 2>&1; "${G[@]}" -C "$F" ls-tree -r --name-only helm-automation); has "# REVIEWED"; has "Ravi K"; no "REVIEW BEFORE"; no .bak
}
t "[slack] draft with a cluster test -> counted; the commands approve it too" "with a cluster test" m_cluster
a_cluster() { approve 70; mkdir -p "$W/ci/cluster-cases/pr-70"; echo '# AI DRAFT – REVIEW BEFORE COMMITTING' > "$W/ci/cluster-cases/pr-70/a.yaml"; push c; run look 70; no "APPROVED 70"; has "a.yaml is pushed but still marked"; }
t "[look] cluster test still marked as a draft -> WAITING, said so" "cluster test still" a_cluster
m_page() { draft 70; api 70 open $S1; run message ask 70 "$DSHA" 1 3 30 READY "$T/e/m.json"; text; no "one page"; has "*Review:* "
  E+=(PAGE_URL=https://j/1/review.html); run message ask 70 "$DSHA" 1 3 30 READY "$T/e/m.json"; text; has "*Review:* <https://j/1/review.html|the tests, what is missing and what to do (one page)> · files: "; has "/compare/helm-automation...claude/ai-tests-pr-70"
  local msg=$OUT; run commands 70; rc 0; has "git push"; [[ "$msg" == *"$OUT"* ]] || ERR+="  - 'commands' must print exactly the message's commands"$'\n'
  run commands 70 cluster; has "ci/cluster-cases/pr-70"; run commands x; rc 2; }
t "[slack] with a review page -> the message links it; 'commands' = the message's commands" "PAGE_URL" m_page
m_late() { run message late 70 $S1 "Ravi K" "$T/e/m.json"; rc 0; text; has "*PR #70: approved tests found* (approved by Ravi K). Helm-automation has started for commit 1111111"; }
t "[slack] late approval found by the watcher" "found by" m_late
u_bad() { local a; for a in "" "look" "look x" "look 070" "claim 70 abc $S1" "record 70 $S1 12" "release 70 $S1 me" "message ask 70 $S1 1 3 30 BROKEN f" "nope"; do run $a; rc 2; done; }
t "[usage] bad arguments -> exit 2" "[usage]" u_bad

# ================================================================ Helm-automation (static)
j_main() {
  local J=${RUN_JENKINSFILE:-$REPO/Jenkinsfile} f
  f=$(sed -n '/^def approvedRunRecord/,/^def buildReport/p' "$J")
  grep -q '^          approvedRunRecord()$' "$J" || ERR+="  - Chart branch must record the run"$'\n'
  grep -qF "aborted { script { approvedRunForget() } }" "$J" || ERR+="  - a stopped build must be forgotten"$'\n'
  grep -qF "\${env.PR_SHA ? ' auto' : ''}" <<<"$f" || ERR+="  - only a build started by a job (PR_SHA) may be stopped as a duplicate"$'\n'
  grep -qF "currentBuild.result = 'NOT_BUILT'" <<<"$f" && grep -qF "if (rc == 3) {" <<<"$f" || ERR+="  - duplicate -> NOT_BUILT"$'\n'
  ! grep -q withCredentials <<<"$f" || ERR+="  - no credential needed"$'\n'
}
t "[jenkinsfile] Helm-automation records its run, forgets a stopped one, stops only automatic duplicates" "[jenkinsfile]" j_main

echo; echo "Approved tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
