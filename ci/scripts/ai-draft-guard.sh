#!/usr/bin/env bash
# =============================================================================
# ai-draft-guard.sh – piece 7 via the scheduled Claude cloud agent (ci/ai/README.md): the LAST check before the agent
# pushes a draft. The agent reads text written by others (PR titles, descriptions, diffs), so whatever it produced is
# checked here by plain code, and only an exact, harmless shape may be pushed:
#   - we are on branch claude/ai-tests-pr-<N>, exactly ONE commit on top of BASE_REF (helm-automation), whose message
#     has the trailer "AI-Draft-For: pr/<N> <40-hex PR head commit>";
#   - that commit only ADDS files, and only these: ci/specs/pr-<N>.yaml, ci/generated/pr-<N>/ai-draft.yaml and
#     ci/generated/pr-<N>/<chart>_test.yaml for charts that exist, and at most 3 cluster tests
#     ci/cluster-cases/pr-<N>/<name>.yaml (nothing changed or deleted, no other path);
#   - every file: plain file (no symlink, not executable), at most 200 KB, valid YAML;
#   - the spec starts with the line "# AI DRAFT – REVIEW BEFORE COMMITTING"; every test file (also a cluster test) has a line
#     "REVIEW BEFORE COMMITTING" and NO "# REVIEWED" line (so piece 9 can never add it to the suite unreviewed);
#   - ai-draft.yaml says pr: <N> and pr_head: <the trailer's commit>.
# Usage (repo root, the draft commit checked out on its branch; needs git and yq):
#   ci/scripts/ai-draft-guard.sh <N>
# Env: BASE_REF (origin/helm-automation) the branch the draft is built on
# Exit: 0 = may be pushed · 1 = REJECTED (every reason listed; do not push) · 2 = usage / setup error.
# =============================================================================
set -uo pipefail
g() { git -c safe.directory='*' "$@"; }
die() { echo "ERROR: $*" >&2; exit 2; }

[ $# -eq 1 ] && [[ "$1" =~ ^[1-9][0-9]*$ ]] || die "usage: ci/scripts/ai-draft-guard.sh <PR number>"
N=$1
BASE_REF=${BASE_REF:-origin/helm-automation}
g rev-parse --git-dir > /dev/null 2>&1 || die "run from the repo root of a git checkout"
command -v yq > /dev/null || die "yq is needed"
# yq must behave as this guard expects (the cloud machine's yq is an unknown build): refuse broken YAML and read a value.
# A guard that cannot check must never say OK, so otherwise: stop, nothing may be pushed.
{ ! yq -e 'true' > /dev/null 2>&1 <<<'a: [unclosed' && [ "$(yq -r '.pr' 2>/dev/null <<<'pr: 5')" = 5 ]; } \
  || die "yq on this machine does not work as expected (accepts broken YAML or cannot read a value) – nothing may be pushed"
BASE=$(g rev-parse -q --verify "$BASE_REF^{commit}") || die "BASE_REF '$BASE_REF' is not a commit"
HEAD=$(g rev-parse -q --verify HEAD) || die "no HEAD commit"

R=()
bad() { R+=("$1"); }

branch=$(g symbolic-ref -q --short HEAD) || branch="(detached)"
[ "$branch" = "claude/ai-tests-pr-$N" ] || bad "branch is '$branch', must be claude/ai-tests-pr-$N"
[ "$(g rev-list --count "$BASE..$HEAD")" = 1 ] || bad "must be exactly 1 commit on top of $BASE_REF, found $(g rev-list --count "$BASE..$HEAD")"
[ "$(g rev-parse -q --verify "$HEAD^" 2>/dev/null)" = "$BASE" ] || bad "the draft commit must sit directly on $BASE_REF (${BASE:0:7})"
trailer=$(g log -1 --format='%(trailers:key=AI-Draft-For,valueonly)' "$HEAD" | sed '/^$/d')
PRHEAD=""
if [[ "$trailer" =~ ^pr/$N\ ([0-9a-f]{40})$ ]]; then PRHEAD=${BASH_REMATCH[1]}
else bad "commit message needs exactly one trailer 'AI-Draft-For: pr/$N <40-hex commit>', found: '${trailer:-none}'"; fi

SPEC="ci/specs/pr-$N.yaml"; META="ci/generated/pr-$N/ai-draft.yaml"
seen_spec=""; seen_meta=""; ntests=0; ncluster=0
while IFS=$'\t' read -r st path; do
  [ -z "${st:-}" ] && continue
  [ "$st" = A ] || { bad "$st $path: the draft may only ADD files (nothing modified, deleted or renamed)"; continue; }
  case "$path" in
    "$SPEC") seen_spec=1 ;;
    "$META") seen_meta=1 ;;
    ci/generated/pr-"$N"/*_test.yaml)
      c=${path#ci/generated/pr-$N/}; c=${c%_test.yaml}
      if [[ "$c" =~ ^[a-z0-9][a-z0-9-]*$ ]] && g cat-file -e "$BASE:charts/$c/Chart.yaml" 2>/dev/null; then ntests=$((ntests + 1))
      else bad "$path: '$c' is not a chart of this repo"; continue; fi ;;
    ci/cluster-cases/pr-"$N"/*.yaml)
      c=${path#ci/cluster-cases/pr-$N/}; c=${c%.yaml}
      [[ "$c" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { bad "$path: the name may only have a-z, 0-9 and -"; continue; }
      ncluster=$((ncluster + 1)) ;;
    *) bad "$path: not allowed (only $SPEC, $META, ci/generated/pr-$N/<chart>_test.yaml, ci/cluster-cases/pr-$N/<name>.yaml)"; continue ;;
  esac
  mode=$(g ls-tree "$HEAD" -- "$path" | cut -d' ' -f1)
  [ "$mode" = 100644 ] || bad "$path: must be a plain, non-executable file (mode $mode)"
  size=$(g cat-file -s "$HEAD:$path" 2>/dev/null || echo 0)
  [ "$size" -le 204800 ] || bad "$path: $size bytes, at most 200 KB"
  # read once, then check the text (no "git show | grep -q": with pipefail an early grep exit = broken pipe = false alarm)
  content=$(g show "$HEAD:$path" 2>/dev/null) || { bad "$path: cannot be read"; continue; }
  yq -e 'true' > /dev/null 2>&1 <<<"$content" || bad "$path: not valid YAML"
  if [[ "$path" == *_test.yaml || "$path" == ci/cluster-cases/* ]]; then
    grep -q 'REVIEW BEFORE COMMITTING' <<<"$content" || bad "$path: needs a 'REVIEW BEFORE COMMITTING' line (it is a draft)"
    grep -qE '^[[:space:]]*#[[:space:]]*REVIEWED' <<<"$content" && bad "$path: must not have a '# REVIEWED' line (only QA adds it)"
  fi
done < <(g diff --no-renames --name-status "$BASE" "$HEAD")

[ "$ncluster" -le 3 ] || bad "$ncluster cluster tests, at most 3 (each one needs minutes on a temporary cluster)"
[ -n "$seen_spec" ] || bad "$SPEC missing (the draft spec is required)"
[ -n "$seen_meta" ] || bad "$META missing"
if [ -n "$seen_spec" ]; then
  first=$(g show "$HEAD:$SPEC" 2>/dev/null | sed -n 1p)
  [[ "$first" == "# AI DRAFT – REVIEW BEFORE COMMITTING"* ]] || bad "$SPEC: first line must start with '# AI DRAFT – REVIEW BEFORE COMMITTING'"
fi
if [ -n "$seen_meta" ] && [ -n "$PRHEAD" ]; then
  mp=$(g show "$HEAD:$META" | yq -r '.pr' 2>/dev/null); mh=$(g show "$HEAD:$META" | yq -r '.pr_head' 2>/dev/null)
  [ "$mp" = "$N" ] || bad "$META: pr must be $N, got '$mp'"
  [ "$mh" = "$PRHEAD" ] || bad "$META: pr_head must be the trailer's commit ${PRHEAD:0:7}, got '${mh:0:12}'"
fi

if [ ${#R[@]} -gt 0 ]; then
  echo "REJECTED – do not push the draft for PR #$N:"; printf '  - %s\n' "${R[@]}"; exit 1
fi
echo "OK – draft for PR #$N may be pushed: spec + $ntests test file(s) + $ncluster cluster test(s), all marked for review, nothing else changed"
exit 0
