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

## 3. Later: build every PR automatically
Multibranch Pipeline (GitHub Branch Source) on the same repo, "Discover pull requests from origin" (and forks,
with trust "From users with Admin or Write permission"). Make the check required on `main` once it is stable;
then the GitHub Actions lint workflows can be retired (DECISIONS #2).

## 4. What a good first build looks like
Stages `Tool image`, `Lint`, `Unit tests`, `Snapshots`, `Schemas` all green. In the console:
```
STAGE lint: PASSED
Tests:       122 passed, 2 skipped, 124 total          (k8sosquery; skipped = known chart bugs)
Tests:       85 passed, 5 skipped, 90 total            (kubequery)
PASSED: 15 profiles, chart output identical to the snapshots.
PASSED: 30 profile/version checks for Kubernetes 1.29.0 1.33.0; 4 only show known chart bugs.
```
The first build downloads Kubernetes schemas (~2-3 min in Schemas); later builds on the same agent reuse
`.cache/kubeconform` in the workspace (~10 s). Logs: build page -> Build Artifacts -> `ci-results/*.log`.

## 5. If something is red
| Where | Typical cause | What to do |
|---|---|---|
| Tool image | agent cannot pull from Docker Hub | check agent network / Docker Hub rate limit |
| Any stage: `permission denied` on `/var/run/docker.sock` | Jenkins user not in the `docker` group | agent admin |
| Schemas: `a schema download hung` / `failed downloading schema` | agent cannot reach raw.githubusercontent.com | re-run; check proxy/firewall |
| Any stage: DNS errors inside the container | Docker DNS on that agent | Build with Parameters, `DOCKER_RUN_ARGS=--network=host` |
| Lint / Unit / Snapshots / Schemas with `STAGE ...: FAILED` | a real chart problem | the stage output ends with a `Repro:` command to run it locally |
