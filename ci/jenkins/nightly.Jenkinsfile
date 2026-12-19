// =============================================================================
// Helm-nightly – Phase F (test plan F: nightly run + which commit broke it). ci/scripts/nightly.sh does the work.
//
// Every night: tests the LATEST uptycslabs main (MAIN_REPO / MAIN_BRANCH) with our suite (this job's checkout of
// helm-automation) – lint unit snapshots schemas catalog coverage, the same checks as every build – and for every red
// check says why: INFRA (could not run) · FLAKY (green when repeated) · SUITE (red on the main our suite already has:
// our problem) · BROKEN by PR #N (bisect over main's merges) · BEHIND (snapshots / catalog: PR #N not added to the suite
// yet) · INCOMPLETE (culprit not found). See the header of ci/scripts/nightly.sh.
// Result: SUCCESS = GREEN · UNSTABLE = YELLOW (only FLAKY / BEHIND) · FAILURE = RED. Slack (credential
// helm-slack-webhook) only when not GREEN. Read-only: fetches main without credentials, pushes nothing, no cluster.
//
// Jenkins setup (once): New Item -> Pipeline, name Helm-nightly, same folder as Helm-automation; Pipeline script from
// SCM: repo https://github.com/avivek-uptycs/kspm-helm-charts.git, branch helm-automation, Script Path
// ci/jenkins/nightly.Jenkinsfile. The first Build Now runs a real nightly (read-only). See ci/JENKINS_SETUP.md section 12.
// =============================================================================
pipeline {
  agent any

  parameters {
    string(name: 'MAIN_REPO', defaultValue: 'https://github.com/uptycslabs/kspm-helm-charts.git',
           description: 'Where tonight\'s main is read from (read-only, no credentials)')
    string(name: 'MAIN_BRANCH', defaultValue: 'main', description: 'Branch of MAIN_REPO to test (read-only)')
    string(name: 'CHECKS', defaultValue: 'lint unit snapshots schemas catalog coverage',
           description: 'Checks to run, any of: lint unit snapshots schemas catalog coverage (mutation is not a nightly check: hours on this agent)')
    string(name: 'MAX_PROBES', defaultValue: '10',
           description: 'Most bisect runs per red check (1-99). 10 covers ~1000 merged PRs since the suite\'s main')
    string(name: 'K8S_VERSIONS', defaultValue: '1.29.0 1.33.0', description: 'Kubernetes versions for the schemas check')
    string(name: 'TOOL_IMAGE', defaultValue: 'bparekhuptycs/kspm:helm-ci-tools-1.1', description: 'CI tool image')
    string(name: 'DOCKER_RUN_ARGS', defaultValue: '', description: 'Extra "docker run" options, e.g. --network=host')
    booleanParam(name: 'SLACK_NOTIFY', defaultValue: true,
           description: 'Send the summary to Slack when the night is not GREEN (credential helm-slack-webhook, Secret text). No credential = skipped; never changes the result')
  }

  triggers { cron('H 2 * * *') }      // once a night, ~02:00 (H spreads the start minute)

  options {
    disableConcurrentBuilds()
    timeout(time: 4, unit: 'HOURS')   // backstop: each check run has the pr-checks limits; bisect at most MAX_PROBES runs per check
    buildDiscarder(logRotator(numToKeepStr: '60'))
  }

  stages {
    stage('Nightly') {
      steps {
        script {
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
          sh "git -c safe.directory='*' fetch --quiet --no-tags ${repo} +refs/heads/${branch}:refs/nightly/main"
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          int rc
          // values go in through the environment: -e NAME takes the value from withEnv, never pasted into the command
          withEnv(["CHECKS=${checks}", "MAX_PROBES=${probes}", "K8S_VERSIONS=${k8s}"]) {
            rc = sh(returnStatus: true, script: "docker run --rm ${params.DOCKER_RUN_ARGS ?: ''} -u \"\$(id -u):\$(id -g)\" -e HOME=/tmp" +
                    " -e BUILD_URL -e CHECKS -e MAX_PROBES -e K8S_VERSIONS -e MAIN_REF=refs/nightly/main" +
                    " -v \"\$WORKSPACE\":/workspace -w /workspace ${image} ci/scripts/nightly.sh run")
          }
          if (rc == 0) { currentBuild.result = 'SUCCESS' }
          else if (rc == 3) { currentBuild.result = 'UNSTABLE' }
          else if (rc == 1) { currentBuild.result = 'FAILURE' }
          else { error("nightly.sh could not run (exit ${rc}) – nothing tested, see the log above") }
        }
      }
    }
  }

  post {
    always {
      script {
        if (fileExists('ci-results/nightly/summary.txt')) {
          String[] lines = readFile('ci-results/nightly/summary.txt').split('\n')
          String red = ''
          for (String l in lines) {             // plain loop: no sandbox approvals needed
            if (l ==~ /[a-z]+ +(INFRA|FLAKY|SUITE|BROKEN|BEHIND|INCOMPLETE) .*/) {
              String s = l.replaceAll(/ +/, ' ')
              red += (red ? ' | ' : '') + (s.length() > 80 ? s.substring(0, 80) : s)
            }
          }
          currentBuild.description = (lines.length > 0 ? lines[0].replace('Helm nightly: ', '') : '') + (red ? " – ${red}" : '')
        }
        if (params.SLACK_NOTIFY != false && fileExists('ci-results/nightly/slack.json')) {
          try {
            withCredentials([string(credentialsId: 'helm-slack-webhook', variable: 'SLACK_WEBHOOK')]) {
              timeout(time: 2, unit: 'MINUTES') { sh(returnStatus: true, script: 'ci/scripts/slack-send.sh ci-results/nightly/slack.json') }
            }
          } catch (e) {
            echo 'Slack: no webhook configured (Jenkins credential helm-slack-webhook, Secret text) or not reachable – skipped; build result unchanged'
          }
        }
      }
      archiveArtifacts artifacts: 'ci-results/nightly/**', allowEmptyArchive: true
    }
  }
}
