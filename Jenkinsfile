// =============================================================================
// Helm chart PR checks (C1 + C2 + D1 catalog + D3 spec + D4 generated tests + D5b coverage) – k8sosquery + kubequery
//
// CHART_BRANCH empty  -> test the charts on this branch (helm-automation).
// CHART_BRANCH set    -> test that developer branch, combined with the latest main of CHART_REPO
//                        (in this workspace only – nothing is committed or pushed), with OUR tests.
//                        Branch conflicts with main -> build FAILS, developer must update from main.
//                        Snapshot differences -> UNSTABLE (yellow): expected for an intended change, review the diff.
// SPEC_FILE set       -> D3: check the PR spec (ci/specs/pr-<N>.yaml on helm-automation) against the charts under
//                        test, right after the Chart branch stage. Rejected spec -> build FAILS (red).
//                        D4: no committed ci/generated/pr-<N>/ yet -> Generate writes DRAFT tests to the build
//                        artifacts and the build turns UNSTABLE (yellow) until QA reviews and commits them;
//                        committed -> they run in Unit tests together with ours.
// MUTATION            -> D5b mutation testing (Mutation stage, report only): changed (default) = only the template lines
//                        CHART_BRANCH changed vs main (no CHART_BRANCH: nothing to measure, seconds); full = every
//                        template line of both charts (~14 h on a 5-CPU agent, stopped at 4 h – run it on a laptop,
//                        ~40 min on 20 CPUs); off = nothing.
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
           description: 'Developer branch whose charts to test (e.g. add-priority-class). Empty = the charts on helm-automation itself')
    string(name: 'CHART_REPO', defaultValue: 'https://github.com/uptycslabs/kspm-helm-charts.git',
           description: 'Repository that holds CHART_BRANCH and main (a developer fork is fine)')
    string(name: 'SPEC_FILE', defaultValue: '',
           description: 'PR spec to check, e.g. ci/specs/pr-70.yaml (written by QA on helm-automation, see ci/specs/README.md). Empty = no spec check')
    string(name: 'K8S_VERSIONS', defaultValue: '1.29.0 1.33.0',
           description: 'Kubernetes versions the rendered charts must be valid for (space separated, full versions like 1.33.0)')
    string(name: 'TOOL_IMAGE', defaultValue: 'bparekhuptycs/kspm:helm-ci-tools-1.0',
           description: 'CI tool image with helm, helm-unittest, kubeconform, dyff, yq (see ci/tool-image/)')
    string(name: 'DOCKER_RUN_ARGS', defaultValue: '',
           description: 'Extra "docker run" options, e.g. --network=host if containers on this agent cannot resolve DNS')
    choice(name: 'MUTATION', choices: ['changed', 'full', 'off'],
           description: 'Mutation testing: changed = only template lines CHART_BRANCH changed vs main (no CHART_BRANCH: nothing to measure; a branch like CON-7487 ~3 min); full = every template line of both charts – NOT on this 5-CPU agent (~14 h, stopped after 4 h): run full on a laptop (~40 min, 20 CPUs) or a bigger agent; off = skip')
    booleanParam(name: 'COVERAGE_GATE', defaultValue: true,
           description: 'D5b gate (on since step 4, every measure at 100%): a values key no test sets, a template branch side no test takes, a template break nothing notices, or a STALE exception turns Coverage / Mutation red. Off = report only (gaps are skipped tests)')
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
    SPEC_FILE       = "${(params.SPEC_FILE ?: '').trim()}"
    // params are empty on the very first build of a new job; fall back to the defaults
    K8S_VERSIONS    = "${params.K8S_VERSIONS ?: '1.29.0 1.33.0'}"
    TOOL_IMAGE      = "${params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.0'}"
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
        script {
          currentBuild.description = (env.CHART_BRANCH ? "charts: ${env.CHART_BRANCH}" : 'charts: helm-automation') +
                                     (env.SPEC_FILE ? ", spec: ${env.SPEC_FILE}" : '')
        }
      }
    }
    stage('Chart branch') {
      when { expression { return (env.CHART_BRANCH ?: '') != '' } }
      steps {
        // No catchError: if the branch cannot be fetched or conflicts with main, testing it makes no sense.
        timeout(time: 30, unit: 'MINUTES') {
          sh """
            docker run --rm \$DOCKER_RUN_ARGS -u "\$(id -u):\$(id -g)" \\
              -v "\$WORKSPACE":/workspace -w /workspace \\
              "\$TOOL_IMAGE" ci/scripts/use-chart-branch.sh "\$CHART_REPO" "\$CHART_BRANCH"
          """
        }
      }
    }
    // D3: after Chart branch, so values keys the developer added are found. Red when rejected.
    // D6: also runs with CHART_BRANCH alone – a branch that changes chart files without a SPEC_FILE is red, and a spec's
    // charts: must be exactly the charts the branch changes.
    stage('Spec') {
      when { expression { return (env.SPEC_FILE ?: '') != '' || (env.CHART_BRANCH ?: '') != '' } }
      steps { prCheck('spec') }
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
    stage('Unit tests') { steps { prCheck('unit') } }
    stage('Snapshots') { steps { prCheck('snapshots', env.CHART_BRANCH ? 'UNSTABLE' : 'FAILURE') } }
    stage('Schemas')   { steps { prCheck('schemas') } }
    // D1: catalog is ours (helm-automation) – when testing a developer branch a stale catalog is not their fault -> yellow.
    stage('Catalog')   { steps { prCheck('catalog', env.CHART_BRANCH ? 'UNSTABLE' : 'FAILURE') } }
    // D5b: values-key + branch coverage. GATE (parameter COVERAGE_GATE, default on since step 4 closed every gap): a gap
    // or a STALE exception is a failed test (coverage.keys.<chart>, coverage.branches.<chart>) and the stage is red;
    // listed exceptions are skipped tests. Gate off = report only (gaps skipped, stage green). A failed branch
    // self-check (numbers not trustworthy) is always red.
    stage('Coverage')  { steps { prCheck('coverage') } }
    // D5b: mutation testing – breaks the templates on purpose, one small break at a time; does a unit test fail?
    // GATE (COVERAGE_GATE, default on): a survivor or STALE exception fails its template file's test case
    // (coverage.mutations.<chart>) and the stage is red; gate off = report only (skipped). A failed measurement is
    // always red. Runs on every CPU of the agent (count in the log).
    stage('Mutation')  { steps { prCheck('mutation', 'FAILURE', env.MUTATION == 'full' ? 240 : 60) } }
  }

  post {
    always {
      archiveArtifacts artifacts: 'ci-results/*.log, ci-results/*.txt, ci-results/*.xml, ci-results/generated/**', allowEmptyArchive: true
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
    failure {
      echo 'PR checks FAILED – open the red stage(s); each ends with "STAGE <name>: FAILED" (or the branch problem) and a Repro command. Spec stage red = fix ci/specs/pr-<N>.yaml (lines marked -).'
    }
    unstable {
      echo 'UNSTABLE: draft tests were generated (Generate stage – review and commit them) and/or snapshots differ (chart output of this branch changed – expected for an intended change, review the diff in the Snapshots stage) and/or the feature catalog on helm-automation needs updating (Catalog stage – not the branch\'s fault).'
    }
  }
}

// Run one stage of ci/scripts/pr-checks.sh in the tool image. On failure: stage and build get
// onFail (FAILURE = red, UNSTABLE = yellow), pipeline continues with the next stage. Over `minutes` the stage is
// stopped and counts as failed (catchError catches the timeout too), the next stages still run. The schema cache (.cache/kubeconform) stays in the workspace,
// so later builds on the same agent need no schema downloads.
def prCheck(String stage, String onFail = 'FAILURE', int minutes = 30) {
  catchError(buildResult: onFail, stageResult: onFail) {
    timeout(time: minutes, unit: 'MINUTES') {
      sh """
        docker run --rm \$DOCKER_RUN_ARGS -u "\$(id -u):\$(id -g)" \\
          -v "\$WORKSPACE":/workspace -w /workspace -e K8S_VERSIONS -e CHART_BRANCH -e SPEC_FILE -e MUTATION -e COVERAGE_GATE=${params.COVERAGE_GATE == false ? '0' : '1'} \\
          "\$TOOL_IMAGE" ci/scripts/pr-checks.sh ${stage}
      """
    }
  }
}
