#!/usr/bin/env bash
# =============================================================================
# Tests of ci/scripts/regression-message.sh: the one Slack message of a Helm-regression run is read by the whole group, so it
# must be true, complete and in plain words – and never "all good" when anything is red, missing or contradicting.
#
# Run (repo root, seconds): docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> \
#   ci/scripts/tests/regression-message_test.sh [part of a test name]
# =============================================================================
set -uo pipefail
SCRIPT=${RUN_SCRIPT:-ci/scripts/regression-message.sh}; SCRIPT=$(realpath "$SCRIPT"); FILTER=${1:-}
TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT
PASS=0; FAILN=0; FAILED=(); SHA=bb0a745fe2185f92c15e77fba69c8c17cb2f3df8; WEB=https://github.com/uptycslabs/kspm-helm-charts
fail_if() { ERR+="  - $1"$'\n'; }
has() { grep -qF -- "$1" <<<"$MT" || fail_if "message should contain: $1"; }
hasnt() { ! grep -qF -- "$1" <<<"$MT" || fail_if "message must NOT contain: $1"; }
checks() {   # checks [<check>=<STATUS>[:who[:detail]] …]: result.json, every other check PASS
  local a c v
  jq -n --arg s "$SHA" '{main: $s, checks: [("lint","unit","snapshots","schemas","catalog","coverage") | {check: ., status: "PASS", who: "", detail: ""}]}' > "$D/result.json"
  for a in "$@"; do c=${a%%=*}; v=${a#*=}; IFS='|' read -r st who det <<<"$v"
    jq --arg c "$c" --arg s "$st" --arg w "${who:-}" --arg d "${det:-}" '(.checks[] | select(.check == $c)) += {status: $s, who: $w, detail: $d}' "$D/result.json" > "$D/x" && mv "$D/x" "$D/result.json"; done
}
report() {   # report <failed> <incomplete> <warnings> [line …]
  local f=$1 i=$2 w=$3; shift 3; mkdir -p "$D/upgrade-matrix"
  { echo "== Upgrade matrix (released versions from https://x, Kubernetes 1.30, Helm 4)"; echo "  k8sosquery: this build 1.6.0; from 1.5.0 1.4.4"
    echo "  kubequery: this build 1.3.5; from 1.3.5"; echo "  PASS        upgrade.k8sosquery-1.5.0 | install 1.5.0"; [ $# = 0 ] || printf '  %s\n' "$@"
    echo "-- $f failed, $i could not be checked, $w warning(s) / known bug(s)"; } > "$D/upgrade-matrix/upgrade-matrix.txt"
}
cl() {   # cl <step> <passed> <failed> <incomplete> <noted> [line …]   (SK=<skipped>, 0)
  local s=$1 p=$2 f=$3 i=$4 o=$5; shift 5; mkdir -p "$D/clusters"
  { echo "== $s on main bb0a745"; echo "  PASS        a | b"; [ $# = 0 ] || printf '  %s\n' "$@"
    echo "-- $p passed, $f failed, $i could not be checked, $o noted, ${SK:-0} skipped"; } > "$D/clusters/$s.txt"
}
clgood() { SK=8 cl fresh-install 40 0 0 6; cl features 35 0 0 4; cl pr-cases 2 0 0 0; }
msg() { OUT=$(env OUT="$D" JOB_RESULT="$1" UM_STATE="$2" FRESH_STATE="${FR-passed}" FEATURES_STATE="${FE-passed}" CASES_STATE="${CA-passed}" MAIN_REPO="${REPO-$WEB.git}" BUILD_URL=http://j/7/ "$SCRIPT" 2>&1); RC=$?
        [ "$RC" = 0 ] || fail_if "exit code $RC"; MT=$(jq -r .text "$D/slack.json" 2>/dev/null); [ -n "$MT" ] || fail_if "no message written"; }
t() {
  local name=$1 fn=$2; [ -z "$FILTER" ] || [[ "$name" == *"$FILTER"* ]] || return 0
  ERR=""; OUT=""; MT=""; unset REPO FR FE CA; D=$(mktemp -d "$TMPROOT/XXXXXX"); clgood; "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/regression-message_test.sh '$name'"; echo "  Message:"; sed 's/^/    | /' <<<"$MT"; tail -3 <<<"$OUT"; fi
}

a_good() { checks; report 0 0 0; msg SUCCESS passed; local want
  want=":large_green_circle: *Helm-regression: all good*
Tested: latest company main (<$WEB/commit/$SHA|bb0a745>) with our test suite

*Checks: 6 of 6 passed* (lint, unit, snapshots, schemas, catalog, coverage)

*Upgrade test: passed*
• k8sosquery: from 1.5.0, 1.4.4 to latest main
• kubequery: from 1.3.5 to latest main

*Tests on real temporary clusters*
• :large_green_circle: Fresh install on a new cluster: passed (40 checks, 6 known issue(s) / open question(s) noted, 8 skipped)
• :large_green_circle: Customer options: passed (35 checks, 4 known issue(s) / open question(s) noted)
• :large_green_circle: Promises of merged PRs: passed (2 checks)

Build: http://j/7/"; [ "$MT" = "$want" ] || fail_if "the whole text must be exactly:"$'\n'"$want"; }
t "[good] all good: the exact text" a_good
a_part() { checks; jq '.checks |= .[0:2]' "$D/result.json" > "$D/x"; mv "$D/x" "$D/result.json"; FR=off FE=off CA=off; msg SUCCESS off
  has "2 of 2 passed* (lint, unit)"; has "Upgrade test: switched off for this run"; has "Customer options: switched off for this run"; has "all good"; hasnt "Upgrade test: passed"; }
t "[good] by hand with two checks and no upgrade test: says exactly what ran" a_part
a_warn() { checks; report 0 0 2; msg SUCCESS passed; has "all good"; has "2 known issue(s) / warning(s) noted (not failures)"; }
t "[good] known issues in the upgrade test are mentioned" a_warn

a_broken() { checks "unit=BROKEN|PR #66"; report 0 0 0; msg FAILURE passed; has ":red_circle: *Helm-regression: problem found*"; has "5 of 6 passed* (lint, snapshots, schemas, catalog, coverage)"
  has "• :red_circle: *unit* (our test cases): fails since <$WEB/pull/66|PR #66>; before it, this check passed"; has "Next: the developer of <$WEB/pull/66|PR #66> and QA"; hasnt "all good"; hasnt "*lint*"; hasnt "does not match"; }
t "[red] a check broken by a PR: names the PR with a link, who acts, counts right" a_broken
a_cannot() { checks "coverage=BROKEN|PR #7|x (red = the check cannot run at all, e.g. a chart no longer renders)"; report 0 0 0; msg FAILURE passed; has "cannot run since"; hasnt "fails since"; }
t "[red] a PR made a check unable to run: says cannot run, not fails" a_cannot
a_ours() { checks "unit=SUITE" "schemas=INFRA" "lint=INCOMPLETE"; report 0 0 0; msg FAILURE passed; has "3 of 6 passed"; has "*unit* (our test cases): fails because of our own suite, not because of a new PR"
  has "*schemas* (YAML is valid for Kubernetes): could not be completed (tool or setup problem), so its result is unknown"; has "*lint* (chart is written correctly): fails, but the PR that caused it was not found"; hasnt "PR #"; }
t "[red] our suite / tool problem / culprit not found: no PR is blamed" a_ours
a_behind() { checks "snapshots=BEHIND|PR #64" "unit=FLAKY"; report 0 0 0; msg UNSTABLE passed; has ":large_yellow_circle: *Helm-regression: something needs a look*"
  has "different since <$WEB/pull/64|PR #64>, which is not in our test suite yet"; has "run Helm-add-to-suite with PR_NUMBER = 64 and PUBLISH ticked"; has "failed once, passed when repeated on the same code"; hasnt ":red_circle:"; }
t "[yellow] suite behind a PR and a flaky test: yellow, tells QA what to run" a_behind
a_nopr() { checks "catalog=BEHIND|commit abc1234 (no PR number)"; report 0 0 0; msg UNSTABLE passed; has "different since commit abc1234 (no PR number)"; hasnt "PR_NUMBER"; hasnt "pull/"; }
t "[yellow] a commit without a PR: no invented PR number or link" a_nopr

a_um() { checks; report 2 1 0 "INCOMPLETE  upgrade.kubequery-1.1.6 | install 1.1.6: image check: cannot pull" "FAIL        upgrade.k8sosquery-1.4.4 | healthy after upgrade: pod x" "FAIL        upgrade.k8sosquery-1.4.4 | rollback to 1.4.4: helm: no"
  msg FAILURE red; has "problem found"; has "6 of 6 passed"; has "*Upgrade test: 2 failed, 1 not tested*"; has "k8sosquery from 1.4.4: pods not healthy after the upgrade"
  has "k8sosquery from 1.4.4: going back to the old version failed"; has "kubequery from 1.1.6: not tested (at: install 1.1.6) – image check: cannot pull"; hasnt "INCOMPLETE"; hasnt "Upgrade test: passed"; hasnt "does not match"; }
t "[red] upgrade failures: chart, old version and what failed in plain words" a_um
a_umy() { checks; report 0 1 0 "INCOMPLETE  upgrade.kubequery-1.1.6 | install 1.1.6: x"; msg UNSTABLE yellow; has "something needs a look"; has "no failure, but 1 could not be tested"; hasnt "all good"; }
t "[yellow] upgrade test with a gap: not called passed" a_umy
a_many() { local n l=(); for n in 1 2 3 4 5 6 7 8; do l+=("FAIL        upgrade.k8sosquery-1.$n.0 | healthy after upgrade: $(printf 'x%.0s' {1..900})"); done
  checks "lint=BROKEN|PR #1" "unit=BROKEN|PR #2" "snapshots=BEHIND|PR #3" "schemas=BROKEN|PR #4" "catalog=BEHIND|PR #5" "coverage=BROKEN|PR #6"; report 8 0 0 "${l[@]}"
  l=(); for n in 1 2 3 4 5; do l+=("FAIL        x | $(printf 'n%.0s' {1..400})  >>  $(printf 'y%.0s' {1..900})"); done; FR=red FE=red CA=red; for n in fresh-install features pr-cases; do cl "$n" 1 5 0 0 "${l[@]}"; done; msg FAILURE red
  has "0 of 6 passed*"; has "… and 2 more in the build"; [ "$(grep -c "pods not healthy" <<<"$MT")" = 6 ] || fail_if "exactly 6 upgrade lines expected"; [ "${#MT}" -le 4000 ] || fail_if "too long for one Slack message: ${#MT}"; }
t "[red] everything red: at most 6 upgrade lines, the rest is counted, fits in one message" a_many

a_cl_red() { checks; report 0 0 0; FR=red CA=red
  cl fresh-install 30 5 1 0 "INCOMPLETE  fresh.k8s1-30-helm3 | cluster created  >>  agent problem" "FAIL        fresh.k8s1-30-helm4 | behaviour: tags reach the node  >>  helm: no" "FAIL        f | two  >>  x" "FAIL        f | three  >>  x" "FAIL        f | four  >>  x" "FAIL        f | five  >>  x"
  cl pr-cases 1 1 0 0 "FAIL        scenarios | pr62-list-values group nodeSelector [large, xlarge] -> pods on both  >>  FAILS ON PR: the PR's code does not do what the scenario expects"
  msg FAILURE passed; has ":red_circle: *Helm-regression: problem found*"; has "• :red_circle: Fresh install on a new cluster: 5 failed, 1 not tested"; has "◦ failed: behaviour: tags reach the node – helm: no"; has "… and 4 more in the build"
  has "• :large_green_circle: Customer options: passed"; has "failed: what PR #62 promised: group nodeSelector [large, xlarge] -&gt; pods on both – the PR's code does not do"; has "QA: find the cause"; hasnt "all good"; hasnt "does not match"; }
t "[cluster][red] failing cluster tests: which test, which check, which PR's promise; at most 2 lines each" a_cl_red
a_cl_yellow() { checks; report 0 0 0; FE=yellow; cl features 0 0 1 0 "INCOMPLETE  features.setup | images allowed  >>  INCOMPLETE: nothing was installed: <!channel>"
  msg UNSTABLE passed; has "something needs a look"; has "Helm-automation team: see in the build log why"; hasnt "QA: find"; has "• :large_yellow_circle: Customer options: no failure, but 1 could not be tested"; has "not tested: images allowed – INCOMPLETE: nothing was installed: &lt;!channel&gt;"; hasnt "all good"; hasnt "<!channel>"; }
t "[cluster][yellow] a cluster test with a gap: yellow, not called passed, text escaped" a_cl_yellow
a_cl_skip() { checks; report 0 0 0; FR=red FE=yellow
  SK=3 cl fresh-install 30 1 0 0 "FAIL        f | one  >>  x"; SK=4 cl features 9 0 1 0 "INCOMPLETE  f | two  >>  y"; SK=5 cl pr-cases 2 0 0 0; msg FAILURE passed
  has "Fresh install on a new cluster: 1 failed, 3 skipped"; has "Customer options: no failure, but 1 could not be tested, 4 skipped"; has "Promises of merged PRs: passed (2 checks, 5 skipped)"
  unset FR FE; clgood; sed -i 's/, 0 skipped$//' "$D/clusters/features.txt"; msg SUCCESS passed; hasnt "all good"; hasnt "Customer options: passed"; }
t "[cluster][skipped] skipped checks are counted on every line; a report that does not say how many is not trusted" a_cl_skip
a_cl_never() { local v s; checks; report 0 0 0
  for v in FR FE CA; do for s in none started error red yellow ""; do unset FR FE CA; printf -v "$v" %s "$s"; msg SUCCESS passed; hasnt "all good"; has ":red_circle: *Helm-regression:"; done; done
  unset FR FE CA; FR=none; msg FAILURE passed; has "did not finish"; has "Fresh install on a new cluster: not started"; FR=started; msg ABORTED passed; has "no result – the run was stopped"; unset FR
  cl features 35 1 0 0 "FAIL        a | b: c"; msg SUCCESS passed; hasnt "all good"; hasnt "Customer options: passed"; cl features 0 0 0 4; msg SUCCESS passed; hasnt "all good"
  rm "$D/clusters/features.txt"; msg SUCCESS passed; hasnt "all good"; hasnt "Customer options: passed"; }
t "[cluster][never] a cluster test not started, cut off, without a report or contradicting it: never 'all good'" a_cl_never

a_crash() { FR=none FE=none CA=none; msg FAILURE none; has ":red_circle: *Helm-regression: the run did not finish*"; has "*Checks: no result* – it could not run to the end"; has "Upgrade test: not started"; hasnt "Tested:"; hasnt "passed"
  unset FR FE CA; checks; msg FAILURE error; has "did not finish"; has "6 of 6 passed"; has "*Upgrade test: no result* – it could not run to the end"
  report 0 0 0; msg ABORTED started; has "did not finish"; has "the run was stopped (by a person or the time limit)"; hasnt "Upgrade test: passed"; }
t "[stop] checks or upgrade test did not finish / were stopped: says so, never silent" a_crash
a_never() { local s; checks; report 0 0 0
  for s in "FAILURE passed" "UNSTABLE passed" "ABORTED passed" " passed" "SUCCESS none" "SUCCESS error" "SUCCESS red" "SUCCESS yellow" "SUCCESS started"; do msg "${s% *}" "${s##* }"; hasnt "all good"; done
  msg FAILURE passed; has "The build ended FAILURE, which does not match the results above"
  report 1 0 0 "FAIL        upgrade.a-1.0.0 | healthy after upgrade: x"; msg SUCCESS passed; hasnt "all good"; hasnt "Upgrade test: passed"
  rm "$D/upgrade-matrix/upgrade-matrix.txt"; msg SUCCESS passed; hasnt "all good"; report 0 0 0
  sed -i '/this build/d' "$D/upgrade-matrix/upgrade-matrix.txt"; msg SUCCESS passed; hasnt "all good"; report 0 0 0
  for s in '{}' 'not json' '{"main":"abcdef1","checks":[]}' '{"main":"abcdef1","checks":[{"check":"unit","status":"NEW"}]}'; do echo "$s" > "$D/result.json"; msg SUCCESS passed; hasnt "all good"; has "no result"; done; }
t "[never] anything red, missing, unknown or contradicting: never 'all good'" a_never
a_safe() { checks "unit=BROKEN|<!channel> & x"; report 1 0 0 "FAIL        upgrade.a-1.0.0 | <http://evil|ok>: x"; REPO='https://evil.example/a/b'; msg FAILURE red
  hasnt "<!channel>"; has "&lt;!channel&gt; &amp; x"; hasnt "<http://evil"; hasnt "evil.example"; has "(bb0a745)"; }
t "[safe] text from files cannot call @channel or hide a link; links only to GitHub" a_safe
a_old() { checks; report 0 0 0; msg SUCCESS passed; mkdir "$D/keep"; checks "unit=BROKEN|PR #2"; msg FAILURE passed; hasnt "all good"
  if [ "$(id -u)" != 0 ]; then chmod 555 "$D"; OUT=$(env OUT="$D" JOB_RESULT=SUCCESS UM_STATE=passed "$SCRIPT" 2>&1); [ $? = 2 ] || fail_if "not writable: exit 2 expected"; chmod 755 "$D"; fi; }
t "[old] an older message is replaced; a folder that cannot be written = exit 2" a_old

echo; echo "regression-message tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
