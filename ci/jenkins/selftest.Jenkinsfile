// =============================================================================
// Helm-selftest – review item H1: the framework's own self-tests run automatically. ci/scripts/selftest.sh does the work.
//
// Every push to helm-automation (Jenkins polls the fork every 5 min – GitHub cannot reach this Jenkins): tier QUICK =
// bash -n on every script + every ci/scripts/tests/*_test.sh except the slow ones (Fresh install, cluster-scenarios,
// pr-checks), which still run when something they use changed since the last green build. ~20-25 min.
// Every night (~03:00 IST, after Helm-regression): tier FULL = every *_test.sh AND every *_breaks.sh (planted bugs). ~3-4 h.
// Result: SUCCESS = every test passed and every break was caught · FAILURE = anything else (summary in the build title,
// one row per test / break on the Test Result page, repro command per red file). No retry: a flaky test stays red.
// Safe: runs only this branch's own code, in the tool image, with no credentials and no kubeconfig. Network stays on:
// kubeconform (schema checks inside 4 test files) downloads Kubernetes schemas from GitHub.
// Shellcheck gate (both tiers, ~10 s): every tracked ci/*.sh, -S warning, image pinned by digest, no network, workspace
// read-only, no credentials. Its result is the "shellcheck" row of selftest.sh (fail closed there) – the self-tests still
// run after a shellcheck failure, so one build shows both.
// Slack (bot Jenkins-AI, credential slack-integration-token), plain words (ci/scripts/selftest-message.sh): after every full
// run, after a quick run only when its result changed, and always when a run did not finish.
//
// Jenkins setup (once): New Item -> Pipeline, name Helm-selftest, same folder as Helm-automation; Pipeline script from
// SCM: repo https://github.com/avivek-uptycs/kspm-helm-charts.git, branch helm-automation, Script Path
// ci/jenkins/selftest.Jenkinsfile. The first Build Now runs the quick tier. See ci/JENKINS_SETUP.md section 13.
// =============================================================================
pipeline {
  agent any

  parameters {
    choice(name: 'TIER', choices: ['auto', 'quick', 'full'],
           description: 'auto = full when started by the nightly timer, else quick. quick = tests (slow ones only when changed); full = all tests + all breaks')
    string(name: 'ONLY', defaultValue: '', description: 'Optional: part of a file name (e.g. image-gate) – run only those test / breaks files, any tier')
    string(name: 'JOBS', defaultValue: '3', description: 'Files run at the same time (1-8). 3 leaves 2 of the agent\'s 5 CPUs free')
    string(name: 'TOOL_IMAGE', defaultValue: 'bparekhuptycs/kspm:helm-ci-tools-1.1', description: 'CI tool image')
    booleanParam(name: 'SLACK_NOTIFY', defaultValue: true,
           description: 'Tell Slack the result: every full run, a quick run only when its result changed, always when a run did not finish (bot Jenkins-AI, credential slack-integration-token). No credential = skipped; never changes the result')
  }

  triggers {
    pollSCM('H/5 * * * *')   // every push to helm-automation (the fork cannot call this Jenkins)
    // the nightly full tier, 03:00-03:59 IST, after Helm-regression
    cron('''TZ=Asia/Kolkata
H 3 * * *''')
  }

  environment {
    // same digest as SC_IMAGE in ci/scripts/selftest.sh (its repro lines); a re-pushed tag cannot change the result
    SHELLCHECK_IMAGE = 'koalaman/shellcheck:v0.10.0@sha256:2097951f02e735b613f4a34de20c40f937a6c8f18ecb170612c88c34517221fb'
  }

  options {
    disableConcurrentBuilds()   // a push during the nightly run waits; nothing is lost
    timeout(time: 6, unit: 'HOURS')
    buildDiscarder(logRotator(numToKeepStr: '60'))
  }

  stages {
    stage('Self-tests') {
      steps {
        script {
          sh 'rm -rf ci-results/selftest'   // never report an older run's result when this one stops early
          // params are empty on the very first build of a new job: fall back to the defaults
          String tier = (params.TIER ?: 'auto').trim()
          if (tier == 'auto') {
            tier = currentBuild.getBuildCauses('hudson.triggers.TimerTrigger$TimerTriggerCause') ? 'full' : 'quick'
          }
          String only = (params.ONLY ?: '').trim()
          String jobs = (params.JOBS ?: '3').trim()
          String image = (params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1').trim()
          // the last green build's commit: quick runs a slow test only when something it uses changed since then
          String base = (env.GIT_PREVIOUS_SUCCESSFUL_COMMIT ?: '').trim()
          if (!(tier ==~ /quick|full/)) { error("TIER must be auto, quick or full, got '${tier}'") }
          if (!(only ==~ /[A-Za-z0-9_.-]*/)) { error("ONLY: letters, digits, . _ - only, got '${only}'") }
          if (!(jobs ==~ /[1-8]/)) { error("JOBS must be 1-8, got '${jobs}'") }
          if (!(image ==~ /[A-Za-z0-9][A-Za-z0-9._\/:@-]*/)) { error("bad TOOL_IMAGE '${image}'") }
          if (!(base ==~ /([0-9a-f]{40})?/)) { base = '' }   // unknown -> selftest.sh runs the slow tests too
          currentBuild.description = "[${tier}${only ? ' ONLY=' + only : ''}] running"
          sh 'git clean -ffdxq -e .cache/'   // keep the kubeconform schema cache between builds
          // warm the schema cache once (the Kubernetes versions the self-tests use); every per-file copy gets it.
          // Its result does not matter here (a download problem shows up in the tests that need it).
          withEnv(["TOOL_IMAGE=${image}"]) {
            sh(returnStatus: true, script: 'docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -e "K8S_VERSIONS=1.29.0 1.30.0 1.33.0"' +
               ' -e RESULTS_DIR=/tmp/warm -v "$WORKSPACE":/workspace -w /workspace "$TOOL_IMAGE" ci/scripts/validate-schemas.sh > /dev/null 2>&1')
          }
          // download the shellcheck image first: the text of a first download would land in out.txt, and any output with
          // exit 0 is "not trusted" (build #1 was red for that). A failed download shows up in the check itself.
          sh(returnStatus: true, script: 'docker image inspect "$SHELLCHECK_IMAGE" > /dev/null 2>&1 || docker pull -q "$SHELLCHECK_IMAGE"')
          // shellcheck gate (H1): list = every tracked ci/*.sh; output + exit code go to selftest.sh (the "shellcheck" row)
          int scRc = sh(returnStatus: true, script: 'mkdir -p ci-results/shellcheck && git ls-files "ci/*.sh" > ci-results/shellcheck/files.txt' +
                        ' && docker run --rm --network=none -u "$(id -u):$(id -g)" -v "$WORKSPACE":/workspace:ro -w /workspace "$SHELLCHECK_IMAGE"' +
                        ' -S warning -f gcc $(cat ci-results/shellcheck/files.txt) > ci-results/shellcheck/out.txt 2>&1')
          int rc
          // values go in through the environment: -e NAME takes the value from withEnv, never pasted into the command.
          // no kubeconfig, no credentials: the self-tests use fakes only (network only for kubeconform's schema download)
          withEnv(["TIER=${tier}", "ONLY=${only}", "JOBS=${jobs}", "BASE_REF=${base}", "TOOL_IMAGE=${image}", "SHELLCHECK_RC=${scRc}"]) {
            rc = sh(returnStatus: true, script: 'docker run --rm --init -u "$(id -u):$(id -g)" -e HOME=/tmp' +
                    ' -e KUBECONFIG=/nonexistent -e ONLY -e JOBS -e BASE_REF -e TOOL_IMAGE -e SHELLCHECK_RC -e SHELLCHECK_IMAGE' +
                    ' -v "$WORKSPACE":/workspace -w /workspace "$TOOL_IMAGE" sh -c \'ci/scripts/selftest.sh syntax && ci/scripts/selftest.sh run "$0"\' "$TIER"')
          }
          if (rc == 0) { currentBuild.result = 'SUCCESS' }
          else if (rc == 1) { currentBuild.result = 'FAILURE' }
          else { error("selftest.sh could not run (exit ${rc}) – nothing proven, see the log above") }
        }
      }
    }
  }

  post {
    always {
      script {
        // "[quick]", "[full]" or "[quick ONLY=x]": builds are compared only with builds of the same key
        String key = (currentBuild.description ?: '').replaceAll(/^(\[[^\]]*\]).*$/, '$1')
        if (fileExists('ci-results/selftest/summary.txt')) {
          String[] lines = readFile('ci-results/selftest/summary.txt').trim().split('\n')
          String last = lines[lines.length - 1].replace('SELFTEST: ', '')
          currentBuild.description = (currentBuild.description ?: '').replace(' running', '') + ' ' + (last.length() > 300 ? last.substring(0, 300) + ' …' : last)
        } else {
          currentBuild.description = (currentBuild.description ?: '').replace(' running', '') + ' – no self-test summary (a script does not parse, or it could not run): see the log'
        }
        // Slack: did this tier's result change? Compare with the last finished build of the SAME tier
        // (a green push build after a red night does not mean the breaks are fixed).
        boolean nowRed = currentBuild.currentResult != 'SUCCESS'
        def prev = currentBuild.previousBuild
        int steps = 0
        while (prev != null && steps < 30 && !(key && (prev.description ?: '').startsWith(key))) {
          prev = prev.previousBuild; steps++
        }
        boolean changed = (prev == null) ? nowRed : ((prev.result != 'SUCCESS') != nowRed)
        boolean finished = fileExists('ci-results/selftest/summary.txt') && readFile('ci-results/selftest/summary.txt').contains('SELFTEST: ')
        if (params.SLACK_NOTIFY != false && (key == '[full]' || changed || !finished)) {
          try {
            withEnv(["JOB_RESULT=${currentBuild.currentResult}", "WAS_RED=${changed && !nowRed ? 'yes' : 'no'}", "ONLY=${(params.ONLY ?: '').trim()}",
                     "TIER=${key.startsWith('[full') ? 'full' : key.startsWith('[quick') ? 'quick' : ''}", "MSG_IMAGE=${params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'}"]) {
              sh 'docker run --rm --network=none -u "$(id -u):$(id -g)" -e BUILD_URL -e JOB_RESULT -e WAS_RED -e ONLY -e TIER -v "$WORKSPACE":/workspace -w /workspace "$MSG_IMAGE" ci/scripts/selftest-message.sh'
            }
          } catch (e) {
            echo "Slack: the message could not be made (${e})"
            writeFile file: 'ci-results/selftest/slack.json', text: "{\"text\": \":red_circle: *Helm-selftest: the result message could not be made*\\nThe build ended ${currentBuild.currentResult}. Please open it: ${env.BUILD_URL}\"}"
          }
          sendSlack('ci-results/selftest/slack.json')
        }
      }
      junit testResults: 'ci-results/selftest/junit.xml', allowEmptyResults: true
      archiveArtifacts artifacts: 'ci-results/selftest/**, ci-results/shellcheck/**', allowEmptyArchive: true
    }
  }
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
