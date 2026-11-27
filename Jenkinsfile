// =============================================================================
// Helm chart PR checks (C1) – k8sosquery + kubequery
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
    string(name: 'K8S_VERSIONS', defaultValue: '1.29.0 1.33.0',
           description: 'Kubernetes versions the rendered charts must be valid for (space separated, full versions like 1.33.0)')
    string(name: 'TOOL_IMAGE', defaultValue: 'bparekhuptycs/kspm:helm-ci-tools-1.0',
           description: 'CI tool image with helm, helm-unittest, kubeconform, dyff, yq (see ci/tool-image/)')
    string(name: 'DOCKER_RUN_ARGS', defaultValue: '',
           description: 'Extra "docker run" options, e.g. --network=host if containers on this agent cannot resolve DNS')
  }

  options {
    timeout(time: 30, unit: 'MINUTES')               // a hung download must not block the agent
    buildDiscarder(logRotator(numToKeepStr: '50'))
  }

  environment {
    // params are empty on the very first build of a new job; fall back to the defaults
    K8S_VERSIONS    = "${params.K8S_VERSIONS ?: '1.29.0 1.33.0'}"
    TOOL_IMAGE      = "${params.TOOL_IMAGE ?: 'bparekhuptycs/kspm:helm-ci-tools-1.0'}"
    DOCKER_RUN_ARGS = "${params.DOCKER_RUN_ARGS ?: ''}"
  }

  stages {
    stage('Tool image') {
      steps {
        sh 'docker pull "$TOOL_IMAGE"'
        sh 'rm -rf ci-results'                     // no stale logs from an earlier build
      }
    }
    stage('Lint')      { steps { prCheck('lint') } }
    stage('Unit tests') { steps { prCheck('unit') } }
    stage('Snapshots') { steps { prCheck('snapshots') } }
    stage('Schemas')   { steps { prCheck('schemas') } }
  }

  post {
    always {
      archiveArtifacts artifacts: 'ci-results/*.log', allowEmptyArchive: true
    }
    failure {
      echo 'PR checks FAILED – open the red stage(s); each ends with "STAGE <name>: FAILED" and a Repro command.'
    }
  }
}

// Run one stage of ci/scripts/pr-checks.sh in the tool image. On failure: stage red, build FAILURE,
// pipeline continues with the next stage. The schema cache (.cache/kubeconform) stays in the workspace,
// so later builds on the same agent need no schema downloads.
def prCheck(String stage) {
  catchError(buildResult: 'FAILURE', stageResult: 'FAILURE') {
    sh """
      docker run --rm \$DOCKER_RUN_ARGS -u "\$(id -u):\$(id -g)" \\
        -v "\$WORKSPACE":/workspace -w /workspace -e K8S_VERSIONS \\
        "\$TOOL_IMAGE" ci/scripts/pr-checks.sh ${stage}
    """
  }
}
