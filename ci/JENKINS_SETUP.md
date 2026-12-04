# Setting up the PR check job in Jenkins (C1)

The pipeline is `Jenkinsfile` at the repo root. All logic is in `ci/scripts/pr-checks.sh`, so a Jenkins run gives
the same result as running the script on a laptop.

## 1. What the agent needs
- `git`, the Docker CLI with access to a Docker daemon, pull access to Docker Hub (confirmed 2026-11-25).
- If the agent itself runs inside a container, the Docker daemon must see the same workspace path
  (the job mounts `$WORKSPACE` into the tool container).
- Plugins: **Pipeline** and **Git** (plus GitHub Branch Source for step 3).

## 2. First run: a plain Pipeline job on our branch
1. New Item -> name `kspm-helm-charts-pr` -> **Pipeline**.
2. Pipeline -> Definition: **Pipeline script from SCM** -> SCM: Git
   - Repository URL: `https://github.com/uptycslabs/kspm-helm-charts.git` or `git@github.com:uptycslabs/kspm-helm-charts.git` (+ Jenkins credentials)
   - Branch: `*/helm-automation`   - Script Path: `Jenkinsfile`
3. Save -> **Build Now**. The first build only registers the parameters (it uses the defaults);
   from the second build on you get **Build with Parameters**.

## 3. Test a developer branch (C2)
**Build with Parameters**:
- `CHART_BRANCH` = the developer's branch, e.g. `add-priority-class` (empty = the charts on helm-automation)
- `CHART_REPO`   = where that branch lives (default `https://github.com/uptycslabs/kspm-helm-charts.git`;
  a developer fork URL also works)

- `SPEC_FILE`    = optional, the PR spec on helm-automation, e.g. `ci/specs/pr-70.yaml` (D3, see `ci/specs/README.md`).
  Commit + push the spec to helm-automation first. Empty = no spec check (stages **Spec** and **Generate** are skipped)

Jenkins combines the branch with the latest `main` of that repo inside the workspace only and runs our tests.

| Result | Meaning | Who acts |
|---|---|---|
| Red at stage **Chart branch**: `has NOT pulled the latest changes from main` | Branch conflicts with main, nothing was tested | Developer: `git pull origin main`, resolve, push, re-run |
| Red at stage **Chart branch**: `could not fetch branch` / `not a valid branch name` | Typo in the branch name or repo URL | Whoever started the build |
| Red at stage **Spec**: lines marked `-` | The spec is incomplete/wrong (typo, missing list, placeholder, values key not in the branch's values.yaml) | Us: fix `ci/specs/pr-<N>.yaml`, push, re-run. A key "not in values.yaml" may also mean the developer forgot to add it there – ask |
| **Yellow** at stage **Generate**: `ACTION (QA): draft tests written` | First run for this spec: draft tests from the spec are in Build Artifacts `ci-results/generated/pr-<N>/` | Us: review, commit as `ci/generated/pr-<N>/` (see `ci/generated/README.md`), re-run |
| Red at stage **Generate** | A spec key renders nowhere, or the draft fails on the branch's charts | Us: check the spec (typo? key only works with another setting?); the message says what |
| Red at Lint / Unit tests / Schemas | The branch breaks something | Developer fixes the chart (Repro command in the log) |
| Red at stage **Catalog** (helm-automation) / **yellow** (CHART_BRANCH set): `missing from the catalog: <N>` | A PR was merged to main and not added to `ci/features/catalog.yaml` – not the developer's fault | Us: add the PR to its feature (or `not_features`) |
| Stage **Catalog**: `could not fetch main` | Agent cannot reach github.com/uptycslabs | agent admin, or set `MAIN_REPO` |
| **Yellow** (UNSTABLE), only Snapshots | Chart output changed. Expected for an intended change | Reviewer reads the diff in the Snapshots stage; after merge we update the snapshots |
| Green | Same output, all checks pass | – |

`ci-results/chart-under-test.txt` (Build Artifacts) records the exact branch and main commits that were tested.

After a PR is merged to main, update helm-automation:
```bash
git checkout helm-automation && git fetch origin && git merge origin/main
docker run --rm --network=host -u $(id -u):$(id -g) -v $PWD:/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 ci/scripts/check-snapshots.sh --update
git diff charts/*/tests/snapshots     # review, then commit + push
```

## 4. Test Result page (C4)
After each build: build page -> **Test Result** (needs the JUnit plugin, installed on most Jenkins; without it the
build still works and only this page is missing). One row per check, grouped by stage and chart:
`lint.<chart>`, `unit.<chart>` (one class per test suite), `snapshots.<chart>`, `schemas.k8s-<version>.<chart>`,
`catalog.check` (4 catalog checks), `catalog.coverage` (one row per feature) and, with SPEC_FILE, `spec.pr-<N>` (5 spec checks). Known chart bugs show as
skipped with the bug number; features nothing tests show as skipped too. Click a failed row to see the reason (for snapshots: the diff). The job page shows a
trend graph over the last builds.

## 4b. Later: build every PR automatically
Multibranch Pipeline (GitHub Branch Source) on the same repo, "Discover pull requests from origin" (and forks,
with trust "From users with Admin or Write permission"). Make the check required on `main` once it is stable;
then the GitHub Actions lint workflows can be retired (DECISIONS #2).

## 5. What a good first build looks like
Stages `Tool image`, `Lint`, `Unit tests`, `Snapshots`, `Schemas`, `Catalog` all green. In the console:
```
STAGE lint: PASSED
Tests:       122 passed, 2 skipped, 124 total          (k8sosquery; skipped = known chart bugs)
Tests:       85 passed, 5 skipped, 90 total            (kubequery)
PASSED: 15 profiles, chart output identical to the snapshots.
PASSED: 30 profile/version checks for Kubernetes 1.29.0 1.33.0; 4 only show known chart bugs.
```
The first build downloads Kubernetes schemas (~2-3 min in Schemas); later builds on the same agent reuse
`.cache/kubeconform` in the workspace (~10 s). Logs: build page -> Build Artifacts -> `ci-results/*.log`.

## 6. If something is red
| Where | Typical cause | What to do |
|---|---|---|
| Tool image | agent cannot pull from Docker Hub | check agent network / Docker Hub rate limit |
| Any stage: `permission denied` on `/var/run/docker.sock` | Jenkins user not in the `docker` group | agent admin |
| Schemas: `a schema download hung` / `failed downloading schema` | agent cannot reach raw.githubusercontent.com | re-run; check proxy/firewall |
| Any stage: DNS errors inside the container | Docker DNS on that agent | Build with Parameters, `DOCKER_RUN_ARGS=--network=host` |
| Lint / Unit / Snapshots / Schemas with `STAGE ...: FAILED` | a real chart problem | the stage output ends with a `Repro:` command to run it locally |
