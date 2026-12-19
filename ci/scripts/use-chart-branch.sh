#!/usr/bin/env bash
# =============================================================================
# use-chart-branch.sh – C2: test a developer's branch with OUR tests, without merging anything for real.
#
# 1. Fetches <branch> and main from <repo>. <branch> may also be a pull request: pr/<number> (e.g. pr/66) fetches
#    refs/pull/<number>/head – the PR's newest commit. GitHub keeps that ref for every PR: open, closed or merged,
#    from a branch of the repo or from a fork, and it needs no login for a public repo (P1, 2026-12-17).
# 2. Combines them the way the PR merge would ("branch + latest main"), in memory only
#    (git merge-tree: no checkout, no commit, nothing pushed).
#    - Conflict  -> FAILS: the developer has not pulled the latest main; they must update the branch.
#    - Clean     -> continues; notes how many main commits the branch was missing.
# 3. Replaces the chart code in this workspace (charts/<chart>/ except tests/ and .helmignore) with the
#    combined result. Our tests, snapshots, profiles and scripts stay as they are.
# Jenkins throws the workspace changes away at the start of the next build (git clean + checkout).
#
# Usage (from the repo root, inside the CI tool image – needs git >= 2.38 for merge-tree):
#   ci/scripts/use-chart-branch.sh <repo-url> <branch>
#   ci/scripts/use-chart-branch.sh https://github.com/uptycslabs/kspm-helm-charts.git add-priority-class
#   ci/scripts/use-chart-branch.sh https://github.com/uptycslabs/kspm-helm-charts.git pr/66
#
# Writes the summary also to $RESULTS_DIR/chart-under-test.txt (default ci-results/).
# Exit codes: 0 = charts replaced, 1 = branch conflicts with main (developer must update it),
#             2 = usage error / branch, PR, main or chart not found / fetch failed / pr/<N> also exists as a branch,
#             4 = SUPERSEDED: EXPECT_SHA is set and the branch / PR is no longer at that commit (nothing tested).
# Origin (piece 8b): the summary says "origin: upstream" only when the code under test is PROVEN to come from
#   uptycslabs/kspm-helm-charts itself – a branch of that repo, or a PR whose head repo (GitHub API, no login) is that
#   repo AND whose head commit is the one fetched. Anything else – a fork, another repo URL, a deleted fork, API down /
#   rate-limited, commit moved – is "origin: fork" (fail closed): cluster scenarios never run fork code (piece 6/8b).
#   Env: GITHUB_API (default https://api.github.com), UPSTREAM_SLUG (default uptycslabs/kspm-helm-charts).
# Env: EXPECT_SHA (set by the PR watcher, piece 2): the 40-hex commit this run was started for. If the PR has moved on
#      since, the run stops (exit 4): only the newest commit of a PR is tested, by the run the watcher starts for it.
# =============================================================================
set -euo pipefail

usage() { echo "Usage: $0 <repo-url> <branch>" >&2; exit 2; }
[ $# -eq 2 ] || usage
REPO_URL=$1; BRANCH=$2
[ -n "$REPO_URL" ] && [ -n "$BRANCH" ] || usage
[ -f ci/values-profiles/profiles.yaml ] && [ -d .git ] || { echo "ERROR: run from the repo root of a git checkout" >&2; exit 2; }
RESULTS_DIR=${RESULTS_DIR:-ci-results}
mkdir -p "$RESULTS_DIR"
SUMMARY="$RESULTS_DIR/chart-under-test.txt"
g() { git -c safe.directory="$PWD" -c user.name=ci -c user.email=ci@localhost "$@"; }
# Reject names git would not accept as a branch (spaces, ";", "..", leading "-" ...) before using them.
g check-ref-format --branch "$BRANCH" > /dev/null 2>&1 || {
  echo "ERROR: '$BRANCH' is not a valid branch name (check for spaces or special characters)." >&2; exit 2; }
case "$REPO_URL" in -*) echo "ERROR: repo URL must not start with '-'" >&2; exit 2 ;; esac
EXPECT_SHA=${EXPECT_SHA:-}
[ -z "$EXPECT_SHA" ] || [[ "$EXPECT_SHA" =~ ^[0-9a-f]{40}$ ]] || {
  echo "ERROR: EXPECT_SHA must be a full 40-character lowercase commit id, got '$EXPECT_SHA'." >&2; exit 2; }

# pr/<number> = a pull request (its head commit); anything else = a branch.
PR=""; SRCREF="refs/heads/$BRANCH"; WHAT="branch '$BRANCH'"; ON=$BRANCH
if [[ "$BRANCH" =~ ^pr/([0-9]+)$ ]]; then
  PR=${BASH_REMATCH[1]}
  [[ "$PR" =~ ^[1-9][0-9]{0,6}$ ]] || {
    echo "ERROR: '$BRANCH' is not a PR number: write it as on GitHub, 1 or more, without leading zeros (e.g. pr/66)." >&2; exit 2; }
  SRCREF="refs/pull/$PR/head"; WHAT="PR #$PR"; ON="PR #$PR"
  # A branch literally named pr/<N> would make the name mean two things: refuse instead of guessing.
  if [ -n "$(g ls-remote --heads -- "$REPO_URL" "refs/heads/$BRANCH" 2>/dev/null)" ]; then
    echo "ERROR: '$BRANCH' is ambiguous: $REPO_URL has a branch with that name AND it is read as PR #$PR." >&2
    echo "  Rename the branch, or ask for the PR another way – nothing was tested." >&2; exit 2
  fi
fi

REF=refs/chart-under-test/branch
MAINREF=refs/chart-under-test/main
fetch() {   # fetch <remote ref> <local ref> <what, for messages> <hint>
  if ! g fetch --quiet --no-tags -- "$REPO_URL" "+$1:$2" 2> "$RESULTS_DIR/fetch.err"; then
    echo "ERROR: could not fetch $3 from $REPO_URL:" >&2; sed 's/^/  /' "$RESULTS_DIR/fetch.err" >&2
    echo "  $4" >&2
    rm -f "$RESULTS_DIR/fetch.err"; exit 2
  fi
  rm -f "$RESULTS_DIR/fetch.err"
}
echo "Fetching $WHAT and main from $REPO_URL ..."
if [ -n "$PR" ]; then
  fetch "$SRCREF" "$REF" "$WHAT ($SRCREF)" "Check the PR number: the PR must exist in this repo (open, closed or merged). PRs are read from GitHub's refs/pull/<N>/head."
else
  fetch "$SRCREF" "$REF" "branch '$BRANCH'" "Check the branch name (case matters) and that the repo URL is right and readable."
fi
fetch refs/heads/main "$MAINREF" "branch 'main'" "Check that the repo URL is right and readable."
SHA=$(g rev-parse "$REF");      SUBJECT=$(g log -1 --format=%s "$REF")
MAINSHA=$(g rev-parse "$MAINREF")
BEHIND=$(g rev-list --count "$REF..$MAINREF")

if [ -n "$EXPECT_SHA" ] && [ "$SHA" != "$EXPECT_SHA" ]; then
  {
    echo "SUPERSEDED: $WHAT has moved on – this run was started for ${EXPECT_SHA:0:7}, it is now at ${SHA:0:7} (\"$SUBJECT\")."
    echo "  Only the newest commit is tested: the PR watcher starts (or has started) a run for ${SHA:0:7}."
    echo "  Nothing was tested in this run."
  } | tee "$SUMMARY"
  exit 4
fi

# ---- origin: upstream only when proven, else fork (fail closed)
UPSTREAM_SLUG=${UPSTREAM_SLUG:-uptycslabs/kspm-helm-charts}; GITHUB_API=${GITHUB_API:-https://api.github.com}
# REPO_SLUG: tests only (their repos are file:// URLs) – what owner/repo the repo URL stands for
SLUG=${REPO_SLUG:-}; [ -n "$SLUG" ] || SLUG=$(sed -nE 's#^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)$#\2#p' <<<"$REPO_URL" | sed 's/\.git$//')
if [ "${SLUG,,}" != "${UPSTREAM_SLUG,,}" ]; then ORIGIN=fork; WHY="repo $REPO_URL is not $UPSTREAM_SLUG"
elif [ -z "$PR" ]; then ORIGIN=upstream; WHY="branch of $UPSTREAM_SLUG"
else
  ORIGIN=fork; WHY="GitHub API did not answer – cannot prove the PR's branch is in $UPSTREAM_SLUG"
  if command -v curl > /dev/null && J=$(curl -fsS --max-time 30 --retry 2 --retry-delay 5 -H 'Accept: application/vnd.github+json' \
       "$GITHUB_API/repos/$UPSTREAM_SLUG/pulls/$PR" 2>/dev/null); then
    HR=$(jq -r '.head.repo.full_name // ""' <<<"$J" 2>/dev/null || true); HS=$(jq -r '.head.sha // ""' <<<"$J" 2>/dev/null || true)
    if [ -z "$HR" ]; then WHY="the PR's head repo is unknown (deleted fork?)"
    elif [ "${HR,,}" != "${UPSTREAM_SLUG,,}" ]; then WHY="the PR's branch is in $HR"
    elif [ "$HS" != "$SHA" ]; then WHY="GitHub's head commit ${HS:0:7} is not the fetched ${SHA:0:7} (PR moved)"
    else ORIGIN=upstream; WHY="the PR's branch is in $UPSTREAM_SLUG"; fi
  fi
fi

{
  echo "Testing charts from: $REPO_URL"
  if [ -n "$PR" ]; then echo "  PR:      #$PR ($SRCREF) @ $SHA  \"$SUBJECT\""
  else                  echo "  branch:  $BRANCH @ $SHA  \"$SUBJECT\""; fi
  echo "  main:    $MAINSHA"
  echo "  origin:  $ORIGIN ($WHY)"
  echo "  tests, snapshots, profiles: helm-automation @ $(g rev-parse --short HEAD)"
} | tee "$SUMMARY"

# Combine branch + latest main in memory. Exit 1 = conflict, first line = tree id, then conflicted files.
set +e
MERGE=$(g merge-tree --write-tree --name-only --no-messages "$MAINREF" "$REF" 2>&1); mrc=$?
set -e
if [ "$mrc" = 1 ]; then
  {
    echo
    echo "FAILED: $WHAT has NOT pulled the latest changes from main."
    echo "  It is $BEHIND commit(s) behind main and conflicts with main in:"
    tail -n +2 <<<"$MERGE" | sed '/^$/d; s/^/    /'
    if [ -n "$PR" ]; then
      echo "  Developer: update the PR's branch from main, resolve the conflicts, push, then run this job again:"
      echo "    git checkout <the PR's branch> && git pull origin main   # resolve conflicts, commit"
      echo "    git push origin <the PR's branch>"
    else
      echo "  Developer: update the branch from main, resolve the conflicts, push, then run this job again:"
      echo "    git checkout $BRANCH && git pull origin main   # resolve conflicts, commit"
      echo "    git push origin $BRANCH"
    fi
    echo "  Nothing was tested: results for a change that cannot be merged would be misleading."
  } | tee -a "$SUMMARY"
  exit 1
elif [ "$mrc" != 0 ]; then
  echo "ERROR: git merge-tree failed (exit $mrc):" >&2; sed 's/^/  /' <<<"$MERGE" >&2; exit 2
fi
TREE=$(head -1 <<<"$MERGE")

# Every chart we have tests for must exist in the combined result.
CHARTS=$(yq 'keys | .[]' ci/values-profiles/profiles.yaml)
for chart in $CHARTS; do
  g cat-file -e "$TREE:charts/$chart/Chart.yaml" 2>/dev/null || {
    echo "ERROR: charts/$chart/Chart.yaml not found on $ON + main – nothing to test for $chart." >&2; exit 2; }
done

# Replace chart code, keep our tests/ folder and our .helmignore (it only adds "tests/" so the tests are
# not packaged; it does not change what is rendered). Removing first also drops files the branch deleted.
for chart in $CHARTS; do
  find "charts/$chart" -mindepth 1 -maxdepth 1 ! -name tests ! -name .helmignore -exec rm -rf {} +
  g archive "$TREE" -- "charts/$chart" ":(exclude)charts/$chart/tests" ":(exclude)charts/$chart/.helmignore" | tar -x
done

{
  if [ "$BEHIND" -gt 0 ]; then
    echo "  NOTE: the branch is $BEHIND commit(s) behind main; it merges cleanly, so it is tested combined with the latest main."
  else
    echo "  branch is up to date with main"
  fi
  if ! g merge-base --is-ancestor "$MAINREF" HEAD; then   # our branch does not contain the latest main yet
    echo "  NOTE: helm-automation is behind main – snapshots may also show changes already merged to main."
    echo "        Update it: git merge origin/main && ci/scripts/check-snapshots.sh --update"
  fi
  tests_changed=$(g diff --name-only "$MAINREF" "$TREE" -- 'charts/*/tests/*' | head -5)
  if [ -n "$tests_changed" ]; then
    echo "  WARNING: the branch changes files under charts/<chart>/tests/ – IGNORED, the tests from helm-automation are used:"
    sed 's/^/    /' <<<"$tests_changed"
  fi
  for d in $(g ls-tree -d --name-only "$TREE" charts/); do
    c=$(basename "$d")
    grep -qx "$c" <<<"$CHARTS" || echo "  WARNING: charts/$c exists on the branch but has no values profiles – NOT tested."
  done
  echo "Chart files changed by this branch (what this run really tests):"
  changed=$(g status --short -- charts ':(exclude)charts/*/tests/*' ':(exclude)charts/*/.helmignore')
  if [ -n "$changed" ]; then sed 's/^/  /' <<<"$changed"; else echo "  (none – same chart code as helm-automation)"; fi
} | tee -a "$SUMMARY"
