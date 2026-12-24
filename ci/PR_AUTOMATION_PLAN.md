# Automatic PR testing for the Helm charts – full plan

Status: **plan agreed 2026-12-17.** Built: piece 1 (`CHART_BRANCH=pr/<N>`), missing spec = yellow INCOMPLETE, piece 2
(PR watcher, job Helm-PR-watch), piece 3 (benchmark, baseline in ci/benchmark/results/2026-12-17-baseline) – all 2026-12-17. Pieces are built one at a time, each checked before the next.

---

## 1. The goal in one sentence

When a developer raises or updates a PR on `uptycslabs/kspm-helm-charts`, the system **understands the change,
writes every positive, negative and edge test for it, proves those tests are useful, runs them together with all
existing tests, reports the result, and after the merge adds the tests to the permanent suite** – with no routine
QA work.

Guiding rule: **AI may write tests; only deterministic checks decide whether a test is good.**
A test is never trusted just because it passes.

---

## 2. Where we are today

| Step | Today |
|---|---|
| Notice a new PR | ❌ QA starts Jenkins by hand |
| Understand what the PR changed | ❌ QA writes a spec by hand (`ci/specs/pr-<N>.yaml`, 53 written so far) |
| Write tests for the PR | ⚠️ `generate-tests.sh` writes ~2 tests per new values key, from QA's spec |
| Cluster tests for the PR | ❌ only the fixed fresh-install / upgrade checks |
| Run all existing tests on the PR | ✅ 442 unit tests (+16 known-bug skips), 15 snapshots, schemas (2 K8s versions), catalog, coverage, mutation, real kind install |
| Report | ✅ Jenkins page (green / yellow / red) |
| Add the PR's tests to the suite | ❌ QA commits by hand |

What we keep and build on: everything in the ✅ rows, the rule-based generator, block coverage with
written exceptions, mutation testing (changed-lines mode, baseline run first, "equivalent" only with a reason),
the kind fresh-install script and the cluster lock.

---

## 3. The whole flow

```
 Developer raises / updates / merges a PR on uptycslabs
            │
            ▼
 [1] WATCHER (Jenkins job Helm-PR-watch, every 10 min, read-only)
       new PR or new commit that touches charts/  → start a run for the NEWEST commit only
       PR merged                                   → start the "add to suite" run
            │
            ▼
 [2] FETCH PR       charts/ of refs/pull/N/head, combined with latest main (conflict → FAIL)
            │
            ▼
 [3] ANALYZE        diff, changed values keys and templates, related templates, existing tests,
                    feature catalog, known bugs, PR title + description  →  impact report
            │
            ▼
 [4] PLAN           scenario matrix: positive / negative / edge / combination / compatibility,
                    each with input values, expected output, level (render or cluster)
            │
            ▼
 [5] WRITE TESTS    a) rule-based generator first (free, never invents)
                    b) AI writes tests only for matrix rows still uncovered
            │
            ▼
 [6] VALIDATE       every new test: passes on PR · fails on main (new behaviour) ·
   (no AI trust)    changed blocks covered · every mutation of the changed code caught ·
                    every promise in the description has a scenario and a test ·
                    no existing test weakened
                    gap left → AI told exactly what is missing (max rounds / cost / time limits)
            │
            ▼
 [7] RUN            ALL existing tests + ALL new tests on the PR code
                    + cluster scenarios on a temporary kind cluster (uptycslabs branches only,
                      one cluster at a time, never the shared QA cluster)
            │
            ▼
 [8] REPORT         PASS / FAIL / INCOMPLETE / PASS WITH LIMITATIONS  → Jenkins + Slack
            │
            ▼  (when the PR is merged)
 [9] ADD TO SUITE   rerun the PR's tests on the new main commit → bot branch in our fork →
                    "no weakening" check → Jenkins green → bot merges it into helm-automation
```

---

## 4. Worked example – PR #70 "kubequery: add nodeSelector support"

### 4.1 What the developer does

```yaml
# charts/kubequery/values.yaml – new key
deployment:
  spec:
    nodeSelector: {}
```
```yaml
# charts/kubequery/templates/deployment.yaml – new block
      {{- with .Values.deployment.spec.nodeSelector }}
      nodeSelector: {{- toYaml . | nindent 8 }}
      {{- end }}
```
PR title: `CON-8123 kubequery: add nodeSelector support`
Description: "Customers can pin kubequery to labelled nodes."

### 4.2 Watcher (≤ 10 min later)
`git ls-remote` shows `refs/pull/70/head` at commit `a1b2c3d`, not tested before, touching `charts/`.
It starts `Helm-automation` with `CHART_BRANCH=pr/70`, `PR_SHA=a1b2c3d`.
If the developer pushes again 2 minutes later (`e4f5a6b`), the watcher starts only the new commit, and the
older run stops itself at its next step ("not the newest commit any more").

### 4.3 Analyze → impact report (saved as a build file)
```yaml
pr: 70
commit: a1b2c3d
base_main: 9f8e7d6
jira: CON-8123
charts: [kubequery]
values_keys_added: [deployment.spec.nodeSelector]      # type: map
templates_changed:
  - templates/deployment.yaml: new 'with' block (2 sides: set / not set)
related_existing: [kubequery.scheduling (tolerations, affinity), kubequery.deployment]
profiles_affected: [default, chart-defaults, openshift, protect-admission, eks-irsa-audit, aks-gke-audit, agentless]
known_bugs_nearby: []                                  # e.g. bug "number-like string" for env values
description_claims:
  - "kubequery can be pinned to labelled nodes"
```

### 4.4 Plan → scenario matrix
| id | type | scenario | input | expected | level |
|---|---|---|---|---|---|
| sc-01 | positive | one label | `{disk: ssd}` | Deployment `spec.template.spec.nodeSelector = {disk: ssd}` | render |
| sc-02 | positive | two labels | `{disk: ssd, zone: a}` | both, correct indent | render |
| sc-03 | negative | not set | (default `{}`) | no `nodeSelector` field; output same as main | render |
| sc-04 | negative | wrong type | `"ssd"` (text) | clear error, or flagged as an intent question | render |
| sc-05 | edge | explicit empty | `{}` | no field (not `nodeSelector: {}` / `null`) | render |
| sc-06 | edge | Kubernetes label | `{kubernetes.io/os: linux}` | key kept exactly | render |
| sc-07 | edge | number-like value | `{tier: "1"}` | stays the string "1" | render |
| sc-08 | combination | with tolerations + affinity | all three set | all three kept, none overwritten | render |
| sc-09 | compatibility | every profile | each of the 7 kubequery profiles | appears in each Deployment | render |
| sc-10 | compatibility | nothing else changes | sc-01 | only the Deployment differs from main | render |
| sc-11 | compatibility | schema | sc-02 | valid for K8s 1.29 and 1.33 | render |
| sc-12 | cluster | really scheduled | label 1 of 3 kind nodes, install with that selector | kubequery pod runs on that node | cluster |

Every description claim must map to at least one row (here: claim 1 → sc-01, sc-12).

### 4.5 Write tests
- **Rule-based generator** (map key) writes sc-01, sc-03, sc-05, sc-09, sc-10, sc-11.
- **AI** is asked only for the rows still open: sc-02, sc-04, sc-06, sc-07, sc-08, sc-12.

Each test carries its trace tag:
```yaml
- it: "[gen pr-70 sc-06] nodeSelector with kubernetes.io/os -> key kept exactly"
  set:
    deployment.spec.nodeSelector: {kubernetes.io/os: linux}
  asserts:
    - equal: {path: spec.template.spec.nodeSelector, value: {kubernetes.io/os: linux}}
```
The cluster scenario is written as data that the kind runner understands:
```yaml
id: sc-12
nodes: 3
label_node: {worker: {disk: ssd}}
values: {deployment.spec.nodeSelector: {disk: ssd}}
expect: {pod: kubequery, runs_on: worker}
```

### 4.6 Validate (deterministic)
```
passes on PR (a1b2c3d)                   14/14
fails on main (new behaviour)            13/14   sc-03 passes on main – expected: "not set" = old behaviour (marked baseline-same)
changed blocks covered                   deployment.yaml:41 with  – both sides
mutations of changed code                4/4 caught   (with→if not: sc-01 · drop nindent: sc-02 · remove block: sc-01 · toYaml→quote: sc-06)
description claims with a test           1/1
existing tests weakened                  none
duplicates of existing tests             0
```

### 4.7 Run
- 442 existing unit tests, 15 snapshots, schemas, coverage, mutation → **did PR #70 break anything old?**
- 14 new tests → **does PR #70 do what it says?**
- sc-12 on a temporary 3-node kind cluster (PR #70 is an uptycslabs branch) → cluster deleted after.

### 4.8 Report (Jenkins + Slack)
```
PR #70 kubequery: add nodeSelector support   @ a1b2c3d        RESULT: PASS
  existing tests     442 passed, 0 failed
  new tests          13 render + 1 cluster, all passed
  scenarios          positive 2/2 · negative 2/2 · edge 3/3 · combination 1/1 · compatibility 3/3 · cluster 1/1
  changed code       1 block, both sides covered · 4/4 mutations caught
  limits             none
  AI                 model claude-<pinned>, 1 round, within limits · prompt + answer: build artifacts
```

### 4.9 After the merge
The developer merges PR #70 → main is now `c0ffee1`. The watcher sees the merge and:
1. reruns the 14 PR-70 tests on `c0ffee1` (~5 min, render tests; must pass),
2. creates bot branch `auto-tests/pr-70` in **our fork** with `ci/specs/pr-70.yaml`, the test file,
   the cluster scenario and `ci/generated/pr-70/manifest.yaml`,
3. runs the "no weakening" check and a full Jenkins run on that branch,
4. green → the bot merges it into `helm-automation`. From now on these 14 tests run on every build.

Built (piece 9): step 1 is the Unit stage of the bot branch's check (the PR's moved tests run on the merged main);
the bot merges by fast-forwarding helm-automation to the checked commit, and only when everything it adds was
already reviewed by a person (no AI tests, no draft catalog entries) – otherwise the fork PR waits for QA.
Rollout: proven end to end in our fork on 2026-12-19 (one merged by the bot, one left for QA). Stage A (live): the
watcher starts Helm-add-to-suite for every real merge as a dry run (`PUBLISH=false`, nothing pushed). Stage B (next,
not built): a watcher switch that lets those runs publish – only after a real merge's dry run has been read.

`manifest.yaml` (traceability):
```yaml
pr: 70
tested_commit: a1b2c3d
merged_into_main: c0ffee1
model: claude-<pinned>
prompt_sha256: 3fa1…
scenarios: {sc-01: "pr70_node-selector_test.yaml#1", …, sc-12: "ci/cluster-cases/pr-70/sc-12.yaml"}
```

---

## 5. Other outcomes, with examples

| Situation | What happens | Result |
|---|---|---|
| PR also moved `tolerations` by mistake | existing test `kubequery.scheduling` fails | **FAIL** – names the test + repro command |
| Template typo `.Values.deployment.nodeSelector` | sc-01 fails on the PR | **FAIL** |
| Description says "pins to labelled nodes", code ignores it on OpenShift | AI flags code ≠ description; that test is not added | **FAIL** (possible PR bug) |
| AI cost/time limit reached with sc-07 still open | stops, lists sc-07 as not written | **INCOMPLETE** |
| kind cluster fails to start | render results shown, no verdict on sc-12 | **INCOMPLETE** |
| PR from an outside fork | all render tests run, sc-12 skipped on purpose | **PASS WITH LIMITATIONS** – "sc-12 not run: fork PR" |
| Feature needs a real GKE Autopilot cluster | that scenario listed as not checkable here | **PASS WITH LIMITATIONS** |
| PR changes behaviour on purpose and says so (an old test now fails) | AI checks the diff does exactly that; bot updates (never deletes) the old test | **PASS WITH LIMITATIONS** – "existing test X changed on purpose" |
| Same as above but the description doesn't say so | | **FAIL** – "this PR changes existing behaviour" |
| Bug-fix PR with no new values key | matrix built from the diff + description; snapshot diff + changed-code mutation always run | normal result |
| Same commit processed twice | saved result reused, no AI call | same result |

### The four results

| Result | Meaning | Jenkins colour |
|---|---|---|
| **PASS** | everything ran and passed, every check met, no open gap | green |
| **FAIL** | existing test broken, new test fails on the PR, conflict with main, or code contradicts description | red |
| **INCOMPLETE** | the run could not finish its job (limit, timeout, generation error, cluster failure) – **no verdict** | yellow |
| **PASS WITH LIMITATIONS** | everything that ran passed; scenarios that could not be checked here are **listed by name** | yellow |

A green result never hides a gap.

---

## 6. The pieces (build order)

Each piece: built with tests + breaks as usual, checked for real, shown before the next one starts.

| # | Piece | What it does | Done when | AI? | Needs | Estimate |
|---|---|---|---|---|---|---|
| 1 ✅ | PR in Jenkins | `CHART_BRANCH=pr/N` fetches `refs/pull/N/head`, combines with main, build title `PR #N @ sha` | tests + breaks pass; a real PR (e.g. #66) runs through the chart stages | no | – | ½ day |
| 2 ✅ | Watcher | job `Helm-PR-watch`: new PR / newest commit / merge; each commit once; older runs stop themselves | fake-GitHub tests; dry run on the real repo lists the right PRs | no | – | 1–2 days |
| 3 ✅ | Benchmark | 53 old PRs with known specs + known bugs; scores whatever generator we have | today's rule generator scored; numbers in this file | no | – | 2 days |
| 4 ✅ | Analyzer | `ci/scripts/analyze-pr.sh`: charts, keys (values / profile / undeclared), feature or new / ambiguous, `changes` (object, condition, lines), every answer explained | charts 53/53, keys found 96/96 + 12/12, 49/53 PRs exactly right (rest explained in section 14); feature 28/53 (rules reach their limit – piece 7) | no | – | 2–3 days |
| 5 ✅ | Validator | passes on PR / fails on main / block coverage / mutation with "which test caught it" / claims ↔ scenarios / no weakening / duplicates | catches every planted bad test in its own break suite | no | – | 3–4 days |
| 6 ✅ | Cluster scenarios as data | YAML scenario → kind runner; one cluster at a time; image allow-list; uptycslabs branches only | sc-12-style scenarios pass and fail correctly on kind | no | – | 3 days |
| 7 (repo side ✅, draft check + event start built; task paused) | AI planner + gap filler | **Route: Claude cloud agent started by Jenkins** (no API key, no schedule, section 19). Option 2 (2026-12-20): Helm-PR-watch exports the open PRs to the fork branch `ai-queue` (`ci/scripts/ai-queue-export.sh`); the agent reads only our fork and writes spec + tests by hand (no docker / helm in the cloud), guard, push `claude/ai-tests-pr-<N>` + draft PR via `gh api`. Helm-PR-watch's stage AI agent starts the task through its API trigger only for a PR that needs a draft (`ai-agent-fire.sh`); stage AI drafts starts **Helm-AI-draft-check** (`ai-draft-check.sh`: our guard + Spec check + Validator, READY / GAPS / BROKEN …). Task "Helm AI test drafts" PAUSED until the token + jobs are set up in Jenkins | benchmark score better than rules alone; limits enforced | **yes** | token + Jenkins setup, first real draft | remaining ~0.5 day + first draft review |
| 8 ✅ | Report | four results, Jenkins summary + Slack | every row of section 5 reported right (fake runs) | no | Slack channel / webhook | 1 day |
| 9 ✅ (stage A live, stage B pending) | Add to suite | merge → rerun on new main → bot branch → no-weakening → Jenkins → auto-merge: `ci/scripts/merge-watch.sh` (watcher stage "Watch merges") + `ci/scripts/add-to-suite.sh` prepare / check / publish (job Helm-add-to-suite); tests 21 + 62 (+1 watcher Jenkinsfile test), breaks 21/21 + 62/62, Jenkinsfile breaks 7/7 + 8/8 (fake GitHub, local repos). **End-to-end proven 2026-12-19** on throwaway branches of our fork (`MAIN_BRANCH=e2e-main`, `BASE_BRANCH=e2e-helm-automation`): fake PR 9001 (reviewed test, existing feature) → fork PR #1 merged by the bot, all checks green; fake PR 9002 (draft test, new feature) → fork PR #2 `[needs QA]` left open, base not moved; real helm-automation / main untouched, token masked; test branches deleted after. **Stage A live** (2026-12-19): Helm-PR-watch watches merges by default (baseline 45 PRs) and starts every merged PR as a **dry run** (`PUBLISH=false`). **Stage B pending**: let the watcher publish – decided after the first real merge's dry run is read | end-to-end on a test PR in our fork ✅; stage B: first real merge's dry run reviewed | no | bot token `helm-bot-github-token` ✅ | 2 days |
| 10 | Go-live check | full benchmark + known-bug catch rate, dry run on live PRs (report only) for 1–2 weeks | agreed numbers reached | yes | – | 1–2 weeks of watching |

**Estimate: 4–6 weeks of building, plus approval waiting time and the dry-run period.** Pieces 1–6 need no
approvals and are useful on their own (PRs get tested automatically with the existing suite and the rule generator).

---

## 7. Rules the system follows

### Security
- **No PR code runs where AI keys or bot credentials exist.** "PR code" includes rendering its templates.
  Steps that touch PR code (render, unit, mutation, kind) run with no credentials at all. The AI step gets only
  text (diff, description) as data and never executes it. The bot token is used only in the last step, on our
  generated files, after all PR-code steps are finished.
- **Never the shared QA cluster.** Cluster scenarios only on temporary kind clusters, deleted afterwards.
- **Fork PRs: render and static checks only.**
- **Images:** before a kind install, every image in the rendered output must come from an allowed registry
  (Uptycs registries + the ones the charts already use); otherwise the cluster step is skipped (PASS WITH LIMITATIONS).
- **Prompt injection:** the AI's output is only test YAML, checked against a fixed format and then validated;
  nothing it writes is run as a command. Instructions inside a PR description have no effect on the checks.
- **Read-only on uptycslabs.** The bot writes only to our fork (`avivek-uptycs/kspm-helm-charts`).
- The agent that runs builds today appears to be the Jenkins controller itself (where all Jenkins credentials
  live). Kind clusters run privileged containers there. Recommended: a separate agent with no credentials for
  PR-code stages (see section 8).

### AI limits
- Time limit per call; at most 2 retries, only for "busy"/server errors, with a wait.
- Cost limit per PR and per day (numbers set once the AI approval is in). Limit reached → INCOMPLETE.
- Maximum gap-filling rounds per PR (default 3).
- Pinned model version; changing it is a reviewed commit.
- Every prompt, input and raw answer saved with the build.
- One small adapter file talks to the AI provider; prompts are plain files – another provider can be added
  without touching the rest.

### Traceability
- Test names: `[gen pr-<N> sc-<id>] …`.
- `ci/generated/pr-<N>/manifest.yaml`: PR, tested commit, main commit after merge, model, prompt fingerprint,
  scenario → test.
- Bot branch per PR (`auto-tests/pr-<N>`), so every added test has its own commit and can be reverted alone.

### No duplicates
- One folder per PR, **replaced** on reprocessing, never appended.
- Same commit seen again → saved result reused, no AI call.
- A generated test that checks exactly what an existing test checks is dropped.

### Never weaken existing tests
The bot branch may only add files under `ci/generated/`, `ci/specs/`, `ci/cluster-cases/` and
`charts/*/tests/pr*_test.yaml`. Checked automatically before merge: no existing test deleted, skipped or loosened;
test count and mutation score not lower than on main. Only exception: an existing test changed (never deleted)
in the "behaviour changed on purpose" case – always named in the report.

---

## 8. What we need

| # | Need | Why | From whom | Blocks |
|---|---|---|---|---|
| 1 ✅ | Approval to send PR text + chart code to an AI service | the "understand + fill gaps" part | manager / security – approved 2026-12-19 | piece 7 |
| 2 – | AI API key, stored as a Jenkins credential | not needed by the cloud-agent route (runs on the user's Claude subscription); credential `anthropic-api-key` exists, unused | – | nothing |
| 3 ✅ | AI cost limits (per PR, per day) | budget guard | decided 2026-12-19; cloud route: at most 1 draft per run, one draft per PR ever | piece 7 |
| 4 ✅ | Bot token: write access to **our fork only** (fine-grained token or GitHub App) | add tests after merge | repo owner (us) – done: Jenkins credential `helm-bot-github-token` | piece 9 |
| 5 | Slack channel + incoming webhook | results | team | piece 8 (else Jenkins only) |
| 6 | Recommended: a separate Jenkins agent for PR-code stages, no credentials on it, ideally cgroup v2 | security; also runs the swap checks the current agent must skip | Jenkins admin | not blocking, strongly advised before go-live |
| 7 | Optional later: webhook / GitHub App on uptycslabs | instant start + status on the developer's PR | uptycslabs org admin | nothing (polling works) |
| 8 | Optional later: real GKE / EKS / OpenShift clusters | scenarios kind cannot show | infra | nothing (reported as limits) |

Nothing is needed for pieces 1–6.

---

## 9. How we measure that it works (benchmark)

Built as piece 3, rerun after every piece.

| Measure | Source | Target |
|---|---|---|
| Analyzer finds the right charts and values keys | 53 hand-written specs | 100 % |
| Analyzer finds the right catalog feature | 53 specs | ≥ 90 % |
| Scenarios cover the hand-written expected_behavior lines | 53 specs | every line |
| Known bugs caught by generated tests (old chart code) | #16 proxy, number-like env "4", #13 N032, #7 namespace, #11/#10 labels | all caught |
| Changed-code mutations caught | benchmark PRs | 100 % or listed exception |
| Bad tests rejected by the validator | planted bad tests (always-pass, wrong path, passes on main) | 100 % |
| Wrong results | dry run on live PRs | 0 false PASS |

---

## 10. Limits we accept (stated, not hidden)

- "Every test" means every scenario that can be checked by rendering or on kind. Cloud-only behaviour is
  reported as a limit until real clusters exist.
- Coverage and mutation prove the changed code is exercised and guarded; they don't prove the intent is right.
  Code-vs-description disagreements are therefore reported as FAIL, not guessed.
- Ambiguous expected behaviour (e.g. "should this apply on OpenShift?") is reported, not decided by the AI.
- On the current cgroup v1 agent some pod-swap checks stay skipped (see DECISIONS.md, Jenkins #56).

---

## 11. Decisions already made (2026-12-17)

- Polling, not webhooks (read-only on uptycslabs).
- After merge: rerun the PR's tests on the new main commit before adding them (a merge always makes a new commit,
  so "same SHA" cannot be checked).
- No PR code on the shared QA cluster. Fork PRs: render + static only.
- Rule-based generator first; AI only for what is still uncovered.
- Four results: PASS / FAIL / INCOMPLETE / PASS WITH LIMITATIONS.
- Benchmark early.
- Everything automatic; one-time approvals only.

Open: AI cost numbers (section 8 #3), Slack channel (#5), separate agent (#6).

## 12. Real test case kept for later pieces
PR #66 (CON-7487, open): adds the kubequery flag `--disable_uptycs_protect` (true / false with Protect, placeholder in
the chart defaults) and, with Protect on, ClusterRole rights to get/create/update/delete NetworkPolicies and patch
pods. No unit test checks either yet (6 of its 10 mutations are caught only by the snapshot). Decision (user,
2026-12-17): **no hand-written spec** – #66 stays INCOMPLETE and is the first real check of piece 4 (spec drafted
automatically) and piece 7 (AI-written tests): they must produce tests for exactly these behaviours.

## 13. Baseline (piece 3, 2026-12-17) – what pieces 4 and 7 must improve

Today's rules on the answer key (53 hand-written specs, 13 known bugs; `ci/benchmark/results/2026-12-17-baseline/`):

| Measure | Baseline | Target (section 9) |
|---|---|---|
| 1a charts right | 52/53 (PR 20: version/icon-only chart counted) | 100 % |
| 1b values keys – PRs exactly right | 32/53; keys found 34/53, 98 extra keys reported | 100 % |
| 2 feature right | 0/53 | ≥ 90 % |
| 3 spec lines with a test | 0/203 | every line |
| 4 known bugs caught (fail with the bug, pass fixed) | 0/13 (1 generated test locks bug 16 in) | all |
| 5 changed-code mutations caught by generated tests | 157/1663 (9.4 %); 13 PRs not measurable | 100 % or listed exception |
| 6 validator / 7 wrong PASS | N/A (pieces 5 / 10) | 100 % / 0 |

Answer-key note: resolved 2026-12-17 (Option A) – historical answer key, see section 14.

## 14. Piece 4 analyzer (2026-12-17) – historical answer key v2

| Measure | v2 baseline (today's rules) | Piece 4 analyzer |
|---|---|---|
| 1a charts | 52/53 | **53/53** (PR 20 metadata-only recognised) |
| 1b values keys – PRs exactly right | 33/53 (found 60/96, 73 extra) | **49/53** (found **96/96**, 7 extra) |
| 1c profile + undeclared keys | 44/53 (found 0/12) | **53/53** (found **12/12**) |
| 2 feature | 0/53 | **28/53** – new 14/31, existing 14/22; ambiguous 21 (right one among candidates 13); confidently wrong 4 (PRs 9, 20, 28, 32) |
| explanations missing | 256 items | **0** |
| 3 / 4 / 5 | 0/203, 0/13, 204/1241 | same (generator unchanged – piece 7) |

v1 → v2 is not comparable (ruler changed; `compare` exit 3, side by side only). v2 reruns byte-identical.
Remaining key differences: PRs 58, 59, 64 – code moved into helpers with the same output (static reading cannot
prove "same output"; render probing could); PR 19 `uptycsCloud` – the analyzer reads it on an added line
(`--tls_hostname={{ .Values.uptycsCloud }}`), so by the agreed rule the answer key looks incomplete; **not changed
after seeing analyzer results – user decision**. Feature: most misses are new features built on keys an existing
feature owns (nginx-cert-path and go-memory on image_name) – keys cannot tell; needs understanding (piece 7).
Caveat: the key rules were developed against these 53 PRs, so they are no longer an unseen test; real PR #66 is.


## 15. Piece 5 validator (2026-12-18) – `ci/scripts/validate-tests.sh`

Per new test, the first failing check decides: 1 format (names exactly one spec line; `[baseline-same]` only on
negative / edge) · 7 duplicate by meaning (dropped, not a failure) · 2 passes on the PR · 3 fails on main (or
`[baseline-same]` and passes there) · 5 catches at least one break of the changed code. Then: 4 every side of each
changed block (only blocks the PR touches) · 6 each promise covered by an ACCEPTED test · 8 existing tests deleted /
skipped / loosened = WEAKENED, changed value = CHANGED. Exit 0 PASS, 1 FAIL, 3 GAPS only, 2 error.

Breaks are kept in three groups: **caught** (KILLED, with the test that caught it), **survived** (gap) and
**NO OUTPUT CHANGE** (not scored, listed apart). Decisions agreed with the user on 2026-12-18:
- A: `with-always` break (`with (X) | default (dict "mut" "mut")`) for changed `with` blocks (`if` already has
  cond-true/false). Opt-in (`mutate.awk -v always=1`), validator only: coverage numbers and benchmark unchanged.
- B/C: NO OUTPUT CHANGE only if the parsed YAML is identical for EVERY input set (defaults, profiles, every new and
  existing test's values files / set / release / capabilities; chance such as certificates masked by rendering
  twice) AND the break is reached (template: raw text changes; values: a probe value changes the output). An
  unreached break stays SURVIVED, so a gap is never hidden.
- D: check 4 lists only blocks with a changed line.

Proof: real PR 61 smoke (9 planted tests, every verdict right; breaks 8/8 + 4 no output change; with only the
default test: 1/10 caught, unreached breaks stay gaps). `tests/validate-tests_test.sh` 53/53,
`tests/validate-tests_breaks.sh` 55/55 caught. Regression: branch coverage 28/28, mutation coverage 27/27.
Two jq bugs fixed while smoke-testing (install kept no test; check 5 crashed). `VALIDATE_KEEP=1` keeps the work dir.

## 16. Piece 6 cluster scenarios as data (2026-12-18) – `ci/scripts/cluster-scenarios.sh`

A scenario is a YAML file (format in `ci/scripts/lib/scenario.sh`; examples `ci/cluster-cases/pr-61/`,
`ci/cluster-cases/pr-62/`): nodes + labels, chart, values, and a fixed list of checks (`pods_running`, `pods_on`,
`not_on`, `object_exists`, `object_absent`, `field_equals`, `install_fails`). Pure data – no shell commands; every
field is checked against the format first, values reach helm / kubectl only as separate arguments.

Like a unit test in the validator, a scenario must **pass on the PR and fail on main** (`[baseline-same]`: pass on
both). Verdicts: PROVED · FAILS ON PR · PASSES ON MAIN · DIFFERS ON MAIN · INVALID · SKIPPED · INCOMPLETE; exit 0 /
1 / 2 / 3 (3 = only skipped / incomplete besides proved). Decisions agreed with the user on 2026-12-18:
- One kind cluster at a time; scenarios with the same nodes share it. Per scenario: main installed, checked,
  uninstalled (CRDs deleted, namespaces gone, no release left), then the PR. A side that leaves something behind
  gets the next side a NEW cluster. All clusters deleted at the end (abort too); never a delete with an empty name
  (= kind's default cluster).
- Checks are judged only once the workloads settled (a DaemonSet scheduled what it wants, a Deployment made its
  pods) – else "no pod on worker" would pass before any pod exists. `pods_on` = scheduled, not Running (a
  scenario's custom command may crash the pod; the promise is the placement).
- Images: every image of the rendered chart (main and PR, scenario values) must match
  `ci/cluster/image-allowlist.yaml` (today `docker.io/uptycs/`), else SKIPPED naming the image. Fail closed: an image
  check that cannot run is never "allowed".
- `SCEN_ORIGIN=upstream|fork` is required; fork = every scenario SKIPPED by name, no cluster, PR code not rendered.
- `lib/kind.sh` holds the kind helpers copied from fresh-install.sh, which stays untouched (merge later).
- The runner needs only bash, Docker, kind on the agent; all YAML / JSON work runs in the tool image.

Proof: real kind (laptop, Kubernetes 1.30): PR 61 command/args override PROVED (main: command/args null; PR: as
given on the live DaemonSet); PR 62 list of label values PROVED (main: Kubernetes refuses the install – list in
nodeSelector; PR: group pods on worker + worker2, default pod on the control-plane); no clusters left. The real
runs found two bugs the fakes could not: `KIND` set inside `$( )` was lost, and the real pod list is too big for a
command argument (now files) – both now have a test and a break. Also found while testing: image extraction returned
nothing (allow-list let everything through – now fails closed) and a relative allow-list path.

## 17. Piece 8 report (2026-12-18) – `ci/scripts/pr-report.sh`

One result per build from the files in `ci-results/`: **PASS** (green) · **PASS WITH LIMITATIONS** (yellow, every
limitation named) · **INCOMPLETE** (yellow, no verdict) · **FAIL** (red). FAIL > INCOMPLETE > PASS WITH LIMITATIONS >
PASS; every reason is listed, not only the winning one. Output: `report.txt` (console + artifact), `report.json`,
`report-result.txt`, and `slack.json` when a message is due. Exit 0 PASS · 1 FAIL · 3 INCOMPLETE · 4 PASS WITH
LIMITATIONS · 5 superseded · 2 report broken (yellow, never green). Decisions agreed with the user on 2026-12-18:
- Snapshot output changed on a PR → PASS WITH LIMITATIONS naming each changed profile (on helm-automation: FAIL).
- A PR / branch build that changes chart files must prove its new behaviour: validator PASS (+ every planned cluster
  scenario run), else INCOMPLETE "new behaviour not proven". Changed by C2 (2026-12-20): the AI plan is optional –
  checked if `ai/result.json` is there, reported as "not used" if not. Until piece 8b wires the validator and
  cluster scenarios into Jenkins, every such PR build is INCOMPLETE. Tests/docs-only PRs (spec stage: "no chart file
  changed") need no proof.
- Slack: PR / branch builds always, helm-automation builds only on FAIL; parameter `SLACK_NOTIFY` (default on).
- **Never a false PASS:** PASS needs positive proof for every expected input – a stage log ending in
  `STAGE <s>: PASSED` (pr-checks.sh now also writes that line into `<stage>.log`) with a readable JUnit report that
  has ≥ 1 test case and no failure. Missing / empty / unreadable / contradicting input = INCOMPLETE.
- **Only worse:** the report counts the Jenkins result so far (FAILURE stays FAIL, unexplained UNSTABLE becomes
  INCOMPLETE) and the Jenkinsfile only ever lowers the result (`unstable`, `FAILURE`); Jenkins never lets a result
  improve anyway.
- **Slack never changes the build:** `sendSlack()` in the Jenkinsfile posts with Jenkins' Slack plugin (bot Jenkins-AI);
  no credential, message refused, timeout = a log line. The token stays inside the plugin. (Until 2026-12-24 a webhook
  and its own script were planned; the webhook was never created, the script is removed.) Text written by others
  (PR subject, test names) is made safe (`& < >` escaped, `@` cannot ping, no hidden link).
- **Short message in plain words (2026-12-24):** what happened · result + build link · what a person must do (failed / could not
  be checked / please look, at most 5 lines each, the rest counted) · existing tests, new tests, cluster. At most 2800
  characters. The full report and the Repro commands stay in the build (`report.txt`).
- Superseded builds (NOT_BUILT) get no report and no message.

### AI result file – `ci-results/ai/result.json`, schema 1 (piece 7 MUST write exactly this)
```json
{
  "schema": 1,
  "pr": 70,
  "commit": "<40-hex commit the plan is for – must match the tested commit, else INCOMPLETE (stale)>",
  "model": "claude-<pinned>",
  "rounds": 1,
  "status": "done | limit_reached | error",
  "limit": "cost | time | rounds            (when status = limit_reached)",
  "error": "<text>                          (when status = error)",
  "rows": [
    {"id": "sc-01", "type": "positive | negative | edge | combination | compatibility | cluster",
     "level": "render | cluster", "scenario": "<words>",
     "status": "written | not_written | not_checkable", "reason": "<why, for not_written / not_checkable>"}
  ],
  "description_mismatch": [{"claim": "<what the description promises>", "finding": "<what the code does>"}],
  "behaviour_changes":    [{"test": "<existing test>", "declared": true, "note": "<words>"}]
}
```
| Field | Report |
|---|---|
| not JSON, `schema` ≠ 1, unknown `status` / `level` / row `status`, `rows` missing | INCOMPLETE |
| `status` error / limit_reached | INCOMPLETE (limit named) |
| row `not_written` | INCOMPLETE, row named |
| row `not_checkable` | PASS WITH LIMITATIONS, row + reason named |
| `description_mismatch` entry | FAIL |
| `behaviour_changes` with `declared` not true | FAIL ("this PR changes existing behaviour") |
| `behaviour_changes` with `declared: true` | PASS WITH LIMITATIONS, test named |
| a `cluster`-level row written, but no cluster scenario result | INCOMPLETE |

Proof: `tests/pr-report_test.sh` (fake runs: every row of section 5, the four results, bad inputs, Jenkins
results, Slack payload) and `tests/pr-report_breaks.sh`; real PR #66 run (section 17.1).

### 17.1 Real check – PR #66 @ 9249e0c (all chart stages as Jenkins runs them, in a copy of the repo)
RESULT: **INCOMPLETE** (exit 3, yellow): spec missing + new behaviour not proven (validator not run, piece 8b);
limitation: kubequery output changed in all 7 kubequery profiles (new `--disable_uptycs_protect=true` flag),
k8sosquery unchanged. Existing tests 442 passed / 16 known-bug skips; coverage passed; mutation 10/10 changed-line breaks
caught. Found while building: pr-checks.sh wrote `STAGE <s>:` only to the console (report said INCOMPLETE, not PASS) –
now also in `<stage>.log`. Tests: report 75/75, breaks 59/59 caught, pr-checks 46/46 (one flaky check fixed).

## 18. Piece 8b – validator + cluster scenarios in Jenkins (2026-12-18) – `ci/scripts/pr-prove.sh`

Two new stages after Mutation, only for a `CHART_BRANCH` build (decisions: my recommendations, taken while the user
was away – easy to change):
- **Validate** (tool image, no credentials): `pr-prove.sh validate` runs `validate-tests.sh` on main's chart code
  (`refs/chart-under-test/main`, with OUR tests – existing tests are the same on both sides) vs the PR's combined code,
  with the spec and the **reviewed** tests `ci/generated/pr-<N>/<chart>_test.yaml`. QA adds `[spec <kind> <n>]` to each
  test on review (`ci/generated/README.md` step 2); the validator stays strict. Unreviewed Generate drafts are not
  validated. Green = proved, red = rejected / weakened, yellow = gaps or cannot prove.
- **Cluster scenarios** (agent, parameter `CLUSTER_SCENARIOS`, default on): `pr-prove.sh scenarios` runs
  `cluster-scenarios.sh` with `ci/cluster-cases/pr-<N>/*.yaml`. `finally` removes this build's `helm-sc-b<N>-` clusters;
  `sweep-kind.sh` now also sweeps `helm-sc-*` clusters older than 6 h (same rules as `helm-e2-*`).
- **Origin** (`use-chart-branch.sh`): `origin: upstream` only when PROVEN – a branch of uptycslabs/kspm-helm-charts, or a
  PR whose head repo (public GitHub API, no login) is that repo AND whose head commit is the fetched one. Fork, other
  repo URL, deleted fork, API down / rate-limited, PR moved = `origin: fork` (fail closed) – fork code never runs on a
  cluster (SKIPPED = PASS WITH LIMITATIONS).
- Nothing to run → the reason is written (`validate/skipped.txt`, `cluster-scenarios-skipped.txt`) and the report shows
  it: no spec / no reviewed tests = INCOMPLETE with what to do; no chart change / no scenarios = nothing to prove.
  Old result files are removed first (no stale PASS); a tool that exits 0 without its result file = exit 2 (yellow).
- ~~Still required (decision 2 + piece 8): an AI plan~~ – no longer required since C2 (2026-12-20): validator PASS is the proof.
- Note: PR code runs in privileged kind containers on the agent (as Fresh install does) – section 7 recommends an agent
  without credentials for PR-code stages.

### 18.1 Real check – PR #61 through Chart branch → Spec → Validate → Cluster scenarios → report
PR #61 is merged, so its situation was rebuilt from a local mirror: main = upstream main just before the merge
(cbe5524), branch = the PR's head (d5fabbe); `REPO_SLUG` (test-only setting) made origin "upstream" so the scenario
really ran on kind – the real PR #61 came from a fork, so Jenkins would SKIP its scenario (PASS WITH LIMITATIONS).
Reviewed tests (scratch only, not committed): 3 tagged tests; spec edge 1 (Protect sidecar) left untested on purpose.
Result: validator GAPS (3 accepted, breaks 8/8 caught + 4 no output change, block sides 4/4, promises 3/4 – the GAP
names edge 1, existing 442 → 442, 0 changed); scenario PROVED on kind (main: command/args null, PR: as given), no cluster
left; report INCOMPLETE (gap + no AI plan; the other chart stages were not run in this rebuild).
Three real bugs found by this run – each now has a test and a break:
- validator: with the real suite (~440 tests) the test meanings were too big for a command line ("Argument list too
  long"): check 8 errored and – worse – check 7 SILENTLY found no duplicate. Now through files; a check 7 failure is an
  error. Test `[dup][big]` (1500 tests) fails on the old validator, passes now.
- pr-prove.sh: main's side had no `ci/`, so every existing test reading `../../../ci/values-profiles` looked CHANGED (175).
- validator check 8: a values file of the chart itself (`../gke-values.yaml`) that the PR changes made 19 untouched gke
  tests look CHANGED; chart files now count by path in check 8 (tests/ and ci/ files still by content).

## 19. Piece 7 – AI drafts by a Claude cloud agent, option 2 (2026-12-20) – `ci/ai/`
Why option 2: three one-time diagnostic cloud runs (2026-12-20) showed the cloud session cannot use the GitHub API for
uptycslabs (403 from the session proxy), cannot run docker (no daemon) and cannot download helm (blocked). Fetching the
tool binaries another way was refused by the cloud session's safety check – that route is closed, not retried.

```
Jenkins Helm-PR-watch  --reads-->  uptycslabs open PRs (1 API call, as before)
                       stage "AI queue": ai-queue-export.sh -> fork branch ai-queue (queue/pr-<N>.json)
cloud agent (started by Helm-PR-watch stage AI agent) --reads--> our fork only: ai-queue + helm-automation
                       --writes--> spec + tests by hand -> ai-draft-guard.sh -> push claude/ai-tests-pr-<N> (no PR; QA gets a review link)
Helm-AI-draft-check    --checks--> claude/ai-tests-pr-* in the tool image (guard, check-spec, validate) -> QA reviews
```

Built + committed 54d1dd7: `pr-watch.sh` keeps the validated PR list (`.cache/pr-watch/pulls.json`, no second API
call); `ai-queue-export.sh sync` (orphan branch, commits only on change, never force, token via credential helper);
Helm-PR-watch stage **AI queue** (last stage, `AI_QUEUE` on, yellow if not updated); `ai-draft-plan.sh` reads the
queue; `ci/ai/draft-tests.md` uses no docker / helm (2026-12-21: no draft PR any more – only the branch push, see DECISIONS).
Proof: ai-queue-export tests 21 + breaks 30/30, ai-draft tests 47 + breaks 61/61, pr-watch tests 30 + breaks 36/36;
quick self-test tier 33/33 GREEN (2026-12-21).

**Draft check + event start (built 2026-12-21, replaces the hourly schedule):**
- Helm-PR-watch runs 3 times a weekday (~09:00, ~12:00, ~15:00 IST) instead of every 10 minutes (PRs come 1-3 a month);
  Build Now any time. Its build title starts with the colour's meaning in plain words.
- Stage **AI agent** (last): `ai-agent-fire.sh plan` runs the agent's own planner; a PR that needs a draft and was not
  started for this commit -> `fire` = POST to the task's API trigger with `Draft ONLY PR #<N>` (the agent then runs
  `ONLY=<N> ai-draft-plan.sh`, so one stuck PR cannot block newer ones). Remembered only after the API accepted it;
  failures yellow + retried; started but no draft: a note for 2 h, then yellow (`AGENT_REFIRE=<N>` to retry). The token
  (credential `claude-ai-drafts-fire-token`) reaches curl on stdin, only after the exact URL and the unchanged script
  were checked. The task has **no schedule**: no empty runs.
- Stage **AI drafts**: a new commit on `claude/ai-tests-pr-<N>` -> starts **Helm-AI-draft-check** (`DRAFT_PR`,
  `DRAFT_SHA`); safety net weekdays ~18:00 IST; by hand `DRAFT_PR=<N>`. The check runs OUR guard (base = the draft's
  parent, which must be in helm-automation's history), copies only the draft's new files onto the current
  helm-automation, `pr/<N>` charts, Spec check + Validator: READY / SUPERSEDED (green), GAPS / CONFLICT (yellow),
  BROKEN / REJECTED / ERROR (red), each with its next step in plain words, Slack when a draft was checked.
- Proof: see DECISIONS "Piece 7 – draft check + event start".
- **Changed 2026-12-22:** the watcher runs once a weekday (09:00 IST); the draft check is started together with the agent
  and waits for the draft; approval by push with 3 Slack messages; late approvals started by the watcher (DECISIONS
  "Piece 7 – approval flow", JENKINS_SETUP 14a).

Left before the task is switched on: token + fire URL (JENKINS_SETUP 10b, test 10c), job Helm-AI-draft-check (14),
first live Helm-PR-watch run creates `ai-queue`, remove the task's schedule and un-pause it, review the first draft.
