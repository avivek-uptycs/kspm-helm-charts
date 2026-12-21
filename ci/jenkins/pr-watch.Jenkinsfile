// =============================================================================
// Helm-PR-watch – PR automation plan, piece 2 (ci/PR_AUTOMATION_PLAN.md).
//
// Every 10 minutes: start the job Helm-automation for the NEWEST commit of every open PR into uptycslabs main that
// changes chart files – each commit exactly once (CHART_BRANCH=pr/<N>, PR_SHA=<commit>).
//   - Only the newest commit: an older commit is never started; a run whose PR moved on before it fetched the PR
//     stops itself as NOT_BUILT (superseded) – no run cancels another, no PR's run touches another PR's run.
//   - No duplicates: a commit is remembered (ci/scripts/pr-watch.sh mark) only after its run was queued, in
//     .cache/pr-watch/state of THIS job's workspace – so the job is pinned to one node (WATCH_NODE).
//   - Read-only on uptycslabs (1 API call + git fetch of PR refs per run), runs no PR code (only compares file names)
//     – safe on the built-in node. The ONLY credential is helm-bot-github-token, and only in the last stage "AI queue".
//
// Piece 9 (WATCH_MERGES, on by default since stage A): also start Helm-add-to-suite once per PR merged into main
//   (ci/scripts/merge-watch.sh; its first run only remembers the PRs merged before, it starts none). Read-only too.
//   Stage A: those runs are always DRY RUNS (PUBLISH=false passed explicitly) – they build and check the bot branch
//   and push nothing. Publishing from the watcher is stage B (not built yet).
//
// Piece 7 (AI_QUEUE, on by default): stage "AI queue" hands the open PRs to the scheduled Claude cloud agent, which
//   cannot read uptycslabs itself: ci/scripts/ai-queue-export.sh writes queue/pr-<N>.json (title, description, head
//   commit, ...) from the PR list Watch PRs just read (.cache/pr-watch/pulls.json, no second API call) to the branch
//   ai-queue of our fork and pushes it (never --force, never another branch). Token: helm-bot-github-token, passed to
//   docker by NAME only, and only after checking the export script is this job's own unchanged copy. A failed push
//   makes the run UNSTABLE (tried again in 10 minutes); it never stops PR runs from starting (earlier stages).
//   DRY_RUN: the export runs with DRY_RUN=1 and no credential (shows what it would push).
//
// Jenkins setup (once): New Item -> Pipeline, name Helm-PR-watch, in the same folder as Helm-automation;
// Pipeline script from SCM: repo https://github.com/avivek-uptycs/kspm-helm-charts.git, branch helm-automation,
// Script Path ci/jenkins/pr-watch.Jenkinsfile. The first Build Now runs LIVE with the defaults (Jenkins has no
// parameters until a first run); the 10-minute trigger is active after it. See ci/JENKINS_SETUP.md section 10.
// =============================================================================
pipeline {
  agent { label "${params.WATCH_NODE ?: 'built-in'}" }

  parameters {
    booleanParam(name: 'DRY_RUN', defaultValue: false,
                 description: 'Only show which PR commits would be started; start nothing, remember nothing')
    string(name: 'TARGET_JOB', defaultValue: 'Helm-automation',
           description: 'Job to start for each PR commit (same folder as this job)')
    string(name: 'MAX_START', defaultValue: '5',
           description: 'At most this many runs started per watcher run (the rest on the next run)')
    string(name: 'WATCH_NODE', defaultValue: 'built-in',
           description: 'Node this job runs on. Keep it fixed: the list of started commits lives in its workspace')
    string(name: 'TOOL_IMAGE', defaultValue: 'bparekhuptycs/kspm:helm-ci-tools-1.1', description: 'CI tool image')
    booleanParam(name: 'WATCH_MERGES', defaultValue: true,
           description: 'Piece 9: start ADD_JOB once per PR merged into main, as a DRY RUN (PUBLISH=false: builds and checks the bot branch, pushes nothing). On by default so the 10-minute runs watch too (they always use the defaults). The first run remembers earlier merges and starts none. Untick only for a one-off run')
    string(name: 'ADD_JOB', defaultValue: 'Helm-add-to-suite',
           description: 'Job to start for each merged PR (same folder as this job)')
    booleanParam(name: 'AI_QUEUE', defaultValue: true,
           description: 'Piece 7: write the open PRs (title, description, head commit) to branch ai-queue of our fork for the scheduled Claude cloud agent. Needs the credential helm-bot-github-token. On by default (the 10-minute runs use the defaults). With DRY_RUN: shows what it would push, no credential')
  }

  triggers { cron('H/10 * * * *') }

  options {
    disableConcurrentBuilds()           // two watcher runs at once could both start the same commit
    timeout(time: 15, unit: 'MINUTES')
    buildDiscarder(logRotator(numToKeepStr: '300'))
  }

  stages {
    stage('Watch PRs') {
      steps {
        script {
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          String max = (params.MAX_START ?: '5').trim()
          if (!(max ==~ /[1-9][0-9]?/)) { error("MAX_START must be 1-99, got '${max}'") }
          // max is checked to be digits above, image comes from this job's own parameter: safe in the shell line.
          String run = "docker run --rm -u \"\$(id -u):\$(id -g)\" -e MAX_START=${max} -v \"\$WORKSPACE\":/workspace -w /workspace ${image} ci/scripts/pr-watch.sh"
          // Red when GitHub or git cannot be read: nothing is started and nothing remembered then.
          String out = sh(returnStdout: true, script: "${run} plan").trim()
          echo out
          List starts = []
          for (String l in out.split('\n')) { if (l.startsWith('START ')) { starts.add(l) } }
          int started = 0
          for (String line in starts) {
            String[] f = line.split(' ', 5)               // START pr/<N> <sha> <branch|fork> <title>
            if (f.length < 4) { error("unexpected line from pr-watch.sh: ${line}") }
            String ref = f[1], sha = f[2], from = f[3]
            if (!(ref ==~ /pr\/[1-9][0-9]*/) || !(sha ==~ /[0-9a-f]{40}/)) { error("unexpected line from pr-watch.sh: ${line}") }
            String n = ref.substring(3), short7 = sha.substring(0, 7)
            if (params.DRY_RUN) { echo "DRY RUN – would start ${params.TARGET_JOB} for PR #${n} @ ${short7} (${from})"; continue }
            // Queue the run first, remember the commit only after that: a failed start is retried next time.
            build job: params.TARGET_JOB, wait: false,
                  parameters: [string(name: 'CHART_BRANCH', value: ref), string(name: 'PR_SHA', value: sha)]
            sh "${run} mark ${n} ${sha}"
            echo "started ${params.TARGET_JOB} for PR #${n} @ ${short7} (${from})"
            started++
          }
          currentBuild.description = params.DRY_RUN ? "dry run: ${starts.size()} would start" : "${started} started"
        }
      }
    }
    stage('Watch merges') {
      when { expression { params.WATCH_MERGES } }
      steps {
        script {
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          String run = "docker run --rm -u \"\$(id -u):\$(id -g)\" -v \"\$WORKSPACE\":/workspace -w /workspace ${image} ci/scripts/merge-watch.sh"
          // Red when GitHub or git cannot be read: nothing is started and nothing remembered then.
          String out = sh(returnStdout: true, script: "${run} plan").trim()
          echo out
          int merged = 0, would = 0
          for (String line in out.split('\n')) {
            if (!line.startsWith('MERGED ')) { continue }
            String[] f = line.split(' ', 4)               // MERGED pr/<N> <merge sha> <title>
            if (f.length < 3 || !(f[1] ==~ /pr\/[1-9][0-9]*/) || !(f[2] ==~ /[0-9a-f]{40}/)) { error("unexpected line from merge-watch.sh: ${line}") }
            String n = f[1].substring(3), sha = f[2]
            if (params.DRY_RUN) { echo "DRY RUN – would start ${params.ADD_JOB} for merged PR #${n} @ ${sha.substring(0, 7)}"; would++; continue }
            // Queue the run first, remember the merge only after that: a failed start is retried next time.
            build job: params.ADD_JOB, wait: false,
                  parameters: [string(name: 'PR_NUMBER', value: n), string(name: 'MERGE_SHA', value: sha),
                               booleanParam(name: 'PUBLISH', value: false)]   // stage A: always a dry run
            sh "${run} mark ${n} ${sha}"
            echo "started ${params.ADD_JOB} (dry run) for merged PR #${n} @ ${sha.substring(0, 7)}"
            merged++
          }
          currentBuild.description = (currentBuild.description ?: '') + (params.DRY_RUN ? ", ${would} merge(s) would start" : ", ${merged} merge(s) started")
        }
      }
    }
    stage('AI queue') {
      when { expression { params.AI_QUEUE } }
      steps {
        script {
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          String export = "docker run --rm -u \"\$(id -u):\$(id -g)\" -e HOME=/tmp -e BUILD_URL" +
                          (params.DRY_RUN ? ' -e DRY_RUN=1' : ' -e GH_TOKEN') +
                          " -v \"\$WORKSPACE\":/workspace -w /workspace ${image} ci/scripts/ai-queue-export.sh sync .cache/pr-watch/pulls.json"
          int rc
          if (params.DRY_RUN) {
            rc = sh(returnStatus: true, script: export)          // no credential in a dry run
          } else {
            // the script that gets the token must be this job's own, unchanged by anything earlier in the run
            sh "git -c safe.directory='*' diff --quiet HEAD -- ci/scripts/ai-queue-export.sh"
            withCredentials([string(credentialsId: 'helm-bot-github-token', variable: 'GH_TOKEN')]) {
              // -e GH_TOKEN passes the NAME; docker takes the value from the environment (never in the command line)
              rc = sh(returnStatus: true, script: export)
            }
          }
          if (rc != 0) {
            // never red: PR runs were already started above; the queue is simply tried again in 10 minutes
            unstable(rc == 1 ? 'AI queue: the fork could not be read or the push failed – tried again next run'
                             : 'AI queue: setup error (see the log above) – no queue update')
          }
          currentBuild.description = (currentBuild.description ?: '') + (rc == 0 ? ', AI queue ok' : ', AI queue NOT updated')
        }
      }
    }
  }
}
