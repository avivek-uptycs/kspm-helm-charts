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
#           NO STATE FILE (first run, or the workspace was wiped – review item H2): the memory is rebuilt from the
#           catalog ($CATALOG): a merged PR it lists is remembered as "baseline" (already handled), one it does not list
#           is started like any new merge. A WARNING line says so. No / unreadable / empty catalog -> exit 2, nothing
#           started, no state written (never "everything handled" by guess).
#   mark <N> <merge sha> – Jenkins calls this right after it queued Helm-add-to-suite for PR <N>; only then is the
#           merge remembered. A start that failed is tried again next time; a started merge is never started twice.
#   Merged PRs are never forgotten (unlike open PRs): a PR that drops out of the API window and comes back (someone
#   comments on it) must not be started again.
#
# It only READS: the GitHub API and main's git history. Runs no PR code, needs no credentials, writes only its state
# file and refs/merge-watch/main in the local git repo.
#
# Usage (repo root, inside the CI tool image: needs curl, jq, git; yq when there is no state file):
#   ci/scripts/merge-watch.sh plan
#   ci/scripts/merge-watch.sh mark 66 0123456789abcdef0123456789abcdef01234567
# Env: REPO_SLUG (default uptycslabs/kspm-helm-charts), REPO_URL (default https://github.com/$REPO_SLUG.git),
#      GITHUB_API (default https://api.github.com), GH_READ_TOKEN (optional, Jenkins: helm-bot-github-token – 5000 API
#      requests an hour instead of 60; lib/github-list.sh), CURL (tests), STATE (default .cache/merge-watch/state),
#      CATALOG (default ci/features/catalog.yaml), MAX_START (default 3), PULLS_JSON (tests: read the PR list from this file instead of the API).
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
CATALOG=${CATALOG:-ci/features/catalog.yaml}
MAX_START=${MAX_START:-3}
g() { git -c safe.directory="$PWD" "$@"; }
die() { echo "ERROR: $*" >&2; exit 2; }
# shellcheck source=lib/github-list.sh
. "$(dirname "$0")/lib/github-list.sh"     # gh_list: the PR list, with GH_READ_TOKEN if Jenkins gives it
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
  gh_list "$url" "closed PRs"     # sets PULLS; exits 2 with a plain reason (limit used up / network / ...)
  [ -z "$GH_NOTE" ] || echo "# WARNING: $GH_NOTE"     # token refused -> read without login; Jenkins turns yellow
fi
# Anything but a JSON list (rate-limit message, HTML, empty answer) must never be read as "nothing merged".
jq -e 'type == "array"' > /dev/null 2>&1 <<<"$PULLS" \
  || die "the PR list is not what GitHub returns (nothing started, state unchanged): $(head -c 300 <<<"$PULLS")"
# One TSV line per merged PR into main, oldest merge first: number, merge commit, title (tabs/newlines removed).
LIST=$(jq -r '
  [ .[] | select(.base.ref == "main" and (.merged_at // "") != "") ] | sort_by(.merged_at) | .[]
  | [ (.number|tostring), (.merge_commit_sha // ""), (.title // "" | gsub("[\t\r\n]"; " ")) ] | @tsv' <<<"$PULLS" 2>&1) \
  || die "the PR list is not what GitHub returns (nothing started, state unchanged): $(head -c 300 <<<"$LIST")"

# No state file (first run ever, or the Jenkins workspace was wiped – review item H2): the memory is rebuilt from the
# catalog, never guessed. A merged PR the catalog lists (a feature's prs: or not_features) was handled -> baseline; one it
# does not list was NOT handled -> it goes through the normal start path below (on main? at most MAX_START per run).
# check-catalog.sh requires every PR on main to be in the catalog, so nothing merged is lost and nothing old restarted.
if [ "$FIRST_RUN" = yes ]; then
  [ -f "$CATALOG" ] || die "no state file and no catalog $CATALOG – cannot tell which merges were handled (nothing started, no state written)"
  IN_CAT=$( { yq -r '.features[].prs[]' "$CATALOG" && yq -r '(.not_features // [])[].pr' "$CATALOG"; } 2>&1) \
    || die "no state file and the catalog $CATALOG cannot be read (nothing started, no state written): $(head -c 300 <<<"$IN_CAT")"
  IN_CAT=$( { grep -v '^[[:space:]]*$' <<<"$IN_CAT" || true; } | sort -u)
  [ -n "$IN_CAT" ] || die "no state file and the catalog $CATALOG lists no PR – refusing to start every merge (nothing started, no state written)"
  bad=$( { grep -vE '^[1-9][0-9]*$' <<<"$IN_CAT" || true; } | head -3 | tr '\n' ' ')   # no bad entry: grep exits 1 (set -e)
  [ -z "$bad" ] || die "no state file and the catalog $CATALOG has PR entries that are not numbers: $bad(nothing started, no state written)"
  n_base=0; n_new=0
  while IFS=$'\t' read -r n sha title; do
    [[ "${n:-}" =~ ^[1-9][0-9]*$ ]] && [[ "${sha:-}" =~ ^[0-9a-f]{40}$ ]] || continue
    if grep -qxF -- "$n" <<<"$IN_CAT"; then SHA[$n]=$sha; KIND[$n]=baseline; n_base=$((n_base + 1))
    else n_new=$((n_new + 1)); fi
  done <<<"$LIST"
  echo "# WARNING: no state file – memory rebuilt from the catalog $CATALOG: $n_base merged PR(s) listed there = already handled (baseline), $n_new not listed = to start"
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
