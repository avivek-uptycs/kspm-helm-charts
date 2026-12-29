// =============================================================================
// Helm-regression – Phase F (test plan F: regression run + which commit broke it). ci/scripts/regression.sh does the work.
//
// Every night: tests the LATEST uptycslabs main (MAIN_REPO / MAIN_BRANCH) with our suite (this job's checkout of
// helm-automation) – lint unit snapshots schemas catalog coverage, the same checks as every build – and for every red
// check says why: INFRA (could not run) · FLAKY (green when repeated) · SUITE (red on the main our suite already has:
// our problem) · BROKEN by PR #N (bisect over main's merges) · BEHIND (snapshots / catalog: PR #N not added to the suite
// yet) · INCOMPLETE (culprit not found). See the header of ci/scripts/regression.sh.
// Result: SUCCESS = GREEN · UNSTABLE = YELLOW (only FLAKY / BEHIND) · FAILURE = RED. Slack (bot
// Jenkins-AI, credential slack-integration-token) after every run: one message in plain words
// (ci/scripts/regression-message.sh), also when the run could not finish, with a link to the page of every test case
// (ci/scripts/regression-page.sh -> ci-results/regression/test-cases.html). Read-only: fetches main without credentials, pushes nothing.
// H4 (UPGRADE_MATRIX, on): then tonight's main is the TARGET of ci/scripts/upgrade-matrix.sh – the newest release of
// each of the 3 newest minor lines upgraded to it on throwaway kind clusters on this agent (never the QA cluster).
// Red when an upgrade check fails, yellow when something could not be checked; no bisect (each run ~15-25 min).
// Then three steps on REAL temporary clusters, tonight's main again (ci/scripts/regression-clusters.sh, each with its own
// tick box, all on): FRESH_INSTALL (both charts on a new cluster) · CLUSTER_FEATURES (the customers' options) · PR_CASES
// (the cluster cases of every merged PR). Same colours, no bisect. A red step does not stop the next one.
//
// Jenkins setup (once): New Item -> Pipeline, name Helm-regression, same folder as Helm-automation; Pipeline script from
// SCM: repo https://github.com/avivek-uptycs/kspm-helm-charts.git, branch helm-automation, Script Path
// ci/jenkins/regression.Jenkinsfile. The first Build Now runs a real regression (read-only). See ci/JENKINS_SETUP.md section 12.
// =============================================================================
pipeline {
  agent any

  parameters {
    string(name: 'MAIN_REPO', defaultValue: 'https://github.com/uptycslabs/kspm-helm-charts.git',
           description: 'Where tonight\'s main is read from (read-only, no credentials)')
    string(name: 'MAIN_BRANCH', defaultValue: 'main', description: 'Branch of MAIN_REPO to test (read-only)')
    string(name: 'CHECKS', defaultValue: 'lint unit snapshots schemas catalog coverage',
           description: 'Checks to run, any of: lint unit snapshots schemas catalog coverage (mutation is not a regression check: hours on this agent)')
    string(name: 'MAX_PROBES', defaultValue: '10',
           description: 'Most bisect runs per red check (1-99). 10 covers ~1000 merged PRs since the suite\'s main')
    string(name: 'K8S_VERSIONS', defaultValue: '1.29.0 1.33.0', description: 'Kubernetes versions for the schemas check')
    string(name: 'TOOL_IMAGE', defaultValue: 'bparekhuptycs/kspm:helm-ci-tools-1.1', description: 'CI tool image')
    string(name: 'DOCKER_RUN_ARGS', defaultValue: '', description: 'Extra "docker run" options, e.g. --network=host')
    booleanParam(name: 'UPGRADE_MATRIX', defaultValue: true,
           description: 'H4: after the checks, upgrade the newest release of each of the 3 newest minor lines (published Helm repo) to tonight\'s main on throwaway kind clusters on this agent (~15-25 min). Red = an upgrade breaks, yellow = something could not be checked')
    booleanParam(name: 'FRESH_INSTALL', defaultValue: true,
           description: 'After the upgrade matrix: install both charts of tonight\'s main on brand-new temporary clusters on this agent (~20 min)')
    booleanParam(name: 'CLUSTER_FEATURES', defaultValue: true,
           description: 'Then: the customers\' options (own namespace, own CA secret, tolerations, ...) on temporary clusters (~10 min)')
    booleanParam(name: 'PR_CASES', defaultValue: true,
           description: 'Then: the cluster cases of every merged PR (ci/cluster-cases/pr-<N>/): does main still do what the PR promised? (~5 min)')
    booleanParam(name: 'SLACK_NOTIFY', defaultValue: true,
           description: 'Send one message with the result to Slack after every run, good or bad (bot Jenkins-AI, credential slack-integration-token). No credential = skipped; never changes the result')
  }

  // once a night, 00:00-00:59 IST (H = a fixed minute Jenkins picks); normally done (~1-1.5 h) before Helm-selftest at 03:00 IST
  triggers { cron('''TZ=Asia/Kolkata
H 0 * * *''') }

  options {
    disableConcurrentBuilds()
    timeout(time: 8, unit: 'HOURS')   // backstop: each check run has the pr-checks limits; bisect at most MAX_PROBES runs per check
    buildDiscarder(logRotator(numToKeepStr: '60'))
  }

  stages {
    stage('Regression') {
      steps {
        script {
          sh 'rm -rf ci-results/regression'     // never report last night's result when this run stops early
          // params are empty on the very first build of a new job: fall back to the defaults
          String repo = (params.MAIN_REPO ?: 'https://github.com/uptycslabs/kspm-helm-charts.git').trim()
          String branch = (params.MAIN_BRANCH ?: 'main').trim()
          String checks = (params.CHECKS ?: 'lint unit snapshots schemas catalog coverage').trim()
          String probes = (params.MAX_PROBES ?: '10').trim()
          String k8s = (params.K8S_VERSIONS ?: '1.29.0 1.33.0').trim()
          if (!(repo ==~ /https:\/\/[A-Za-z0-9.\/_-]+/)) { error("bad MAIN_REPO '${repo}'") }
          if (!(branch ==~ /[A-Za-z0-9][A-Za-z0-9._\/-]*/)) { error("bad MAIN_BRANCH '${branch}'") }
          if (!(checks ==~ /(lint|unit|snapshots|schemas|catalog|coverage)( (lint|unit|snapshots|schemas|catalog|coverage))*/)) {
            error("CHECKS: space-separated words from lint unit snapshots schemas catalog coverage, got '${checks}'")
          }
          if (!(probes ==~ /[1-9][0-9]?/)) { error("MAX_PROBES must be 1-99, got '${probes}'") }
          if (!(k8s ==~ /[0-9]+\.[0-9]+\.[0-9]+( [0-9]+\.[0-9]+\.[0-9]+)*/)) { error("bad K8S_VERSIONS '${k8s}'") }
          sh "git -c safe.directory='*' fetch --quiet --no-tags ${repo} +refs/heads/${branch}:refs/regression/main"
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          int rc
          // values go in through the environment: -e NAME takes the value from withEnv, never pasted into the command
          withEnv(["CHECKS=${checks}", "MAX_PROBES=${probes}", "K8S_VERSIONS=${k8s}"]) {
            rc = sh(returnStatus: true, script: "docker run --rm ${params.DOCKER_RUN_ARGS ?: ''} -u \"\$(id -u):\$(id -g)\" -e HOME=/tmp" +
                    " -e CHECKS -e MAX_PROBES -e K8S_VERSIONS -e MAIN_REF=refs/regression/main" +
                    " -v \"\$WORKSPACE\":/workspace -w /workspace ${image} ci/scripts/regression.sh run")
          }
          if (rc == 0) { currentBuild.result = 'SUCCESS' }
          else if (rc == 3) { currentBuild.result = 'UNSTABLE' }
          else if (rc == 1) { currentBuild.result = 'FAILURE' }
          else { error("regression.sh could not run (exit ${rc}) – nothing tested, see the log above") }
        }
      }
    }
    // H4: tonight's main (refs/regression/main, fetched above) unpacked into .regression-um/ – the workspace's own charts stay
    // untouched – and used as the target of the upgrade matrix. On the agent itself (Docker for kind, like Fresh install).
    stage('Upgrade matrix') {
      when { expression { return params.UPGRADE_MATRIX != false } }   // first build of a new job: params empty = on
      steps {
        script {
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          int rc = 2
          env.UM_STATE = 'started'
          withEnv(["RUN_ID=n${env.BUILD_NUMBER}", "UM_PREFIX=helm-um-n${env.BUILD_NUMBER}-", "UM_CHARTS_DIR=.regression-um/charts",
                   "RESULTS_DIR=ci-results/regression/upgrade-matrix", "KIND_PRELOAD=1", "TOOL_IMAGE=${image}", "DOCKER_RUN_ARGS=${params.DOCKER_RUN_ARGS ?: ''}"]) {
            try {
              sh 'rm -rf .regression-um && mkdir -p .regression-um && git -c safe.directory=\'*\' archive refs/regression/main charts | tar -x -C .regression-um'
              timeout(time: 120, unit: 'MINUTES') { rc = sh(returnStatus: true, script: 'ci/scripts/upgrade-matrix.sh') }
            } finally {
              timeout(time: 5, unit: 'MINUTES') {
                sh '''
                  left=$(docker ps -aq --filter "name=^${UM_PREFIX}")
                  if [ -n "$left" ]; then
                    echo "Upgrade matrix: removing this build's kind clusters (left by an abort or timeout)"
                    docker rm -f -v $left >/dev/null || true
                  fi
                  rm -rf .regression-um
                '''
              }
            }
          }
          env.UM_STATE = rc == 0 ? 'passed' : rc == 1 ? 'red' : rc == 3 ? 'yellow' : 'error'
          // the note is added to the build title in post (post writes the title from the regression summary)
          env.UM_NOTE = rc == 0 ? '' : " – upgrade matrix ${rc == 1 ? 'RED' : rc == 3 ? 'YELLOW' : 'did not run'}"
          if (rc == 0) { echo 'Upgrade matrix: every released line upgrades to tonight\'s main' }
          else if (rc == 3) { unstable('Upgrade matrix: something could not be checked (see ci-results/regression/upgrade-matrix/upgrade-matrix.txt)') }
          else if (rc == 1) { currentBuild.result = 'FAILURE'; echo 'Upgrade matrix: an upgrade from a released version to tonight\'s main FAILED' }
          else { error("upgrade-matrix.sh could not run (exit ${rc}) – nothing checked, see the log above") }
        }
      }
    }
    // Real temporary clusters: every step reports its own end in CL_<step> (read by the Slack message)
    stage('Fresh install') {
      when { expression { return params.FRESH_INSTALL != false } }
      steps { script { env.CL_FRESH = 'started'; env.CL_FRESH = clusterStep('fresh-install', 90) } }
    }
    stage('Cluster features') {
      when { expression { return params.CLUSTER_FEATURES != false } }
      steps { script { env.CL_FEATURES = 'started'; env.CL_FEATURES = clusterStep('features', 60) } }
    }
    stage('PR cluster cases') {
      when { expression { return params.PR_CASES != false } }
      steps { script { env.CL_CASES = 'started'; env.CL_CASES = clusterStep('pr-cases', 60) } }
    }
  }

  post {
    always {
      script {
        if (fileExists('ci-results/regression/summary.txt')) {
          String[] lines = readFile('ci-results/regression/summary.txt').split('\n')
          String red = ''
          for (String l in lines) {             // plain loop: no sandbox approvals needed
            if (l ==~ /[a-z]+ +(INFRA|FLAKY|SUITE|BROKEN|BEHIND|INCOMPLETE) .*/) {
              String s = l.replaceAll(/ +/, ' ')
              red += (red ? ' | ' : '') + (s.length() > 80 ? s.substring(0, 80) : s)
            }
          }
          currentBuild.description = (lines.length > 0 ? lines[0].replace('Helm regression: ', '') : '') + (red ? " – ${red}" : '')
        }
        if (env.UM_NOTE) { currentBuild.description = (currentBuild.description ?: '') + env.UM_NOTE }
        if (env.CL_NOTE) { currentBuild.description = (currentBuild.description ?: '') + env.CL_NOTE }
        // one message for the whole run, from the recorded results. If it cannot be made, say that – never stay silent
        // also with SLACK_NOTIFY off: the page takes its verdict from the message; sendSlack then sends nothing
        String msg = 'ci-results/regression/slack.json'
        try {
          withEnv(["JOB_RESULT=${currentBuild.currentResult}", "UM_STATE=${params.UPGRADE_MATRIX == false ? 'off' : (env.UM_STATE ?: 'none')}",
                   "FRESH_STATE=${params.FRESH_INSTALL == false ? 'off' : (env.CL_FRESH ?: 'none')}",
                   "FEATURES_STATE=${params.CLUSTER_FEATURES == false ? 'off' : (env.CL_FEATURES ?: 'none')}",
                   "CASES_STATE=${params.PR_CASES == false ? 'off' : (env.CL_CASES ?: 'none')}",
                   "MAIN_REPO=${params.MAIN_REPO ?: 'https://github.com/uptycslabs/kspm-helm-charts.git'}", "MSG_IMAGE=${params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'}"]) {
            sh 'docker run --rm --network=none -u "$(id -u):$(id -g)" -e BUILD_URL -e JOB_RESULT -e UM_STATE -e FRESH_STATE -e FEATURES_STATE -e CASES_STATE -e MAIN_REPO -v "$WORKSPACE":/workspace -w /workspace "$MSG_IMAGE" ci/scripts/regression-message.sh'
            // the page with every test case + its link in the message; a problem with the page never changes the result
            try {
              timeout(time: 5, unit: 'MINUTES') {
                sh 'docker run --rm --network=none -u "$(id -u):$(id -g)" -e HOME=/tmp -e BUILD_URL -e UM_STATE -e FRESH_STATE -e FEATURES_STATE -e CASES_STATE -e MAIN_REPO -e TOOL_IMAGE="$MSG_IMAGE" -v "$WORKSPACE":/workspace -w /workspace "$MSG_IMAGE" ci/scripts/regression-page.sh'
              }
            } catch (e) { echo "Report page: not made (${e}) – the result and the Slack message are not changed" }
          }
        } catch (e) {
          echo "Slack: the message could not be made (${e})"
          writeFile file: msg, text: "{\"text\": \":red_circle: *Helm-regression: the result message could not be made*\\nThe build ended ${currentBuild.currentResult}. Please open it: ${env.BUILD_URL}\"}"
        }
        sendSlack(msg)
      }
      archiveArtifacts artifacts: 'ci-results/regression/**', allowEmptyArchive: true
    }
  }
}

// sendSlack(slack.json): posts its text with Jenkins' Slack plugin (bot Jenkins-AI, must be a member of the channel).
// The token stays inside the plugin: no shell and no script of ours ever sees it. true = Slack took the message;
// a Slack problem is only a log line and never changes the build result.
// The same function is in every pipeline that posts (ci/scripts/tests/slack-text_test.sh keeps the copies equal).
// One step of ci/scripts/regression-clusters.sh, on the agent itself (Docker for kind, not in the tool image). Returns how it
// ended: passed (exit 0) | red (1) | yellow (3) | error (anything else: red, but the next step still runs). An abort or the time
// limit is not caught: the run stops there. Clusters: helm-e2- / helm-cf- / helm-sc-n<build>-*; finally removes exactly this
// build's, WITH their volumes (E5), when the script could not do it itself.
String clusterStep(String step, int minutes) {
  int rc = 2
  withEnv(["RUN_ID=n${env.BUILD_NUMBER}", "MAIN_REF=refs/regression/main", "CL_LEFT=helm-(e2|cf|sc)-n${env.BUILD_NUMBER}-",
           "TOOL_IMAGE=${params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'}", "DOCKER_RUN_ARGS=${params.DOCKER_RUN_ARGS ?: ''}"]) {
    try {
      timeout(time: minutes, unit: 'MINUTES') { rc = sh(returnStatus: true, script: "ci/scripts/regression-clusters.sh ${step}") }
    } finally {
      timeout(time: 5, unit: 'MINUTES') {
        sh '''
          left=$(docker ps -aq --filter "name=^${CL_LEFT}")
          if [ -n "$left" ]; then
            echo "Removing this build's kind clusters (left by an abort or timeout)"
            docker rm -f -v $left >/dev/null || true
          fi
          rm -rf .regression-cl
        '''
      }
    }
  }
  if (rc == 0) { return 'passed' }
  env.CL_NOTE = (env.CL_NOTE ?: '') + " – ${step} ${rc == 1 ? 'RED' : rc == 3 ? 'YELLOW' : 'did not run'}"
  if (rc == 3) { unstable("${step}: something could not be checked (see ci-results/regression/clusters/${step}.txt)"); return 'yellow' }
  currentBuild.result = 'FAILURE'
  echo(rc == 1 ? "${step}: FAILED on tonight's main (see ci-results/regression/clusters/${step}.txt)" : "${step}: could not run (exit ${rc}) – nothing is known, see the log above")
  return rc == 1 ? 'red' : 'error'
}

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
