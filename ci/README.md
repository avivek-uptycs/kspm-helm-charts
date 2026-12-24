# ci/

Everything for the Helm chart regression automation. See `DECISIONS.md` for why things are the way they are.

| Folder | What goes here | Added in |
|---|---|---|
| `tool-image/` | Dockerfile for the CI tool image (`bparekhuptycs/kspm:helm-ci-tools-<ver>`) | Step 2 |
| `values-profiles/<chart>/` | Sample values files the charts are rendered and tested with | Step 4 |
| `scripts/` | Shell scripts the Jenkins pipeline runs (`pr-checks.sh` = the PR checks) | C1 |
| `features/` | Feature catalog: every chart feature, the PRs that made it, the tests that check it, known gaps | D1 |
| `specs/` | PR spec files `pr-<N>.yaml`: what a chart PR must do (written by QA), template + example | D3 |
| `generated/` | Tests generated from a spec (`pr-<N>/<chart>_test.yaml`), reviewed by QA and committed | D4 |
| `schemas/` | Pinned schemas for non-standard kinds + known chart bugs for the schema check | B4 |
| `cluster/` | QA cluster access: account (`access.yaml`) + `make-kubeconfig.sh` (run once on the master node); `known-qa-issues.yaml` = known problems of the QA cluster itself, not of the chart | E1 |

Fresh install tests (E2) need no folder: `scripts/fresh-install.sh` makes its own throwaway kind clusters.

The pipeline itself is `Jenkinsfile` at the repo root – setup steps in `JENKINS_SETUP.md`. Unit tests and snapshots live in `charts/<chart>/tests/`. PR spec files live in `ci/specs/` (see its README).
