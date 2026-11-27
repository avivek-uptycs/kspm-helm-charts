# scripts/

Shell scripts the Jenkins pipeline runs. Run them from the repo root, inside the CI tool image:

```bash
docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 ci/scripts/<script>
```

| Script | What it does | Step |
|---|---|---|
| `render-profiles.sh <dir>` | Renders every profile in `ci/values-profiles/profiles.yaml` to `<dir>/<chart>/<profile>.yaml` (random webhook certs masked) | 5 |
| `check-snapshots.sh` | Fails if any chart output differs from `charts/<chart>/tests/snapshots/<profile>.yaml`; shows the resource and field that changed | 5 |
| `check-snapshots.sh --update` | Rewrites the snapshots after an **intended** change; commit them with the chart change | 5 |
| `pr-checks.sh all\|lint\|unit\|snapshots\|schemas` | The PR checks. Jenkins runs one stage at a time; `all` runs every stage, keeps going after a failure and prints a summary. Logs in `ci-results/<stage>.log` | C1 |
| `use-chart-branch.sh <repo> <branch>` | Puts the charts of a developer branch, combined with the latest main of that repo, into the workspace (our tests stay). Fails if the branch conflicts with main (developer must pull main). Nothing is committed or pushed | C2 |
| `validate-schemas.sh` | Checks every profile against the Kubernetes schemas of each version in `K8S_VERSIONS` (default `1.29.0 1.33.0`); cache in `.cache/kubeconform`; known chart bugs in `ci/schemas/known-failures.yaml` | B4 |

## Tests for these scripts (`tests/`)

`tests/check-snapshots_test.sh` – 21 tests for the snapshot check (positive, negative, edge). Each test copies the
repo to a temp folder, makes one change a developer could make, and checks the exit code and message. Your working
copy is never touched. Each test has a clear name, a Situation/Expect comment and a Repro line printed on failure.

```bash
docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 ci/scripts/tests/check-snapshots_test.sh
# one test only: add part of its name, e.g. ... check-snapshots_test.sh "typo"
```

`tests/validate-schemas_test.sh` – 25 tests for the schema check (positive, negative, edge, known bugs, cache,
usage errors). Run `ci/scripts/validate-schemas.sh` once first so the copied cache is warm; needs `--network=host`
on the laptop:

```bash
docker run --rm --network=host -u $(id -u):$(id -g) -v $PWD:/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 ci/scripts/tests/validate-schemas_test.sh
```

`tests/pr-checks_test.sh` – 15 tests for the PR check script and the Jenkinsfile (each stage passing/failing,
later stages still run after a failure, logs, usage errors, Jenkinsfile runs exactly the script's stages).

`tests/use-chart-branch_test.sh` – 27 tests: every state a developer branch can be in (up to date, behind,
conflict, already merged), what it changes (add/delete template, new chart, our tests, .helmignore, docs only),
bad input (missing branch, case, slashes, injection attempts, wrong repo, no main), workspace reuse, and end to end
with pr-checks (regression -> red, intended change -> only snapshots differ, syntax error -> lint red).
Uses a local fake upstream repo – never touches GitHub.

`lib/junit.sh` – helper that writes JUnit XML (used by pr-checks.sh, check-snapshots.sh, validate-schemas.sh;
`JUNIT_FILE=<file>` enables it in the two check scripts; `junit_group` puts helm-unittest cases into `unit.<chart>`).

`tests/junit-reports_test.sh` – 18 tests for the reports: counts per stage, unit grouping `unit.<chart>.<suite>`, known bugs skipped, failures carry the
reason/diff, crashes still reported, broken unit test file never looks green, stale reports replaced, XML escaping,
developer-branch wording, Jenkinsfile junit step.

