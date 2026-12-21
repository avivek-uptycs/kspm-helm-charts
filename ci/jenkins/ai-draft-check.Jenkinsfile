// =============================================================================
// Helm-AI-draft-check – piece 7 (ci/ai/README.md): checks the AI drafts the scheduled Claude cloud agent pushed to our
// fork (branches claude/ai-tests-pr-<N>) in the CI tool image. ci/scripts/ai-draft-check.sh does the work: our own guard
// again (the agent's own run is not proof), then only the draft's spec + tests on a copy of helm-automation, the PR's
// charts (use-chart-branch.sh pr/<N>), Spec (check-spec) and Validate (validator main vs PR).
//
// Started by:
//   - Helm-PR-watch, stage "AI drafts" (3 runs a weekday, 09/12/15 IST): DRAFT_PR=<N> DRAFT_SHA=<commit> for each draft
//     commit it has not started yet
//   - a safety net at ~18:00 IST on weekdays: DRAFT_PR empty = every draft commit this job has not checked yet (catches
//     anything missed while the watcher was down; a few seconds when there is nothing new)
//   - by hand: Build with Parameters, DRAFT_PR=<N> (checks the branch's current commit now, also when checked before)
// Result: green READY (spec OK + validator PASS: ready for QA review) / SUPERSEDED (QA already committed files for that
// PR) / nothing new · yellow GAPS / CONFLICT (PR conflicts with main) · red BROKEN / REJECTED · red error = could not
// check. Slack (credential helm-slack-webhook) whenever a draft was checked; never on an empty run.
// Safe: no credentials while checking, no kubeconfig, no cluster; network only to fetch the public repos (and the GitHub
// API, no login, for the PR's origin). The draft branch's own scripts / Jenkinsfile never run – only its YAML files are
// used, after our guard allowed them.
//
// Jenkins setup (once): New Item -> Pipeline, name Helm-AI-draft-check, same folder as Helm-automation; Pipeline script
// from SCM: repo https://github.com/avivek-uptycs/kspm-helm-charts.git, branch helm-automation, Script Path
// ci/jenkins/ai-draft-check.Jenkinsfile. The first Build Now runs the safety-net check (finds nothing until the agent
// has pushed a draft). See ci/JENKINS_SETUP.md section 14.
// =============================================================================
pipeline {
  agent any

  parameters {
    string(name: 'DRAFT_PR', defaultValue: '',
           description: 'PR number whose draft (branch claude/ai-tests-pr-<N> of our fork) to check now. Empty = every draft commit not checked yet')
    string(name: 'DRAFT_SHA', defaultValue: '',
           description: 'Set by Helm-PR-watch: the draft commit it saw (a warning if the branch moved since). Leave empty by hand')
    string(name: 'TOOL_IMAGE', defaultValue: 'bparekhuptycs/kspm:helm-ci-tools-1.1', description: 'CI tool image')
    booleanParam(name: 'SLACK_NOTIFY', defaultValue: true,
           description: 'Tell Slack the result when a draft was checked (credential helm-slack-webhook, Secret text). No credential = skipped; never changes the result')
  }

  triggers {
    // safety net, weekdays ~18:00 IST (after the cloud agent's last run at 16:07 and the watcher's last at ~15:00)
    cron('''TZ=Asia/Kolkata
H 18 * * 1-5''')
  }

  options {
    disableConcurrentBuilds()   // two checks at once would share the work copy and the memory of checked drafts
    timeout(time: 3, unit: 'HOURS')
    buildDiscarder(logRotator(numToKeepStr: '100'))
  }

  stages {
    stage('Check drafts') {
      steps {
        script {
          // params are empty on the very first build of a new job: fall back to the defaults
          String pr = (params.DRAFT_PR ?: '').trim()
          String sha = (params.DRAFT_SHA ?: '').trim()
          String image = (params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1').trim()
          if (!(pr ==~ /([1-9][0-9]{0,5})?/)) { error("DRAFT_PR must be a PR number, got '${pr}'") }
          if (!(sha ==~ /([0-9a-f]{40})?/)) { error("DRAFT_SHA must be a full commit (40 hex) or empty, got '${sha}'") }
          if (sha && !pr) { error('DRAFT_SHA needs DRAFT_PR') }
          if (!(image ==~ /[A-Za-z0-9][A-Za-z0-9._\/:@-]*/)) { error("bad TOOL_IMAGE '${image}'") }
          currentBuild.description = pr ? "PR #${pr} running" : 'new drafts running'
          sh 'git clean -ffdxq -e .cache/'   // keep the memory of checked drafts (.cache/ai-draft-check/) between builds
          int rc
          // values go in through the environment: -e NAME takes the value from withEnv, never pasted into the command.
          // no kubeconfig, no credentials, only the workspace mounted.
          withEnv(["DRAFT_PR=${pr}", "DRAFT_SHA=${sha}", "TOOL_IMAGE=${image}"]) {
            rc = sh(returnStatus: true, script: 'docker run --rm --init -u "$(id -u):$(id -g)" -e HOME=/tmp' +
                    ' -e KUBECONFIG=/nonexistent -e DRAFT_PR -e DRAFT_SHA -e BUILD_URL' +
                    ' -v "$WORKSPACE":/workspace -w /workspace "$TOOL_IMAGE"' +
                    ' sh -c \'if [ -n "$DRAFT_PR" ]; then exec ci/scripts/ai-draft-check.sh check "$DRAFT_PR" $DRAFT_SHA; else exec ci/scripts/ai-draft-check.sh auto; fi\'')
          }
          if (rc == 0) { currentBuild.result = 'SUCCESS' }
          else if (rc == 3) { unstable('AI draft: GAPS or CONFLICT – see the summary (QA can still review; the draft needs more or the PR must be updated)') }
          else if (rc == 1) { currentBuild.result = 'FAILURE' }
          else { error("ai-draft-check.sh could not check (exit ${rc}) – nothing proven, see the log above") }
        }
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
        // slack.json exists only when at least one draft was checked
        if (params.SLACK_NOTIFY != false && fileExists('ci-results/ai-draft-check/slack.json')) {
          try {
            withCredentials([string(credentialsId: 'helm-slack-webhook', variable: 'SLACK_WEBHOOK')]) {
              timeout(time: 2, unit: 'MINUTES') { sh(returnStatus: true, script: 'ci/scripts/slack-send.sh ci-results/ai-draft-check/slack.json') }
            }
          } catch (e) {
            echo 'Slack: no webhook configured (Jenkins credential helm-slack-webhook, Secret text) or not reachable – skipped; build result unchanged'
          }
        }
      }
      archiveArtifacts artifacts: 'ci-results/ai-draft-check/**', allowEmptyArchive: true
    }
  }
}
