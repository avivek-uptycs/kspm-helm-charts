#!/usr/bin/env bash
# =============================================================================
# approved-tests.sh – after the AI draft of a PR was checked: has a person approved the tests, and did they already run?
#
# "Approved" = a person pushed the reviewed files to branch helm-automation of OUR FORK (no pull request):
#   ci/specs/pr-<N>.yaml + at least one ci/generated/pr-<N>/*_test.yaml, every test file with a "# REVIEWED <date> <who>"
#   line, and no "REVIEW BEFORE COMMITTING" left in any of them (the same rule as add-to-suite.sh).
#
# One memory ($RUNS, outside every workspace) is shared by Helm-PR-watch, Helm-AI-draft-check and Helm-automation:
#   "<N> <PR commit> <tests id> <queued|build:NUMBER> <epoch>"   tests id = fingerprint of exactly those approved files
#   – the same PR commit + the same approved files are never started twice AUTOMATICALLY; edited tests or a new PR commit
#     are something new. Helm-automation records every run, also one started by hand, so the automatic ones see it.
#   – "queued" older than QUEUED_MAX seconds without a build = the start was lost, it counts as not run.
#
# Usage (repo root, CI tool image):
#   look <N>                     APPROVED <N> <tests id> <who>  |  WAITING <N> <why not approved yet>
#   go <N>                       Helm-AI-draft-check, while it waits: as look, but approved -> is the PR still open (GitHub
#                                API) and not run yet -> remembered as queued:  START <N> <PR commit> <tests id> <who>
#                                else  CLOSED <N> <who>  |  RAN <N> <by>
#   due                          Helm-PR-watch (after pr-watch.sh plan + mark): every OPEN PR of $PULLS with approved tests
#                                that did not run yet, one line  APPROVED <N> <PR commit> <tests id> <who>. A PR whose run
#                                was started a moment ago (STARTED_NOW="70 71") is only remembered: that run covers both.
#   claim <N> <sha> <id>         remember as queued: exit 0, or 1 when it was already started / run
#   release <N> <sha> <by>       forget what <by> remembered (the start failed, or the build was stopped)
#   record <N> <sha> <build> [auto]   Helm-automation: this build runs the approved tests of its own checkout (HEAD).
#                                auto = started by another job: exit 3 when ANOTHER build already ran them.
#   message ask <N> <draft sha> <round> <rounds> <minutes> <READY|GAPS> <out.json>   the Slack text asking for approval;
#                                exit 4 = the PR is closed, nobody is asked
#   commands <N> [cluster]       the commands that approve a draft, as in the message (cluster = it has cluster tests)
#   message late <N> <sha> <who> <out.json>     the Slack text "approved tests found, Helm-automation started"
# Exit codes: 0 ok · 1 / 3 / 4 as above · 2 could not read something / usage – never "approved".
# Env: FORK_URL · FORK_BRANCH (helm-automation) · REPO_SLUG (uptycslabs/kspm-helm-charts) · GITHUB_API ·
#      RUNS (.cache/approved/runs.txt) · PULLS (.cache/pr-watch/pulls.json) · PR_STATE
#      (.cache/pr-watch/state) · STARTED_NOW · QUEUED_MAX (43200) · NOW_EPOCH (tests) · BUILD_URL · CURL (tests) ·
#      PAGE_URL (message ask: the page "AI Test Review" of this draft)
# =============================================================================
set -uo pipefail
g() { git -c safe.directory='*' "$@"; }
die() { echo "ERROR: $*" >&2; exit 2; }
usage() { sed -n '/^# Usage/,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

FORK_URL=${FORK_URL:-https://github.com/avivek-uptycs/kspm-helm-charts.git}
FORK_BRANCH=${FORK_BRANCH:-helm-automation}
REPO_SLUG=${REPO_SLUG:-uptycslabs/kspm-helm-charts}
GITHUB_API=${GITHUB_API:-https://api.github.com}
RUNS=${RUNS:-.cache/approved/runs.txt}
PULLS=${PULLS:-.cache/pr-watch/pulls.json}; PULLS_FILE=$PULLS
PR_STATE=${PR_STATE:-.cache/pr-watch/state}
QUEUED_MAX=${QUEUED_MAX:-43200}
SUITE=refs/approved-tests/suite
MARK='REVIEW BEFORE COMMITTING'
# shellcheck source=lib/github-list.sh
. "$(dirname "$0")/lib/github-list.sh"

now() { echo "${NOW_EPOCH:-$(date +%s)}"; }
is_n() { [[ "$1" =~ ^[1-9][0-9]{0,5}$ ]]; }
is_sha() { [[ "$1" =~ ^[0-9a-f]{40}$ ]]; }
is_by() { [[ "$1" =~ ^(queued|build:[1-9][0-9]*)$ ]]; }

fetch_suite() {
  local e
  e=$(g fetch -q --no-tags "$FORK_URL" "+refs/heads/$FORK_BRANCH:$SUITE" 2>&1) || die "could not read branch $FORK_BRANCH of $FORK_URL (${e:0:120})"
}

# approval <N> <ref>: sets ID (empty = not approved), WHO, WHY
approval() {
  local n=$1 ref=$2 list f c tests=0 rv
  ID=""; WHO=""; WHY=""
  list=$(g ls-tree -r "$ref" -- "ci/specs/pr-$n.yaml" "ci/generated/pr-$n/" "ci/cluster-cases/pr-$n/") || die "could not list the files of PR #$n at $ref"
  list=$(awk -F'\t' -v s="ci/specs/pr-$n.yaml" '$2 == s || $2 ~ /_test\.yaml$/ || $2 ~ /^ci\/cluster-cases\//' <<<"$list")
  grep -q "ci/specs/pr-$n.yaml\$" <<<"$list" || { WHY="ci/specs/pr-$n.yaml is not on $FORK_BRANCH yet"; return 0; }
  while IFS=$'\t' read -r _ f; do
    c=$(g show "$ref:$f") || die "could not read $f at $ref"
    ! grep -q "$MARK" <<<"$c" || { WHY="$f is pushed but still marked $MARK"; return 0; }
    [[ "$f" == *_test.yaml ]] || continue
    tests=$((tests + 1))
    rv=$(grep -m1 -E '^# REVIEWED ' <<<"$c") || { WHY="$f is pushed but has no '# REVIEWED <date> <who>' line"; return 0; }
    [ -n "$WHO" ] || WHO=$(sed -E 's/^# REVIEWED +([0-9]{4}-[0-9]{2}-[0-9]{2} *)?//; s/ +(–|-) .*$//' <<<"$rv" | tr -cd 'A-Za-z0-9 ._-' | cut -c1-40)
  done <<<"$list"
  [ "$tests" -gt 0 ] || { WHY="no test file in ci/generated/pr-$n/ on $FORK_BRANCH yet"; return 0; }
  [ "$WHO" != "Your Name" ] || { WHY="pushed, but the reviewer's name is still 'Your Name'"; WHO=""; return 0; }
  WHO=${WHO:-unknown}
  ID=$(g hash-object --stdin <<<"$list") || die "git hash-object failed"
}

# ------------------------------------------------------------------ the shared memory
locked() {   # locked <function> <args…>: one job at a time
  mkdir -p "$(dirname "$RUNS")" && : >> "$RUNS" || die "cannot write $RUNS"
  ( flock -w 60 9 || die "$RUNS is locked for more than 60 s"; "$@" ) 9> "$RUNS.lock"
}
ran_by() {   # who started / ran it: prints "queued" / "build:12", nothing when nobody did
  awk -v n="$1" -v s="$2" -v i="$3" -v now="$(now)" -v max="$QUEUED_MAX" \
    '$1 == n && $2 == s && $3 == i && !($4 == "queued" && now - $5 > max) { print $4; exit }' "$RUNS" 2>/dev/null
}
put() {      # put <N> <sha> <id> <by>: replace the line
  { awk -v n="$1" -v s="$2" -v i="$3" '!($1 == n && $2 == s && $3 == i)' "$RUNS"; echo "$1 $2 $3 $4 $(now)"; } > "$RUNS.tmp" \
    && mv -f "$RUNS.tmp" "$RUNS" || die "cannot write $RUNS"
}
do_claim() { [ -z "$(ran_by "$1" "$2" "$3")" ] || exit 1; put "$1" "$2" "$3" queued; }
do_release() { awk -v n="$1" -v s="$2" -v b="$3" '!($1 == n && $2 == s && $4 == b)' "$RUNS" > "$RUNS.tmp" && mv -f "$RUNS.tmp" "$RUNS" || die "cannot write $RUNS"; }
do_record() {
  local by; by=$(ran_by "$1" "$2" "$3")
  if [ "${5:-}" = auto ] && [[ "$by" == build:* ]] && [ "$by" != "$4" ]; then
    echo "ALREADY $1 $by"; exit 3; fi
  put "$1" "$2" "$3" "$4"; echo "RECORDED $1 $4"
}

# pr_info <N>: sets PR_OPEN (yes/no), PR_HEAD, PR_TITLE. One API call, no login. Unreadable -> exit 2.
pr_info() {
  local j
  j=$(PULLS=""; gh_list "$GITHUB_API/repos/$REPO_SLUG/pulls/$1" "PR #$1" && printf '%s' "$PULLS") || exit 2
  PR_HEAD=$(jq -r '.head.sha // empty' <<<"$j" 2>/dev/null)
  is_sha "$PR_HEAD" || die "GitHub's answer for PR #$1 is not a pull request: ${j:0:120}"
  PR_OPEN=$(jq -r 'if .state == "open" and .base.ref == "main" then "yes" else "no" end' <<<"$j")
  PR_TITLE=$(jq -r '.title // "" | gsub("[\r\n\t]"; " ")' <<<"$j")
}

go() {
  local by
  fetch_suite; approval "$1" "$SUITE"
  [ -n "$ID" ] || { echo "WAITING $1 $WHY"; return 0; }
  pr_info "$1"
  [ "$PR_OPEN" = yes ] || { echo "CLOSED $1 $WHO"; return 0; }
  locked do_claim "$1" "$PR_HEAD" "$ID"
  case $? in
    0) echo "START $1 $PR_HEAD $ID $WHO" ;;
    1) by=$(ran_by "$1" "$PR_HEAD" "$ID"); echo "RAN $1 $by" ;;
    *) exit 2 ;;
  esac
}

due() {
  local n sha kind by found=0
  jq -e 'type == "array"' "$PULLS_FILE" > /dev/null 2>&1 || die "$PULLS_FILE is not a PR list (pr-watch.sh plan writes it)"
  fetch_suite
  while read -r n; do
    is_n "$n" || continue
    approval "$n" "$SUITE"
    [ -n "$ID" ] || { echo "# PR #$n: not approved – $WHY"; continue; }
    read -r sha kind < <(awk -v n="$n" '$1 == n { print $2, $3; exit }' "$PR_STATE" 2>/dev/null)
    if [ "${kind:-}" != started ] || ! is_sha "${sha:-}"; then
      echo "# PR #$n: approved, but its newest commit has no run yet – that normal run will include the approved tests"; continue; fi
    if [[ " ${STARTED_NOW:-} " == *" $n "* ]]; then
      locked do_claim "$n" "$sha" "$ID"; [ $? != 2 ] || exit 2
      echo "# PR #$n: approved; the run started a moment ago for ${sha:0:7} includes the approved tests"; continue; fi
    by=$(ran_by "$n" "$sha" "$ID")
    [ -z "$by" ] || { echo "# PR #$n: approved tests already started for ${sha:0:7} ($by) – nothing to do"; continue; }
    echo "APPROVED $n $sha $ID $WHO"; found=$((found + 1))
  done < <(jq -r '.[] | select(.state == "open" and .base.ref == "main") | .number' "$PULLS_FILE" | sort -n)
  echo "# $found PR(s) with approved tests to start"
}

# ------------------------------------------------------------------ Slack texts
write_json() { mkdir -p "$(dirname "$2")" && jq -n --arg t "$1" '{text: $t}' > "$2" || die "could not write $2"; }
esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' <<<"$1"; }   # a PR title must never become a Slack link or @channel

# the commands a reviewer copies (tested as they are, ci/scripts/tests/approved-tests_test.sh)
approve_commands() {   # approve_commands <N> [<has cluster tests>]
  local cc="" cy=""; [ -z "${2:-}" ] || { cc=" ci/cluster-cases/pr-$1"; cy=" ci/cluster-cases/pr-$1/*.yaml"; }
  cat <<CMDS
NAME="Your Name"
git fetch $FORK_URL $FORK_BRANCH && git checkout -B approve-pr-$1 FETCH_HEAD
git fetch $FORK_URL claude/ai-tests-pr-$1
git checkout FETCH_HEAD -- ci/specs/pr-$1.yaml ci/generated/pr-$1$cc
git rm -qf ci/generated/pr-$1/ai-draft.yaml
sed -i.bak "s|^# .*$MARK|# REVIEWED \$(date +%F) \$NAME – AI draft|" ci/specs/pr-$1.yaml ci/generated/pr-$1/*.yaml$cy
rm -f ci/specs/pr-$1.yaml.bak ci/generated/pr-$1/*.bak${cc:+$cc/*.bak}
git add ci/specs/pr-$1.yaml ci/generated/pr-$1$cc && git commit -m "Approve tests for PR #$1"
git push $FORK_URL HEAD:$FORK_BRANCH
CMDS
}

message_ask() {
  local n=$1 sha=$2 round=$3 rounds=$4 minutes=$5 verdict=$6 out=$7 ref f c count=0 ncl web check next pushed="" t
  pr_info "$n"
  [ "$PR_OPEN" = yes ] || { echo "CLOSED $n"; exit 4; }
  ref=refs/approved-tests/draft-$n
  g fetch -q --no-tags "$FORK_URL" "+refs/heads/claude/ai-tests-pr-$n:$ref" 2>/dev/null || die "could not fetch the draft branch of PR #$n"
  while IFS= read -r f; do
    [[ "$f" == *_test.yaml ]] || continue
    c=$(g show "$sha:$f" | yq '.tests | length') && [[ "$c" =~ ^[0-9]+$ ]] || die "could not count the tests in $f"
    count=$((count + c))
  done < <(g ls-tree -r --name-only "$sha" -- "ci/generated/pr-$n/")
  [ "$count" -gt 0 ] || die "no tests found in the draft ${sha:0:7} of PR #$n"
  ncl=$(g ls-tree -r --name-only "$sha" -- "ci/cluster-cases/pr-$n/" | grep -c .)
  fetch_suite; approval "$n" "$SUITE"
  # pushed, but not finished: say what is missing instead of only asking again
  case $WHY in *pushed*) pushed=$'\n'"*Almost approved:* $WHY" ;; esac
  web=${FORK_URL%.git}
  [ "$ncl" = 0 ] || count+=" new test(s) and $ncl cluster"
  check="GREEN – $count new test(s), all valid"; [ "$ncl" = 0 ] || check="GREEN – $count test(s), all valid"
  [ "$verdict" = READY ] || { check=${check/GREEN/YELLOW}; check="${check%, all valid}, but something is not tested or not checked yet (see the build)"; }
  next="Helm-automation starts by itself after the push."
  if [ "$round" -lt "$rounds" ]; then next+=" Next reminder in $minutes minutes."
  else next+=" Last message: without a push in $minutes minutes this build ends. You can still approve later – the 09:00 IST weekday run picks it up, or run Helm-automation with CHART_BRANCH=pr/$n."; fi
  t="*PR #$n: new tests need approval (message $round of $rounds)*
*PR:* <https://github.com/$REPO_SLUG/pull/$n|$(esc "$PR_TITLE")>
*Check:* $check$pushed
*Review:* ${PAGE_URL:+<$PAGE_URL|the tests, what is missing and what to do (one page)> · files: }$web/compare/$FORK_BRANCH...claude/ai-tests-pr-$n
*To approve:* put your name in line 1 and run this in a clone of our fork (write access needed, no pull request):
\`\`\`
$(approve_commands "$n" "${ncl#0}")
\`\`\`
*Next:* $next"
  [ -z "${BUILD_URL:-}" ] || t+=$'\n'"*Build:* $BUILD_URL"
  write_json "$t" "$out"
}

message_late() {
  local t
  t="*PR #$1: approved tests found* (approved by $(esc "$3")). Helm-automation has started for commit ${2:0:7}: existing + approved tests.
https://github.com/$REPO_SLUG/pull/$1"
  [ -z "${BUILD_URL:-}" ] || t+=$'\n'"*Started by:* $BUILD_URL"
  write_json "$t" "$4"
}

if [ "${1:-}" = commands ]; then { [ $# = 2 ] || [ $# = 3 ]; } && is_n "$2" || usage; approve_commands "$2" "${3:-}"; exit 0; fi   # needs no git
g rev-parse --git-dir > /dev/null 2>&1 || die "run from the repo root of a git checkout"
[[ "$QUEUED_MAX" =~ ^[1-9][0-9]*$ ]] || die "QUEUED_MAX must be seconds, got '$QUEUED_MAX'"
cmd=${1:-}; [ $# = 0 ] || shift
case $cmd in
  look) [ $# = 1 ] && is_n "$1" || usage
        fetch_suite; approval "$1" "$SUITE"; if [ -n "$ID" ]; then echo "APPROVED $1 $ID $WHO"; else echo "WAITING $1 $WHY"; fi ;;
  go)   [ $# = 1 ] && is_n "$1" || usage; go "$1" ;;
  due)  [ $# = 0 ] || usage; due ;;
  claim)   [ $# = 3 ] && is_n "$1" && is_sha "$2" && is_sha "$3" || usage; locked do_claim "$@"; exit $? ;;
  release) [ $# = 3 ] && is_n "$1" && is_sha "$2" && is_by "$3" || usage; locked do_release "$@"; exit $? ;;
  record)  { [ $# = 3 ] || { [ $# = 4 ] && [ "$4" = auto ]; }; } && is_n "$1" && is_sha "$2" && [[ "$3" =~ ^build:[1-9][0-9]*$ ]] || usage
           approval "$1" HEAD; [ -n "$ID" ] || { echo "NONE $1 $WHY"; exit 0; }
           locked do_record "$1" "$2" "$ID" "$3" "${4:-}"; exit $? ;;
  message) case ${1:-} in
             ask)  [ $# = 8 ] && is_n "$2" && is_sha "$3" && [[ "$4 $5 $6" =~ ^[1-9]\ [1-9]\ [1-9][0-9]*$ ]] && [[ "$7" =~ ^(READY|GAPS)$ ]] || usage
                   message_ask "$2" "$3" "$4" "$5" "$6" "$7" "$8" ;;
             late) [ $# = 5 ] && is_n "$2" && is_sha "$3" || usage; message_late "$2" "$3" "$4" "$5" ;;
             *) usage ;;
           esac ;;
  *) usage ;;
esac
