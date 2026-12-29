# Setting up the PR check job in Jenkins (C1)

The pipeline is `Jenkinsfile` at the repo root. All logic is in `ci/scripts/pr-checks.sh`, so a Jenkins run gives
the same result as running the script on a laptop.

## 1. What the agent needs
- `git`, the Docker CLI with access to a Docker daemon, pull access to Docker Hub (confirmed 2026-11-25).
- If the agent itself runs inside a container, the Docker daemon must see the same workspace path
  (the job mounts `$WORKSPACE` into the tool container).
- Plugins: **Pipeline** and **Git** (plus GitHub Branch Source for step 3).
- Only for the optional Cluster stage (section 7): network access to the QA cluster API and the Jenkins credential `qa-cluster-kubeconfig`.
- Only for the optional Install Tests stage (section 8): Docker that can run privileged containers (kind), ~3 GB free
  disk, internet to download kind and images (confirmed on the controller 2026-12-14: cgroup v1 and inotify 8192/128 work).

## 2. First run: a plain Pipeline job on our branch
1. New Item -> name `kspm-helm-charts-pr` -> **Pipeline**.
2. Pipeline -> Definition: **Pipeline script from SCM** -> SCM: Git
   - Repository URL: `https://github.com/uptycslabs/kspm-helm-charts.git` or `git@github.com:uptycslabs/kspm-helm-charts.git` (+ Jenkins credentials)
   - Branch: `*/helm-automation`   - Script Path: `Jenkinsfile`
3. Save -> **Build Now**. The first build only registers the parameters (it uses the defaults);
   from the second build on you get **Build with Parameters**.

## 3. Test a developer branch (C2)
**Build with Parameters**:
- `CHART_BRANCH` = the developer's branch, e.g. `add-priority-class`, **or a pull request as `pr/<number>`**, e.g. `pr/66`
  (its newest commit, from `refs/pull/66/head`: open, closed or merged PRs, also from forks; the build title shows
  `charts: PR #66 @ <commit>`). Empty = the charts on helm-automation
- `CHART_REPO`   = where that branch lives (default `https://github.com/uptycslabs/kspm-helm-charts.git`;
  a developer fork URL also works)

- `SPEC_FILE`    = the PR spec on helm-automation, e.g. `ci/specs/pr-70.yaml` (D3, see `ci/specs/README.md`).
  Commit + push the spec to helm-automation first. **Required when the branch changes chart files** (D6): with
  `CHART_BRANCH` set and `SPEC_FILE` empty the **Spec** stage is **yellow INCOMPLETE** (the change's new behaviour is
  not tested yet; never a full pass) unless the branch changes only docs (`*.md`).
  Its `charts:` list must be exactly the charts the branch changes. Empty without `CHART_BRANCH` = no spec check.
- `COVERAGE_GATE` = ticked (default): a values key, template branch side or template line no test checks turns
  **Coverage** / **Mutation** red. Untick only to see a report without failing (D5b).

Jenkins combines the branch with the latest `main` of that repo inside the workspace only and runs our tests.

| Result | Meaning | Who acts |
|---|---|---|
| Red at stage **Chart branch**: `has NOT pulled the latest changes from main` | Branch conflicts with main, nothing was tested | Developer: `git pull origin main`, resolve, push, re-run |
| Red at stage **Chart branch**: `could not fetch branch` / `not a valid branch name` | Typo in the branch name or repo URL | Whoever started the build |
| **Yellow** at stage **Install Tests** or **Cluster** (build title `– fresh-install REFUSED (image not allowed)` / `– upgrade REFUSED (image not allowed)`; `ci-results/<step>-refused.txt`) | C1b: the chart under test renders an image that is not in `ci/cluster/image-allowlist.yaml` (QA upgrade: and does not already run in that release). Fresh install stopped / that release was NOT upgraded – no verdict | Us: is the image wanted? If yes, add it to the allow-list in a reviewed change (prefix ending in `/`, or the full image with tag), then re-run. If not, the PR must not add it |
| **Yellow INCOMPLETE** at stage **Spec** (build title `– INCOMPLETE: new behaviour not tested (no spec)`; Test Result: `chart change has a spec` skipped): `the branch changes charts/ (...) but SPEC_FILE is empty` | A chart change without a spec (D6): nothing is broken by this, but nothing tests what the change adds – not a full pass. A red stage next to it is a real failure and wins | Us: write `ci/specs/pr-<N>.yaml` from the PR (TEMPLATE.yaml), push, re-run with `SPEC_FILE` (later drafted automatically, plan piece 4) |
| Red at stage **Spec**: `charts: match the charts the branch changes` | The spec names a chart the branch does not change, or misses one it does | Us: fix `charts:` in the spec; if the PR should change that chart too, ask the developer (branch incomplete?) |
| Red at stage **Coverage** / **Mutation** (gate) | The branch adds a setting, a branch side or a template line no test checks (the log names file:line and a Repro) | Us: add the test (generated drafts from the spec cover most); a real "can't be tested offline" case goes to `ci/coverage/exceptions.yaml` with a reason |
| Red at stage **Spec**: lines marked `-` | The spec is incomplete/wrong (typo, missing list, placeholder, values key not in the branch's values.yaml) | Us: fix `ci/specs/pr-<N>.yaml`, push, re-run. A key "not in values.yaml" may also mean the developer forgot to add it there – ask |
| **Yellow** at stage **Generate**: `ACTION (QA): draft tests written` | First run for this spec: draft tests from the spec are in Build Artifacts `ci-results/generated/pr-<N>/` | Us: review, commit as `ci/generated/pr-<N>/` (see `ci/generated/README.md`), re-run |
| Red at stage **Generate** | A spec key renders nowhere, or the draft fails on the branch's charts | Us: check the spec (typo? key only works with another setting?); the message says what |
| Red at Lint / Unit tests / Schemas | The branch breaks something | Developer fixes the chart (Repro command in the log) |
| Red at stage **Catalog** (helm-automation) / **yellow** (CHART_BRANCH set): `missing from the catalog: <N>` | A PR was merged to main and not added to `ci/features/catalog.yaml` – not the developer's fault | Us: add the PR to its feature (or `not_features`) |
| Stage **Catalog**: `could not fetch main` | Agent cannot reach github.com/uptycslabs | agent admin, or set `MAIN_REPO` |
| **Yellow** (UNSTABLE), only Snapshots | Chart output changed. Expected for an intended change | Reviewer reads the diff in the Snapshots stage; after merge we update the snapshots |
| Green | Same output, all checks pass | – |

`ci-results/chart-under-test.txt` (Build Artifacts) records the exact branch and main commits that were tested.

**Every test case of a build, by name:** Build Artifacts -> `ci-results/test-cases.html` (also `.txt`; the console
ends with the link, Slack carries it). Failed first with why + a Repro command, then "need a look", then skipped with
the reason; then every group. Yellow `Test case list: INCOMPLETE` = some result file could not be read (named in the
list) – the build's RESULT is not changed by the list otherwise.

`test-cases.html` is the **Helm Automation Test Report**: tabs for the overview, what needs attention, known bugs, AI
test cases, each Kubernetes version, each chart check and each kind of cluster test; every test tab opens with a short
summary (what it checks, how, why it matters, tested on, result). The PR number at the top opens the PR in GitHub. View it in Jenkins, or download it: one file is enough.
- **Page without colours and tabs in Jenkins?** Jenkins blocks styles inside archived pages. The style is therefore also in
  `ci-results/test-cases.css`, which Jenkins' default rule allows. If it is still plain, the Jenkins admin sets
  *Manage Jenkins -> System -> Resource Root URL* (Jenkins' own recommendation); a downloaded page always looks right.
- **Font:** Plus Jakarta Sans comes from Google Fonts; where that is blocked the page uses the computer's own font.
- **Stage names since 2026-12-25** (history of the old names stays in the old builds): Unit Tests, Feature Catalog, Test
  Quality (was Mutation), PR Tests (Cluster scenarios), Install Tests (Fresh install), Upgrade Tests (Upgrade matrix),
  Feature Tests (Cluster features). Parameters, scripts and result files keep their names; so does Helm-regression.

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
`catalog.check` (4 catalog checks), `catalog.coverage` (one row per feature) and, with SPEC_FILE, `spec.pr-<N>` (5 spec checks,
6 with CHART_BRANCH: "charts: match the charts the branch changes"); CHART_BRANCH without SPEC_FILE: `spec.branch`. Known chart bugs show as
skipped with the bug number; features nothing tests show as skipped too. Click a failed row to see the reason (for snapshots: the diff). The job page shows a
trend graph over the last builds.

## 4b. Make it a required check on main (D6 – needs a repo admin of uptycslabs/kspm-helm-charts)
The pipeline already turns yellow INCOMPLETE for a chart change without a spec (red before 2026-12-17), red for a spec for the wrong chart, and an untested change
(gate). What is missing is only that GitHub BLOCKS the merge until this job is green. We cannot do that ourselves
(no admin rights on the repo); hand these steps to the admin. Not tried yet – check plugin names on our Jenkins.
1. **helm-automation must be reachable by the job.** Today the job builds the fork `avivek-uptycs/kspm-helm-charts`;
   for a required check, push `helm-automation` to uptycslabs (it is never merged to main) or keep the fork – the job
   only needs read access.
2. **Start the job for every PR** – the Jenkinsfile lives on helm-automation, NOT in the PR branch, so a Multibranch
   job on the PR branches would not find it. Use a trigger on the existing Pipeline job instead (e.g. "GitHub Pull
   Request Builder" or "Generic Webhook Trigger" plugin + a GitHub webhook for pull_request events) that sets:
   `CHART_BRANCH` = PR head branch, `CHART_REPO` = PR head repo URL (forks too), `SPEC_FILE` = `ci/specs/pr-<PR number>.yaml`.
   A PR without a committed spec then fails at **Spec** ("file not found") – QA writes the spec, re-runs.
3. **Report the result to the PR** as a commit status with one fixed name, e.g. `helm-automation`
   (GitHub plugin step `githubNotify` / "Set GitHub commit status"; needs a GitHub token with `repo:status`).
4. **GitHub → Settings → Branches → rule for `main` → "Require status checks to pass before merging"** → select
   `helm-automation`; also "Require branches to be up to date" (our Chart branch stage rejects a branch behind main anyway).
5. Then the GitHub Actions lint workflows can be retired (DECISIONS #2).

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
| Cluster | see section 7c | |
| Install Tests | see section 8c | |
| Cluster, `cluster.upgrade.*` cases | see section 9c | |

## 7. Cluster tests on the QA cluster (E1)
Optional stage **Cluster**, only when the build parameter `CLUSTER_TESTS` is ticked (default off – a normal PR build
never touches a cluster). Today it runs the **read-only smoke check**: API reachable, nodes Ready, our rights, both
releases (`k8sosquery`, `kubequery` in `default`) deployed and rolled out, and it records a baseline (revisions, history,
running images + digests) in `ci-results/cluster/baseline.json`. Later steps (E2/E3) add install and upgrade tests.

### 7a. One-time setup (needed once, before the first CLUSTER_TESTS build)
1. **Account + kubeconfig** (cluster admin, on the QA master node – already done 2026-12-11; repeat only to make a
   new file): copy `ci/cluster/` to the node, run `./make-kubeconfig.sh`. It creates namespace/ServiceAccount
   `helm-automation` (cluster-admin, `ci/cluster/access.yaml`), writes `helm-automation-qa.kubeconfig` and proves it works
   (certificate checked). Running it again keeps the same token (the Jenkins credential stays valid); `--rotate` makes a
   new token and the old one stops working at once.
2. **Jenkins credential:** Manage Jenkins -> Credentials -> System -> Global credentials -> **Add Credentials**:
   Kind **Secret file**, File = the kubeconfig, **ID `qa-cluster-kubeconfig`** (exactly this), Description
   "QA cluster – helm-automation". Then delete every other copy of the file (node, laptop): it is a cluster-admin key.
3. **Tool image 1.1 or newer** (has `kubectl` v1.30 and `helm4` v4.3.2 – the QA cluster uses Helm 4). 1.0 has neither:
   the stage then fails at once with "preflight failed – 'kubectl' not found".
4. **Network:** the agent (and containers started on it – add `DOCKER_RUN_ARGS=--network=host` if they cannot reach it)
   must reach `https://192.168.144.170:6443` (agent confirmed 2026-12-11).

### 7b. Run it
Build with Parameters: tick `CLUSTER_TESTS` (`TOOL_IMAGE` default is 1.1 since E1). The stage runs
last. A good run ends with `LOCK: released`, the Test Result page has `cluster.lock` (preflight, lock acquired, step
check, held until the end, released) and `cluster.check` (11 checks) all green, and Build Artifacts has
`ci-results/cluster/baseline.json`.

**One run at a time:** the cluster has fixed cluster-wide names, so runs take a lock (Kubernetes Lease
`helm-automation/helm-automation-lock`) – across all Jenkins jobs and laptops. A second run waits up to 30 min, then is
red ("cluster stayed busy", names who holds it). A run that dies without releasing it leaves a lock that nobody renews;
after 5 min (`LOCK_LEASE_SECONDS`) the next run takes it over. **Abort** in Jenkins is safe: the job stops the container,
which releases the lock (or, during a step that changes the cluster, marks it BROKEN – see below).

**Agent checks** (step `agents`, read-only, Test Result page `cluster.agents.<phase>.<group>`): after the check the stage
asks whether the agents really work: `config` = the chart's settings reached the nodes, `enrolled` = Uptycs accepts their
data, `feature` = switched-on features are active. It waits up to 5 min for proof. *Skipped* cases say why: `KNOWN` (an old
problem of the QA cluster, listed in `ci/cluster/known-qa-issues.yaml`), `OFF` (feature switched off), `UNPROVEN` (not seen
within the wait – not a failure). By hand, no lock needed: `KUBECONFIG=<file> ci/scripts/cluster-agents.sh before`.

### 7c. If the Cluster stage is red
| Message | Meaning | What to do |
|---|---|---|
| `Could not find credentials entry with ID 'qa-cluster-kubeconfig'` | credential missing / other ID | 7a step 2 |
| `preflight failed – 'kubectl' not found` (or `helm4`) | old tool image | `TOOL_IMAGE` = 1.1 or newer |
| `preflight failed – KUBECONFIG file ... does not exist` | credential not mounted (agent runs in a container whose Docker daemon cannot see the workspace path) | agent admin, see section 1 |
| `cannot talk to the cluster API` | network / cluster down / token rotated | `curl -k https://192.168.144.170:6443/version` from the agent; new token -> new credential |
| `the cluster stayed busy` | another run held the lock 30 min | wait, re-run; the message names the holder (build URL) |
| `the cluster lock is BROKEN` | an earlier run was stopped half-way through a step that changes the cluster | a human checks the cluster (`helm4 history k8sosquery -n default`, `helm4 history kubequery -n default`, `kubectl get pods -A`), repairs it, then clears the lock (below) |
| `the cluster lock was LOST during the run` | the heartbeat could not renew for 5 min (network) – another run may have used the cluster too | results of this run are not trustworthy; re-run |
| a `cluster.agents.*` case red | an agent does not get its settings, is not enrolled, or a feature does not work – and it is not a known QA problem | the case names the node, the problem and a Repro command. Not caused by the chart (QA cluster itself)? Add ONE exact entry per problem line to `ci/cluster/known-qa-issues.yaml` |
| `cluster.agents.*` red with **BLOCKED** | a feature is switched on but something it needs is not installed | install it or switch the feature off – a decision for the QA team |
| a `cluster.agents.*` case says **FIXED?** | failed before, passes now | confirm, then delete its entry in `known-qa-issues.yaml` |
| a `cluster.check` case red | the cluster is not in a good starting state (release failed, pods not ready, …) | the case text says what and gives a Repro command |

Look at or clear the lock by hand (laptop, with the kubeconfig; tool image 1.1):
```bash
docker run --rm --network=host -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace \
  -v /path/to/qa.kubeconfig:/kc:ro -e KUBECONFIG=/kc bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/cluster-lock.sh status
# after checking the cluster, free a BROKEN lock:   ... ci/scripts/cluster-lock.sh clear
```

## 8. Fresh install on throwaway clusters (E2)
Optional stage **Install Tests**, only when the build parameter `FRESH_INSTALL_TESTS` is ticked (default off). It runs
`ci/scripts/fresh-install.sh` **on the agent itself** and never touches the QA cluster: for each Kubernetes version
(`FRESH_K8S`) and Helm 4 and Helm 3, it makes a brand-new kind cluster (`helm-e2-b<build>-<version>-h<helm>`), installs
both charts with fake values, checks them, uninstalls them and deletes the cluster before making the next one.

Checks (Test Result page, `fresh.k8s1-30-helm4` and so on): cluster created, install of each chart, pods Running (and
still running 60 s later), the kubequery CRDs plus every ComplianceRule of the chart (19 today), cluster health (agent
problems such as a too-low inotify limit show up here, not as a chart failure), uninstall (namespaces gone, CRDs kept)
and **known bug #7** (install into an existing namespace) as a *skipped* test while the bug exists.

**E4 – Protect and admission webhooks** (same throwaway cluster, after the clean uninstall; about 25 s more per cluster).
kubequery is installed again with `uptycsProtectDisabled=false` and both admission controllers on – only here, because on
the shared QA cluster the webhooks would see every object of every team:
- `protect: install ...` and `protect: webhooks, Services, TLS Secret and Gatekeeper CRD created` – both
  ValidatingWebhookConfigurations must have `failurePolicy: Ignore`;
- `protect: cluster not blocked while the webhooks cannot answer` – a normal pod in another namespace must still be
  accepted (kubequery cannot answer with a fake tenant). Proven meaningful: with `Fail` the same pod is rejected;
- `known bug #14: helm upgrade keeps the chart's own Gatekeeper CRD` – *skipped* while the upgrade still deletes the CRD
  and every ConstraintTemplate;
- `protect: uninstall removes webhooks, Services and namespace`;
- `protect: customer's own Gatekeeper CRD kept on install and upgrade` – the chart must never take it over or delete it.

### 8a. Setup
Nothing to set up. kind v0.27.0 is downloaded on the first run into the workspace (`.cache/kind/`, kept between
builds, sha256 checked every run), node images come from Docker Hub.

### 8b. Run it
Build with Parameters: tick `FRESH_INSTALL_TESTS`, and pick `FRESH_K8S`:
- `1.30`: the same version as the QA cluster, about 8 minutes (the default).
- `1.29 1.30 1.33`: the release check, about 25 minutes.

The 5-CPU controller runs one cluster at a time; avoid two such builds at the same time.
**Abort** is safe: the script deletes its cluster, and the job's `finally` step removes any kind container of this build
that is left over.

**On a laptop with Cloudflare WARP** (kind nodes cannot download images, pods stay `ImagePullBackOff` with "lookup
registry-1.docker.io ... i/o timeout"): `FRESH_PRELOAD_IMAGES=1 FRESH_HELM=4 FRESH_NODEGROUPS=0 ci/scripts/fresh-install.sh`
pulls the images on the laptop and copies them into every kind node (about 12 minutes). Off in Jenkins.

### 8c. If the Install Tests stage is red
| Case / message | Meaning | What to do |
|---|---|---|
| `preflight: ... Docker is not reachable` | the Jenkins user cannot use Docker | agent admin (docker group) |
| `preflight: ... kind v0.27.0: download ... failed or its sha256 is not ...` | no internet, or the release file changed | check the agent's network; never just change the checksum – find out why it differs |
| `preflight: ... 'helm4' does not run in the tool image` | old tool image | `TOOL_IMAGE` = 1.1 or newer |
| `cluster created` red, "agent problem, not the chart" | kind could not start a cluster (disk, privileged containers) | the case text has kind's last lines |
| `cluster health` red | agent problem: kube-system pods not Running, or "too many open files" | raise the inotify limits on the agent (kind suggests `fs.inotify.max_user_watches=524288`, `max_user_instances=512`) – an admin decision |
| `install <chart>` / `pods Running` / `CRDs and ComplianceRules` / `uninstall` red | a real chart problem on a fresh cluster | the case text says what and shows helm's error or the pod events. Repro on a laptop: `FRESH_K8S=1.30 FRESH_HELM=4 FRESH_KEEP=1 ci/scripts/fresh-install.sh` keeps the cluster to look at |
| `known bug #7 ...` **red** with "bug #7 looks FIXED" | good news: the install now works into an existing namespace | make it a normal check in `fresh-install.sh`, update the known-bugs table in `ci/DECISIONS.md` |
| `known bug #7 ...` red with "not with the known bug #7 error" | the install failed for another reason | read the error in the case text |
| `protect: webhooks ...` red with "failurePolicy" | a webhook would block the customer's cluster whenever kubequery is down | chart problem – report it, do not merge |
| `protect: cluster not blocked ...` red ("REJECTED") | the admission webhook stops normal deployments | chart problem – the case shows the API error |
| `known bug #14 ...` **red** with "bug #14 looks FIXED" | good news: the Gatekeeper CRD survives `helm upgrade` | make it a normal check in `fresh-install.sh`, update the known-bugs table in `ci/DECISIONS.md` |
| `known bug #14 ...` red with "neither the known bug #14 nor fixed" / "upgrade ... failed" | another problem with the upgrade | read the case text |
| `protect: uninstall ...` red ("leftover webhook") | webhooks stay after uninstall and keep intercepting objects | chart problem |
| `protect: customer's own Gatekeeper CRD ...` red | the chart took over or deleted a Gatekeeper CRD it did not create | chart problem – a customer would lose their Gatekeeper |
| `behaviour: osquery got the chart's CA, ...` red | a file the chart delivers (CA, enroll secret, flags, tags) does not reach osquery's folder on the node, or differs – the pod can still be Running | chart/image mismatch – the case shows the node folder and the image's start-script log |
| `behaviour: tags added ...` / `tags removed with helm upgrade ...` red | the node keeps its old tags after `helm upgrade` – both happen today (2026-12-23, `ci/DECISIONS.md` "QA enrollment checks"); the case names the cause: osquery not restarted (chart) or the tags file not removed (image) | not caused by the PR under test unless it changes tags or the start script. *Skipped* on a cgroup v1 host (the current Jenkins agent) |
| `images pre-loaded into the cluster` red | only with `FRESH_PRELOAD_IMAGES=1`: an image could not be copied into a node | the case names node and image; expect `pods Running` to be red too |
| `behaviour: osqueryd runs with every file it is given` red | no osqueryd on the node, a file it is started with is missing, or the container restarted | read the case text |
| `behaviour: kubequery uses the chart's CA` red | kubequery trusts another CA than the chart's nginx-secret | chart/image mismatch |
| `behaviour: kubequery may read everything, ...` red | kubequery's rights differ from the catalog (`kubequery.rbac`) – the case lists each right | a wider right (delete, create pods, secrets write) = security problem, do not merge; a narrower one = check with the chart owners, then update `RBAC_WANT` in `fresh-install.sh` |
| `known bug #16 ...` / `known bug #15 ...` **red** with "looks FIXED" | good news: the proxy (#16) / the CA with a tag without a version (#15) now reaches osquery | make it a normal check in `fresh-install.sh`, update the known-bugs table in `ci/DECISIONS.md` (and the pr-18 unit test / Q8) |
| `known bug #16 ...` / `known bug #15 ...` red with "neither the known bug ... nor fixed" | another problem with the same feature | read the case text |
| `node groups: 3-node cluster created ...` red | kind could not make the 3-node cluster (memory/CPU of the agent) or a node is missing | agent problem, not the chart – `free -g` on the agent; `FRESH_NODEGROUPS=0` skips the node groups meanwhile |
| `node groups: one osquery pod per node ...` red | a node has no osquery pod, two, or one from the wrong DaemonSet / with another group's cpu/memory – the case lists every pod (node, DaemonSet, phase, ready, limits) | chart bug in `daemonset-nodegroups.yaml` / the node affinity – do not merge |
| `node groups: each node gets its group's tags` red | a node's tags file is not its group's | chart bug (group ConfigMap) |
| `node groups: a node that changes group is handed to ...` red | after a label change the old pod is not marked for deletion, or no pod (or two) of the new group's DaemonSet is made for the node – the case lists every pod | chart bug (node affinity / nodeSelector) – do not merge |
| `node groups: a node that changes group gets ...` skipped "kind on a cgroup v1 host ..." | expected on the current Jenkins agent (cgroup v1): kind there cannot remove a pod osquery ran in; real cgroup v1 nodes can (QA cluster 2026-12-17). RollingUpdate / OnDelete / disableDefault are then skipped too | nothing to do; a cgroup v2 agent runs them. Run them on a laptop meanwhile |
| `node groups: a node that changes group gets ...` red | handed over, but the old pod does not go or the new one does not run | If the old pod shows a deleting time but is still Running, read the case's `diagnostics:` part: osquery STAT `D` or kubelet kill errors = osquery cannot be stopped (report it); low MemAvailable / high load = agent too small (`free -g`) |
| `update strategy RollingUpdate ...` / `OnDelete ...` red | an upgrade did not replace the pods (RollingUpdate), or replaced them although the customer chose OnDelete, or a deleted pod did not come back | chart bug (`updateStrategy` not passed on) |
| `node groups: upgrade to disableDefault ...` red | the catch-all group did not take over, or a DaemonSet stayed behind | chart bug |
| `node groups: never two osquery pods running on one node` red | at some moment one node ran two osquery pods (a pod being deleted counts until its containers stopped) – the case names node and pods | both write the node's osquery folder: chart bug (podAntiAffinity / maxSurge) – do not merge. "not a pod change" / "saw no pod being replaced" = the watch itself broke: rerun |

Left-over clusters (should not happen, but a killed agent could leave some). **Every build removes them by itself**
(E5): the first stage runs `ci/scripts/sweep-kind.sh`, which removes `helm-e2-*` (Fresh install), `helm-sc-*`
(cluster scenarios) and `helm-um-*` (upgrade matrix, section 15) kind clusters whose nodes are all older than 6 h, with their volumes (log lines `sweep: ...`; a `sweep: WARNING` never fails the build). A cluster
kept on the agent with `FRESH_KEEP=1` is removed too once it is older than 6 h. To look or clean up sooner by hand:
```bash
SWEEP_DRY_RUN=1 ci/scripts/sweep-kind.sh                       # what the sweep would remove now
SWEEP_HOURS=2 ci/scripts/sweep-kind.sh                          # remove those older than 2 h (2 = smallest allowed)
```
Or by hand (only when no Fresh install build is running):
```bash
docker ps -a --filter name=^helm-e2- --format '{{.Names}}'     # list them
docker rm -f -v $(docker ps -aq --filter name=^helm-e2-)          # remove them + their /var volumes (only when no Fresh install build is running)
```

## 9. Upgrade tests on the QA cluster (E3)
Build parameter `UPGRADE_TESTS` (default off). It runs in the **Cluster** stage, after the read-only check (ticking it
runs the stage even without `CLUSTER_TESTS`). `ci/scripts/cluster-upgrade.sh` upgrades the releases already on the QA
cluster (`k8sosquery`, then `kubequery`, both in `default`) to **the charts of this build** – main, or the developer branch
from `CHART_BRANCH` – checks them, and **always rolls back** to the revision they had before. Helm 4 only (what the QA
team uses). Values and enrollment secrets stay on the cluster (`--reset-then-reuse-values`); they are never read.

Per release (Test Result page, `cluster.upgrade`): baseline healthy · target chart renders with the release's values ·
(kubequery) **known bug #12** · (kubequery) CRDs in `crds/` match the cluster · upgrade · healthy after the upgrade ·
rollback · back at the baseline (same revision chart, same containers, images **and** digests). The agent checks of 7b run
before, after the upgrade and after the rollback: a problem that appears only after the upgrade is red, one that was there
before is `KNOWN`. They never stop the run or the rollback (`UPGRADE_AGENT_CHECKS=0` = off). Evidence per phase in
Build Artifacts: `ci-results/cluster/upgrade-<release>-<before|after-upgrade|after-rollback>.json` and `.log`.

### 9a. Setup
Nothing new: the E1 setup (credential `qa-cluster-kubeconfig`, tool image 1.1) is enough.

### 9b. Run it
Build with Parameters: tick `UPGRADE_TESTS` (and `CHART_BRANCH` to test a developer branch). About 10–20 minutes
after the check; the agents restart twice (upgrade and rollback) if the branch changes their pods.
- **Skipped when an earlier stage is red** (lint, unit tests, fresh install, …): a chart that already failed is not put on
  the shared cluster. The Cluster stage then runs only the check and says `UPGRADE_TESTS: SKIPPED – an earlier stage is red`.
- **Known bug #12 is yellow, not red**: today rule N032 conflicts (bug #13), so the run upgrades kubequery with
  `--force-conflicts` and says so. When the chart's rule text is fixed, the case turns green by itself.
- **Abort is safe but needs a human**: Abort during an upgrade or rollback stops the run within seconds and marks the
  cluster lock **BROKEN** (the release may be half-changed). Proven on kind 2026-12-14. Recover as in 9d.

### 9c. If a `cluster.upgrade` case is red
| Case / message | Meaning | What to do |
|---|---|---|
| `baseline: healthy before the upgrade` red | the release was already unhealthy – it was **not touched** | look at the release (`helm4 history`, pods); not a problem of the chart under test |
| `target chart renders` red | the branch does not render for this release – **nothing was changed** | helm's error is in the case text; Repro command included |
| `known bug #12` red ("not a field conflict") | a ComplianceRule is rejected by the API server | the case text has the server's error |
| `CRDs in crds/ match the cluster` yellow (WARNING) | the branch changes a CRD: `helm upgrade` never applies `crds/` | tell the developer: customers who upgrade keep the old CRD unless they apply it by hand |
| `upgrade to <chart>` red | helm upgrade failed (e.g. pods never ready) – the rollback still ran | helm's error is in the case text |
| `healthy after the upgrade` red | pods not ready in 5 min, wrong revision, or a container now runs another image | case text: which pod/why (e.g. CrashLoopBackOff) or before/now image lines |
| `rollback ...` red or `back at the baseline ...` red, lock **BROKEN** | a release is **not back** where it was – nothing else was touched | 9d |

### 9d. Lock BROKEN after an upgrade run – bring the cluster back
1. Read the baseline revision: Build Artifacts `ci-results/cluster/upgrade-<release>-before.json`, field
   `.releases[0].helm4.revision` (the red case also names it).
2. On a machine with the kubeconfig (QA master node, or tool image 1.1 with the kubeconfig mounted as in 7c):
```bash
helm4 history kubequery -n default --max 5                                              # see what happened (helm on the QA node = helm 4)
helm4 rollback kubequery <baseline revision> -n default --wait --timeout 300s --force-conflicts   # back to the baseline
CHECK_RELEASES=default/kubequery ci/scripts/cluster-check.sh                            # must end "all passed"
ci/scripts/cluster-lock.sh clear                                                        # only after the check passed
```
`--force-conflicts` is needed on the rollback: without it Helm 4 stops at the kubequery agent's rule (bug #12) – proven on kind.

## 10. PR watcher: test every PR automatically (Helm-PR-watch, plan piece 2)
**When it runs:** every weekday at 09:00 IST (`TZ=Asia/Kolkata`, `0 9 * * 1-5`) – PRs come 1-3 a month, so more
runs were only noise. **Need it now?** Press **Build Now** on
Helm-PR-watch at any time: it does exactly what a timed run does (PR runs, merges, approved tests, AI drafts, AI queue, AI agent).

Each run looks at the open PRs into uptycslabs `main` and starts **Helm-automation** for the newest commit of each PR
that changes chart files (`CHART_BRANCH=pr/<N>`, `PR_SHA=<commit>`), each commit once. Read-only on uptycslabs, runs
no PR code (`ci/scripts/pr-watch.sh`, `ci/jenkins/pr-watch.Jenkinsfile`). Stages in order: Watch PRs · Watch merges ·
Approved tests (section 14: AI tests approved late, not run yet) · AI drafts (section 14) · AI queue (10a, token `helm-bot-github-token`) · AI agent (10b, token
`claude-ai-drafts-fire-token`). The two writing / starting token stages come last. Watch PRs and Watch merges **read**
GitHub with `helm-bot-github-token` too (only their read step, passed by name after a check that the scripts are
unchanged): GitHub then allows 5000 requests an hour instead of 60 per IP address – the 60 ran out on a busy test day
(2026-12-21). Decided by the user (a separate read-only token was offered; ci/DECISIONS.md).

**What the colour means** – the build title starts with it, in these words:

| Colour | Title starts with | What happened | Who acts |
|---|---|---|---|
| GREEN | `GREEN – all done, nothing needs a person` | PR runs / merges / drafts started as needed, AI queue and agent fine | nobody |
| YELLOW | `YELLOW – PR runs were started as usual, but one step needs a look (reason below; tried again next run)` | a side step did not work: an AI step (drafts list, queue push, agent start, "agent started N h ago, no draft"), the memory store, or the read token (`token helm-bot-github-token refused – renew it` / `read GitHub without login (credential … missing)`); the reason follows in the title (`YELLOW: …`) | usually nobody (it retries next run); if the same yellow repeats, the person named in the reason (10a / 10b) |
| RED | `RED – the watcher could not read GitHub / git or hit an error: nothing new was started or remembered` | GitHub or the network failed, or a bad parameter | nobody for one red; repeated red: Jenkins admin (network / GitHub) |
| GREY | `GREY – stopped by hand or by the timeout` | aborted | nobody; the next run continues |

Create it once:
1. In the folder that holds Helm-automation: **New Item** -> name `Helm-PR-watch` -> **Pipeline** -> OK.
2. Pipeline -> Definition **Pipeline script from SCM** -> Git, repo `https://github.com/avivek-uptycs/kspm-helm-charts.git`,
   branch `*/helm-automation`, **Script Path `ci/jenkins/pr-watch.Jenkinsfile`** -> Save.
3. **Build Now** once. **This first build runs LIVE, not as a dry run**: Jenkins does not know the parameters yet,
   so it uses the defaults (DRY_RUN off, WATCH_MERGES on), and DRY_RUN cannot be ticked before this first run.
   It queues one Helm-automation run for the newest commit of every open PR into main that changes charts (the same
   runs you would start by hand – read-only, nothing pushed, fork PRs never run on a cluster), and the "Watch merges"
   stage only takes its baseline from the catalog (`# WARNING: no state file – memory rebuilt from the catalog …: N
   merged PR(s) listed there = already handled (baseline), 0 not listed = to start`). From then on the timer runs it (weekdays 09:00 IST).
   Later look-only runs: **Build with Parameters** with **DRY_RUN** ticked – the log lists `START pr/<N> …` /
   `DRY RUN – would start …` and starts and remembers nothing.

What you see:
| Where | Meaning |
|---|---|
| Watcher build title `2 started` | 2 Helm-automation runs queued (one per PR commit); the log names each PR and commit |
| Watcher log `# PR #66 @ 9249e0c: started before – nothing to do` | that commit already has its run (no duplicates) |
| Watcher log `changes no chart file – remembered, not started` | docs / tests-only commit, nothing to test |
| Watcher log `waits for the next run` | more than MAX_START (5) PRs need a run; the rest start on the next run (or Build Now) |
| **Watcher red** (`could not list open PRs` / `the PR list is not what GitHub returns` / `could not fetch main`) | GitHub or the network failed; nothing was started and nothing remembered, the next run tries again |
| Helm-automation title `charts: PR #66 @ 9249e0c` | a run the watcher started; colours as in sections 3 and 6 (no spec yet = yellow INCOMPLETE) |
| Helm-automation **grey NOT_BUILT**, title `– superseded by a newer commit, not tested` | the developer pushed again before this run fetched the PR; the run for the newer commit tests it. Never cancels another run |

Rules: one watcher run at a time, pinned to the node `WATCH_NODE` (default `built-in` – keep it there: the memory
store below is on the Jenkins machine).

**Memory outside the workspace (H2).** The watcher remembers what it started in 4 files of its workspace: the PR
commits (`.cache/pr-watch/state`), the merges (`.cache/merge-watch/state`), the AI drafts checked
(`.cache/pr-watch/ai-drafts-started.txt`) and the PRs the cloud agent was started for (`.cache/pr-watch/ai-fired.txt` –
lost, the agent would be started **again for every PR**). They are also kept in **`$JENKINS_HOME/helm-watch-state/`**
(made by the job, mode 700; `ci/scripts/watch-state.sh`): the first stage **Memory** copies them in, the end of every
run (also a red or aborted one) copies them back, atomically. So "Wipe Out Current Workspace", a disk cleanup or a
new workspace forgets nothing. Nothing to set up. What you may see:

| Where | Meaning | What to do |
|---|---|---|
| log `memory: … restored from the store (N line(s))` / `… saved` | normal | nothing |
| log `memory: …: none in the store yet – the workspace copy is used and saved at the end` | first run after H2 part 2 | nothing |
| **red** in stage Memory (`cannot make the store folder`, `is not a readable plain file`, `is not readable and writable`, `JENKINS_HOME is not set`) | the memory could not be read – **nothing was started** (it would start things twice) | Jenkins admin: fix the folder's owner / mode (`ls -la $JENKINS_HOME/helm-watch-state`), then Build Now |
| **yellow**, title `memory NOT saved outside the workspace` | this run's memory is still in the workspace, not in the store | same check; the next run saves it again |
| **yellow once**, title `merge memory rebuilt from the catalog` | the merge memory was missing in both places (first run ever, or the store was lost) and was rebuilt from the catalog | QA: look at the merges it started (normally none) |

To start from scratch on purpose (rarely needed): delete the file in `$JENKINS_HOME/helm-watch-state/` **and** in the
workspace – deleting only one of them changes nothing. A commit is
remembered only after its run was queued, so a failed start is retried, never lost. Closed or merged PRs are
forgotten here (merged PRs are handled by the "Watch merges" stage, section 11). The watcher uses 2 GitHub API calls a
run (1 per Watch stage, plus curl retries). With the token GitHub allows 5000 an hour; without it (credential missing
or refused) 60 an hour **per IP address, shared with everything else behind that IP**.

| Watcher log / title | Meaning | What to do |
|---|---|---|
| **red**, `could not list open PRs … GitHub's hourly limit for requests without login (60 …) is used up – it refills at HH:MM UTC` | read without token and the shared 60 are gone | wait until HH:MM (UTC), then Build Now; check the credential `helm-bot-github-token` exists |
| **red**, `… hourly limit for requests with the token helm-bot-github-token (5000 …) is used up` | very unusual (something else uses the same token heavily) | wait until HH:MM; find what uses the token |
| **yellow**, `token helm-bot-github-token refused – renew it` | the token expired or was revoked; GitHub was read without login, PR runs still started | renew the token (section 11a, step 1–2: same ID) |
| **red**, `could not reach GitHub (curl exit …)` / `HTTP 5xx` | network or GitHub problem | nothing; the next run tries again |

### 10a. AI queue: the open PRs for the Claude cloud agent (plan piece 7, ci/ai/README.md)
The Claude cloud agent cannot read uptycslabs through the GitHub API (its session gets 403), so the stage
**AI queue** (parameter `AI_QUEUE`, on by default) writes one `queue/pr-<N>.json` per open PR into main (title,
description, head commit, ...) to the branch **`ai-queue` of our fork**, from the PR list Watch PRs just read
(`.cache/pr-watch/pulls.json` – no second API call). Next to it `queue/pr-<N>.cases.json`: the **checklist**, every case the
PR changes (`find-cases.sh` renders the chart before and after the PR); the agent must test each one. `ci/scripts/ai-queue-export.sh sync` commits only when something
changed and pushes only `refs/heads/ai-queue`, never with force. The first live run creates the branch (no shared
history with the charts).

Needs: the credential `helm-bot-github-token` (section 11a; fine-grained token, our fork only, Contents read+write).
It is used only in this stage, passed to docker by name, after checking `ci/scripts/ai-queue-export.sh` is the job's
own unchanged copy. With **DRY_RUN** ticked the stage uses no credential and logs `DRY RUN – would push …`.

| Where | Meaning |
|---|---|
| Watcher title `…, AI queue ok` + log `# pushed abc1234 to … ai-queue: AI queue: 3 open PR(s) (+1 ~0 -0)` | queue updated |
| Log `# nothing changed: …` | the queue already matched the open PRs (no commit) |
| **Watcher yellow**, title `…, AI queue NOT updated` | the fork could not be read or the push failed (`push of ai-queue … failed`) – tried again on the next run; PR runs were started as usual |
| **Watcher red**, log `Could not find credentials entry with ID 'helm-bot-github-token'` | the credential is missing (section 11a); PR runs were already started by the earlier stage |

### 10b. AI agent: start the Claude cloud agent when a PR needs a draft (plan piece 7, ci/ai/README.md)
The cloud task **"Helm AI test drafts"** has **no schedule**. The last stage **AI agent** (parameter `AI_AGENT`, on by
default) starts it only when a PR really needs a draft: `ci/scripts/ai-agent-fire.sh plan` runs the agent's own planner
(`ai-draft-plan.sh`: open PR into main, changes charts, no spec / tests on helm-automation, no draft branch yet), and
`fire <N> <sha>` calls the task's **API trigger** (research preview, https://code.claude.com/docs/en/routines) with the
text `Draft ONLY PR #<N>` – the agent then drafts just that PR (`ONLY=<N>`), so a PR it failed on can never block a
newer one. It runs on the claude.ai subscription; no Anthropic API key.

Rules: a start is remembered (`.cache/pr-watch/ai-fired.txt`) **only after the API accepted it**; a failed start is
tried again on the next run. Started but no draft branch yet: a note for 2 hours (`PR #5: agent started 12 min ago,
no draft yet`), then yellow. The request text carries only the PR number and short commit – never PR content.

**Set up once** (the token is only ever typed by you, into Jenkins):
1. claude.ai -> Code -> scheduled tasks -> **Helm AI test drafts** -> **Edit** -> **+** -> **API** -> **Generate token**.
   Copy the token (shown once) and the **fire URL** (`https://api.anthropic.com/v1/claude_code/routines/<id>/fire`).
   Remove the task's schedule (or, if claude.ai needs one, keep it paused): Jenkins starts it.
2. Test it once from a laptop (section 10c).
3. Jenkins -> Manage Jenkins -> Credentials -> (global) -> **Add Credentials** -> Kind **Secret text**, Secret = the
   token, **ID `claude-ai-drafts-fire-token`** -> Create.
4. Check the fire URL claude.ai shows is the default of `AGENT_FIRE_URL` in `ci/jenkins/pr-watch.Jenkinsfile`:
   `https://api.anthropic.com/v1/claude_code/routines/trig_017tGp5F4YyLbfQs8Pck8V3R/fire`. If it differs, the default
   must be changed **in the Jenkinsfile** (timed runs use the defaults, and a value typed under Configure is reset by
   the Jenkinsfile on the next run). Anything other than exactly `https://api.anthropic.com/v1/claude_code/routines/<id>/fire`
   is refused and the token is never sent.
5. Un-pause the task in claude.ai. Until steps 1-3 are done, every watcher run is yellow with
   `credential claude-ai-drafts-fire-token missing` – that is the reminder; PR runs are not affected.

| Title part | Meaning | Next step |
|---|---|---|
| `AI agent started for PR #5` | the agent is drafting PR #5 (~10-30 min); Helm-AI-draft-check was started and waits for the draft | none (section 14) |
| `AI agent: no PR needs a draft` | nothing to do | none |
| `PR #5: agent started 12 min ago, no draft yet` | still within the 2-hour grace | none |
| `YELLOW: PR #5 agent started 3 h ago, no draft (see claude.ai, AGENT_REFIRE=5 to retry)` | the agent ran but pushed no draft | open the task's runs in claude.ai to see why; to try again: Build with Parameters, `AGENT_REFIRE=5` |
| `YELLOW: agent NOT started for PR #5: HTTP 401 – the token was refused …` | token wrong / expired / revoked | generate a new token (step 1) and update the credential (step 3) |
| `YELLOW: agent NOT started …: HTTP 404 – no such task …` | wrong fire URL or task deleted | copy the fire URL again (step 1, 4) |
| `YELLOW: … HTTP 429 – too many starts` / `HTTP 5xx` / `could not reach api.anthropic.com` | limit, API or network | none – retried next run |
| `YELLOW: … HTTP 400 – the request was refused; the preview API may have changed` | the research-preview API changed (or the task is paused) | check the task is un-paused and the docs link above; until fixed: Run now in claude.ai |
| `YELLOW: AI agent not started – credential claude-ai-drafts-fire-token missing` | step 3 not done | do step 3 |
| `AI agent not set up (no AGENT_FIRE_URL)` | someone ran it with `AGENT_FIRE_URL` emptied – no agent started | none for a one-off run; for good: untick `AI_AGENT` (one run) or change the default in the Jenkinsfile |

### 10c. Test the fire token by hand (once, from a laptop)
Starts the task once – it drafts the oldest PR that needs a draft, or replies "nothing to draft". Nothing in Jenkins
changes. `read -s` keeps the token off the screen and out of the shell history; curl reads it from stdin, never from
the command line:
```bash
read -rs -p 'Fire token: ' TOKEN; echo
read -r  -p 'Fire URL:   ' URL
printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" | curl -sS -X POST "$URL" \
  -H 'anthropic-beta: experimental-cc-routine-2026-04-01' -H 'anthropic-version: 2023-06-01' \
  -H 'content-type: application/json' --data '{"text":"Manual test from a laptop: run Step 1 only and report what ai-draft-plan.sh says."}' \
  --config - -w '\nHTTP %{http_code}\n'
unset TOKEN
```
Expected: `HTTP 200` and a JSON answer with a `https://claude.ai/code/…` session link (open it to watch the run).
`HTTP 401` = token wrong; `HTTP 404` = URL wrong; `HTTP 400` naming the beta header = the preview API changed.

## 11. Add a merged PR's tests to the suite (Helm-add-to-suite, plan piece 9)
After a PR is merged into uptycslabs `main`, the job **Helm-add-to-suite** builds the bot branch `auto-tests/pr-<N>`
from `helm-automation` of our fork: merges main at the PR's merge commit, updates the snapshots (main's output is
the truth now), **moves** QA's reviewed `ci/generated/pr-<N>/<chart>_test.yaml` to
`charts/<chart>/tests/pr<N>_<feature>_test.yaml` (never changes it), adds the PR and the tests to the feature in
`ci/features/catalog.yaml`, checks it all (no weakening + lint, unit, snapshots, schemas, catalog, coverage), and then
opens a PR **in our fork** `auto-tests/pr-<N> -> helm-automation`. It merges that PR itself only when everything in it
was already reviewed by a person, the feature is already in the catalog and every check is green; otherwise the PR
waits for QA (`[needs QA]` in its title, the reasons in its text).

A generated file counts as reviewed when it is committed in `ci/generated/pr-<N>/` with a line
`# REVIEWED <date> <who>` and no `REVIEW BEFORE COMMITTING` line left (ci/generated/README.md step 2).

### 11a. One-time setup
1. **Token** (GitHub, your account): Settings -> Developer settings -> Fine-grained tokens -> Generate:
   Resource owner = you, **Only select repositories: `avivek-uptycs/kspm-helm-charts`**, permissions
   **Contents: Read and write**, **Pull requests: Read and write** (Metadata read-only is added by GitHub), nothing else.
   Expiry: your choice (90 days is a good default – note the date).
2. **Jenkins credential**: Manage Jenkins -> Credentials -> Global -> Add: Kind **Secret text**, Secret = the token,
   ID **`helm-bot-github-token`**. Never paste the token anywhere else. Used by: Helm-add-to-suite (publish), the
   watcher's AI queue (push `ai-queue`), and the watcher's Watch PRs / Watch merges to **read** GitHub (5000 requests
   an hour instead of 60). When it expires the watcher turns yellow (`token … refused – renew it`) and keeps working
   without login; renew it here with the same ID.
3. **Job**: New Item -> `Helm-add-to-suite` -> Pipeline -> Pipeline script from SCM -> Git, repo
   `https://github.com/avivek-uptycs/kspm-helm-charts.git`, branch `*/helm-automation`,
   **Script Path `ci/jenkins/add-to-suite.Jenkinsfile`** -> Save -> **Build Now** once (reads the parameters).
4. **Watcher**: nothing to tick. **WATCH_MERGES is on by default** in `ci/jenkins/pr-watch.Jenkinsfile`, because the
   timed runs of Helm-PR-watch always use the parameter **defaults** – ticking a box in Build with Parameters
   changes only that one run. Jenkins reads a new default only when a run executes the new Jenkinsfile, so after a
   push that changes it, the change applies from the **next** run (allow ~20 min).
   The watcher's memory is `.cache/merge-watch/state` in its workspace, kept also in `$JENKINS_HOME/helm-watch-state/`
   (section 10, H2 part 2). When it is missing in both (the first run, or the store was lost) the memory is rebuilt from `ci/features/catalog.yaml` (review item H2): a merged PR the
   catalog lists (`prs:` or `not_features`) counts as handled (`baseline`), one it does not list is started like any
   new merge – so a PR merged while the memory was lost is **not** lost. The log then shows `# WARNING: no state file
   – memory rebuilt from the catalog …` and the watcher run is yellow once. No / broken / empty catalog: the stage stops (exit 2), nothing is started and
   no memory is written. A merge still waiting for QA (its fork PR not merged yet) may be started once more after a
   wipe – harmless, Helm-add-to-suite reruns give the same branch. To see what it would start without starting
   anything: Build with Parameters with DRY_RUN ticked.

### 11b. Two ways to start it, never added twice
| Way | Who / when | What you do |
|---|---|---|
| **By hand** | a person, right after the merge | Helm-add-to-suite -> Build with Parameters: `PR_NUMBER` = the merged PR, tick **PUBLISH**. Leave `MERGE_SHA` empty: it is looked up on main |
| **Automatic** | Helm-PR-watch, next run (weekdays 09:00 IST or Build Now) | nothing. It saves only when `PUBLISH_MERGES` is on (**off today** = practice runs) |

```
PR merged ─┬─ by hand (PR_NUMBER, PUBLISH) ─┐
           └─ Helm-PR-watch, next run ──────┴─► already in the suite? ─ yes ─► stop, nothing added, no Slack
                                                        └─ no ─► build + check ─► all reviewed + green: added
                                                                              └─► else: PR in our fork, QA decides
```
**Never twice:** a PR whose `ci/generated/pr-<N>/manifest.yaml` is on helm-automation is already added -> the run stops
green. A test whose name is already in the chart's suite, whatever the file, is not added again (QA is told). A fork PR
that already waits with the same content is not pushed again. A branch `auto-tests/pr-<N>` a person changed is **never
overwritten** (`kept`).
**PUBLISH** off = practice run: builds and checks the branch, pushes nothing. PR not merged yet: the build ends grey.
Do not change parameters under Configure: the Jenkinsfile resets them on every run.

**Switch the automatic way on:** in `ci/jenkins/pr-watch.Jenkinsfile` set the default of `PUBLISH_MERGES` to `true`,
commit, push (timed runs always use the defaults). Do it after the first real merge's practice run looked right. A merge
that was only practised is remembered as done: save that one by hand.

**Slack:** added (green) · QA must review, with the reasons and the link (yellow) · practice run, nothing saved
(yellow) · run it again (yellow) · conflict / blocked / failed (red). Already added or still waiting: no message.

`MAIN_BRANCH` (default `main`) and `BASE_BRANCH` (default `helm-automation`) are only for the end-to-end test on
throwaway branches of our fork (`UPSTREAM_REPO` = our fork, `MAIN_BRANCH=e2e-main`, `BASE_BRANCH=e2e-<name>`): the bot
then builds on and merges into that branch, never helm-automation. Any other BASE_BRANCH is refused (job and script).

| Result | Meaning | You do |
|---|---|---|
| green, `all reviewed + green – merged` | helm-automation now has the PR's tests (fast-forward, no merge commit) | `git pull fork helm-automation` before your next local change |
| yellow, `waits for QA review` | fork PR `[needs QA] Add PR #N tests…` lists why (new feature draft, no spec, draft test, a red check…) | review it, fix on the branch or merge it |
| yellow, `… – not-merged` | helm-automation moved while this ran (it was built on an older one) | rerun the job for the same PR |
| red, `merge conflict` | main does not merge into helm-automation by itself | `git merge <MERGE_SHA>` on helm-automation by hand, push, rerun |
| red, `BLOCKED – would weaken the suite` | the bot's own commit changed/deleted a test or catalog entry – a bug in the bot | nothing was pushed; report it (archived `weak.txt`) |
| green, `already in the suite – nothing to add` | added before, by hand or by the watcher | – |
| yellow, `waits for QA review – waiting-already` | the same fork PR still waits | review it |
| yellow, `… – kept` | a person changed the branch `auto-tests/pr-<N>`; the bot left it alone | merge its PR, or delete the branch and rerun |
| grey, `not merged into main yet` | started by hand too early | run it after the merge |

Rules: one run at a time (each builds on the helm-automation the previous one may have moved). The token is used
only in the Publish stage, inside `add-to-suite.sh publish`, which runs only git and curl on the checked commit; the
stages before it render main's charts with no credentials. The bot never writes to uptycslabs (refused by the
script, whatever FORK_SLUG says) and never force-pushes helm-automation.

## 12. Regression run + which PR broke it (Helm-regression, Phase F)
Every night (~00:00 IST) the job **Helm-regression** tests the **latest uptycslabs `main`** with **our suite** (its checkout
of `helm-automation`: tests, snapshots, profiles, catalog) – the same checks as every build: lint, unit, snapshots,
schemas, catalog, coverage (gate on; mutation is not part of it). It does not wait for a PR: it finds what changed
on main since the main our suite was last brought up to date with (`merge-base` of helm-automation and main).
For every red check it says **why**, and checks each answer instead of assuming it (`ci/scripts/regression.sh`):

| Status | Meaning | Who acts |
|---|---|---|
| `BROKEN` by PR #N | green on the suite's main, red tonight; bisect over main's merges (first-parent, one step = one PR) found the first red merge, and the merge before it is green | the PR's developer / QA |
| `BEHIND` PR #N | snapshots or catalog red since PR #N: main's output changed / PR not in the catalog yet. Expected until Helm-add-to-suite adds PR #N (piece 9) | QA: add PR #N (Helm-add-to-suite) |
| `SUITE` | red on the main our suite already has too: our tests / catalog / tool are wrong, not a main PR | us (helm-automation) |
| `FLAKY` | red, then green when run again on the same main | us: find the unstable test |
| `INFRA` | the check could not run tonight **and** not on the suite's own main either (tool error, timeout). If it runs on the suite's main, a PR made it unrunnable (e.g. a chart that no longer renders) and it is reported as `BROKEN` by that PR | us / Jenkins admin |
| `INCOMPLETE` | red, but the culprit was not found (a probe could not run, or MAX_PROBES reached); the range is given | us: rerun / raise MAX_PROBES |

Build colour: green = all checks pass · yellow = only FLAKY / BEHIND · red = anything else. Slack (credential
`slack-integration-token`) one message after every run, by timer or by hand:
green = all good, yellow = needs a look, red = problem found or the run did not finish; per problem: what, since which PR,
who does what next (`ci/scripts/regression-message.sh`, only from the recorded results). **No message in the morning = the
job did not run, or Slack was not reachable** (look at the build list). Archived: `ci-results/regression/`
(`summary.txt`, `result.json`, one log per check run under `runs/`).

**Every test case of the night, by name:** `ci-results/regression/test-cases.html`, the **Helm Regression Test Report** (link
"See all test cases" in the Slack message; also `.txt` / `.json`). Same look as the page of Helm-automation: which commit of
company main was tested, which PR broke a check and who acts next, every test per check, cluster test and Kubernetes version.
Its result words are PASS / NEEDS A LOOK / FAIL / INCOMPLETE = "all good" / "something needs a look" / "problem found" / "did not
finish" in Slack. No link but a note in the message = the page could not be made; the result itself is not affected.

Create it once:
1. In the folder that holds Helm-automation: **New Item** -> name `Helm-regression` -> **Pipeline** -> OK (no "Copy from").
2. Pipeline -> Definition **Pipeline script from SCM** -> **SCM: Git**, repo
   `https://github.com/avivek-uptycs/kspm-helm-charts.git`, branch `*/helm-automation`,
   **Script Path `ci/jenkins/regression.Jenkinsfile`** -> Save.
3. **Build Now** once. Like every new job, this first build runs with the defaults – a real run (read-only: it
   fetches main without credentials, pushes nothing, uses only temporary clusters on this agent, never the QA cluster). From then on it runs every night by itself.

**Upgrade matrix (H4, section 15)** – after the checks, the stage **Upgrade matrix** upgrades the newest release of each
of the 3 newest minor lines to **tonight's main** (`git archive` of the fetched main into `.regression-um/`, removed after;
the workspace's own charts are not touched) on throwaway kind clusters on this agent – so this agent needs **Docker**,
like the one that runs Fresh install. On by default (`UPGRADE_MATRIX`, untick to skip). Red = an upgrade from a
released version breaks, yellow = something could not be checked; the build title gets ` – upgrade matrix RED/YELLOW`,
and the Slack message of the run lists what failed. No bisect for it (~15–25 min per run). Archived:
`ci-results/regression/upgrade-matrix/` (`upgrade-matrix.txt`, `junit-upgrade-matrix.xml`).

Images for this test and the cluster tests below: the agent downloads each one once and copies it into every cluster (`KIND_PRELOAD=1`).
The same is on in Helm-automation (PR / Install / Upgrade / Feature Tests) and Helm-AI-draft-check.
"could not be downloaded … 429 Too Many Requests" = Docker Hub's download limit, not a chart problem: the test is yellow ("could not be
tested"). Run the job again later, or once on the agent: `docker pull <image named in the message>`.

**Tests on real temporary clusters** – then three more stages install **tonight's main** for real
(`ci/scripts/regression-clusters.sh`; kind clusters on this agent, deleted at the end, never the QA cluster):

| Stage | Tick box (all on) | Question it answers |
|---|---|---|
| Fresh install | `FRESH_INSTALL` | Can a new customer install both charts? (`fresh-install.sh`) |
| Cluster features | `CLUSTER_FEATURES` | Do the customers' options really work? (`cluster-features.sh`) |
| PR cluster cases | `PR_CASES` | Does main still do what each **merged** PR promised? (`ci/cluster-cases/pr-<N>/`; cases of a PR not in main yet are left out) |

Red = a check failed on main, yellow = something could not be tested (no cluster, image not downloaded or not allowed);
a red stage does not stop the next one. These stages cannot name the PR (no bisect). One line per check:
`ci-results/regression/clusters/<fresh-install|features|pr-cases>.txt`.

Time: the clusters add about 35-45 min (estimate); besides that one pass of all checks on the agent (~the chart stages of a Helm-automation build), plus for each red check: one
repeat, one run on the suite's main, and at most log2(merges since then) bisect runs (MAX_PROBES caps it, default 10).
Rules: one run at a time; it never changes the workspace's files (a git worktree in `.cache/regression/wt`, removed at
the end); bisect names ONE green -> red step – if main was broken, fixed and broken again, a later night names the next.

## 13. Framework self-tests (Helm-selftest, review item H1)
The framework's own tests (`ci/scripts/tests/*_test.sh`) and planted-bug suites (`*_breaks.sh`) run by themselves, so a
change to a CI script that breaks another one is seen at the next push, not weeks later. Job **Helm-selftest**,
`ci/jenkins/selftest.Jenkinsfile`; the work is done by `ci/scripts/selftest.sh`.

| When | Tier | What runs | Time |
|---|---|---|---|
| every push to `helm-automation` (Jenkins polls the fork every 5 min) | **quick** | `bash -n` on every script + every `*_test.sh`, except the 3 slow ones (fresh-install, cluster-scenarios, pr-checks) – those still run when something they use changed since the last green build | ~25 min |
| every night ~03:00 IST (after Helm-regression) | **full** | every `*_test.sh` AND every `*_breaks.sh` | ~3-4 h (estimate, first nightly will tell) |
| both tiers, before the tests | **shellcheck gate** | `koalaman/shellcheck:v0.10.0` (pinned by digest) `-S warning` on every tracked `ci/*.sh` – no network, workspace read-only, no credentials; result = one row `shellcheck` in the verdict | ~10 s |

Safe: it runs only this branch's own code, in the tool image, with **no credentials and no kubeconfig**
(`KUBECONFIG=/nonexistent`); every file runs on its own copy of the repo, so the workspace is never changed. The network
stays on: kubeconform inside 4 test files downloads Kubernetes schemas (a cache warm-up step fetches them once per build).

Long files run in **parts** at the same time (`SPLIT` in `ci/scripts/selftest.sh`, e.g. `fresh-install_breaks:6`), because one
file must end within its time limit (tests 30 min, breaks 90 min). The report still has one line per file. It is red when
a part is missing or the parts together did not run every test of the file. By hand: `PARTS=4 PART=0` … `PART=3`. To split
another file: use `ci/scripts/lib/parts.sh` in it (3 lines, see its header) and add it to `SPLIT`.

Create it once:
1. In the folder that holds Helm-automation: **New Item** -> name `Helm-selftest` -> **Pipeline** -> OK.
2. Pipeline -> Definition **Pipeline script from SCM** -> **SCM: Git**, repo
   `https://github.com/avivek-uptycs/kspm-helm-charts.git`, branch `*/helm-automation`,
   **Script Path `ci/jenkins/selftest.Jenkinsfile`** -> Save.
3. **Build Now** once. The first build runs the **quick** tier with the defaults; from then on it starts by itself.

Run by hand (**Build with Parameters**): `TIER` auto / quick / full · `ONLY` part of a file name (e.g. `image-gate`:
only those test + breaks files, any tier) · `JOBS` files at the same time (1-8, default 3: leaves 2 of the agent's 5
CPUs free) · `TOOL_IMAGE` · `SLACK_NOTIFY`.

| Where | Meaning |
|---|---|
| Green, title `[quick] GREEN – 33 file(s), … tests/breaks, shellcheck clean (102 scripts)` | every test passed (full: and every planted bug was caught) |
| **Red**, title `[full] RED – 1 of 60 file(s): x_test.sh (2 failed: …)` | a test failed or a break was missed; Test Result page has one row per test / break |
| Red, title `… shellcheck (1 finding(s) in 1 file(s): ci/scripts/x.sh:12:1: warning: … [SC2034])` | a script has a shellcheck **warning** (or error). Info / style notes (e.g. SC2086 unquoted `$x`) do not count. Fix it, or add a `# shellcheck disable=SCxxxx` with the reason on the line above |
| Red, `shellcheck … not trusted` / `could not run (exit N)` | the gate did not give a clean proof: image not pulled (exit 125), bad options (3), output while exit 0, the list of checked scripts differs from the repo's tracked `ci/*.sh` – never counted as green |
| Red, title `… no self-test summary` | a script does not parse (`bash -n`) or selftest.sh could not run – see the log |
| Slack (credential `slack-integration-token`) | plain words (`ci/scripts/selftest-message.sh`): after **every full run**; after a quick run only when its result **changes** (green -> red, red -> green; quick and full are compared separately); **always** when a run did not finish |

### 13a. If it is red
1. Open `ci-results/selftest/summary.txt` (archived): one line per file, and for a red file its **Repro** command.
2. Run that command on a laptop from the repo root (always in the tool image – the host has no yq / helm unittest), e.g.
   `docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/tests/image-gate_test.sh`
   Its full output is also archived as `ci-results/selftest/<file>.log`.
3. `TIMEOUT after 1800s` = the file hung or was too slow; there is no retry (a flaky test stays red on purpose).
4. Only a schema test red with `failed downloading schema … network is unreachable` / `Could not resolve host` = the
   agent (or laptop) could not reach raw.githubusercontent.com – not a code bug. On a laptop whose Docker cannot resolve
   names, add `--network=host` to the docker command (seen 2026-12-21: Docker's default DNS 8.8.4.4 blocked).
5. Shellcheck row red: `ci-results/shellcheck/out.txt` (archived) holds every finding as `file:line:col: warning: … [SCxxxx]`;
   the summary's Repro line runs the same pinned image on a laptop.
6. Running `selftest.sh` by hand: its own settings (`RESULTS_DIR`, `ONLY`, `JOBS`, `BASE_REF`) are NOT passed on to the
   files it runs (fixed 2026-12-21; before, `RESULTS_DIR=/x` made ~70 tests fail falsely).
   Without `SHELLCHECK_RC` there is no shellcheck row (only the job sets it).

## 14. Check the AI drafts (Helm-AI-draft-check, plan piece 7)
The cloud agent writes spec + tests **by hand** (no tool runs in the cloud) and pushes them as branch
`claude/ai-tests-pr-<N>` of our fork (no pull request). **Helm-AI-draft-check** proves whether
that draft is usable before QA spends time on it (`ci/scripts/ai-draft-check.sh`, `ci/jenkins/ai-draft-check.Jenkinsfile`):
our own guard again (the agent's own run is not proof) → only the draft's YAML files on a copy of the current
helm-automation → the PR's charts (`pr/<N>`) → Spec check → Validator (main vs PR) → **case check** → **flaky check** → **cluster tests**. No credentials, never the QA cluster; the
draft branch's own scripts never run.
- **Case check:** Jenkins makes its own list of every case the PR changes (`find-cases.sh`) and looks for a working test,
  or a reason in the spec (`untested_cases`), for each one (`check-cases.sh`). If the list cannot be made, the draft is
  never READY (`cases NOT CHECKED` on the line).
- **Flaky check:** every draft test must give the same answer in 3 runs and together with the whole suite.
- **Cluster tests:** a draft may have up to 3 (`ci/cluster-cases/pr-<N>/`). `ci/scripts/ai-draft-cluster.sh` runs them on
  temporary kind clusters on the Jenkins machine (`helm-sc-d<build>-…`, always deleted): main must fail, the PR must pass.
  Needs Docker and image downloads from Docker Hub inside the clusters. At most 45 min a draft, 90 min together.
  Failed = BROKEN. Could not run = GAPS "NOT CHECKED". PR from an outside fork = GAPS "NOT RUN" (its code is never installed).

**When it runs:** started by Helm-PR-watch **right after it started the cloud agent** (`WAIT_FOR_DRAFT`): the run looks
for the draft every 2 minutes, at most 2 hours, and checks it as soon as the agent pushed it (waiting holds no Jenkins
executor; no draft after 2 hours = yellow) · by the watcher's stage **AI drafts** for a draft nobody checked · a safety net every weekday ~18:00 IST (checks anything not checked yet; seconds when there
is nothing) · **by hand: Build with Parameters, `DRAFT_PR=<N>`** – checks that draft now, also when checked before.

Create it once:
1. In the folder that holds Helm-automation: **New Item** -> name `Helm-AI-draft-check` -> **Pipeline** -> OK.
2. Pipeline script from SCM -> Git, repo `https://github.com/avivek-uptycs/kspm-helm-charts.git`, branch
   `*/helm-automation`, **Script Path `ci/jenkins/ai-draft-check.Jenkinsfile`** -> Save.
3. **Build Now** once (runs the safety-net check; "nothing to check" until the agent has pushed a draft).

**What each result means** – every line of the build title / summary / Slack ends with `=> <colour> – <next step>`:

| Result | Colour | Means | Who acts, next step |
|---|---|---|---|
| READY | GREEN | the draft works: spec accepted, validator PASS, every case tested, no flaky test | **QA** opens the line's `review:` link (GitHub compare page), then approves with the commands in the Slack message (14a) |
| SUPERSEDED | GREEN | QA already committed files for this PR | nobody; the draft branch can be deleted |
| (nothing to check) | GREEN | no new AI drafts | nobody |
| GAPS | YELLOW | the draft works but something has no test: a spec line, a changed part of the chart or a case (named on the line), or the cases could not be checked | **QA** adds the missing tests while reviewing |
| CONFLICT | YELLOW | the PR conflicts with main | the **developer** updates the PR; then `DRAFT_PR=<N>` again |
| BROKEN | RED | the draft's spec or a test is wrong (spec rejected / validator rejects a test / a test is flaky or always red / a question case left out / an unknown case ID) | **QA** corrects it on their own computer while approving (14a), or gets a new draft: delete the branch, then Helm-PR-watch with `AGENT_REFIRE=<N>` (deleting alone is not enough). Never add a commit to the draft branch: the check then rejects the whole draft |
| REJECTED | RED | the draft broke the safety rules (changed other files, marked itself reviewed, not built on helm-automation) | **do not use it**; for a new draft delete branch `claude/ai-tests-pr-<N>`, then Helm-PR-watch with `AGENT_REFIRE=<N>` |
| ERROR | RED | could not check (fetch, tool or network problem) – nothing proven | re-run with `DRAFT_PR=<N>`; the 18:00 check also retries |

A `WARNING: PR #5 moved on since the draft …` on a line means the developer pushed after the draft was written: the
draft may miss the newest change. These lines are in the log and `summary.txt`; Slack says the same in the plain words of the page
(result, what to do now, links to page and build). Slack (credential `slack-integration-token`) gets the
result of every checked draft (READY / GAPS: as the approval message, 14a), never an empty run. Archived: `ci-results/ai-draft-check/` (`summary.txt`, per PR `guard.log`, `chart-branch.log`,
`spec.log`, `validate.log`, `validate/`, `cases/`, `flaky/`; the scores: 14b).

**Page "AI Test Review"** (`ci/scripts/draft-page.sh`): one page per draft, `ci-results/ai-draft-check/pr-<N>/review.html`, linked in
the result message and in every approval message. For everyone, also without knowing the pipeline: can we trust these tests, what is
missing, who does what now; tabs Overview, New tests, Missing tests, AI's notes, Approval. It only shows what the check recorded. When
the verdict READY and the results do not fit together, the page says so instead of "ready" (log: `ended with 3`). A problem with the
page never changes the colour, the messages or the approval.

### 14a. Approval of the AI tests (no pull request in our fork)
```
draft READY / GAPS ─► Slack 1 ─ 30 min ─► Slack 2 ─ 30 min ─► Slack 3 ─ 30 min ─► build ends, title NOT_APPROVED_TIMEOUT
                          └── a person pushes the reviewed tests ─► Helm-automation starts (existing + approved tests)
```
**Approve = push the reviewed files to `helm-automation` of our fork** (`avivek-uptycs/kspm-helm-charts`): the spec and
every test file, each test with `# REVIEWED <date> <who>`, no `REVIEW BEFORE COMMITTING` left. The Slack message holds
the commands (put your name in line 1; write access to the fork needed). Slack cannot answer Jenkins: a reply or an
emoji approves nothing. To add or correct tests: edit the files
between the commands, before `git add` (the page shows the 4 steps). One approval per PR, by anyone with write access; later changes of the
PR or of the approved tests run again without a new approval. Pushed but not marked: the next reminder says what is missing. BROKEN / REJECTED / CONFLICT
drafts never ask for approval. Nobody approving is not a fault: a READY draft's build stays green.

| Situation | What happens |
|---|---|
| Approved within 90 minutes | Helm-automation starts within ~2 minutes |
| Approved later | the next Helm-PR-watch run (weekdays 09:00 IST or Build Now, stage **Approved tests**) starts it + one Slack line; or a person runs Helm-automation with `CHART_BRANCH=pr/<N>` at once |
| Already run (automatic or by hand) | not started again automatically; a person can always run it again by hand |
| Approved tests edited, or a new PR commit | counts as new: runs again |
| Helm-automation run stopped (aborted) | does not count: the next watcher run starts it |
| PR closed | never started automatically; a person decides |

Memory shared by the three jobs: `$JENKINS_HOME/helm-watch-state/approved-runs.txt` and `ai-drafts-checked.txt` – so
`RUN_NODE` (Helm-AI-draft-check) and `WATCH_NODE` (Helm-PR-watch) must stay the same node; Helm-automation on another
node runs as usual but is not remembered (a log line says so).

**First time after this change:** run **Helm-AI-draft-check once by hand** (Build Now) before the next watcher run:
Jenkins learns the new parameter `WAIT_FOR_DRAFT` only from a run, and drops it until then. The credential
`slack-integration-token` must exist and the bot Jenkins-AI must be a member of #helm-automation-results, or no approval message is sent (the build title then says `NOT sent to Slack`).

### 14b. Score and lessons (the drafts should get better)
```
draft checked ─► score saved ─► a person approves ─► stage "Learn": draft compared with the approved tests
                                                             └─► suggested lessons ─► YOU choose ─► ci/ai/lessons.md ─► read by the next draft
```
For information only: nothing here changes a result, the build's colour, the approval or the start of the tests.

| Where | What you find |
|---|---|
| Build title | `cases 14 of 15` after a check · `PR #66 compared with QA: 2 lesson(s) suggested` after an approval |
| Artifact `ai-draft-check/scores.txt` | all scored drafts: cases covered, breaks caught, tests accepted / rejected (and why) / duplicate / flaky |
| Artifact `draft-learn/pr-<N>/compare-report.txt` | every test: KEPT, CHANGED (what), DELETED, ADDED by QA (what the draft missed) |
| Artifact `draft-learn/pr-<N>/lessons.txt` | suggested lessons, ready to copy |

**What to do with the suggestions:** copy only the `- PR #<N>: ...` lines that help **every** future PR (without the word
`SUGGEST`) to the end of `ci/ai/lessons.md`, commit, push to `helm-automation`. Claude reads the list from there, so a
lesson counts only after the push. At most 20 lessons, each names its PR, none twice: `ci/scripts/lessons.sh check`
(Helm-selftest checks it on every push). `KNOWN ... seen again`: if that
draft was written after the lesson was added, the lesson does not help: make it a check in code.

| Message | Means |
|---|---|
| `no scores yet: nothing to learn` | no draft got a score so far |
| `NO SCORE PR #N: CONFLICT ...` (also ERROR, SUPERSEDED) | the result says nothing about the draft, so it is not counted |
| `NOT APPROVED YET PR #N` | nobody approved, or a file still says `REVIEW BEFORE COMMITTING`; looked at again by every run (weekdays ~18:00 IST) |
| `already compared` | done before; done again only when the approved tests are edited |
| title `score NOT saved` / `comparison with QA NOT made` / `score / lessons: could not run` | see the log; the comparison is tried again by the next run, a score by checking the draft again (`DRAFT_PR=<N>`) |

Memory (same folder as above, `$JENKINS_HOME/helm-watch-state`): `ai-draft-scores.jsonl`, `ai-drafts/` (a copy of each
scored draft's tests: its branch may be deleted), `ai-learned.txt`. Nothing to set up; deleting them only loses the history.

## 15. Upgrade matrix from released versions (review item H4)
E3 (section 9) only upgrades what the QA cluster happens to run. Customers run **released** versions, and an upgrade
from an older release can break even when every other check is green (a renamed object, an immutable field, a removed
key). `ci/scripts/upgrade-matrix.sh` checks exactly that, on **throwaway kind clusters on the agent, never the QA
cluster**.

**What it does.** From the published Helm repo (`https://uptycslabs.github.io/kspm-helm-charts/index.yaml` – what
customers install) it takes, per chart, the newest release of each of the **3 newest minor lines** (today k8sosquery
1.5.0 1.4.4 1.3.13, kubequery 1.3.5 1.2.9 1.1.6; pre-releases are not used). Each package is downloaded once into
`.cache/upgrade-matrix/` and its sha256 checked against the index every run. Line *i* of both charts shares cluster
*i* (`helm-um-<run>-<i>`, Kubernetes 1.30, Helm 4, one at a time). Per chart: install the released version (fake
values) → healthy → `helm upgrade --reset-then-reuse-values` to this build's charts (what a customer does) → upgraded
to the new version → healthy → nothing of the old release left behind → CRDs up to date → `helm rollback` to the
released version → healthy. Images are checked against `ci/cluster/image-allowlist.yaml` first (C1b).

**Where it runs.**
- **Helm-automation**: tick `UPGRADE_MATRIX` (default off); stage **Upgrade Tests** after Install Tests. Fork /
  unproven code is refused (C1, `origin-gate.sh upgrade-matrix`) – the report says INCOMPLETE with the reason.
- **Helm-regression**: every night on tonight's main (section 12), on by default.

Nothing to set up beyond Docker on the agent (kind is downloaded like for Fresh install). Time ~15–25 min (3 clusters);
limit 120 min. **Abort** is safe: the `finally` step removes this build's `helm-um-b<build>-` / `helm-um-n<build>-`
containers with their volumes; an agent that died is covered by the sweep of the next build (section 8).

**Result:** `ci-results/upgrade-matrix.txt` (one line per check, JUnit class `upgrade.<chart>-<released version>`) and
`junit-upgrade-matrix.xml`. The report reads the text file, not the JUnit: a check that could not run is a *skipped*
JUnit case, and must show as INCOMPLETE, never as passed.

| Case / message | Meaning | What to do |
|---|---|---|
| `setup \| preflight: Docker, tool image, kind` FAIL | the run could not start (no Docker, tool image, kind download / sha256) – no cluster made | as `preflight` in section 8c |
| `setup \| released versions from the Helm repo` INCOMPLETE | index.yaml could not be downloaded / read | network of the agent; rerun |
| `setup \| run finished` FAIL "aborted" | the run was stopped (abort, timeout) – results are incomplete | rerun |
| `install <ver>` INCOMPLETE "does not install ... (not this build's fault)" | the OLD release does not install on this kind (e.g. an old chart vs Kubernetes 1.30) | read the case text; if a release can never install here, tell the chart owners |
| `install <ver>` INCOMPLETE "download" / "sha256" | package download failed, or the file does not match the index's digest | rerun; a digest mismatch that stays = the release asset changed – find out why, never ignore it |
| `install <ver>` INCOMPLETE "gave an EMPTY file" | the server answered with nothing (GitHub release downloads are a redirect – followed since Jenkins #69) | rerun; if it stays, open the URL from the message in a browser |
| `install <ver>` INCOMPLETE "the kind cluster could not be made" | agent problem (disk, memory, privileged containers) | as `cluster created` in section 8c |
| `install <ver>` / `upgrade to this build` INCOMPLETE "image check: ..." | an image of the released / this build's chart is not in the allow-list (C1b) – nothing installed | as in section 8c |
| `healthy before upgrade` INCOMPLETE | the released version is not healthy on kind before anything of ours runs (not this build's fault) | case lists the pods |
| `upgrade to this build (<ver>)` FAIL | **the upgrade from a released version breaks** – helm's error is in the case (immutable field, ...) | chart problem: do not merge; repro below |
| `known bug #12: ComplianceRule field-manager conflict` WARNING (skipped) | kubequery applies the rules itself, so helm's upgrade conflicts; upgrade and rollback retried with `--force-conflicts`, as E3 | nothing, while bug #12 exists |
| `upgraded to <ver>` FAIL | helm reports success but the release is not at this build's version | chart / helm problem |
| `healthy after upgrade` FAIL | pods not Running+ready after the upgrade, or not still so `UM_SETTLE` s later | chart problem; case lists the pods |
| `nothing left from <ver>` FAIL | objects of the old release still exist after the upgrade (not marked `helm.sh/resource-policy: keep`) – listed | chart problem: a customer keeps stale objects |
| `CRDs up to date` WARNING (skipped) | `crds/` of this build differ from the cluster's – helm never updates CRDs on upgrade, so customers keep the old ones | not a failure; tell the chart owners if the new CRD is needed |
| `CRDs up to date` INCOMPLETE | `kubectl diff` itself did not run | rerun; read the case text |
| `rollback to <ver>` / `healthy after rollback` FAIL | the customer's way back does not work (rollback is done also after a failed upgrade) | chart problem: do not merge |

Repro on a laptop (Docker needed, from the repo root; `KIND_KEEP=1` keeps the clusters to look at, `UM_LINES=1` only
the newest line):
```bash
UM_LINES=1 KIND_KEEP=1 ci/scripts/upgrade-matrix.sh
docker rm -f -v $(docker ps -aq --filter name=^helm-um-)    # afterwards: remove the kept clusters
```


### Cluster features (customer options)

Helm-automation, tick `CLUSTER_FEATURES` (default off): the stage **Feature Tests** runs `ci/scripts/cluster-features.sh`
on this agent, with three temporary kind clusters one after another (about 30-45 min). It never touches the QA cluster.

| Word in `ci-results/cluster-features.txt` | Meaning | Build |
|---|---|---|
| PASS | the option works on a real cluster | green |
| FAIL | the option does not do what it promises | red |
| OPEN | the chart does something customers may not expect; question for the chart owners (DECISIONS "Cluster feature tests") | not changed |
| SKIP | not possible on this machine (cgroup v1: osquery pods cannot be replaced) | not changed |
| INCOMPLETE | could not be checked, or an image is not in the allow-list | yellow |

By hand, on a machine with Docker: `CF_GROUPS=options ci/scripts/cluster-features.sh` (groups `namespace options failures`).
