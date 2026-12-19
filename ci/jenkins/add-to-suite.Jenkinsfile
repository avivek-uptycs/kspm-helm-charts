// =============================================================================
// Helm-add-to-suite – PR automation plan, piece 9 (ci/PR_AUTOMATION_PLAN.md 4.9, ci/scripts/add-to-suite.sh).
//
// Started by Helm-PR-watch (stage "Watch merges") once per PR merged into uptycslabs main (PR_NUMBER, MERGE_SHA),
// or by hand. Builds the bot branch auto-tests/pr-<N> from helm-automation of OUR FORK:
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
    string(name: 'PR_NUMBER', defaultValue: '', description: 'PR merged into uptycslabs main (set by Helm-PR-watch)')
    string(name: 'MERGE_SHA', defaultValue: '', description: 'Its merge commit on main, 40 hex characters (set by Helm-PR-watch)')
    booleanParam(name: 'PUBLISH', defaultValue: false,
           description: 'Push auto-tests/<N> to our fork, open the fork PR, and merge it into helm-automation when nothing needs QA. Needs the Jenkins credential helm-bot-github-token (Secret text, fine-grained token for avivek-uptycs/kspm-helm-charts only). Off = dry run')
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
          if (!(sha ==~ /[0-9a-f]{40}/)) { error("MERGE_SHA must be 40 lowercase hex characters, got '${sha}'") }
          String upstream = (params.UPSTREAM_REPO ?: '').trim()
          if (!(upstream ==~ /https:\/\/[A-Za-z0-9.\/_-]+/)) { error("bad UPSTREAM_REPO '${upstream}'") }
          String mainBranch = (params.MAIN_BRANCH ?: 'main').trim(), base = (params.BASE_BRANCH ?: 'helm-automation').trim()
          if (!(mainBranch ==~ /[A-Za-z0-9][A-Za-z0-9._\/-]*/)) { error("bad MAIN_BRANCH '${mainBranch}'") }
          if (!(base == 'helm-automation' || base ==~ /e2e-[A-Za-z0-9._-]+/)) { error("BASE_BRANCH must be helm-automation or e2e-<name>, got '${base}'") }
          currentBuild.displayName = "#${env.BUILD_NUMBER} PR ${n} @ ${sha.substring(0, 7)}" + (base == 'helm-automation' ? '' : " -> ${base}")
          env.ATS_PR = n; env.ATS_SHA = sha; env.ATS_BASE_BRANCH = base
          sh "git -c safe.directory='*' fetch --quiet --no-tags ${upstream} +refs/heads/${mainBranch}:refs/add-to-suite/main"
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
                       nothing: 'nothing to add', conflict: 'merge conflict', prepared: 'not checked'][d] ?: (d ?: 'no result')
        if (d == 'blocked') { currentBuild.result = 'FAILURE' }
        else if (d == 'needs-qa' || (d == 'automerge' && pub != 'merged')) { if (currentBuild.result == null || currentBuild.result == 'SUCCESS') { currentBuild.result = 'UNSTABLE' } }
        String how = !params.PUBLISH && d in ['automerge', 'needs-qa'] ? ' (dry run, nothing pushed)' : (pub ? " – ${pub}" : '')
        if (d != 'conflict') { currentBuild.description = "${text}${how}" }
      }
      archiveArtifacts artifacts: 'ci-results/add-to-suite/**', allowEmptyArchive: true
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
