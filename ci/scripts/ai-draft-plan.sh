#!/usr/bin/env bash
# =============================================================================
# ai-draft-plan.sh – piece 7 via a scheduled Claude cloud agent (ci/ai/README.md): which open uptycslabs PRs need an
# AI DRAFT of their spec + tests? Cheap and deterministic, so a cloud run with nothing to do stops after this script.
#
# A PR gets a draft (one DRAFT line) only when ALL hold:
#   - it is open and into main of $REPO_SLUG, with a well-formed number and head commit;
#   - helm-automation (BASE_REF) has no ci/specs/pr-<N>.yaml and no ci/generated/pr-<N>/ yet (QA has not started);
#   - our fork has no branch claude/ai-tests-pr-<N> yet. ONE DRAFT PER PR: a new commit on the PR does NOT redraft (that
#     would spend usage again and overwrite QA's edits on the draft branch). QA deletes the branch to ask for a new draft;
#   - its newest commit changes chart files (not only charts/<chart>/tests/, .helmignore or *.md) compared with main.
# Oldest PR first; at most MAX_DRAFTS per run (the rest: next run). ONLY=<N>: only PR <N> is considered (the run was
# started by Helm-PR-watch for that PR – a PR the agent keeps failing on can then never block a newer one).
#
# The PR list comes from the branch ai-queue of OUR FORK (queue/pr-<N>.json, written on every run of the Jenkins
# job Helm-PR-watch, ci/scripts/ai-queue-export.sh): the cloud agent's session cannot read uptycslabs through the
# GitHub API (403 "GitHub access to this repository is not enabled for this session"), but it can read our fork and
# git-fetch uptycslabs' public refs. A missing ai-queue branch or a broken queue file is an ERROR (exit 2), never
# "no PRs". If Jenkins stops, the queue gets old: a PR closed meanwhile may still get a draft (QA ignores it); the
# commit drafted is still the PR's newest (refs/pull/<N>/head is fetched from uptycslabs).
#
# It only READS: the fork's ai-queue branch and branch list, git refs of the PRs / main (refs/pull/<N>/head). No GitHub
# API call. It never runs anything from a PR. Writes nothing but refs/ai-draft/* in the local git repo.
#
# Usage (repo root = a checkout of our fork's helm-automation; needs jq, git):
#   ci/scripts/ai-draft-plan.sh
# Env: REPO_SLUG   (uptycslabs/kspm-helm-charts) where the PRs are     REPO_URL (https://github.com/$REPO_SLUG.git)
#      FORK_URL    (the "origin" remote's URL) our fork, where the draft branches live
#      BASE_REF    (HEAD) helm-automation as checked out                MAX_DRAFTS (1) drafts per run, 1-9
#      ONLY        a PR number: consider only that PR (the run's request text names it)
#      PULLS_JSON  tests only: the PR list from a file instead of the fork's ai-queue
# Output (stdout): DRAFT pr/<N> <head sha> <title>   – one per PR to draft now
#                  # <text>                          – what was decided and why
# Exit: 0 = ok (maybe nothing to draft) · 2 = usage error, or the queue / git could not be read (nothing to draft).
# =============================================================================
set -uo pipefail

REPO_SLUG=${REPO_SLUG:-uptycslabs/kspm-helm-charts}
REPO_URL=${REPO_URL:-https://github.com/$REPO_SLUG.git}
BASE_REF=${BASE_REF:-HEAD}
MAX_DRAFTS=${MAX_DRAFTS:-1}
g() { git -c safe.directory='*' "$@"; }
die() { echo "ERROR: $*" >&2; exit 2; }

[ $# -eq 0 ] || die "usage: ci/scripts/ai-draft-plan.sh   (no arguments; see the header for the environment)"
g rev-parse --git-dir > /dev/null 2>&1 || die "run from the repo root of a git checkout"
[[ "$MAX_DRAFTS" =~ ^[1-9]$ ]] || die "MAX_DRAFTS must be 1-9, got '$MAX_DRAFTS'"
ONLY=${ONLY:-}
[ -z "$ONLY" ] || [[ "$ONLY" =~ ^[1-9][0-9]{0,5}$ ]] || die "ONLY must be a PR number, got '$ONLY'"
FORK_URL=${FORK_URL:-$(g remote get-url origin 2>/dev/null)} || true
[ -n "$FORK_URL" ] || die "no FORK_URL and no 'origin' remote"
for u in "$REPO_URL" "$FORK_URL"; do case "$u" in -*) die "a repository URL must not start with '-': $u" ;; esac; done
BASE=$(g rev-parse -q --verify "$BASE_REF^{commit}") || die "BASE_REF '$BASE_REF' is not a commit"

# ---- the PR list (anything but a JSON array is an error, never "no PRs")
if [ -n "${PULLS_JSON:-}" ]; then
  PULLS=$(cat "$PULLS_JSON") || die "cannot read PULLS_JSON=$PULLS_JSON"
else
  # the fork's ai-queue: every queue/pr-<N>.json must be a JSON object whose number is <N>
  out=$(g fetch --quiet --no-tags -- "$FORK_URL" "+refs/heads/ai-queue:refs/ai-draft/queue" 2>&1) \
    || die "could not read the AI queue (branch ai-queue of $FORK_URL – written by Jenkins Helm-PR-watch, stage 'AI queue'): $(head -c 300 <<<"$out")"
  PULLS=$(g ls-tree --name-only refs/ai-draft/queue queue/ 2>/dev/null | while IFS= read -r f; do
      [[ "$f" =~ ^queue/pr-([1-9][0-9]*)\.json$ ]] || continue
      n=${BASH_REMATCH[1]}
      g show "refs/ai-draft/queue:$f" | jq -ec --argjson n "$n" 'if type == "object" and .number == $n then . else error("x") end' 2>/dev/null \
        || echo "BROKEN $f"
    done)
  broken=$(grep '^BROKEN ' <<<"$PULLS" | head -3 | cut -d' ' -f2 | paste -sd ' ' -)
  [ -z "$broken" ] || die "broken file(s) in the AI queue (not a JSON object with the number of its name): $broken"
  PULLS=$(jq -sc . <<<"$PULLS") || die "the AI queue could not be read as JSON"
  echo "# PR list from the fork's ai-queue @ $(g rev-parse --short refs/ai-draft/queue): $(jq length <<<"$PULLS") open PR(s)"
fi
jq -e 'type == "array"' > /dev/null 2>&1 <<<"$PULLS" || die "the PR list is not what GitHub returns: $(head -c 300 <<<"$PULLS")"
LIST=$(jq -r '[.[] | select(.base.ref == "main" and .state == "open")] | sort_by(.number) | .[]
  | [(.number|tostring), (.head.sha // ""), ((.title // "") | gsub("[\t\r\n]"; " "))] | @tsv' <<<"$PULLS") \
  || die "the PR list is not what GitHub returns"

# ---- the fork's existing draft branches (one ls-remote; failure = error, never "no drafts")
FORK_HEADS=$(g ls-remote --heads -- "$FORK_URL" 'claude/ai-tests-pr-*' 2>&1) \
  || die "could not list the draft branches of the fork $FORK_URL: $(head -c 300 <<<"$FORK_HEADS")"
declare -A DRAFTED=()
while read -r _ ref; do
  [[ "$ref" =~ ^refs/heads/claude/ai-tests-pr-([1-9][0-9]*)$ ]] && DRAFTED[${BASH_REMATCH[1]}]=1
done <<<"$FORK_HEADS"

g fetch --quiet --no-tags -- "$REPO_URL" "+refs/heads/main:refs/ai-draft/main" 2>/dev/null || die "could not fetch main from $REPO_URL"

drafts=0; waiting=0; only_seen=""
while IFS=$'\t' read -r n sha title; do
  [ -z "${n:-}" ] && continue
  if [ -n "$ONLY" ] && [ "$n" != "$ONLY" ]; then continue; fi
  only_seen=1
  if ! [[ "$n" =~ ^[1-9][0-9]*$ ]] || ! [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    echo "# WARNING: skipped an entry with a strange number / commit: $n $sha"; continue
  fi
  if g cat-file -e "$BASE:ci/specs/pr-$n.yaml" 2>/dev/null || [ -n "$(g ls-tree --name-only "$BASE" "ci/generated/pr-$n/" 2>/dev/null)" ]; then
    echo "# PR #$n: QA already has ci/specs/pr-$n.yaml or ci/generated/pr-$n/ on helm-automation – no draft"; continue
  fi
  if [ -n "${DRAFTED[$n]:-}" ]; then
    echo "# PR #$n: drafted before (branch claude/ai-tests-pr-$n) – one draft per PR; delete the branch for a new one"; continue
  fi
  if ! g fetch --quiet --no-tags -- "$REPO_URL" "+refs/pull/$n/head:refs/ai-draft/pr/$n" 2>/dev/null; then
    echo "# WARNING: PR #$n: refs/pull/$n/head could not be fetched – tried again next run"; continue
  fi
  head=$(g rev-parse "refs/ai-draft/pr/$n")
  [ "$head" = "$sha" ] || { echo "# PR #$n: GitHub listed ${sha:0:7}, its ref is at ${head:0:7} – the newer one is used"; sha=$head; }
  mb=$(g merge-base refs/ai-draft/main "$sha" 2>/dev/null) || { echo "# WARNING: PR #$n shares no history with main – skipped"; continue; }
  changed=$(g diff --name-only "$mb" "$sha" -- charts ':(exclude)charts/*/tests/*' ':(exclude)charts/*/.helmignore' ':(exclude)*.md' | head -1)
  if [ -z "$changed" ]; then echo "# PR #$n @ ${sha:0:7}: changes no chart file – no draft"; continue; fi
  # the limit counts only PRs that really need a draft (a PR without chart changes never makes another one wait)
  if [ "$drafts" -ge "$MAX_DRAFTS" ]; then waiting=$((waiting + 1)); echo "# PR #$n waits for the next run (MAX_DRAFTS=$MAX_DRAFTS)"; continue; fi
  echo "DRAFT pr/$n $sha $title"; drafts=$((drafts + 1))
done <<<"$LIST"
[ -z "$ONLY" ] || [ -n "$only_seen" ] || echo "# ONLY=$ONLY: PR #$ONLY is not an open PR into main in the queue (closed or merged?) – nothing to draft"
echo "# $drafts PR(s) to draft now, $waiting waiting for a later run${ONLY:+ (ONLY=$ONLY)}"
exit 0
