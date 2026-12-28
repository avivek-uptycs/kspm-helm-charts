# Helm Chart Automation Framework – Technical Guide

- **Repository:** `kspm-helm-charts`, branch `helm-automation` (fork `avivek-uptycs/kspm-helm-charts`), commit `5bd1fe9`
- **Charts covered:** `k8sosquery` 1.5.0 and `kubequery` 1.3.5
- **Date:** 2026-12-19
- **Status legend:** ✅ implemented and run for real · 🟡 implemented, partly proven / not live · ⏳ planned / pending · ❌ not implemented

> How this document was made: every statement was checked against the files in the repository (`Jenkinsfile`,
> `ci/jenkins/*.Jenkinsfile`, `ci/scripts/*.sh`, `ci/scripts/lib/*`, `ci/scripts/tests/*`, `ci/*.md`, YAML configs).
> Real execution evidence is quoted only where it is recorded in `ci/DECISIONS.md`, `ci/PR_AUTOMATION_PLAN.md` or the
> Jenkins build results the team reported (build numbers and commits are given). Jenkins console logs themselves are
> not stored in the repository.

---

## Contents

1. Purpose
2. Architecture and project structure
3. What is implemented (status of every part)
4. End-to-end execution flow (all pipelines)
5. Test cases
6. Conditions, version gates, flags and decision logic
7. CI/CD: Jenkins, GitHub Actions, PR and post-merge runs
8. QA cluster integration
9. Regression detection (new vs existing failures)
10. Reporting: PASS / PASS WITH LIMITATIONS / INCOMPLETE / FAIL
11. Dependencies, versions, permissions, configuration
12. Limitations, hardcoded values, missing validations, unused code
13. Debugging guide (commands)
14. Pending work and future improvements (prioritised)
15. Glossary

---

## 1. Purpose

### 1.1 The problem
The two Uptycs Helm charts are installed by customers on many kinds of clusters (plain Kubernetes, GKE, GKE
Autopilot, EKS with IRSA, AKS, OpenShift, with/without Uptycs Protect, with node groups …). Before this work:

- Chart changes were checked only by `ct lint` in GitHub Actions (`.github/workflows/lint-charts*.yml`) – it checks
  YAML and chart structure, not what the chart **produces** or whether it **installs and runs**.
- There were no unit tests, no saved "expected output", no schema checks against Kubernetes versions, and no cluster
  install / upgrade tests.
- Nobody could say which PR introduced a bug, and old bugs could come back unnoticed.
- QA tested PRs by hand, without a record of what was covered.

### 1.2 What the framework does
1. **Fast offline checks for every build** – lint, unit tests, output snapshots, Kubernetes schema validation, a
   feature catalog, coverage and mutation measurement (`ci/scripts/pr-checks.sh`).
2. **Tests a developer's branch or a PR with OUR tests** before it is merged (`CHART_BRANCH`,
   `ci/scripts/use-chart-branch.sh`).
3. **Requires every chart change to be described and proven**: a spec per PR (`ci/specs/pr-<N>.yaml`), generated +
   reviewed tests (`ci/generated/pr-<N>/`), a validator that proves each new test really tests the change
   (`ci/scripts/validate-tests.sh`), and cluster scenarios on throwaway clusters (`ci/scripts/cluster-scenarios.sh`).
4. **Real cluster tests**: fresh installs on throwaway `kind` clusters (`ci/scripts/fresh-install.sh`), upgrades from
   the released versions on kind (`ci/scripts/upgrade-matrix.sh`), and in-place
   upgrade + rollback on the shared QA cluster under a lock (`ci/scripts/cluster-run.sh`, `cluster-upgrade.sh`).
5. **Automation around PRs**: a watcher starts a build for every new PR commit (`Helm-PR-watch`), merged PRs get their
   tests moved into the suite by a bot (`Helm-add-to-suite`), a regression run every night tests the latest main and names the PR
   that broke it (`Helm-regression`).
6. **One honest result per build** (`ci/scripts/pr-report.sh`) – never a false PASS – and Slack messages.

### 1.3 Design principles (from `ci/DECISIONS.md` and the plan)
- **Jenkins only** for automation (DECISIONS #2). Everything runs in one pinned **CI tool image** so laptop and Jenkins
  give the same result (DECISIONS #7, #8).
- **Never a false PASS**: missing evidence = INCOMPLETE, not "nothing wrong".
- **Known bugs are skipped tests that turn red when fixed** – the bug list is executable.
- **PR code never runs where secrets exist** (plan section 7): tokens/webhooks are used only in steps after all
  PR-code steps.
- **Every script has its own self-test and a "breaks" suite** that plants bugs in the script and proves the tests
  catch them.

---

## 2. Architecture and project structure

### 2.1 High-level picture

```
uptycslabs/kspm-helm-charts  (read-only, public)
  ├─ main                      charts written by developers
  └─ refs/pull/<N>/head        every PR (open, closed, merged)

avivek-uptycs/kspm-helm-charts  (our fork)
  ├─ helm-automation           ALL automation, tests, specs, catalog
  ├─ auto-tests/pr-<N>         bot branches of Helm-add-to-suite
  └─ claude/ai-tests-pr-<N>    AI draft branches (planned, piece 7)

Jenkins folder kspm-qa-automation – every job checks out helm-automation from the fork:

  Helm-PR-watch  (cron every 10 min)
     ├─ new PR commit ──► Helm-automation  CHART_BRANCH=pr/N  ──► report + Slack
     └─ merged PR    ──► Helm-add-to-suite (Stage A: dry run)
                          └─ Stage B (pending): fork PR / auto-merge
  Helm-regression   (cron ~00:00 IST)
     └─ latest main + our suite, bisect, upgrades, temporary clusters ──► GREEN / YELLOW / RED + Slack
  Helm-automation (manual or from the watcher)
     └─ offline checks ──► optional kind / QA-cluster stages ──► report

Where things run:  offline checks  ─ in the tool image (docker)
                   kind clusters   ─ on the Jenkins agent
                   QA cluster      ─ through a kubeconfig credential
Planned (not live): a scheduled Claude cloud agent drafts spec + tests
                    for new PRs as draft PRs into helm-automation
```

### 2.2 Directory map (important files only)

| Path | Responsibility |
|---|---|
| `Jenkinsfile` | Main pipeline **Helm-automation**: all stages, parameters, report, Slack |
| `ci/jenkins/pr-watch.Jenkinsfile` | Job **Helm-PR-watch**: cron `H/10 * * * *`, starts PR builds and merged-PR runs |
| `ci/jenkins/add-to-suite.Jenkinsfile` | Job **Helm-add-to-suite**: merged PR → tests into the suite (prepare/check/publish) |
| `ci/jenkins/regression.Jenkinsfile` | Job **Helm-regression**: cron `H 0 * * *` IST, latest main + bisect, upgrade matrix, cluster tests |
| `ci/tool-image/Dockerfile`, `versions.sh` | The CI tool image `bparekhuptycs/kspm:helm-ci-tools-1.1` (all tool versions pinned) |
| `ci/scripts/pr-checks.sh` | The offline check stages: `spec generate lint unit snapshots schemas catalog coverage mutation` |
| `ci/scripts/use-chart-branch.sh` | Puts a branch / PR's chart code into the workspace (merged with latest main, in memory) |
| `ci/scripts/check-snapshots.sh`, `render-profiles.sh` | Render every values profile and compare with saved snapshots |
| `ci/scripts/validate-schemas.sh` | kubeconform strict schema validation for each Kubernetes version |
| `ci/scripts/check-catalog.sh` | Feature catalog `ci/features/catalog.yaml` correct and complete |
| `ci/scripts/check-spec.sh` | PR spec `ci/specs/pr-<N>.yaml` complete and correct |
| `ci/scripts/generate-tests.sh` | Rule-based test generator (spec → draft helm-unittest tests) |
| `ci/scripts/check-coverage.sh` + `lib/coverage-*.sh`, `lib/*.awk` | Values-key, branch and mutation coverage |
| `ci/scripts/analyze-pr.sh` | Rule-based PR analyzer (charts, keys, feature) – JSON |
| `ci/scripts/validate-tests.sh` + `lib/test-meaning*.jq`, `lib/mutate.awk` | Proves each new test is real (8 checks) |
| `ci/scripts/cluster-scenarios.sh` + `lib/scenario.sh`, `lib/kind.sh` | Cluster scenarios as data on kind (main vs PR) |
| `ci/scripts/pr-prove.sh` | Jenkins wrapper for validator + scenarios |
| `ci/scripts/pr-report.sh` | One result per build + its Slack message (slack.json) |
| `ci/scripts/slack-text.sh` | Message text for `sendSlack()` in `Jenkinsfile` and the `ci/jenkins/` pipelines (Slack plugin, bot Jenkins-AI) |
| `ci/scripts/fresh-install.sh`, `sweep-kind.sh` | Fresh install tests on kind; cleanup of leftover kind clusters |
| `ci/scripts/upgrade-matrix.sh` | H4: upgrade from released versions (3 newest minor lines) to this build / tonight's main on kind, with rollback |
| `ci/scripts/cluster-lock.sh`, `cluster-run.sh`, `cluster-check.sh`, `cluster-upgrade.sh` | QA cluster: lock, smoke check, upgrade + rollback |
| `ci/cluster/access.yaml`, `make-kubeconfig.sh`, `image-allowlist.yaml` | QA cluster account; images allowed on a real cluster (scenarios, Fresh install, QA upgrade – `ci/scripts/image-gate.sh`) |
| `ci/scripts/pr-watch.sh`, `merge-watch.sh`, `watch-state.sh` | Watchers (which PR commits / merges need a run); their memory kept in `$JENKINS_HOME/helm-watch-state/` (H2) |
| `ci/scripts/add-to-suite.sh` | Piece 9: prepare / check / publish the bot branch |
| `ci/scripts/regression.sh` | Phase F: regression run + first-parent bisect |
| `ci/scripts/benchmark.sh`, `ci/benchmark/` | Piece 3: answer key of 53 old PRs + 13 known bugs, scores analyzer/generator |
| `ci/scripts/ai-draft-plan.sh`, `ai-draft-guard.sh`, `ci/ai/` | Piece 7 via cloud agent (built, not live) |
| `ci/scripts/lib/junit.sh` | JUnit XML writer used by every check (Jenkins "Test Result" page) |
| `ci/values-profiles/profiles.yaml` + values files | 15 customer setups (8 k8sosquery, 7 kubequery) |
| `charts/<chart>/tests/*_test.yaml`, `tests/snapshots/*.yaml` | 49 unit-test files, 458 test cases; 15 profile snapshots |
| `ci/features/catalog.yaml` | 52 features + 4 not-features: which PR added what, which tests cover it |
| `ci/specs/` (53 specs), `ci/generated/`, `ci/cluster-cases/` (PR 61, 62) | Per-PR specs, reviewed generated tests, scenarios |
| `ci/coverage/exceptions.yaml` | 83 allowed coverage gaps (24 branches, 59 mutations), each with category + reason |
| `ci/schemas/known-failures.yaml` | Known schema failures (bug #9, OpenShift SCC) with `review_by` date |
| `ci/DECISIONS.md` | Every decision, bug table (#1–#16), and real-run evidence |
| `ci/JENKINS_SETUP.md` | How to create every Jenkins job / credential |
| `ci/PR_AUTOMATION_PLAN.md` | The PR automation plan, pieces 1–10, status table |
| `ci/scripts/tests/` | 29 self-test files + 19 breaks files + fakes (kubectl, kind, docker, cluster) |

### 2.3 How components connect (data flow inside one Helm-automation build)

```
use-chart-branch.sh ─► charts/ replaced, refs/chart-under-test/main,
                       ci-results/chart-under-test.txt (origin: upstream|fork)
       │
pr-checks.sh <stage> ─► ci-results/<stage>.log  (last line "STAGE x: PASSED|FAILED|INCOMPLETE")
                       ci-results/junit-<stage>*.xml
       │
pr-prove.sh validate ─► validate-tests.sh ─► ci-results/validate/report.json
pr-prove.sh scenarios ─► cluster-scenarios.sh ─► ci-results/cluster-scenarios.txt + junit
fresh-install.sh ─► junit-fresh-install.xml
upgrade-matrix.sh ─► upgrade-matrix.txt + junit-upgrade-matrix.xml
cluster-run.sh   ─► junit-cluster-*.xml + ci-results/cluster/
       │
pr-report.sh (reads ALL of the above) ─► report.txt / report.json / report-result.txt / slack.json
test-report.sh (junit-*.xml + validate/report.json) ─► test-cases.txt / .html + .css / .json + link line in slack.json
sendSlack() (Jenkins' Slack plugin, bot Jenkins-AI) ─► Slack
```

---

## 3. What is implemented (status of every part)

| Part | What | Status | Evidence |
|---|---|---|---|
| A/B Steps 1–5 | Tool image, profiles, unit tests, snapshots, schema validation | ✅ | Every Jenkins build since 2026-11-27 (first real green run) |
| C1–C4 | PR pipeline, developer branches, JUnit reports | ✅ | Jenkins builds; e.g. 2fe560a SUCCESS (unit 442 pass + 16 known-bug skips) |
| D1 | Feature catalog | ✅ | 52 features, checked every build |
| D3 / D4 | Spec format + check, rule-based generator | ✅ | 53 specs; generator tests |
| D5 / D5b | Backfill of merged PRs; key/branch/mutation coverage | ✅ | keys + branches 100% (with exceptions) on 2fe560a |
| D6 | Chart change without spec = INCOMPLETE | ✅ | Jenkins #61 on `pr/66`: UNSTABLE, RESULT INCOMPLETE |
| E1 | QA cluster lock + read-only smoke check | ✅ | Jenkins build #34 (CLUSTER_TESTS on) SUCCESS, lock released |
| E2 | Fresh install on kind (Helm 3 + 4) | ✅ | Jenkins #36, #40, #44, #56 |
| E3 | Upgrade + always rollback on the QA cluster | ✅ | Jenkins #38 SUCCESS (bug #12 reported as known-bug skip) |
| E4 | Protect / webhooks / Gatekeeper on kind | ✅ | Jenkins #40 |
| E5 | Sweeper for leftover kind clusters | ✅ | Jenkins (fd7cb10) "nothing to sweep" |
| H4 | Upgrade matrix from released versions on kind (PR build checkbox + nightly) | 🟡 built, tests green; not yet run on real kind | DECISIONS "H4" |
| Step 15 | Behaviour tests on nodes, node groups, update strategies | ✅ (some cases skipped on cgroup v1 agent) | Jenkins #56 GREEN: 56 cases = 42 pass + 14 skip |
| Piece 1 | `CHART_BRANCH=pr/<N>` | ✅ | Real PRs #66, #64 fetched |
| Piece 2 | Helm-PR-watch | ✅ live | First run started builds for PR #66, #63 |
| Piece 3 | Benchmark (53 PRs, 13 bugs) | ✅ (tool) | `ci/benchmark/results/2026-12-17-*` |
| Piece 4 | Analyzer | ✅ (tool) | Benchmarked; used by the AI instructions |
| Piece 5 | Validator | ✅ | Real smoke on PR 61; runs in Validate stage |
| Piece 6 | Cluster scenarios as data | ✅ | Real kind runs PR 61 + 62 PROVED |
| Piece 7 | AI planner / test writer | 🟡 repo side built (`ci/ai/`, `ai-draft-*`), **not live**: API route paused (no credits); cloud scheduled task not created (needs the user's own Claude account) | Real dry run of `ai-draft-plan.sh`: would draft PR #63, then #66 |
| Piece 8 / 8b | Report + Slack; Validate & Cluster scenarios stages | ✅ | Jenkins #61 |
| Piece 9 | Add to suite | 🟡 Stage A live (dry runs only); Stage B (publish) pending | E2E on fork branches 2026-12-19: PR #1 auto-merged, PR #2 left for QA |
| Piece 10 | Go-live check (1–2 weeks on live PRs) | ⏳ | Needs piece 7 |
| Phase F | Regression + bisect | ✅ live | Helm-regression first build GREEN (6/6 on main bb0a745) |
| GitHub Actions retirement | DECISIONS #2 says retire the old workflows | ❌ not done | `.github/workflows/` still present |
| Self-tests in CI | Run `ci/scripts/tests/*` automatically | ❌ not connected | Run by hand only (see 5.3) |

---

## 4. End-to-end execution flow (all pipelines)

### 4.1 Pipeline 1 – Helm-automation (`Jenkinsfile`)
**Trigger:** manual "Build with Parameters", or started by Helm-PR-watch with `CHART_BRANCH=pr/<N>`, `PR_SHA=<sha>`.
No cron. Options: `timeout(5 h)`, keep 50 builds. Concurrent builds are allowed (separate workspaces).

**Parameters** (`Jenkinsfile` lines 44–74):

| Parameter | Default | Meaning |
|---|---|---|
| `CHART_BRANCH` | empty | branch or `pr/<N>` to test; empty = test the suite's own charts (main as merged into helm-automation) |
| `CHART_REPO` | uptycslabs URL | where `CHART_BRANCH` lives |
| `PR_SHA` | empty | set by the watcher; run stops as NOT_BUILT if the PR moved on (exit 4) |
| `SPEC_FILE` | empty | `ci/specs/pr-<N>.yaml` – enables Spec / Generate / Validate; empty + `CHART_BRANCH=pr/<N>` = the committed `ci/specs/pr-<N>.yaml` if it exists |
| `K8S_VERSIONS` | `1.29.0 1.33.0` | schema validation versions |
| `TOOL_IMAGE` | `bparekhuptycs/kspm:helm-ci-tools-1.1` | tool image |
| `MUTATION` | `changed` | `changed` / `full` / `off` |
| `COVERAGE_GATE` | true | coverage gaps fail the build |
| `FRESH_INSTALL_TESTS` | false | kind fresh install stage; `FRESH_K8S` `1.30` or `1.29 1.30 1.33` |
| `CLUSTER_TESTS` / `UPGRADE_TESTS` | false / false | QA cluster check / upgrade+rollback |
| `CLUSTER_SCENARIOS` | true | scenarios stage when `CHART_BRANCH` is set |
| `SLACK_NOTIFY` | true | Slack message |

**Stages in order:**

| # | Stage | Runs when | What it does | Fails as |
|---|---|---|---|---|
| 1 | Tool image | always | `docker pull $TOOL_IMAGE`, `git clean -ffdxq -e .cache/`, `sweep-kind.sh` | red |
| 2 | Chart branch | `CHART_BRANCH` set | `use-chart-branch.sh $CHART_REPO $CHART_BRANCH`: fetch, merge-tree with main, replace `charts/<c>` except `tests/`, `.helmignore`; origin upstream/fork | conflict red; superseded → NOT_BUILT |
| 3 | Spec | `SPEC_FILE` or `CHART_BRANCH` | `check-spec.sh`; chart change + no spec → INCOMPLETE (yellow) | red / yellow |
| 4 | Generate | `SPEC_FILE` | draft tests to `ci-results/generated/` + `NEEDS_REVIEW` (yellow) when not committed yet | yellow |
| 5 | Lint | always | `helm lint --strict` per chart × base values file | red |
| 6 | Unit Tests | always | `helm unittest` all charts (+ committed generated tests of the spec's PR) | red |
| 7 | Snapshots | always | profile output vs saved snapshot | red on helm-automation, **yellow** with `CHART_BRANCH` (intended change) |
| 8 | Schemas | always | kubeconform strict per profile × K8s version (known failures skipped) | red |
| 9 | Feature Catalog | always | catalog shape, tests exist, every merged PR on uptycslabs main catalogued | red; **yellow** with `CHART_BRANCH` (our job, not the PR's) |
| 10 | Coverage | always | keys + branches; gate on by default | red |
| 11 | Test Quality | always | `changed`: only lines the branch changed; no branch → "nothing to measure" | red only on measurement error (report-only) |
| 12 | Validate | `CHART_BRANCH` | `pr-prove.sh validate` → `validate-tests.sh` | red / yellow |
| 13 | PR Tests | `CHART_BRANCH` and `CLUSTER_SCENARIOS` | `pr-prove.sh scenarios` on kind (upstream code only) | red / yellow |
| 14 | Install Tests | `FRESH_INSTALL_TESTS` | `fresh-install.sh` on the agent | red |
| 15 | Cluster | `CLUSTER_TESTS` or `UPGRADE_TESTS` | `cluster-run.sh check [upgrade]`; upgrade skipped if build already red | red |
| post | Report | always | `pr-report.sh` → one RESULT in the build title; `test-report.sh` → test case list; archive; JUnit; Slack | can only make the build worse (list broken = yellow) |

Every check stage is the same call (`prCheck()` in the Jenkinsfile):
```groovy
docker run --rm ... "$TOOL_IMAGE" ci/scripts/pr-checks.sh <stage>
// exit 0 = green, 3 = UNSTABLE (spec INCOMPLETE / snapshots changed on a branch / catalog on a branch), else FAILURE
```

### 4.2 Pipeline 2 – Helm-PR-watch (`ci/jenkins/pr-watch.Jenkinsfile`)
**Trigger:** weekdays 09:00 IST (`TZ=Asia/Kolkata`, `0 9 * * 1-5`) or Build Now. Parameters: `DRY_RUN` (false), `TARGET_JOB` (Helm-automation), `MAX_START` (5),
`WATCH_NODE` (built-in), `WATCH_MERGES` (true), `ADD_JOB` (Helm-add-to-suite).

1. `pr-watch.sh plan` – 1 GitHub API call (no login): open PRs into uptycslabs main; for each **newest** commit not
   started before and changing chart files → `START pr/<N> <sha> …`. Older commits are never started. Commits that
   change only `tests/`, `.helmignore`, `*.md` are remembered as `nochart`.
2. For each START: `build job: 'Helm-automation', wait: false, parameters: [CHART_BRANCH=pr/N, PR_SHA=sha]`, then
   `pr-watch.sh mark <N> <sha>` (state is written only after the start succeeded → no lost and no double runs).
3. If `WATCH_MERGES`: `merge-watch.sh plan` lists merged PRs not handled yet (no state file = memory rebuilt
   from the catalog: listed merges baseline, unlisted ones started – H2; real first run remembered 45 PRs) → `build job: 'Helm-add-to-suite'` with `PUBLISH` = `PUBLISH_MERGES` (**off by default = practice runs**) → `merge-watch.sh mark`.
4. **Approved tests:** AI tests approved (pushed to helm-automation) after the draft check stopped waiting →
   `approved-tests.sh due` → Helm-automation once per PR commit + approved files, one Slack line (JENKINS_SETUP 14a).
State: `.cache/pr-watch/state`, `.cache/merge-watch/state` in the job workspace.

### 4.3 Pipeline 3 – Helm-add-to-suite (`ci/jenkins/add-to-suite.Jenkinsfile`, `ci/scripts/add-to-suite.sh`)
**Trigger:** Helm-PR-watch (merged PR), or by hand. Parameters: `PR_NUMBER`, `MERGE_SHA`, `PUBLISH` (false),
`FORK_SLUG`, `UPSTREAM_REPO`, `MAIN_BRANCH` (main), `BASE_BRANCH` (helm-automation or `e2e-<name>` only).

| Step | Token? | What |
|---|---|---|
| `prepare <N> <sha>` | no | worktree: merge main@merge-commit into helm-automation; update snapshots; MOVE `ci/generated/pr-N/<chart>_test.yaml` → `charts/<chart>/tests/pr<N>_<feature>_test.yaml`; add to catalog (or DRAFT entry); manifest; one bot commit; `qa-reasons.txt` |
| `check <N>` | no | no-weakening check of the bot commit + `pr-checks.sh` lint unit snapshots schemas catalog coverage → decision `automerge / needs-qa / blocked / nothing / conflict` |
| `publish <N>` | **yes** (`helm-bot-github-token`, env `GH_TOKEN` only) | push `auto-tests/pr-<N>` to the fork, open/update fork PR into helm-automation; `automerge` → fast-forward helm-automation (no force) |

Automerge only if every added test carries `# REVIEWED <date> <who>` (no `REVIEW BEFORE COMMITTING`), the feature
already exists in the catalog, and all checks are green. Proven end-to-end on throwaway fork branches (fork PR #1
merged by the bot; PR #2 `[needs QA]` left open).

### 4.4 Pipeline 4 – Helm-regression (`ci/jenkins/regression.Jenkinsfile`, `ci/scripts/regression.sh`)
**Trigger:** every night ~00:00 IST (`TZ=Asia/Kolkata`, `H 0 * * *`), `disableConcurrentBuilds`, timeout 8 h.

1. Fetch uptycslabs `main` into `refs/regression/main` (T). B = `merge-base(HEAD, T)` (the main our suite knows).
2. Worktree `.cache/regression/wt`: main's chart code at T + our tests; run `CHECKS` (lint unit snapshots schemas
   catalog coverage; coverage gate on; mutation off).
3. Each red check → INFRA / FLAKY / SUITE / BROKEN / BEHIND / INCOMPLETE (section 9).
4. BROKEN/BEHIND → first-parent binary search B..T, at most `MAX_PROBES` (10) runs; the culprit must be seen red and
   its parent green; PR number from the merge subject.
5. Output `ci-results/regression/{summary.txt,result.txt,result.json,slack.json}`; exit 0 GREEN (SUCCESS), 3 YELLOW
   (UNSTABLE), 1 RED (FAILURE). Slack: one plain message after every run (`regression-message.sh`), also when it could not finish,
   with a link to the page of every test case (`regression-page.sh` -> `test-report.sh`, `REPORT_KIND=regression`).
6. After the checks: upgrade matrix, then fresh install, customer options and the cluster cases of merged PRs, all on tonight's
   main on temporary kind clusters (`regression-clusters.sh`, `ci-results/regression/clusters/*.txt`).

### 4.5 Pipeline 5 (pending) – AI draft tests via scheduled Claude cloud agent (`ci/ai/`)
Not live. Designed flow: hourly on workdays → `ai-draft-plan.sh` (no AI; ≤1 PR per run; one draft per PR ever) → agent
follows `ci/ai/draft-tests.md` (analyzer, spec, generator, validator in the tool image) → `ai-draft-guard.sh` (only the
3 allowed files, all marked `REVIEW BEFORE COMMITTING`) → push `claude/ai-tests-pr-<N>` → draft PR into
helm-automation → QA reviews and marks `# REVIEWED`. Blocked on: creating the scheduled task under the user's own
Claude account.

### 4.6 The full life of a PR (end to end)

```
Developer opens PR #N on uptycslabs
  └─ next weekday 09:00 IST (or Build Now): Helm-PR-watch starts Helm-automation CHART_BRANCH=pr/N
       ├─ offline checks vs our suite (existing behaviour must not break)
       ├─ no spec yet → Spec INCOMPLETE → RESULT: INCOMPLETE (yellow), Slack
       └─ new commit pushed → older run stops (superseded), new run starts
QA (or, when live, the AI draft agent) writes ci/specs/pr-N.yaml + ci/generated/pr-N/*_test.yaml, reviews, commits
  └─ next run (new commit, or Build with CHART_BRANCH=pr/N) picks up ci/specs/pr-N.yaml automatically (L2 fix)
       └─ Validate: each new test passes on PR, fails on main, catches breaks; scenarios on kind
PR merged into uptycslabs main
  ├─ Helm-PR-watch → Helm-add-to-suite (dry run today): tests moved into charts/<c>/tests, catalog updated
  │    Stage B (pending): publish → fork PR / auto-merge into helm-automation
  └─ Helm-regression: latest main + suite; if red, names the PR (bisect)
```

---

## 5. Test cases

### 5.1 Chart tests (run in every Helm-automation build)

| Kind | Where | Count | Validates | Catches |
|---|---|---|---|---|
| Unit tests | `charts/k8sosquery/tests/*_test.yaml`, `charts/kubequery/tests/*_test.yaml` | 49 files, 458 cases (last full run: 442 pass + 16 known-bug skips) | rendered objects, fields, conditions per values | template logic bugs, wrong defaults, missing fields |
| Known-bug tests | e.g. `known_bugs_test.yaml`, `image_tags_test.yaml` | skipped with bug id | the bug still exists | **turn red when a bug is fixed** → update test + DECISIONS |
| Snapshots | `charts/<c>/tests/snapshots/<profile>.yaml` | 15 profiles | the whole output per customer setup | any unintended output change |
| Schemas | `validate-schemas.sh` | 15 profiles × 2 K8s versions = 30 | Kubernetes API accepts every object | misspelled fields, wrong types, removed APIs |
| Lint | `helm lint --strict` | per chart × base values | chart well-formed | template/YAML errors |
| Catalog | `check-catalog.sh` | 52 features | every merged PR catalogued; tests named exist | deleted/renamed tests, uncatalogued PRs |
| Coverage – keys | `check-coverage.sh keys` | every values key | a test sets every key to a non-default | untested settings |
| Coverage – branches | `check-coverage.sh branches` | every if/with/range side | both sides taken | untested code paths |
| Mutation | `check-coverage.sh mutations` | breaks per template line | a test fails for each break | tests that check nothing |

### 5.2 Cluster tests

| Test | Script | Cases | Proven in |
|---|---|---|---|
| QA smoke + baseline | `cluster-check.sh` | api, nodes, rights; per release deployed / helm3-view / rolled-out / pods | Jenkins #34 |
| Lock | `cluster-lock.sh` | Lease acquire/renew/heartbeat/release/broken/clear | real cluster 32 pass / 6 skip (2026-12-11) |
| Upgrade + rollback | `cluster-upgrade.sh` | baseline, server dry-run render, bug #12 probe, CRD diff, upgrade, after, rollback, back at baseline | Jenkins #38 |
| Fresh install | `fresh-install.sh` | install, pods, CRDs/rules, health, uninstall, bug #7; Protect + webhooks + bug #14; node behaviour + bugs #15/#16; node groups / RollingUpdate / OnDelete / disableDefault | Jenkins #56: 42 pass + 14 skip |
| Scenarios | `cluster-scenarios.sh` + `ci/cluster-cases/pr-61`, `pr-62` | PROVED / FAILS ON PR / PASSES ON MAIN … | real kind run PR 61 + 62 PROVED |

### 5.3 Self-tests of the framework (`ci/scripts/tests/`)
Every script has `<script>_test.sh` (behaviour, with fakes – no GitHub, no cluster) and most have `<script>_breaks.sh`
(copies the script, plants one bug at a time, runs the tests – every break must be **CAUGHT**). Counts (approximate,
by test-definition lines): ~1,100 tests in 29 files, ~830 planted breaks in 19 files. Largest: `fresh-install_test.sh`
139 tests / 195 breaks; `pr-report` 78 / 61; `add-to-suite` 62 / 62; `validate-tests` 56 / 60.

Fakes: `fake-kubectl.sh` (atomic API with resourceVersion conflicts), `fake-kind-cluster.sh`, `fake-cluster.sh`,
`fake-docker-sweep.sh`, `fake-scenario-cluster.sh`, `fake-upgrade.sh`; fixtures in `tests/fixtures/`.

**Connected to CI? No.** No Jenkinsfile or GitHub workflow runs `ci/scripts/tests/*` (checked with
`grep -rn scripts/tests Jenkinsfile ci/jenkins .github`). They are run by hand (or by me) before each commit:
```bash
docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace \
  bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/tests/<name>_test.sh ["part of a test name"]
```
(Host-only suites – fresh-install, cluster-scenarios, sweep-kind breaks, pr-prove – run on the host with bash/docker.)

---

## 6. Conditions, version gates, flags and decision logic

### 6.1 Chart-level conditions (in the templates)
- **OpenShift detection** – `.Capabilities.APIVersions.Has "config.openshift.io/v1"` (`daemonset.yaml:42`,
  `daemonset-nodegroups.yaml:103`, kubequery `_helpers.tpl:71,86,101`, `namespace.yaml:13`,
  `validating-webhooks.yaml:7`); SCC only when `security.openshift.io/v1` exists (`security-context-constraints.yaml:2`).
  Tested offline via the `openshift` profiles (`--api-versions`).
- **`lookup`** – `namespace.yaml:2` (both charts; **bug #7**: looks up the literal string `".Values.namespace"`),
  kubequery `compliance_rule_default_config.yaml:2`, `templates.gatekeeper.sh_constrainttemplate.yaml:3` (CRD exists?).
  `helm template` returns empty for lookups, so these are only testable on a cluster (fresh install / scenarios).
- **No `semverCompare` / kubeVersion gate** in either chart.
- Image-tag version parsing (k8sosquery CA path by image version; kubequery GOMEMLIMIT) – bugs #2, #3, #15 cover the
  edge cases; `image_tags_test.yaml` covers real tag forms.

### 6.2 Framework version gates
| Gate | Value | Where |
|---|---|---|
| Kubernetes schema versions | `1.29.0 1.33.0` | `K8S_VERSIONS` |
| Fresh install K8s | `1.30` (QA cluster version) or `1.29 1.30 1.33` | `FRESH_K8S`, kind v0.27.0 node images |
| Helm | 3.22.1 (`helm`) and 4.3.2 (`helm4`); fresh install both; upgrade Helm 4 only (QA node uses Helm 4) | tool image |
| git ≥ 2.38 | `merge-tree` in use-chart-branch | tool image |
| Scenario K8s | `SCEN_K8S` 1.30 | cluster-scenarios |

### 6.3 Decision logic (main rules)
- **Spec rule (D6):** `CHART_BRANCH` changes chart files (not `tests/`, `.helmignore`, `*.md`) and no `SPEC_FILE` →
  Spec INCOMPLETE (exit 3, yellow). With `SPEC_FILE`, its `charts:` must equal the changed charts.
- **Snapshots/Catalog on a branch** → yellow, not red (expected / not the developer's fault).
- **Upgrade only when nothing is red** (`currentBuild.currentResult == 'FAILURE'` → only read-only check).
- **Fork code never runs on a cluster:** origin `upstream` only when proven via GitHub API; otherwise `fork`
  (fail closed) → scenarios SKIPPED.
- **Images in scenarios** must match `ci/cluster/image-allowlist.yaml` (`docker.io/uptycs/` …).
- **Images before Fresh install / QA upgrade (C1b):** every image the chart under test renders must be in
  `ci/cluster/image-allowlist.yaml` (upgrade: or already run in that release). Fresh install checks before any cluster
  and again at every install (server dry-run, so `lookup` sees the cluster); refused → the step stops, INCOMPLETE,
  yellow, `ci-results/<step>-refused.txt` names the image. The check cannot run → red (fail closed).
- **Superseded run:** `PR_SHA` set and PR moved → exit 4 → NOT_BUILT, no report, no Slack.
- **Lock:** one run on the QA cluster; stale after 300 s without renew; BROKEN (rollback failed) blocks every run until a
  human runs `cluster-lock.sh clear`.
- **Automerge** (piece 9): all added tests reviewed + existing feature + all green; anything else → `needs-qa`.
- **Regression classification:** section 9.
- **AI draft plan:** ≤ `MAX_DRAFTS` (1); skip if QA has a spec / generated dir; skip if branch `claude/ai-tests-pr-N`
  exists; skip PRs without chart changes.

### 6.4 Feature flags covered by profiles (`ci/values-profiles/profiles.yaml`)
k8sosquery: `chart-defaults default gke gke-autopilot protect nodegroups nodegroups-no-default openshift`
kubequery: `chart-defaults default agentless protect-admission eks-irsa-audit aks-gke-audit openshift`

---

## 7. CI/CD

### 7.1 Jenkins (the real CI)
Folder `kspm-qa-automation` on `http://192.168.144.205:8080`. Four jobs, all "Pipeline script from SCM", repo = the
fork, branch `helm-automation` (setup: `ci/JENKINS_SETUP.md`):

| Job | Script Path | Trigger | Credentials |
|---|---|---|---|
| Helm-automation | `Jenkinsfile` | manual / Helm-PR-watch | `qa-cluster-kubeconfig` (Cluster stage), `slack-integration-token` (post only, inside `slackSend`) |
| Helm-PR-watch | `ci/jenkins/pr-watch.Jenkinsfile` | cron H/10 | none |
| Helm-add-to-suite | `ci/jenkins/add-to-suite.Jenkinsfile` | Helm-PR-watch / manual (only `PR_NUMBER` needed) | `helm-bot-github-token` (publish only), `slack-integration-token` (post only) |
| Helm-regression | `ci/jenkins/regression.Jenkinsfile` | cron H 0 IST | `slack-integration-token` (post only, inside `slackSend`) |

Jenkins facts that matter: declarative parameters are re-read from the Jenkinsfile on every run; cron runs use
defaults; the first "Build Now" of a new job runs with the defaults (live).

### 7.2 GitHub Actions (pre-existing, not part of this framework)
`.github/workflows/lint-charts-pr.yml` (PRs into main: `ct lint` with Helm v3.12.1), `lint-charts.yml` (push to main),
`release-charts.yml` (chart-releaser on push to main). They run on **uptycslabs** only, were written before this work
(last change: commit 86e7848), and DECISIONS #2 plans to retire them – **not done**.

### 7.3 PR runs vs post-merge runs
- **PR (pre-merge):** Helm-PR-watch → Helm-automation `CHART_BRANCH=pr/N` – the PR merged with latest main, in memory.
- **Post-merge:** Helm-PR-watch → Helm-add-to-suite (Stage A dry run) and Helm-regression (latest main every night).

---

## 8. QA integration

### 8.1 The QA cluster
Shared, unmanaged cluster (master `kube-masternode-qa`, API `https://192.168.144.170:6443`, Kubernetes 1.30, cilium,
2 Ubuntu 20.04 nodes, cgroup v1, Helm 4.3.2 on the node). Releases already installed by QA: `default/k8sosquery`
(1.5.0) and `default/kubequery` (1.3.5). The k8sosquery DaemonSet runs in namespace `uptycs`.

### 8.2 Access
`ci/cluster/access.yaml` creates namespace `helm-automation`, ServiceAccount + token Secret, ClusterRoleBinding
(cluster-admin – needed to upgrade cluster-wide objects). `ci/cluster/make-kubeconfig.sh` (run once on the master)
writes the kubeconfig with the CA checked (never `insecure-skip-tls-verify`). Jenkins credential
`qa-cluster-kubeconfig` is mounted read-only into the tool container only for the Cluster stage.

### 8.3 What runs on the QA cluster (only when asked)
1. `cluster-run.sh` preflight → **lock** (Lease `helm-automation/helm-automation-lock`) + heartbeat every 60 s.
2. `check` (read-only): API, nodes Ready, rights, releases deployed, Helm 3 and 4 agree, rolled out, pods Running;
   baseline with images + digests (`ci-results/cluster/baseline.json`).
3. `upgrade` (`UPGRADE_TESTS`): per release – server dry-run, image check (C1b: allow-list or already running, else
   NOT upgraded), bug #12 probe, CRD diff warning, `helm4 upgrade
   --reset-then-reuse-values --wait`, verify, **always `helm4 rollback`**, verify back at the exact baseline (same
   images AND digests). Not back → exit 4 → lock BROKEN.
4. Release the lock (also on abort).

Evidence: Jenkins #34 (check, SUCCESS), #38 (upgrade on main, SUCCESS, bug #12 SKIP), plus a manual pod-delete test on
QA (2026-12-17, lock held + released). **Not yet done on the QA cluster:** an upgrade with a real developer branch
(`CHART_BRANCH` + `UPGRADE_TESTS`).

### 8.4 What never touches the QA cluster
Fresh install, Protect/webhooks, node groups, scenarios – all on throwaway kind clusters on the Jenkins agent (fake
secrets, fake CA, public images), deleted at the end (and swept after 6 h if a build died).

---

## 9. Regression detection – new vs existing failures

| Mechanism | How it separates new from old |
|---|---|
| Branch merged with latest main (`use-chart-branch.sh`) | the PR is tested as it would be after merge; conflict = developer must update |
| Our tests vs the PR | existing suite red on a PR build = the PR breaks existing behaviour |
| Known-bug tests (skipped) | old bugs never make the build red; a skipped test that starts passing turns red (bug fixed) |
| `known-failures.yaml` (schemas) | known schema errors listed with bug id, `review_by` date |
| `coverage/exceptions.yaml` | known allowed gaps; an exception no longer needed = STALE (red with gate) |
| Validator check 3 | a new test must FAIL on main (proves it tests new behaviour); `[baseline-same]` allowed only for negative/edge |
| Validator check 8 | existing tests deleted / skipped / loosened = WEAKENED (fail) |
| Snapshots | output change on a branch = yellow "review", on helm-automation = red |
| QA cluster baseline | cluster unhealthy BEFORE the test → release not touched (not blamed on the chart) |
| Regression | **INFRA** (cannot run, also on B) · **FLAKY** (red, green on rerun) · **SUITE** (also red on B: our suite's fault) · **BROKEN** (green on B, red on T → bisect names the PR) · **BEHIND** (snapshots/catalog: expected until add-to-suite) · **INCOMPLETE** (culprit not found) |
| Benchmark | 13 known bugs: generated tests must fail with only that bug and pass when fixed |

---

## 10. Reporting – how the result is decided (`ci/scripts/pr-report.sh`)

| Result | Meaning | Jenkins | Exit |
|---|---|---|---|
| PASS | everything expected ran and passed, no gap | green | 0 |
| PASS WITH LIMITATIONS | everything that ran passed; what could not run is named (e.g. snapshots changed, existing test changed on purpose) | yellow | 4 |
| INCOMPLETE | the job could not be finished – no verdict (missing spec, validator not run, no AI plan, missing/unreadable input) | yellow | 3 |
| FAIL | a real failure | red | 1 |
| superseded | PR moved on – no report | NOT_BUILT | 5 |
| report error | the report itself broke | yellow, never green | 2 |

Rules: order FAIL > INCOMPLETE > PASS WITH LIMITATIONS > PASS; every reason listed. PASS needs **positive proof**: each
expected stage log ends with `STAGE x: PASSED` and its JUnit report is readable with no failure. `JENKINS_RESULT` can
only make the report worse. Sections in `report.txt`: existing tests, new tests, scenarios, changed code, cluster, AI.

**Rule that matters today (C2, 2026-12-20):** a PR/branch build that changes chart files must prove its new behaviour
with **validator PASS**, else INCOMPLETE. The AI plan (`ci-results/ai/result.json`, schema 1, plan section 17) is
**optional**: when the file is there it is checked like every other input (errors, limits, open rows, description
mismatch, planned cluster rows); when it is not, the AI line says "not used" and it is never a reason by itself.

**Test case list (`ci/scripts/test-report.sh`, 2026-12-21).** After the result, every build writes
`ci-results/test-cases.html` / `.txt` / `.json` (Build Artifacts; link in the console and in Slack): EVERY test case of
the build – its name in plain words, its result (PASS / FAIL / LOOK = a person decides / SKIP with its reason) and a
**Repro** command – grouped by the question each group answers (lint, unit, snapshots, schemas, catalog, coverage,
test quality, validator, PR tests, install tests, upgrade tests, feature tests, QA cluster). Failed first, then need-a-look, then
skipped (known bugs with the reason from the test's `skip:` line). Coverage (~260 rows) is a summary per chart + gaps
by name in the text, every row folded in the HTML. Unit tests: group = the suite title, Repro = `helm unittest -f`
that file. PR builds: first step `use-chart-branch.sh` named in the header. It only lists – the RESULT stays
`pr-report.sh`'s. Exit 0 written · 3 some result unreadable / none found (row "could NOT be read", warning; yellow) ·
2 not written (yellow). The HTML has no JavaScript (Jenkins serves artifacts with a strict CSP) and escapes every name.
**The page** (2026-12-25, "Helm Automation Test Report"): template `lib/test-report-html.jq`, style `lib/test-report.css`
(also written beside the page as `test-cases.css`, because Jenkins blocks styles inside it), logo `lib/test-report-logo.svg`.
Tabs are plain links (CSS `:target`). From `report.json`: why it is not a full pass, unfinished stages, the PR commit.
Kubernetes version of a cluster test = the JUnit property `kubernetes` its script writes (`junit_prop`), never a guess.
PR link: `CHART_BRANCH=pr/<N>` + `CHART_REPO` (only github.com); promise, Jira, charts: `ci/specs/pr-<N>.yaml`.
AI tab: header `– AI draft` = AI wrote the file, `# added by: <name>` above a test = that person (ci/generated/README.md).

Slack: PR/branch builds always; helm-automation builds only on FAIL; Helm-regression after every run.
Every pipeline posts with `sendSlack()` = Jenkins' Slack plugin to #helm-automation-results; the bot
Jenkins-AI must be a member of that channel. The token stays inside the plugin; a Slack problem never changes the build result.

---

## 11. Dependencies

### 11.1 Tool image `bparekhuptycs/kspm:helm-ci-tools-1.1` (`ci/tool-image/Dockerfile`)
Alpine 3.20 · Helm 3.22.1 · Helm 4.3.2 (`helm4`) · helm-unittest v1.2.1 · kubeconform v0.8.0 · dyff v1.12.0 ·
yq v4.54.3 · kubectl v1.30.14 · jq, git, curl, bash, make, util-linux. `versions` prints and checks them.

### 11.2 Jenkins agent
Docker (pull from Docker Hub), bash, git, curl; kind v0.27.0 downloaded to `.cache/kind/` and checked by sha256;
enough disk for kind node images. Agent is cgroup v1 (affects node-group swap checks).

### 11.3 Credentials
| Credential | Type | Used by | Scope |
|---|---|---|---|
| `qa-cluster-kubeconfig` | secret file | Cluster stage | QA cluster, ServiceAccount `helm-automation` (cluster-admin) |
| `slack-integration-token` | company Slack bot token (Jenkins-AI) | `slackSend` in Helm-automation, Helm-add-to-suite, Helm-AI-draft-check, Helm-PR-watch, Helm-regression, Helm-selftest | posts to #helm-automation-results |
| `helm-bot-github-token` | secret text | add-to-suite publish; Helm-PR-watch: AI queue push + Watch PRs / Watch merges GitHub reads (5000/h instead of 60/h; expired -> yellow, reads without login) | fine-grained token, only the fork (Contents + Pull requests rw) |

Network: GitHub (uptycslabs public, no login for reads), Docker Hub, kubeconform schema download (cached in
`.cache/kubeconform`), QA API 192.168.144.170:6443.

---

## 12. Limitations, hardcoded values, missing validations, unused code

### 12.1 Functional gaps (verified in code)
- **L1 – Self-tests not in CI.** `ci/scripts/tests/*` (~1,100 tests, ~830 breaks) run only by hand.
- **L2 – Watcher never passes `SPEC_FILE`** – **FIXED (uncommitted, 2026-12-19):** `pr-watch.Jenkinsfile` passes only
  `CHART_BRANCH` + `PR_SHA`, so automatic PR builds skipped Spec/Validate even when QA had committed
  `ci/specs/pr-N.yaml`. Now the `Jenkinsfile` function `specFileFor()` uses that committed spec when `SPEC_FILE` is
  empty and `CHART_BRANCH` is exactly `pr/<N>` (a given `SPEC_FILE` still wins).
- **L3 – PASS impossible for chart-changing PRs** – **FIXED by C2 (2026-12-20):** validator PASS is the proof; the AI
  plan is optional (checked if present, "not used" if missing).
- **L4 – Piece 7 not live**; piece 10 not started; piece 9 Stage B built (2026-12-24), switched off: `PUBLISH_MERGES`.
- **L5 – OpenShift, EKS, AKS, GKE only rendered/schema-checked**, never installed (bug #9 needs real OpenShift).
- **L6 – Upgrade tests Helm 4 only**, only on main so far; only two fixed releases (`default/k8sosquery`,
  `default/kubequery`).
- **L7 – cgroup v1 agent:** node-group swap / RollingUpdate / OnDelete / disableDefault checks are SKIPPED there.
- **L8 – Mutation `full`** (~14 h on the 5-CPU agent) is never scheduled; normal builds measure only changed lines.
- **L9 – Watchers:** only the first 100 open PRs; unauthenticated GitHub API (60 calls/h per IP).
- **L10 – Benchmark** is a tool, not in CI; measure 6/7 N/A until pieces 5/10 are scored.
- **L11 – 16 known chart bugs open** (DECISIONS bug table); only #14 has a Jira (CON-7594); `known-failures.yaml`
  bug #9 has `review_by: 2026-12-31`.
- **L12 – Old GitHub Actions** still run `ct lint` with Helm v3.12.1 (different Helm than ours).
- **L13 – 83 coverage exceptions** (24 branch, 59 mutation) – allowed gaps, each with a reason.

### 12.2 Hardcoded values
| Value | Where |
|---|---|
| `uptycslabs/kspm-helm-charts` | defaults in most scripts (`REPO_SLUG`, `MAIN_REPO`, `UPSTREAM_SLUG`) |
| `avivek-uptycs/kspm-helm-charts` | `FORK_SLUG` default (add-to-suite), ci/ai |
| `bparekhuptycs/kspm:helm-ci-tools-1.1` | every Jenkinsfile default, repro lines, docs (a personal Docker Hub repo) |
| `https://192.168.144.170:6443` | `make-kubeconfig.sh` default |
| `default/k8sosquery default/kubequery` | `CHECK_RELEASES`, `UPGRADE_RELEASES` defaults |
| Lease `helm-automation/helm-automation-lock`, 300 s / 60 s / 1800 s | `cluster-lock.sh` |
| `built-in` node | `WATCH_NODE` default |
| kind v0.27.0 + sha256, node images 1.29.14 / 1.30.10 / 1.33.0 | `fresh-install.sh`, `lib/kind.sh` |
| Allowed images `docker.io/uptycs/` … | `ci/cluster/image-allowlist.yaml` |

### 12.3 Unused / leftover
- Root `specs/README.md` (from the first commit b4ee454) – superseded by `ci/specs/`; can be deleted.
- Empty `scratch/` directory, `.cov-debug/` (2.3 MB, git-ignored) – local debug leftovers; safe to delete.
- `ci/benchmark/analyzers/baseline.sh` – kept only as the benchmark's baseline comparison.
- `pr-report.sh` AI section expects the API planner's schema 1, which nothing writes yet.

---

## 13. Debugging guide

```bash
# 0. Same image as Jenkins
T="docker run --rm --network=host -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1"
$T versions

# 1. Reproduce one red stage (each stage log ends with a "Repro:" line)
$T ci/scripts/pr-checks.sh unit            # or lint | snapshots | schemas | catalog | coverage | mutation | all
$T ci/scripts/pr-checks.sh all

# 2. Test a PR exactly like Jenkins
$T ci/scripts/use-chart-branch.sh https://github.com/uptycslabs/kspm-helm-charts.git pr/66
docker run ... -e CHART_BRANCH=pr/66 -e SPEC_FILE=ci/specs/pr-66.yaml ... ci/scripts/pr-checks.sh spec
git checkout -- charts                     # put our charts back afterwards

# 3. Snapshots changed on purpose
$T ci/scripts/check-snapshots.sh --update && git diff charts/*/tests/snapshots

# 4. One unit test file
$T helm unittest -f 'tests/image_tags_test.yaml' charts/k8sosquery

# 5. Coverage details / one surviving mutation
docker run ... -e COVERAGE_VERBOSE=1 ... ci/scripts/check-coverage.sh keys k8sosquery
docker run ... -e MUTATION_ONLY="templates/daemonset.yaml:42" ... ci/scripts/check-coverage.sh mutations k8sosquery

# 6. Validator with work dir kept
docker run ... -e VALIDATE_KEEP=1 ... ci/scripts/validate-tests.sh <before> <after> ci/specs/pr-N.yaml k8sosquery:<file>

# 7. Report from a downloaded build's artifacts (copy them into ci-results/ first)
docker run ... -e CHART_BRANCH=pr/66 ... ci/scripts/pr-report.sh

# 8. QA cluster lock
docker run ... -e KUBECONFIG=/kc -v $HOME/helm-automation-qa.kubeconfig:/kc:ro ... ci/scripts/cluster-lock.sh status
#    after checking the cluster by hand, a BROKEN lock is freed with: cluster-lock.sh clear   (JENKINS_SETUP section 9)

# 9. Fresh install on a laptop (host, needs docker), keep clusters to inspect
FRESH_K8S=1.30 FRESH_KEEP=1 ci/scripts/fresh-install.sh ; kind get clusters ; kind delete clusters --all

# 10. Watchers / regression without side effects
PULLS_JSON=sample.json ci/scripts/pr-watch.sh plan
git fetch https://github.com/uptycslabs/kspm-helm-charts.git +refs/heads/main:refs/regression/main && $T ci/scripts/regression.sh run

# 11. Add-to-suite dry run
$T ci/scripts/add-to-suite.sh prepare <N> <merge sha> && $T ci/scripts/add-to-suite.sh check <N> && DRY_RUN=1 ci/scripts/add-to-suite.sh publish <N>

# 12. Self-tests (run before every commit)
$T ci/scripts/tests/pr-checks_test.sh ; $T ci/scripts/tests/pr-report_breaks.sh
```

Where to look in Jenkins: the build title (`RESULT: …`), the red stage's last lines (`STAGE x: FAILED` + Repro), the
"Test Result" page (JUnit classes `unit.*`, `coverage.*`, `cluster.*`, `fresh.*`), Build Artifacts `ci-results/`
(`report.txt`, `*.log`, `cluster/`, `validate/`, `generated/`, `regression/`).

---

## 14. Pending work and future improvements (prioritised)

### 14.1 Pending (already planned)
| # | Item | Waiting for |
|---|---|---|
| P1 | Piece 7 – create the scheduled cloud task (or API route) | user's own Claude account / API credits |
| P2 | Piece 9 Stage B – let the watcher publish | first real merge's dry run reviewed |
| P3 | Option C – Helm-PR-watch starts the AI agent only on new PRs | P1 working |
| P4 | Piece 10 – 1–2 weeks of dry runs on live PRs, agreed numbers | P1 |
| P5 | PR #66 (CON-7487) spec + tests – kept on purpose as the real test case for pieces 4 and 7 | P1 |

### 14.2 Improvements to make it a strong automation
**High value, small effort**
1. ~~Auto-pass `SPEC_FILE`~~ – **done** (L2 fix, `specFileFor()` in the `Jenkinsfile`; uncommitted). Remaining gap:
   the watcher starts a run only for a NEW PR commit, so after QA commits a spec someone presses Build once (or the
   developer pushes).
2. **Self-test job** (fixes L1): job `Helm-selftest` on every push to helm-automation – all `*_test.sh`; `*_breaks.sh`
   weekly.
3. ~~Decide the "AI plan" rule~~ – **done** (C2: validator PASS = proven; AI plan optional).
4. **Retire the old GitHub Actions** (DECISIONS #2) or align their Helm version.
5. **Delete leftovers**: root `specs/README.md`, `scratch/`, `.cov-debug/`.
6. **Move the tool image** to an organisation Docker Hub / registry (today a personal repo).

**Medium**
7. Weekly `MUTATION=full` in Helm-regression (or split per chart) to keep the full mutation score fresh.
8. QA-cluster **upgrade with a real PR branch** (CHART_BRANCH + UPGRADE_TESTS) once a PR is ready.
9. A **cgroup v2 agent** (e.g. node Ui-automation, 8 CPU) for the skipped node-group checks.
10. Authenticated GitHub API (read-only token) in watchers to avoid rate limits; pagination past 100 PRs.
11. Raise Jira tickets for bugs #1–#16 (only #14 has one) and assign owners; review bug #9 by 2026-12-31.
12. Work down the 83 coverage exceptions (each is a missing test or a confirmed equivalent).

**Larger**
13. Real-platform runs: OpenShift (bug #9), EKS (IRSA), AKS, GKE Autopilot – install tests on real clusters.
14. Dashboards: trend of regression results, coverage %, mutation score, benchmark scores over time.
15. Make the QA-cluster tests safer to run more often: a dedicated QA cluster (or vcluster) for upgrades.
16. Multi-maintainer readiness: walk-through of this guide with QA, rotation of credentials, ownership of jobs.

---

## 15. Glossary
- **Profile** – one customer setup (values file + options) rendered for snapshots/schemas.
- **Snapshot** – saved, reviewed output of `helm template` for a profile.
- **Spec** – `ci/specs/pr-N.yaml`: what a PR must do (positive / negative / edge lines).
- **Generated tests** – drafts from the spec, committed after QA review in `ci/generated/pr-N/`.
- **Validator** – proves each new test passes on the PR, fails on main and catches breaks.
- **Mutation** – a small deliberate break of a template; a test must fail ("killed").
- **Known bug** – a skipped test with a bug id; red when the bug is fixed.
- **Lock** – Kubernetes Lease so only one run uses the QA cluster.
- **Stage A / B** – add-to-suite dry run only / publishing for real.
- **B / T (regression)** – the main our suite knows / tonight's main.
