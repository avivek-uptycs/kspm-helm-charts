#!/usr/bin/env bash
# =============================================================================
# pr-watch.sh – P2 (PR automation plan, piece 2): which pull-request commits need a Helm-automation run?
#
# The Jenkins job Helm-PR-watch (ci/jenkins/pr-watch.Jenkinsfile) runs this every 10 minutes:
#   plan  – lists the open PRs into main of $REPO_SLUG (GitHub API, read-only, no login: 1 call per run) and prints
#           one START line per PR whose NEWEST commit changes chart files and was not started before.
#           Only the newest commit of a PR is ever started (an older one is never started later).
#           A commit that changes no chart file (only tests/, .helmignore, *.md, or nothing under charts/) is
#           remembered and not looked at again. At most MAX_START runs per call; the rest start on the next call.
#           PRs no longer open (closed or merged) are dropped from the state.
#           It also saves the PR list it read (a valid JSON list only, written atomically) to $PULLS_OUT, so the
#           stage "AI queue" (ci/scripts/ai-queue-export.sh) uses the same answer and needs no second API call.
#           A failed run never overwrites the last good list.
#   mark <N> <sha> – Jenkins calls this right after it started the run for PR <N> at <sha>; only then is the commit
#           remembered. A run that could not be started is therefore tried again on the next call (no commit is lost);
#           a commit that was started is never started twice (no duplicate builds).
#
# It only READS: the GitHub API and the PRs' git refs (refs/pull/<N>/head). It never runs anything from a PR (no
# template rendering, no scripts), needs no credentials, and writes only its state file and refs/pr-watch/* in the
# local git repo.
#
# Usage (repo root, inside the CI tool image: needs curl, jq, git >= 2.38):
#   ci/scripts/pr-watch.sh plan
#   ci/scripts/pr-watch.sh mark 66 9249e0c1ef125e39a53b04d586d0271b9e1a2276
# Env: REPO_SLUG (default uptycslabs/kspm-helm-charts), REPO_URL (default https://github.com/$REPO_SLUG.git),
#      GITHUB_API (default https://api.github.com), GH_READ_TOKEN (optional, Jenkins: helm-bot-github-token – 5000 API
#      requests an hour instead of 60; lib/github-list.sh), CURL (tests), STATE (default .cache/pr-watch/state),
#      MAX_START (default 5), PULLS_JSON (tests: read the PR list from this file instead of the API),
#      PULLS_OUT (default .cache/pr-watch/pulls.json: where plan saves the PR list it read).
# Output of plan (stdout):  START pr/<N> <sha> <branch|fork> <title>   – one per run to start
#                           # <text>                                   – what was decided and why
# State file: one line per PR: "<N> <sha> started|nochart".
# Exit codes: 0 = ok (maybe nothing to start), 2 = usage error, or the PR list / git could not be read (nothing
#             started, state unchanged).
# =============================================================================
set -euo pipefail

REPO_SLUG=${REPO_SLUG:-uptycslabs/kspm-helm-charts}
REPO_URL=${REPO_URL:-https://github.com/$REPO_SLUG.git}
GITHUB_API=${GITHUB_API:-https://api.github.com}
STATE=${STATE:-.cache/pr-watch/state}
MAX_START=${MAX_START:-5}
PULLS_OUT=${PULLS_OUT:-.cache/pr-watch/pulls.json}
g() { git -c safe.directory="$PWD" "$@"; }
die() { echo "ERROR: $*" >&2; exit 2; }
# shellcheck source=lib/github-list.sh
. "$(dirname "$0")/lib/github-list.sh"     # gh_list: the PR list, with GH_READ_TOKEN if Jenkins gives it
usage() { echo "Usage: $0 plan | $0 mark <PR number> <40-hex commit>" >&2; exit 2; }

[ -d .git ] || die "run from the repo root of a git checkout"
[[ "$MAX_START" =~ ^[1-9][0-9]?$ ]] || die "MAX_START must be 1-99, got '$MAX_START'"
case "$REPO_URL" in -*) die "REPO_URL must not start with '-'" ;; esac
mkdir -p "$(dirname "$STATE")"; touch "$STATE"

# ------------------------------------------------------------------ state
declare -A SHA=() KIND=()
load_state() {
  local n s k line
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$line" ] && continue
    read -r n s k <<<"$line"
    if [[ "$n" =~ ^[1-9][0-9]*$ ]] && [[ "$s" =~ ^[0-9a-f]{40}$ ]] && [[ "$k" =~ ^(started|nochart)$ ]]; then
      SHA[$n]=$s; KIND[$n]=$k
    else
      echo "# WARNING: ignored a broken line in $STATE: $line"
    fi
  done < "$STATE"
}
save_state() {   # rewrite atomically (a crash mid-write must not lose the whole state)
  local n tmp; tmp=$(mktemp "$STATE.XXXXXX")
  for n in "${!SHA[@]}"; do echo "$n ${SHA[$n]} ${KIND[$n]}"; done | sort -n > "$tmp"
  mv -f "$tmp" "$STATE"
}

# ------------------------------------------------------------------ mark
if [ "${1:-}" = mark ]; then
  [ $# -eq 3 ] || usage
  [[ "$2" =~ ^[1-9][0-9]*$ ]] || die "PR number must be digits without leading zeros, got '$2'"
  [[ "$3" =~ ^[0-9a-f]{40}$ ]] || die "commit must be 40 lowercase hex characters, got '$3'"
  load_state > /dev/null
  SHA[$2]=$3; KIND[$2]=started; save_state
  echo "# marked: PR #$2 @ ${3:0:7} started"
  exit 0
fi
[ "${1:-}" = plan ] && [ $# -eq 1 ] || usage

# ------------------------------------------------------------------ plan
load_state
if [ -n "${PULLS_JSON:-}" ]; then
  PULLS=$(cat "$PULLS_JSON") || die "cannot read PULLS_JSON=$PULLS_JSON"
else
  url="$GITHUB_API/repos/$REPO_SLUG/pulls?state=open&base=main&per_page=100"
  gh_list "$url" "open PRs"     # sets PULLS; exits 2 with a plain reason (limit used up / network / ...)
  [ -z "$GH_NOTE" ] || echo "# WARNING: $GH_NOTE"     # token refused -> read without login; Jenkins turns yellow
fi
# Anything but a JSON list (an error object such as a rate-limit message, HTML, an empty answer) must never be read
# as "no open PRs" – that would forget every PR.
jq -e 'type == "array"' > /dev/null 2>&1 <<<"$PULLS" \
  || die "the PR list is not what GitHub returns (nothing started, state unchanged): $(head -c 300 <<<"$PULLS")"
# One TSV line per open PR into main: number, head sha, head repo (empty = deleted fork), title (tabs/newlines removed).
LIST=$(jq -r --arg slug "$REPO_SLUG" '
  if type != "array" then error("the PR list is not a JSON array") else . end
  | .[] | select(.base.ref == "main" and .state == "open")
  | [ (.number|tostring), .head.sha, (.head.repo.full_name // ""), (.title | gsub("[\t\r\n]"; " ")) ] | @tsv' <<<"$PULLS" 2>&1) \
  || die "the PR list is not what GitHub returns (nothing started, state unchanged): $(head -c 300 <<<"$LIST")"
# The list is valid: save it for the stage "AI queue" (temp file + rename: a reader never sees half a file).
mkdir -p "$(dirname "$PULLS_OUT")"
[ ! -d "$PULLS_OUT" ] || die "could not save the PR list to $PULLS_OUT: it is a directory (nothing started, state unchanged)"
tmp_pulls=$(mktemp "$PULLS_OUT.XXXXXX") && printf '%s\n' "$PULLS" > "$tmp_pulls" && mv -f "$tmp_pulls" "$PULLS_OUT" \
  || { rm -f "${tmp_pulls:-}"; die "could not save the PR list to $PULLS_OUT (nothing started, state unchanged)"; }
count=$(jq 'length' <<<"$PULLS")
[ "$count" -lt 100 ] || echo "# WARNING: 100 or more open PRs – only the first page (100) is looked at"

declare -A OPEN=()
CANDIDATES=()
while IFS=$'\t' read -r n sha repo title; do
  [ -z "${n:-}" ] && continue
  [[ "$n" =~ ^[1-9][0-9]*$ ]] && [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "# WARNING: skipped an entry with a strange number/commit: $n $sha"; continue; }
  OPEN[$n]=1
  if [ "${SHA[$n]:-}" = "$sha" ]; then
    echo "# PR #$n @ ${sha:0:7}: ${KIND[$n]} before – nothing to do"; continue
  fi
  CANDIDATES+=("$n"$'\t'"$sha"$'\t'"$repo"$'\t'"$title")
done <<<"$LIST"

# PRs in the state that are no longer open: closed or merged (merges are handled by plan piece 9).
for n in "${!SHA[@]}"; do
  [ -n "${OPEN[$n]:-}" ] || { echo "# PR #$n is no longer open (closed or merged) – forgotten"; unset 'SHA[$n]' 'KIND[$n]'; }
done

if [ ${#CANDIDATES[@]} -gt 0 ]; then
  # Fetch main and the new PR heads in one go (no PR code is run: only its files are compared).
  specs=("+refs/heads/main:refs/pr-watch/main")
  for c in "${CANDIDATES[@]}"; do specs+=("+refs/pull/${c%%$'\t'*}/head:refs/pr-watch/pr/${c%%$'\t'*}"); done
  if ! err=$(g fetch --quiet --no-tags -- "$REPO_URL" "${specs[@]}" 2>&1); then
    # One missing ref (PR just closed) fails the whole fetch: fetch main alone, then each PR on its own.
    g fetch --quiet --no-tags -- "$REPO_URL" "${specs[0]}" 2>/dev/null \
      || die "could not fetch main from $REPO_URL (nothing started, state unchanged): $err"
    for c in "${CANDIDATES[@]}"; do
      n=${c%%$'\t'*}
      g fetch --quiet --no-tags -- "$REPO_URL" "+refs/pull/$n/head:refs/pr-watch/pr/$n" 2>/dev/null \
        || { echo "# WARNING: PR #$n: refs/pull/$n/head could not be fetched – tried again next time"; g update-ref -d "refs/pr-watch/pr/$n" 2>/dev/null || true; }
    done
  fi
fi

started=0
for c in "${CANDIDATES[@]}"; do
  IFS=$'\t' read -r n sha repo title <<<"$c"
  head=$(g rev-parse -q --verify "refs/pr-watch/pr/$n^{commit}" 2>/dev/null) || continue   # fetch failed (warned)
  if [ "$head" != "$sha" ]; then
    echo "# PR #$n: GitHub listed ${sha:0:7}, its ref is already at ${head:0:7} – the newer one is used"; sha=$head
    [ "${SHA[$n]:-}" = "$sha" ] && { echo "# PR #$n @ ${sha:0:7}: ${KIND[$n]} before – nothing to do"; continue; }
  fi
  base=$(g merge-base refs/pr-watch/main "$head" 2>/dev/null) \
    || { echo "# WARNING: PR #$n @ ${sha:0:7}: no common history with main – skipped (tried again next time)"; continue; }
  # Same rule as the Spec stage (D6): tests/, .helmignore and *.md under charts/ do not count.
  files=$(g diff --name-only "$base" "$head" -- charts/ | grep -Ev '^charts/[^/]+/(tests/|\.helmignore$)|\.md$' || true)
  if [ -z "$files" ]; then
    echo "# PR #$n @ ${sha:0:7}: changes no chart file – remembered, not started"
    SHA[$n]=$sha; KIND[$n]=nochart; continue
  fi
  if [ "$started" -ge "$MAX_START" ]; then
    echo "# PR #$n @ ${sha:0:7}: waits for the next run (at most $MAX_START starts per run)"; continue
  fi
  if [ "$repo" = "$REPO_SLUG" ]; then from=branch; else from=fork; fi
  echo "START pr/$n $sha $from $title"
  started=$((started + 1))
done
save_state
echo "# $started run(s) to start, ${#OPEN[@]} open PR(s) into main"
