// =============================================================================
// Helm chart PR checks (C1 + C2 + D1 catalog + D3 spec + D4 generated tests + D5b coverage) – k8sosquery + kubequery
//
// CHART_BRANCH empty  -> test the charts on this branch (helm-automation).
// CHART_BRANCH set    -> test that developer branch, combined with the latest main of CHART_REPO
//                        (in this workspace only – nothing is committed or pushed), with OUR tests.
//                        Branch conflicts with main -> build FAILS, developer must update from main.
//                        Snapshot differences -> UNSTABLE (yellow): expected for an intended change, review the diff.
// SPEC_FILE empty + CHART_BRANCH=pr/<N> + ci/specs/pr-<N>.yaml committed -> that spec is used (specFileFor(): runs started
//                        by Helm-PR-watch pass no SPEC_FILE, so a PR is fully checked as soon as QA commits its spec).
// SPEC_FILE set       -> D3: check the PR spec (ci/specs/pr-<N>.yaml on helm-automation) against the charts under
//                        test, right after the Chart branch stage. Rejected spec -> build FAILS (red).
//                        D4: no committed ci/generated/pr-<N>/ yet -> Generate writes DRAFT tests to the build
//                        artifacts and the build turns UNSTABLE (yellow) until QA reviews and commits them;
//                        committed -> they run in Unit Tests together with ours.
// MUTATION            -> D5b mutation testing (Test Quality stage, report only): changed (default) = only the template lines
//                        CHART_BRANCH changed vs main (no CHART_BRANCH: nothing to measure, seconds); full = every
//                        template line of both charts (~14 h on a 5-CPU agent, stopped at 4 h – run it on a laptop,
//                        ~40 min on 20 CPUs); off = nothing.
// CLUSTER_TESTS       -> E1 (default off): Cluster stage on the QA cluster – takes the cluster lock (one run at a time,
//                        across all jobs and laptops), read-only smoke check + baseline (revisions, images + digests),
//                        releases the lock. Needs tool image 1.1+ (kubectl, helm4) and the Jenkins credential
//                        'qa-cluster-kubeconfig' (Secret file, ci/JENKINS_SETUP.md).
// FRESH_INSTALL_TESTS -> E2 (default off): Install Tests stage – ci/scripts/fresh-install.sh on THIS agent: one new,
//                        throwaway kind cluster per Kubernetes version (FRESH_K8S) x Helm 4 and 3, both charts installed
//                        with fake values, checked, uninstalled, cluster deleted. Never the QA cluster. Needs Docker
//                        (privileged containers) on the agent; kind is downloaded once (.cache/kind, sha256 checked).
//                        E4: then kubequery with Uptycs Protect + both admission controllers on the same throwaway
//                        cluster (webhooks, failurePolicy Ignore, cluster not blocked, known bug #14, customer's own
//                        Gatekeeper CRD) – only there, never on the shared QA cluster.
// UPGRADE_MATRIX      -> H4 (default off): Upgrade Tests stage – ci/scripts/upgrade-matrix.sh on THIS agent: the newest
//                        release of each of the 3 newest minor lines (published Helm repo, sha256 checked) installed on
//                        a new throwaway kind cluster, upgraded to this build's charts, checked, rolled back. ~15-25 min.
//                        Same gates as Install Tests (C1 origin, C1b images). Also runs every night in Helm-regression.
// CLUSTER_FEATURES    -> (default off): Feature Tests stage – ci/scripts/cluster-features.sh on THIS agent: customer options on
//                        three throwaway kind clusters, one at a time (own namespace, webhook certificate, new CA / enroll
//                        secret, own CA secret, scheduling, probes, recovery, Protect sidecar, wrong CA). ~30-45 min.
//                        Same gates as Install Tests (C1 origin, C1b images). OPEN = question for the chart owners, not red.
// UPGRADE_TESTS       -> E3 (default off): in the Cluster stage, after the read-only check: upgrades the releases on the
//                        QA cluster to the charts of this build (main, or CHART_BRANCH), checks them and ALWAYS rolls back
//                        (ci/scripts/cluster-upgrade.sh, Helm 4). Skipped when an earlier stage is already red (a broken
//                        chart is not put on the shared cluster). A release not back at its baseline -> lock BROKEN.
//
// Every stage runs ci/scripts/pr-checks.sh <stage> inside the CI tool image, so the result is the
// same as on a laptop. A failing stage is marked red but the next stages still run, so one build
// shows every problem. Stage logs are archived (ci-results/*.log).
//
// Needs on the agent: git, Docker CLI with access to a Docker daemon, pull access to Docker Hub.
// Plugins: Pipeline (workflow-aggregator) and Git – nothing else.
// =============================================================================
pipeline {
  agent any

  parameters {
    string(name: 'CHART_BRANCH', defaultValue: '',
           description: 'Developer branch whose charts to test (e.g. add-priority-class), or a pull request as pr/<number> (e.g. pr/66: its newest commit, open, closed or merged, also from forks). Empty = the charts on helm-automation itself')
    string(name: 'CHART_REPO', defaultValue: 'https://github.com/uptycslabs/kspm-helm-charts.git',
           description: 'Repository that holds CHART_BRANCH and main (a developer fork is fine)')
    string(name: 'PR_SHA', defaultValue: '',
           description: 'Set by the job Helm-PR-watch: the exact commit of the PR to test. If the PR has moved on since, this run stops as NOT_BUILT (superseded: only the newest commit is tested). Empty = test whatever the branch / PR is at now')
    string(name: 'SPEC_FILE', defaultValue: '',
           description: 'PR spec to check, e.g. ci/specs/pr-70.yaml (written by QA on helm-automation, see ci/specs/README.md). Empty = with CHART_BRANCH=pr/<N> the committed ci/specs/pr-<N>.yaml if there is one, else no spec')
    string(name: 'K8S_VERSIONS', defaultValue: '1.29.0 1.33.0',
           description: 'Kubernetes versions the rendered charts must be valid for (space separated, full versions like 1.33.0)')
    string(name: 'TOOL_IMAGE', defaultValue: 'bparekhuptycs/kspm:helm-ci-tools-1.1',
           description: 'CI tool image with helm, helm4, kubectl, helm-unittest, kubeconform, dyff, yq (see ci/tool-image/; 1.1+ needed for CLUSTER_TESTS)')
    string(name: 'DOCKER_RUN_ARGS', defaultValue: '',
           description: 'Extra "docker run" options, e.g. --network=host if containers on this agent cannot resolve DNS')
    choice(name: 'MUTATION', choices: ['changed', 'full', 'off'],
           description: 'Mutation testing: changed = only template lines CHART_BRANCH changed vs main (no CHART_BRANCH: nothing to measure; a branch like CON-7487 ~3 min); full = every template line of both charts – NOT on this 5-CPU agent (~14 h, stopped after 4 h): run full on a laptop (~40 min, 20 CPUs) or a bigger agent; off = skip')
    booleanParam(name: 'COVERAGE_GATE', defaultValue: true,
           description: 'D5b gate (on since step 4, every measure at 100%): a values key no test sets, a template branch side no test takes, a template break nothing notices, or a STALE exception turns Coverage / Test Quality red. Off = report only (gaps are skipped tests)')
    booleanParam(name: 'FRESH_INSTALL_TESTS', defaultValue: false,
           description: 'E2/E4: Install Tests stage – both charts on brand-new throwaway kind clusters on this agent (Helm 4 and 3), plus kubequery with Protect + admission webhooks, plus k8sosquery node groups + update strategy on a 3-node cluster; never the QA cluster. ~18 min for one Kubernetes version.')
    booleanParam(name: 'UPGRADE_MATRIX', defaultValue: false,
           description: 'H4: Upgrade Tests stage – the newest release of each of the 3 newest minor lines (published Helm repo) installed on a throwaway kind cluster on this agent, upgraded to this build\'s charts, checked, rolled back; never the QA cluster. ~15-25 min. Runs every night in Helm-regression anyway.')
    booleanParam(name: 'CLUSTER_FEATURES', defaultValue: false,
           description: 'Feature Tests stage – customer options on three throwaway kind clusters on this agent, one at a time: own namespace, webhook certificate, new CA / enroll secret, own CA secret, scheduling, probes, labels, recovery after a pod or node restart, Protect sidecar, wrong CA; never the QA cluster. ~30-45 min.')
    choice(name: 'FRESH_K8S', choices: ['1.30', '1.29 1.30 1.33'],
           description: 'E2: Kubernetes versions for the Install Tests stage: 1.30 = same as the QA cluster (~18 min); "1.29 1.30 1.33" = release check (~55 min)')
    booleanParam(name: 'CLUSTER_TESTS', defaultValue: false,
           description: 'E1: Cluster stage on the QA cluster (read-only smoke check + baseline, then the agent checks: enrolled at Uptycs, chart settings on the nodes, features active – all under the cluster lock). Needs TOOL_IMAGE 1.1 or newer and the Jenkins credential qa-cluster-kubeconfig (Secret file). Waits up to 30 min if another run holds the cluster.')
    booleanParam(name: 'CLUSTER_SCENARIOS', defaultValue: true,
           description: 'Piece 8b: for a PR / branch build, run its cluster scenarios (ci/cluster-cases/pr-<N>/) on throwaway kind clusters on this agent – only when its branch is proven to be in uptycslabs (forks never run on a cluster); one cluster at a time, all deleted at the end; never the QA cluster. Off = skipped (the report then says so)')
    booleanParam(name: 'SLACK_NOTIFY', defaultValue: true,
           description: 'Piece 8: send the build report to Slack (#helm-automation-results, bot Jenkins-AI, Jenkins credential slack-integration-token) – PR / branch builds always, helm-automation builds only when they FAIL. A Slack problem is only a log line and never changes the build result')
    booleanParam(name: 'UPGRADE_TESTS', defaultValue: false,
           description: 'E3: upgrade the releases on the QA cluster to this build\'s charts (main or CHART_BRANCH), check (incl. the agent checks before, after the upgrade and after the rollback), ALWAYS roll back (Helm 4). Runs in the Cluster stage after the check (ticks CLUSTER_TESTS for you). Skipped if an earlier stage is red. ~10-20 min.')
  }

  options {
    // backstop only: every step has its own limit (30 min; Mutation full 4 h), so a hung download cannot block the
    // agent for long. Not one 30-min limit for the build: a full mutation run takes hours.
    timeout(time: 5, unit: 'HOURS')
    buildDiscarder(logRotator(numToKeepStr: '50'))
  }

  environment {
    CHART_BRANCH    = "${(params.CHART_BRANCH ?: '').trim()}"
    CHART_REPO      = "${(params.CHART_REPO ?: 'https://github.com/uptycslabs/kspm-helm-charts.git').trim()}"
    // evaluated after the checkout, so the committed specs of helm-automation can be looked up (specFileFor below)
    SPEC_FILE       = "${specFileFor((params.SPEC_FILE ?: '').trim(), (params.CHART_BRANCH ?: '').trim())}"
    PR_SHA          = "${(params.PR_SHA ?: '').trim()}"
    // params are empty on the very first build of a new job; fall back to the defaults
    K8S_VERSIONS    = "${params.K8S_VERSIONS ?: '1.29.0 1.33.0'}"
    TOOL_IMAGE      = "${params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.1'}"
    DOCKER_RUN_ARGS = "${params.DOCKER_RUN_ARGS ?: ''}"
    MUTATION        = "${params.MUTATION ?: 'changed'}"
  }

  stages {
    stage('Tool image') {
      steps {
        timeout(time: 30, unit: 'MINUTES') { sh 'docker pull "$TOOL_IMAGE"' }
        // Undo everything an earlier build left in this reused workspace (replaced charts, logs),
        // keep only the schema cache. Tracked files were already reset by the checkout.
        sh 'git clean -ffdxq -e .cache/'
        // E5: remove OLD left-over Install Tests kind clusters (older than 6 h: the agent died mid-build, so no finally
        // ran). Every build, not only Install Tests ones: left-over nodes restart with Docker and use CPU/memory.
        // Only kind clusters named helm-e2-*; never fails the build (problems are WARNINGs).
        sh 'ci/scripts/sweep-kind.sh || true'
        script {
          def cb = env.CHART_BRANCH ?: ''
          currentBuild.description = (cb ==~ /pr\/[0-9]+/ ? "charts: PR #${cb.substring(3)}" : (cb ? "charts: ${cb}" : 'charts: helm-automation')) +
                                     (env.SPEC_FILE ? ", spec: ${env.SPEC_FILE}" : '')
        }
      }
    }
    stage('Chart branch') {
      when { expression { return (env.CHART_BRANCH ?: '') != '' } }
      steps {
        // No catchError: if the branch cannot be fetched or conflicts with main, testing it makes no sense.
        timeout(time: 30, unit: 'MINUTES') {
          script {
            int rc = sh(returnStatus: true, script: """
              docker run --rm \$DOCKER_RUN_ARGS -u "\$(id -u):\$(id -g)" -e EXPECT_SHA="\$PR_SHA" \\
                -v "\$WORKSPACE":/workspace -w /workspace \\
                "\$TOOL_IMAGE" ci/scripts/use-chart-branch.sh "\$CHART_REPO" "\$CHART_BRANCH"
            """)
            if (rc == 4) {
              // P2: the PR moved on after the watcher started this run; the run for the newer commit tests it.
              // NOT_BUILT (grey) is worse than FAILURE in Jenkins' order, so the error below cannot turn it red.
              currentBuild.description = (currentBuild.description ?: '') + ' – superseded by a newer commit, not tested'
              currentBuild.result = 'NOT_BUILT'
              error('SUPERSEDED: the PR has a newer commit; only the newest commit is tested (see the log above)')
            } else if (rc != 0) {
              error("ci/scripts/use-chart-branch.sh exited ${rc} (see the log above)")
            }
          }
        }
        // P1: the build title also names the exact commit tested (a PR or branch moves on; the commit does not).
        script {
          def sha = sh(returnStdout: true, script: '''sed -nE 's/^  (PR|branch): +[^ ]+( \\([^)]*\\))? @ ([0-9a-f]{7}).*/\\3/p' ci-results/chart-under-test.txt | head -1''').trim()
          if (sha) { currentBuild.description += " @ ${sha}" }
          approvedRunRecord()
        }
      }
    }
    // D3: after Chart branch, so values keys the developer added are found. Red when rejected.
    // D6: also runs with CHART_BRANCH alone – a branch that changes chart files without a SPEC_FILE is red, and a spec's
    // charts: must be exactly the charts the branch changes.
    stage('Spec') {
      when { expression { return (env.SPEC_FILE ?: '') != '' || (env.CHART_BRANCH ?: '') != '' } }
      // Missing spec (exit 3) = yellow INCOMPLETE: the change's new behaviour is untested, the change itself is not
      // broken (decision 2026-12-17). A rejected spec or one for the wrong charts stays red.
      steps { prCheck('spec', 'FAILURE', 30, true) }
    }
    // D4: draft tests from the spec (needs the branch's charts -> after Chart branch). Yellow = QA must review + commit.
    stage('Generate') {
      when { expression { return (env.SPEC_FILE ?: '') != '' } }
      steps {
        prCheck('generate')
        script {
          if (fileExists('ci-results/generated/NEEDS_REVIEW')) {
            unstable('Draft tests generated from the spec – download ci-results/generated/ (Build Artifacts), review, commit as ci/generated/pr-<N>/')
          }
        }
      }
    }
    stage('Lint')      { steps { prCheck('lint') } }
    stage('Unit Tests') { steps { prCheck('unit') } }
    stage('Snapshots') { steps { prCheck('snapshots', env.CHART_BRANCH ? 'UNSTABLE' : 'FAILURE') } }
    stage('Schemas')   { steps { prCheck('schemas') } }
    // D1: catalog is ours (helm-automation) – when testing a developer branch a stale catalog is not their fault -> yellow.
    stage('Feature Catalog') { steps { prCheck('catalog', env.CHART_BRANCH ? 'UNSTABLE' : 'FAILURE') } }
    // D5b: values-key + branch coverage. GATE (parameter COVERAGE_GATE, default on since step 4 closed every gap): a gap
    // or a STALE exception is a failed test (coverage.keys.<chart>, coverage.branches.<chart>) and the stage is red;
    // listed exceptions are skipped tests. Gate off = report only (gaps skipped, stage green). A failed branch
    // self-check (numbers not trustworthy) is always red.
    stage('Coverage')  { steps { prCheck('coverage') } }
    // D5b: mutation testing – breaks the templates on purpose, one small break at a time; does a unit test fail?
    // GATE (COVERAGE_GATE, default on): a survivor or STALE exception fails its template file's test case
    // (coverage.mutations.<chart>) and the stage is red; gate off = report only (skipped). A failed measurement is
    // always red. Runs on every CPU of the agent (count in the log).
    stage('Test Quality') { steps { prCheck('mutation', 'FAILURE', env.MUTATION == 'full' ? 240 : 60) } }
    // 8b: does the PR PROVE its new behaviour? Validator on main vs the PR with its spec + reviewed tests (tool image, no
    // credentials). Green = proved, red = a test rejected / existing test weakened, yellow = gaps or cannot prove (no spec,
    // no reviewed tests: the reason is in the log and in the report).
    stage('Validate') {
      when { expression { return (env.CHART_BRANCH ?: '') != '' } }
      steps { prove('validate', 60) }
    }
    // 8b: the PR's cluster scenarios on throwaway kind clusters (agent, like Install Tests) – only uptycslabs code
    // (origin from the Chart branch stage, unknown = fork). finally removes this build's scenario clusters after an abort.
    stage('PR Tests') {
      when { expression { return (env.CHART_BRANCH ?: '') != '' && params.CLUSTER_SCENARIOS != false } }
      steps {
        withEnv(["RUN_ID=b${env.BUILD_NUMBER}", "KIND_PRELOAD=1"]) {   // images: copied from this machine (Docker Hub limit)
          script {
            try {
              prove('scenarios', 60)
            } finally {
              timeout(time: 5, unit: 'MINUTES') {
                sh '''
                  left=$(docker ps -aq --filter "name=^helm-sc-${RUN_ID}-")
                  if [ -n "$left" ]; then
                    echo "PR Tests: removing this build's kind clusters (left by an abort or timeout)"
                    docker rm -f -v $left >/dev/null || true
                  fi
                '''
              }
            }
          }
        }
      }
    }
    // E2: throwaway kind clusters on this agent, only when asked (FRESH_INSTALL_TESTS). Red when a check fails; known bugs
    // (bug #7) are skipped tests. Before Cluster: it never touches the QA cluster.
    // C1 (review 2026-12-19): only helm-automation's own charts or code proven to come from uptycslabs (origin-gate.sh);
    // anything else is REFUSED – the stage turns yellow and the report says INCOMPLETE with the reason.
    stage('Install Tests') {
      when { expression { return params.FRESH_INSTALL_TESTS == true } }
      steps { script { if (originGate('fresh-install')) { freshInstall() } } }
    }
    // H4: released versions -> this build's charts on throwaway kind clusters on this agent, only when asked
    // (UPGRADE_MATRIX). Red when an upgrade check fails; yellow (INCOMPLETE) when something could not be checked (old
    // release does not install here, download failed, image refused). Same origin gate as Install Tests.
    stage('Upgrade Tests') {
      when { expression { return params.UPGRADE_MATRIX == true } }
      steps { script { if (originGate('upgrade-matrix')) { upgradeMatrix() } } }
    }
    // Customer options on throwaway kind clusters on this agent, only when asked (CLUSTER_FEATURES). Red when a check fails;
    // yellow (INCOMPLETE) when something could not be checked or an image is refused. Same origin gate as Install Tests.
    stage('Feature Tests') {
      when { expression { return params.CLUSTER_FEATURES == true } }
      steps { script { if (originGate('cluster-features')) { clusterFeatures() } } }
    }
    // E1: QA cluster, only when asked (CLUSTER_TESTS, or UPGRADE_TESTS which needs the check first). Last, so the render
    // checks above report first. Red when the preflight fails (old tool image, no credential), the cluster stays busy
    // 30 min, the lock is BROKEN, or a check fails. E3: UPGRADE_TESTS adds step upgrade – but only if nothing is red yet.
    stage('Cluster') {
      when { expression { return params.CLUSTER_TESTS == true || params.UPGRADE_TESTS == true } }
      steps {
        script {
          // agents: read-only – are the agents enrolled at Uptycs, did the chart's settings reach the nodes, are the
          // switched-on features active (ci/scripts/cluster-agents.sh; known QA problems are KNOWN, not red)
          String steps = 'check agents'
          if (params.UPGRADE_TESTS == true) {
            if (currentBuild.currentResult == 'FAILURE') {
              echo 'UPGRADE_TESTS: SKIPPED – an earlier stage is red, so this chart is not put on the shared QA cluster. Fix the red stage first; only the read-only check runs.'
            } else if (originGate('upgrade')) {
              // C1: the upgrade puts this build's chart code on the shared QA cluster (cluster-admin) – only own / uptycslabs code
              steps = 'check upgrade'   // the upgrade runs the agent checks itself: before, after upgrade, after rollback
            }
          }
          // lock wait (up to 30 min) + check + agent checks (up to 5 min waiting for proof); the upgrade adds up to
          // ~25 min per release in the worst case (helm --timeout 5 min for upgrade and rollback, 5 min each to be
          // healthy again) plus up to 3 x 5 min of agent checks per release
          clusterRun(steps, steps.contains('upgrade') ? 120 : 45)
          // C1b: a release whose render has an image not in the allow-list (and not already running) was NOT upgraded
          if (steps.contains('upgrade') && fileExists('ci-results/upgrade-refused.txt')) { imageRefused('upgrade') }
        }
      }
    }
  }

  post {
    always {
      // Piece 8: ONE result for the whole build (PASS / PASS WITH LIMITATIONS / INCOMPLETE / FAIL), then Slack.
      script { buildReport() }
      archiveArtifacts artifacts: 'ci-results/*.log, ci-results/*.txt, ci-results/*.xml, ci-results/*.json, ci-results/*.html, ci-results/*.css, ci-results/generated/**, ci-results/cluster/**, ci-results/validate/**, ci-results/ai/**', allowEmptyArchive: true
      script {
        // C4: per-test results on the "Test Result" page. Stage colours stay as set above (red/yellow),
        // so the JUnit step must not change the build result itself.
        try {
          junit testResults: 'ci-results/junit-*.xml', allowEmptyResults: true, skipMarkingBuildUnstable: true
        } catch (NoSuchMethodError e) {
          echo 'JUnit plugin not installed on this Jenkins – Test Result page skipped (logs are still archived).'
        }
      }
    }
    aborted { script { approvedRunForget() } }   // a stopped build did not test anything: it may be started again
    failure {
      echo 'PR checks FAILED – open the red stage(s); each ends with "STAGE <name>: FAILED" (or the branch problem) and a Repro command. Spec stage red = fix ci/specs/pr-<N>.yaml (lines marked -). Cluster stage red = Test Result page, cluster.* cases (preflight, lock, checks, upgrade); ci-results/cluster/ in Build Artifacts (baseline.json, upgrade-<release>-<phase>.json/.log). Lock BROKEN = a release is not back at its baseline: see JENKINS_SETUP section 9. Install Tests stage red = Test Result page, fresh.* cases (each with the reason and a Repro).'
    }
    unstable {
      echo 'UNSTABLE: INCOMPLETE in the build title = the change\'s NEW behaviour is not tested yet (Spec stage: no spec) – not a failure of the change, but not a full pass either; and/or draft tests were generated (Generate stage – review and commit them) and/or snapshots differ (chart output of this branch changed – expected for an intended change, review the diff in the Snapshots stage) and/or the feature catalog on helm-automation needs updating (Catalog stage – not the branch\'s fault).'
    }
  }
}

// Piece 8: ci/scripts/pr-report.sh reads ci-results/ (no credentials, tool image) and decides ONE result. It can only
// make the build WORSE, never better: Jenkins itself never lets a result improve, and the report also counts the result
// so far (JENKINS_RESULT). A broken report is yellow, never green. Superseded builds (NOT_BUILT) get no report.
// Slack last, after every step that touches PR code: sendSlack() below, the token stays inside Jenkins' Slack plugin; any
// Slack problem (no credential, message refused, timeout) is only a log line.
// SPEC_FILE given -> used as it is. Empty and CHART_BRANCH is pr/<N> and helm-automation has ci/specs/pr-<N>.yaml -> that
// spec (Helm-PR-watch starts PR runs without SPEC_FILE; without this, Spec / Validate never ran automatically even after
// QA committed the spec). Anything else -> '' (unchanged behaviour: a chart change without a spec is INCOMPLETE).
String specFileFor(String given, String branch) {
  if (given) { return given }
  if (branch ==~ /pr\/[1-9][0-9]*/) {
    String f = "ci/specs/pr-${branch.substring(3)}.yaml"
    if (fileExists(f)) {
      echo "SPEC_FILE empty: using the committed spec ${f} of ${branch}"
      return f
    }
  }
  return ''
}

// Approved AI tests (ci/scripts/approved-tests.sh): this build remembers that it runs the approved tests of its PR – also a
// build started by hand – so Helm-PR-watch and Helm-AI-draft-check do not start them a second time. A build started by
// another job (PR_SHA is set) stops as NOT_BUILT when another build already ran the same PR commit with the same approved
// tests; a build started by a person always runs. Memory not reachable from this node = a note, the build runs as usual.
def approvedRunRecord() {
  if (!(env.CHART_BRANCH ==~ /pr\/[1-9][0-9]{0,5}/)) { return }
  String full = sh(returnStdout: true, script: '''sed -nE 's/^  PR: +#[0-9]+ \\([^)]*\\) @ ([0-9a-f]{40}).*/\\1/p' ci-results/chart-under-test.txt | head -1''').trim()
  if (!(full ==~ /[0-9a-f]{40}/)) { echo 'Approved tests: the PR commit is not known – this run is not remembered'; return }
  env.APPROVED_SHA = full
  int rc = approvedRunCall("record ${env.CHART_BRANCH.substring(3)} ${full} build:${env.BUILD_NUMBER}${env.PR_SHA ? ' auto' : ''}")
  if (rc == 3) {
    currentBuild.description = (currentBuild.description ?: '') + ' – not started again: another build already ran these approved tests'
    currentBuild.result = 'NOT_BUILT'
    error('ALREADY RUN: another build tested the same PR commit with the same approved tests (see the line above). To run it again, start this job by hand with CHART_BRANCH only')
  } else if (rc != 0) { echo "Approved tests: this run could not be remembered (exit ${rc}) – it may be started once more automatically" }
}
def approvedRunForget() {
  if (env.APPROVED_SHA) { approvedRunCall("release ${env.CHART_BRANCH.substring(3)} ${env.APPROVED_SHA} build:${env.BUILD_NUMBER}") }
}
int approvedRunCall(String args) {
  return sh(returnStatus: true, script: """
    [ -n "\${JENKINS_HOME:-}" ] && [ -d "\$JENKINS_HOME/helm-watch-state" ] || { echo 'Approved tests: no shared memory on this node'; exit 9; }
    docker run --rm \$DOCKER_RUN_ARGS -u "\$(id -u):\$(id -g)" -e HOME=/tmp -e RUNS=/state/approved-runs.txt \\
      -v "\$WORKSPACE":/workspace -v "\$JENKINS_HOME/helm-watch-state":/state -w /workspace \\
      "\$TOOL_IMAGE" ci/scripts/approved-tests.sh ${args}
  """)
}

def buildReport() {
  String now = currentBuild.currentResult
  if (now == 'NOT_BUILT') { echo 'Report: superseded by a newer commit – no report, no Slack'; return }
  int rc = 2
  try {
    timeout(time: 10, unit: 'MINUTES') {
      rc = sh(returnStatus: true, script: """
        docker run --rm \$DOCKER_RUN_ARGS -u "\$(id -u):\$(id -g)" -v "\$WORKSPACE":/workspace -w /workspace \\
          -e CHART_BRANCH -e SPEC_FILE -e BUILD_URL -e JENKINS_RESULT=${now} \\
          -e FRESH_INSTALL_TESTS=${params.FRESH_INSTALL_TESTS} -e CLUSTER_TESTS=${params.CLUSTER_TESTS} \\
          -e UPGRADE_TESTS=${params.UPGRADE_TESTS} -e UPGRADE_MATRIX=${params.UPGRADE_MATRIX} -e CLUSTER_FEATURES=${params.CLUSTER_FEATURES} -e SLACK_NOTIFY=${params.SLACK_NOTIFY != false} \\
          "\$TOOL_IMAGE" ci/scripts/pr-report.sh
      """)
    }
  } catch (e) {
    echo "Report: could not run (${e}) – build marked yellow (no verdict)"
  }
  String r = fileExists('ci-results/report-result.txt') ? readFile('ci-results/report-result.txt').trim() : ''
  if (rc == 1) {
    currentBuild.result = 'FAILURE'
  } else if (rc == 3 || rc == 4) {
    unstable("RESULT: ${r}")
  } else if (rc != 0) {
    unstable("Report: pr-report.sh exited ${rc} – no verdict (never green)")
    r = r ?: 'INCOMPLETE (report failed)'
  }
  currentBuild.description = (currentBuild.description ?: '') + " – RESULT: ${r ?: 'INCOMPLETE (report failed)'}"
  testCaseList()
  if (params.SLACK_NOTIFY != false && fileExists('ci-results/slack.json')) { sendSlack('ci-results/slack.json') }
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

// Test case list: ci/scripts/test-report.sh (tool image, no credentials) writes ci-results/test-cases.txt / .html / .json –
// EVERY test case of this build: its name in plain words, its result (failed first, each with why + Repro) – and adds the
// link to slack.json. It only lists; the RESULT stays pr-report.sh's. Runs after the report, before Slack. Exit 0 = list
// written; anything else (3 = some results unreadable / none, 2 = not written) is yellow, never green.
def testCaseList() {
  int rc = 2
  try {
    timeout(time: 5, unit: 'MINUTES') {
      rc = sh(returnStatus: true, script: '''
        docker run --rm $DOCKER_RUN_ARGS -u "$(id -u):$(id -g)" -v "$WORKSPACE":/workspace -w /workspace \\
          -e CHART_BRANCH -e CHART_REPO -e SPEC_FILE -e BUILD_URL -e GIT_COMMIT -e TOOL_IMAGE \\
          "$TOOL_IMAGE" ci/scripts/test-report.sh
      ''')
    }
  } catch (e) {
    echo "Test case list: could not run (${e})"
  }
  if (rc == 0) {
    echo "Test case list (name, result, how to run it again): ${env.BUILD_URL}artifact/ci-results/test-cases.html  ·  text: ${env.BUILD_URL}artifact/ci-results/test-cases.txt"
  } else if (rc == 3) {
    unstable('Test case list: INCOMPLETE – some results could not be read or none were found (see ci-results/test-cases.txt)')
  } else {
    unstable("Test case list: not written (test-report.sh exited ${rc}) – see the log above")
  }
}

// 8b: ci/scripts/pr-prove.sh validate (tool image) | scenarios (on the agent: kind needs the agent's Docker).
// Exit 0 green · 1 red · 3 yellow (gaps / cannot prove / only skipped) · anything else yellow (no verdict, never green).
def prove(String mode, int minutes) {
  catchError(buildResult: 'FAILURE', stageResult: 'FAILURE') {
    timeout(time: minutes, unit: 'MINUTES') {
      int rc
      if (mode == 'validate') {
        rc = sh(returnStatus: true, script: """
          docker run --rm \$DOCKER_RUN_ARGS -u "\$(id -u):\$(id -g)" -v "\$WORKSPACE":/workspace -w /workspace \\
            -e CHART_BRANCH -e SPEC_FILE "\$TOOL_IMAGE" ci/scripts/pr-prove.sh validate
        """)
      } else {
        rc = sh(returnStatus: true, script: 'ci/scripts/pr-prove.sh scenarios')
      }
      if (rc == 1) {
        error("pr-prove.sh ${mode}: FAILED – see the log above")
      } else if (rc != 0) {
        unstable("pr-prove.sh ${mode}: not proven (exit ${rc}) – see the log above; the report names the reason")
      }
    }
  }
}

// Run one stage of ci/scripts/pr-checks.sh in the tool image. On failure: stage and build get
// onFail (FAILURE = red, UNSTABLE = yellow), pipeline continues with the next stage. Over `minutes` the stage is
// stopped and counts as failed (catchError catches the timeout too), the next stages still run. The schema cache (.cache/kubeconform) stays in the workspace,
// so later builds on the same agent need no schema downloads.
def prCheck(String stage, String onFail = 'FAILURE', int minutes = 30, boolean incompleteYellow = false) {
  catchError(buildResult: onFail, stageResult: onFail) {
    timeout(time: minutes, unit: 'MINUTES') {
      int rc = sh(returnStatus: true, script: """
        docker run --rm \$DOCKER_RUN_ARGS -u "\$(id -u):\$(id -g)" \\
          -v "\$WORKSPACE":/workspace -w /workspace -e K8S_VERSIONS -e CHART_BRANCH -e SPEC_FILE -e MUTATION -e COVERAGE_GATE=${params.COVERAGE_GATE == false ? '0' : '1'} \\
          "\$TOOL_IMAGE" ci/scripts/pr-checks.sh ${stage}
      """)
      if (rc == 3 && incompleteYellow) {
        // INCOMPLETE is never green: stage + build yellow, and the build title says why.
        currentBuild.description = (currentBuild.description ?: '') + ' – INCOMPLETE: new behaviour not tested (no spec)'
        unstable("INCOMPLETE: ${stage} – the change's new behaviour is not tested yet; not a failure of the change (see the stage log)")
      } else if (rc != 0) {
        error("ci/scripts/pr-checks.sh ${stage} exited ${rc}")
      }
    }
  }
}

// E1: run ci/scripts/cluster-run.sh <steps> in the tool image with the QA cluster kubeconfig (Jenkins credential
// qa-cluster-kubeconfig, mounted read-only, never printed). The lock holder is this build (jenkins:<job>#<build>).
// Abort / timeout: Jenkins stops only the "docker run" command – the container itself would go on without anyone
// watching. So the container has a fixed name and the finally block stops it ("docker stop" = TERM, then KILL after
// 90 s): cluster-run.sh then stops the step and releases the lock (or marks it BROKEN if the step changes the cluster).
// --init: a small init process as PID 1 passes the TERM on to cluster-run.sh. Normal end: the container is already
// gone (--rm) and nothing is stopped.
def clusterRun(String steps, int minutes = 45) {
  String container = "helm-ci-cluster-${env.BUILD_TAG}".replaceAll('[^A-Za-z0-9_.-]', '-')
  catchError(buildResult: 'FAILURE', stageResult: 'FAILURE') {
    echo "Cluster: kubeconfig from Jenkins credential 'qa-cluster-kubeconfig' (Secret file) – if it is missing, add it as in ci/JENKINS_SETUP.md"
    withCredentials([file(credentialsId: 'qa-cluster-kubeconfig', variable: 'CLUSTER_KUBECONFIG')]) {
      withEnv(["CLUSTER_CONTAINER=${container}",
               "LOCK_HOLDER=jenkins:${env.JOB_NAME}#${env.BUILD_NUMBER}",
               "LOCK_INFO=${env.BUILD_URL ?: ''}"]) {
        try {
          // up to 30 min waiting for the lock (LOCK_WAIT_SECONDS) + the steps
          timeout(time: minutes, unit: 'MINUTES') {
            sh """
              docker run --rm --init --name "\$CLUSTER_CONTAINER" \$DOCKER_RUN_ARGS -u "\$(id -u):\$(id -g)" \\
                -v "\$WORKSPACE":/workspace -w /workspace \\
                -v "\$CLUSTER_KUBECONFIG":/run/helm-automation/kubeconfig:ro -e KUBECONFIG=/run/helm-automation/kubeconfig \\
                -e LOCK_HOLDER -e LOCK_INFO \\
                "\$TOOL_IMAGE" ci/scripts/cluster-run.sh ${steps}
            """
          }
        } finally {
          timeout(time: 3, unit: 'MINUTES') {
            sh '''
              if docker inspect "$CLUSTER_CONTAINER" >/dev/null 2>&1; then
                echo "Cluster: container still running (abort or timeout) – stopping it so that the cluster lock is released"
                docker stop -t 90 "$CLUSTER_CONTAINER" >/dev/null || true
              fi
            '''
          }
        }
      }
    }
  }
}

// E2: ci/scripts/fresh-install.sh runs on the agent itself (not in the tool image): kind needs Docker, and handing a
// container the Docker socket would give it root on the agent. helm/kubectl still come from the tool image.
// Cluster names start with helm-e2-b<build>-, so the finally block can remove exactly this build's clusters if the build
// was aborted or timed out before the script could delete them (it deletes them itself on a normal end and on TERM).
// -v: kind gives every node an unnamed volume for /var (~1 GB, holds the images); without -v it stays behind (E5).
// C1: ci/scripts/origin-gate.sh <fresh-install|upgrade> on the agent. true = allowed; refused = stage + build UNSTABLE,
// the reason in the build title and in ci-results/<step>-refused.txt (pr-report.sh: INCOMPLETE); any other exit = error.
boolean originGate(String step) {
  int rc = sh(returnStatus: true, script: "ci/scripts/origin-gate.sh ${step}")
  if (rc == 0) { return true }
  if (rc == 3) {
    unstable("REFUSED: ${step} – the code under test is not proven to come from uptycslabs (see the line above)")
    currentBuild.description = (currentBuild.description ?: '') + " – ${step} REFUSED (not uptycslabs code)"
    return false
  }
  error("ci/scripts/origin-gate.sh ${step} exited ${rc}")
}

// C1b: ci/scripts/image-gate.sh refused an image of the chart under test (not in ci/cluster/image-allowlist.yaml): the
// step did not run (fully). Stage + build UNSTABLE, the reason in the title and in ci-results/<step>-refused.txt
// (pr-report.sh: INCOMPLETE). Never red: the chart may be fine – adding an image is a reviewed change of the list.
void imageRefused(String step) {
  String f = "ci-results/${step}-refused.txt"
  String why = fileExists(f) ? readFile(f).trim().replaceAll('\\s+', ' ') : 'see the log above'
  unstable("REFUSED: ${step} – image not allowed: ${why}")
  currentBuild.description = (currentBuild.description ?: '') + " – ${step} REFUSED (image not allowed)"
}

// an image could not be downloaded or copied: nothing is known about the chart. Yellow, never red (pr-report.sh: INCOMPLETE).
void installNotTested() {
  unstable("Install Tests: ${readFile('ci-results/fresh-install-not-tested.txt').trim().replaceAll('\\s+', ' ')}")
  currentBuild.description = (currentBuild.description ?: '') + ' – fresh-install could not be tested (images)'
}

def freshInstall() {
  catchError(buildResult: 'FAILURE', stageResult: 'FAILURE') {
    withEnv(["RUN_ID=b${env.BUILD_NUMBER}", "FRESH_K8S=${params.FRESH_K8S ?: '1.30'}", "FRESH_PREFIX=helm-e2-b${env.BUILD_NUMBER}-", "KIND_PRELOAD=1"]) {
      try {
        // ~18 min per Kubernetes version (3 clusters: Helm 4, Helm 3, node groups); 90 min leaves room for the 3-version check
        int rc = 0
        timeout(time: 90, unit: 'MINUTES') { rc = sh(returnStatus: true, script: 'ci/scripts/fresh-install.sh') }
        // C1b: 3 = REFUSED by the image check (an image not in ci/cluster/image-allowlist.yaml) – yellow, no verdict
        // … or an image could not be downloaded / copied (Docker Hub's limit): yellow too, with its own reason
        if (rc == 3 && fileExists('ci-results/fresh-install-not-tested.txt')) { installNotTested() }
        else if (rc == 3) { imageRefused('fresh-install') } else if (rc != 0) { error("ci/scripts/fresh-install.sh exited ${rc}") }
      } finally {
        timeout(time: 5, unit: 'MINUTES') {
          sh '''
            left=$(docker ps -aq --filter "name=^${FRESH_PREFIX}")
            if [ -n "$left" ]; then
              echo "Install Tests: removing this build's kind clusters (left by an abort or timeout)"
              docker rm -f -v $left >/dev/null || true
            fi
          '''
        }
      }
    }
  }
}

// H4: ci/scripts/upgrade-matrix.sh on the agent itself (Docker for kind – not in the tool image, see freshInstall).
// Exit 0 green · 1 red (an upgrade check failed) · 3 yellow (something could not be checked – the report says
// INCOMPLETE) · anything else red. Cluster names start with helm-um-b<build>-: the finally block removes exactly this
// build's clusters (WITH their /var volumes, E5) if the build was aborted before the script deleted them.
def upgradeMatrix() {
  catchError(buildResult: 'FAILURE', stageResult: 'FAILURE') {
    withEnv(["RUN_ID=b${env.BUILD_NUMBER}", "UM_PREFIX=helm-um-b${env.BUILD_NUMBER}-", "KIND_PRELOAD=1"]) {
      try {
        // ~5-8 min per cluster (3 clusters, one at a time); downloads + helm --wait 5 min each leave room
        int rc = 0
        timeout(time: 120, unit: 'MINUTES') { rc = sh(returnStatus: true, script: 'ci/scripts/upgrade-matrix.sh') }
        if (rc == 3) { unstable('Upgrade Tests: INCOMPLETE – something could not be checked (see ci-results/upgrade-matrix.txt)') }
        else if (rc != 0) { error("ci/scripts/upgrade-matrix.sh exited ${rc}") }
      } finally {
        timeout(time: 5, unit: 'MINUTES') {
          sh '''
            left=$(docker ps -aq --filter "name=^${UM_PREFIX}")
            if [ -n "$left" ]; then
              echo "Upgrade Tests: removing this build's kind clusters (left by an abort or timeout)"
              docker rm -f -v $left >/dev/null || true
            fi
          '''
        }
      }
    }
  }
}

// Customer options: ci/scripts/cluster-features.sh on the agent itself (Docker for kind, see freshInstall). Exit 0 green ·
// 1 red · 3 yellow (something could not be checked, or an image is not allowed) · anything else red. Cluster names start
// with helm-cf-b<build>-: the finally block removes exactly this build's clusters WITH their volumes after an abort.
def clusterFeatures() {
  catchError(buildResult: 'FAILURE', stageResult: 'FAILURE') {
    withEnv(["RUN_ID=b${env.BUILD_NUMBER}", "CF_LEFT=helm-cf-b${env.BUILD_NUMBER}-", "KIND_PRELOAD=1"]) {
      try {
        int rc = 0
        timeout(time: 90, unit: 'MINUTES') { rc = sh(returnStatus: true, script: 'ci/scripts/cluster-features.sh') }
        if (rc == 3) { unstable('Feature Tests: INCOMPLETE – something could not be checked (see ci-results/cluster-features.txt)') }
        else if (rc != 0) { error("ci/scripts/cluster-features.sh exited ${rc}") }
      } finally {
        timeout(time: 5, unit: 'MINUTES') {
          sh '''
            left=$(docker ps -aq --filter "name=^${CF_LEFT}")
            if [ -n "$left" ]; then
              echo "Feature Tests: removing this build's kind clusters (left by an abort or timeout)"
              docker rm -f -v $left >/dev/null || true
            fi
          '''
        }
      }
    }
  }
}
