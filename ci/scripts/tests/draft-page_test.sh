#!/usr/bin/env bash
# =============================================================================
# Tests of the page "AI Test Review" (ci/scripts/draft-page.sh + lib/draft-page.jq). QA decides with it whether tests written by
# an AI are used, so: it never says more than the check proved, a problem is always visible, it says who does what next, and
# text of the AI or the PR is only ever text.
#
# Each test makes the result files of one checked draft (as ai-draft-check.sh and its tools write them) and reads the page.
# Run (repo root, seconds):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/draft-page_test.sh
# One test: add a part of its name, e.g.  ... draft-page_test.sh "[broken]"
# =============================================================================
set -uo pipefail
REPO=$(pwd); FILTER=${1:-}
[ -f ci/scripts/draft-page.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(realpath "${RUN_SCRIPT:-ci/scripts/draft-page.sh}"); export DRAFT_PAGE_LIB=${DRAFT_PAGE_LIB:-$REPO/ci/scripts/lib}   # broken copies: draft-page_breaks.sh
PASS=0; FAILN=0; FAILED=(); TMPROOT=$(mktemp -d); trap 'rm -rf "$TMPROOT"' EXIT; unset FORK_URL REPO_SLUG RESULTS_DIR BUILD_URL
H1=1111111111111111111111111111111111111111; H2=2222222222222222222222222222222222222222; SHA=abcdef0123456789abcdef0123456789abcdef01
fail_if() { ERR+="  - $1"$'\n'; }

# ---------------------------------------------------------------- one checked draft where all is good
edit() { jq "$2" "$D/$1" > "$D/x" && mv "$D/x" "$D/$1"; }      # edit <json file> <jq>
rec()  { jq --arg v "$1" --arg w "$2" '.verdict = $v | .why = $w' "$D/record.json" > "$D/x" && mv "$D/x" "$D/record.json"; }
good() {
  mkdir -p "$D"/{draft/tests,validate,cases,flaky}; echo 7 > "$O/drafts.txt"; echo '{"text": "the result"}' > "$O/slack.json"; echo "READY      PR #7     draft abcdef0  spec OK  => GREEN" > "$O/summary.txt"
  jq -n --arg s $SHA '{n: "7", want: "", sha: $s, verdict: "READY", why: "spec OK, validator PASS, cases OK, not flaky", warn: "", cluster: "none", cluster_text: "no cluster test"}' > "$D/record.json"
  printf 'pr: 7\njira: CON-1\ntitle: "Customer can switch X off"\ncharts: [kubequery]\nvalues_keys: {kubequery: [xOff]}\nexpected_behavior:\n  positive: ["xOff false -> X is there"]\n  negative: ["xOff true -> X is not there"]\n  edge: []\n' > "$D/draft/spec.yaml"
  printf 'pr: 7\npr_head: "%s"\nnotes: ["Please look at the pattern"]\n' $H1 > "$D/draft/ai-draft.yaml"
  printf 'suite: s\ntests:\n  - it: "[spec positive 1] X on -> X is there"\n  - it: "[spec negative 1] [baseline-same] X off -> no X"\n' > "$D/draft/tests/kubequery_test.yaml"
  printf '  PR:      #7 (refs/pull/7/head) @ %s  "t"\n  origin:  upstream (x)\n' $H1 > "$D/chart-under-test.txt"
  jq -n '{tests: [{file: "ci/generated/pr-7/kubequery_test.yaml", it: "[spec positive 1] X on -> X is there", status: "accepted", reason: null, baseline_same: false},
                  {file: "ci/generated/pr-7/kubequery_test.yaml", it: "[spec negative 1] [baseline-same] X off -> no X", status: "accepted", reason: null, baseline_same: true}],
    errors: [], mutations: [{file: "a.yaml", line: 3, change: "gone <- x", status: "KILLED"}], promises: [{kind: "positive", n: 1, covered: true}, {kind: "negative", n: 1, covered: true}],
    summary: {accepted: 2, accepted_baseline_same: 1, breaks: 4, breaks_caught: 4, promises: 2, promises_covered: 2, existing_weakened: 0, existing_active: {before: 442, after: 442}}}' > "$D/validate/report.json"
  jq -n '{cases: [{id: "c.xOff:true", key: "xOff", inputs: ["true"], slugs: ["true"], question: false, required: true, status: "covered", templates_needed: ["a.yaml"], templates_missing: [], covered_by: [{test: "t"}], skip_reason: null}], unknown_skips: []}' > "$D/cases/cases-report.json"
  jq -n '{keys: [{cases: [{id: "c.xOff:true", inputs: [{label: "true"}], changed_by_pr: [{profile: "p", templates: [{template: "c/templates/a.yaml", lines: ["+  x: off"]}]}], questions: []}]}]}' > "$D/cases/cases.json"
  jq -n '{runs_alone: 3, tests: [{file: "ci/generated/pr-7/kubequery_test.yaml", it: "[spec positive 1] X on -> X is there", status: "STABLE"}]}' > "$D/flaky/flaky-report.json"
  URL=http://j/job/a/18/
}
# situation <slug> <label> <status> <question true|false> <templates JSON> [<questions JSON>]: one more situation in the results
situation() {
  jq --arg s "$1" --arg l "$2" --arg st "$3" --argjson q "$4" '.cases += [{id: ("c.xOff:" + $s), key: "xOff", inputs: [$l], slugs: [$s], question: $q, required: true, status: $st, templates_needed: ["a.yaml"],
     templates_missing: ["a.yaml"], covered_by: [], skip_reason: (if $st == "skipped" then "same as false" else null end)}]' "$D/cases/cases-report.json" > "$D/x" && mv "$D/x" "$D/cases/cases-report.json"
  jq --arg s "$1" --argjson t "$5" --argjson qs "${6:-[]}" '.keys[0].cases += [{id: ("c.xOff:" + $s), inputs: [], changed_by_pr: [{profile: "p", templates: $t}], questions: $qs}]' "$D/cases/cases.json" > "$D/x" && mv "$D/x" "$D/cases/cases.json"
}
make_page() { OUT=$(cd "$WS" && env RESULTS_DIR=ci-results BUILD_URL="$URL" "$SCRIPT" 2>&1); RC=$?; HTML=$(sed '/<style>/,/<\/style>/d' "$D/review.html" 2>/dev/null); }
msg()  { jq -r .text "$O/slack.json" 2>/dev/null; }
says() { grep -qF -- "$1" <<<"$(msg)" || fail_if "Slack must say: $1 ($2), got: $(msg)"; }
quiet() { ! grep -qF -- "$1" <<<"$(msg)" || fail_if "Slack must NOT say: $1 ($2)"; }
# after every test: Slack gives the result with the words and the colour of the page, without any markup of the page
same_words() {
  local w c i; [ -n "$HTML" ] && [ -f "$O/slack.json" ] || return 0
  w=$(grep -oE '<p class="vd [a-z]+">[^<]*' <<<"$HTML"); c=${w#*vd }; c=${c%%\"*}; w=${w##*>}; case $c in pass) i=large_green_circle ;; review) i=large_yellow_circle ;; *) i=red_circle ;; esac
  says ":$i: *PR #7: ${w,}*" "same result as the page"; says "What to do now:*" "next step"
  ! grep -qE '</|<b>|<a |<code|&#39;|&quot;|<!|#[a-z]+"' <<<"$(msg)" || fail_if "Slack must not get markup: $(msg)"
}
rc()   { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
has()  { grep -qF -- "$1" <<<"$HTML" || fail_if "page must contain: $1 ($2)"; }
no()   { ! grep -qF -- "$1" <<<"$HTML" || fail_if "page must NOT contain: $1 ($2)"; }
word() { grep -qF "<p class=\"vd $1\">$2</p>" <<<"$HTML" || fail_if "the result in words must be '$2' ($1), got: $(grep -oE '<p class="vd [^<]*' <<<"$HTML")"; }
tabs() { local g; g=$(grep -oE '<nav>.*</nav>' <<<"$HTML" | grep -oE '#[a-z]+' | tr -d '#' | paste -sd' ' -); [ "$g" = "$1" ] || fail_if "tabs must be '$1', got '$g'"; }
links() { local i; for i in $(grep -oE 'href="#[a-z]+"' <<<"$HTML" | grep -oE '[a-z]+"$' | tr -d '"' | sort -u); do has "id=\"$i\"" "the link to tab $i must lead somewhere"; done; }
t() {
  local name=$1 fn=$2; [ -z "$FILTER" ] || [[ "$name" == *"$FILTER"* ]] || return 0
  ERR=""; OUT=""; RC=""; HTML=""; WS=$(mktemp -d "$TMPROOT/XXXXXX"); O=$WS/ci-results/ai-draft-check; D=$O/pr-7; good; "$fn"; links; same_words
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/draft-page_test.sh '$name'"; echo "  Output:"; tail -8 <<<"$OUT" | sed 's/^/    | /'; fi
}

# ---------------------------------------------------------------- every result of the check
v_ready() { make_page; rc 0 "made"; word pass "Ready to approve"; tabs "overview tests missing notes approve"
  has "All 2 new tests work, and nothing is missing." "in words"; has "2 of 2 promises have a working test." "promises"; has "All 2 pass with the PR. 1 fail without it, as they should. 1 passes both times on purpose" "tests check the PR"
  has "damaged the PR's changes on purpose 4 times. The tests noticed it 4 times." "breaks"; has "(442 before, 442 after)" "existing tests"; has "Each test ran 3 times alone" "steady"; has "approves the tests</a>" "what to do"
  has "Customer can switch X off" "what the PR changes"; has "CON-1" "Jira"; has "https://github.com/uptycslabs/kspm-helm-charts/pull/7" "PR link"; has "Build #18" "build"
  has "<b>Test: X on → X is there</b>" "test name without marks"; no "Test: [" "no internal marks in names"; has "Passes with the PR and also without it, on purpose" "test that must stay the same"; no "Nobody has to approve" "approval is wanted"; }
v_gaps() { situation empty '""' missing false '[{"template": "c/templates/a.yaml", "lines": ["+  x: empty", "-  x: old"]}, {"template": "c/templates/b.yaml", "lines": ["+  not looked at"]}]'; rec GAPS "spec OK, validator PASS, cases WITHOUT A TEST"; make_page
  rc 0 "made"; word review "Works, but not complete"; has "All 2 new tests work. But something is missing" "both sides"; has "1 situation has no test." "how many"; has "1 of 2 situations are covered." "count"; has "Empty value" "in words"; has "Add a test" "what to do"
  has "What the PR adds in this situation today:</b></p><pre>  x: empty</pre>" "what happens"; has "takes away in this situation today:</b></p><pre>  x: old</pre>" "what goes away"; no "not looked at" "only the part without a test"; has "How to approve" "can be approved"; }
v_broken() { edit validate/report.json '.tests[0] += {status: "rejected", reason: "fails on the PR code"} | .summary.accepted = 1 | .promises[0].covered = false | .summary.promises_covered = 1'; rec BROKEN "spec OK, validator FAIL"; make_page
  word fail "Do not use yet: something is wrong"; has "1 test is wrong." "how many"; has "1 promise has no working test." "promise"; has "Why: fails on the PR code" "reason at the test"; has '<span class="pill fail">Wrong</span>' "marked"; has "1 do, 1 do not." "row"
  has "corrects the tests on their own computer" "what to do"; has "Approve only after step 3" "warning"; has "<b>Do not change the AI's branch on GitHub:</b>" "the way that does not work"; }
v_flaky() { edit flaky/flaky-report.json '.tests[0] += {status: "FLAKY", reason: "same code, different answer"}'; rec BROKEN "FLAKY"; make_page; word fail "Do not use yet: something is wrong"; has "Sometimes passes, sometimes fails: same code, different answer" "in words"; has "1 of 1 did not." "row"; no "same answer every time" "never said"; }
v_spec() { echo "FAIL  spec: positive is empty" > "$D/spec.log"; rec BROKEN "spec REJECTED"; make_page; has "The list of promises is not usable.</b> The check says: FAIL  spec: positive is empty" "reason"; }
v_conflict() { rm -r "$D"/{validate,cases,flaky} "$D/chart-under-test.txt"; printf '  PR:      #7 (refs/pull/7/head) @ %s  "t"\nFAILED\n  It is 13 commit(s) behind main and conflicts with main in:\n    charts/a/Chart.yaml\n    charts/a/values.yaml\n  Developer: x\n' $H1 > "$D/chart-branch.log"; rec CONFLICT "PR #7 conflicts"; make_page
  rc 0 "made"; word review "Waiting for the developer"; tabs "overview tests notes approve"; has "13 changes behind; the conflict is in <code>charts/a/Chart.yaml</code>, <code>charts/a/values.yaml</code>)" "where"; has "DRAFT_PR=7" "how to go on"; has "Nobody has to approve anything now." "no approval"; has "Not tried yet." "tests not run"; no "Works</span>" "nothing is called working"; no "git push" "no approval commands"; }
v_rejected() { rm -r "$D"/{draft,validate,cases,flaky}; rec REJECTED "guard: adds ci/scripts/evil.sh"; make_page; word fail "Stopped by our safety rules"; tabs "overview approve"; has "No: guard: adds ci/scripts/evil.sh" "reason"; has "Delete the branch" "what to do"; has "start Helm-PR-watch with <code>AGENT_REFIRE=7</code>" "deleting alone gives no new draft"; no "It did not touch the charts" "never praised"; no "git push" "no approval commands"; no "compare/helm-automation" "no link to its files"; }
v_superseded() { rm -r "$D"/{draft,validate,cases,flaky}; rec SUPERSEDED "QA committed"; make_page; word pass "Not needed any more"; tabs "overview approve"; has "Nothing to do." "what to do"; no "git push" "no approval commands"; }
v_error() { rm -r "$D"/{validate,cases,flaky}; rec ERROR "could not fetch <x>"; make_page; word fail "Could not be checked"; has "We know nothing about these tests yet, good or bad." "never good or bad"; has "could not fetch &lt;x&gt;" "reason"; has "tries again by itself" "what to do"; no "git push" "no approval commands"; no "Works</span>" "nothing is called working"; }
t "[ready] all good -> ready to approve, every check with its numbers" v_ready
t "[gaps] a situation without a test -> named in words, with what the PR does there" v_gaps
v_partly() { situation empty '""' partly false '[{"template": "c/templates/a.yaml", "lines": ["+  x: empty"]}]'; rec GAPS "x"; make_page; has "Missing tests (1)" "counted"; has "but not at everything the PR changes in it" "said"; }
t "[gaps] a situation only partly tested -> counted as missing, said" v_partly
t "[broken] a wrong test -> marked with its reason, how to correct it, never on the AI's branch" v_broken
t "[broken] a test that is not steady -> said in words" v_flaky
t "[broken] promises that cannot be used -> the reason" v_spec
t "[conflict] PR does not fit main -> the developer, the files, no approval" v_conflict
t "[rejected] safety rules broken -> not shown as tests, no approval, delete the branch" v_rejected
t "[superseded] QA already added tests -> nothing to do" v_superseded
t "[error] could not check -> nothing is called good or bad" v_error

# ---------------------------------------------------------------- never more than was proved
n_odd() { edit validate/report.json '.tests[0].status = "rejected"'; make_page; rc 3 "does not fit"; word review "The results do not fit together"; has "Do not approve before somebody looked at it." "said"; no "Ready to approve" "never ready"; no "git push" "no approval commands"; }
n_empty() { rm "$D/validate/report.json"; make_page; rc 3 "no result behind READY"; word review "The results do not fit together"; }
n_nocases() { rm -r "$D/cases"; rec GAPS "spec OK, validator PASS, cases NOT CHECKED (the list took more than 900 s), not flaky"; make_page; has "We do not know if situations are missing." "said"; has "took more than 900 s" "reason"; has "<b>?</b><span>situations have no test" "not 0"; no "All 1 situations" "never complete"; }
n_nokeys() { rm -r "$D/cases"; rec READY "spec OK, validator PASS, no cases (the PR changes no values key), not flaky"; make_page; rc 0 "ok"; word pass "Ready to approve"; has "This PR changes no setting" "why there are none"; }
n_moved() { sed -i "s/$H1/$H2/" "$D/chart-under-test.txt"; make_page; has "No, the PR changed after the AI wrote them." "PR moved on"; no "the PR has not changed" "never said"; }
n_breaks() { edit validate/report.json '.summary.breaks_caught = 3 | .mutations += [{file: "a.yaml", line: 9, change: "gone <- y", status: "SURVIVED"}]'; rec GAPS "validator GAPS"; make_page; has "1 deliberate mistake was not noticed" "said"; has "a.yaml line 9: gone &lt;- y" "which"; has "Not all</span>" "row"; }
n_none() { printf 'suite: s\ntests: []\n' > "$D/draft/tests/kubequery_test.yaml"; edit validate/report.json '.tests = [] | .summary += {accepted: 0, accepted_baseline_same: 0, promises_covered: 0} | .promises |= map(.covered = false)'; edit flaky/flaky-report.json '.tests = []'; rec GAPS "validator GAPS"; make_page; has "No tests</span>" "not 'Yes'"; has "No test for this promise." "each promise"; no "All 0" "0 of 0 is not good"; }
n_skip() { situation text '"some-text"' skipped false '[]'; make_page; rc 0 "a reason is allowed"; word pass "Ready to approve"; has "Left out by the AI, with a reason" "visible"; has "same as false" "the reason"; }
t "[never] READY, but a test is wrong -> the results do not fit, no approval, exit 3" n_odd
t "[never] READY without any result -> does not fit" n_empty
t "[never] the situations could not be checked -> not known, never 0 missing" n_nocases
t "[edge] the PR changes no setting -> no situations, still ready" n_nokeys
t "[never] the PR changed after the AI wrote the tests -> said" n_moved
t "[never] a deliberate mistake that no test noticed -> which one" n_breaks
t "[never] a draft without tests -> not 'yes'" n_none
t "[edge] a situation left out with a reason -> shown with the reason" n_skip

# ---------------------------------------------------------------- details people act on
d_question() { situation false false covered false '[{"template": "c/templates/a.yaml", "lines": ["+  allow: patch", "+  # note", "+  same: 1"]}]'
  situation text-false '"false"' missing true '[{"template": "c/templates/a.yaml", "lines": ["+  same: 1"]}]' '[{"kind": "text-vs-typed", "question": "Text \"false\" renders differently from the real false (case c.xOff:false). Which one?"}]'; rec GAPS "x"; make_page
  has "Ask the developer" "marked"; has "treats this value differently with and without quotes" "the question"; has "Only the real value (without quotes) adds this too:</b></p><pre>  allow: patch</pre>" "the difference itself"; has "For 1 of them, ask the developer first" "in What to do now"; }
d_crash() { situation empty '""' missing true '[{"template": "RENDER-FAILED", "lines": ["+Error: nil"]}]'; edit cases/cases-report.json '.cases[1].templates_missing = ["*"]'; rec GAPS "x"; make_page; has "With this value the chart cannot be installed at all." "said"; has "Error: nil" "the error"; }
d_cluster() { mkdir -p "$D/draft/cluster" "$D/cluster"; printf 'id: pr7-x\nit: "pr7-x X runs [spec positive 1]"\n' > "$D/draft/cluster/x.yaml"; printf '  PROVED           pr7-x X runs  passes\n' > "$D/cluster/cluster-scenarios.txt"
  edit record.json '.cluster = "ok" | .cluster_text = "1 cluster test(s) PROVED"'; make_page; has "Yes, on a temporary cluster: 1 cluster test(s) PROVED." "row"; has "Test on a real cluster: pr7-x X runs" "listed"; has "ci/cluster-cases/pr-7" "approval commands include it"; }
d_clbad() { mkdir -p "$D/draft/cluster" "$D/cluster"; printf 'id: pr7-x\nit: "pr7-x X runs [spec positive 1]"\n' > "$D/draft/cluster/x.yaml"; printf '  FAILS ON PR      pr7-x X runs  no\n' > "$D/cluster/cluster-scenarios.txt"
  edit record.json '.cluster = "broken" | .cluster_text = "cluster test WRONG"'; rec BROKEN x; make_page; has "a wrong test, or a bug in the chart" "both possible"; has "Real cluster:</b> cluster test WRONG" "in the reasons"; }
d_rest() { printf '  - it: "no mark here"\n' >> "$D/draft/tests/kubequery_test.yaml"; make_page; has "Tests that belong to no promise" "own part"; has "Test: no mark here" "listed"; }
d_cmds() { make_page; local want; want=$("$REPO/ci/scripts/approved-tests.sh" commands 7); local got; got=$(grep -oE '<section class="panel" id="approve">' <<<"$HTML" > /dev/null; sed -n '/id="approve"/,$p' <<<"$HTML" | sed 's/<pre>/\n<pre>\n/g; s/<\/pre>/\n<\/pre>\n/g' | awk '/^<pre>$/{p=1;next} /^<\/pre>$/{p=0} p' | sed 's/&gt;/>/g; s/&lt;/</g; s/&quot;/"/g; s/&#39;/'"'"'/g; s/&amp;/\&/g')
  [ "$got" = "$want" ] || fail_if "the approval commands must be exactly those of the Slack message, got: $got"; }
d_text() { printf 'pr: 7\npr_head: "%s"\nnotes: ["<script>alert(1)</script>", "<img src=x>"]\n' $H1 > "$D/draft/ai-draft.yaml"; sed -i 's/Customer can/<b onclick=x>/' "$D/draft/spec.yaml"; edit validate/report.json '.tests[0] += {status: "rejected", reason: "<i>z"}'; rec BROKEN "<u>w"; make_page; has "&lt;script&gt;" "the text itself is shown"
  no "<script" "text is never markup"; no "<img" "text is never markup"; no "<b onclick" "text is never markup"; no "<i>z" "text is never markup"; no "<u>w" "text is never markup"; no 'style="' "Jenkins blocks it"; }
d_time() { make_page; local now; now=$(date -u -d "@$(($(date +%s) + 19800))" '+%H'); has ", $now:" "Indian time, also without time zone data in the image"; }
t "[details] text that only looks like false -> the question and the difference itself" d_question
t "[details] a value that breaks the installation -> said" d_crash
t "[cluster] a proved cluster test -> listed, and in the approval commands" d_cluster
t "[cluster] a cluster test that fails -> test or chart, both possible" d_clbad
t "[details] a test without a promise -> still shown" d_rest
t "[approve] the commands are exactly those of the Slack message" d_cmds
t "[security] text of the AI and the PR is never markup" d_text
t "[details] the time is Indian time" d_time

# ---------------------------------------------------------------- the script around it
s_link() { make_page; [ "$(msg | tail -3)" = "<${URL}artifact/ci-results/ai-draft-check/pr-7/review.html|See the AI's tests and what to do now>"$'\n\n'"<$URL|Build #18> of Helm-AI-draft-check" ] || fail_if "Slack must end with the links to page and build, got: $(msg)"; quiet "the result" "the check's technical text is replaced"
  cmp -s <(cat "$DRAFT_PAGE_LIB"/{test-report,draft-page}.css) "$D/review.css" || fail_if "the style must lie beside the page"; }
s_ready() { make_page; says "All 2 new tests work, and nothing is missing." "in words"; says "1. QA reads the new tests and the AI's notes." "first step"; says "2. QA approves the tests. The tests then run by themselves." "last step"; says "Another message in this channel asks for the approval." "how to approve"; quiet "Nobody has to approve" "approval is wanted"; quiet ":warning:" "nothing to warn of"; }
s_gaps() { v_gaps; says "• 1 situation has no test. See tab \"Missing tests\" on the page." "what is missing, where"; says "Another message in this channel" "how to approve"; }
s_broken() { v_broken; says "• 1 test is wrong." "what is wrong"; says "corrects the tests on their own computer" "next step"; says "AGENT_REFIRE=7" "the other way"; quiet "Another message" "Slack does not ask for this approval"; quiet "Nobody has to approve" "not said by the page either"; }
s_conflict() { v_conflict; says "1. The developer of PR #7 updates the PR" "who first"; says "\`charts/a/Chart.yaml\`" "where"; says "2. QA then starts Helm-AI-draft-check again with \`DRAFT_PR=7\`." "who next"; says "Nobody has to approve anything now." "no approval"; quiet "can be reviewed" "the old wrong sentence"; }
s_rejected() { v_rejected; says "The check says: guard: adds ci/scripts/evil.sh" "reason"; says "Nobody uses these tests." "next step"; quiet "not shown here" "a sentence about the page"; }
s_superseded() { v_superseded; says "*What to do now:* Nothing to do." "one step: no list"; }
s_error() { v_error; says "could not fetch &lt;x&gt;" "reason"; says "tries again by itself" "next step"; }
s_odd() { n_odd; says "Nobody approves before that." "stop"; quiet "Another message" "never invites to approve"; }
s_warn() { sed -i "s/$H1/$H2/" "$D/chart-under-test.txt"; edit record.json '.warn = "PR #7 moved on"'; make_page; says ":warning: The PR changed after the AI wrote these tests." "said"; quiet "moved on" "once, in plain words"; }
s_warn2() { edit record.json '.warn = "the branch moved while checking <x>"'; make_page; says ":warning: the branch moved while checking &lt;x&gt;" "never lost"; }
s_cluster() { d_cluster; says "Also tried on a real, temporary cluster: it works there." "said"; }
s_nocluster() { d_clbad; quiet "it works there" "never said of a failed cluster test"; }
s_foreign() { rm -r "$D"/{draft,validate,cases,flaky}; rec REJECTED "<!channel> <https://evil|click> $(printf 'long %.0s' {1..200})"; make_page; says "&lt;!channel&gt; &lt;https://evil|click&gt;" "only text"; says "…" "cut"; [ "$(msg | wc -c)" -lt 1300 ] || fail_if "a long reason must be cut"; }
s_many() { printf 'FAIL a\n' > "$D/spec.log"; edit validate/report.json '.tests[0].status = "rejected" | .promises[0].covered = false | .errors = ["e"] | .mutations[0].status = "SURVIVED"'; edit cases/cases-report.json '.unknown_skips = ["zz"]'; rec BROKEN x; make_page; [ "$(msg | grep -c '^• ')" = 5 ] || fail_if "4 problems + how many more, got: $(msg)"; says "• and 2 more, see the page" "none hidden"; }
s_local() { URL=""; make_page; rc 0 ok; has "Local run" "said"; quiet "|" "no BUILD_URL: no link"; }
s_noslack() { rm "$O/slack.json"; make_page; rc 0 "ok"; [ ! -e "$O/slack.json" ] || fail_if "no message from the check: none here"; }
s_nopage() { mkdir "$O/pr-8"; printf '8\n7\n' > "$O/drafts.txt"; printf 'ERROR      PR #8     draft 1234567  no <file>  => RED\nERROR      PR #88    other\n' >> "$O/summary.txt"; make_page; rc 1 "said"; says ":warning: *PR #8: the page could not be made.* The check wrote:" "never silent"; says "no &lt;file&gt;  =&gt; RED" "the result itself"; quiet "PR #88" "only its own line"; }
s_two() { cp -r "$D" "$O/pr-8"; printf '7\n8\n' > "$O/drafts.txt"; echo '{' > "$O/pr-8/record.json"; echo old > "$O/pr-8/review.html"; make_page; rc 1 "one is missing"; word pass "Ready to approve"; [ ! -e "$O/pr-8/review.html" ] || fail_if "no old or half page may stay"; ! grep -qF "pr-8" "$O/slack.json" || fail_if "no link to a page that does not exist"; }
s_nothing() { rm "$O/drafts.txt"; make_page; rc 2 "nothing was checked"; }
t "[slack] links to page and build; style beside the page" s_link
t "[slack] ready -> the page's words, the approval message is announced" s_ready
t "[slack] not complete -> what is missing" s_gaps
t "[slack] wrong tests -> what is wrong, how to go on, no approval announced" s_broken
t "[slack] conflict -> the developer first, nobody approves" s_conflict
t "[slack] rejected -> reason, nobody uses the tests" s_rejected
t "[slack] not needed any more -> nothing to do" s_superseded
t "[slack] could not be checked -> reason, tries again" s_error
t "[slack] results do not fit -> stop, never invites to approve" s_odd
t "[slack] the PR changed after the AI wrote the tests -> warned" s_warn
t "[slack] any other warning of the check -> kept" s_warn2
t "[slack] cluster test proved -> said" s_cluster
t "[slack] cluster test failed -> never 'works'" s_nocluster
t "[slack] text of others -> no link, no call of the channel, cut when long" s_foreign
t "[slack] many problems -> 4 + how many more" s_many
t "[slack] the check wrote no message -> none is made" s_noslack
t "[slack] a page that cannot be made -> the line of the check instead" s_nopage
t "[edge] without BUILD_URL -> page, no link" s_local
t "[edge] one of two drafts cannot be shown -> the other one is, no half page, no dead link, exit 1" s_two
t "[edge] nothing was checked -> exit 2" s_nothing

echo; echo "draft-page tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
