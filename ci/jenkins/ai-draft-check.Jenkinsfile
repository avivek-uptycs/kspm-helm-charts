// =============================================================================
// Helm-AI-draft-check – piece 7 (ci/ai/README.md): checks the AI drafts the scheduled Claude cloud agent pushed to our
// fork (branches claude/ai-tests-pr-<N>) in the CI tool image. ci/scripts/ai-draft-check.sh does the work: our own guard
// again (the agent's own run is not proof), then only the draft's spec + tests on a copy of helm-automation, the PR's
// charts (use-chart-branch.sh pr/<N>), Spec (check-spec) and Validate (validator main vs PR).
//
// Started by:
//   - Helm-PR-watch, stage "AI agent", right after it started the cloud agent: DRAFT_PR=<N> WAIT_FOR_DRAFT=true. This run
//     looks for the draft branch every 2 minutes (at most 2 hours) and checks it as soon as the agent pushed it
//   - Helm-PR-watch, stage "AI drafts": DRAFT_PR=<N> DRAFT_SHA=<commit> for a draft nobody checked yet (came later)
//   - a safety net at ~18:00 IST on weekdays: DRAFT_PR empty = every draft commit this job has not checked yet (catches
//     anything missed while the watcher was down; a few seconds when there is nothing new)
//   - by hand: Build with Parameters, DRAFT_PR=<N> (checks the branch's current commit now, also when checked before)
// Result: green READY (spec OK + validator PASS: ready for QA review) / SUPERSEDED (QA already committed files for that
// PR) / nothing new · yellow GAPS / CONFLICT (PR conflicts with main) · red BROKEN / REJECTED · red error = could not
// check. Slack (bot Jenkins-AI, credential slack-integration-token) whenever a draft was checked; never on an empty run.
// Approval (stage "Approval", for every READY / GAPS draft): Slack asks the team to approve, up to 3 messages, 30 minutes
//   apart. Approved = a person pushed the reviewed files to helm-automation of our fork (no pull request);
//   ci/scripts/approved-tests.sh looks every 2 minutes. Approved -> Helm-automation starts at once for the PR (existing +
//   approved tests). Nobody after 90 minutes -> the build keeps its colour (green for a READY draft), title
//   NOT_APPROVED_TIMEOUT. Approved later -> the 09:00 Helm-PR-watch run starts it, or a person runs Helm-automation.
// Learning (ci/ai/README.md; for information only, never changes the colour): every checked draft gets a score (scores.txt,
//   a few words in the title); stage "Learn" compares drafts with the tests a person approved, also a late approval, and
//   suggests lessons (artifacts draft-learn/pr-<N>/). A person copies the useful ones to ci/ai/lessons.md.
// While it waits it holds no executor (only a few seconds per look), so several PRs can wait at the same time. Memory
//   outside the workspace, shared by all runs and jobs: $JENKINS_HOME/helm-watch-state (ai-drafts-checked.txt,
//   approved-runs.txt, ai-draft-scores.jsonl, ai-drafts/, ai-learned.txt) – so the job is pinned to one node (RUN_NODE).
// Cluster tests: when a draft has some (ci/cluster-cases/pr-<N>/) and its PR comes from uptycslabs, ci/scripts/
//   ai-draft-cluster.sh runs them on temporary kind clusters on this machine (must fail on main, pass on the PR); then
//   "ai-draft-check.sh finish" adds the result. Never the QA cluster; this run's clusters are always removed.
// Safe: no credentials while checking, no kubeconfig of a real cluster; network only to fetch the public repos, images
// for the temporary clusters (and the GitHub API, no login, for the PR's origin). The draft branch's own scripts / Jenkinsfile never run – only its YAML files are
// used, after our guard allowed them.
//
// Jenkins setup (once): New Item -> Pipeline, name Helm-AI-draft-check, same folder as Helm-automation; Pipeline script
// from SCM: repo https://github.com/avivek-uptycs/kspm-helm-charts.git, branch helm-automation, Script Path
// ci/jenkins/ai-draft-check.Jenkinsfile. The first Build Now runs the safety-net check (finds nothing until the agent
// has pushed a draft). See ci/JENKINS_SETUP.md section 14.
// =============================================================================
pipeline {
  agent none      // each stage takes a node only while it works, never while it waits

  parameters {
    string(name: 'DRAFT_PR', defaultValue: '',
           description: 'PR number whose draft (branch claude/ai-tests-pr-<N> of our fork) to check now. Empty = every draft commit not checked yet')
    string(name: 'DRAFT_SHA', defaultValue: '',
           description: 'Set by Helm-PR-watch: the draft commit it saw (a warning if the branch moved since). Leave empty by hand')
    booleanParam(name: 'WAIT_FOR_DRAFT', defaultValue: false,
           description: 'Set by Helm-PR-watch when it has just started the cloud agent: wait up to 2 hours for the draft of DRAFT_PR, then check it')
    string(name: 'TARGET_JOB', defaultValue: 'Helm-automation',
           description: 'Job to start when the tests were approved (same folder as this job)')
    string(name: 'RUN_NODE', defaultValue: 'built-in',
           description: 'Node this job runs on. Keep it the same as WATCH_NODE of Helm-PR-watch: they share one memory folder')
    string(name: 'TOOL_IMAGE', defaultValue: 'bparekhuptycs/kspm:helm-ci-tools-1.1', description: 'CI tool image')
    booleanParam(name: 'SLACK_NOTIFY', defaultValue: true,
           description: 'Tell Slack the result when a draft was checked (bot Jenkins-AI, credential slack-integration-token). No credential = skipped; never changes the result')
  }

  triggers {
    // safety net, weekdays ~18:00 IST: drafts that came later than the run that waited for them
    cron('''TZ=Asia/Kolkata
H 18 * * 1-5''')
  }

  options {
    // several runs may wait at the same time (one per PR): each has its own workspace, the shared memory is locked
    timeout(time: 10, unit: 'HOURS')   // backstop: 2 h wait for the draft + 5 h check (with cluster tests) + 90 min approval
    buildDiscarder(logRotator(numToKeepStr: '100'))
  }

  stages {
    stage('Wait for draft') {
      when { expression { params.WAIT_FOR_DRAFT == true } }
      steps { script { waitForDraft() } }
    }
    stage('Check drafts') {
      when { beforeAgent true; expression { env.DRAFT_WAIT != 'stop' } }
      agent { label "${params.RUN_NODE ?: 'built-in'}" }
      options { timeout(time: 5, unit: 'HOURS') }
      steps {
        script {
          // params are empty on the very first build of a new job: fall back to the defaults
          String pr = (params.DRAFT_PR ?: '').trim()
          String sha = (env.FOUND_SHA ?: params.DRAFT_SHA ?: '').trim()
          String image = toolImage()
          if (!(pr ==~ /([1-9][0-9]{0,5})?/)) { error("DRAFT_PR must be a PR number, got '${pr}'") }
          if (!(sha ==~ /([0-9a-f]{40})?/)) { error("DRAFT_SHA must be a full commit (40 hex) or empty, got '${sha}'") }
          if (sha && !pr) { error('DRAFT_SHA needs DRAFT_PR') }
          memoryFolder()
          currentBuild.description = pr ? "PR #${pr} running" : 'new drafts running'
          sh 'git clean -ffdxq -e .cache/'   // keep the schema cache; nothing of an earlier build may stay in ci-results/
          int rc
          // values go in through the environment: -e NAME takes the value from withEnv, never pasted into the command.
          // no kubeconfig, no credentials, only the workspace and the shared memory folder mounted (tool() below).
          withEnv(["DRAFT_PR=${pr}", "DRAFT_SHA=${sha}", "TOOL_IMAGE=${image}"]) {
            rc = sh(returnStatus: true, script: tool(
                    'sh -c \'if [ -n "$DRAFT_PR" ]; then exec ci/scripts/ai-draft-check.sh check "$DRAFT_PR" $DRAFT_SHA; else exec ci/scripts/ai-draft-check.sh auto; fi\''))
          }
          if (fileExists('.cache/ai-draft-check/cluster/todo')) { rc = clusterTests(image) }
          if (rc == 0) { currentBuild.result = 'SUCCESS' }
          else if (rc == 3) { unstable('AI draft: GAPS or CONFLICT – see the summary (QA can still review; the draft needs more or the PR must be updated)') }
          else if (rc == 1) { currentBuild.result = 'FAILURE' }
          else {   // not error(): other drafts of this run may be fine and still need their approval
            currentBuild.result = 'FAILURE'
            echo "ai-draft-check.sh could not check (exit ${rc}) – nothing proven, see the log above"
          }
          env.ASK = fileExists('ci-results/ai-draft-check/approval.txt') ? readFile('ci-results/ai-draft-check/approval.txt').trim().replace('\n', ';') : ''
          for (String line in env.ASK.split(';')) {
            if (line && !(line ==~ /[1-9][0-9]{0,5} [0-9a-f]{40} (READY|GAPS)/)) { error("unexpected line in approval.txt: ${line}") }
          }
        }
      }
      post {
        always {
          script {
            if (fileExists('ci-results/ai-draft-check/summary.txt')) {
              String[] lines = readFile('ci-results/ai-draft-check/summary.txt').trim().split('\n')
              String last = lines[lines.length - 1].replace('AI DRAFT CHECK: ', '')
              currentBuild.description = (currentBuild.description ?: '').replace(' running', '') + ': ' + (last.length() > 300 ? last.substring(0, 300) + ' …' : last)
            } else {
              currentBuild.description = (currentBuild.description ?: '').replace(' running', '') + ' – no summary (could not run): see the log'
            }
            // step 5a: the draft's score, for information only (a problem never changes the colour or the approval)
            if (fileExists('ci-results/ai-draft-check/verdicts.txt')) {
              withEnv(["TOOL_IMAGE=${toolImage()}"]) {
                int src = sh(returnStatus: true, script: tool('ci/scripts/draft-learn.sh score'))
                addNote('ci-results/draft-learn/score-note.txt', src)
              }
            }
            // the page "AI Test Review" per draft + its link; a problem with it never changes the colour, the message or the approval
            if (fileExists('ci-results/ai-draft-check/drafts.txt')) {
              try {
                timeout(time: 5, unit: 'MINUTES') {
                  withEnv(["TOOL_IMAGE=${toolImage()}"]) {
                    int prc = sh(returnStatus: true, script: tool('ci/scripts/draft-page.sh'))
                    if (prc != 0) { echo "Page AI Test Review: draft-page.sh ended with ${prc}, see above – the result of the check is not changed" }
                  }
                }
              } catch (e) { echo "Page AI Test Review: not made (${e}) – the result of the check is not changed" }
            }
            String pages = ''
            for (String line in (env.ASK ?: '').split(';')) {
              String n = line.split(' ')[0]
              if (n && fileExists("ci-results/ai-draft-check/pr-${n}/review.html")) { pages += " ${n} " }
            }
            env.PAGES = pages
            // slack.json exists only when at least one draft was checked; when all of them ask for approval, that message says it all
            if (params.SLACK_NOTIFY != false && fileExists('ci-results/ai-draft-check/slack.json') && !fileExists('ci-results/ai-draft-check/all-ask-approval')) {
              sendSlack('ci-results/ai-draft-check/slack.json')
            }
          }
          archiveArtifacts artifacts: 'ci-results/ai-draft-check/**', allowEmptyArchive: true
        }
      }
    }
    stage('Approval') {
      when { expression { (env.ASK ?: '') != '' } }
      steps { script { askForApproval() } }
    }
    // steps 5b + 5c: every scored draft whose tests a person approved by now (also long ago) is compared with them, once
    stage('Learn') {
      when { expression { env.DRAFT_WAIT != 'stop' } }
      steps { script { learn() } }
    }
  }
}

// ---------------------------------------------------------------------------------------------------- helpers
// tool(script line): one of our scripts in the tool image. No kubeconfig, no credentials; mounted are only the workspace
// and the shared memory folder. DRAFT_PR / DRAFT_SHA go in by NAME.
String tool(String line) {
  return 'docker run --rm --init -u "$(id -u):$(id -g)" -e HOME=/tmp -e KUBECONFIG=/nonexistent -e DRAFT_PR -e DRAFT_SHA -e BUILD_URL -e PAGE_URL' +
         ' -e STATE=/state/ai-drafts-checked.txt -e RUNS=/state/approved-runs.txt -e LEARN_DIR=/state' +
         ' -v "$WORKSPACE":/workspace -v "$JENKINS_HOME/helm-watch-state":/state -w /workspace "$TOOL_IMAGE" ' + line
}
// the drafts' cluster tests on temporary clusters, on the agent itself (kind needs Docker; a container with the Docker
// socket would be root on the agent). Then the check's results are written again, with theirs: returns that exit code.
int clusterTests(String image) {
  withEnv(["RUN_ID=d${env.BUILD_NUMBER}", "TOOL_IMAGE=${image}", "KIND_PRELOAD=1"]) {   // images: copied from this machine (Docker Hub limit)
    try {
      timeout(time: 110, unit: 'MINUTES') { sh(returnStatus: true, script: 'ci/scripts/ai-draft-cluster.sh') }
    } finally {
      timeout(time: 5, unit: 'MINUTES') {
        sh '''
          left=$(docker ps -aq --filter "name=^helm-sc-${RUN_ID}-")
          if [ -n "$left" ]; then
            echo "Cluster tests: removing this run's temporary clusters (left by an abort or timeout)"
            docker rm -fv $left >/dev/null || true
          fi
        '''
      }
    }
    return sh(returnStatus: true, script: tool('ci/scripts/ai-draft-check.sh finish'))
  }
}
// a few words of draft-learn.sh at the end of the build title; rc = its exit code
void addNote(String file, int rc) {
  String note = fileExists(file) ? readFile(file).trim() : ''
  if (rc != 0 && !note) { note = 'score / lessons: could not run, see the log' }
  if (note) { currentBuild.description = (currentBuild.description ?: '') + ' | ' + note }
}
// Learn: a fresh checkout (the approved tests came while we waited), then draft-learn.sh. For information only: whatever
// goes wrong here, the build keeps its colour; the next run (18:00 IST at the latest) tries again.
void learn() {
  catchError(buildResult: 'SUCCESS', stageResult: 'UNSTABLE', message: 'Learn: could not run – tried again by the next run') {
    node("${params.RUN_NODE ?: 'built-in'}") {
      checkout(changelog: false, poll: false, scm: scm)
      sh 'git clean -ffdxq -e .cache/ && git status --short'   // only committed files may count as approved
      memoryFolder()
      timeout(time: 15, unit: 'MINUTES') {
        withEnv(["TOOL_IMAGE=${toolImage()}"]) {
          int learned = sh(returnStatus: true, script: tool('ci/scripts/draft-learn.sh learn'))
          addNote('ci-results/draft-learn/learn-note.txt', learned)
        }
      }
      archiveArtifacts artifacts: 'ci-results/draft-learn/**', allowEmptyArchive: true
    }
  }
}
String toolImage() {
  String image = (params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1').trim()
  if (!(image ==~ /[A-Za-z0-9][A-Za-z0-9._\/:@-]*/)) { error("bad TOOL_IMAGE '${image}'") }
  return image
}
void memoryFolder() {
  if (!env.JENKINS_HOME) { error('JENKINS_HOME is not set on this node – the shared memory cannot be read (RUN_NODE: use the built-in node)') }
  sh '[ -d "$JENKINS_HOME/helm-watch-state" ] || mkdir -m 700 "$JENKINS_HOME/helm-watch-state"'   // else docker makes it as root
}
// ask one script a question on a node, for a few seconds: its last line, or '' when it could not answer (asked again later)
String quickLook(String line) {
  String answer = ''
  node("${params.RUN_NODE ?: 'built-in'}") {
    checkout(changelog: false, poll: false, scm: scm)
    memoryFolder()
    withEnv(["TOOL_IMAGE=${toolImage()}"]) {
      sh 'mkdir -p ci-results'
      int rc = sh(returnStatus: true, script: tool(line) + ' > ci-results/look.txt')
      String[] out = readFile('ci-results/look.txt').trim().split('\n')
      if (rc == 0) { answer = out[out.length - 1].trim() }
      else { echo "could not look (exit ${rc}) – tried again in 2 minutes" }
    }
  }
  return answer
}

void waitForDraft() {
  String n = (params.DRAFT_PR ?: '').trim()
  if (!(n ==~ /[1-9][0-9]{0,5}/)) { error("WAIT_FOR_DRAFT needs DRAFT_PR (a PR number), got '${n}'") }
  currentBuild.description = "PR #${n}: waiting for the AI draft"
  long end = currentBuild.duration + 120 * 60000L
  while (true) {
    String answer = quickLook("ci/scripts/ai-draft-check.sh new ${n}")
    String[] f = answer.split(' ')
    if (f.length == 3 && f[0] == 'DRAFT' && f[1] == n && f[2] ==~ /[0-9a-f]{40}/) {
      env.FOUND_SHA = f[2]
      return
    }
    if (f[0] == 'HANDLED') {
      env.DRAFT_WAIT = 'stop'
      currentBuild.description = "PR #${n}: its AI draft is checked by another run – nothing to do here"
      return
    }
    if (currentBuild.duration >= end) { break }
    sleep(time: 2, unit: 'MINUTES')
  }
  env.DRAFT_WAIT = 'stop'
  currentBuild.description = "YELLOW – PR #${n}: no AI draft after 2 hours – open the task's runs in claude.ai; a draft that comes later is checked at 18:00 IST"
  unstable("PR #${n}: the cloud agent pushed no draft within 2 hours")
}

// env.ASK: "<N> <draft commit> <READY|GAPS>" per draft, separated by ';'
void askForApproval() {
  int rounds = 3, minutes = 30
  String checked = currentBuild.description ?: ''
  List waiting = [], notes = []
  for (String line in env.ASK.split(';')) { waiting.add(line) }
  for (int round = 1; round <= rounds && waiting.size() > 0; round++) {
    waiting = sendRequests(waiting, round, rounds, minutes, notes)
    long end = currentBuild.duration + minutes * 60000L
    while (waiting.size() > 0 && currentBuild.duration < end) {
      currentBuild.description = title(notes, waiting, "waiting for approval, message ${round} of ${rounds} sent", checked)
      sleep(time: 2, unit: 'MINUTES')
      waiting = lookForApprovals(waiting, notes)
    }
  }
  currentBuild.description = title(notes, waiting, 'NOT_APPROVED_TIMEOUT – nobody approved within 90 minutes; approve later: the next 09:00 IST Helm-PR-watch run starts the tests, or run Helm-automation by hand', checked)
}
String title(List notes, List waiting, String state, String checked) {
  List parts = []
  for (String note in notes) { parts.add(note) }
  for (String w in waiting) { parts.add("PR #${w.split(' ')[0]}: ${state}") }
  return parts.join(', ') + ' | ' + checked
}

List sendRequests(List waiting, int round, int rounds, int minutes, List notes) {
  List still = []
  node("${params.RUN_NODE ?: 'built-in'}") {
    checkout(changelog: false, poll: false, scm: scm)
    memoryFolder()
    withEnv(["TOOL_IMAGE=${toolImage()}"]) {
      for (String w in waiting) {
        String[] f = w.split(' ')
        String n = f[0]
        sh 'rm -f ci-results/approval-slack.json'
        int rc = 0
        withEnv(["PAGE_URL=${(env.PAGES ?: '').contains(" ${n} ") ? env.BUILD_URL + 'artifact/ci-results/ai-draft-check/pr-' + n + '/review.html' : ''}"]) {
          rc = sh(returnStatus: true, script: tool("ci/scripts/approved-tests.sh message ask ${n} ${f[1]} ${round} ${rounds} ${minutes} ${f[2]} ci-results/approval-slack.json"))
        }
        if (rc == 4) { notes.add("PR #${n}: closed – no approval needed"); continue }
        still.add(w)
        if (rc != 0) { notes.add("PR #${n}: message ${round} NOT sent (could not be written, see the log)"); continue }
        if (!sendSlack('ci-results/approval-slack.json')) { notes.add("PR #${n}: message ${round} NOT sent to Slack (see the log)") }
      }
    }
  }
  return still
}

List lookForApprovals(List waiting, List notes) {
  List still = []
  for (String w in waiting) {
    String n = w.split(' ')[0]
    String answer = quickLook("ci/scripts/approved-tests.sh go ${n}")
    String[] f = answer.split(' ', 5)
    if (f.length == 5 && f[0] == 'START' && f[1] == n && f[2] ==~ /[0-9a-f]{40}/) {
      try {
        build job: (params.TARGET_JOB ?: 'Helm-automation'), wait: false,
              parameters: [string(name: 'CHART_BRANCH', value: "pr/${n}"), string(name: 'PR_SHA', value: f[2])]
        notes.add("PR #${n}: APPROVED by ${f[4]} – Helm-automation started")
      } catch (e) {
        echo "could not start Helm-automation for PR #${n} (${e.getMessage()}) – tried again in 2 minutes"
        quickLook("ci/scripts/approved-tests.sh release ${n} ${f[2]} queued")
        still.add(w)
      }
    } else if (f[0] == 'RAN') { notes.add("PR #${n}: APPROVED – the approved tests were already started")
    } else if (f[0] == 'CLOSED') { notes.add("PR #${n}: approved, but the PR is closed – not started; run Helm-automation by hand if wanted")
    } else { echo answer; still.add(w) }
  }
  return still
}

// sendSlack(slack.json): posts its text with Jenkins' Slack plugin (bot Jenkins-AI, must be a member of the channel).
// The token stays inside the plugin: no shell and no script of ours ever sees it. true = Slack took the message;
// a Slack problem is only a log line and never changes the build result.
// The same function is in every pipeline that posts (ci/scripts/tests/slack-text_test.sh keeps the copies equal).
boolean sendSlack(String file) {
  if (params.SLACK_NOTIFY == false) { echo 'Slack: switched off (SLACK_NOTIFY)'; return false }
  try {
    timeout(time: 2, unit: 'MINUTES') {
      String text = ''
      withEnv(["SLACK_FILE=${file}", "SLACK_IMAGE=${params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'}"]) {
        text = sh(returnStdout: true, script: 'docker run --rm --network=none -u "$(id -u):$(id -g)" -v "$WORKSPACE":/workspace:ro -w /workspace "$SLACK_IMAGE" ci/scripts/slack-text.sh "$SLACK_FILE"').trim()
      }
      String now = currentBuild.currentResult
      // failOnError: without it slackSend only logs a refused message and we would report it as sent
      slackSend(channel: '#helm-automation-results', color: now == 'SUCCESS' ? 'good' : now == 'UNSTABLE' ? 'warning' : 'danger',
                message: text, tokenCredentialId: 'slack-integration-token', failOnError: true)
    }
    echo 'Slack: sent'
    return true
  } catch (e) {
    echo "Slack: NOT sent (${e}) – the build result is not changed. Check: Jenkins credential slack-integration-token, bot Jenkins-AI in #helm-automation-results"
    return false
  }
}
