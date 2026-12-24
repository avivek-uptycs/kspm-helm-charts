// =============================================================================
// Helm-PR-watch – PR automation plan, piece 2 (ci/PR_AUTOMATION_PLAN.md).
//
// Every weekday at 09:00 IST (PRs come 1-3 a month, more runs were only noise) – and Build Now any time: a run by hand
// does exactly the same as the timed one:
// start the job Helm-automation for the NEWEST commit of every open PR into uptycslabs main that
// changes chart files – each commit exactly once (CHART_BRANCH=pr/<N>, PR_SHA=<commit>).
//   - Only the newest commit: an older commit is never started; a run whose PR moved on before it fetched the PR
//     stops itself as NOT_BUILT (superseded) – no run cancels another, no PR's run touches another PR's run.
//   - No duplicates: a commit is remembered (ci/scripts/pr-watch.sh mark) only after its run was queued, in
//     .cache/pr-watch/state of THIS job's workspace – so the job is pinned to one node (WATCH_NODE).
//   - H2: the watcher's memory (PR commits, merges, AI drafts, agent starts) is also kept OUTSIDE the workspace, in
//     $JENKINS_HOME/helm-watch-state/ (ci/scripts/watch-state.sh): copied in by the first stage "Memory" (cannot be
//     read -> red, nothing started), copied back at the end of every run (atomic; only if "Memory" worked). A wiped
//     workspace therefore forgets nothing. If merge-watch had to rebuild its memory from the catalog, the run is
//     YELLOW once (title says so).
//   - Read-only on uptycslabs (1 API call + git fetch of PR refs per run), runs no PR code (only compares file names)
//     – safe on the built-in node. Credential helm-bot-github-token: READ use in "Watch PRs" / "Watch merges" (only
//     their plan step, as GH_READ_TOKEN by name, after checking the scripts are unchanged – GitHub allows 5000 requests
//     an hour with it instead of 60 per IP address, which ran out on 2026-12-21; missing -> read without login +
//     YELLOW), WRITE use only in "AI queue". Decided by the user 2026-12-21 (a separate read-only token was offered).
//
// Piece 9 (WATCH_MERGES, on by default since stage A): also start Helm-add-to-suite once per PR merged into main
//   (ci/scripts/merge-watch.sh; its first run only remembers the PRs merged before, it starts none). Read-only too.
//   PUBLISH_MERGES off (default, stage A) = practice runs: they build and check the bot branch and push nothing.
//   On (stage B) = saved for real. A PR somebody already added by hand is not added twice (add-to-suite.sh).
//
// Piece 7 (AI_QUEUE, on by default): stage "AI queue" hands the open PRs to the scheduled Claude cloud agent, which
//   cannot read uptycslabs itself: ci/scripts/ai-queue-export.sh writes queue/pr-<N>.json (title, description, head
//   commit, ...) from the PR list Watch PRs just read (.cache/pr-watch/pulls.json, no second API call) to the branch
//   ai-queue of our fork and pushes it (never --force, never another branch). Token: helm-bot-github-token, passed to
//   docker by NAME only, and only after checking the export script is this job's own unchanged copy. A failed push
//   makes the run UNSTABLE (tried again next run); it never stops PR runs from starting (earlier stages).
//   DRY_RUN: the export runs with DRY_RUN=1 and no credential (shows what it would push).
//   FIND_CASES=1: also queue/pr-<N>.cases.json, the checklist of test cases (find-cases.sh renders main vs the PR) the
//   agent works from. At most 2 lists a run, 5 minutes each (kept while the PR's commit stays the same). A list that
//   fails or is too slow never stops the queue: the agent then works without it.
//
// Piece 7 (AI_DRAFTS, on by default): stage "AI drafts" (before "AI queue", so before any token exists) lists the fork's branches claude/ai-tests-pr-<N> (git
//   ls-remote: no token, no API) and starts Helm-AI-draft-check (DRAFT_PR=<N>, DRAFT_SHA=<commit>) once per draft commit
//   (ci/scripts/ai-draft-check.sh due / mark, memory .cache/pr-watch/ai-drafts-started.txt) – queued first, remembered
//   after. No credential. Listing or starting fails -> UNSTABLE, tried again next run. DRY_RUN: only shows what it would start.
//
// Piece 7 (AI_AGENT, on by default): LAST stage "AI agent" starts the Claude cloud agent "Helm AI test drafts" (it has
//   NO schedule) for each PR that still needs a draft – ci/scripts/ai-agent-fire.sh plan runs the agent's own planner;
//   fire <N> <sha> calls the task's API trigger (AGENT_FIRE_URL, token = credential claude-ai-drafts-fire-token, by
//   name, after checking the script is unchanged). A start is remembered (.cache/pr-watch/ai-fired.txt) only when the
//   API accepted it: a failure turns the run YELLOW with the reason and is tried again next run. Started but no draft
//   branch yet: a note for 2 hours, then YELLOW ("agent started N h ago, no draft"). AGENT_FIRE_URL empty = not set up
//   (a note, nothing started). DRY_RUN: only shows what it would start, no credential.
//
// Approved tests (APPROVED_TESTS, on by default): stage "Approved tests" is a SECOND question beside "is there a new PR
//   commit": does an OPEN PR have approved tests on helm-automation of our fork that did not run yet (approved after the
//   draft check stopped waiting)? ci/scripts/approved-tests.sh due -> Helm-automation once, + one Slack line (post). The
//   memory (approved-runs.txt) is shared with Helm-AI-draft-check and Helm-automation, so nothing is started twice.
//   Closed PR: not started (a person decides).
// Right after the cloud agent was started for a PR, "AI agent" also starts Helm-AI-draft-check with WAIT_FOR_DRAFT=true:
//   it checks the draft as soon as the agent pushed it and then asks for approval in Slack.
//
// Jenkins setup (once): New Item -> Pipeline, name Helm-PR-watch, in the same folder as Helm-automation;
// Pipeline script from SCM: repo https://github.com/avivek-uptycs/kspm-helm-charts.git, branch helm-automation,
// Script Path ci/jenkins/pr-watch.Jenkinsfile. The first Build Now runs LIVE with the defaults (Jenkins has no
// parameters until a first run); the timer is active after it. See ci/JENKINS_SETUP.md section 10.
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
           description: 'Piece 9: start ADD_JOB once per PR merged into main (practice run unless PUBLISH_MERGES). On by default so the timer runs watch too (they always use the defaults). The first run remembers earlier merges and starts none. Untick only for a one-off run')
    booleanParam(name: 'PUBLISH_MERGES', defaultValue: false,
           description: 'Off = ADD_JOB only practises (checks everything, saves nothing). On = it adds the merged PR\'s reviewed tests to helm-automation of our fork, or opens a PR there for QA. The timer runs use the default: to switch it on for good, change it HERE')
    string(name: 'ADD_JOB', defaultValue: 'Helm-add-to-suite',
           description: 'Job to start for each merged PR (same folder as this job)')
    booleanParam(name: 'AI_QUEUE', defaultValue: true,
           description: 'Piece 7: write the open PRs (title, description, head commit) to branch ai-queue of our fork for the scheduled Claude cloud agent. Needs the credential helm-bot-github-token. On by default (the timer runs use the defaults). With DRY_RUN: shows what it would push, no credential')
    booleanParam(name: 'AI_DRAFTS', defaultValue: true,
           description: 'Piece 7: start DRAFT_JOB once per new commit of a fork branch claude/ai-tests-pr-<N> (an AI draft). No credential. On by default (the timer runs use the defaults). With DRY_RUN: only shows what it would start')
    string(name: 'DRAFT_JOB', defaultValue: 'Helm-AI-draft-check',
           description: 'Job to start for each new AI draft (same folder as this job)')
    booleanParam(name: 'APPROVED_TESTS', defaultValue: true,
           description: 'Start TARGET_JOB for open PRs whose AI tests were approved (pushed to helm-automation of our fork) and did not run yet. On by default. With DRY_RUN: only shows what it would start')
    booleanParam(name: 'SLACK_NOTIFY', defaultValue: true,
           description: 'Tell Slack when approved tests were found and started (bot Jenkins-AI, credential slack-integration-token). A Slack problem never changes the result')
    booleanParam(name: 'AI_AGENT', defaultValue: true,
           description: 'Piece 7: start the Claude cloud agent for each PR that still needs an AI draft (credential claude-ai-drafts-fire-token). On by default. With DRY_RUN: only shows what it would start')
    string(name: 'AGENT_FIRE_URL', defaultValue: 'https://api.anthropic.com/v1/claude_code/routines/trig_017tGp5F4YyLbfQs8Pck8V3R/fire',
           description: 'The task\'s API trigger URL (not secret; the token is the credential): https://api.anthropic.com/v1/claude_code/routines/<id>/fire (claude.ai -> task Helm AI test drafts -> Edit -> API). Timed runs use this default – change it HERE, a value typed under Configure is reset. Empty = agent not started. Anything else is refused (the token is never sent elsewhere)')
    string(name: 'AGENT_REFIRE', defaultValue: '',
           description: 'Optional PR number: start the agent for it again although it was started before (after "agent started, no draft")')
  }

  // once a weekday, 09:00 IST; in between: Build Now
  triggers { cron('''TZ=Asia/Kolkata
0 9 * * 1-5''') }

  options {
    disableConcurrentBuilds()           // two watcher runs at once could both start the same commit
    timeout(time: 30, unit: 'MINUTES')  // 15 for the watcher + at most 2 x 5 for the case lists (stage AI queue)
    buildDiscarder(logRotator(numToKeepStr: '300'))
  }

  stages {
    // H2: the memory first – before anything is started. Red (nothing started) when it cannot be read: running on with
    // a memory we could not read would start PR runs, merges and the cloud agent a second time.
    stage('Memory') {
      steps {
        script {
          if (!env.JENKINS_HOME) { error('JENKINS_HOME is not set on this node – the watcher memory cannot be kept (WATCH_NODE: use the built-in node)') }
          withEnv(["WATCH_STATE_DIR=${env.JENKINS_HOME}/helm-watch-state"]) {
            sh 'ci/scripts/watch-state.sh restore "$WATCH_STATE_DIR"'
          }
          env.WATCH_STATE_RESTORED = 'yes'   // only now may post save the workspace's memory back
        }
      }
    }
    stage('Watch PRs') {
      steps {
        script {
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          String max = (params.MAX_START ?: '5').trim()
          if (!(max ==~ /[1-9][0-9]?/)) { error("MAX_START must be 1-99, got '${max}'") }
          // max is checked to be digits above, image comes from this job's own parameter: safe in the shell line.
          String run = "docker run --rm -u \"\$(id -u):\$(id -g)\" -e MAX_START=${max} -v \"\$WORKSPACE\":/workspace -w /workspace ${image} ci/scripts/pr-watch.sh"
          // Red when GitHub or git cannot be read: nothing is started and nothing remembered then.
          String out = readGitHub(run, 'pr-watch.sh', 'Watch PRs')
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
            env.STARTED_NOW = "${env.STARTED_NOW ?: ''} ${n}".trim()   // stage "Approved tests": this run covers them
            started++
          }
          // first part of the title; keeps a note readGitHub may have set just before (credential missing)
          currentBuild.description = (params.DRY_RUN ? "dry run: ${starts.size()} would start" : "${started} started") +
                                     (currentBuild.description ? ', ' + currentBuild.description.replaceFirst(/^, /, '') : '')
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
          String out = readGitHub(run, 'merge-watch.sh', 'Watch merges')
          echo out
          // H2: merge-watch had no memory (first run, or memory lost) and rebuilt it from the catalog – it has written it
          // now, so this shows once. Merges the catalog does not list are started as usual; worth a look by QA.
          if (out.contains('# WARNING: no state file – memory rebuilt from the catalog')) {
            unstable('Watch merges: the merge memory was missing and was rebuilt from the catalog (see the WARNING line above) – check the merges it started')
            currentBuild.description = (currentBuild.description ?: '') + ', YELLOW: merge memory rebuilt from the catalog (once)'
          }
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
                               booleanParam(name: 'PUBLISH', value: params.PUBLISH_MERGES == true)]   // off = practice run
            sh "${run} mark ${n} ${sha}"
            echo "started ${params.ADD_JOB} (${params.PUBLISH_MERGES == true ? 'saves for real' : 'practice run'}) for merged PR #${n} @ ${sha.substring(0, 7)}"
            merged++
          }
          currentBuild.description = (currentBuild.description ?: '') + (params.DRY_RUN ? ", ${would} merge(s) would start" : ", ${merged} merge(s) started")
        }
      }
    }
    // No credential here: our fork is public. The Slack line is sent in post, after every start.
    stage('Approved tests') {
      when { expression { params.APPROVED_TESTS != false } }
      steps {
        script {
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          String run = "docker run --rm -u \"\$(id -u):\$(id -g)\" -e HOME=/tmp -e BUILD_URL -e STARTED_NOW -e RUNS=${params.DRY_RUN ? '/tmp' : '/state'}/approved-runs.txt" +
                       " -v \"\$WORKSPACE\":/workspace -v \"\$JENKINS_HOME/helm-watch-state\":/state -w /workspace ${image} ci/scripts/approved-tests.sh"
          // DRY_RUN remembers nothing: it works on a copy of the memory inside the container
          String due = params.DRY_RUN ? run.replace(' ci/scripts/approved-tests.sh', " sh -c 'cp /state/approved-runs.txt /tmp/ 2>/dev/null; ci/scripts/approved-tests.sh due'") : "${run} due"
          sh 'rm -rf .cache/approved && mkdir -p .cache/approved'
          int rc
          withEnv(["STARTED_NOW=${env.STARTED_NOW ?: ''}"]) { rc = sh(returnStatus: true, script: "${due} > .cache/approved/due.txt") }
          String out = readFile('.cache/approved/due.txt').trim()
          echo out
          if (rc != 0) {
            // never red: PR runs were already started above; asked again next run
            unstable('Approved tests: could not be read from our fork – tried again next run')
            currentBuild.description = (currentBuild.description ?: '') + ', YELLOW: approved tests NOT looked at (see the log)'
            return
          }
          int started = 0, would = 0
          for (String line in out.split('\n')) {
            if (!line.startsWith('APPROVED ')) { continue }
            String[] f = line.split(' ', 5)               // APPROVED <N> <PR commit> <tests id> <who>
            if (f.length != 5 || !(f[1] ==~ /[1-9][0-9]{0,5}/) || !(f[2] ==~ /[0-9a-f]{40}/) || !(f[3] ==~ /[0-9a-f]{40}/) || !(f[4] ==~ /[A-Za-z0-9 ._-]+/)) { error("unexpected line from approved-tests.sh: ${line}") }
            String n = f[1], sha = f[2], who = f[4]
            if (params.DRY_RUN) { echo "DRY RUN – would start ${params.TARGET_JOB} for the approved tests of PR #${n} @ ${sha.substring(0, 7)}"; would++; continue }
            // remembered BEFORE the start (Helm-AI-draft-check may see the same approval now); given back when the start fails
            int crc = sh(returnStatus: true, script: "${run} claim ${n} ${sha} ${f[3]}")
            if (crc == 1) { echo "PR #${n}: another job has just started its approved tests"; continue }
            if (crc != 0) { unstable("Approved tests: PR #${n} could not be remembered – not started, tried again next run"); continue }
            try {
              build job: params.TARGET_JOB, wait: false,
                    parameters: [string(name: 'CHART_BRANCH', value: "pr/${n}"), string(name: 'PR_SHA', value: sha)]
            } catch (e) {
              sh "${run} release ${n} ${sha} queued"
              unstable("Approved tests: could not start ${params.TARGET_JOB} for PR #${n} (${e.getMessage()}) – tried again next run")
              continue
            }
            echo "started ${params.TARGET_JOB} for the approved tests of PR #${n} @ ${sha.substring(0, 7)} (approved by ${who})"
            sh(returnStatus: true, script: "${run} message late ${n} ${sha} '${who}' .cache/approved/slack-${n}.json")
            env.LATE_APPROVED = "${env.LATE_APPROVED ?: ''} ${n}".trim()
            started++
          }
          currentBuild.description = (currentBuild.description ?: '') + (params.DRY_RUN ? ", ${would} approved would start" : ", ${started} approved started")
        }
      }
    }
    stage('AI drafts') {
      when { expression { params.AI_DRAFTS } }
      steps {
        script {
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          // no credential: the fork is public (git ls-remote)
          String run = "docker run --rm -u \"\$(id -u):\$(id -g)\" -e HOME=/tmp -e STATE=/state/ai-drafts-checked.txt -v \"\$WORKSPACE\":/workspace -v \"\$JENKINS_HOME/helm-watch-state\":/state -w /workspace ${image} ci/scripts/ai-draft-check.sh"
          int rc = sh(returnStatus: true, script: "mkdir -p .cache/pr-watch && ${run} due > .cache/pr-watch/ai-drafts-due.txt")
          String out = fileExists('.cache/pr-watch/ai-drafts-due.txt') ? readFile('.cache/pr-watch/ai-drafts-due.txt').trim() : ''
          echo out
          if (rc != 0) {
            // never red: PR runs were already started above; the drafts are listed again next run
            unstable('AI drafts: the fork\'s draft branches could not be listed – tried again next run')
            currentBuild.description = (currentBuild.description ?: '') + ', AI drafts NOT listed'
            return
          }
          int started = 0, would = 0
          for (String line in out.split('\n')) {
            if (!line.startsWith('DRAFT ')) { continue }
            String[] f = line.split(' ')                  // DRAFT <N> <sha>
            if (f.length != 3 || !(f[1] ==~ /[1-9][0-9]{0,5}/) || !(f[2] ==~ /[0-9a-f]{40}/)) { error("unexpected line from ai-draft-check.sh: ${line}") }
            String n = f[1], sha = f[2]
            if (params.DRY_RUN) { echo "DRY RUN – would start ${params.DRAFT_JOB} for the AI draft of PR #${n} @ ${sha.substring(0, 7)}"; would++; continue }
            // Queue the check first, remember the draft commit only after that: a failed start is retried next run.
            try {
              build job: params.DRAFT_JOB, wait: false,
                    parameters: [string(name: 'DRAFT_PR', value: n), string(name: 'DRAFT_SHA', value: sha)]
            } catch (e) {
              unstable("AI drafts: could not start ${params.DRAFT_JOB} for PR #${n} (${e.getMessage()}) – tried again next run")
              continue
            }
            sh "${run} mark ${n} ${sha}"
            echo "started ${params.DRAFT_JOB} for the AI draft of PR #${n} @ ${sha.substring(0, 7)}"
            started++
          }
          currentBuild.description = (currentBuild.description ?: '') + (params.DRY_RUN ? ", ${would} draft check(s) would start" : ", ${started} draft check(s) started")
        }
      }
    }
    stage('AI queue') {
      when { expression { params.AI_QUEUE } }
      steps {
        script {
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          String export = "docker run --rm -u \"\$(id -u):\$(id -g)\" -e HOME=/tmp -e BUILD_URL -e FIND_CASES=1 -e FIND_MAX=2 -e FIND_TIMEOUT=300" +
                          (params.DRY_RUN ? ' -e DRY_RUN=1' : ' -e GH_TOKEN') +
                          " -v \"\$WORKSPACE\":/workspace -w /workspace ${image} ci/scripts/ai-queue-export.sh sync .cache/pr-watch/pulls.json"
          int rc
          if (params.DRY_RUN) {
            rc = sh(returnStatus: true, script: export)          // no credential in a dry run
          } else {
            // the script that gets the token must be this job's own, unchanged by anything earlier in the run
            sh "git -c safe.directory='*' diff --quiet HEAD -- ci/scripts/ai-queue-export.sh ci/scripts/find-cases.sh ci/scripts/analyze-pr.sh ci/scripts/lib ci/values-profiles"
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
    stage('AI agent') {
      when { expression { params.AI_AGENT } }
      steps {
        script {
          String image = params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'
          String url = (params.AGENT_FIRE_URL ?: '').trim()
          String refire = (params.AGENT_REFIRE ?: '').trim()
          if (!url) {
            echo 'AI agent: AGENT_FIRE_URL is empty – the cloud agent is not started automatically (ci/JENKINS_SETUP.md 10b)'
            currentBuild.description = (currentBuild.description ?: '') + ', AI agent not set up (no AGENT_FIRE_URL)'
            return
          }
          if (!(url ==~ /https:\/\/api\.anthropic\.com\/v1\/claude_code\/routines\/[A-Za-z0-9_-]+\/fire/)) {
            unstable('AI agent: AGENT_FIRE_URL is not an api.anthropic.com task URL – the token was NOT sent, no agent started')
            currentBuild.description = (currentBuild.description ?: '') + ', YELLOW: AI agent not started – AGENT_FIRE_URL is wrong (fix the parameter)'
            return
          }
          if (!(refire ==~ /([1-9][0-9]{0,5})?/)) { error("AGENT_REFIRE must be a PR number or empty, got '${refire}'") }
          // plan: no credential (reads the fork's queue + branches, runs the agent's own planner)
          String plan = "docker run --rm -u \"\$(id -u):\$(id -g)\" -e HOME=/tmp -e REFIRE -v \"\$WORKSPACE\":/workspace -w /workspace ${image} ci/scripts/ai-agent-fire.sh"
          int rc
          withEnv(["REFIRE=${refire}"]) { rc = sh(returnStatus: true, script: "mkdir -p .cache/pr-watch && ${plan} plan > .cache/pr-watch/ai-agent-plan.txt 2>&1") }
          String out = fileExists('.cache/pr-watch/ai-agent-plan.txt') ? readFile('.cache/pr-watch/ai-agent-plan.txt').trim() : ''
          echo out
          if (rc != 0) {
            unstable('AI agent: the AI queue / draft branches could not be read – no agent started; tried again next run')
            currentBuild.description = (currentBuild.description ?: '') + ', YELLOW: AI agent not started – queue unreadable, retried next run'
            return
          }
          List notes = []
          for (String line in out.split('\n')) {
            String[] f = line.trim().split(/ +/)
            if (f.length >= 3 && (f[0] == 'WAITING' || f[0] == 'STUCK')) {
              if (!(f[1] ==~ /pr\/[1-9][0-9]{0,5}/) || f.length < 4 || !(f[3] ==~ /[0-9]+/)) { error("unexpected line from ai-agent-fire.sh: ${line}") }
              String n = f[1].substring(3)
              int mins = f[3] as int
              if (f[0] == 'STUCK') {
                unstable("AI agent: PR #${n}: agent started ${mins.intdiv(60)} h ago, still no draft – open the task's runs in claude.ai; to try again: AGENT_REFIRE=${n}")
                notes.add("YELLOW: PR #${n} agent started ${mins.intdiv(60)} h ago, no draft (see claude.ai, AGENT_REFIRE=${n} to retry)")
              } else {
                notes.add("PR #${n}: agent started ${mins} min ago, no draft yet")
              }
            }
          }
          int started = 0
          for (String line in out.split('\n')) {
            if (!line.startsWith('FIRE ')) { continue }
            String[] f = line.trim().split(/ +/)          // FIRE pr/<N> <sha>
            if (f.length != 3 || !(f[1] ==~ /pr\/[1-9][0-9]{0,5}/) || !(f[2] ==~ /[0-9a-f]{40}/)) { error("unexpected line from ai-agent-fire.sh: ${line}") }
            String n = f[1].substring(3), sha = f[2]
            if (params.DRY_RUN) { echo "DRY RUN – would start the cloud agent for PR #${n} @ ${sha.substring(0, 7)}"; continue }
            // the script that gets the token must be this job's own, unchanged by anything earlier in the run
            sh "git -c safe.directory='*' diff --quiet HEAD -- ci/scripts/ai-agent-fire.sh"
            int frc
            try {
              withCredentials([string(credentialsId: 'claude-ai-drafts-fire-token', variable: 'CLAUDE_FIRE_TOKEN')]) {
                withEnv(["AGENT_FIRE_URL=${url}"]) {
                  // -e NAME: docker takes the values from the environment (the token never appears in a command line)
                  frc = sh(returnStatus: true, script: "docker run --rm -u \"\$(id -u):\$(id -g)\" -e HOME=/tmp -e CLAUDE_FIRE_TOKEN -e AGENT_FIRE_URL" +
                           " -v \"\$WORKSPACE\":/workspace -w /workspace ${image} ci/scripts/ai-agent-fire.sh fire ${n} ${sha}")
                }
              }
            } catch (e) {
              unstable('AI agent: the Jenkins credential claude-ai-drafts-fire-token is missing – no agent started (ci/JENKINS_SETUP.md 10b)')
              notes.add('YELLOW: AI agent not started – credential claude-ai-drafts-fire-token missing')
              break
            }
            String why = fileExists('.cache/pr-watch/ai-fire-result.txt') ? readFile('.cache/pr-watch/ai-fire-result.txt').trim() : "exit ${frc}"
            if (frc == 0) {
              started++
              // this run waits for the draft, checks it at once and asks for approval in Slack
              try {
                build job: params.DRAFT_JOB, wait: false,
                      parameters: [string(name: 'DRAFT_PR', value: n), booleanParam(name: 'WAIT_FOR_DRAFT', value: true)]
                notes.add("AI agent started for PR #${n}, ${params.DRAFT_JOB} waits for its draft")
              } catch (e) {
                unstable("AI agent: started for PR #${n}, but ${params.DRAFT_JOB} could not be started (${e.getMessage()}) – its 18:00 IST run checks the draft")
                notes.add("YELLOW: AI agent started for PR #${n}, its draft is checked only at 18:00 IST")
              }
            }
            else {
              unstable("AI agent: ${why} – tried again next run")
              notes.add("YELLOW: ${why.length() > 160 ? why.substring(0, 160) + ' …' : why}")
            }
          }
          currentBuild.description = (currentBuild.description ?: '') + (notes ? ', ' + notes.join(', ') : ', AI agent: no PR needs a draft')
        }
      }
    }
  }
  post {
    always {
      script {
        // H2: memory back to $JENKINS_HOME/helm-watch-state – also after a red or aborted run (what was started is
        // remembered), but never when "Memory" did not work (a stale workspace copy must not overwrite good memory).
        if (env.WATCH_STATE_RESTORED == 'yes') {
          int src = 2
          withEnv(["WATCH_STATE_DIR=${env.JENKINS_HOME}/helm-watch-state"]) {
            src = sh(returnStatus: true, script: 'ci/scripts/watch-state.sh save "$WATCH_STATE_DIR"')
          }
          if (src != 0) {
            unstable('Memory: could not be saved to $JENKINS_HOME/helm-watch-state – tried again next run')   // never makes a red run better
            currentBuild.description = (currentBuild.description ?: '') + ', YELLOW: memory NOT saved outside the workspace (see the log)'
          }
        }
        // late approvals: one Slack line per PR (every start is done by now; a Slack problem changes nothing)
        if (env.LATE_APPROVED && params.SLACK_NOTIFY != false) {
          for (String n in env.LATE_APPROVED.split(' ')) { sendSlack(".cache/approved/slack-${n}.json") }
        }
        // the build title says in plain words what the colour means and who acts (ci/JENKINS_SETUP.md section 10)
        String r = currentBuild.currentResult
        String head = r == 'SUCCESS' ? 'GREEN – all done, nothing needs a person' :
                      r == 'UNSTABLE' ? 'YELLOW – PR runs were started as usual, but one step needs a look (reason below; tried again next run)' :
                      r == 'ABORTED' ? 'GREY – stopped by hand or by the timeout; the next run continues' :
                      'RED – the watcher could not read GitHub / git or hit an error: nothing new was started or remembered (see the log); it tries again next run'
        currentBuild.description = head + ((currentBuild.description ?: '') ? ' | ' + currentBuild.description : '')
      }
    }
  }
}

// readGitHub(run, script, stage): the plan step of Watch PRs / Watch merges, which reads the PR list from the GitHub API.
// It gets the credential helm-bot-github-token as GH_READ_TOKEN – by NAME only (-e GH_READ_TOKEN), and only after
// checking the script and lib/github-list.sh are this job's own unchanged copies – so GitHub allows 5000 requests an
// hour instead of 60 per IP address. The script sends it to curl on stdin, never on a command line. Only this step:
// "mark" and the other stages never see it. Credential missing -> read without login (as before) + YELLOW, never red.
String readGitHub(String run, String script, String stageName) {
  sh "git -c safe.directory='*' diff --quiet HEAD -- ci/scripts/${script} ci/scripts/lib/github-list.sh"
  boolean gotToken = false
  String out = ''
  try {
    withCredentials([string(credentialsId: 'helm-bot-github-token', variable: 'GH_READ_TOKEN')]) {
      gotToken = true
      out = sh(returnStdout: true, script: run.replace('docker run --rm ', 'docker run --rm -e GH_READ_TOKEN ') + ' plan')
    }
  } catch (err) {
    if (gotToken) { throw err }                     // the read itself failed: red as before (nothing started)
    unstable("${stageName}: the Jenkins credential helm-bot-github-token is missing – GitHub was read without login (60 requests an hour) (ci/JENKINS_SETUP.md 11a)")
    currentBuild.description = (currentBuild.description ?: '') + ", YELLOW: ${stageName} read GitHub without login (credential helm-bot-github-token missing)"
    out = sh(returnStdout: true, script: "${run} plan")
  }
  // the token was refused (expired / revoked): the script read GitHub without login instead – PR runs still start
  if (out.contains('# WARNING: GitHub refused the read token')) {
    unstable("${stageName}: GitHub refused the token helm-bot-github-token (expired or revoked) – read without login instead; renew it (ci/JENKINS_SETUP.md 11a)")
    currentBuild.description = (currentBuild.description ?: '') + ", YELLOW: ${stageName}: token helm-bot-github-token refused – renew it"
  }
  return out.trim()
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
