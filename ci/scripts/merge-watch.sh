#!/usr/bin/env bash
# =============================================================================
# merge-watch.sh – piece 9 (PR automation plan, "Add to suite"): which merged PRs still need their tests added?
#
# The Jenkins job Helm-PR-watch (ci/jenkins/pr-watch.Jenkinsfile, stage "Watch merges") runs this every 10 minutes:
#   plan  – lists the most recently updated closed PRs into main of $REPO_SLUG (GitHub API, read-only, no login:
#           1 call per run) and prints one MERGED line per PR that was merged, is not handled yet, and whose merge
#           commit is already on main. Oldest merge first; at most MAX_START per call (the rest on the next call).
#           Closed-but-not-merged PRs are ignored. A merge commit not on main yet (GitHub is ahead of git) is tried
#           again on the next call.
#           FIRST RUN (no state file yet): every merged PR in the list is remembered as "baseline" and none is started
#           – they were merged before this watcher existed (the catalog already lists them, checked by Catalog).
#   mark <N> <merge sha> – Jenkins calls this right after it queued Helm-add-to-suite for PR <N>; only then is the
#           merge remembered. A start that failed is tried again next time; a started merge is never started twice.
#   Merged PRs are never forgotten (unlike open PRs): a PR that drops out of the API window and comes back (someone
#   comments on it) must not be started again.
#
# It only READS: the GitHub API and main's git history. Runs no PR code, needs no credentials, writes only its state
# file and refs/merge-watch/main in the local git repo.
#
# Usage (repo root, inside the CI tool image: needs curl, jq, git):
#   ci/scripts/merge-watch.sh plan
#   ci/scripts/merge-watch.sh mark 66 0123456789abcdef0123456789abcdef01234567
# Env: REPO_SLUG (default uptycslabs/kspm-helm-charts), REPO_URL (default https://github.com/$REPO_SLUG.git),
#      GITHUB_API (default https://api.github.com), STATE (default .cache/merge-watch/state),
#      MAX_START (default 3), PULLS_JSON (tests: read the PR list from this file instead of the API).
# Output of plan (stdout):  MERGED pr/<N> <merge sha> <title>   – one per Helm-add-to-suite run to start
#                           # <text>                            – what was decided and why
# State file: one line per PR: "<N> <merge sha> started|baseline".
# Exit codes: 0 = ok (maybe nothing to start), 2 = usage error, or the PR list / main could not be read (nothing
#             started, state unchanged).
# =============================================================================
set -euo pipefail

REPO_SLUG=${REPO_SLUG:-uptycslabs/kspm-helm-charts}
REPO_URL=${REPO_URL:-https://github.com/$REPO_SLUG.git}
GITHUB_API=${GITHUB_API:-https://api.github.com}
STATE=${STATE:-.cache/merge-watch/state}
MAX_START=${MAX_START:-3}
g() { git -c safe.directory="$PWD" "$@"; }
die() { echo "ERROR: $*" >&2; exit 2; }
usage() { echo "Usage: $0 plan | $0 mark <PR number> <40-hex merge commit>" >&2; exit 2; }

[ -d .git ] || [ -f .git ] || die "run from the repo root of a git checkout"
[[ "$MAX_START" =~ ^[1-9][0-9]?$ ]] || die "MAX_START must be 1-99, got '$MAX_START'"
case "$REPO_URL" in -*) die "REPO_URL must not start with '-'" ;; esac
FIRST_RUN=no; [ -f "$STATE" ] || FIRST_RUN=yes
mkdir -p "$(dirname "$STATE")"

# ------------------------------------------------------------------ state
declare -A SHA=() KIND=()
load_state() {
  local n s k line
  [ -f "$STATE" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$line" ] && continue
    read -r n s k <<<"$line"
    if [[ "$n" =~ ^[1-9][0-9]*$ ]] && [[ "$s" =~ ^[0-9a-f]{40}$ ]] && [[ "$k" =~ ^(started|baseline)$ ]]; then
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
  [[ "$3" =~ ^[0-9a-f]{40}$ ]] || die "merge commit must be 40 lowercase hex characters, got '$3'"
  load_state > /dev/null
  SHA[$2]=$3; KIND[$2]=started; save_state
  echo "# marked: PR #$2 merge ${3:0:7} started"
  exit 0
fi
[ "${1:-}" = plan ] && [ $# -eq 1 ] || usage

# ------------------------------------------------------------------ plan
load_state
if [ -n "${PULLS_JSON:-}" ]; then
  PULLS=$(cat "$PULLS_JSON") || die "cannot read PULLS_JSON=$PULLS_JSON"
else
  url="$GITHUB_API/repos/$REPO_SLUG/pulls?state=closed&base=main&sort=updated&direction=desc&per_page=50"
  PULLS=$(curl -fsS --max-time 30 --retry 2 --retry-delay 5 -H 'Accept: application/vnd.github+json' "$url" 2>&1) \
    || die "could not list closed PRs from $url (nothing started, state unchanged): $(head -c 300 <<<"$PULLS")"
fi
# Anything but a JSON list (rate-limit message, HTML, empty answer) must never be read as "nothing merged".
jq -e 'type == "array"' > /dev/null 2>&1 <<<"$PULLS" \
  || die "the PR list is not what GitHub returns (nothing started, state unchanged): $(head -c 300 <<<"$PULLS")"
# One TSV line per merged PR into main, oldest merge first: number, merge commit, title (tabs/newlines removed).
LIST=$(jq -r '
  [ .[] | select(.base.ref == "main" and (.merged_at // "") != "") ] | sort_by(.merged_at) | .[]
  | [ (.number|tostring), (.merge_commit_sha // ""), (.title // "" | gsub("[\t\r\n]"; " ")) ] | @tsv' <<<"$PULLS" 2>&1) \
  || die "the PR list is not what GitHub returns (nothing started, state unchanged): $(head -c 300 <<<"$LIST")"

if [ "$FIRST_RUN" = yes ]; then
  n_base=0
  while IFS=$'\t' read -r n sha title; do
    [[ "${n:-}" =~ ^[1-9][0-9]*$ ]] && [[ "${sha:-}" =~ ^[0-9a-f]{40}$ ]] || continue
    SHA[$n]=$sha; KIND[$n]=baseline; n_base=$((n_base + 1))
  done <<<"$LIST"
  save_state
  echo "# first run: $n_base merged PR(s) remembered as already handled (baseline) – nothing started"
  echo "# 0 run(s) to start"
  exit 0
fi

CANDIDATES=()
while IFS=$'\t' read -r n sha title; do
  [ -z "${n:-}" ] && continue
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || { echo "# WARNING: skipped an entry with a strange number: $n"; continue; }
  if [ -n "${SHA[$n]:-}" ]; then echo "# PR #$n: ${KIND[$n]} before – nothing to do"; continue; fi
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "# WARNING: PR #$n is merged but has no merge commit yet – tried again next time"; continue; }
  CANDIDATES+=("$n"$'\t'"$sha"$'\t'"$title")
done <<<"$LIST"

started=0
if [ ${#CANDIDATES[@]} -gt 0 ]; then
  err=$(g fetch --quiet --no-tags -- "$REPO_URL" "+refs/heads/main:refs/merge-watch/main" 2>&1) \
    || die "could not fetch main from $REPO_URL (nothing started, state unchanged): $err"
  for c in "${CANDIDATES[@]}"; do
    IFS=$'\t' read -r n sha title <<<"$c"
    if ! g merge-base --is-ancestor "$sha" refs/merge-watch/main 2>/dev/null; then
      echo "# PR #$n: merge commit ${sha:0:7} is not on main yet – tried again next time"; continue
    fi
    if [ "$started" -ge "$MAX_START" ]; then
      echo "# PR #$n: waits for the next run (at most $MAX_START starts per run)"; continue
    fi
    echo "MERGED pr/$n $sha $title"
    started=$((started + 1))
  done
fi
save_state
echo "# $started run(s) to start"
