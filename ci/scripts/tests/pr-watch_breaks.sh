#!/usr/bin/env bash
# =============================================================================
# Proves the pr-watch tests can FAIL: breaks ci/scripts/pr-watch.sh on purpose, one break at a time (in a copy – the
# real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, ~2 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/pr-watch_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/pr-watch.sh; TESTS=ci/scripts/tests/pr-watch_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/lib"; cp ci/scripts/lib/github-list.sh "$TMP/lib/"   # the broken copy sources lib/ next to itself
CAUGHT=0; MISSED=0; MISSED_LIST=()
# PART / PARTS: run only every PARTS-th break, e.g. PARTS=4 PART=0..3 in four containers at the same time (default: all)
PART=${PART:-0}; PARTS=${PARTS:-1}; K=0
mine() { K=$((K + 1)); [ $((K % PARTS)) = "$PART" ]; }

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
brk() {
  mine || return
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

# ---- no duplicates, nothing lost
brk "started commit started again (state not checked)" "no duplicate" \
    'if [ "${SHA[$n]:-}" = "$sha" ]; then' 'if false; then'
brk "commit remembered before it was started (plan marks it)" "never marked" \
    $'  echo "START pr/$n $sha $from $title"\n' $'  echo "START pr/$n $sha $from $title"; SHA[$n]=$sha; KIND[$n]=started\n'
brk "mark does not save" "no duplicate" \
    $'  SHA[$2]=$3; KIND[$2]=started; save_state' $'  SHA[$2]=$3; KIND[$2]=started'
brk "older commit from GitHub's list started instead of the ref's newest" "older commit than refs/pull" \
    $'"# PR #$n: GitHub listed ${sha:0:7}, its ref is already at ${head:0:7} – the newer one is used"; sha=$head' $'"# PR #$n: GitHub listed ${sha:0:7}, its ref is already at ${head:0:7} – the newer one is used"'
brk "newest already started but started again (list behind the ref)" "the newest already started" \
    $'    [ "${SHA[$n]:-}" = "$sha" ] && { echo "# PR #$n @ ${sha:0:7}: ${KIND[$n]} before – nothing to do"; continue; }' '    true'
# ---- which PRs
brk "PRs into other base branches started" "another base branch" \
    'select(.base.ref == "main" and .state == "open")' 'select(.state == "open")'
brk "docs/tests-only PRs started" "only docs" \
    "| grep -Ev '^charts/[^/]+/(tests/|\.helmignore$)|\.md$' || true)" "|| true)"
brk "*.md under charts/ counted as a chart change" "only docs" \
    "(tests/|\.helmignore$)|\.md$'" "(tests/|\.helmignore$)'"
brk "nochart not remembered (looked at every time)" "remembered as nochart" \
    '    SHA[$n]=$sha; KIND[$n]=nochart; continue' '    continue'
brk "fork PR marked as branch" "fork" \
    'if [ "$repo" = "$REPO_SLUG" ]; then from=branch; else from=fork; fi' 'from=branch'
brk "MAX_START ignored" "MAX_START=2" \
    'if [ "$started" -ge "$MAX_START" ]; then' 'if false; then'
brk "MAX_START 0 accepted" "MAX_START=0" \
    '[[ "$MAX_START" =~ ^[1-9][0-9]?$ ]]' '[[ "$MAX_START" =~ ^[0-9]+$ ]]'
brk "compared with main's tip instead of the merge base (main's own changes counted)" "behind main" \
    'files=$(g diff --name-only "$base" "$head" -- charts/' 'files=$(g diff --name-only refs/pr-watch/main "$head" -- charts/'
# ---- closed PRs
brk "closed PRs never forgotten" "no longer open" \
    '[ -n "${OPEN[$n]:-}" ] || {' 'true || {'
# ---- errors: nothing started, state unchanged
brk "an error object / empty answer read as 'no open PRs' (forgets every PR)" "rate-limit object" \
    $'jq -e \'type == "array"\' > /dev/null 2>&1 <<<"$PULLS" \\\n  || die' $'true \\\n  || die'
brk "API failure ignored (list read, but no warning printed)" "token expired" \
    '  [ -z "$GH_NOTE" ] || echo "# WARNING: $GH_NOTE"' '  :'
brk "one missing PR ref stops every PR" "ref missing" \
    '|| { echo "# WARNING: PR #$n: refs/pull/$n/head could not be fetched' '|| { die "PR #$n: refs/pull/$n/head could not be fetched'
brk "broken state lines kept" "broken lines" \
    'if [[ "$n" =~ ^[1-9][0-9]*$ ]] && [[ "$s" =~ ^[0-9a-f]{40}$ ]] && [[ "$k" =~ ^(started|nochart)$ ]]; then' 'if [ -n "$n" ]; then'
brk "mark accepts a short commit" "mark with missing" \
    '[[ "$3" =~ ^[0-9a-f]{40}$ ]] || die "commit must be 40' '[[ "$3" =~ ^[0-9a-fA-F]+$ ]] || die "commit must be 40'
brk "mark accepts a leading zero" "mark with missing" \
    '[[ "$2" =~ ^[1-9][0-9]*$ ]] || die "PR number must be digits' '[[ "$2" =~ ^[0-9]+$ ]] || die "PR number must be digits'
brk "title tabs/newlines break the START line" "title with tab" \
    '(.title | gsub("[\t\r\n]"; " "))' '.title'

# ---- saved PR list for the stage "AI queue"
brk "PR list not saved" "saved to .cache/pr-watch/pulls.json" \
    'tmp_pulls=$(mktemp "$PULLS_OUT.XXXXXX") && printf' 'tmp_pulls=$(mktemp "$PULLS_OUT.XXXXXX") && false && printf'
brk "PULLS_OUT ignored (fixed path)" "PULLS_OUT=other" \
    'PULLS_OUT=${PULLS_OUT:-.cache/pr-watch/pulls.json}' 'PULLS_OUT=.cache/pr-watch/pulls.json'
brk "list saved before it is checked (a bad answer overwrites the good list)" "last good saved list" \
    $'load_state\nif [ -n "${PULLS_JSON:-}" ]; then' $'load_state\n[ -n "${PULLS_JSON:-}" ] && mkdir -p "$(dirname "$PULLS_OUT")" && cp "$PULLS_JSON" "$PULLS_OUT"\nif [ -n "${PULLS_JSON:-}" ]; then'
brk "temp file left next to the saved list" "no temp file left" \
    '&& mv -f "$tmp_pulls" "$PULLS_OUT"' '&& cp -f "$tmp_pulls" "$PULLS_OUT"'
brk "a failed save ignored (directory target)" "saving the list fails" \
    '[ ! -d "$PULLS_OUT" ] || die "could not save the PR list' '[ ! -d "$PULLS_OUT" ] || true "could not save the PR list'

# ---- the Jenkins job (ci/jenkins/pr-watch.Jenkinsfile), checked by the static [jenkinsfile] tests
JF=ci/jenkins/pr-watch.Jenkinsfile
jbrk() {  # jbrk <what> <exact old text> <new text>
  mine || return
  local what=$1 old=$2 new=$3 src rest n=0
  src=$(<"$JF"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  [ "$n" = 1 ] || { echo "ERROR   break text found $n times (must be exactly 1): job: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("job: $what (text $n times)"); return; }
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$TMP/pr-watch.Jenkinsfile"
  RUN_JENKINSFILE=$TMP/pr-watch.Jenkinsfile "$TESTS" "[jenkinsfile]" > "$TMP/out" 2>&1
  if [ $? = 0 ]; then echo "MISSED  job: $what   (tests '[jenkinsfile]' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("job: $what")
  else echo "CAUGHT  job: $what   by: $(grep '^  - ' "$TMP/out" | head -1 | cut -c5-84)"; CAUGHT=$((CAUGHT + 1)); fi
}
jbrk "merges saved without the switch"     "value: params.PUBLISH_MERGES == true)" "value: params.PUBLISH_MERGES != false)"
jbrk "merges saved: switch on by default" "booleanParam(name: 'PUBLISH_MERGES', defaultValue: false," "booleanParam(name: 'PUBLISH_MERGES', defaultValue: true,"
jbrk "merges: switch has no effect"       "value: params.PUBLISH_MERGES == true)" "value: false)"
jbrk "AI queue off by default"            "booleanParam(name: 'AI_QUEUE', defaultValue: true," "booleanParam(name: 'AI_QUEUE', defaultValue: false,"
jbrk "case lists switched off"            " -e FIND_CASES=1" ""
jbrk "case lists may take 45 min (kills the watcher)" " -e FIND_MAX=2 -e FIND_TIMEOUT=300" ""
jbrk "job limit too short for the case lists" "timeout(time: 30, unit: 'MINUTES')" "timeout(time: 15, unit: 'MINUTES')"
jbrk "find-cases.sh not checked before the token" "ai-queue-export.sh ci/scripts/find-cases.sh ci/scripts/analyze-pr.sh" "ai-queue-export.sh ci/scripts/analyze-pr.sh"
jbrk "AI queue ignores its switch"        "      when { expression { params.AI_QUEUE } }" "      when { expression { true } }"
jbrk "AI queue moved before Watch PRs (token present while PR runs start)" \
     "    stage('Watch PRs') {" "    stage('AI queue') { steps { echo 'x' } }
    stage('Watch PRs') {"
jbrk "token given to an earlier stage"    "          String out = readGitHub(run, 'pr-watch.sh', 'Watch PRs')
          echo out
          List starts" "          String out = ''
          withCredentials([string(credentialsId: 'helm-bot-github-token', variable: 'GH_TOKEN')]) { out = sh(returnStdout: true, script: \"\${run} plan\").trim() }
          echo out
          List starts"
jbrk "token value pasted into the command" "(params.DRY_RUN ? ' -e DRY_RUN=1' : ' -e GH_TOKEN')" "(params.DRY_RUN ? ' -e DRY_RUN=1' : \" -e GH_TOKEN=\${env.GH_TOKEN}\")"
jbrk "export script not checked before the token" "            sh \"git -c safe.directory='*' diff --quiet HEAD -- ci/scripts/ai-queue-export.sh ci/scripts/find-cases.sh ci/scripts/analyze-pr.sh ci/scripts/lib ci/values-profiles\"
" ""
jbrk "DRY_RUN uses the token"             "            rc = sh(returnStatus: true, script: export)          // no credential in a dry run" "            withCredentials([string(credentialsId: 'helm-bot-github-token', variable: 'GH_TOKEN')]) { rc = sh(returnStatus: true, script: export) }"
jbrk "DRY_RUN pushes"                     "(params.DRY_RUN ? ' -e DRY_RUN=1' : ' -e GH_TOKEN')" "(params.DRY_RUN ? ' -e GH_TOKEN' : ' -e GH_TOKEN')"
jbrk "failed export turns the watcher red" "            unstable(rc == 1 ?" "            error(rc == 1 ?"
jbrk "export reads another list"          "ci/scripts/ai-queue-export.sh sync .cache/pr-watch/pulls.json\"" "ci/scripts/ai-queue-export.sh sync /tmp/pulls.json\""

# ---- schedule (once a weekday, 09:00 IST) and plain-words title
TQ="'''"
jbrk "timer back to every 10 minutes"     "  triggers { cron(${TQ}TZ=Asia/Kolkata
0 9 * * 1-5$TQ) }" "  triggers { cron('H/10 * * * *') }"
jbrk "timer at UTC (no TZ line)"          "  triggers { cron(${TQ}TZ=Asia/Kolkata
" "  triggers { cron(${TQ}"
jbrk "timer on weekends too"              "0 9 * * 1-5$TQ" "0 9 * * *$TQ"
jbrk "three runs a day again"            "0 9 * * 1-5$TQ" "0 9,12,15 * * 1-5$TQ"
jbrk "title without the colour's meaning" "String head = r == 'SUCCESS' ? 'GREEN – all done, nothing needs a person' :" "String head = r == 'SUCCESS' ? 'SUCCESS' :"
# ---- stage "Approved tests" (late approvals)
jbrk "approved tests off by default"      "booleanParam(name: 'APPROVED_TESTS', defaultValue: true," "booleanParam(name: 'APPROVED_TESTS', defaultValue: false,"
jbrk "approval started without claim"     "\${run} claim \${n} \${sha} \${f[3]}" "\${run} look \${n}"
jbrk "claimed by another job, still started" "has just started its approved tests\"; continue }" "has just started its approved tests\" }"
jbrk "failed approval start lost"         "              sh \"\${run} release \${n} \${sha} queued\"
" ""
jbrk "DRY_RUN writes the shared memory"   "\${params.DRY_RUN ? '/tmp' : '/state'}/approved-runs.txt" "/state/approved-runs.txt"
jbrk "new commit + approval = two runs"   "            env.STARTED_NOW = " "            env.OTHER = "
jbrk "late approval not told in Slack"    "        if (env.LATE_APPROVED && params.SLACK_NOTIFY != false) {" "        if (false) {"
jbrk "late approval message not sent"      'sendSlack(".cache/approved/slack-${n}.json")' "echo n"
jbrk "draft check does not wait for the agent" "booleanParam(name: 'WAIT_FOR_DRAFT', value: true)" "booleanParam(name: 'WAIT_FOR_DRAFT', value: false)"
jbrk "AI drafts ignores the shared memory" " -e STATE=/state/ai-drafts-checked.txt" ""
# ---- stage "AI drafts" (starts Helm-AI-draft-check)
jbrk "AI drafts off by default"           "booleanParam(name: 'AI_DRAFTS', defaultValue: true," "booleanParam(name: 'AI_DRAFTS', defaultValue: false,"
jbrk "AI drafts after the token stage"    "    stage('AI drafts') {" "    stage('AI draftz') {"
jbrk "DRAFT lines not validated"          "if (f.length != 3 || !(f[1] ==~ /[1-9][0-9]{0,5}/) || !(f[2] ==~ /[0-9a-f]{40}/)) { error(\"unexpected line from ai-draft-check.sh" "if (false) { error(\"unexpected line from ai-draft-check.sh"
jbrk "draft marked before it was started" "            try {
              build job: params.DRAFT_JOB, wait: false," "            sh \"\${run} mark \${n} \${sha}\"
            try {
              build job: params.DRAFT_JOB, wait: false,"
jbrk "failed start still marked"          "              unstable(\"AI drafts: could not start \${params.DRAFT_JOB} for PR #\${n} (\${e.getMessage()}) – tried again next run\")
              continue" "              unstable(\"AI drafts: could not start \${params.DRAFT_JOB} for PR #\${n} (\${e.getMessage()}) – tried again next run\")"
jbrk "DRY_RUN starts draft checks"        "would start \${params.DRAFT_JOB} for the AI draft of PR #\${n} @ \${sha.substring(0, 7)}\"; would++; continue }" "would start \${params.DRAFT_JOB} for the AI draft of PR #\${n} @ \${sha.substring(0, 7)}\"; would++ }"
jbrk "unlistable drafts turn the watcher red" "            unstable('AI drafts: the fork\\'s draft branches could not be listed" "            error('AI drafts: the fork\\'s draft branches could not be listed"
# ---- stage "AI agent" (starts the cloud agent)
jbrk "AI agent off by default"            "booleanParam(name: 'AI_AGENT', defaultValue: true," "booleanParam(name: 'AI_AGENT', defaultValue: false,"
jbrk "fire URL default emptied (timed runs never start the agent)" "defaultValue: 'https://api.anthropic.com/v1/claude_code/routines/trig_017tGp5F4YyLbfQs8Pck8V3R/fire'," "defaultValue: '',"
jbrk "AI agent URL not checked"           "if (!(url ==~ /https:\/\/api\.anthropic\.com\/v1\/claude_code\/routines\/[A-Za-z0-9_-]+\/fire/)) {" "if (false) {"
jbrk "fire script not checked before the token" "            sh \"git -c safe.directory='*' diff --quiet HEAD -- ci/scripts/ai-agent-fire.sh\"
" ""
jbrk "fire token value pasted"            "-e CLAUDE_FIRE_TOKEN -e AGENT_FIRE_URL\"" "-e CLAUDE_FIRE_TOKEN=\${env.CLAUDE_FIRE_TOKEN} -e AGENT_FIRE_URL\""
jbrk "DRY_RUN fires the agent"            "would start the cloud agent for PR #\${n} @ \${sha.substring(0, 7)}\"; continue }" "would start the cloud agent for PR #\${n} @ \${sha.substring(0, 7)}\" }"
jbrk "failed fire turns the watcher red"  "              unstable(\"AI agent: \${why} – tried again next run\")" "              error(\"AI agent: \${why} – tried again next run\")"
jbrk "STUCK not yellow"                   "                unstable(\"AI agent: PR #\${n}: agent started" "                echo(\"AI agent: PR #\${n}: agent started"
jbrk "WAITING turns yellow (no grace)"    "                notes.add(\"PR #\${n}: agent started \${mins} min ago, no draft yet\")" "                unstable(\"PR #\${n}: agent started \${mins} min ago, no draft yet\")"
jbrk "FIRE lines not validated"           "if (f.length != 3 || !(f[1] ==~ /pr\/[1-9][0-9]{0,5}/) || !(f[2] ==~ /[0-9a-f]{40}/)) { error(\"unexpected line from ai-agent-fire.sh" "if (false) { error(\"unexpected line from ai-agent-fire.sh"
jbrk "AI agent not the last stage"        "    stage('AI agent') {" "    stage('AI agent') { steps { echo 'x' } }
    stage('After') { steps { echo 'x' } }
    stage('AI agent2') {"
# ---- H2 part 2: memory outside the workspace
jbrk "H2: Memory not the first stage (things started before the memory is back)" \
     "    stage('Memory') {" "    stage('Memory0') {"
jbrk "H2: restore failure ignored (returnStatus)" \
     "            sh 'ci/scripts/watch-state.sh restore \"\$WATCH_STATE_DIR\"'" "            sh(returnStatus: true, script: 'ci/scripts/watch-state.sh restore \"\$WATCH_STATE_DIR\"')"
jbrk "H2: store inside the workspace" \
     '          withEnv(["WATCH_STATE_DIR=${env.JENKINS_HOME}/helm-watch-state"]) {
            sh' '          withEnv(["WATCH_STATE_DIR=${env.WORKSPACE}/helm-watch-state"]) {
            sh'
jbrk "H2: unset JENKINS_HOME not refused" \
     "if (!env.JENKINS_HOME) { error(" "if (false) { error("
jbrk "H2: restored flag set before the restore" \
     "          env.WATCH_STATE_RESTORED = 'yes'   // only now" "          // only now"
jbrk "H2: save even when the restore failed (stale copy overwrites good memory)" \
     "        if (env.WATCH_STATE_RESTORED == 'yes') {" "        if (true) {"
jbrk "H2: memory never saved" \
     "src = sh(returnStatus: true, script: 'ci/scripts/watch-state.sh save \"\$WATCH_STATE_DIR\"')" "src = 0"
jbrk "H2: failed save silent" \
     "            unstable('Memory: could not be saved" "            if (false) unstable('Memory: could not be saved"
jbrk "H2: rebuild WARNING not yellow" \
     "          if (out.contains('# WARNING: no state file – memory rebuilt from the catalog')) {" "          if (out.contains('never')) {"

# ---- lib/github-list.sh (reading GitHub: token on stdin, plain reasons) – broken in the copy's lib/ folder
lbrk() {  # lbrk <what> <tests> <exact old text> <new text>
  mine || return
  local what=$1 filter=$2 old=$3 new=$4 lib=ci/scripts/lib/github-list.sh src rest n=0 rc
  src=$(<"$lib"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  [ "$n" = 1 ] || { echo "ERROR   break text found $n times (must be exactly 1): lib: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("lib: $what (text $n times)"); return; }
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$TMP/lib/github-list.sh"
  cp "$SCRIPT" "$TMP/pr-watch.sh"; chmod +x "$TMP/pr-watch.sh"
  env RUN_SCRIPT="$TMP/pr-watch.sh" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; rc=$?
  cp "$lib" "$TMP/lib/github-list.sh"
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then echo "ERROR   no test matches '$filter': lib: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("lib: $what (no test ran)"); return; fi
  if [ "$rc" = 0 ]; then echo "MISSED  lib: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("lib: $what")
  else echo "CAUGHT  lib: $what   by: $(grep '^FAIL' "$TMP/out" | head -1 | sed 's/^FAIL  //' | cut -c1-90)"; CAUGHT=$((CAUGHT + 1)); fi
}
lbrk "token in curl's arguments (visible in ps)" "stdin only" '--config - "$url"' '-H "Authorization: Bearer $GH_READ_TOKEN" "$url"'
lbrk "token not sent at all"              "stdin only"       "printf 'header = \"Authorization: Bearer %s\"\\n' \"\$GH_READ_TOKEN\" |" "printf '' |"
lbrk "token characters not checked"       "NOT sent"         'if ! [[ "$GH_READ_TOKEN" =~ ^[A-Za-z0-9_]+$ ]]; then' 'if false; then'
lbrk "limit never recognised"             "limit used up, no token" '{ [ "$code" = 403 ] || [ "$code" = 429 ]; } && [ "$left" = 0 ]' '{ [ "$code" = 403 ] || [ "$code" = 429 ]; } && [ "$left" = x ]'
lbrk "any 403 claimed as the limit"       "requests left"    '{ [ "$code" = 403 ] || [ "$code" = 429 ]; } && [ "$left" = 0 ]' '{ [ "$code" = 403 ] || [ "$code" = 429 ]; }'
lbrk "429 not seen as the limit"          "429"              '{ [ "$code" = 403 ] || [ "$code" = 429 ]; }' '[ "$code" = 403 ]'
lbrk "refill time dropped"                "refills at HH:MM" 'when=$(date -u -d "@$reset" +%H:%M 2>/dev/null)' 'when=""'
lbrk "wrong limit named with the token"   "5000"             'how="with the token helm-bot-github-token (5000 requests an hour)"' 'how="without login (60 requests an hour per IP address)"'
lbrk "401 not read again without login (expired token stops PR runs)" "401 (token expired)" 'elif [ "$code" = 401 ] && [ -n "${GH_READ_TOKEN:-}" ]; then' 'elif false; then'
lbrk "401 fallback without a warning"     "401 (token expired)" '      GH_NOTE="GitHub refused the read token' '      : GH_NOTE="GitHub refused the read token'
lbrk "401 retry still sends the token"    "401 (token expired)" '      GH_READ_TOKEN="" gh_list "$url" "$what"' '      gh_list "$url" "$what"'
lbrk "non-2xx answer used as the list"    "500"              'if [ "$rc" = 0 ] && [[ "$code" =~ ^2[0-9][0-9]$ ]]; then' 'if [ "$rc" = 0 ]; then'
lbrk "network error reason lost"          "cannot connect"   '  if [ "$rc" != 0 ]; then' '  if false; then'
lbrk "failed read exits 0"                "limit used up, no token" '  echo "ERROR: could not list $what from $url (nothing started, state unchanged): $msg" >&2
  exit 2' '  echo "ERROR: could not list $what from $url (nothing started, state unchanged): $msg" >&2
  exit 0'

# ---- read token in the job (function readGitHub)
jbrk "script not checked before the read token" "  sh \"git -c safe.directory='*' diff --quiet HEAD -- ci/scripts/\${script} ci/scripts/lib/github-list.sh\"
" ""
jbrk "read token value pasted into the command" "run.replace('docker run --rm ', 'docker run --rm -e GH_READ_TOKEN ')" "run.replace('docker run --rm ', \"docker run --rm -e GH_READ_TOKEN=\${env.GH_READ_TOKEN} \")"
jbrk "failed read hidden (falls back silently)" "    if (gotToken) { throw err }" "    // read failed"
jbrk "missing credential turns the run red"     "    unstable(\"\${stageName}: the Jenkins credential helm-bot-github-token is missing" "    error(\"\${stageName}: the Jenkins credential helm-bot-github-token is missing"
jbrk "mark gets the read token too"             "            sh \"\${run} mark \${n} \${sha}\"
            echo \"started \${params.TARGET_JOB}" "            sh \"\${run.replace('docker run --rm ', 'docker run --rm -e GH_READ_TOKEN ')} mark \${n} \${sha}\"
            echo \"started \${params.TARGET_JOB}"
jbrk "Watch merges reads without the token"     "String out = readGitHub(run, 'merge-watch.sh', 'Watch merges')" "String out = sh(returnStdout: true, script: \"\${run} plan\").trim()"
jbrk "refused token not turned yellow"         "  if (out.contains('# WARNING: GitHub refused the read token')) {" "  if (false) {"
jbrk "title note overwritten by Watch PRs"      "(currentBuild.description ? ', ' + currentBuild.description.replaceFirst(/^, /, '') : '')" "''"

echo
echo "PR watch breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
if [ "$MISSED" -gt 0 ]; then printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; fi
