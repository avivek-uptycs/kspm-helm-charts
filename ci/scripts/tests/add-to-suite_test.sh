#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/add-to-suite.sh (piece 9 – merged PR's reviewed tests -> bot branch -> checks -> fork PR)
#
# Never touches GitHub: a local fake world built from this checkout (incl. uncommitted changes):
#   "uptycslabs" bare repo: main = the charts without our tests + one empty "Merge pull request #K" commit per PR the
#   catalog lists (so the real catalog check can pass), helm-automation = this checkout on top of main;
#   a developer clone merges PRs into main and QA commits specs / generated tests on helm-automation;
#   a fork bare repo receives the bot's pushes; a fake curl (first on PATH) plays the GitHub API, logs every call and
#   records it if the token ever appears in curl's argv.
# Snapshots and the PR-code checks are fakes (SNAPSHOT_CMD / CHECK_CMD) except in the tests named "real".
#
# Run (repo root, ~3 min; the "real" tests render the charts):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/add-to-suite_test.sh
# One test: add a part of its name, e.g.  ... add-to-suite_test.sh "conflict"
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/add-to-suite.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
FILTER=${1:-}
SCRIPT=${RUN_SCRIPT:-$REPO/ci/scripts/add-to-suite.sh}   # RUN_SCRIPT: a broken copy (add-to-suite_breaks.sh)
PASS=0; FAILN=0; FAILED=()
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT
export HOME="$TMPROOT/home"; mkdir -p "$HOME"
git config --global user.name "Fake Developer"; git config --global user.email dev@example.com
git config --global safe.directory '*'; git config --global init.defaultBranch main
git config --global advice.detachedHead false
TOKEN="ghp_FAKEtoken1234567890abcdefXYZ"

# ------------------------------------------------------------------ fakes
FAKES="$TMPROOT/fakes"; mkdir -p "$FAKES/bin"
cat > "$FAKES/checks.sh" <<'EOF'
#!/usr/bin/env bash
# fake pr-checks.sh <stage>: logs what it was called with; fails the stages in FAKE_FAIL
echo "$1 MAIN_REF=$MAIN_REF GATE=${COVERAGE_GATE:-} PWD=$PWD CACHE=${SCHEMA_CACHE:-}" >> "$FAKE_LOG"
[ -n "${FAKE_DIRTY:-}" ] && [ "$1" = unit ] && echo x > charts/dirty.txt
case " ${FAKE_FAIL:-} " in *" $1 "*) echo "fake $1 failed"; exit 1 ;; esac
echo "fake $1 ok"
EOF
cat > "$FAKES/snap.sh" <<'EOF'
#!/usr/bin/env bash
# fake "check-snapshots.sh --update": FAKE_SNAP=change -> one profile's output changes; fail -> render error
case "${FAKE_SNAP:-}" in
  change) echo "# changed by main $RANDOM" >> charts/k8sosquery/tests/snapshots/default.yaml ;;
  fail) echo "Error: template: bad"; exit 1 ;;
esac
exit 0
EOF
cat > "$FAKES/bin/curl" <<'EOF'
#!/usr/bin/env bash
# fake GitHub API (only what add-to-suite.sh publish uses): curl -sS --max-time 30 -o F -w '%{http_code}' -X M -H @hdr [--data-binary @D] URL
out="" method=GET hdr="" data="" url=""
for a in "$@"; do case "$a" in *"$FAKE_TOKEN"*) echo "TOKEN-IN-ARGV" >> "$FAKE_GH_LOG" ;; esac; done
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift ;; -X) method=$2; shift ;; -w|--max-time) shift ;;
    -H) hdr=$2; shift ;; --data-binary) data=$2; shift ;; -*) ;; *) url=$1 ;;
  esac; shift
done
auth=no; [ -n "$hdr" ] && grep -qxF "Authorization: Bearer $FAKE_TOKEN" "${hdr#@}" && auth=yes
echo "$method $url auth=$auth" >> "$FAKE_GH_LOG"
[ -n "$data" ] && { cat "${data#@}"; echo; } >> "$FAKE_GH_LOG.body"
code=200; body='{}'
case "$method" in
  GET)   if [ -n "${FAKE_GH_EXISTING:-}" ]; then body="[{\"number\":$FAKE_GH_EXISTING,\"html_url\":\"https://github.com/fork/pulls/$FAKE_GH_EXISTING\"}]"; else body='[]'; fi ;;
  POST)  code=201; body='{"number":7,"html_url":"https://github.com/fork/pulls/7"}' ;;
  PATCH) body="{\"number\":$FAKE_GH_EXISTING,\"html_url\":\"https://github.com/fork/pulls/$FAKE_GH_EXISTING\"}" ;;
esac
[ "${FAKE_GH_FAIL:-}" = "$method" ] && { code=422; body='{"message":"Validation Failed"}'; }
printf '%s' "$body" > "$out"; printf '%s' "$code"
EOF
chmod +x "$FAKES"/*.sh "$FAKES/bin/curl"

# ------------------------------------------------------------------ base world (built once)
SRC="$TMPROOT/src"; mkdir -p "$SRC"
tar -C "$REPO" --exclude=./.git --exclude=./.debug --exclude=./ci-results --exclude=./.cache --exclude=./.cov-debug \
    --exclude=./.fresh-install --exclude=./.cluster-scenarios -cf - . | tar -C "$SRC" -xf -
B="$TMPROOT/build"; git init -q "$B"
( cd "$B"
  mkdir charts; for c in "$SRC"/charts/*/; do c=$(basename "$c"); mkdir -p "charts/$c"; tar -C "$SRC/charts/$c" --exclude=./tests -cf - . | tar -C "charts/$c" -xf -; done
  for f in README.md LICENSE .github; do [ -e "$SRC/$f" ] && cp -r "$SRC/$f" .; done
  git add -A && git commit -qm "main base"
  for k in $(yq -r '(.features[].prs[]), ((.not_features // [])[].pr)' "$SRC/ci/features/catalog.yaml" | sort -un); do
    git commit -q --allow-empty -m "Merge pull request #$k from someone/b$k"; done
  git branch -q -f main0 HEAD
  git checkout -q -b helm-automation
  find . -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
  tar -C "$SRC" -cf - . | tar -xf -
  git add -A && git commit -qm "helm-automation base" ) > /dev/null || { echo "ERROR: could not build the base world"; exit 2; }
UP0="$TMPROOT/up0.git"; git clone -q --bare "$B" "$UP0"
git -C "$UP0" update-ref refs/heads/main "$(git -C "$B" rev-parse main0)"
git -C "$UP0" branch -q -D main0 2>/dev/null

new_world() {
  UP="$TMPROOT/up-$RANDOM$RANDOM.git"; cp -r "$UP0" "$UP"
  FORK="$TMPROOT/fork-$RANDOM$RANDOM.git"; cp -r "$UP0" "$FORK"
  DEV="$TMPROOT/dev-$RANDOM$RANDOM"; git clone -q "file://$UP" "$DEV"
  WS="$TMPROOT/ws-$RANDOM$RANDOM"
  O="$WS/ci-results/add-to-suite"; LOG="$TMPROOT/log-$RANDOM"; : > "$LOG"; GHLOG="$TMPROOT/gh-$RANDOM"; : > "$GHLOG"
}
# pr_merge <N> <function> [squash]: developer changes main (function runs in the repo root) and merges PR <N>; prints the merge commit
pr_merge() {
  ( cd "$DEV" && git checkout -q main && git pull -q origin main && git checkout -q -B "b$1" && "$2" && git add -A \
      && git commit -q --allow-empty -m "change for PR $1" && git checkout -q main \
      && if [ "${3:-}" = squash ]; then git merge -q --squash "b$1" && git commit -q --allow-empty -m "Feature of PR $1 (#$1)"
         else git merge -q --no-ff -m "Merge pull request #$1 from dev/b$1" "b$1"; fi \
      && git push -q origin main ) > /dev/null 2>&1 || { fail_if "test setup: could not merge PR $1"; return; }
  git -C "$DEV" rev-parse main
}
# qa_commit <function>: QA commits something on helm-automation in our fork (function runs in the repo root)
qa_commit() {
  ( cd "$DEV" && git fetch -q "file://$FORK" helm-automation && git checkout -q -B helm-automation FETCH_HEAD \
      && "$1" && git add -A && git commit -q -m "QA: $1" && git push -q "file://$FORK" helm-automation ) > /dev/null 2>&1 \
    || fail_if "test setup: QA commit $1 failed"
}
# the job's workspace: helm-automation checkout of our fork + uptycslabs main in refs/add-to-suite/main
workspace() {
  rm -rf "$WS"; git clone -q --branch helm-automation "file://$FORK" "$WS" \
    && git -C "$WS" fetch -q "file://$UP" "+refs/heads/main:refs/add-to-suite/main" || fail_if "test setup: workspace"
}
spec() {   # spec <N> <feature> [charts]
  mkdir -p ci/specs; printf 'pr: %s\njira: none\ntype: feature\ntitle: "Feature \\"%s\\": test"\ncharts: [%s]\nfeature: %s\nvalues_keys:\n  k8sosquery: [a.b]\n  kubequery: [c.d]\nexpected_behavior:\n  positive: ["x"]\n  negative: ["y"]\n  edge: []\n' \
    "$1" "$1" "${3:-k8sosquery}" "$2" > "ci/specs/pr-$1.yaml"
}
gen() {    # gen <N> <chart> [reviewed|draft|plain]
  mkdir -p "ci/generated/pr-$1"
  { echo "# GENERATED DRAFT by ci/scripts/generate-tests.sh from ci/specs/pr-$1.yaml"
    case "${3:-reviewed}" in reviewed) echo "# REVIEWED 2026-12-19 by QA" ;; draft) echo "# REVIEWED 2026-12-19 by QA"; echo "# REVIEW BEFORE COMMITTING (the spec decides)" ;; esac
    echo "suite: \"$2 | generated pr-$1\""
    echo "tests:"
    if [ "${3:-}" = plain ]; then echo "  - it: \"hand written test one\""; echo "    asserts: [{hasDocuments: {count: 1}}]"
    else echo "  - it: \"[gen pr-$1] key set -> rendered\""; echo "    asserts: [{hasDocuments: {count: 1}}]"
         echo "  - it: \"[gen pr-$1] key unset -> default\""; echo "    asserts: [{hasDocuments: {count: 1}}]"; fi
  } > "ci/generated/pr-$1/$2_test.yaml"
}
# the usual QA work for PR 70 (existing feature k8sosquery.image)
qa70() { spec 70 k8sosquery.image; gen 70 k8sosquery; }
tmpl()  { echo "# PR change $RANDOM" >> charts/k8sosquery/templates/daemonset.yaml; }
readme(){ echo "more docs $RANDOM" >> README.md; }

run() { # run <subcommand> [args]: runs in the workspace with the fakes
  OUT=$(cd "$WS" && env PATH="$FAKES/bin:$PATH" FAKE_LOG="$LOG" FAKE_GH_LOG="$GHLOG" FAKE_TOKEN="$TOKEN" \
          SNAPSHOT_CMD="${SNAP_CMD-$FAKES/snap.sh}" CHECK_CMD="${CHK_CMD-$FAKES/checks.sh}" \
          FORK_URL="${FURL:-file://$FORK}" FORK_SLUG="${FSLUG:-avivek-uptycs/kspm-helm-charts}" GITHUB_API=https://api.example.invalid \
          FAKE_SNAP="${FAKE_SNAP:-}" FAKE_FAIL="${FAKE_FAIL:-}" FAKE_DIRTY="${FAKE_DIRTY:-}" FAKE_GH_EXISTING="${FAKE_GH_EXISTING:-}" FAKE_GH_FAIL="${FAKE_GH_FAIL:-}" \
          ${GHT:+GH_TOKEN=$GHT} "${XENV[@]}" "$SCRIPT" "$@" 2>&1); RC=$?
}
prep70() { local m; m=$(pr_merge 70 "${1:-tmpl}"); qa_commit qa70; workspace; run prepare 70 "$m"; MERGE70=$m; }
# shellcheck disable=SC2120  # callers may pass extra prep70 options
full70() { prep70 "$@"; run check 70; }

cat_get() { git -C "$WS" show "auto-tests/pr-$1:ci/features/catalog.yaml" | yq -r "$2"; }
want_rc()      { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text()    { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no_text() { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_decision(){ [ "$(cat "$O/decision" 2>/dev/null)" = "$1" ] || ERR+="  - decision: expected $1, got $(cat "$O/decision" 2>/dev/null)"$'\n'; }
want_qa()      { grep -qF -- "$1" "$O/qa-reasons.txt" 2>/dev/null || ERR+="  - qa-reasons.txt should contain: $1 (has: $(tr '\n' '|' < "$O/qa-reasons.txt" 2>/dev/null))"$'\n'; }
want_no_qa()   { [ ! -s "$O/qa-reasons.txt" ] || ERR+="  - qa-reasons.txt must be empty (has: $(tr '\n' '|' < "$O/qa-reasons.txt"))"$'\n'; }
want_file()    { git -C "$WS" cat-file -e "auto-tests/pr-$1:$2" 2>/dev/null || ERR+="  - branch auto-tests/pr-$1 should have $2"$'\n'; }
want_no_file() { ! git -C "$WS" cat-file -e "auto-tests/pr-$1:$2" 2>/dev/null || ERR+="  - branch auto-tests/pr-$1 must NOT have $2"$'\n'; }
want_cat()     { local got; got=$(cat_get "$1" "$2" | tr '\n' ' '); [ "${got% }" = "$3" ] || ERR+="  - catalog $2: expected '$3', got '${got% }'"$'\n'; }
want_weak()    { grep -qF -- "$1" "$O/weak.txt" 2>/dev/null || ERR+="  - weak.txt should contain: $1 (has: $(tr '\n' '|' < "$O/weak.txt" 2>/dev/null))"$'\n'; }
fork_ref()     { git -C "$FORK" rev-parse -q --verify "refs/heads/$1" 2>/dev/null; }
fail_if()      { ERR+="  - $1"$'\n'; }
# first_only <regex> <new line>: replace the first catalog line matching <regex> (the image's busybox sed has no 0,/re/)
first_only() { RE="$1" NL="$2" awk '!d && $0 ~ ENVIRON["RE"] { print ENVIRON["NL"]; d = 1; next } { print }' ci/features/catalog.yaml > c.tmp && mv c.tmp ci/features/catalog.yaml; }
# tamper <function>: change the prepared branch as a broken bot would (amends the bot commit, updates state)
tamper() {
  ( cd "$O/../../.cache/add-to-suite/pr-70" && "$1" && git add -A && GIT_AUTHOR_NAME=x GIT_AUTHOR_EMAIL=x@x GIT_COMMITTER_NAME=x GIT_COMMITTER_EMAIL=x@x git commit -q --amend --no-edit ) > /dev/null 2>&1 \
    || { fail_if "test setup: tamper $1"; return; }
  sed -i "s/^BOT_COMMIT=.*/BOT_COMMIT=$(git -C "$WS/.cache/add-to-suite/pr-70" rev-parse HEAD)/" "$O/state.env"
}

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; GHT=""; FURL=""; FSLUG=""; XENV=(); FAKE_SNAP=""; FAKE_FAIL=""; FAKE_DIRTY=""; FAKE_GH_EXISTING=""; FAKE_GH_FAIL=""
  unset SNAP_CMD CHK_CMD
  new_world; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
       echo "  Output (last 15 lines):"; tail -15 <<<"$OUT" | sed 's/^/    | /'; fi
  rm -rf "$UP" "$FORK" "$DEV" "$WS" "$LOG" "$GHLOG" "$GHLOG.body"
}

# =============================================================== prepare: the normal case
t_happy() {
  prep70
  want_rc 0; want_decision prepared; want_no_qa
  want_file 70 charts/k8sosquery/tests/pr70_image_test.yaml; want_no_file 70 ci/generated/pr-70/k8sosquery_test.yaml
  want_file 70 ci/generated/pr-70/manifest.yaml
  want_cat 70 '.features[] | select(.id == "k8sosquery.image") | .prs[]' "1 70"
  want_cat 70 '.features[] | select(.id == "k8sosquery.image") | .tests[-1] | .file + "|" + .match' "pr70_image_test.yaml|[gen pr-70]"
  [ "$(git -C "$WS" show auto-tests/pr-70:charts/k8sosquery/tests/pr70_image_test.yaml | sha1sum)" = "$(git -C "$WS" show HEAD:ci/generated/pr-70/k8sosquery_test.yaml | sha1sum)" ] \
    || fail_if "the moved test file must be byte for byte the reviewed file"
  git -C "$WS" merge-base --is-ancestor "$MERGE70" auto-tests/pr-70 || fail_if "the branch must contain main at PR 70"
  [ "$(git -C "$WS" log -1 --format=%an auto-tests/pr-70)" = helm-add-to-suite ] || fail_if "the bot commit must be authored by helm-add-to-suite"
  git -C "$WS" diff --quiet HEAD -- ci/features/catalog.yaml || fail_if "prepare must not change the job's own checkout"
  [ "$(git -C "$WS" diff HEAD auto-tests/pr-70 -- ci/features/catalog.yaml | grep -c '^[-+][^-+]')" = 3 ] \
    || fail_if "catalog diff must be 3 lines (prs line changed, one tests line added): $(git -C "$WS" diff HEAD auto-tests/pr-70 -- ci/features/catalog.yaml | grep '^[-+][^-+]' | tr '\n' '|')"
}
t "existing feature + reviewed tests -> merged, test moved unchanged, catalog: PR + tests line, manifest, no QA reason" \
  "prepare 70 <merge> with ci/specs/pr-70.yaml (feature k8sosquery.image) + reviewed ci/generated/pr-70/" t_happy

t_manifest() {
  prep70
  local mf; mf=$(git -C "$WS" show auto-tests/pr-70:ci/generated/pr-70/manifest.yaml)
  [ "$(yq -r '.pr' <<<"$mf")" = 70 ] && [ "$(yq -r '.merged_into_main' <<<"$mf")" = "$MERGE70" ] \
    && [ "$(yq -r '.tests[0].to' <<<"$mf")" = charts/k8sosquery/tests/pr70_image_test.yaml ] && [ "$(yq -r '.tests[0].reviewed' <<<"$mf")" = true ] \
    && [ "$(yq -r '.tests[0].tests' <<<"$mf")" = 2 ] && [ "$(yq -r '.feature' <<<"$mf")" = k8sosquery.image ] \
    || fail_if "manifest.yaml must give pr, merge commit, feature, from/to, test count and reviewed: $mf"
}
t "manifest.yaml says where the tests came from (PR, merge commit, feature, file, count, reviewed)" "prepare 70; cat ci/generated/pr-70/manifest.yaml" t_manifest

t_squash() {
  local m; m=$(pr_merge 70 tmpl squash); qa_commit qa70; workspace; run prepare 70 "$m"
  want_rc 0; want_decision prepared; want_no_qa; want_file 70 charts/k8sosquery/tests/pr70_image_test.yaml
}
t "squash merge '... (#70)' is accepted as PR 70's merge" "prepare 70 <squash commit>" t_squash

t_snap_change() {
  FAKE_SNAP=change; prep70
  want_rc 0; want_text "snapshots updated (main's output changed): k8sosquery/default"
  grep -q 'SNAPSHOTS="k8sosquery/default"' "$O/state.env" || fail_if "state.env must list the changed profiles"
  [ -n "$(git -C "$WS" diff HEAD auto-tests/pr-70 -- charts/k8sosquery/tests/snapshots/default.yaml)" ] || fail_if "the snapshot change must be committed"
  want_no_qa
}
t "main changed the output -> snapshots updated on the branch and the profiles listed (not a QA reason)" "FAKE_SNAP=change prepare 70" t_snap_change

t_snap_fail() { FAKE_SNAP=fail; prep70; want_rc 0; want_qa "snapshots could not be updated"; }
t "snapshot update fails (main's charts do not render) -> QA reason" "FAKE_SNAP=fail prepare 70" t_snap_fail

t_already_merged() {
  local m; m=$(pr_merge 70 tmpl)
  qa_main() { git fetch -q origin main && git merge -q --no-edit origin/main && qa70; }
  qa_commit qa_main; workspace; run prepare 70 "$m"
  want_rc 0; want_text "already in helm-automation – nothing to merge"; want_no_qa
  want_file 70 charts/k8sosquery/tests/pr70_image_test.yaml
  [ "$(git -C "$WS" rev-list --count HEAD..auto-tests/pr-70)" = 1 ] || fail_if "only the bot commit (no merge commit) expected"
}
t "main at PR 70 already merged into helm-automation by hand -> no merge, tests still moved" "merge main into helm-automation, then prepare 70" t_already_merged

t_two_charts() {
  local m; m=$(pr_merge 70 tmpl)
  qa2() { spec 70 k8sosquery.image-pull-secret "k8sosquery, kubequery"; gen 70 k8sosquery; gen 70 kubequery; }
  qa_commit qa2; workspace; run prepare 70 "$m"
  want_rc 0; want_no_qa
  want_file 70 charts/k8sosquery/tests/pr70_image-pull-secret_test.yaml; want_file 70 charts/kubequery/tests/pr70_image-pull-secret_test.yaml
  want_cat 70 '.features[] | select(.id == "kubequery.image-pull-secret") | .tests[-1].file' "pr70_image-pull-secret_test.yaml"
  want_cat 70 '.features[] | select(.id == "k8sosquery.image-pull-secret") | .tests[-1].file' "pr70_image-pull-secret_test.yaml"
}
t "PR in both charts -> each chart's file moved and added to <chart>.<feature> of both charts" "spec feature k8sosquery.image-pull-secret, generated for both charts" t_two_charts

t_new_feature() {
  local m; m=$(pr_merge 70 tmpl); qan() { spec 70 k8sosquery.node-selector; gen 70 k8sosquery; }
  qa_commit qan; workspace; run prepare 70 "$m"
  want_rc 0; want_qa "new feature k8sosquery.node-selector: DRAFT catalog entry"
  want_cat 70 '.features[] | select(.id == "k8sosquery.node-selector") | .chart + "|" + (.prs|tostring) + "|" + .tests[0].file + "|" + (.values|tostring)' \
    'k8sosquery|[70]|pr70_node-selector_test.yaml|["a.b"]'
  want_cat 70 '.features[] | select(.id == "k8sosquery.node-selector") | .title' 'Feature "70": test'
  local before after; before=$(git -C "$WS" show HEAD:ci/features/catalog.yaml | yq '.not_features | length'); after=$(cat_get 70 '.not_features | length')
  [ "$before" = "$after" ] || fail_if "not_features must be unchanged"
  grep -q 'DRAFT by add-to-suite' <<<"$(git -C "$WS" show auto-tests/pr-70:ci/features/catalog.yaml | grep -B3 '^# PRs on main that do not change')" \
    || fail_if "the draft feature must be inserted just before the not_features section"
}
t "new feature -> DRAFT catalog entry (title with quotes kept, values from the spec) before not_features, QA reason" \
  "spec feature k8sosquery.node-selector (not in the catalog)" t_new_feature

t_tests_empty_list() {
  local m; m=$(pr_merge 70 tmpl)
  qae() { sed -i '/^  - id: k8sosquery.image$/,/^    profiles:/{/^      - /d; s/^    tests:$/    tests: []/}' ci/features/catalog.yaml; qa70; }
  qa_commit qae; workspace; run prepare 70 "$m"
  want_rc 0; want_cat 70 '.features[] | select(.id == "k8sosquery.image") | .tests | length' 1
}
t "feature with 'tests: []' -> becomes a list with the new test" "catalog k8sosquery.image tests: []" t_tests_empty_list

t_pr_in_prs() {
  local m; m=$(pr_merge 70 tmpl); qap() { sed -i '/^  - id: k8sosquery.image$/,/prs:/ s/^    prs: \[1\]/    prs: [1, 70]/' ci/features/catalog.yaml; qa70; }
  qa_commit qap; workspace; run prepare 70 "$m"
  want_rc 0; want_cat 70 '.features[] | select(.id == "k8sosquery.image") | .prs[]' "1 70"; want_text "was already in the catalog"
}
t "PR already in the feature's prs -> not added twice" "catalog prs: [1, 70] before" t_pr_in_prs

t_match_plain() {
  local m; m=$(pr_merge 70 tmpl); qam() { spec 70 k8sosquery.image; gen 70 k8sosquery plain; sed -i '2a # REVIEWED 2026-12-19 by QA' ci/generated/pr-70/k8sosquery_test.yaml; }
  qa_commit qam; workspace; run prepare 70 "$m"
  want_cat 70 '.features[] | select(.id == "k8sosquery.image") | .tests[-1].match' "hand written test one"
}
t "tests without '[gen pr-70]' -> catalog match = the first test's name" "generated file with hand-written names" t_match_plain

# Regression (2026-12-21): "names_of | grep -qF" under pipefail – grep -q stopped at the first match, names_of got a
# broken pipe, the 'if' was false and the catalog got the first test's full name (1 in 6 runs with 2 tests). 3000 test
# names (> the 64 KB pipe buffer) make that broken pipe certain, so the old code fails here EVERY time.
t_match_many() {
  local m; m=$(pr_merge 70 tmpl)
  qamany() { qa70; local i; for i in $(seq 1 3000); do printf '  - it: "[gen pr-70] long generated case number %04d"\n    asserts: [{hasDocuments: {count: 1}}]\n' "$i"; done >> ci/generated/pr-70/k8sosquery_test.yaml; }
  qa_commit qamany; workspace; run prepare 70 "$m"
  want_rc 0; want_cat 70 '.features[] | select(.id == "k8sosquery.image") | .tests[-1].match' "[gen pr-70]"
}
t "3002 '[gen pr-70]' tests (names > 64 KB) -> catalog match is still '[gen pr-70]' (no broken-pipe race)" "generated file with 3002 [gen pr-70] tests" t_match_many

# =============================================================== prepare: needs QA
t_draft() {
  local m; m=$(pr_merge 70 tmpl); qad() { spec 70 k8sosquery.image; gen 70 k8sosquery draft; }
  qa_commit qad; workspace; run prepare 70 "$m"
  want_rc 0; want_qa "is not marked reviewed"; want_file 70 charts/k8sosquery/tests/pr70_image_test.yaml
}
t "generated file has a REVIEWED line but still says REVIEW BEFORE COMMITTING -> moved but QA reason" "gen ... draft" t_draft

t_no_reviewed_line() {
  local m; m=$(pr_merge 70 tmpl); qad() { spec 70 k8sosquery.image; gen 70 k8sosquery plain; }
  qa_commit qad; workspace; run prepare 70 "$m"; want_qa "is not marked reviewed"
}
t "generated file without a '# REVIEWED' line -> QA reason" "gen ... plain (no REVIEWED line)" t_no_reviewed_line

t_dest_exists() {
  local m; m=$(pr_merge 70 tmpl); qax() { qa70; echo 'tests: []' > charts/k8sosquery/tests/pr70_image_test.yaml; }
  qa_commit qax; workspace; run prepare 70 "$m"
  want_rc 0; want_qa "already exists (never overwritten)"; want_file 70 ci/generated/pr-70/k8sosquery_test.yaml
  [ "$(git -C "$WS" show auto-tests/pr-70:charts/k8sosquery/tests/pr70_image_test.yaml)" = 'tests: []' ] || fail_if "the existing file must not be overwritten"
}
t "destination test file exists -> not overwritten, not moved, QA reason" "charts/k8sosquery/tests/pr70_image_test.yaml exists" t_dest_exists

t_unexpected_file() {
  local m; m=$(pr_merge 70 tmpl); qau() { qa70; echo x > ci/generated/pr-70/notes.txt; echo 'tests: []' > ci/generated/pr-70/foo_test.yaml; }
  qa_commit qau; workspace; run prepare 70 "$m"
  want_qa "unexpected file in ci/generated/pr-70 (not moved): notes.txt"; want_qa "(not moved): foo_test.yaml"
}
t "unknown files in ci/generated/pr-70 -> not moved, QA reason each" "notes.txt + foo_test.yaml in ci/generated/pr-70" t_unexpected_file

t_no_spec_chart() {
  local m; m=$(pr_merge 70 tmpl); workspace; run prepare 70 "$m"
  want_rc 0; want_qa "changed chart files but has no spec ci/specs/pr-70.yaml"
  git -C "$WS" diff --quiet HEAD auto-tests/pr-70 -- ci/features/catalog.yaml || fail_if "catalog must stay unchanged without a spec"
}
t "no spec, chart files changed -> catalog unchanged (Catalog stays red), QA reason" "prepare 70 without ci/specs/pr-70.yaml" t_no_spec_chart

t_no_spec_docs() {
  local m; m=$(pr_merge 70 readme); workspace; run prepare 70 "$m"
  want_rc 0; want_qa "changes no chart file: added to not_features as a DRAFT"
  want_cat 70 '.not_features[-1].pr' 70; want_cat 70 '.not_features[-1].reason' "changes no chart file (added by add-to-suite: README.md)"
}
t "no spec, README-only PR -> not_features DRAFT with the changed files, QA reason" "PR 70 changes README.md only" t_no_spec_docs

t_spec_no_tests() {
  local m; m=$(pr_merge 70 tmpl); qas() { spec 70 k8sosquery.image; }; qa_commit qas; workspace; run prepare 70 "$m"
  want_rc 0; want_qa "no reviewed tests for PR #70"; want_cat 70 '.features[] | select(.id == "k8sosquery.image") | .prs[]' "1 70"
}
t "spec but no generated tests -> PR added to the feature, QA reason (nothing new runs)" "spec only" t_spec_no_tests

t_already_catalogued() {
  local m; m=$(pr_merge 70 readme); qac() { sed -i 's/^  - {pr: 51, reason: "LICENSE file"}/&\n  - {pr: 70, reason: "docs"}/' ci/features/catalog.yaml; }
  qa_commit qac; workspace; run prepare 70 "$m"
  want_rc 0; want_no_qa; want_text "was already in the catalog"
}
t "PR catalogued by hand already, nothing to move -> no QA reason" "not_features has PR 70" t_already_catalogued

t_nothing() {
  local m; m=$(pr_merge 70 readme)
  qan() { git fetch -q origin main && git merge -q --no-edit origin/main && sed -i 's/^  - {pr: 51, reason: "LICENSE file"}/&\n  - {pr: 70, reason: "docs"}/' ci/features/catalog.yaml; }
  qa_commit qan; workspace; run prepare 70 "$m"
  want_rc 0; want_decision nothing; want_text "nothing to add for PR #70"
}
t "everything already done by hand -> decision nothing" "main merged + PR catalogued before prepare" t_nothing

t_main_tests() {
  local m; m=$(pr_merge 70 mt); qa_commit qa70; workspace; run prepare 70 "$m"
  want_rc 0; want_qa "main changed test files"
}
mt() { tmpl; mkdir -p charts/k8sosquery/tests; echo 'tests: []' > charts/k8sosquery/tests/dev_test.yaml; }
t "main changed files under charts/*/tests -> QA reason" "PR 70 adds charts/k8sosquery/tests/dev_test.yaml" t_main_tests

t_main_ci() {
  local m; m=$(pr_merge 70 mc); qa_commit qa70; workspace; run prepare 70 "$m"
  want_rc 0; want_qa "main changed files outside charts/"; want_qa "Makefile"
}
mc() { tmpl; echo "all:" > Makefile; }
t "main changed files outside charts/ (CI) -> QA reason; .github/README/LICENSE are fine" "PR 70 adds a Makefile" t_main_ci

t_drift() {
  local m; m=$(pr_merge 70 tmpl); qadr() { qa70; echo "# drift" >> charts/kubequery/values.yaml; }
  qa_commit qadr; workspace; run prepare 70 "$m"
  want_qa "helm-automation's chart files differ from main's"; want_qa "charts/kubequery/values.yaml"
}
t "helm-automation's charts differ from main (outside tests/) -> QA reason (suite would test other charts)" "values.yaml changed on helm-automation" t_drift

t_rerun() {
  prep70; local first; first=$(git -C "$WS" rev-parse auto-tests/pr-70)
  echo junk > "$WS/.cache/add-to-suite/pr-70/junk.txt"; run prepare 70 "$MERGE70"
  want_rc 0; want_decision prepared; [ ! -e "$WS/.cache/add-to-suite/pr-70/junk.txt" ] || fail_if "a rerun must start from a fresh worktree"
  [ "$(git -C "$WS" rev-parse "auto-tests/pr-70^{tree}")" = "$(git -C "$WS" rev-parse "$first^{tree}")" ] || fail_if "a rerun must build the same tree"
}
t "rerun of prepare -> fresh worktree, same result" "prepare 70 twice" t_rerun

# =============================================================== prepare: conflict / usage
t_conflict() {
  local m; m=$(pr_merge 70 ct); qcf() { qa70; echo "QA's line" > charts/k8sosquery/Chart.yaml.tmp; printf 'apiVersion: v2\nname: k8sosquery\nversion: 9.9.9-qa\n' > charts/k8sosquery/Chart.yaml; rm -f charts/k8sosquery/Chart.yaml.tmp; }
  qa_commit qcf; workspace; run prepare 70 "$m"
  want_rc 1; want_decision conflict; want_text "CONFLICT: main at PR #70 does not merge"; want_text "charts/k8sosquery/Chart.yaml"
  [ -z "$(git -C "$WS/.cache/add-to-suite/pr-70" status --porcelain)" ] || fail_if "the merge must be aborted (worktree clean)"
  [ "$(git -C "$WS" rev-parse auto-tests/pr-70)" = "$(git -C "$WS" rev-parse HEAD)" ] || fail_if "no commit on the branch after a conflict"
  run check 70; want_rc 1; want_text "merge conflict"
  GHT=$TOKEN; run publish 70; want_rc 1; [ -z "$(fork_ref auto-tests/pr-70)" ] || fail_if "nothing may be pushed after a conflict"
}
ct() { printf 'apiVersion: v2\nname: k8sosquery\nversion: 9.9.9-main\n' > charts/k8sosquery/Chart.yaml; }
t "merge conflict -> exit 1, decision conflict, files named, merge aborted; check and publish do nothing" \
  "Chart.yaml changed on main and on helm-automation" t_conflict

t_usage() {
  local m; m=$(pr_merge 70 tmpl); workspace
  run; want_rc 2
  run prepare 70; want_rc 2
  run prepare 070 "$m"; want_rc 2
  run prepare 70 "${m:0:7}"; want_rc 2
  run prepare 70 "$(tr a-f A-F <<<"$m")"; want_rc 2
  run prepare 71 "$m"; want_rc 2; want_text "is not the merge of PR #71"
  run prepare 70 "$(git -C "$WS" rev-parse HEAD)"; want_rc 2; want_text "is not on main"
  run prepare 70 0123456789abcdef0123456789abcdef01234567; want_rc 2; want_text "not found"
  XENV=(MAIN_REF=refs/nope); run prepare 70 "$m"; want_rc 2; want_text "MAIN_REF 'refs/nope' not found"; XENV=()
  run check 70; want_rc 2; want_text "run prepare first"
  run frobnicate 70; want_rc 2
  [ ! -e "$WS/.cache/add-to-suite/pr-70" ] && ! git -C "$WS" rev-parse -q --verify refs/heads/auto-tests/pr-70 > /dev/null \
    || fail_if "usage errors must create no worktree and no branch"
}
t "usage errors -> exit 2, nothing created (bad PR / sha, sha not on main, wrong PR's merge, MAIN_REF missing, check first)" \
  "prepare 070 / 71 <PR 70's merge> / <helm-automation commit> ..." t_usage

# =============================================================== check
t_check_happy() {
  full70
  want_rc 0; want_decision automerge; want_text "no weakening: PASS"
  for s in lint unit snapshots schemas catalog coverage; do grep -q "^$s: PASS" "$O/checks.txt" || fail_if "check $s must have run and passed"; done
  grep -q "^schemas .* CACHE=$WS/.cache/kubeconform$" "$LOG" || fail_if "schemas must reuse the job's schema cache (not download again per worktree)"
  grep -q "^unit MAIN_REF=$MERGE70 GATE=1 PWD=$WS/.cache/add-to-suite/pr-70" "$LOG" || fail_if "checks must run in the worktree, catalog against the merged main commit, gate on: $(head -2 "$LOG")"
  grep -q "merge automatically" "$O/report.md" || fail_if "report.md must say: merge automatically"
}
t "check: all green, no QA reason -> automerge; stages run in the worktree with MAIN_REF = merged main, gate on" "prepare 70 && check 70" t_check_happy

t_check_later_main() {
  local m; m=$(pr_merge 70 tmpl); pr_merge 71 tmpl > /dev/null; qa_commit qa70; workspace; run prepare 70 "$m"; run check 70
  grep -q "^catalog MAIN_REF=$m " "$LOG" || fail_if "catalog must use PR 70's merge, not main's newest (PR 71 is not catalogued yet): $(grep ^catalog "$LOG")"
}
t "check: a later merge (PR 71) on main does not turn PR 70's branch red (catalog uses the merged commit)" "merge 70, merge 71, prepare 70" t_check_later_main

t_check_red() {
  FAKE_FAIL="unit coverage"; full70
  want_rc 1; want_decision needs-qa; grep -q '^unit: FAIL' "$O/checks.txt" && grep -q '^coverage: FAIL' "$O/checks.txt" || fail_if "failed stages must be listed"
  grep -q "check unit: FAIL" "$O/report.md" || fail_if "report must say why it waits"
}
t "check: a stage fails -> needs-qa, exit 1, stages named in the report" "FAKE_FAIL='unit coverage'" t_check_red

t_check_qa() { spec_only() { spec 70 k8sosquery.image; }; local m; m=$(pr_merge 70 tmpl); qa_commit spec_only; workspace; run prepare 70 "$m"; run check 70
  want_rc 0; want_decision needs-qa; grep -q "no reviewed tests" "$O/report.md" || fail_if "QA reasons must be in the report"; }
t "check: green but a QA reason from prepare -> needs-qa (never merged by the bot)" "spec without tests" t_check_qa

t_check_dirty() { FAKE_DIRTY=1; full70; want_decision blocked; want_weak "the checks changed the branch"; }
t "check: a stage leaves a file in the worktree -> blocked" "FAKE_DIRTY=1" t_check_dirty

t_check_moved() { prep70; ( cd "$WS/.cache/add-to-suite/pr-70" && echo x > y && git add y && git -c user.name=x -c user.email=x@x commit -qm x ); run check 70; want_rc 2; want_text "the branch moved since prepare"; }
t "check: branch changed after prepare -> refused (exit 2)" "commit on auto-tests/pr-70, then check" t_check_moved

t_check_twice() { full70; run check 70; want_rc 2; want_text "already checked"; }
t "check twice -> refused (prepare again)" "check 70 twice" t_check_twice

# ---- no weakening (a broken bot): tamper with the bot commit, then check
t_weak_modify() { prep70; w() { sed -i 's/^tests:/tests:\n  - it: x\n    asserts: []/' charts/k8sosquery/tests/daemonset_test.yaml; }; tamper w; run check 70
  want_rc 1; want_decision blocked; want_weak "changed charts/k8sosquery/tests/daemonset_test.yaml"
  grep -q "NOT RUN (blocked)" "$O/checks.txt" || fail_if "stages must not run on a blocked branch"; }
t "weakening: bot commit changes an existing test file -> blocked, stages not run" "tamper: edit daemonset_test.yaml" t_weak_modify

t_weak_delete() { prep70; w() { git rm -q charts/k8sosquery/tests/gke_test.yaml; }; tamper w; run check 70
  want_decision blocked; want_weak "deleted charts/k8sosquery/tests/gke_test.yaml"; want_weak "test names lost"; }
t "weakening: bot commit deletes a test file -> blocked (and the lost test names are named)" "tamper: git rm gke_test.yaml" t_weak_delete

t_weak_movechange() { prep70; w() { sed -i 's/key unset -> default/key unset -> whatever/' charts/k8sosquery/tests/pr70_image_test.yaml; }; tamper w; run check 70
  want_decision blocked; want_weak "moved with changes"; }
t "weakening: moved test file changed on the way -> blocked" "tamper: edit pr70_image_test.yaml" t_weak_movechange

t_weak_catalog_rm() { prep70; w() { sed -i 's/^    prs: \[1, 8, 9, 19\]$/    prs: [1, 8, 9]/' ci/features/catalog.yaml; }; tamper w; run check 70
  want_decision blocked; want_weak "catalog: k8sosquery.daemonset: prs removed"; }
t "weakening: catalog loses a PR of another feature -> blocked" "tamper: prs [1, 8, 9, 19] -> [1, 8, 9]" t_weak_catalog_rm

t_weak_catalog_field() { prep70; w() { first_only '^    gaps: \[\]$' '    gaps: ["x"]'; }; tamper w; run check 70
  want_decision blocked; want_weak "gaps changed"; }
t "weakening: catalog changes another field (gaps) -> blocked" "tamper: first gaps: [] -> [x]" t_weak_catalog_field

t_weak_catalog_test() { prep70; w() { first_only 'match: "\[basics\]"' '      - {file: daemonset_test.yaml, match: "[basic]"}'; }; tamper w; run check 70
  want_decision blocked; want_weak "tests entries removed or changed"; }
t "weakening: catalog changes an existing tests entry -> blocked" "tamper: match [basics] -> [basic]" t_weak_catalog_test

t_weak_catalog_other_pr() { prep70; w() { sed -i 's/^    prs: \[1, 8, 9, 19\]$/    prs: [1, 8, 9, 19, 99]/' ci/features/catalog.yaml; }; tamper w; run check 70
  want_decision blocked; want_weak "prs added other than 70"; }
t "weakening: catalog adds another PR than 70 -> blocked" "tamper: prs + 99" t_weak_catalog_other_pr

t_weak_notfeat() { prep70; w() { sed -i 's/reason: "LICENSE file"/reason: "LICENSE"/' ci/features/catalog.yaml; }; tamper w; run check 70
  want_decision blocked; want_weak "not_features entries removed or changed"; }
t "weakening: catalog changes a not_features entry -> blocked" "tamper: LICENSE reason" t_weak_notfeat

t_weak_extra() { prep70; w() { echo 'tests: []' > charts/k8sosquery/tests/extra_test.yaml; echo x > ci/scripts/x.sh; }; tamper w; run check 70
  want_decision blocked; want_weak "added charts/k8sosquery/tests/extra_test.yaml"; want_weak "added ci/scripts/x.sh"; }
t "weakening: bot adds files outside its allowed paths -> blocked" "tamper: extra_test.yaml + ci/scripts/x.sh" t_weak_extra

t_weak_chart() { prep70; w() { echo "# x" >> charts/kubequery/templates/deployment.yaml; }; tamper w; run check 70
  want_decision blocked; want_weak "changed charts/kubequery/templates/deployment.yaml"; }
t "weakening: bot changes a chart template -> blocked (charts must equal main's)" "tamper: deployment.yaml" t_weak_chart

t_weak_rename_other() { prep70; w() { git mv charts/k8sosquery/tests/gke_test.yaml charts/k8sosquery/tests/pr70_gke_test.yaml; }; tamper w; run check 70
  want_decision blocked; want_weak "renamed charts/k8sosquery/tests/gke_test.yaml"; }
t "weakening: bot renames an existing suite test -> blocked" "tamper: git mv gke_test.yaml" t_weak_rename_other

# =============================================================== publish
t_pub_automerge() {
  full70; GHT=$TOKEN; run publish 70
  want_rc 0; want_text "MERGED: helm-automation fast-forwarded"
  [ "$(fork_ref auto-tests/pr-70)" = "$(git -C "$WS" rev-parse auto-tests/pr-70)" ] || fail_if "fork must have auto-tests/pr-70 at the checked commit"
  [ "$(fork_ref helm-automation)" = "$(git -C "$WS" rev-parse auto-tests/pr-70)" ] || fail_if "fork helm-automation must be fast-forwarded to the checked commit"
  grep -q "^GET https://api.example.invalid/repos/avivek-uptycs/kspm-helm-charts/pulls?state=open&head=avivek-uptycs:auto-tests/pr-70&base=helm-automation auth=yes" "$GHLOG" \
    || fail_if "must look for an open PR first, with the token: $(cat "$GHLOG")"
  grep -q "^POST https://api.example.invalid/repos/avivek-uptycs/kspm-helm-charts/pulls auth=yes" "$GHLOG" || fail_if "must open the PR with POST /pulls"
  [ "$(jq -r '.title + "|" + .head + "|" + .base' "$GHLOG.body")" = "Add PR #70 tests to the suite|auto-tests/pr-70|helm-automation" ] \
    || fail_if "PR title/head/base wrong: $(cat "$GHLOG.body")"
  grep -q "merge automatically" <<<"$(jq -r .body "$GHLOG.body")" || fail_if "PR body must be report.md"
}
t "publish automerge -> branch pushed to the fork, PR opened (token in header), helm-automation fast-forwarded" "prepare/check/publish 70" t_pub_automerge

t_pub_needsqa() {
  FAKE_FAIL=unit; full70; GHT=$TOKEN; run publish 70
  want_rc 0; want_text "waits for QA: fork PR #7"
  [ -n "$(fork_ref auto-tests/pr-70)" ] || fail_if "branch must be pushed"
  [ "$(fork_ref helm-automation)" = "$(sed -n 's/^BASE=//p' "$O/state.env")" ] || fail_if "helm-automation must NOT change for needs-qa"
  [ "$(jq -r .title "$GHLOG.body")" = "[needs QA] Add PR #70 tests to the suite" ] || fail_if "title must start with [needs QA]"
}
t "publish needs-qa -> branch + PR '[needs QA] ...', helm-automation untouched" "FAKE_FAIL=unit, publish 70" t_pub_needsqa

t_pub_existing() {
  full70; GHT=$TOKEN; FAKE_GH_EXISTING=5; run publish 70
  want_rc 0; want_text "updated fork PR #5"; grep -q "^PATCH .*/pulls/5 auth=yes" "$GHLOG" || fail_if "existing PR must be updated with PATCH"
  ! grep -q "^POST" "$GHLOG" || fail_if "no second PR may be opened"
}
t "publish with an open PR already -> PATCH it (no duplicate PR)" "FAKE_GH_EXISTING=5" t_pub_existing

t_pub_moved() {
  full70
  mv_ha() { echo m >> ci/README.md; }; qa_commit mv_ha
  local before; before=$(fork_ref helm-automation); GHT=$TOKEN; run publish 70
  want_rc 0; want_text "NOT MERGED: helm-automation is at"; [ "$(fork_ref helm-automation)" = "$before" ] || fail_if "a moved helm-automation must not be changed"
}
t "publish automerge but helm-automation moved meanwhile -> not merged, nothing forced" "push to fork helm-automation after check" t_pub_moved

t_pub_uptycslabs() {
  full70; GHT=$TOKEN
  FSLUG=uptycslabs/kspm-helm-charts; run publish 70; want_rc 2; want_text "read-only on uptycslabs"
  FSLUG=UptycsLabs/x; run publish 70; want_rc 2
  FSLUG=""; FURL="file://$TMPROOT/uptycslabs/kspm-helm-charts.git"; run publish 70; want_rc 2   # local path: a break never reaches GitHub
  FURL="http://127.0.0.1:9/avivek-uptycs/kspm-helm-charts.git"; run publish 70; want_rc 2; want_text "must be https://"
  [ -z "$(fork_ref auto-tests/pr-70)" ] && [ ! -s "$GHLOG" ] || fail_if "nothing may be pushed or called"
}
t "publish refuses uptycslabs (any case, slug or URL) and non-https URLs -> exit 2, nothing pushed, no API call" "FORK_SLUG=uptycslabs/..." t_pub_uptycslabs

t_pub_no_token() { full70; run publish 70; want_rc 2; want_text "GH_TOKEN is not set"; [ -z "$(fork_ref auto-tests/pr-70)" ] || fail_if "nothing may be pushed"; }
t "publish without GH_TOKEN -> exit 2, nothing pushed" "publish 70 without GH_TOKEN" t_pub_no_token

t_pub_dry() { full70; XENV=(DRY_RUN=1); run publish 70; want_rc 0; want_text "DRY RUN – would push"; want_text "would fast-forward"
  [ -z "$(fork_ref auto-tests/pr-70)" ] && [ ! -s "$GHLOG" ] || fail_if "dry run must push nothing and call no API"; }
t "publish DRY_RUN=1 -> says what it would do, pushes nothing, no API call, no token needed" "DRY_RUN=1 publish 70" t_pub_dry

t_pub_blocked() { prep70; w() { git rm -q charts/k8sosquery/tests/gke_test.yaml; }; tamper w; run check 70; GHT=$TOKEN; run publish 70
  want_rc 1; want_text "BLOCKED"; [ -z "$(fork_ref auto-tests/pr-70)" ] && [ ! -s "$GHLOG" ] || fail_if "blocked: nothing pushed, no API call"; }
t "publish blocked -> exit 1, nothing pushed" "weakened branch, publish" t_pub_blocked

t_pub_nothing() { local m; m=$(pr_merge 70 readme)
  qan() { git fetch -q origin main && git merge -q --no-edit origin/main && sed -i 's/^  - {pr: 51, reason: "LICENSE file"}/&\n  - {pr: 70, reason: "docs"}/' ci/features/catalog.yaml; }
  qa_commit qan; workspace; run prepare 70 "$m"; run check 70; want_rc 0; GHT=$TOKEN; run publish 70; want_rc 0; want_text "nothing published"
  [ -z "$(fork_ref auto-tests/pr-70)" ] || fail_if "nothing to add: nothing pushed"; }
t "publish nothing -> exit 0, nothing pushed" "everything done by hand" t_pub_nothing

t_pub_unchecked() { prep70; GHT=$TOKEN; run publish 70; want_rc 2; want_text "run check before publish"; }
t "publish before check -> refused" "prepare 70 && publish 70" t_pub_unchecked

t_pub_tampered() { full70; ( cd "$WS/.cache/add-to-suite/pr-70" && echo x > y && git add y && git -c user.name=x -c user.email=x@x commit -qm x ); GHT=$TOKEN; run publish 70
  want_rc 2; want_text "not the checked commit"; [ -z "$(fork_ref auto-tests/pr-70)" ] || fail_if "an unchecked commit must never be pushed"; }
t "publish when the branch moved after check -> refused, nothing pushed" "commit on auto-tests/pr-70 after check" t_pub_tampered

t_pub_api_fail() { full70; GHT=$TOKEN; FAKE_GH_FAIL=POST; run publish 70
  want_rc 1; want_text "could not open the fork PR"; [ "$(fork_ref helm-automation)" = "$(sed -n 's/^BASE=//p' "$O/state.env")" ] || fail_if "no merge when the PR could not be opened"; }
t "publish: GitHub refuses the PR (422) -> exit 1, helm-automation not merged" "FAKE_GH_FAIL=POST" t_pub_api_fail

t_pub_token_hidden() {
  full70; GHT=$TOKEN; run publish 70
  ! grep -q TOKEN-IN-ARGV "$GHLOG" || fail_if "the token was in curl's argv"
  ! grep -rqF "$TOKEN" "$O" "$WS/.git/config" "$FORK/config" 2>/dev/null || fail_if "the token was written to a file (results, git config)"
  ! grep -qF "$TOKEN" <<<"$OUT" || fail_if "the token was printed"
  grep -q "auth=yes" "$GHLOG" || fail_if "the token must still reach the API (Authorization header)"
}
t "publish: token never in argv, output, results or git config – but sent as the Authorization header" "publish 70 with fake curl watching argv" t_pub_token_hidden

t_pub_rerun() {
  FAKE_FAIL=unit; full70; GHT=$TOKEN; run publish 70; local first; first=$(fork_ref auto-tests/pr-70)
  sleep 1; run prepare 70 "$MERGE70"; FAKE_FAIL=""; run check 70; run publish 70
  [ "$(fork_ref auto-tests/pr-70)" != "$first" ] || fail_if "the branch must have a new commit after the rerun"
  [ "$(fork_ref auto-tests/pr-70)" = "$(git -C "$WS" rev-parse auto-tests/pr-70)" ] || fail_if "rerun must update auto-tests/pr-70 (forced on the bot's own branch only)"
}
t "publish again after a rerun -> auto-tests/pr-70 updated" "publish, prepare again, publish" t_pub_rerun

t_e2e_base() {
  local m ha; m=$(pr_merge 70 tmpl)
  # throwaway base branch e2e-ha in the fork = helm-automation + QA's PR 70 material (helm-automation itself has none)
  ( cd "$DEV" && git fetch -q "file://$FORK" helm-automation && git checkout -q -B e2e-ha FETCH_HEAD && qa70 && git add -A \
      && git commit -qm "e2e: QA material" && git push -q "file://$FORK" e2e-ha ) > /dev/null 2>&1 || fail_if "test setup: e2e-ha"
  workspace; git -C "$WS" fetch -q "file://$FORK" "+refs/heads/e2e-ha:refs/add-to-suite/base" || fail_if "test setup: fetch e2e-ha"
  ha=$(fork_ref helm-automation)
  XENV=(BASE_REF=refs/add-to-suite/base BASE_BRANCH=e2e-ha); run prepare 70 "$m"; want_rc 0; want_no_qa
  want_file 70 charts/k8sosquery/tests/pr70_image_test.yaml
  run check 70; want_decision automerge
  GHT=$TOKEN; run publish 70
  want_rc 0; want_text "MERGED: e2e-ha fast-forwarded"
  [ "$(fork_ref e2e-ha)" = "$(git -C "$WS" rev-parse auto-tests/pr-70)" ] || fail_if "fork e2e-ha must be fast-forwarded to the checked commit"
  [ "$(fork_ref helm-automation)" = "$ha" ] || fail_if "the real helm-automation must not change in an e2e run"
  [ "$(jq -r .base "$GHLOG.body")" = e2e-ha ] && grep -q "base=e2e-ha auth=yes" "$GHLOG" || fail_if "the fork PR must target e2e-ha: $(cat "$GHLOG")"
}
t "e2e base branch: built on e2e-ha (BASE_REF), PR into e2e-ha, e2e-ha fast-forwarded, real helm-automation untouched" \
  "BASE_REF=refs/add-to-suite/base BASE_BRANCH=e2e-ha prepare/check/publish 70" t_e2e_base

t_bad_base() {
  full70; GHT=$TOKEN; local b
  for b in main feature-x helm-automation-x e2e- "e2e-a b" refs/heads/helm-automation; do
    XENV=("BASE_BRANCH=$b"); run publish 70; want_rc 2; want_text "BASE_BRANCH must be helm-automation or e2e-<name>"
  done
  [ -z "$(fork_ref auto-tests/pr-70)" ] && [ ! -s "$GHLOG" ] || fail_if "nothing may be pushed or called for a refused BASE_BRANCH"
}
t "publish refuses any BASE_BRANCH other than helm-automation or e2e-<name> -> exit 2, nothing pushed, no API call" \
  "BASE_BRANCH=main publish 70" t_bad_base

# =============================================================== never twice: by hand AND by the watcher
new_ws() { workspace; }     # the next job run starts from a fresh checkout of the fork's helm-automation
t_twice_merged() {
  full70; GHT=$TOKEN; run publish 70; want_text "MERGED: helm-automation"; local ha br; ha=$(fork_ref helm-automation); br=$(fork_ref auto-tests/pr-70)
  FAKE_SNAP=change; new_ws; : > "$GHLOG"; run prepare 70 "$MERGE70"; want_rc 0; want_decision nothing; want_text "ALREADY in the suite"
  run publish 70; want_rc 0; want_text "nothing published"
  [ "$(fork_ref helm-automation)" = "$ha" ] && [ "$(fork_ref auto-tests/pr-70)" = "$br" ] && [ ! -s "$GHLOG" ] || fail_if "the second run must change nothing and call no API"
  XENV=(PUBLISHING=yes JOB_RESULT=SUCCESS); run message 70 "$O/s.json"; want_rc 0; [ ! -f "$O/s.json" ] || fail_if "already added -> no Slack message"
  [ "$(git -C "$WS" show HEAD:ci/features/catalog.yaml | grep -c 'pr70_image_test.yaml')" = 1 ] || fail_if "the catalog must list the test file once"
}
t "[twice] added by hand, then the watcher starts it too -> already in the suite, nothing added, no message" "prepare/check/publish 70, fresh checkout, prepare 70" t_twice_merged

t_twice_later_work() {
  full70; GHT=$TOKEN; run publish 70; more() { gen 70 k8sosquery; }; qa_commit more; new_ws; run prepare 70 "$MERGE70"
  want_no_text "ALREADY in the suite"
  grep -qF "never overwritten" "$O/qa-reasons.txt" || fail_if "new tests for an added PR must be reported to QA, not skipped silently"
}
t "[twice] PR was added, QA commits more tests for it -> not skipped as already added, QA decides" "gen 70 again after publish" t_twice_later_work

t_dup_name() {
  local m; m=$(pr_merge 70 tmpl)
  dupq() { qa70; cp ci/generated/pr-70/k8sosquery_test.yaml charts/k8sosquery/tests/added_by_hand_test.yaml; }
  qa_commit dupq; workspace; run prepare 70 "$m"
  want_rc 0; want_qa "2 of its tests are already in charts/k8sosquery/tests (never added twice)"; want_no_file 70 charts/k8sosquery/tests/pr70_image_test.yaml
  want_file 70 ci/generated/pr-70/k8sosquery_test.yaml
}
t "[twice] the same tests are in the suite under another file name -> not added again, QA reason" "copy the generated file to charts/k8sosquery/tests/added_by_hand_test.yaml" t_dup_name

t_dup_one() {
  local m; m=$(pr_merge 70 tmpl)
  dup1() { qa70; printf 'suite: x\ntests:\n  - it: "[gen pr-70] key unset -> default"\n    asserts: [{hasDocuments: {count: 1}}]\n' > charts/k8sosquery/tests/one_test.yaml; }
  qa_commit dup1; workspace; run prepare 70 "$m"; want_qa "1 of its tests are already in"; want_qa "key unset -> default"
}
t "[twice] only one of the tests is already there -> not added, the test is named for QA" "one_test.yaml has one of the two names" t_dup_one

t_wait_same() {
  FAKE_FAIL=unit; full70; GHT=$TOKEN; run publish 70; local br; br=$(fork_ref auto-tests/pr-70)
  sleep 1; new_ws; run prepare 70 "$MERGE70"; run check 70; : > "$GHLOG"; FAKE_GH_EXISTING=7; run publish 70
  want_rc 0; want_text "already waits for QA"; [ "$(fork_ref auto-tests/pr-70)" = "$br" ] || fail_if "the same content must not be pushed again"
  ! grep -qE '^(POST|PATCH)' "$GHLOG" || fail_if "the fork PR must not be touched"
  XENV=(PUBLISHING=yes JOB_RESULT=UNSTABLE); run message 70 "$O/s.json"; [ ! -f "$O/s.json" ] || fail_if "the same review must not be announced twice"
}
t "[twice] fork PR already waits for QA with the same content -> not pushed, no second message" "publish needs-qa twice" t_wait_same

t_wait_closed() {
  FAKE_FAIL=unit; full70; GHT=$TOKEN; run publish 70; new_ws; run prepare 70 "$MERGE70"; run check 70; run publish 70
  want_rc 0; want_text "opened fork PR"; want_text "waits for QA"
}
t "[twice] same content but its fork PR was closed -> a PR is opened again" "publish needs-qa twice, no open PR" t_wait_closed

t_kept() {
  FAKE_FAIL=unit; full70; GHT=$TOKEN; run publish 70
  ( cd "$DEV" && git fetch -q "file://$FORK" auto-tests/pr-70 && git checkout -q -B fix FETCH_HEAD && echo "# QA fix" >> charts/k8sosquery/tests/pr70_image_test.yaml \
      && git commit -qam "QA fix" && git push -q "file://$FORK" fix:auto-tests/pr-70 ) > /dev/null 2>&1 || fail_if "test setup: QA fix"
  local br ha; br=$(fork_ref auto-tests/pr-70); ha=$(fork_ref helm-automation)
  FAKE_FAIL=""; new_ws; run prepare 70 "$MERGE70"; run check 70; want_decision automerge; FAKE_GH_EXISTING=7; run publish 70
  want_rc 0; want_text "KEPT: a person changed"; [ "$(fork_ref auto-tests/pr-70)" = "$br" ] || fail_if "QA's fix on the branch was overwritten"
  [ "$(fork_ref helm-automation)" = "$ha" ] || fail_if "nothing may be merged past QA's changes"
  XENV=(PUBLISHING=yes JOB_RESULT=UNSTABLE); run message 70 "$O/s.json"; jq -r .text "$O/s.json" | grep -F "left it as it is" | grep -F "PR #70" > /dev/null || fail_if "Slack must say the bot left the branch alone"
}
t "[twice] QA pushed a fix to the bot's branch -> never overwritten, nothing merged" "publish, QA commit on auto-tests/pr-70, publish again" t_kept

t_race() {
  FAKE_FAIL=unit; full70; GHT=$TOKEN; run publish 70; sleep 1; new_ws; FAKE_FAIL=""; run prepare 70 "$MERGE70"; run check 70
  # somebody pushes after the bot looked: a git that moves the branch just before the bot's own push
  local other; other=$(fork_ref helm-automation); mkdir -p "$TMPROOT/racebin"
  printf '#!/usr/bin/env bash\nfor a in "$@"; do [ "$a" != push ] || %s --git-dir=%q update-ref refs/heads/auto-tests/pr-70 %s; done\nexec %s "$@"\n' "$(command -v git)" "$FORK" "$other" "$(command -v git)" > "$TMPROOT/racebin/git"
  chmod +x "$TMPROOT/racebin/git"; XENV=("PATH=$TMPROOT/racebin:$FAKES/bin:$PATH"); run publish 70
  want_rc 1; want_text "push of auto-tests/pr-70"; [ "$(fork_ref auto-tests/pr-70)" = "$other" ] || fail_if "a push that came in between was overwritten"
}
t "[twice] somebody pushes to the branch at the same moment -> the bot's push fails, nothing lost" "git wrapper moves the branch before the push" t_race

# =============================================================== find: by hand with the PR number only
t_find() {
  local m s; m=$(pr_merge 70 tmpl); s=$(pr_merge 71 tmpl squash); workspace
  run find 70; want_rc 0; [ "$OUT" = "$m" ] || fail_if "find 70 must print only $m, got: $OUT"
  run find 71; want_rc 0; [ "$OUT" = "$s" ] || fail_if "find 71 (squash) must print $s, got: $OUT"
  run find 7; want_rc 0; [ "$OUT" != "$m" ] || fail_if "PR 7 is not PR 70"
}
t "[find] merge commit found from the PR number (merge and squash), PR 7 is not PR 70" "find 70" t_find
t_find_not() { workspace; run find 70; want_rc 3; want_text "is not merged into main yet"; [ ! -e "$O" ] || fail_if "nothing may be created"; run find x; want_rc 2; run find; want_rc 2; }
t "[find][neg] PR not merged yet -> exit 3 and says so; bad number -> exit 2" "find 70 before the merge" t_find_not

# =============================================================== message
msg() { XENV=("PUBLISHING=$1" "JOB_RESULT=$2" BUILD_URL=http://j/9/); run message 70 "$O/s.json"; want_rc 0; M=$(jq -r .text "$O/s.json" 2>/dev/null); }
want_msg() { grep -qF -- "$1" <<<"$M" || fail_if "message should contain '$1', got: $M"; }
t_msg_merged() { full70; GHT=$TOKEN; run publish 70; msg yes SUCCESS; want_msg ":large_green_circle:"; want_msg "added to the permanent suite: 2 reviewed test(s)"; want_msg "Build: http://j/9/"; }
t "[message] saved -> green, how many tests were added" "publish automerge, message 70" t_msg_merged
t_msg_wait() { FAKE_FAIL=unit; full70; GHT=$TOKEN; run publish 70; msg yes UNSTABLE; want_msg "wait for a QA review"; want_msg "check unit: FAIL"; want_msg "https://github.com/fork/pulls/7"; }
t "[message] needs QA -> yellow, the reasons and the link of the PR in our fork" "publish needs-qa, message 70" t_msg_wait
t_msg_practice() { full70; XENV=(DRY_RUN=1); run publish 70; msg no UNSTABLE; want_msg "PRACTICE RUN"; want_msg "nothing was saved"; want_msg "PR_NUMBER = 70, tick PUBLISH"
  FAKE_FAIL=unit; run prepare 70 "$MERGE70"; run check 70; msg no UNSTABLE; want_msg "PRACTICE RUN"; want_msg "QA must look at this first"; want_msg "check unit: FAIL"; }
t "[message] practice run -> says nothing was saved and how to save it" "message 70 with PUBLISHING=no" t_msg_practice
t_msg_moved() { full70; mv_ha() { echo m >> ci/README.md; }; qa_commit mv_ha; GHT=$TOKEN; run publish 70; msg yes UNSTABLE; want_msg "NOT added yet"; want_msg "run it again"; }
t "[message] helm-automation moved meanwhile -> NOT added yet, run it again" "message after not-merged" t_msg_moved
t_msg_red() {
  full70; GHT=$TOKEN; FAKE_GH_FAIL=POST; run publish 70; msg yes FAILURE; want_msg ":red_circle:"; want_msg "FAILED"      # never "added"
  echo blocked > "$O/decision"; echo "removed a test" > "$O/weak.txt"; msg yes FAILURE; want_msg "weaken our suite"; want_msg "removed a test"
  echo conflict > "$O/decision"; msg yes FAILURE; want_msg "merge conflict"
  rm -rf "$O"; mkdir -p "$O"; msg yes FAILURE; want_msg "FAILED"
  msg yes NOT_BUILT; [ ! -f "$O/s.json" ] || fail_if "PR not merged yet -> no message"
}
t "[message][neg] publish failed / blocked / conflict / no result -> red, never 'added'; not merged yet -> no message" "message 70 after each failure" t_msg_red
t_msg_escape() { full70; GHT=$TOKEN; echo needs-qa > "$O/decision"; echo waiting > "$O/published"; for i in 1 2 3 4 5 6 7; do echo "<!channel> & reason $i"; done > "$O/qa-reasons.txt"
  msg yes UNSTABLE; want_msg "&lt;!channel&gt; &amp; reason 1"; ! grep -qF '<!channel>' <<<"$M" || fail_if "@channel must be impossible"; want_msg "more in the build"; ! grep -qF "reason 6" <<<"$M" || fail_if "at most 5 reasons"; }
t "[message] text from files cannot call @channel; at most 5 reasons" "qa-reasons.txt with <!channel>" t_msg_escape

# =============================================================== Jenkins job (static: what the job file promises)
t_jenkinsfile() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/add-to-suite.Jenkinsfile}" code pub before
  [ -f "$J" ] || { fail_if "ci/jenkins/add-to-suite.Jenkinsfile missing"; return; }
  code=$(sed 's|//.*$||' "$J")
  grep -qF "booleanParam(name: 'PUBLISH', defaultValue: false," "$J"   || fail_if "PUBLISH must be off by default (dry run until switched on)"
  grep -qF "disableConcurrentBuilds()" "$J"                            || fail_if "two runs at once would build on a helm-automation the other one moves"
  [ "$(grep -c 'withCredentials' <<<"$code")" = 1 ] && grep -qF "withCredentials([string(credentialsId: 'helm-bot-github-token', variable: 'GH_TOKEN')])" <<<"$code" \
    || fail_if "exactly one withCredentials, for helm-bot-github-token"
  pub=$(awk "/stage\\('Publish'\\)/{f=1} f" <<<"$code"); before=$(awk "/stage\\('Publish'\\)/{exit} {print}" <<<"$code")
  grep -qF 'withCredentials' <<<"$pub" && ! grep -qE 'withCredentials|GH_TOKEN' <<<"$before" || fail_if "the token may only appear in the Publish stage"
  grep -qF "ci/scripts/add-to-suite.sh publish" <<<"$(grep -A3 'withCredentials' <<<"$pub")" || fail_if "inside withCredentials only add-to-suite.sh publish may run"
  grep -qF "(withToken ? ' -e GH_TOKEN' : '')" "$J" && ! grep -qE 'GH_TOKEN=\$|\$GH_TOKEN|\$\{GH_TOKEN' <<<"$code" || fail_if "the token must go to docker by NAME only (-e GH_TOKEN), never its value"
  grep -qF "git -c safe.directory='*' diff --quiet HEAD -- ci/scripts/add-to-suite.sh" <<<"$pub" || fail_if "the job's script must be checked unchanged before the token is used"
  grep -qF "sh \"\${dockerRun(false)} env DRY_RUN=1 ci/scripts/add-to-suite.sh publish" <<<"$pub" || fail_if "PUBLISH off must be a dry run"
  grep -qF "if (sha && !(sha ==~ /[0-9a-f]{40}/)) { error(" "$J" && grep -qF "if (!(n ==~ /[1-9][0-9]*/))" "$J" || fail_if "PR_NUMBER / MERGE_SHA must be validated before the shell line"
  grep -qF "if (d == 'blocked') { currentBuild.result = 'FAILURE' }" "$J" || fail_if "BLOCKED must make the build red"
  # e2e support: MAIN_BRANCH / BASE_BRANCH, defaults = the real branches, BASE_BRANCH guarded
  grep -qF "string(name: 'MAIN_BRANCH', defaultValue: 'main'," "$J" && grep -qF "string(name: 'BASE_BRANCH', defaultValue: 'helm-automation'," "$J" \
    || fail_if "MAIN_BRANCH / BASE_BRANCH must default to main / helm-automation"
  grep -qF "if (!(base == 'helm-automation' || base ==~ /e2e-[A-Za-z0-9._-]+/)) { error(" "$J" || fail_if "BASE_BRANCH must be guarded: helm-automation or e2e-<name>"
  grep -qF 'if (!(mainBranch ==~ /[A-Za-z0-9][A-Za-z0-9._\/-]*/)) { error(' "$J" || fail_if "MAIN_BRANCH must be validated before the shell line"
  grep -qF '${upstream} +refs/heads/${mainBranch}:refs/add-to-suite/main"' "$J" || fail_if "main must be read from MAIN_BRANCH"
  grep -qF "env.ATS_BASE_REF = 'HEAD'" "$J" && grep -qF '+refs/heads/${base}:refs/add-to-suite/base"' "$J" && grep -qF "env.ATS_BASE_REF = 'refs/add-to-suite/base'" "$J" \
    || fail_if "helm-automation = the job's checkout; an e2e branch = fetched into refs/add-to-suite/base"
  grep -qF '" -e BASE_REF=${env.ATS_BASE_REF} -e BASE_BRANCH=${env.ATS_BASE_BRANCH}"' "$J" || fail_if "BASE_REF / BASE_BRANCH must reach the script"
}
t_jenkinsfile_hybrid() {
  local J="${RUN_JENKINSFILE:-$REPO/ci/jenkins/add-to-suite.Jenkinsfile}" prep post
  prep=$(awk "/stage\\('Prepare'\\)/{f=1} /stage\\('Check'\\)/{exit} f" "$J"); post=$(awk '/^  post \{/{f=1} /^}/{exit} f' "$J")
  grep -qF 'ci/scripts/add-to-suite.sh find ${n} > ci-results/merge-sha.txt' <<<"$prep" || fail_if "without MERGE_SHA the merge commit must be looked up (add-to-suite.sh find)"
  local a b c; a=$(grep -nF 'refs/add-to-suite/main"' <<<"$prep" | cut -d: -f1); b=$(grep -nF 'add-to-suite.sh find' <<<"$prep" | cut -d: -f1); c=$(grep -nF 'add-to-suite.sh prepare' <<<"$prep" | cut -d: -f1)
  [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] && [ "$a" -lt "$b" ] && [ "$b" -lt "$c" ] || fail_if "order must be: fetch main, find the merge, prepare"
  grep -qF "currentBuild.result = 'NOT_BUILT'" <<<"$(grep -A5 'if (frc == 3) {' <<<"$prep")" || fail_if "a PR that is not merged yet must end grey (NOT_BUILT), not red"
  grep -qF 'if (!(sha ==~ /[0-9a-f]{40}/)) { error("could not find' <<<"$prep" || fail_if "the commit that was found must be validated too"
  grep -qF "sh 'rm -rf ci-results/add-to-suite'" <<<"$prep" || fail_if "an earlier build's result must be removed first (else its Slack message is sent again)"
  grep -qF "PUBLISHING=\${params.PUBLISH ? 'yes' : 'no'} ci/scripts/add-to-suite.sh message \${env.ATS_PR} ci-results/add-to-suite-slack.json" <<<"$post" || fail_if "post must write the message (and say if it was a practice run)"
  grep -qF "if (fileExists('ci-results/add-to-suite-slack.json')) { sendSlack('ci-results/add-to-suite-slack.json') }" <<<"$post" || fail_if "no message file = nothing is sent"
  grep -qF 'if (env.ATS_PR && params.SLACK_NOTIFY != false) {' <<<"$post" || fail_if "SLACK_NOTIFY off or no PR number -> no message"
  ! grep -qF 'dockerRun(true)' <<<"$post" || fail_if "the token must never be in post"
}
t "[jenkinsfile] by hand with the PR number only: merge looked up, not merged = grey; Slack in post without the token" \
  "grep -n 'find\|NOT_BUILT\|message\|sendSlack' ci/jenkins/add-to-suite.Jenkinsfile" t_jenkinsfile_hybrid
t "[jenkinsfile] Helm-add-to-suite: PUBLISH off by default, one run at a time, token only in Publish by name, script checked first, inputs validated" \
  "grep -n 'PUBLISH\|withCredentials\|GH_TOKEN\|disableConcurrent' ci/jenkins/add-to-suite.Jenkinsfile" t_jenkinsfile

# =============================================================== real (no fakes for snapshots and checks)
t_real() {
  local m; m=$(pr_merge 70 realchange); qa_commit qa_real; workspace
  SNAP_CMD=""; CHK_CMD=""; XENV=("CHECK_STAGES=unit snapshots catalog"); run prepare 70 "$m"
  want_rc 0; want_text "snapshots updated (main's output changed): k8sosquery/"; want_no_qa
  run check 70; want_rc 0; want_decision automerge
  grep -q "^unit: PASS" "$O/checks.txt" && grep -q "^catalog: PASS" "$O/checks.txt" && grep -q "^snapshots: PASS" "$O/checks.txt" \
    || fail_if "real unit + snapshots + catalog must pass on the branch: $(cat "$O/checks.txt"; tail -20 "$O"/check-*.log)"
}
realchange() { sed -i 's/^# Create Uptycs Osquery daemonset$/# Create Uptycs Osquery daemonset (changed by PR 70)/' charts/k8sosquery/templates/daemonset.yaml; }
qa_real() {
  spec 70 k8sosquery.image; mkdir -p ci/generated/pr-70
  cat > ci/generated/pr-70/k8sosquery_test.yaml <<'EOF'
# REVIEWED 2026-12-19 by QA (test of add-to-suite)
suite: "k8sosquery | generated pr-70: label"
release: {name: k8sosquery}
tests:
  - it: "[gen pr-70] DaemonSet is part of Uptycs"
    templates: [templates/daemonset.yaml]
    release: {namespace: uptycs}
    asserts:
      - equal: {path: "metadata.labels[\"app.kubernetes.io/part-of\"]", value: "Uptycs"}
EOF
}
t "real: main changes the rendered output, QA's reviewed test runs -> snapshots really updated, real unit/snapshots/catalog pass, automerge" \
  "CHECK_STAGES='unit snapshots catalog', no SNAPSHOT_CMD/CHECK_CMD fakes" t_real

echo
echo "add-to-suite tests: $PASS passed, $FAILN failed"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
