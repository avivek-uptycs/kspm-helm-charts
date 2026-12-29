#!/usr/bin/env bash
# =============================================================================
# Tests of the page "Helm Regression Test Report": ci/scripts/regression-page.sh + test-report.sh (REPORT_KIND=regression).
# People outside the team read it, so: it says the same as Slack, a problem is never hidden or shown as passed, "not tested"
# is never called "failed", and the PR that broke a check is named with its link.
#
# Each test makes a fake night (result files as the scripts write them) and the REAL Slack message (regression-message.sh).
# Run (repo root, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/regression-page_test.sh
# One test: add a part of its name, e.g.  ... regression-page_test.sh "[broken]"
# =============================================================================
# shellcheck disable=SC2016  # $T is literal text in the page
set -uo pipefail
REPO=$(pwd); FILTER=${1:-}
[ -f ci/scripts/regression-page.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
PAGE=$(realpath "${RUN_PAGE:-ci/scripts/regression-page.sh}")          # broken copies: regression-page_breaks.sh
REPORT=$(realpath "${RUN_SCRIPT:-ci/scripts/test-report.sh}"); export TEST_REPORT_LIB=${TEST_REPORT_LIB:-$REPO/ci/scripts/lib}
PASS=0; FAILN=0; FAILED=(); TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT
# shellcheck source=ci/scripts/lib/parts.sh
. ci/scripts/lib/parts.sh
SHA=bb0a745fe2185f92c15e77fba69c8c17cb2f3df8; WEB=https://github.com/uptycslabs/kspm-helm-charts
CHECKS="lint unit snapshots schemas catalog coverage"
fail_if() { ERR+="  - $1"$'\n'; }

# ---------------------------------------------------------------- a fake night
tc()  { echo "<testcase classname=\"$1\" name=\"$2\"></testcase>"; }
tcf() { echo "<testcase classname=\"$1\" name=\"$2\"><failure message=\"$3\">${4:-$3}</failure></testcase>"; }
tcs() { echo "<testcase classname=\"$1\" name=\"$2\"><skipped message=\"$3\"/></testcase>"; }
xml() {   # xml <file under the results folder> <testcase> …
  local f=$D/$1; shift; mkdir -p "$(dirname "$f")"
  { echo '<testsuites><testsuite name="x"><properties><property name="kubernetes" value="1.30"/></properties>'; printf '%s\n' "$@"; echo '</testsuite></testsuites>'; } > "$f"
}
checkxml() {   # checkxml <check> [bad]: tonight's first run of a check
  local c=$1 k; [ "${2:-}" = bad ] && k=tcf || k=tc
  case $c in lint) set -- lint.kubequery values.yaml ;; unit) set -- "unit.kubequery.Basics" "one replica" ;; snapshots) set -- snapshots.kubequery gke ;;
    schemas) set -- schemas.k8s-1.33.0.kubequery gke ;; catalog) set -- catalog.check "all PRs listed" ;; coverage) set -- coverage.keys.kubequery replicas ;; esac
  xml "runs/bb0a745-$c-1/junit-$c.xml" "$($k "$1" "$2" "example reason")"
}
result() {   # result <check> <STATUS> [who] [detail]
  jq --arg c "$1" --arg s "$2" --arg w "${3:-}" --arg d "${4:-}" '(.checks[] | select(.check == $c)) |= (.status = $s | .who = $w | .detail = $d)' "$D/result.json" > "$D/x" && mv "$D/x" "$D/result.json"
}
upgrade() {   # upgrade <passed|red|yellow>
  local lines=() f=0 i=0 k; k=$(tc upgrade.kubequery-1.2.0 "healthy after upgrade")
  case $1 in red) f=1; k=$(tcf upgrade.kubequery-1.2.0 "healthy after upgrade" "example reason"); lines=("  FAIL  upgrade.kubequery-1.2.0 | healthy after upgrade: example reason") ;;
    yellow) i=1; k=$(tcs upgrade.kubequery-1.2.0 "healthy after upgrade" "INCOMPLETE: example reason"); lines=("  INCOMPLETE  upgrade.kubequery-1.2.0 | healthy after upgrade: example reason") ;; esac
  xml upgrade-matrix/junit-upgrade-matrix.xml "$(tc upgrade.kubequery-1.2.0 "install 1.2.0")" "$k"
  { echo "  kubequery: this build 1.3.5; from 1.2.0"; [ ${#lines[@]} = 0 ] || printf '%s\n' "${lines[@]}"; echo "-- $f failed, $i could not be checked, 0 warning(s) / known bug(s)"; } > "$D/upgrade-matrix/upgrade-matrix.txt"
}
cluster() {   # cluster <step> <passed|red|yellow>
  local x cl n f=0 i=0 k l=""
  case $1 in fresh-install) x=junit-fresh-install.xml; cl=fresh.k8s1-30-helm4; n="install kubequery" ;; features) x=junit-cluster-features.xml; cl=features.options; n="node selector" ;;
    pr-cases) x=junit-cluster-scenarios.xml; cl=scenarios; n="pr61-command own command -&gt; used by the container [spec positive 1]" ;; esac
  k=$(tc "$cl" "$n")
  case $2 in red) f=1; k=$(tcf "$cl" "$n" "example reason"); l="  FAIL  $cl | $n  >>  example reason" ;; yellow) i=1; k=$(tcs "$cl" "$n" "INCOMPLETE: example reason"); l="  INCOMPLETE  $cl | $n  >>  example reason" ;; esac
  xml "clusters/$1/$x" "$(tc "$cl" "preparation done")" "$k"
  { [ -z "$l" ] || echo "$l"; echo "-- 1 passed, $f failed, $i could not be checked, 0 noted, 0 skipped"; } > "$D/clusters/$1.txt"
}
night() {   # a night where all is good
  local c; mkdir -p "$D"
  jq -n --arg s $SHA '{main: $s, base: $s, suite: "0381cc7000000000000000000000000000000000", checks: [("lint","unit","snapshots","schemas","catalog","coverage") | {check: ., status: "PASS", who: "", detail: ""}]}' > "$D/result.json"
  printf 'Helm regression: GREEN\nmain bb0a745 (Merge pull request #64 from uptycslabs/add-side-car) · helm-automation 0381cc7 · suite up to date with main bb0a745\n' > "$D/summary.txt"
  for c in $CHECKS; do checkxml "$c"; done
  upgrade passed; for c in fresh-install features pr-cases; do cluster $c passed; done
  UM=passed; FR=passed; FE=passed; CA=passed; JOB=SUCCESS; RCMD=$REPORT; URL=http://jenkins/job/Helm-regression/7/
}
make_page() {   # the end of the job: message, then page
  local e=(OUT="ci-results/regression" JOB_RESULT="$JOB" UM_STATE="$UM" FRESH_STATE="$FR" FEATURES_STATE="$FE" CASES_STATE="$CA" MAIN_REPO="$WEB.git" BUILD_URL="$URL")
  (cd "$WS" && env "${e[@]}" "$REPO/ci/scripts/regression-message.sh") > /dev/null 2>&1; MSG0=$(jq -r .text "$D/slack.json")
  OUT=$(cd "$WS" && env "${e[@]}" PAGE_CMD="$RCMD" "$PAGE" 2>&1); RC=$?
  HTML=$(sed '/<style>/,/<\/style>/d' "$D/test-cases.html" 2>/dev/null); MT=$(jq -r .text "$D/slack.json" 2>/dev/null)
}
rc() { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
html()   { grep -qF -- "$1" <<<"$HTML" || fail_if "page must contain: $1 ($2)"; }
nohtml() { ! grep -qF -- "$1" <<<"$HTML" || fail_if "page must NOT contain: $1 ($2)"; }
js() { local v; v=$(jq -r "$1" "$D/test-cases.json" 2>/dev/null); [ "$v" = "$2" ] || fail_if "$3: $1 must be '$2', got '$v'"; }
panel() { sed -n "/<section class=\"panel\" id=\"$1\">/,/<\/section>/p" <<<"$HTML"; }
t() {
  local name=$1 fn=$2; [ -z "$FILTER" ] || [[ "$name" == *"$FILTER"* ]] || return 0
  mine || return 0
  ERR=""; OUT=""; RC=""; HTML=""; MT=""; WS=$(mktemp -d "$TMPROOT/XXXXXX"); D=$WS/ci-results/regression; night; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/regression-page_test.sh '$name'"; echo "  Output:"; tail -12 <<<"$OUT" | sed 's/^/    | /'; fi
}

# ---------------------------------------------------------------- a good night
# Expect: PASS, every test case once, main's commit (not our suite's) and the last merged PR with links, link in Slack.
g_good() { make_page; rc 0 "made"
  js .title "Company main, nightly regression  RESULT: PASS" "verdict" ; js .totals.all 14 "every test case once"; js .totals.pass 14 "all passed"
  html "Helm Regression Test Report" "heading"; html "<dt>Commit tested</dt><dd><a href=\"$WEB/commit/$SHA\"" "commit of company main, linked"; html "<a href=\"$WEB/pull/64\"" "last merged PR"
  html "helm-automation 0381cc7" "our suite"; html "Every test that ran passed." "result in words"; nohtml 'href="#look"' "nothing needs attention"
  [ "$MT" = "$MSG0"$'\n'"<${URL}artifact/ci-results/regression/test-cases.html|See all test cases>" ] || fail_if "Slack must get exactly the link line, got: ${MT#"$MSG0"}"; }
g_words() { make_page; local w
  for w in "AI test cases" "PR spec" "promise of this PR" "QA cluster" "report.txt" "this build)" "NO RESULT" "pr-prove.sh"; do nohtml "$w" "only for one PR's build"; done
  html "Merged PR Tests" "own name"; html "PR #61: own command → used by the container" "which PR promised it"; nohtml "[spec positive" "internal mark"
  html "PRs without a saved cluster test are covered by the chart checks only" "never says every PR is tested"
  [ "$(panel how | grep -oE '#g(2|3|4|5|6|7|10|11|12|13)"' | tr -dc '0-9\n' | paste -sd' ' -)" = "2 3 4 5 6 7 12 11 13 10" ] || fail_if "steps must be in the order of the night (upgrade, install, features, merged PRs)"; }
# Expect: the repeat commands first put main's charts in place; merged PRs: the nightly command.
g_repro() { make_page; html '$T ci/scripts/use-chart-branch.sh https://github.com/uptycslabs/kspm-helm-charts.git main' "main's charts first"
  js '[.rows[] | select(.gi == 10) | .repro | contains("refs/heads/main:refs/regression/main && ci/scripts/regression-clusters.sh pr-cases")] | all' true "merged PRs"; }
t "[good] PASS, every test once, company main's commit + last PR linked, link in Slack" g_good
t "[good] nothing that belongs to one PR's build; merged PRs named; steps in the night's order" g_words
t "[good] repeat commands use the charts of company main" g_repro

# ---------------------------------------------------------------- problems in a check
b_broken() { checkxml unit bad; result unit BROKEN "PR #99" "PR #99 (x) – main red"; JOB=FAILURE; make_page; rc 0 "made"
  js .title "Company main, nightly regression  RESULT: FAIL" "verdict"; js .totals.fail 1 "one failed"
  local p; for p in overview look; do grep -qF "Which change caused it</b><ul><li><b>Unit Tests</b> fails since <a href=\"$WEB/pull/99\"" <<<"$(panel $p)" || fail_if "tab $p must name PR #99 with its link"; done
  html "the developer of PR #99 and QA" "who acts"; html "before it, this check passed" "since when"; }
b_cannot() { rm -r "$D/runs/bb0a745-coverage-1"; result coverage BROKEN "PR #99" "x (red = the check cannot run at all, e.g. a chart no longer renders)"; JOB=FAILURE; make_page
  html "cannot run since" "same words as Slack"; html "before it, this check ran" "since when"; js .totals.fail 0 "no test failed"; js '[.rows[] | select(.gi == 7) | .status] | join(",")' REVIEW "coverage has a row"; }
b_behind() { xml runs/bb0a745-snapshots-1/junit-snapshots.xml "$(tcf snapshots.kubequery gke "output changed" "    - 512Mi
    + 768Mi")"; result snapshots BEHIND "PR #99"; JOB=UNSTABLE; make_page
  js .title "Company main, nightly regression  RESULT: NEEDS A LOOK" "verdict"; js .totals.fail 0 "not a failure"; js .totals.review 1 "to look at"
  html "is different since <a href=\"$WEB/pull/99\"" "PR named"; html "run Helm-add-to-suite for PR #99" "who acts"; html "QA adds that pull request to our test suite" "what to do with the change"; html '<span class="add">    + 768Mi</span>' "what changed"
  nohtml "by this branch" "there is no branch"; }
b_nopr() { checkxml unit bad; result unit BROKEN "commit abc1234 (no PR number)"; checkxml snapshots bad; result snapshots BEHIND "commit abc1234 (no PR number)"; JOB=FAILURE; make_page
  html "fails since commit abc1234 (no PR number)" "commit named"; html "the developer of that change and QA" "no empty PR number"; html "then update our suite" "no empty PR number"; nohtml "PR #<" "no empty PR number"; nohtml "PR # " "no empty PR number"; }
b_flaky() { checkxml unit bad; result unit FLAKY; JOB=UNSTABLE; make_page; js .totals.fail 0 "flaky is not failed"; js '.rows[] | select(.gi == 3) | .why' "failed once, passed when repeated on the same code. First message: example reason" "reason"
  html "Why, and what to do next" "heading without a PR"; nohtml "Which change caused it" "no change to name"; }
# The check stopped halfway: every test it wrote passed. Expect: never shown as passed.
b_partial() { result unit INFRA; JOB=FAILURE; make_page; js '[.rows[] | select(.gi == 3) | .status] | sort | join(",")' "PASS,REVIEW" "its own row"; html "Unit Tests: not finished, results may be only a part" "said"
  html "1 part has no complete result: Unit Tests. Do not read it as passed." "in the summary"; grep -F "What held up" <<<"$HTML" | grep -F "Unit Tests," > /dev/null && fail_if "must not be under 'What held up'"; }
# Repeats and older commits of the PR search must not add rows. n is a number: run 2 comes before run 12.
b_runs() { mv "$D/runs/bb0a745-unit-1" "$D/runs/bb0a745-unit-2"; xml runs/bb0a745-unit-12/junit-unit.xml "$(tcf unit.kubequery.Basics "one replica" repeat)"; xml runs/aaaaaaa-unit-1/junit-unit.xml "$(tcf unit.kubequery.Basics "one replica" older)"
  make_page; js .totals.all 14 "no test twice"; js .totals.fail 0 "only tonight's first run"; }
t "[broken] the PR is named with its link and who acts, on Overview and Needs attention" b_broken
t "[broken] a check that cannot run since a PR -> 'cannot run since', no test called failed" b_cannot
t "[behind] changed chart output -> needs a look, the change, the PR and Helm-add-to-suite" b_behind
t "[broken][edge] culprit without a PR number -> the commit, never 'PR #' with nothing" b_nopr
t "[flaky] failed once -> needs a look, not failed" b_flaky
t "[infra] a check that stopped halfway is not shown as passed" b_partial
t "[edge] repeated runs and older commits are not listed" b_runs

# ---------------------------------------------------------------- cluster tests
c_off() { rm -r "$D/clusters/features" "$D/clusters/features.txt"; FE=off; make_page; js .title "Company main, nightly regression  RESULT: PASS" "switched off is no problem"; js .totals.review 0 "nothing to look at"
  html "<b>Switched off for this run:</b> Feature Tests." "said on the Overview"; [ "$(grep -o '<span class="none">switched off</span>' <<<"$HTML" | wc -l)" = 2 ] || fail_if "Overview and How this run works must say 'switched off'"; }
c_stopped() { rm -r "$D/clusters/features"* "$D/clusters/pr-cases"* "$D/clusters/fresh-install.txt"; JOB=ABORTED; FR=started; FE=none; CA=none; make_page
  js .title "Company main, nightly regression  RESULT: INCOMPLETE" "verdict"; js .totals.fail 0 "nothing failed"; html "This build is incomplete." "banner"
  html "3 parts have no complete result: Merged PR Tests, Install Tests, Feature Tests." "which"; js '[.rows[] | select(.norun) | .why] | unique | join(" / ")' "this test did not run to its end / this test did not start" "why"; }
# fresh-install writes "no cluster" as a failure; a broken case file or image too. regression-clusters.sh calls that "not tested".
c_machine() { xml clusters/fresh-install/junit-fresh-install.xml "$(tcf fresh.k8s1-30-helm4 "cluster created" "docker down")" "$(tcf fresh.k8s1-30-helm4 "cluster health" "no answer")" "$(tcf fresh.k8s1-30-helm4 "images pre-loaded into the cluster (FRESH_PRELOAD_IMAGES=1)" "disk full")"
  xml clusters/pr-cases/junit-cluster-scenarios.xml "$(tcf scenarios "pr61-a x" "INVALID case file")" "$(tcf scenarios "pr62-b y" "image could not be downloaded: z")"
  echo "-- 0 passed, 0 failed, 2 could not be checked, 0 noted, 0 skipped" | tee "$D/clusters/pr-cases.txt" > "$D/clusters/fresh-install.txt"; upgrade yellow; UM=yellow; FR=yellow; CA=yellow; JOB=UNSTABLE; make_page
  js .totals.fail 0 "not the chart's fault"; js .totals.skip 0 "not tested is never only skipped"; js .totals.review 6 "to look at"; html "not tested: example reason" "said"; html "not tested (not a chart problem): docker down" "said"; }
c_known() { xml clusters/fresh-install/junit-fresh-install.xml "$(tc fresh.k8s1-30-helm4 "install kubequery")" "$(tcs fresh.k8s1-30-helm4 proxy "KNOWN BUG #16: x")"; xml runs/bb0a745-unit-1/junit-unit.xml "$(tcs unit.kubequery.KNOWN "[BUG] a" "SKIPPED '[BUG] a'")"
  make_page; js .totals.review 0 "known bugs and skipped unit tests need no look"; js .totals.skip 2 "skipped"; }
t "[off] a switched off test is visible, and no problem" c_off
t "[stopped] a run that was stopped -> INCOMPLETE, says which parts have no result" c_stopped
t "[yellow] machine or case file problem -> not tested, never failed" c_machine
t "[edge] known bugs and skipped unit tests stay skipped" c_known

# ---------------------------------------------------------------- page and Slack agree
# Every result a check can have and every end of a cluster step, one at a time.
one_outcome() {
  local a=$1 b=$2 gi w v g; WS=$TMPROOT/all-$a-$b; D=$WS/ci-results/regression; ERR=""; night
  case $a in
    lint) gi=2 ;; unit) gi=3 ;; snapshots) gi=4 ;; schemas) gi=5 ;; catalog) gi=6 ;; coverage) gi=7 ;; pr-cases) gi=10 ;; fresh-install) gi=11 ;; upgrade) gi=12 ;; features) gi=13 ;; esac
  case $b in FLAKY|BEHIND|yellow) JOB=UNSTABLE ;; off) ;; *) JOB=FAILURE ;; esac
  if [ $gi -lt 10 ]; then case $b in INFRA) ;; *) checkxml "$a" bad ;; esac; result "$a" "$b" "$(case $b in BROKEN|BEHIND) echo "PR #99" ;; esac)"
  else
    case $a in upgrade) UM=$b ;; fresh-install) FR=$b ;; features) FE=$b ;; pr-cases) CA=$b ;; esac
    case $b in red|yellow) if [ $a = upgrade ]; then upgrade "$b"; else cluster "$a" "$b"; fi ;;
      off|none) if [ $a = upgrade ]; then rm -r "$D/upgrade-matrix"; else rm -r "$D/clusters/$a"*; fi ;; *) rm -f "$D/clusters/$a.txt"; [ $a != upgrade ] || rm "$D/upgrade-matrix/upgrade-matrix.txt" ;; esac
  fi
  make_page
  case ${MSG0%%$'\n'*} in *"all good"*) w=PASS ;; *"needs a look"*) w="NEEDS A LOOK" ;; *"problem found"*) w=FAIL ;; *"did not finish"*) w=INCOMPLETE ;; *) w="?" ;; esac
  v=$(jq -r '.title | sub(".*RESULT: "; "")' "$D/test-cases.json"); g=$(jq -r --argjson g $gi '[.rows[] | select(.gi == $g)] | if . == [] then "none" elif any(.[]; .status == "FAIL") then "FAIL" elif any(.[]; .status == "REVIEW") then "LOOK" else "passed" end' "$D/test-cases.json")
  case $b in off) want=none ;; BROKEN|SUITE|INCOMPLETE|red) want=FAIL ;; *) want=LOOK ;; esac
  [ "$RC" = 0 ] && [ "$v" = "$w" ] && [ "$g" = "$want" ] && [ "$(jq --argjson g $gi '[.rows[] | select(.gi != $g and .status != "PASS")] | length' "$D/test-cases.json")" = 0 ] || echo "$a $b: Slack '$w', page '$v', tab '$g' (must be '$want'), exit $RC"
  rm -rf "$WS"
}
a_all() { local a b n=0 bad
  for a in $CHECKS; do for b in BROKEN BEHIND FLAKY SUITE INFRA INCOMPLETE; do n=$((n + 1)); while [ "$(jobs -rp | wc -l)" -ge 6 ]; do wait -n; done; one_outcome $a $b >> "$TMPROOT/all" & done; done
  for a in upgrade fresh-install features pr-cases; do for b in off none started error yellow red; do n=$((n + 1)); while [ "$(jobs -rp | wc -l)" -ge 6 ]; do wait -n; done; one_outcome $a $b >> "$TMPROOT/all" & done; done; wait
  bad=$(cat "$TMPROOT/all"); [ -z "$bad" ] || fail_if "these outcomes are shown wrong:"$'\n'"$bad"; [ $n = 60 ] || fail_if "60 outcomes expected, ran $n"; }
# Slack says all good, but a result file has a failed test. Expect: never PASS; Slack gets a note.
a_clash() { checkxml unit bad; make_page; js .title "Company main, nightly regression  RESULT: INCOMPLETE" "never PASS"; rc 0 "the run's result is not changed"; grep -qF "page of all test cases is incomplete" <<<"$MT" || fail_if "Slack must say the page is incomplete"; }
t "[all] 60 outcomes one at a time: page = Slack, the right tab marked, no other tab" a_all
t "[never] a failed test behind 'all good' -> INCOMPLETE, note in Slack" a_clash

# ---------------------------------------------------------------- the page itself has a problem
p_nothing() { rm -rf "${D:?}"/*; JOB=FAILURE; UM=none; FR=none; FE=none; CA=none; make_page; rc 0 "ok"; js .title "Company main, nightly regression  RESULT: INCOMPLETE" "verdict"; js .totals.review 10 "10 parts without a result"; html "not known: the run stopped too early" "no commit guessed"; html "All 10 problems" "all counted"; }
p_unreadable() { echo "<broken" > "$D/clusters/features/junit-cluster-features.xml"; make_page; rc 0 "ok"; grep -qF "See all test cases" <<<"$MT" || fail_if "link stays"; grep -qF "some results could not be read" <<<"$MT" || fail_if "Slack must say it"; }
p_crash() { printf '#!/bin/sh\necho half > ci-results/regression/test-cases.html\nexit 2\n' > "$WS/crash"; chmod +x "$WS/crash"; RCMD=$WS/crash; make_page; rc 0 "the message still goes out"
  [ "$MT" = "$MSG0"$'\n'"Note: the page of all test cases could not be made this time. The results above are not affected." ] || fail_if "Slack must keep its text + say there is no page"; [ ! -e "$D/test-cases.html" ] || fail_if "no half page may stay"; }
p_escape() { xml runs/bb0a745-unit-1/junit-unit.xml "$(tcf unit.kubequery.Basics "&lt;script&gt;x&lt;/script&gt;" "&lt;b&gt;y")"; result unit BROKEN "<img src=x>"; JOB=FAILURE; make_page; nohtml "<script>" "text is never markup"; nohtml "<img" "text is never markup"; }
p_local() { URL=""; make_page; rc 0 "ok"; [ "$MT" = "$MSG0" ] || fail_if "no BUILD_URL: no link"; html "Local run (no Jenkins build)" "said"; }
t "[page] nothing saved at all -> INCOMPLETE, 10 parts without a result" p_nothing
t "[page] a result file that cannot be read -> link + note in Slack" p_unreadable
t "[page] page cannot be made -> message kept + note, no half page" p_crash
t "[page][security] names and PR text are never markup" p_escape
t "[page][edge] without BUILD_URL -> page, no link" p_local

# ---------------------------------------------------------------- the pipeline
j_job() { local J=${RUN_JENKINSFILE:-$REPO/ci/jenkins/regression.Jenkinsfile} l
  l=$(grep -nE 'ci/scripts/regression-message\.sh'"'"'$|ci/scripts/regression-page\.sh'"'"'$|^        sendSlack\(msg\)' "$J" | sed -E 's/^[0-9]+: *//; s/.*(regression-(message|page)|sendSlack).*/\1/' | paste -sd' ' -)
  [ "$l" = "regression-message regression-page sendSlack" ] || fail_if "order must be message, page, send – got: $l"
  l=$(grep -E 'ci/scripts/regression-page\.sh'"'"'$' "$J"); for v in BUILD_URL UM_STATE FRESH_STATE FEATURES_STATE CASES_STATE MAIN_REPO; do grep -qF -- "-e $v " <<<"$l" || fail_if "the page needs -e $v"; done
  grep -qF -- "--network=none" <<<"$l" || fail_if "the page needs no network"
  awk '/^  post \{/{p=1} p' "$J" | grep -vE '^ *//' | sed '/archiveArtifacts/q' | grep -F "SLACK_NOTIFY" > /dev/null && fail_if "the page is made also when Slack is switched off (only sendSlack looks at SLACK_NOTIFY)"
  grep -B3 -F "ci/scripts/regression-page.sh'" "$J" | grep -F "try {" > /dev/null || fail_if "a page problem must not lose the Slack message (own try)"; }
t "[jenkinsfile] page after the message and before it is sent, own try, all states passed" j_job

echo; parts_line
echo "regression-page tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
