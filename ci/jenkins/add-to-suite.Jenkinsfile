// =============================================================================
// Helm-add-to-suite – PR automation plan, piece 9 (ci/PR_AUTOMATION_PLAN.md 4.9, ci/scripts/add-to-suite.sh).
//
// Started by Helm-PR-watch (stage "Watch merges") once per PR merged into uptycslabs main (PR_NUMBER, MERGE_SHA),
// or by hand right after a merge: only PR_NUMBER is needed then (MERGE_SHA empty = looked up on main). Both ways may
// happen for the same PR: a PR that is already in the suite is not added again (add-to-suite.sh, "Never twice").
// Slack: added / QA must review / practice run / failed – never for "already added". Builds the bot branch auto-tests/pr-<N> from helm-automation of OUR FORK:
//   Prepare  (no credentials) merge main at the PR's merge commit, update snapshots, move the PR's reviewed tests
//            ci/generated/pr-<N>/ into charts/<chart>/tests/pr<N>_<feature>_test.yaml, add PR + tests to the catalog.
//   Check    (no credentials) no-weakening check + lint unit snapshots schemas catalog coverage on that branch.
//   Publish  (the ONLY stage with the token, Jenkins credential helm-bot-github-token, Secret text) – only when
//            PUBLISH is ticked: push auto-tests/pr-<N> to our fork, open/update the fork PR -> helm-automation;
//            fast-forward helm-automation only when everything added was already reviewed by a person and every check
//            is green (decision automerge). Never writes to uptycslabs (refused by the script).
//            PUBLISH off = dry run: everything above, then only says what it would push.
// Result: SUCCESS = merged into helm-automation (or nothing to add); UNSTABLE = fork PR waits for QA (or dry run);
//         FAILURE = merge conflict (a person merges main into helm-automation) or BLOCKED (the branch would weaken
//         the suite – a bug in the bot, nothing is pushed).
//
// Jenkins setup (once): New Item -> Pipeline, name Helm-add-to-suite, same folder as Helm-automation; Pipeline script
// from SCM: repo https://github.com/avivek-uptycs/kspm-helm-charts.git, branch helm-automation, Script Path
// ci/jenkins/add-to-suite.Jenkinsfile. See ci/JENKINS_SETUP.md section 11.
// =============================================================================
pipeline {
  agent any

  parameters {
    string(name: 'PR_NUMBER', defaultValue: '', description: 'The merged PR, only the number (e.g. 66). Not merged yet = nothing happens; already added = nothing is added twice')
    string(name: 'MERGE_SHA', defaultValue: '', description: 'Leave empty: found by itself. (Its merge commit on main, 40 hex characters; Helm-PR-watch sets it)')
    booleanParam(name: 'PUBLISH', defaultValue: false,
           description: 'Push auto-tests/<N> to our fork, open the fork PR, and merge it into helm-automation when nothing needs QA. Needs the Jenkins credential helm-bot-github-token (Secret text, fine-grained token for avivek-uptycs/kspm-helm-charts only). Off = dry run')
    booleanParam(name: 'SLACK_NOTIFY', defaultValue: true,
           description: 'Tell Slack the result (bot Jenkins-AI, credential slack-integration-token). A Slack problem never changes the result')
    string(name: 'FORK_SLUG', defaultValue: 'avivek-uptycs/kspm-helm-charts',
           description: 'Our fork (owner/repo) – the bot writes only here; uptycslabs is always refused')
    string(name: 'UPSTREAM_REPO', defaultValue: 'https://github.com/uptycslabs/kspm-helm-charts.git',
           description: 'Where main is read from (read-only)')
    string(name: 'MAIN_BRANCH', defaultValue: 'main',
           description: 'Branch of UPSTREAM_REPO that plays "main" (read-only). Keep main; e2e-main only for the end-to-end test in our fork')
    string(name: 'BASE_BRANCH', defaultValue: 'helm-automation',
           description: 'Branch of our fork the bot builds on and merges into: helm-automation, or e2e-<name> (throwaway test branch). Anything else is refused')
    string(name: 'TOOL_IMAGE', defaultValue: 'bparekhuptycs/kspm:helm-ci-tools-1.1', description: 'CI tool image')
    string(name: 'DOCKER_RUN_ARGS', defaultValue: '', description: 'Extra "docker run" options, e.g. --network=host')
  }

  options {
    disableConcurrentBuilds()            // each run builds on the helm-automation the previous one may have moved
    timeout(time: 90, unit: 'MINUTES')
    buildDiscarder(logRotator(numToKeepStr: '100'))
  }

  stages {
    stage('Prepare') {
      steps {
        script {
          String n = (params.PR_NUMBER ?: '').trim(), sha = (params.MERGE_SHA ?: '').trim()
          if (!(n ==~ /[1-9][0-9]*/)) { error("PR_NUMBER must be a number, got '${n}'") }
          sh 'rm -rf ci-results/add-to-suite'            // never show or send an earlier build's result
          if (sha && !(sha ==~ /[0-9a-f]{40}/)) { error("MERGE_SHA must be 40 lowercase hex characters, got '${sha}'") }
          String upstream = (params.UPSTREAM_REPO ?: '').trim()
          if (!(upstream ==~ /https:\/\/[A-Za-z0-9.\/_-]+/)) { error("bad UPSTREAM_REPO '${upstream}'") }
          String mainBranch = (params.MAIN_BRANCH ?: 'main').trim(), base = (params.BASE_BRANCH ?: 'helm-automation').trim()
          if (!(mainBranch ==~ /[A-Za-z0-9][A-Za-z0-9._\/-]*/)) { error("bad MAIN_BRANCH '${mainBranch}'") }
          if (!(base == 'helm-automation' || base ==~ /e2e-[A-Za-z0-9._-]+/)) { error("BASE_BRANCH must be helm-automation or e2e-<name>, got '${base}'") }
          env.ATS_PR = n; env.ATS_BASE_BRANCH = base
          sh "git -c safe.directory='*' fetch --quiet --no-tags ${upstream} +refs/heads/${mainBranch}:refs/add-to-suite/main"
          if (!sha) {                                      // started by hand with the PR number only
            int frc = sh(returnStatus: true, script: "mkdir -p ci-results && ${dockerRun(false)} ci/scripts/add-to-suite.sh find ${n} > ci-results/merge-sha.txt")
            if (frc == 3) {
              currentBuild.description = "PR #${n} is not merged into main yet – nothing to add"
              currentBuild.result = 'NOT_BUILT'
              error("PR #${n} is not merged into main yet: run this job after the merge")
            }
            sha = frc == 0 ? readFile('ci-results/merge-sha.txt').trim() : ''
            if (!(sha ==~ /[0-9a-f]{40}/)) { error("could not find the merge commit of PR #${n} (see the log above)") }
          }
          currentBuild.displayName = "#${env.BUILD_NUMBER} PR ${n} @ ${sha.substring(0, 7)}" + (base == 'helm-automation' ? '' : " -> ${base}")
          if (base == 'helm-automation') {
            env.ATS_BASE_REF = 'HEAD'                      // the job's own checkout of helm-automation
          } else {                                         // a throwaway test branch of our fork (read-only fetch, no token)
            sh "git -c safe.directory='*' fetch --quiet --no-tags https://github.com/${forkSlug()}.git +refs/heads/${base}:refs/add-to-suite/base"
            env.ATS_BASE_REF = 'refs/add-to-suite/base'
          }
          int rc = sh(returnStatus: true, script: "${dockerRun(false)} ci/scripts/add-to-suite.sh prepare ${n} ${sha}")
          if (rc == 2) { error('add-to-suite prepare: usage / setup error (see the log above)') }
          if (rc == 1) { currentBuild.result = 'FAILURE'; currentBuild.description = 'merge conflict – a person merges main into helm-automation' }
        }
      }
    }
    stage('Check') {
      when { expression { decision() == 'prepared' } }
      steps {
        script {
          int rc = sh(returnStatus: true, script: "${dockerRun(false)} ci/scripts/add-to-suite.sh check ${env.ATS_PR}")
          if (rc == 2) { error('add-to-suite check: setup error (see the log above)') }
        }
      }
    }
    stage('Publish') {
      when { expression { decision() in ['automerge', 'needs-qa'] } }
      steps {
        script {
          // the script that holds the token must be the job's own, unchanged by earlier stages
          sh "git -c safe.directory='*' diff --quiet HEAD -- ci/scripts/add-to-suite.sh"
          if (params.PUBLISH) {
            withCredentials([string(credentialsId: 'helm-bot-github-token', variable: 'GH_TOKEN')]) {
              // -e GH_TOKEN passes the NAME; docker takes the value from the environment (never in the command line)
              sh "${dockerRun(true)} ci/scripts/add-to-suite.sh publish ${env.ATS_PR}"
            }
          } else {
            sh "${dockerRun(false)} env DRY_RUN=1 ci/scripts/add-to-suite.sh publish ${env.ATS_PR}"
          }
        }
      }
    }
  }

  post {
    always {
      script {
        String d = decision(), pub = fileExists('ci-results/add-to-suite/published') ? readFile('ci-results/add-to-suite/published').trim() : ''
        String text = [automerge: 'all reviewed + green', 'needs-qa': 'waits for QA review', blocked: 'BLOCKED – would weaken the suite',
                       nothing: 'already in the suite – nothing to add', conflict: 'merge conflict', prepared: 'not checked'][d] ?: (d ?: 'no result')
        if (d == 'blocked') { currentBuild.result = 'FAILURE' }
        else if (d == 'needs-qa' || (d == 'automerge' && pub != 'merged')) { if (currentBuild.result == null || currentBuild.result == 'SUCCESS') { currentBuild.result = 'UNSTABLE' } }
        String how = !params.PUBLISH && d in ['automerge', 'needs-qa'] ? ' (dry run, nothing pushed)' : (pub ? " – ${pub}" : '')
        if (d != 'conflict' && currentBuild.result != 'NOT_BUILT') { currentBuild.description = "${text}${how}" }
      }
      archiveArtifacts artifacts: 'ci-results/add-to-suite/**', allowEmptyArchive: true
      script {
        // Slack last; a problem here is only a log line
        if (env.ATS_PR && params.SLACK_NOTIFY != false) {
          try {
            sh "${dockerRun(false)} env JOB_RESULT=${currentBuild.currentResult} PUBLISHING=${params.PUBLISH ? 'yes' : 'no'} ci/scripts/add-to-suite.sh message ${env.ATS_PR} ci-results/add-to-suite-slack.json"
            if (fileExists('ci-results/add-to-suite-slack.json')) { sendSlack('ci-results/add-to-suite-slack.json') }
          } catch (e) { echo "Slack: no message written (${e}) – the build result is not changed" }
        }
      }
    }
  }
}

String decision() {
  return fileExists('ci-results/add-to-suite/decision') ? readFile('ci-results/add-to-suite/decision').trim() : ''
}

String forkSlug() {
  String fork = (params.FORK_SLUG ?: 'avivek-uptycs/kspm-helm-charts').trim()
  if (!(fork ==~ /[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/)) { error("bad FORK_SLUG '${fork}'") }
  return fork
}

// The tool image, this workspace at /workspace. withToken: pass the env var GH_TOKEN by name only (publish).
// BASE_REF / BASE_BRANCH were validated in Prepare.
String dockerRun(boolean withToken) {
  String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
  return "docker run --rm ${params.DOCKER_RUN_ARGS ?: ''} -u \"\$(id -u):\$(id -g)\" -e HOME=/tmp -e BUILD_URL -e FORK_SLUG=${forkSlug()}" +
         " -e BASE_REF=${env.ATS_BASE_REF} -e BASE_BRANCH=${env.ATS_BASE_BRANCH}" +
         (withToken ? ' -e GH_TOKEN' : '') + " -v \"\$WORKSPACE\":/workspace -w /workspace ${image}"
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
