#!/usr/bin/env bash
# =============================================================================
# use-chart-branch.sh – C2: test a developer's branch with OUR tests, without merging anything for real.
#
# 1. Fetches <branch> and main from <repo>.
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
#
# Writes the summary also to $RESULTS_DIR/chart-under-test.txt (default ci-results/).
# Exit codes: 0 = charts replaced, 1 = branch conflicts with main (developer must update it),
#             2 = usage error / branch, main or chart not found / fetch failed.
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

REF=refs/chart-under-test/branch
MAINREF=refs/chart-under-test/main
fetch() {   # fetch <branch> <ref>
  if ! g fetch --quiet --no-tags -- "$REPO_URL" "+refs/heads/$1:$2" 2> "$RESULTS_DIR/fetch.err"; then
    echo "ERROR: could not fetch branch '$1' from $REPO_URL:" >&2; sed 's/^/  /' "$RESULTS_DIR/fetch.err" >&2
    echo "  Check the branch name (case matters) and that the repo URL is right and readable." >&2
    rm -f "$RESULTS_DIR/fetch.err"; exit 2
  fi
  rm -f "$RESULTS_DIR/fetch.err"
}
echo "Fetching $BRANCH and main from $REPO_URL ..."
fetch "$BRANCH" "$REF"
fetch main "$MAINREF"
SHA=$(g rev-parse "$REF");      SUBJECT=$(g log -1 --format=%s "$REF")
MAINSHA=$(g rev-parse "$MAINREF")
BEHIND=$(g rev-list --count "$REF..$MAINREF")

{
  echo "Testing charts from: $REPO_URL"
  echo "  branch:  $BRANCH @ $SHA  \"$SUBJECT\""
  echo "  main:    $MAINSHA"
  echo "  tests, snapshots, profiles: helm-automation @ $(g rev-parse --short HEAD)"
} | tee "$SUMMARY"

# Combine branch + latest main in memory. Exit 1 = conflict, first line = tree id, then conflicted files.
set +e
MERGE=$(g merge-tree --write-tree --name-only --no-messages "$MAINREF" "$REF" 2>&1); mrc=$?
set -e
if [ "$mrc" = 1 ]; then
  {
    echo
    echo "FAILED: branch '$BRANCH' has NOT pulled the latest changes from main."
    echo "  It is $BEHIND commit(s) behind main and conflicts with main in:"
    tail -n +2 <<<"$MERGE" | sed '/^$/d; s/^/    /'
    echo "  Developer: update the branch from main, resolve the conflicts, push, then run this job again:"
    echo "    git checkout $BRANCH && git pull origin main   # resolve conflicts, commit"
    echo "    git push origin $BRANCH"
    echo "  Nothing was tested: results for a branch that cannot be merged would be misleading."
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
    echo "ERROR: charts/$chart/Chart.yaml not found on $BRANCH + main – nothing to test for $chart." >&2; exit 2; }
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
