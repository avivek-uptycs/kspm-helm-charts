#!/usr/bin/env bash
# =============================================================================
# add-to-suite.sh – piece 9 (PR automation plan 4.9, "Add to suite"): after PR #N is merged to main, put its reviewed
# tests into the suite on a bot branch auto-tests/pr-<N>, check it, and hand it to QA (or merge it when everything in
# it was already reviewed by a person).
#
# Three steps, three trust levels (plan section 7: "the bot token is used only in the last step, on our generated
# files, after all PR-code steps are finished"):
#   prepare <N> <merge sha>   NO token. Renders main's charts (snapshots). Builds the branch in a git worktree:
#       1. merge main at PR #N's merge commit into helm-automation (a conflict stops everything: exit 1, nothing to
#          publish);
#       2. snapshots updated (main's output is the truth now) – changed profiles listed;
#       3. ci/generated/pr-<N>/<chart>_test.yaml (committed = reviewed by QA, README step 3) MOVED (never changed) to
#          charts/<chart>/tests/pr<N>_<feature>_test.yaml, feature = the spec's "feature:" without the chart prefix;
#       4. catalog: PR N + the moved tests added to the spec's feature (existing feature), or a DRAFT feature entry
#          (new feature), or a not_features DRAFT (PR changed no chart file) – text edits, comments kept, checked by yq;
#       5. ci/generated/pr-<N>/manifest.yaml (where the tests came from) and one bot commit.
#       Anything a person must still look at is written to qa-reasons.txt (then the branch is never merged by the bot).
#   check <N>                 NO token. Runs the PR-code checks on the branch:
#       - no weakening (plan section 7) of the bot's own commit: only moves of ci/generated/pr-<N>/*_test.yaml with
#         IDENTICAL content, manifest.yaml, snapshots, catalog ADDITIONS (yq: nothing removed or changed); no test
#         name lost; chart files outside tests/ equal main's – otherwise BLOCKED (nothing is published);
#       - the stages lint unit snapshots schemas catalog coverage (ci/scripts/pr-checks.sh, coverage gate on), catalog
#         against the main commit that was merged (a later merge must not turn this PR's branch red).
#       Writes decision: automerge | needs-qa | blocked | nothing | conflict, and report.md (the fork PR's text).
#   publish <N>               the ONLY step with the token (env GH_TOKEN, never in argv, logs or git config). Runs
#       only git + curl on the prepared commit, never anything from the branch:
#       push auto-tests/pr-<N> to OUR FORK (FORK_SLUG; uptycslabs is refused – read-only there), open or update the
#       fork PR auto-tests/pr-<N> -> helm-automation; decision automerge -> fast-forward helm-automation to the tested
#       commit (no force: if helm-automation moved meanwhile, nothing is merged and the PR waits).
#
#   find <N>                  NO token. Prints PR #N's merge commit on main (a run by hand needs only the PR number);
#       not merged yet -> exit 3.
#   message <N> <slack.json>  NO token. Writes the Slack message about the result in plain words (env JOB_RESULT,
#       PUBLISHING=yes|no); nothing new to tell (already added, still waiting for the same review) -> no file.
#
# Never twice: Helm-add-to-suite may be started by hand AND by Helm-PR-watch for the same PR.
#   - PR already added (its manifest.yaml is on helm-automation for this merge) -> decision "nothing", stop at once;
#   - a test whose name is already in the chart's suite, whatever the file -> not added again, QA decides;
#   - the same branch already waits for QA -> not pushed again; a person changed that branch -> never overwritten.
#
# Usage (repo root of a helm-automation checkout; prepare + check inside the CI tool image):
#   ci/scripts/add-to-suite.sh find 70
#   ci/scripts/add-to-suite.sh prepare 70 <40-hex merge commit of PR #70 on main>
#   ci/scripts/add-to-suite.sh check 70
#   GH_TOKEN=... ci/scripts/add-to-suite.sh publish 70        (DRY_RUN=1: show what would be done, no token needed)
# Env: MAIN_REF   ref holding uptycslabs main incl. the merge commit (default refs/add-to-suite/main)
#      BASE_REF   helm-automation commit to build on (default HEAD)
#      WORK       worktree of the bot branch (default .cache/add-to-suite/pr-<N>)
#      OUT        results: state.env decision qa-reasons.txt notes.txt checks.txt report.md (default ci-results/add-to-suite)
#      FORK_SLUG  (publish) default avivek-uptycs/kspm-helm-charts;  FORK_URL default https://github.com/$FORK_SLUG.git
#      BASE_BRANCH (publish) default helm-automation; only helm-automation or e2e-<name> (throwaway test branches);  GITHUB_API default https://api.github.com;  BUILD_URL (report)
#      SNAPSHOT_CMD / CHECK_CMD   tests only: replace "check-snapshots.sh --update" / "pr-checks.sh <stage>"
#      CHECK_STAGES (default "lint unit snapshots schemas catalog coverage")
#             published (publish: merged | not-merged | waiting | waiting-already | kept) and fork-pr (its URL) are in OUT too
# Exit codes: 0 = done (prepare/check: branch ready, see decision; publish: pushed / nothing to do), 3 = find: not merged,
#             1 = prepare: merge conflict; check: blocked or a check failed (decision says which); publish: refused or failed,
#             2 = usage / setup error (nothing done).
# =============================================================================
set -uo pipefail

MAIN_REF=${MAIN_REF:-refs/add-to-suite/main}
BASE_REF=${BASE_REF:-HEAD}
OUT=${OUT:-ci-results/add-to-suite}
CHECK_STAGES=${CHECK_STAGES:-lint unit snapshots schemas catalog coverage}
CATALOG_REL=ci/features/catalog.yaml
CHARTS_RE='^(k8sosquery|kubequery)$'
BOT_NAME=${BOT_NAME:-helm-add-to-suite}; BOT_EMAIL=${BOT_EMAIL:-helm-add-to-suite@noreply.invalid}
die() { echo "ERROR: $*" >&2; exit 2; }
usage() { echo "Usage: $0 prepare <PR number> <40-hex merge commit> | check <PR number> | publish <PR number> | find <PR number> | message <PR number> <slack.json>" >&2; exit 2; }
g() { git -c safe.directory='*' "$@"; }
gw() { git -c safe.directory='*' -C "$WORK" "$@"; }
gwc() { GIT_AUTHOR_NAME=$BOT_NAME GIT_AUTHOR_EMAIL=$BOT_EMAIL GIT_COMMITTER_NAME=$BOT_NAME GIT_COMMITTER_EMAIL=$BOT_EMAIL \
        git -c safe.directory='*' -c core.hooksPath=/dev/null -c commit.gpgsign=false -C "$WORK" "$@"; }
qa()   { echo "$*" >> "$OUT/qa-reasons.txt"; echo "needs QA: $*"; }
note() { echo "$*" >> "$OUT/notes.txt"; echo "$*"; }
# test names ("- it:" lines) of the given files, one per line
names_of() { [ $# -gt 0 ] || return 0; grep -hE '^[[:space:]]*- it:' "$@" 2>/dev/null | sed -E 's/^[[:space:]]*- it:[[:space:]]*//; s/^"//; s/"[[:space:]]*$//'; }
# chart files that count as a behaviour change (same rule as the Spec stage / watcher: not tests/, .helmignore, *.md)
chart_files() { grep -E '^charts/' | grep -Ev '^charts/[^/]+/(tests/|\.helmignore$)|\.md$' || true; }

CMD=${1:-}; N=${2:-}
case "$CMD" in
  prepare) [ $# -eq 3 ] || usage; MERGE=$3 ;;
  check|publish|find) [ $# -eq 2 ] || usage ;;
  message) [ $# -eq 3 ] || usage; MSG=$3 ;;
  *) usage ;;
esac
[[ "$N" =~ ^[1-9][0-9]*$ ]] || die "PR number must be digits without leading zeros, got '$N'"
[ -d .git ] || [ -f .git ] || die "run from the repo root of a git checkout"
WORK=${WORK:-.cache/add-to-suite/pr-$N}
BRANCH=auto-tests/pr-$N
case "$WORK" in /*) ;; *) WORK=$PWD/$WORK ;; esac
case "$OUT" in /*) ;; *) OUT=$PWD/$OUT ;; esac
ROOT=$PWD
# is this commit subject the merge of PR #N? ("Merge pull request #N from …" or a squash "… (#N)")
is_merge() { [[ "$1" == "Merge pull request #$N "* || "$1" =~ \(#$N\)$ ]]; }

# ============================================================================ find
if [ "$CMD" = find ]; then
  g rev-parse -q --verify "$MAIN_REF^{commit}" > /dev/null || die "MAIN_REF '$MAIN_REF' not found – fetch uptycslabs main into it first"
  log=$(g log --first-parent --format='%H %s' "$MAIN_REF") || die "could not read the history of $MAIN_REF"
  while read -r sha subj; do
    if is_merge "$subj"; then echo "$sha"; exit 0; fi       # newest first
  done <<<"$log"
  echo "PR #$N is not merged into main yet – nothing to add" >&2; exit 3
fi

# ============================================================================ message
if [ "$CMD" = message ]; then
  rm -f "$MSG"
  first() { [ -f "$1" ] && head -1 "$1"; }
  esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }        # text from PRs / files: no @channel, no hidden link
  d=$(first "$OUT/decision"); p=$(first "$OUT/published"); url=$(first "$OUT/fork-pr")
  n=$(sed -n 's/^TESTS_ADDED=\([0-9][0-9]*\)$/\1/p' "$OUT/state.env" 2>/dev/null); n=${n:-0}
  [ "${JOB_RESULT:-}" != NOT_BUILT ] || { echo "no message: nothing was run"; exit 0; }
  why() {   # why a person is needed, at most 5 lines
    local r; r=$( { cat "$OUT/weak.txt" "$OUT/qa-reasons.txt"; grep ': FAIL' "$OUT/checks.txt" | sed 's/^/check /'; } 2>/dev/null)
    [ -n "$r" ] || return 0
    head -5 <<<"$r" | cut -c1-300 | esc | sed 's/^/• /'
    [ "$(grep -c . <<<"$r")" -le 5 ] || echo "• … more in the build"
  }
  again="Helm-add-to-suite -> Build with Parameters -> PR_NUMBER = $N, tick PUBLISH"
  tests="$n reviewed test(s)"; [ "$n" != 0 ] || tests="no new tests, only the snapshots / test list"
  y=":large_yellow_circle:"; r=":red_circle:"
  case "$d:${PUBLISHING:-no}:$p" in
    nothing:*) echo "no message: PR #$N was already added"; exit 0 ;;
    *:yes:waiting-already) echo "no message: PR #$N still waits for the same review"; exit 0 ;;
    conflict:*) text="$r *PR #$N is merged, but its tests are NOT added: merge conflict*"$'\n'"Next: a person merges main into helm-automation of our fork (commands in the build log), then: $again" ;;
    blocked:*) text="$r *PR #$N is merged, but its tests are NOT added: the change would weaken our suite*"$'\n'"$(why)"$'\n'"Nothing was saved. This is a fault of the bot – please report it." ;;
    automerge:yes:merged) text=":large_green_circle: *PR #$N is merged and added to the permanent suite: $tests*"$'\n'"Every later PR is checked with them. Nothing to do (before your next local change: git pull fork helm-automation)." ;;
    automerge:yes:not-merged) text="$y *PR #$N: tests NOT added yet – helm-automation changed while the job ran*"$'\n'"Next: run it again: $again" ;;
    *:yes:waiting) text="$y *PR #$N is merged, its tests wait for a QA review*"$'\n'"$(why)"$'\n'"Next: QA reviews and merges the PR in our fork${url:+: $url}" ;;
    *:yes:kept) text="$y *PR #$N: a person changed the branch auto-tests/pr-$N – the bot left it as it is*"$'\n'"Next: QA merges the PR in our fork${url:+: $url}, or deletes that branch and runs: $again" ;;
    automerge:no:*) text="$y *PRACTICE RUN – PR #$N is merged, nothing was saved*"$'\n'"Ready to be added ($tests), all checks green."$'\n'"To save it for real: $again" ;;
    needs-qa:no:*) text="$y *PRACTICE RUN – PR #$N is merged, nothing was saved*"$'\n'"QA must look at this first:"$'\n'"$(why)"$'\n'"To open the review PR in our fork: $again" ;;
    *) text="$r *PR #$N is merged, but adding its tests FAILED*"$'\n'"Next: open the build log, fix the reason, then: $again" ;;
  esac
  [ -z "${BUILD_URL:-}" ] || text+=$'\n'"Build: $BUILD_URL"
  jq -n --arg t "$text" '{text: $t}' > "$MSG" || die "could not write $MSG"
  echo "Slack message written: $MSG"; exit 0
fi

# ============================================================================ prepare
if [ "$CMD" = prepare ]; then
  [[ "$MERGE" =~ ^[0-9a-f]{40}$ ]] || die "merge commit must be 40 lowercase hex characters, got '$MERGE'"
  g rev-parse -q --verify "$MAIN_REF^{commit}" > /dev/null || die "MAIN_REF '$MAIN_REF' not found – fetch uptycslabs main into it first"
  BASE=$(g rev-parse -q --verify "$BASE_REF^{commit}") || die "BASE_REF '$BASE_REF' not found"
  g cat-file -e "$MERGE^{commit}" 2>/dev/null || die "merge commit $MERGE not found (fetch main first)"
  g merge-base --is-ancestor "$MERGE" "$MAIN_REF" || die "commit ${MERGE:0:7} is not on main ($MAIN_REF)"
  subj=$(g log -1 --format=%s "$MERGE")
  is_merge "$subj" \
    || die "commit ${MERGE:0:7} is not the merge of PR #$N (its subject: $subj)"

  rm -rf "$OUT"; mkdir -p "$OUT"; : > "$OUT/qa-reasons.txt"; : > "$OUT/notes.txt"
  # already added (by an earlier run, by hand or by the watcher)? then stop here: never add the same PR twice
  mf=$(g show "$BASE:ci/generated/pr-$N/manifest.yaml" 2>/dev/null)
  if [ -n "$mf" ] && [ "$(yq -r '.pr' <<<"$mf" 2>/dev/null)" = "$N" ] && [ "$(yq -r '.merged_into_main' <<<"$mf" 2>/dev/null)" = "$MERGE" ] \
     && g merge-base --is-ancestor "$MERGE" "$BASE" && [[ "$(g ls-tree --name-only "$BASE" "ci/generated/pr-$N/")" != *_test.yaml* ]]; then
    printf 'PR=%s\nMERGE=%s\nBASE=%s\nBOT_COMMIT=%s\n' "$N" "$MERGE" "$BASE" "$BASE" > "$OUT/state.env"
    echo nothing > "$OUT/decision"
    note "PR #$N is ALREADY in the suite (ci/generated/pr-$N/manifest.yaml) – nothing to add, nothing added twice"; exit 0
  fi

  # fresh worktree on a fresh branch (a rerun starts again from BASE)
  g worktree remove --force "$WORK" > /dev/null 2>&1; rm -rf "$WORK"; g worktree prune
  mkdir -p "$(dirname "$WORK")"
  g worktree add -q -f -B "$BRANCH" "$WORK" "$BASE" || die "could not create the worktree $WORK"
  cat > "$OUT/state.env" <<EOF
PR=$N
MERGE=$MERGE
BASE=$BASE
BRANCH=$BRANCH
EOF
  echo "== PR #$N, merge ${MERGE:0:7} ($subj), helm-automation ${BASE:0:7}, branch $BRANCH"

  # ---- 1. merge main at PR #N
  if g merge-base --is-ancestor "$MERGE" "$BASE"; then
    note "main at PR #$N (${MERGE:0:7}) is already in helm-automation – nothing to merge"
  elif ! out=$(gwc merge --no-ff --no-edit -m "Merge main at PR #$N (${MERGE:0:7}) into helm-automation" "$MERGE" 2>&1); then
    conflicts=$(gw diff --name-only --diff-filter=U | tr '\n' ' ')
    gw merge --abort > /dev/null 2>&1
    echo conflict > "$OUT/decision"
    echo "MERGED=" >> "$OUT/state.env"
    echo "CONFLICT: main at PR #$N does not merge into helm-automation cleanly: ${conflicts:-$(head -c 300 <<<"$out")}"
    echo "  fix (person): git checkout helm-automation && git merge $MERGE, resolve, commit, push – then rerun this job"
    exit 1
  else
    note "merged main at PR #$N (${MERGE:0:7}) into helm-automation"
  fi
  MERGED=$(gw rev-parse HEAD)
  echo "MERGED=$MERGED" >> "$OUT/state.env"

  # ---- what main brought in that a person should look at
  MAIN_IN=$(g merge-base "$MERGED" "$MAIN_REF")          # newest main commit now in the branch
  echo "MAIN_IN=$MAIN_IN" >> "$OUT/state.env"
  brought=$(g diff --name-only "$BASE" "$MERGED")
  t=$(grep -E '^charts/[^/]+/tests/' <<<"$brought" | grep -v '/tests/snapshots/' | tr '\n' ' ')
  [ -z "${t// }" ] || qa "main changed test files (check nothing was weakened): ${t% }"
  o=$(grep -Ev '^(charts/|\.github/|README\.md$|LICENSE$)' <<<"$brought" | grep . | tr '\n' ' ')
  [ -z "${o// }" ] || qa "main changed files outside charts/ (CI or automation files?): ${o% }"
  d=$(g diff --name-only "$MAIN_IN" "$MERGED" -- charts | chart_files | tr '\n' ' ')
  [ -z "${d// }" ] || qa "helm-automation's chart files differ from main's after the merge (the suite would test other charts than main): ${d% }"

  # ---- 2. snapshots: main's output is the truth now
  if ! s_out=$(cd "$WORK" && ${SNAPSHOT_CMD:-ci/scripts/check-snapshots.sh --update} 2>&1); then
    qa "snapshots could not be updated (main's charts do not render?): $(tail -3 <<<"$s_out" | tr '\n' ' ')"
  fi
  snaps=$(gw status --porcelain -- 'charts/*/tests/snapshots/*' | sed -E 's/^...//; s#^charts/([^/]+)/tests/snapshots/(.+)\.yaml$#\1/\2#' | sort | tr '\n' ' ')
  if [ -n "${snaps// }" ]; then note "snapshots updated (main's output changed): ${snaps% }"; echo "SNAPSHOTS=\"${snaps% }\"" >> "$OUT/state.env"
  else note "snapshots: no change"; fi

  # ---- 3. spec + tests
  SPEC=ci/specs/pr-$N.yaml; GEN=ci/generated/pr-$N
  FEATURE=""; TITLE=""
  in_catalog() { yq -e "(.features[].prs[] | select(. == $N)), ((.not_features // [])[].pr | select(. == $N))" "$WORK/$CATALOG_REL" > /dev/null 2>&1; }
  ALREADY=no; in_catalog && ALREADY=yes
  pr_charts=$(g diff --name-only "$MERGE^1" "$MERGE" | chart_files)
  if [ -f "$WORK/$SPEC" ]; then
    FEATURE=$(yq -r '.feature // ""' "$WORK/$SPEC"); TITLE=$(yq -r '.title // ""' "$WORK/$SPEC")
    [[ "$FEATURE" =~ ^(k8sosquery|kubequery)\.[a-z0-9-]+$ ]] || { qa "spec $SPEC has no valid feature: ('$FEATURE') – catalog not changed"; FEATURE=""; }
  fi
  MOVED=()          # "<chart>\t<to file name>\t<match>\t<from>\t<n tests>\t<reviewed yes|no>"
  if [ -d "$WORK/$GEN" ]; then
    for f in "$WORK/$GEN"/*; do
      [ -e "$f" ] || continue
      b=$(basename "$f"); chart=${b%_test.yaml}
      [ "$b" = manifest.yaml ] && continue
      if [[ "$b" != *_test.yaml ]] || ! [[ "$chart" =~ $CHARTS_RE ]]; then qa "unexpected file in $GEN (not moved): $b"; continue; fi
      if [ -z "$FEATURE" ]; then qa "$GEN/$b not moved: no spec feature to name it after"; continue; fi
      to="pr${N}_${FEATURE#*.}_test.yaml"; dest="charts/$chart/tests/$to"
      if [ -e "$WORK/$dest" ]; then qa "$GEN/$b not moved: $dest already exists (never overwritten)"; continue; fi
      # the same test under another file name (added by hand?) must not be added a second time
      dup=$(comm -12 <(names_of "$f" | sort -u) <(names_of "$WORK/charts/$chart/tests/"*_test.yaml | sort -u))
      if [ -n "$dup" ]; then
        qa "$GEN/$b not moved: $(grep -c . <<<"$dup") of its tests are already in charts/$chart/tests (never added twice), e.g. '$(sed -n 1p <<<"$dup" | cut -c1-120)'"; continue; fi
      reviewed=yes
      if grep -q 'REVIEW BEFORE COMMITTING' "$f" || ! grep -qE '^# REVIEWED ' "$f"; then
        reviewed=no; qa "$GEN/$b is not marked reviewed (needs a '# REVIEWED <date> <who>' line and no 'REVIEW BEFORE COMMITTING')"
      fi
      nt=$(names_of "$f" | grep -c .)
      [ "$nt" -gt 0 ] || qa "$GEN/$b has no tests"
      if names_of "$f" | grep -F "[gen pr-$N]" >/dev/null; then match="[gen pr-$N]"; else match=$(names_of "$f" | head -1); fi
      gw mv "$GEN/$b" "$dest" || die "git mv $GEN/$b failed"
      MOVED+=("$chart"$'\t'"$to"$'\t'"$match"$'\t'"$GEN/$b"$'\t'"$nt"$'\t'"$reviewed")
      note "moved $GEN/$b -> $dest ($nt tests, reviewed: $reviewed)"
    done
  fi

  n_added=0; for m in "${MOVED[@]}"; do IFS=$'\t' read -r chart to match from nt rev <<<"$m"; n_added=$((n_added + nt)); done
  echo "TESTS_ADDED=$n_added" >> "$OUT/state.env"

  # ---- 4. catalog (text edits keep comments and layout; yq checks the result)
  CAT="$WORK/$CATALOG_REL"
  feature_exists() { yq -e ".features[] | select(.id == \"$1\")" "$CAT" > /dev/null 2>&1; }
  # add PR N and test lines (already formatted, "\n"-joined) to feature $1
  cat_add() {
    local fid=$1 tlines=$2 tmp; tmp=$(mktemp)
    TL="$tlines" awk -v fid="$fid" -v pr="$N" '
      BEGIN { tl = ENVIRON["TL"] }
      function emit_tests() { if (tl != "" && !done_t) { print tl; done_t = 1 } }
      /^  - id: / { if (inblk && intests) emit_tests(); inblk = ($0 == "  - id: " fid); intests = 0 }
      inblk && /^    prs: \[/ {
        s = $0; sub(/^    prs: \[/, "", s); sub(/\][[:space:]]*$/, "", s)
        n = split(s, a, /,[[:space:]]*/); have = 0
        for (i = 1; i <= n; i++) if (a[i] == pr) have = 1
        if (!have) { if (s ~ /^[[:space:]]*$/) s = pr; else s = s ", " pr }
        print "    prs: [" s "]"; next }
      inblk && /^    tests:[[:space:]]*\[\][[:space:]]*$/ { if (tl != "") { print "    tests:"; emit_tests(); next } }
      inblk && /^    tests:[[:space:]]*$/ { intests = 1; print; next }
      inblk && intests && /^      - / { print; next }
      inblk && intests { emit_tests(); intests = 0 }
      { print }
      END { if (inblk && intests) emit_tests() }' "$CAT" > "$tmp" && mv "$tmp" "$CAT"
  }
  # insert a block of lines before the not_features section (its comment line if there is one)
  cat_insert_feature() {
    local block=$1 tmp; tmp=$(mktemp)
    BLK="$block" awk '
      BEGIN { blk = ENVIRON["BLK"] }
      !done && (/^# PRs on main that do not change chart behaviour/ || /^not_features:/) { print blk; print ""; done = 1 }
      { print }
      END { if (!done) { print ""; print blk } }' "$CAT" > "$tmp" && mv "$tmp" "$CAT"
  }
  tline() { printf '      - {file: %s, match: %s}' "$1" "$(jq -Rn --arg s "$2" '$s')"; }
  if [ ${#MOVED[@]} -gt 0 ] || [ -n "$FEATURE" ]; then
    # features touched: the spec's feature + <other chart>.<name> for a moved file of another chart
    declare -A FT=()
    [ -n "$FEATURE" ] && FT[$FEATURE]=""
    for m in "${MOVED[@]}"; do
      IFS=$'\t' read -r chart to match from nt rev <<<"$m"
      fid="$chart.${FEATURE#*.}"
      l=$(tline "$to" "$match"); FT[$fid]="${FT[$fid]:+${FT[$fid]}$'\n'}$l"
    done
    for fid in $(printf '%s\n' "${!FT[@]}" | sort); do
      if feature_exists "$fid"; then
        cat_add "$fid" "${FT[$fid]}"
        note "catalog: $fid – PR $N in prs$( [ -n "${FT[$fid]}" ] && echo ", $(grep -c . <<<"${FT[$fid]}") tests entry(s) added")"
      else
        chart=${fid%%.*}
        vals=$(yq -o=json ".values_keys.\"$chart\" // []" "$WORK/$SPEC" 2>/dev/null | jq -c '[.[] | tostring]' 2>/dev/null || echo '[]')
        blk="  - id: $fid"$'\n'"    chart: $chart"$'\n'"    title: $(jq -Rn --arg s "${TITLE:-PR $N}" '$s')"
        blk+=$'\n'"    values: $vals"$'\n'"    prs: [$N]"
        if [ -n "${FT[$fid]}" ]; then blk+=$'\n'"    tests:"$'\n'"${FT[$fid]}"; else blk+=$'\n'"    tests: []"; fi
        blk+=$'\n'"    profiles: []"$'\n'"    gaps: [\"DRAFT by add-to-suite for PR $N – QA: check title, values, profiles and gaps\"]"
        cat_insert_feature "$blk"
        qa "new feature $fid: DRAFT catalog entry written – check title, values, profiles and gaps"
      fi
    done
  elif [ "$ALREADY" = no ]; then
    if [ -z "$pr_charts" ]; then
      reason="changes no chart file (added by add-to-suite: $(g diff --name-only "$MERGE^1" "$MERGE" | head -5 | tr '\n' ' ' | sed 's/ $//'))"
      grep -q '^not_features:' "$CAT" || printf '\nnot_features:\n' >> "$CAT"
      tmp=$(mktemp)
      LINE="  - {pr: $N, reason: $(jq -Rn --arg s "$reason" '$s')}" awk '
        BEGIN { line = ENVIRON["LINE"] }
        { lines[NR] = $0 } /^not_features:/ { nf = NR } nf && NR > nf && /^  - / { last = NR }
        END { if (!last) last = nf; for (i = 1; i <= NR; i++) { print lines[i]; if (i == last) print line } }' "$CAT" > "$tmp" && mv "$tmp" "$CAT"
      qa "PR #$N changes no chart file: added to not_features as a DRAFT – check the reason"
    else
      qa "PR #$N changed chart files but has no spec $SPEC – catalog not changed (Catalog stays red): write the spec and tests, or catalog the PR by hand: $(tr '\n' ' ' <<<"$pr_charts" | cut -c1-200)"
    fi
  fi
  if [ "$ALREADY" = no ] && [ ${#MOVED[@]} -eq 0 ] && [ -n "$FEATURE" ]; then
    qa "no reviewed tests for PR #$N ($GEN/ missing or empty) – nothing new runs in the suite for its change"
  fi
  [ "$ALREADY" = yes ] && note "PR #$N was already in the catalog"
  yq -e '.features | length > 0' "$CAT" > /dev/null 2>&1 || die "the catalog edit broke $CATALOG_REL (bug in add-to-suite.sh)"
  if [ -n "$FEATURE" ] || { [ "$ALREADY" = no ] && [ -z "$pr_charts" ]; }; then
    in_catalog || die "PR $N is not in the catalog after the edit (bug in add-to-suite.sh)"
  fi

  # ---- 5. manifest + one bot commit
  if [ ${#MOVED[@]} -gt 0 ]; then
    mkdir -p "$WORK/$GEN"
    {
      echo "# Written by ci/scripts/add-to-suite.sh (piece 9): where PR #$N's suite tests came from."
      echo "pr: $N"
      echo "merged_into_main: $MERGE"
      echo "spec: $SPEC"
      echo "feature: $FEATURE"
      echo "written_by: QA (reviewed and committed on helm-automation) – no AI"
      echo "tests:"
      for m in "${MOVED[@]}"; do
        IFS=$'\t' read -r chart to match from nt rev <<<"$m"
        echo "  - {from: $from, to: charts/$chart/tests/$to, tests: $nt, reviewed: $([ "$rev" = yes ] && echo true || echo false)}"
      done
      if [ -d "$WORK/ci/cluster-cases/pr-$N" ]; then echo "cluster_scenarios: ci/cluster-cases/pr-$N/"; else echo "cluster_scenarios: none"; fi
    } > "$WORK/$GEN/manifest.yaml"
  fi
  gw add -A
  if gw diff --cached --quiet; then
    note "nothing to commit (no test, catalog or snapshot change)"
  else
    msg="Add PR #$N to the suite (add-to-suite)"$'\n'
    for m in "${MOVED[@]}"; do IFS=$'\t' read -r chart to match from nt rev <<<"$m"; msg+=$'\n'"- $from -> charts/$chart/tests/$to ($nt tests)"; done
    [ -n "${snaps// }" ] && msg+=$'\n'"- snapshots updated: ${snaps% }"
    gwc commit -q -m "$msg" || die "bot commit failed"
  fi
  HEADC=$(gw rev-parse HEAD)
  echo "BOT_COMMIT=$HEADC" >> "$OUT/state.env"
  if [ "$HEADC" = "$BASE" ]; then echo nothing > "$OUT/decision"; echo "== nothing to add for PR #$N"
  else echo prepared > "$OUT/decision"; echo "== branch $BRANCH ready at ${HEADC:0:7} ($(grep -c . "$OUT/qa-reasons.txt") QA reason(s))"; fi
  exit 0
fi

# ---------------------------------------------------------------------------- state of an earlier prepare
[ -f "$OUT/state.env" ] && [ -f "$OUT/decision" ] || die "no prepared branch for PR #$N in $OUT – run prepare first"
# shellcheck disable=SC2034  # SNAPSHOTS is part of the state file and filled by printf -v below (not read yet)
PR="" MERGE="" BASE="" MERGED="" MAIN_IN="" BOT_COMMIT="" SNAPSHOTS=""
while IFS='=' read -r k v; do
  v=${v#\"}; v=${v%\"}
  case "$k" in PR|MERGE|BASE|MERGED|MAIN_IN|BOT_COMMIT|SNAPSHOTS|BRANCH) printf -v "$k" '%s' "$v" ;; esac
done < "$OUT/state.env"
[ "$PR" = "$N" ] || die "$OUT is for PR #$PR, not #$N"
DECISION=$(cat "$OUT/decision")

# ============================================================================ check
if [ "$CMD" = check ]; then
  case "$DECISION" in
    conflict) echo "merge conflict in prepare – nothing to check"; exit 1 ;;
    nothing)  echo "nothing to add for PR #$N – nothing to check"; exit 0 ;;
    prepared) ;;
    *) die "decision '$DECISION' – this PR was already checked; run prepare again" ;;
  esac
  [ -d "$WORK" ] || die "worktree $WORK is gone – run prepare again"
  [ "$(gw rev-parse HEAD)" = "$BOT_COMMIT" ] || die "the branch moved since prepare (HEAD $(gw rev-parse --short HEAD), prepared ${BOT_COMMIT:0:7}) – run prepare again"
  gw diff --quiet HEAD && [ -z "$(gw status --porcelain)" ] || die "the worktree has uncommitted changes – run prepare again"
  : > "$OUT/weak.txt"; : > "$OUT/checks.txt"
  weak() { echo "$*" >> "$OUT/weak.txt"; echo "WEAKENING: $*"; }

  # ---- no weakening: the bot's own commit (MERGED..BOT_COMMIT)
  GENRE="^ci/generated/pr-$N/(k8sosquery|kubequery)_test\.yaml$"
  while IFS=$'\t' read -r st a b; do
    [ -n "$st" ] || continue
    case "$st" in
      R100)
        if [[ "$a" =~ $GENRE ]] && [[ "$b" =~ ^charts/${BASH_REMATCH[1]}/tests/pr${N}_[a-z0-9-]+_test\.yaml$ ]]; then :
        else weak "renamed $a -> $b (only ci/generated/pr-$N/<chart>_test.yaml -> charts/<chart>/tests/pr${N}_<feature>_test.yaml is allowed)"; fi ;;
      R*) weak "moved with changes: $a -> $b ($st – a moved test must stay byte for byte the same)" ;;
      A)  [ "$a" = "ci/generated/pr-$N/manifest.yaml" ] || [[ "$a" =~ ^charts/[^/]+/tests/snapshots/[^/]+\.yaml$ ]] \
            || weak "added $a (the bot may only add ci/generated/pr-$N/manifest.yaml and snapshots)" ;;
      M)  [ "$a" = "$CATALOG_REL" ] || [[ "$a" =~ ^charts/[^/]+/tests/snapshots/[^/]+\.yaml$ ]] \
            || weak "changed $a (the bot may only change the catalog and snapshots)" ;;
      D)  [[ "$a" =~ ^charts/[^/]+/tests/snapshots/[^/]+\.yaml$ ]] || weak "deleted $a" ;;
      *)  weak "$st $a $b (unexpected change)" ;;
    esac
  done < <(gw diff --name-status -M50% "$MERGED" "$BOT_COMMIT")
  # catalog: only additions (every old feature field kept, prs/tests only grown; not_features only grown)
  if ! gw diff --quiet "$MERGED" "$BOT_COMMIT" -- "$CATALOG_REL"; then
    old=$(gw show "$MERGED:$CATALOG_REL" | yq -o=json '.' 2>/dev/null); new=$(gw show "$BOT_COMMIT:$CATALOG_REL" | yq -o=json '.' 2>/dev/null)
    if [ -z "$old" ] || [ -z "$new" ]; then weak "catalog is not valid YAML after the bot's edit"
    else
      lost=$(jq -rn --argjson o "$old" --argjson n "$new" '
        def byid(x): (x.features // []) | map({key: .id, value: .}) | from_entries;
        (byid($n)) as $nf
        | [ ($o.features // [])[] | . as $f | $nf[$f.id] as $g
            | if $g == null then "feature \($f.id) removed"
              else ( ($f | to_entries[] | select(.key != "prs" and .key != "tests") | select($g[.key] != .value) | "\($f.id): \(.key) changed"),
                     (($g | keys) - ($f | keys) | select(length > 0) | "\($f.id): fields added \(.)"),
                     (($f.prs // []) - ($g.prs // []) | select(length > 0) | "\($f.id): prs removed \(.)"),
                     (($f.tests // []) - ($g.tests // []) | select(length > 0) | "\($f.id): tests entries removed or changed"),
                     (($g.prs // []) - ($f.prs // []) | select(length > 0 and . != [$PRN|tonumber]) | "\($f.id): prs added other than \($PRN)") )
              end ]
          + [ ($o.not_features // []) - ($n.not_features // []) | select(length > 0) | "not_features entries removed or changed" ]
          + [ ($n.not_features // []) - ($o.not_features // []) | .[] | select(.pr != ($PRN|tonumber)) | "not_features entry for another PR (\(.pr)) added" ]
          + [ ($n | del(.features, .not_features)) as $nr | ($o | del(.features, .not_features)) as $or | select($nr != $or) | "catalog top-level fields changed" ]
          | .[]' --arg PRN "$N" 2>&1) || lost="catalog comparison failed: $lost"
      newf=$(jq -rn --argjson o "$old" --argjson n "$new" '[($n.features // [])[].id] - [($o.features // [])[].id] | .[]')
      while IFS= read -r nf; do [ -z "$nf" ] || [ "$(jq -rn --argjson n "$new" --arg id "$nf" --arg pr "$N" '($n.features[] | select(.id == $id) | .prs) == [($pr|tonumber)]')" = true ] \
          || lost+=$'\n'"new feature $nf has other PRs than $N"; done <<<"$newf"
      while IFS= read -r l; do [ -z "$l" ] || weak "catalog: $l"; done <<<"$lost"
    fi
  fi
  # no test name lost: every test name of helm-automation (suite + reviewed generated) is still there
  tests_at() { gw ls-tree -r --name-only "$1" -- charts ci/generated | grep -E '^(charts/[^/]+/tests/[^/]+_test\.yaml|ci/generated/pr-[0-9]+/[^/]+_test\.yaml)$' \
               | while IFS= read -r f; do gw show "$1:$f" | names_of /dev/stdin; done | sort; }
  missing=$(comm -23 <(tests_at "$MERGED") <(tests_at "$BOT_COMMIT") | head -5)
  [ -z "$missing" ] || weak "test names lost: $(tr '\n' '|' <<<"$missing")"
  if [ -s "$OUT/weak.txt" ]; then echo "no weakening: FAIL" >> "$OUT/checks.txt"; else echo "no weakening: PASS" >> "$OUT/checks.txt"; echo "no weakening: PASS"; fi

  # ---- the PR-code checks, on the branch (catalog against the merged main commit, not main's newest)
  failed=0
  for st in $CHECK_STAGES; do
    if [ -s "$OUT/weak.txt" ]; then echo "$st: NOT RUN (blocked)" >> "$OUT/checks.txt"; continue; fi
    ( cd "$WORK" && env RESULTS_DIR="$OUT/checks" MAIN_REF="$MAIN_IN" COVERAGE_GATE=1 MUTATION=off SCHEMA_CACHE="$ROOT/.cache/kubeconform" \
        ${CHECK_CMD:-ci/scripts/pr-checks.sh} "$st" ) > "$OUT/check-$st.log" 2>&1
    rc=$?
    if [ "$rc" = 0 ]; then echo "$st: PASS" >> "$OUT/checks.txt"; echo "$st: PASS"
    else echo "$st: FAIL (exit $rc, see check-$st.log)" >> "$OUT/checks.txt"; echo "$st: FAIL (exit $rc)"; tail -5 "$OUT/check-$st.log" | sed 's/^/    | /'; failed=1; fi
  done
  [ "$(gw rev-parse HEAD)" = "$BOT_COMMIT" ] && [ -z "$(gw status --porcelain)" ] \
    || weak "the checks changed the branch or left files behind (a check must only read)"

  # ---- decision
  if [ -s "$OUT/weak.txt" ]; then DECISION=blocked
  elif [ "$failed" = 1 ] || [ -s "$OUT/qa-reasons.txt" ]; then DECISION=needs-qa
  else DECISION=automerge; fi
  echo "$DECISION" > "$OUT/decision"

  # ---- report = the fork PR's text
  {
    case "$DECISION" in
      automerge) echo "**Decision: merge automatically** – everything added was reviewed by a person, the feature is in the catalog, every check passed." ;;
      needs-qa)  echo "**Decision: waits for QA review** – the bot does not merge this branch. Merge it after review, or fix and rerun Helm-add-to-suite." ;;
      blocked)   echo "**Decision: BLOCKED** – the branch would weaken the suite; nothing was pushed." ;;
    esac
    echo
    echo "PR #$N merged to main as \`${MERGE:0:7}\`; built on helm-automation \`${BASE:0:7}\` -> \`${BOT_COMMIT:0:7}\`."
    if [ -s "$OUT/qa-reasons.txt" ] || [ -s "$OUT/weak.txt" ] || [ "$failed" = 1 ]; then
      echo; echo "### Why it waits"
      sed 's/^/- /' "$OUT/weak.txt"; sed 's/^/- /' "$OUT/qa-reasons.txt"; grep -E ': FAIL' "$OUT/checks.txt" | sed 's/^/- check /'
    fi
    echo; echo "### What the bot did"; sed 's/^/- /' "$OUT/notes.txt"
    echo; echo "### Checks"; sed 's/^/- /' "$OUT/checks.txt"
    echo; echo "_Written by ci/scripts/add-to-suite.sh (piece 9)${BUILD_URL:+, Jenkins build $BUILD_URL}._"
  } > "$OUT/report.md"
  echo "== decision: $DECISION"
  [ "$DECISION" = automerge ] && exit 0
  [ "$DECISION" = needs-qa ] && [ "$failed" = 0 ] && exit 0
  exit 1
fi

# ============================================================================ publish
FORK_SLUG=${FORK_SLUG:-avivek-uptycs/kspm-helm-charts}
FORK_URL=${FORK_URL:-https://github.com/$FORK_SLUG.git}
BASE_BRANCH=${BASE_BRANCH:-helm-automation}
GITHUB_API=${GITHUB_API:-https://api.github.com}
[[ "$FORK_SLUG" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "FORK_SLUG must be <owner>/<repo>, got '$FORK_SLUG'"
owner=${FORK_SLUG%%/*}
[ "${owner,,}" != uptycslabs ] || die "refusing to write to $FORK_SLUG: the bot is read-only on uptycslabs (plan section 7)"
case "${FORK_URL,,}" in *uptycslabs*) die "refusing to push to $FORK_URL: the bot is read-only on uptycslabs" ;; esac
case "$FORK_URL" in https://*|file://*) ;; *) die "FORK_URL must be https:// (or file:// in tests), got '$FORK_URL'" ;; esac
[ "$BASE_BRANCH" = helm-automation ] || [[ "$BASE_BRANCH" =~ ^e2e-[A-Za-z0-9._-]+$ ]] \
  || die "BASE_BRANCH must be helm-automation or e2e-<name> (throwaway test branch), got '$BASE_BRANCH'"
case "$DECISION" in
  automerge|needs-qa) ;;
  nothing)  echo "nothing to add for PR #$N – nothing published"; exit 0 ;;
  blocked)  echo "BLOCKED (weakening) – nothing published"; exit 1 ;;
  conflict) echo "merge conflict – nothing published (a person merges main into helm-automation)"; exit 1 ;;
  prepared) die "run check before publish" ;;
  *) die "unknown decision '$DECISION'" ;;
esac
[ -f "$OUT/report.md" ] || die "no report.md – run check first"
tip=$(g rev-parse -q --verify "refs/heads/$BRANCH") || die "branch $BRANCH not found – run prepare again"
[ "$tip" = "$BOT_COMMIT" ] || die "branch $BRANCH is at ${tip:0:7}, not the checked commit ${BOT_COMMIT:0:7} – refusing to publish"
title="Add PR #$N tests to the suite"; [ "$DECISION" = needs-qa ] && title="[needs QA] $title"

if [ "${DRY_RUN:-0}" = 1 ]; then
  echo "DRY RUN – would push ${BOT_COMMIT:0:7} to $FORK_URL as $BRANCH and open/update the PR '$title' -> $BASE_BRANCH"
  [ "$DECISION" = automerge ] && echo "DRY RUN – would fast-forward $BASE_BRANCH from ${BASE:0:7} to ${BOT_COMMIT:0:7} (only if it is still at ${BASE:0:7})"
  exit 0
fi
[ -n "${GH_TOKEN:-}" ] || die "GH_TOKEN is not set (Jenkins credential helm-bot-github-token)"

# git: the token reaches git only through this helper, which reads the env var (its text has no token)
gp() { git -c safe.directory='*' -c core.hooksPath=/dev/null -c credential.helper= \
          -c 'credential.helper=!f() { test "$1" = get || exit 0; echo username=x-access-token; echo "password=$GH_TOKEN"; }; f' "$@"; }
# GitHub API: the token goes in a header read from a pipe (never argv); prints the body, returns 1 on a non-2xx answer
api() {
  local method=$1 path=$2 data=${3:-} resp code
  resp=$(mktemp)
  code=$(curl -sS --max-time 30 -o "$resp" -w '%{http_code}' -X "$method" \
           -H @<(printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\n' "$GH_TOKEN") \
           ${data:+--data-binary @"$data"} "$GITHUB_API/repos/$FORK_SLUG$path" 2>&1) || code="curl failed: $code"
  cat "$resp"; rm -f "$resp"
  [[ "$code" =~ ^2[0-9][0-9]$ ]] || { echo "API $method $path answered $code" >&2; return 1; }
}

existing=$(api GET "/pulls?state=open&head=$owner:$BRANCH&base=$BASE_BRANCH") || { echo "ERROR: could not list the fork's PRs – nothing pushed"; exit 1; }
num=$(jq -r 'if type == "array" and length > 0 then .[0].number else "" end' <<<"$existing" 2>/dev/null)
jq -r 'if type == "array" and length > 0 then .[0].html_url // "" else "" end' <<<"$existing" > "$OUT/fork-pr" 2>/dev/null

# the branch may be there from an earlier run (by hand or by the watcher): never overwrite a person's work on it
old=$(gp ls-remote "$FORK_URL" "refs/heads/$BRANCH" 2>/dev/null) || { echo "ERROR: could not read $BRANCH of $FORK_SLUG – nothing pushed"; exit 1; }
old=${old%%[[:space:]]*}
if [ -n "$old" ]; then
  gp fetch --quiet --no-tags "$FORK_URL" "+refs/heads/$BRANCH:refs/add-to-suite/published" 2>/dev/null \
    || { echo "ERROR: could not fetch $BRANCH of $FORK_SLUG – nothing pushed"; exit 1; }
  old=$(g rev-parse refs/add-to-suite/published)
  if [ "$(g log -1 --format=%ce "$old")" != "$BOT_EMAIL" ]; then
    echo "KEPT: a person changed $BRANCH (${old:0:7}) – not overwritten; merge its PR, or delete the branch and run this job again"
    echo kept > "$OUT/published"; exit 0
  fi
  if [ "$DECISION" = needs-qa ] && [ -n "$num" ] && [ "$(g rev-parse "$old^{tree}")" = "$(g rev-parse "$BOT_COMMIT^{tree}")" ]; then
    echo "already waits for QA: fork PR #$num has exactly this content – not pushed again"
    echo waiting-already > "$OUT/published"; exit 0
  fi
fi
# replaces only what was looked at above: somebody pushing right now makes this push fail instead of being lost
if ! out=$(gp push --force-with-lease="refs/heads/$BRANCH:$old" "$FORK_URL" "$BOT_COMMIT:refs/heads/$BRANCH" 2>&1); then
  out=${out//"$GH_TOKEN"/***}; echo "ERROR: push of $BRANCH to $FORK_SLUG failed: $(tail -3 <<<"$out")"; exit 1
fi
echo "pushed ${BOT_COMMIT:0:7} to $FORK_SLUG $BRANCH"

body=$(mktemp); trap 'rm -f "$body"' EXIT
jq -n --arg t "$title" --arg b "$(cat "$OUT/report.md")" --arg h "$BRANCH" --arg base "$BASE_BRANCH" \
  '{title: $t, body: $b, head: $h, base: $base}' > "$body"
if [ -n "$num" ]; then
  jq '{title, body}' "$body" > "$body.p" && mv "$body.p" "$body"
  resp=$(api PATCH "/pulls/$num" "$body") || { echo "ERROR: could not update PR #$num: $resp"; exit 1; }
  echo "updated fork PR #$num: $(jq -r '.html_url // empty' <<<"$resp")"
else
  resp=$(api POST "/pulls" "$body") || { echo "ERROR: could not open the fork PR: $(head -c 300 <<<"$resp")"; exit 1; }
  num=$(jq -r '.number // empty' <<<"$resp")
  jq -r '.html_url // empty' <<<"$resp" > "$OUT/fork-pr"
  echo "opened fork PR #$num: $(cat "$OUT/fork-pr")"
fi

if [ "$DECISION" = automerge ]; then
  remote=$(gp ls-remote "$FORK_URL" "refs/heads/$BASE_BRANCH" 2>/dev/null | cut -f1)
  if [ "$remote" != "$BASE" ]; then
    echo "NOT MERGED: $BASE_BRANCH is at ${remote:0:7}, the branch was built and checked on ${BASE:0:7} – rerun Helm-add-to-suite for PR #$N"
    echo not-merged > "$OUT/published"; exit 0
  fi
  # fast-forward only (no --force): exactly the commit that was checked lands on helm-automation
  if out=$(gp push "$FORK_URL" "$BOT_COMMIT:refs/heads/$BASE_BRANCH" 2>&1); then
    echo "MERGED: $BASE_BRANCH fast-forwarded to ${BOT_COMMIT:0:7} (fork PR #$num closes as merged)"
    echo merged > "$OUT/published"
  else
    echo "NOT MERGED: $BASE_BRANCH moved while publishing (push refused) – rerun Helm-add-to-suite for PR #$N"
    echo not-merged > "$OUT/published"
  fi
else
  echo "waits for QA: fork PR #$num"; echo waiting > "$OUT/published"
fi
exit 0
