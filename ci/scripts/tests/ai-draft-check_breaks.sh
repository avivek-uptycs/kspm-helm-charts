#!/usr/bin/env bash
# =============================================================================
# Proves the ai-draft-check tests can FAIL: breaks ci/scripts/ai-draft-check.sh (and the job
# ci/jenkins/ai-draft-check.Jenkinsfile) on purpose, one break at a time, in a copy – the real files are never touched –
# and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, in the CI tool image, ~5 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/ai-draft-check_breaks.sh ["part of a break name"]
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/ai-draft-check.sh; TESTS=ci/scripts/tests/ai-draft-check_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
ONLY=${1:-}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()
# PART / PARTS: run only every PARTS-th break, e.g. PARTS=4 PART=0..3 in four containers at the same time (default: all)
PART=${PART:-0}; PARTS=${PARTS:-1}; K=0
mine() { K=$((K + 1)); [ $((K % PARTS)) = "$PART" ]; }

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
brk() {
  mine || return
  [ -n "$ONLY" ] && [[ "$1" != *"$ONLY"* ]] && return
  # shellcheck disable=SC2155  # basename cannot fail
  local what=$1 filter=$2 copy="$TMP/$(basename "$SCRIPT")"
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"
  chmod +x "$copy"
  env "$VAR=$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 300 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- verdicts
brk "spec rejected counted as READY"          "spec rejected"     'elif [ "$rc_spec" = 1 ] || [ "$rc_val" = 1 ]; then VERDICT=BROKEN' 'elif [ "$rc_val" = 1 ]; then VERDICT=BROKEN'
brk "validator FAIL counted as READY"         "validator rejects" 'elif [ "$rc_spec" = 1 ] || [ "$rc_val" = 1 ]; then VERDICT=BROKEN' 'elif [ "$rc_spec" = 1 ]; then VERDICT=BROKEN'
brk "gaps counted as READY"                   "[gaps]"            'elif [ "$rc_spec" = 3 ] || [ "$rc_val" = 3 ]; then VERDICT=GAPS' 'elif false; then VERDICT=GAPS'
brk "unknown tool exit counted as a verdict"  "unknown exit"      'if [[ "$rc_spec" != [013] ]] || [[ "$rc_val" != [013] ]]; then VERDICT=ERROR' 'if [[ "$rc_val" != [013] ]]; then VERDICT=ERROR'
brk "validator skipped after a bad spec"      "spec rejected"     '"$PROVE" validate ) > "$d/validate.log" 2>&1; rc_val=$?' 'true ) > "$d/validate.log" 2>&1; rc_val=0'
brk "conflict treated as error"               "[conflict]"        '1) VERDICT=CONFLICT; WHY=' '1) WHY='
brk "chart-branch failure ignored"            "Chart branch fails" '    *) WHY="Chart branch could not run' '    *) true || WHY="Chart branch could not run'
brk "GAPS exit code 0 (green)"                "[gaps]"            'rc_of() { case $1 in 4) echo 2 ;; 3) echo 1 ;; 2) echo 3 ;;' 'rc_of() { case $1 in 4) echo 2 ;; 3) echo 1 ;; 2) echo 0 ;;'
brk "BROKEN exit code 3 (yellow)"             "spec rejected"     'rc_of() { case $1 in 4) echo 2 ;; 3) echo 1 ;;' 'rc_of() { case $1 in 4) echo 2 ;; 3) echo 3 ;;'
brk "ERROR exit code 1 instead of 2"          "Chart branch fails" 'rc_of() { case $1 in 4) echo 2 ;;' 'rc_of() { case $1 in 4) echo 1 ;;'
# ---- cases + flaky (step 3c)
brk "case without a test counted as READY"    "a case has no test" 'elif [ "$CASES_ST" != ok ]; then VERDICT=GAPS' 'elif false; then VERDICT=GAPS'
brk "missing cases not named"                 "a case has no test" 'select(.status == "missing" or .status == "partly")' 'select(false)'
brk "wrong skip only GAPS"                    "made-up case"      '1) CASES_ST=broken; CASES_TXT=' '1) CASES_TXT='
brk "flaky test counted as READY"             "[flaky] a test"    '1) FLAKY_ST=broken; FLAKY_TXT=' '1) FLAKY_TXT='
brk "always red test counted as READY"        "[flaky] a test"    '3) FLAKY_ST=broken; FLAKY_TXT=' '3) FLAKY_TXT='
brk "flaky check failure ignored"             "flaky check cannot" 'elif [ "$FLAKY_ST" != ok ]; then VERDICT=ERROR' 'elif false; then VERDICT=ERROR'
brk "flaky check failure hides a rejected test" "flaky check cannot" 'if [ "$CASES_ST" = broken ] || [ "$FLAKY_ST" = broken ]; then VERDICT=BROKEN' 'if [ "$FLAKY_ST" = error ]; then VERDICT=ERROR; elif [ "$CASES_ST" = broken ] || [ "$FLAKY_ST" = broken ]; then VERDICT=BROKEN'
brk "unstable case list trusted"              "NOT CHECKED"       '    3) CASES_TXT="cases NOT CHECKED (the chart' '    3) CASES_ST=ok; CASES_TXT="cases NOT CHECKED (the chart'
brk "slow case list counted as ok"            "NOT CHECKED"       '    124|143) CASES_TXT=' '    124|143) CASES_ST=ok; CASES_TXT='
brk "no time limit for the case list"         "NOT CHECKED"       'timeout "$CASES_TIMEOUT" "$FIND_TOOL"' '"$FIND_TOOL"'
brk "missing validator report trusted"        "NOT CHECKED"       '[ -f "$rep" ] || {' '[ -f "$rep" ] || CASES_ST=ok; [ -f "$rep" ] || {'
brk "case check error counted as ok"          "NOT CHECKED"       '    *) CASES_TXT="cases NOT CHECKED (check-cases.sh' '    *) CASES_ST=ok; CASES_TXT="cases NOT CHECKED (check-cases.sh'
brk "PR without values keys blocked"          "no values key"     '4) CASES_ST=ok; CASES_TXT=' '4) CASES_TXT='
brk "draft without tests: cases not listed"   "without any test"  'if [ $# = 0 ]; then rep=' 'if false; then rep='
brk "main and PR swapped"                     "makes its OWN"     '"$FIND_TOOL" "$b" "$WT"' '"$FIND_TOOL" "$WT" "$b"'
brk "case report not kept for QA"             "makes its OWN"     'CASES_OUT=$o "$CASES_TOOL"' 'CASES_OUT=/tmp "$CASES_TOOL"'
brk "checks go on without a validator result" "several problems"  'then VERDICT=ERROR; return; fi' 'then VERDICT=ERROR; fi'
# ---- safety: whose code, which files
brk "the draft's own guard is used"           "replaces the guard" '( cd "$WT" && BASE_REF=$parent "$GUARD" "$n" )' '( cd "$WT" && BASE_REF=$parent ci/scripts/ai-draft-guard.sh "$n" )'
brk "guard REJECTED ignored"                  "adds a script"     '    1) VERDICT=REJECTED; WHY="guard:' '    1) ;; 9) VERDICT=REJECTED; WHY="guard:'
brk "guard error ignored"                     "guard cannot"      '    *) WHY="the guard could not check' '    *) ;; 9) WHY="the guard could not check'
brk "parent-in-history check skipped"         "not in helm-automation" 'if ! g merge-base --is-ancestor "$parent" "$SUITE" 2>/dev/null; then' 'if false; then'
brk "guard base = current helm-automation"    "OLDER helm"        'BASE_REF=$parent "$GUARD"' 'BASE_REF=$SUITE "$GUARD"'
brk "checked on the draft's own tree"       "OLDER helm"   'g -C "$WT" checkout -q --detach "$SUITE" >> "$d/worktree.log" 2>&1 ||' 'true ||'
brk "draft files not copied"                  "[ready]"           '    g show "$DSHA:$f" > "$WT/$f" ||' '    true ||'
brk "superseded check skipped"                "already committed ci/specs" 'if g cat-file -e "$SUITE:ci/specs/pr-$n.yaml" 2>/dev/null ||' 'if false ||'
brk "superseded ignores ci/generated"         "committed ci/generated" ' || [ -n "$(g ls-tree -r --name-only "$SUITE" "ci/generated/pr-$n/" 2>/dev/null)" ]; then' '; then'
brk "work copy as a git worktree (real scripts refuse it)" "[ready]" 'g clone -q --shared --no-checkout "$REPO" "$WT"' 'g worktree add -q --detach "$WT" "$DSHA"'
# ---- memory, cleanup, warnings, plain words
brk "ERROR remembered (never retried)"        "NOT remembered"    'if [ "$VERDICT" != ERROR ] && [ -n "$DSHA" ]; then locked' 'if [ -n "$DSHA" ]; then locked'
brk "checked drafts not remembered"           "[auto]"            'then locked remember "$n" "$DSHA" "$VERDICT"' 'then locked remember "x" "$DSHA" "$VERDICT"'
brk "due / auto ignore the memory"            "[due]"            '    if known "$mem" "$n" "$sha" || known "$STATE" "$n" "$sha"; then continue; fi' '    :'
brk "watcher starts a checked draft again"    "next morning"      ' || known "$STATE" "$n" "$sha"; then continue; fi' '; then continue; fi'
brk "a draft taken by two runs"               "[new]"             'take() { ! known "$STATE" "$1" "$2" || exit 1;' 'take() {'
brk "a dead run blocks its draft for ever"    "died"              ' && !($3 == "CHECKING" && now - $4 > max)' ''
brk "ERROR keeps the draft taken"             "free again"        '  elif [ -n "$DSHA" ] && [ "$CMD" != finish ]; then locked remember "$n" "$DSHA" || exit 2; fi' '  fi'
brk "BROKEN asks for approval"                "[approval]"        '  case $VERDICT in READY|GAPS) echo' '  case $VERDICT in READY|GAPS|BROKEN) echo'
brk "unlistable fork read as NONE"            "never NONE"        '"refs/heads/claude/ai-tests-pr-$1" 2>/dev/null) || die' '"refs/heads/claude/ai-tests-pr-$1" 2>/dev/null) || true || die'
brk "MAX_DRAFTS ignored"                      "MAX_DRAFTS=2"      'if [ "${#DUE[@]}" -ge "$MAX_DRAFTS" ]; then' 'if false; then'
brk "PRs sorted as text"                      "as numbers"        'sort -t- -k4,4n <<<"$heads"' 'sort -t- -k4,4 <<<"$heads"'
brk "no cleanup after a draft"                "adds a script"     '    check_one "$n" "$want"; cleanup "$n"' '    check_one "$n" "$want"'
brk "PR-moved warning lost"                   "moved on since"    '[ "$checked" != "$pr_head" ]; then' '[ "$checked" = x ]; then'
brk "branch-moved warning lost"               "branch is now"     '[ "$want" = "$DSHA" ] || WARN=' '[ -n "$DSHA" ] || WARN='
brk "mark writes twice"                       "[due]"             '  grep -q "^$1 $2\( \|$\)" "$STARTED" 2>/dev/null || echo' '  echo'
brk "no plain next step on a line"            "[plain]"           '  line+="  => $(meaning "$VERDICT" "$n")"' '  true'
brk "RED summary says GREEN"                  "[plain]"           '    4|3) overall="RED –' '    9) overall="RED –'
brk "no review link"                         "[link]"   '    [ -z "$FORK_WEB" ] || line+="  review:' '    true || line+="  review:'
brk "review link on ERROR / REJECTED"        "[link]"   '  case $VERDICT in READY|GAPS|BROKEN|CONFLICT)' '  case $VERDICT in *)'
brk "review link for any fork URL"           "[link]"   'FORK_WEB=""; [[ "$FORK_URL" =~' 'FORK_WEB="https://github.com/x/y"; [[ "$FORK_URL" =~'
brk "review link keeps .git"                 "[link]"   'FORK_WEB="https://github.com/${BASH_REMATCH[1]%.git}"' 'FORK_WEB="https://github.com/${BASH_REMATCH[1]}"'
brk "no Slack message"                        "[slack]"           "  jq -n --arg t \"\${text:0:3000}\" '{text: \$t}' > \"\$OUT/slack.json\"" "  true"

brk "log shows an error when no draft asks for approval" "[approval]" '[ ! -f "$OUT/approval.txt" ] || [' '['

# ---- cluster tests of a draft
brk "cluster test not run yet counted as READY" "[cluster] good" 'READY:todo|READY:gaps) VERDICT=GAPS' 'READY:gaps) VERDICT=GAPS'
brk "unclear cluster result counted as READY" "[cluster][neg] cluster problem" 'READY:todo|READY:gaps) VERDICT=GAPS' 'READY:todo) VERDICT=GAPS'
brk "wrong cluster test counted as READY" "[cluster][neg] the test" 'READY:broken|GAPS:broken) VERDICT=BROKEN' 'GAPS:broken) VERDICT=BROKEN'
brk "fork code handed over to a cluster" "from a fork" '[ "$origin" = upstream ] ||' 'true ||'
brk "exit 0 without a result believed" "[cluster][neg] cluster problem" 'if [ "$n" -gt 0 ]; then CL_ST=ok' 'if true; then CL_ST=ok'
brk "cluster test failure read as unclear" "[cluster][neg] the test" '1) CL_ST=broken; CL_TXT="cluster test WRONG' '1) CL_TXT="cluster test WRONG'
brk "wrong format still runs" "wrong format" 'if [ -n "$bad" ]; then printf' 'if false; then printf'
brk "format check of the runner ignored" "wrong format" 'bad+=$(awk' ': $(awk'
brk "id of another PR accepted" "wrong format" '== "pr$n-"* ]] ||' '== * ]] ||'
brk "two documents in one file accepted" "wrong format" "| wc -l)\" = 1 ] ||" "| wc -l)\" -ge 1 ] ||"
brk "unknown spec line accepted" "wrong format" '&& [ "$(yq -r ".expected_behavior.$k | length" "$spec" 2>/dev/null || echo 0)" -ge "$((10#$i))" ]' ''
brk "proved cluster test hides other problems" "never hide" 'VERDICT=$BASE_V; WHY=$BASE_WHY' 'VERDICT=$BASE_V; [ "$CL_ST" != ok ] || VERDICT=READY; WHY=$BASE_WHY'
brk "finish appends to the old results" "[cluster] good" '  rm -f "$OUT/slack.json" "$OUT/verdicts.txt" "$OUT/approval.txt" "$OUT/all-ask-approval"
  : >' '  : >'
brk "finish forgets the other drafts" "two drafts" '  done < "$OUT/drafts.txt"' '  done < <(head -1 "$OUT/drafts.txt")'
brk "copied charts left behind" "[cluster] good" '  done < "$OUT/drafts.txt"
  rm -rf "$CLIN"' '  done < "$OUT/drafts.txt"'
brk "agent's reason with Slack markup" "reason is shown" "tr -cd 'A-Za-z0-9 .,()/-'" "cat"
cbrk() {  # cbrk <what> <tests> <old> <new>: ci/scripts/ai-draft-cluster.sh
  local SCRIPT=ci/scripts/ai-draft-cluster.sh VAR=RUN_CLUSTER; brk "$@"
}
cbrk "origin not passed on" "[cluster] good" 'SCEN_ORIGIN=upstream ' 'SCEN_ORIGIN=fork '
cbrk "exit code of the run lost" "[cluster][neg]" 'rc=$?; echo "$rc" > "$o/rc"' 'rc=$?; echo 0 > "$o/rc"'
cbrk "no time limit" "[cluster][neg]" 'timeout -k 120 "$left" ' ''
cbrk "clusters without this run's name" "[cluster] good" 'RUN_ID=$ID-$n' 'RUN_ID=x'
cbrk "time limit 0 accepted" "time limit 0" '^[1-9][0-9]{0,4}$ ]] ||' '^[0-9]+$ ]] ||'

brk "new draft: half of the way told"  "[plain]" 'for a new draft delete branch claude/ai-tests-pr-$2, then Helm-PR-watch with AGENT_REFIRE=$2' 'delete branch claude/ai-tests-pr-$2'
brk "conflict called reviewable"  "[slack]" '! grep -q '"'"' GAPS$'"'"' "$OUT/approval.txt" 2>/dev/null ||' 'false ||'
brk "AI's files not kept for the page"  "[page]" '    keep_file "$f" "$d/draft"
' ''
# ---- the job (ci/jenkins/ai-draft-check.Jenkinsfile), checked by the static [jenkinsfile] test
JF=ci/jenkins/ai-draft-check.Jenkinsfile
jbrk() {  # jbrk <what> <exact old text> <new text>
  mine || return
  local what=$1 old=$2 new=$3 src rest n=0
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  src=$(<"$JF"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  [ "$n" = 1 ] || { echo "ERROR   break text found $n times (must be exactly 1): job: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("job: $what (text $n times)"); return; }
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$TMP/job.Jenkinsfile"
  RUN_JENKINSFILE=$TMP/job.Jenkinsfile "$TESTS" "[jenkinsfile]" > "$TMP/out" 2>&1
  if [ $? = 0 ]; then echo "MISSED  job: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("job: $what")
  else echo "CAUGHT  job: $what   by: $(grep '^  - ' "$TMP/out" | head -1 | cut -c5-84)"; CAUGHT=$((CAUGHT + 1)); fi
}
TQ="'''"
jbrk "safety net every day (weekends too)"  "H 18 * * 1-5$TQ" "H 18 * * *$TQ"
jbrk "frequent timer added"             "  triggers {" "  triggers {
    pollSCM('H/5 * * * *')"
jbrk "one waiting PR blocks the others"  "    // several runs may wait at the same time" "    disableConcurrentBuilds()   // several runs may wait at the same time"
jbrk "executor held while waiting"      "  agent none      // each" "  agent any      // each"
jbrk "nobody approved shown yellow"     "  currentBuild.description = title(notes, waiting, 'NOT_APPROVED_TIMEOUT" "  unstable('x'); currentBuild.description = title(notes, waiting, 'NOT_APPROVED_TIMEOUT"
jbrk "only one reminder"                "int rounds = 3, minutes = 30" "int rounds = 1, minutes = 30"
jbrk "failed start lost"                "        quickLook(\"ci/scripts/approved-tests.sh release \${n} \${f[2]} queued\")
" ""
jbrk "started without approval"         "if (f.length == 5 && f[0] == 'START' &&" "if (f.length == 5 &&"
jbrk "missing draft shown green"        "  unstable(\"PR #\${n}: the cloud agent pushed no draft" "  echo(\"PR #\${n}: the cloud agent pushed no draft"
jbrk "DRAFT_PR not validated"           "if (!(pr ==~ /([1-9][0-9]{0,5})?/))" "if (false)"
jbrk "DRAFT_SHA not validated"          "if (!(sha ==~ /([0-9a-f]{40})?/))" "if (false)"
jbrk "kubeconfig may reach the check"   " -e KUBECONFIG=/nonexistent" ""
jbrk "agent home mounted"               "' -v \"\$WORKSPACE\":/workspace -v" "' -v \"\$HOME\":/root -v \"\$WORKSPACE\":/workspace -v"
jbrk "value pasted into the command"    " -e DRAFT_PR -e DRAFT_SHA" " -e DRAFT_PR=\${pr} -e DRAFT_SHA"
jbrk "memory wiped every build"         "git clean -ffdxq -e .cache/'" "git clean -ffdxq'"
jbrk "GAPS shown green"                 "else if (rc == 3) { unstable(" "else if (rc == 3) { echo("
jbrk "BROKEN shown green"               "else if (rc == 1) { currentBuild.result = 'FAILURE' }" "else if (rc == 1) { currentBuild.result = 'SUCCESS' }"
jbrk "could-not-check passes"           "          else {   // not error(): other drafts of this run may be fine and still need their approval
            currentBuild.result = 'FAILURE'" "          else {   // not error(): other drafts of this run may be fine and still need their approval
            currentBuild.result = 'SUCCESS'"
jbrk "credential while checking"        "          int rc" "          withCredentials([string(credentialsId: 'slack-integration-token', variable: 'W')]) { echo 'x' }
          int rc"
jbrk "another credential"               "tokenCredentialId: 'slack-integration-token'" "tokenCredentialId: 'helm-bot-github-token'"
jbrk "Slack on every run"               "if (params.SLACK_NOTIFY != false && fileExists('ci-results/ai-draft-check/slack.json') && !fileExists('ci-results/ai-draft-check/all-ask-approval'))" "if (params.SLACK_NOTIFY != false)"
jbrk "results not archived"             "          archiveArtifacts artifacts: 'ci-results/ai-draft-check/**', allowEmptyArchive: true" ""
jbrk "score not saved"                 "tool('ci/scripts/draft-learn.sh score')" "tool('true')"
jbrk "failed score turns the build red" "int src = sh(returnStatus: true, script:" "int src = 0; sh(script:"
jbrk "scores lost with the workspace"  " -e LEARN_DIR=/state" ""
jbrk "problem while learning turns the build red" "catchError(buildResult: 'SUCCESS', stageResult: 'UNSTABLE'" "catchError(buildResult: 'FAILURE', stageResult: 'FAILURE'"
jbrk "Learn looks at the old checkout" "      checkout(changelog: false, poll: false, scm: scm)
      sh 'git clean -ffdxq -e .cache/ &&" "      sh 'git clean -ffdxq -e .cache/ &&"
jbrk "Learn also in a run that stopped" "    stage('Learn') {
      when { expression { env.DRAFT_WAIT != 'stop' } }" "    stage('Learn') {"
jbrk "review page sets the colour"     "if (prc != 0) { echo" "if (prc != 0) { unstable('x'); echo"
jbrk "link to a page that is not there" 'if (n && fileExists("ci-results/ai-draft-check/pr-${n}/review.html"))' 'if (n)'
jbrk "review page never made"          "tool('ci/scripts/draft-page.sh')" "tool('true')"
jbrk "approval message without the page" " -e PAGE_URL" ""
jbrk "cluster tests never run"         "if (fileExists('.cache/ai-draft-check/cluster/todo')) { rc = clusterTests(image) }" ""
jbrk "every cluster downloads the images" ', "KIND_PRELOAD=1"' ""
jbrk "cluster result not added"        "return sh(returnStatus: true, script: tool('ci/scripts/ai-draft-check.sh finish'))" "return 0"
jbrk "clusters stay after an abort"    'name=^helm-sc-${RUN_ID}-' 'name=^x-${RUN_ID}-'
jbrk "job pushes"                       "          int rc" "          sh 'git push origin HEAD'
          int rc"

echo
echo "AI draft check breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
