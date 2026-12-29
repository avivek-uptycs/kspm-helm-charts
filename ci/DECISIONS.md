# Helm Automation – Decisions (Step 1)

| # | Decision | Value | Status |
|---|----------|-------|--------|
| 1 | Charts in scope | `k8sosquery` and `kubequery` (both from the start) | Decided |
| 2 | Where it runs | **Jenkins only** – all automation (fast checks on every PR, test-cluster runs, nightly). Existing GitHub Actions lint workflows to be retired once the Jenkins check is required on `main`; chart release workflow stays as-is until decided otherwise | Decided |
| 3 | Image tags | Never hardcoded. Jenkins parameters `K8SOSQUERY_IMAGE`, `KUBEQUERY_IMAGE` for cluster runs. Snapshots and profiles use a fixed fake "newest" version tag: `uptycs/k8sosquery:9.9.9.9`, `9.9.9.9-Uptycs-Protect`, `uptycs/uptycs-kubequery:9.9.9` (changed in Step 4: a non-version tag like `ci-test` silently turns off version-gated features such as the Protect sidecar and GOMEMLIMIT) | Decided |
| 4 | Kubernetes versions validated | Jenkins parameter `K8S_VERSIONS`, default `1.29.0 1.33.0`. Revisit at the end | Decided (default) |
| 5 | Approvers for generated tests/snapshots | Whoever runs the pipeline for the PR reviews and approves. No CODEOWNERS / chart-owner approval. Safety comes from the pipeline: existing tests cannot be edited or deleted without the run failing | Decided |
| 6 | Merge strategy | Merge commits (existing). Bisect walks `--first-parent` so each step = one PR | Observed |
| 7 | Helm version | **v3.22.1** (latest Helm 3), pinned in `ci/tool-image/Dockerfile` with all other tool versions. Laptops should match | Decided |
| 8 | Tool image | `bparekhuptycs/kspm:helm-ci-tools-1.0` (public QA Docker Hub repo, shared with product images – always use the `helm-ci-tools-<ver>` tag prefix). **1.1** (E1) adds kubectl v1.30.14 + helm 4 v4.3.2 as `helm4` (both sha256-checked) and flock; render stages unchanged (full regression green with 1.1, pushed 2026-12-14, digest `sha256:c5e7cdf9d4cc…`); Jenkins default since E1. Rebuild: `docker build --network=host -t kspm-helm-ci:local ci/tool-image` | Decided |
| 9 | Jenkins agents | Can run Docker and pull from Docker Hub (confirmed 2026-11-25) – pipeline runs inside the tool image | Decided |

## Test authoring and generation (agreed design)

Principle: **AI generates the test implementation; it never decides expected behaviour.** The developer's spec defines correctness.

| Role | Responsibility |
|---|---|
| Developer (PR author) | Adds a structured spec file `specs/pr-<N>.yaml` to the PR (the pipeline runner writes it for fork PRs if missing) |
| Rule-based generator | Deterministic cases per new values key: configured → rendered, unset → not rendered, schema-invalid → rejected |
| AI generator | Interactions, conditional logic, node-group behaviour, feature-specific edge and negative cases |
| Pipeline | Validates generated tests (checks below) |
| Pipeline runner (QA/engineer who triggers the run) | Mandatory review and approval; hand-written cluster tests for high-risk features (webhooks, IRSA, Protect) |

### Spec file (mandatory for chart behaviour changes; incomplete specs are rejected, never filled in by AI)
**Changed in D3 (2026-12-04):** the spec is written by QA (pipeline runner) as `ci/specs/pr-<N>.yaml` on helm-automation, not by the developer in `specs/` – see "PR spec file (D3)" below. Final format: `ci/specs/README.md`.
```yaml
pr: 70
jira: CON-1234
type: feature            # feature | bugfix | regression | refactor
charts: [k8sosquery]
values_keys: [k8sosquery.priorityClassName]
expected_behavior:
  positive: ["configured value appears in DaemonSet pod spec"]
  negative: ["empty value does not render the field"]
  edge:     ["applies to node-group DaemonSets"]
```
After merge the spec doubles as the feature catalog entry.

### Validation checks
| Check | Rule |
|---|---|
| Baseline check by type | feature: new tests fail on main, pass on PR · bugfix: fail on pre-fix baseline, pass on PR · regression: pass on both · refactor: pass on both **and snapshots unchanged** |
| Spec coverage | Every spec line maps to at least one test |
| Values-key coverage | Every changed/new values key is referenced by a test |
| Targeted mutations | Derived from spec lines and frozen before generation (script for simple ones, AI-proposed + runner-approved for feature-specific ones). AI may only add tests, not alter assertions or mutations. Max 3 rounds; survivors reported to the runner as gaps |
| Existing tests untouched | Generated changes may only add files |

### Delivery
- Pipeline always validates PR + generated tests together in an isolated workspace, so the merge verdict is valid regardless of where files end up.
- Internal PRs: generated tests published as Jenkins artifact/patch; the pipeline runner applies them to the PR branch before merge.
- Fork PRs: no pushes to contributor branches; on merge, a bot opens a test PR against `main` for the pipeline runner's approval.

### Operational rules
- Generate once (on spec add/change) and commit; never regenerate on every run.
- Pin the AI model version; archive prompt and output per PR; enforce time and cost limits.
- Claude API usage from Jenkins requires company approval and an API key in Jenkins credentials (pending).

## Repo layout (Step 3)

All automation lives in this repo (option A), developed on branch `helm-automation`; `main` is untouched until a reviewed PR is merged. The branch is kept current by merging `origin/main` into it whenever PRs land on main.

| Path | Contents |
|---|---|
| `charts/<chart>/tests/` | helm-unittest tests + `__snapshot__/` (must sit inside the chart; excluded from packages via `.helmignore`) |
| `ci/tool-image/` | CI tool image Dockerfile |
| `ci/values-profiles/<chart>/` | Sample values files to render/test with (Step 4) |
| `ci/scripts/` | Pipeline scripts (Step 6+) |
| `specs/` | Per-PR spec files `pr-<N>.yaml` (Step 9a) |
| `Jenkinsfile` (root) | Pipeline (Step 6) |

## Values profiles (Step 4)

13 profiles in `ci/values-profiles/` (7 k8sosquery, 6 kubequery), listed in `profiles.yaml`. Each profile has at least one check in `charts/<chart>/tests/profiles_test.yaml` proving its feature renders.

| Finding | Consequence |
|---|---|
| OpenShift is detected via `.Capabilities` (no `lookup`) | Simulated offline with `--api-versions security.openshift.io/v1 --api-versions config.openshift.io/v1`; OpenShift namespace is only used when installing into `default`, so OpenShift profiles render with namespace `default` |
| kubequery Gatekeeper CRD and compliance rule config use `lookup` | Offline rendering only covers the "not in cluster" case; "already in cluster" case must be tested on a real cluster (Step 14) |
| `serviceAccount.create/name` exist in values but no template uses them | Not covered by profiles; candidate for cleanup in a separate PR |
| `namespace.yaml` (both charts) looks up the literal string `".Values.namespace"` | Pre-existing bug, only affects installs into `default`; fix in a separate PR |
| `imagePullSecrets` is a single secret name (string), not a list | Profiles use a string |

## Unit tests (Step 4, extended)

helm-unittest suites in `charts/<chart>/tests/*_test.yaml`: **195 passing + 6 known-bug tests skipped** (k8sosquery 9 suites, kubequery 7 suites). Covers every template and values key with positive, negative (error message) and edge cases.

Test-writing rules (apply to all future and generated tests):
- Name format `[area] <customer situation> -> <expected result>`.
- Comment above each test: `Customer:` situation, `Expect:` result + why it matters, `Repro:` exact `helm template ...` command.
- Expected behaviour comes from documented intent, not current output. Confirmed bugs go in `known_bugs_test.yaml` with the CORRECT expectation and `skip:`; removing `skip` after the fix turns them into regression tests.
- Before a step is done: full regression run + mutation check (inject template mistakes, every one must make a test fail). Step 4: 26/26 mutations caught.

### Known chart bugs found (not fixed; each has a skipped test)
| # | Chart | Bug | Customer impact | Severity |
|---|---|---|---|---|
| 1 | kubequery | AKS Event Hub key, AKS connection string and GKE service-account key are copied into ConfigMap `kubequery-config` flags in plain text | Anyone who can read ConfigMaps can read cloud credentials | High (security) |
| 2 | k8sosquery | Image from a registry with a port (`host:5000/...`) is read as version 0 -> nginx CA mounted at old path `/etc/osquery` | osquery cannot verify Uptycs TLS; no data | High |
| 3 | kubequery | Same registry-port parsing bug -> GOMEMLIMIT/GOGC not set | Possible OOM kills on large clusters | Medium |
| 4 | kubequery | EKS + IRSA + commonAnnotations -> ServiceAccount has two `annotations:` keys (invalid YAML) | Install fails or IRSA role silently lost | Medium |
| 5 | kubequery | Gatekeeper on + commonLabels -> gatekeeper Service has two `labels:` keys (invalid YAML) | Install fails or gatekeeper label lost | Medium |
| 6 | k8sosquery | env values not quoted -> `"4"` becomes number 4 | Kubernetes rejects the DaemonSet | Medium |
| 7 | both | `namespace.yaml` looks up the literal string `".Values.namespace"` (introduced by PR #11, whose intent was the opposite). Reproduced offline in D5 2026-12-04 with a faked cluster (`kubernetesProvider`): skipped test in both `known_bugs_test.yaml` fails today, passes with the lookup fixed. **Confirmed on a real API server 2026-12-14** (kind, Kubernetes 1.30.10, Helm 3.22.1 and 4.3.2, both charts): namespace already there -> install fails; same chart with the lookup fixed (`.Values.namespace` without quotes) installs | Install into `default` fails with "Namespace \"uptycs\" ... exists and cannot be imported into the current release: invalid ownership metadata" when the namespace already exists (pre-created by the customer, or left over) | Medium (was Low: confirmed, blocks the install) |
| 8 | kubequery | NOTES.txt prints admission controllers "Enabled" when Protect is off (webhooks are not created) | Customer believes images are being checked when they are not | Medium |
| 9 | both | OpenShift `SecurityContextConstraints` leaves out `priority`, `defaultAddCapabilities`, `requiredDropCapabilities` (required in OpenShift's own CRD, openshift/api). Found by schema check (B4) 2026-11-27; listed in `ci/schemas/known-failures.yaml` | Install on OpenShift 4 likely fails with "Required value" – needs confirming on a real OpenShift cluster | High (if confirmed) |
| 10 | kubequery | The 19 default `ComplianceRule` objects get no `commonLabels`/`commonAnnotations` (values.yaml says they go on "all created resources"). Found in D2 2026-12-04; skipped test in `known_bugs_test.yaml` | Policy tools requiring labels flag/block the rules; label-based cleanup misses them | Low |
| 11 | kubequery | Secret `webhook-server-tls` (every install), both `ValidatingWebhookConfiguration`s and the Gatekeeper `ConstraintTemplate` CRD get no `commonLabels`/`commonAnnotations` (values.yaml: "all created resources"; PR #48 never touched `validating-webhooks.yaml` or the CRD template). Found in D5 batch 4 2026-12-06; 3 skipped tests in `known_bugs_test.yaml` (one also needs Bug #5 fixed), each checked both ways (fail today, pass on a fixed copy) | Same as #10: policy tools flag/block them, label-based cleanup misses them | Low |
| 12 | kubequery | The kubequery agent re-applies the default ComplianceRules with its own (tenant) text as field manager `kubectl-client-side-apply`, forcing ownership of `.reason` and `.spec.rego`. Helm 4 uses server-side apply, so the next `helm upgrade` stops with "Apply failed with 2 conflicts: conflicts with kubectl-client-side-apply: .reason, .spec.rego". **Proven read-only on the QA cluster 2026-12-14** (E3 step 1b): `managedFields` show `helm` owns nothing in `spec`, the agent owns `spec.rego` (written 2 s after Helm's forced revision 3); the rule from revision 3 applied as field manager `helm` with `kubectl apply --server-side --dry-run=server` -> exactly that conflict (nothing saved, history unchanged). Same error as the QA team's failed revision 2. Root cause of the text difference: bug #13 | Every `helm upgrade` of kubequery with Helm 4 fails unless the customer adds `--force-conflicts` (Helm 3 uses client-side apply: not affected) | High for Helm 4 users |
| 13 | kubequery | Default rule N032 `compliance-rule-automount-service-account-token` (`compliance_rule_default_config.yaml`): title says "should be set to **false**", but the rego flags pods where `automountServiceAccountToken` is not **true** and the reason says "should be set to true". So it flags pods that turned the token off (the safe setting) and misses pods that set it to true. The text the agent writes from the tenant has the correct check (`not ... == false`, "is set to true by default, if not explicitly specified as false"). Seen in the `kubectl diff` of E3 step 1b, 2026-12-14 | Wrong NSA finding until the agent overwrites the rule (seconds after install, and again after every forced Helm 4 upgrade); agentless or offline clusters keep the wrong rule; the difference causes #12 | Medium |
| 14 | kubequery | **Jira [CON-7594](https://uptycsjira.atlassian.net/browse/CON-7594)** (raised 2026-12-15). Protect + Gatekeeper on: `templates.gatekeeper.sh_constrainttemplate.yaml` renders the Gatekeeper ConstraintTemplate CRD only when `lookup` does NOT find it, and has no `helm.sh/resource-policy: keep`. Install: CRD absent -> Helm creates it. **Next upgrade: lookup finds the chart's OWN CRD -> not rendered -> Helm deletes it**, and with it every ConstraintTemplate (and the constraints built on them). The upgrade after that creates it again (empty) – it flips on every upgrade. **Proven on kind 2026-12-14** (Kubernetes 1.30.10): install -> CRD managed-by Helm + a ConstraintTemplate; `helm4 upgrade --reuse-values` (same chart, same values) -> CRD and template gone; 2nd upgrade -> CRD back; 3rd upgrade with Helm 3 -> gone again. Control: CRD installed by the customer's Gatekeeper before (not Helm-owned) -> kept, template kept **Confirmed on GKE with real enrollment 2026-12-15** (cluster ops-2424-qa-osquery, Helm v4.3, chart 1.3.5, release in `default`): CRD in manifest rev 1..4 = 1, 0 (upgrade failed on bug #12, nothing deleted), 0, 1; GKE audit log: `customresourcedefinitions.delete` of the CRD at 09:47:36 by the user running rev 3's `helm upgrade`; CRD now has creationTimestamp 09:50:24 (re-created by rev 4, not the 09:40 install object). Why it can look like "Helm does not delete": after the next upgrade the CRD is back – only the new uid/creationTimestamp and the lost ConstraintTemplates show it | Customers with Protect + Gatekeeper lose all Gatekeeper policies on every second `helm upgrade` (silent, exit 0); if the customer runs their own Gatekeeper after the chart created the CRD, the upgrade deletes Gatekeeper's CRD too | High |
| 15 | k8sosquery | Q8 made real: image tag without a version (`latest`) -> nginx CA mounted at the OLD path `/etc/osquery` (read-only); the 5.12.2.7+ image's start script then cannot create `/etc/osquery/cert` and cannot copy the CA (`cp: can't stat '/etc/osquery/cert/ca.crt'`) but still starts osqueryd with `--tls_server_certs=/opt/uptycs/osquery/etc/ca.crt`. **Proven on a NEW kind node 2026-12-15: that file does not exist.** Same mechanism proves the impact of #2 (registry with a port) | osquery cannot verify Uptycs TLS -> no data, while the pod is Running 1/1 with 0 restarts; on a node that had an earlier install the STALE CA is used (hostPath survives uninstall), which hides it | High (if `latest` is supported – Q8) |
| 16 | k8sosquery | Proxy (`configmap.data.local_proxy`, PR #18, also per node group): the chart puts it in the ConfigMap file `osquery.local_proxy`, but the image's start script reads `/etc/osquery/flags/osquery.proxy` (every image checked: 5.12.1.11 of June 2024 – current when #18 was merged –, 5.22.1.14, 5.23.1.31). **Proven on kind 2026-12-15**: chart as is -> `cat: can't open '/etc/osquery/flags/osquery.proxy'`, node `.local_flags` = `proxy_hostname=` (empty); control (same chart, file renamed `osquery.proxy`) -> `.local_flags` = `proxy_hostname=proxy.example.svc.cluster.local:3128`, proxy in osquery's logs. Unit tests/snapshots only see the file name, never the image | A customer who must go through a proxy sets `local_proxy`, install is green, but osquery never uses the proxy -> no data reaches Uptycs (silent) | High |

### Other observations (questions for chart owners, no test yet)
- k8sosquery on OpenShift: if a customer sets `tolerations: []`, the OpenShift infra toleration is also dropped.
- kubequery `disableTables` only applies when `cloudProvider: Openshift`, though values.yaml describes it generally.
- kubequery IRSA only works with `cloudProvider: EKS` (exact case); `eks` is silently ignored. `cloudProvider` is not documented in values.yaml.
- kubequery writes `--gatekeeper_audit_interval` twice in the flags.
- GKE values mount the node's `/home/kubernetes/bin` read-write.
- Not deterministic for snapshots (Step 5): kubequery hostname when unset (uses current time) and webhook TLS certs (generated on every render).
- kubeconform schema download is slow/flaky – solved in B4 (cache + pinned schemas + time limit).
- kubequery `deployment.spec.containers.livenessProbe` is not declared in kubequery values.yaml (only a comment points to the KB article), unlike k8sosquery `livenessProbe: {}`; the template also only supports an `exec` probe. Found in D5 (spec pr-6 cannot list the key).
- `nameOverride` / `fullnameOverride` (from `helm create`) change no resource name in either chart; k8sosquery values.yaml still says "Override the release's name". Agreed 2026-12-04: fixed names are intended – suggest chart owners remove the two keys or reword the comment. Guarded by `name_override_test.yaml` in both charts (D2).
- kubequery GOMEMLIMIT/GOGC (#37) are only set when the image tag starts with a plain `X.Y.Z` number: tags `latest`, `v5.2.6`, no tag, or a digest (`@sha256:...`) get NO Go memory settings and no warning. Intent ("version >= 5.0.6") does not say what to do then – question for chart owners. Found in D5 batch 3 (2026-12-06). (Registry with a port is Bug #3.)
- kubequery on OpenShift with `disableTables: []` renders an empty `--disable_tables=` flag instead of leaving it out. Effect on kubequery unknown. Found in D5 batch 3.
- kubequery `--disable_tables` needs `cloudProvider: Openshift` in exactly that case; `openshift` / `OpenShift` still get `--cloud_provider=...` but keep the kubernetes_crds table on (same exact-case pattern as IRSA/EKS). Found in D5 batch 3.
- k8sosquery `daemonset.dnsPolicy` and `daemonset.protectInspector.minImageVersion` are used by the templates (and tested) but NOT declared in values.yaml / gke-values.yaml – customers cannot discover them. Found by the spec check in D5 batches 5/6 (2026-12-06).
- kubequery ClusterRole: `get`/`list` on ALL resources cluster-wide (includes Secrets) and create/update/patch on CRDs, Gatekeeper constraint templates/constraints, Uptycs rules and compliance rules even when Protect is off; no `delete` anywhere. Question for chart owners (least privilege). The exact rule list is now guarded by a unit test – any RBAC change turns it red for review. Found in D5 final batch.
- Neither chart restarts its pods when only a Secret/ConfigMap changes (no checksum annotation on the pod template): a customer who rotates the nginx CA or enroll secret with `helm upgrade` keeps the old one until the pods restart. Seen on kind 2026-12-14 (E2 trial). Question for chart owners.
- A Step-4 test claimed "commonLabels + commonAnnotations -> present on every kubequery resource" but listed only 7 templates; renamed to what it checks (Bug #11 covers the rest). A Step-4 comment called the ClusterRole "read-only inventory" – corrected.

## Snapshots (Step 5)

- One snapshot per profile: `charts/<chart>/tests/snapshots/<profile>.yaml` = full `helm template` output. Inside `tests/`, so `.helmignore` keeps them out of the chart package.
- `ci/scripts/check-snapshots.sh` re-renders and compares. Exact comparison decides pass/fail; `dyff` explains a failure by resource and field. `--update` rewrites them for intended changes.
- Non-deterministic output: kubequery webhook `tls.crt`, `tls.key`, `caBundle` (new `genCA` cert every render) are masked. kubequery hostname (uses current time when unset) is fixed because every profile sets `deployment.spec.hostname`. Verified: every profile rendered twice is identical after masking.
- Profile `chart-defaults` (one per chart) renders the chart's own values.yaml unchanged (kubequery: only hostname fixed), so a change to a DEFAULT, e.g. the default image tag, is caught. Every other profile overrides the image.
- `NOTES.txt` is not part of `helm template` output, so it is covered by unit tests (`notes_test.yaml`), not snapshots.
- The snapshot check has its own tests: `ci/scripts/tests/check-snapshots_test.sh` (21).
- Snapshots catch ANY output change, including ones unit tests do not assert on; unit tests explain WHY a behaviour matters. Both are needed.

## Schema validation (B4)

- `ci/scripts/validate-schemas.sh` renders every profile and runs `kubeconform -strict` for every version in `K8S_VERSIONS` (default `1.29.0 1.33.0`, Jenkins parameter). Catches misspelled fields, wrong types, missing required fields, API versions removed in newer Kubernetes – without a cluster.
- Schema cache in `.cache/kubeconform` (`SCHEMA_CACHE`, git-ignored). Cold run ~2.5 min, warm run ~7 s, works with no internet once warm. Jenkins should keep this folder between builds.
- Non-standard kinds: OpenShift `SecurityContextConstraints` schema pinned in `ci/schemas/` (source + sha256 in its README), looked up BEFORE GitHub – a GitHub 404 lookup hung for 137 s once.
- Not schema-checked, visible as "Skipped: 1": Gatekeeper `CustomResourceDefinition` (kubeconform hangs on its self-referencing schema) and GKE `AllowlistSynchronizer` (no public schema). The real API server checks them in Phase E. `-ignore-missing-schemas` is never used: a new kind without a schema fails.
- Time limit per profile/version (`CHECK_TIMEOUT`, 120 s) so a hanging download fails clearly instead of blocking the job.
- Known chart bugs: `ci/schemas/known-failures.yaml` (user decision 2026-11-27). Entry matches the EXACT error text (kubeconform puts all problems of a resource on one line, so a new mistake changes the text and fails). Each entry needs bug id, jira, owner, review_by; an entry that no longer matches fails the check ("delete it"); a passed review date prints a warning.
- Tests: `ci/scripts/tests/validate-schemas_test.sh` (25). 5 deliberate script breaks all caught.

## PR pipeline (C1)

- `Jenkinsfile` (repo root) is thin: each stage runs `ci/scripts/pr-checks.sh <stage>` in the tool image via `docker run` (only needs Docker CLI on the agent; no Docker Pipeline plugin). Plugins needed: Pipeline + Git.
- Stages: Tool image (pull) -> Lint -> Unit tests -> Snapshots -> Schemas. A failing stage is red but later stages still run (catchError), so one build shows every problem. `ci-results/*.log` archived always. Build timeout 30 min.
- Lint = `helm lint --strict` per chart and per base values file used by a profile (values.yaml, gke-values.yaml). Replaces what the GitHub Actions `ct lint` did.
- Parameters: `K8S_VERSIONS` (1.29.0 1.33.0), `TOOL_IMAGE`, `DOCKER_RUN_ARGS` (e.g. `--network=host` where container DNS is broken).
- All checks for both charts on every PR for now; changed-chart detection + merge-result SHA = C2, PR comment = C3, JUnit = C4.
- Tested locally: `pr-checks.sh all` 20 s with warm cache; 15 tests incl. Jenkinsfile/stage consistency; 3 deliberate script breaks caught; Jenkinsfile shell command run by hand. Verified in real Jenkins 2026-11-27 (job kspm-qa-automation/Helm-automation, fork avivek-uptycs): green on helm-automation; red on a deliberate typo branch (unit, snapshots, schemas FAILED, lint PASSED, all stages ran).

## Testing developer branches (C2)

- Agreed 2026-11-27: CI stays on `helm-automation` (never merged to main). Developer branches are tested with job parameter `CHART_BRANCH` (+ `CHART_REPO`, default uptycslabs). Merged PRs are pulled into helm-automation (`git merge origin/main` + `check-snapshots.sh --update`).
- `ci/scripts/use-chart-branch.sh`: fetches branch + main, combines them in memory (`git merge-tree`, git >= 2.38 in the tool image), copies only `charts/<chart>/` (not `tests/`, not `.helmignore`) into the workspace. Nothing committed or pushed.
- Branch conflicts with main -> build FAILS before any check: "has NOT pulled the latest changes from main" + files + git commands (user decision). Behind but clean -> tested combined with latest main, note shown. Reason: real branch `add-resource-override-support` (28 behind) gave 54 misleading unit failures when tested as-is, and conflicts with main.
- Jenkins colours for a developer branch: lint/unit/schemas failure = red; snapshot difference only = yellow (UNSTABLE, review the diff). Snapshot difference on helm-automation itself stays red.
- Workspace: `git clean -ffdxq -e .cache/` at build start, plus the script deletes old chart files before copying, so nothing leaks between builds.
- Coverage gap found while testing (for Phase D): no unit test checks kubequery `terminationGracePeriodSeconds`; changing it is only caught by snapshots.
- Verified in real Jenkins 2026-11-27 (commit 3bdf7b4): empty CHART_BRANCH -> SUCCESS (Chart branch skipped); `add-resource-override-support` -> FAILURE at Chart branch with the "pull main" message, later stages skipped; `main` -> SUCCESS "up to date"; fork branch with grace 10->30 -> UNSTABLE, only Snapshots differ (7 kubequery profiles, 10 -> 30).

## Test reports (C4)

- Every stage writes JUnit XML to `ci-results/junit-<stage>*.xml`; Jenkins `junit` step (post always) shows them as "Test Result" with per-test history. 262 test cases on a clean run at C4 (343 after D2): lint 3 (chart x values file), unit 214 (helm-unittest's own JUnit, one file per chart), snapshots 15 (one per profile, failure text = dyff diff), schemas 30 (profile x K8s version).
- Known bugs are SKIPPED with the reason (unit: 7 `skip:` tests; schemas: "known chart bug #9 (jira, owner)"); a stale known-failures entry is a failed test `schemas.known-failures`.
- `skipMarkingBuildUnstable: true`: the stage colours (red/yellow from catchError) decide the build result, the report never changes it. Wrapped in try/catch so a Jenkins without the JUnit plugin still works (logs archived).
- A stage that fails without a report gets a placeholder failing test ("<stage> stage produced no test results" + log tail). helm-unittest skips the WHOLE chart on a broken test file and writes an empty report -> an extra failing test `unit.<chart>.(not run)` is added, so the Test Result page is never green while a stage is red.
- Bugs found by the C4 tests: bash 5.2 `${s//&/&amp;}` puts the matched text in place of `&` (patsub_replacement) -> invalid XML, fixed with sed; `ls a b*` fallback check overwrote real reports. yq is lenient by default – tests validate with `yq --xml-strict-mode`.
- Grouping: Jenkins splits a classname at its LAST dot into package and class. helm-unittest writes "<chart> | <suite>" (no dot), so the first Jenkins run (9dce0db) showed 204 unit tests under "(root)" and "NOTES.txt after install" as its own package "kubequery | NOTES". `junit_group` (lib/junit.sh) rewrites them to `unit.<chart>.<suite>` with dots in the suite name changed to "-".
- Developer branches: snapshot stage prints "OUTPUT CHANGED by branch ... review" (matches the yellow build) instead of "FAILED ... --update".


## Feature catalog (D1)

`ci/features/catalog.yaml` lists every customer-facing feature of both charts (52 on 2026-12-02: k8sosquery 28, kubequery 24), built by reading every PR on main – 19 merge-button PRs and 38 squash-merged "(#N)" commits, 57 PRs in total. 4 PRs change no chart behaviour (`not_features`: CI, README, lint fix, LICENSE).

| Decision | Why |
|---|---|
| One entry per **feature**, not per PR; a feature lists all PRs that added/changed it | Later PRs reshape earlier ones (node groups: #58, #59, #62); tests belong to the behaviour, not to a PR |
| Tests are referenced by test file + text in the test name (e.g. `[protect]`), matched literally | Our test names already carry an area tag; renaming/deleting a test makes `check-catalog.sh` fail, so a feature can never silently lose its tests |
| Coverage is computed by the script, never typed by hand: unit / snapshot only / none | A hand-written "covered: yes" goes stale |
| Known-bug tests do not count as coverage | They are skipped, so they check nothing until the bug is fixed |
| Every PR on main must be in the catalog (feature or `not_features`) | D6 will block PRs whose feature has no tests; that only works if every PR is catalogued |
| `MAIN_REF` missing = failure, never a skip | A silently skipped PR check would let uncatalogued PRs through |
| Jenkins stage **Catalog** (`pr-checks.sh catalog`), last stage | Runs on every build, shows as group `catalog` on the Test Result page (52 features; untested ones = skipped) |
| Catalog stage fetches `main` from uptycslabs (`MAIN_REPO`) into `refs/catalog/main`, not from `CHART_REPO` | Jenkins checks out only helm-automation from the fork; a developer fork's `main` may be old. Laptop: `MAIN_REF=origin/main` skips the fetch |
| Catalog failure: red on helm-automation, **yellow** when `CHART_BRANCH` is set | The catalog is our file – a PR merged to main but not catalogued is not the developer's fault |

Result 2026-12-02: 49 features unit-tested, 0 snapshot only, 3 not checked at all:
- `kubequery.compliance-rules` – default ComplianceRules are only created when the Compliance CRD is already in the cluster (`lookup`), so offline rendering never shows them; the CRDs in `crds/` are not in `helm template` output either. Needs a cluster (Phase E).
- `k8sosquery.name-override`, `kubequery.name-override` – `nameOverride`/`fullnameOverride` have no test and no profile.

Partial gaps (feature tested, one detail not): k8sosquery osquery flag values (#13/#14/#24/#26) and hostPath extra fields (#60); kubequery `terminationGracePeriodSeconds`, `--gatekeeper_audit_interval` (#21), ClusterRole rules; cluster-only cases (GKE Autopilot admission, OpenShift SCC bug #9, namespace lookup bug #7, Gatekeeper CRD already present). Full list: `ci/scripts/check-catalog.sh` "Known gaps".

## Reference tests (D2)

D2 wrote complete tests for the 3 features the catalog showed as "none". They are the example that the spec file (D3) and the rule-based generator (D4) will copy: header with what the feature does, then positive / negative / edge tests, each with Customer / Expect / Repro.

| Decision | Why |
|---|---|
| Features that use `lookup` (cluster state) are tested with helm-unittest's fake cluster (`kubernetesProvider`) | Offline `helm template` never finds anything, so without it the feature is never rendered in CI. Real install order (helm installs `crds/` first) still needs a cluster – Phase E |
| `nameOverride` / `fullnameOverride`: resource names are **fixed on purpose** (user decision 2026-12-04); tests guard that the overrides and the release name change nothing | Install scripts, docs and support use the fixed names; webhooks, RBAC binding and SCC refer to them; selectors cannot change on upgrade |
| Every new test file is mutation-checked: break the chart on purpose in a copy, the tests must fail | A test that passes on a broken chart protects nothing |

Files: `charts/kubequery/tests/compliance_rules_test.yaml` (8), `charts/k8sosquery/tests/name_override_test.yaml` (8), `charts/kubequery/tests/name_override_test.yaml` (8), +1 skipped known-bug test (Bug #10).
Mutation check 2026-12-04: compliance rules 10/10 breaks caught; name override 16/16. Two test weaknesses found and fixed on the way: Rego check matched `package filters` (now exact line); first label-break attempt produced invalid YAML (re-done cleanly).
Result: catalog coverage 52 unit / 0 snapshot only / 0 none.

## PR spec file (D3)

| Decision | Why |
|---|---|
| QA (whoever runs the pipeline) writes `ci/specs/pr-<N>.yaml` on helm-automation; developers and the PR template on main are unchanged (user choice 2026-12-04) | helm-automation is never merged to main and we have no write access on uptycslabs; works today without the chart owners |
| Jenkins parameter `SPEC_FILE`; stage **Spec** runs only when it is set, right **after Chart branch**, before Lint | Values keys added by the PR exist only in the developer branch's `values.yaml`, which Chart branch puts in place |
| Rejected spec = **red** | The spec is the explicit input of that run; D4 would generate wrong tests from it |
| Format: pr, jira (or `none`), type, title, charts, feature (catalog id), values_keys (per chart), expected_behavior positive/negative/edge | `feature` links the spec to the D1 catalog; `values_keys` drive the D4 rule-based generator |
| Required lists per type: feature = positive+negative+edge; bugfix = positive+negative; regression/refactor = positive | A bugfix must state the wrong output that must not come back; a refactor states what stays the same |
| Only `type: feature` may use a NEW catalog id (warning: add to catalog after merge) | bugfix/regression/refactor always change an existing feature – an unknown id is a typo |
| Values key check: the part before the first `[]` must exist in `values.yaml` (`daemonset.volumes[].hostPath`) | List items are often empty by default; the list itself must be documented |
| Duplicate keys rejected explicitly | YAML (yq) silently keeps only the last of two equal keys – half a spec would vanish without an error |
| Placeholders (`<...>`, TODO, TBD, `...`) and lines under 15 characters rejected; every problem reported in one run | A vague line cannot become a test; one run should show everything to fix |
| `jira: none` allowed | External contributor PRs (e.g. #60) have no Jira ticket – never invent one |

Example `ci/specs/pr-60.yaml` (bugfix, written after the fact). Not checked yet (left for D6): that `charts:` matches the charts the branch really changes.
Tests: `check-spec_test.sh` 31 (10/10 script breaks caught), `pr-checks_test.sh` +5 (spec stage, Jenkins order; 4/4 breaks caught after making the stage-order test exact). Found on the way: `ENVV+=` in pr-checks_test leaked into later tests – now reset per test.

## Rule-based test generator (D4)

| Decision | Why |
|---|---|
| **Auto-detect** where a key renders (user choice 2026-12-04): per values profile, render with a generated value (text `gen-marker-<n>`, true/false flipped, number +1, empty map `{gen-marker-<n>: gen-marker-<n>}`) vs. the key at its chart default, compare field by field | No extra spec work; covers every profile (node-group DaemonSets, OpenShift, GKE) automatically |
| The spec decides WHAT is correct, the generator only WHERE; output is a DRAFT reviewed by QA against `expected_behavior` | Generated tests describe current behaviour – only a human check against the spec makes them a spec check |
| Key that changes nothing in any profile = ERROR; list keys, list-item keys (`a[].b`), non-empty maps and values that break rendering = WARNING "write by hand" | The generator never invents list entries or guesses; a silent "0 tests" must not look like success |
| Baseline rendered twice per profile, **1 s apart**; leaves that differ are random and never asserted. If a profile sets the key itself, a separate baseline with the key at its chart default | kubequery webhook certs are random per render and the default hostname is `<cloud>-<unix seconds>`; first version asserted a timestamp (caught by the self-check) |
| Tests only for profiles where the key shows up somewhere NEW | No duplicate tests (priorityClassName: default + nodegroups + nodegroups-no-default, not gke/protect/openshift) |
| Self-check: the draft must pass on the charts it was generated from, else exit 1 "do not commit" | Catches generator limits, e.g. a value random only when the key is set |
| Generate ONCE: existing `ci/generated/pr-<N>/` never overwritten without `--force` | Reviewed/edited drafts must not be lost (design rule "generate once and commit") |
| Jenkins stage **Generate** after Spec: no committed tests -> draft to Build Artifacts + build **yellow**; committed -> Unit tests run them with ours (copied into `charts/<chart>/tests/` for the run only) | QA gets the draft from the run that tested the branch; nothing is pushed anywhere automatically |
| After merge: move the file to `charts/<chart>/tests/` and the catalog | Then it guards the feature on every build |

Not done yet (later D steps): "feature tests must fail on main" as an automatic check (shown by hand in `generate-tests_test.sh`), mapping each spec line to a test, schema-invalid values (charts have no `values.schema.json`).
Tests: `generate-tests_test.sh` 16 (generator breaks: 7/8 caught – removing the 1 s gap is only caught when renders cross a second boundary, not testable reliably); `pr-checks_test.sh` +5 = 31 (3/3 wiring breaks caught).

## Backfill of merged PRs (D5)

| Decision | Why |
|---|---|
| Values-key PRs first, batches of ~8 in PR order, one Jenkins run per batch (user choice 2026-12-04); PRs without a values key (flags, RBAC, NOTES, compliance rules, #1) in a later batch | The generator can test values keys; small batches keep each review readable |
| Expected behaviour only from documented intent: commit message, diff, values.yaml comments, READMEs (no PR text / Jira on the QA laptop). A line with no source is left out, not guessed; code that disagrees with intent -> bug | Same rule as D3: the spec decides what is correct |
| Spec describes the behaviour the PR's feature must have TODAY (later PRs may have extended it); `values_keys` must exist in today's values.yaml | Backfill specs guard the current charts; keys that existed only in the past cannot be tested |
| Reviewed generated tests of merged PRs go straight to `charts/<chart>/tests/pr<N>_<feature>_test.yaml` + catalog `tests:` (not `ci/generated/`) – PR #45 moved there too | Merged features must be guarded on every build, not only when `SPEC_FILE` is set |
| Spec lines the generator cannot cover (list keys, keys only working with another setting, values files other than values.yaml) get hand-written tests in the existing suites | Generator limits are known (D4); coverage must not depend on them |

Batch 1 (PRs #4 #6 #7 #8 #9 #10 #11 #12, plus #45 moved):
- Generated + reviewed: pr4_tags (2), pr6_probes (6), pr8_namespace (2, OpenShift profile – the only one installing into `default`), pr10_image-security-policy (2), pr45_priority-class (6 + 2).
- Hand-written: gke-values namespace string (#9), no `mountPropagation` in default mounts for values.yaml and gke-values.yaml (#12); 3/3 mutations caught (Bidirectional back in either file, namespace back to a map).
- Bug #7 (#11) reproduced offline in both charts (see bug table); the test's own mistake (suite-level `templates:` hid namespace.yaml) was caught by also running it against a FIXED chart copy – every known-bug test is now checked both ways.
- Already covered, no new test: #7 control-plane toleration (`scheduling_test` + node groups), kubequery liveness probe (#6), kubequery namespace (#8).
- Generator bug fixed: jq `@tsv` doubled backslashes, so a value with a newline (`osquery.tags: |`) was asserted as `\\n` and the draft failed its self-check. Now joined with a tab (fields are JSON, cannot hold a raw tab). New test in `generate-tests_test.sh` (17), fails on the old code.
- Spec line corrected in review: pr-10 edge "policy not used when the controller is off" had no source (the chart writes every `admissionControllerParameters` key into the flags) -> replaced by the documented NOTES text.

Batch 2 (PRs #15 #16 #18 #19 #21 #23 #28 #29):
- Generated + reviewed: pr18_proxy (2), pr19_configmap-name (8, incl. node-group ConfigMaps `<name>-large`), pr21_gatekeeper (4), pr28_openshift-namespace (2), pr29_image (6 – image passthrough; the version -> cert-path rule is covered by the 4 existing `[image]` boundary tests).
- Hand-written: Gatekeeper ConstraintTemplate CRD already in the cluster -> not created again (#21, faked cluster – closes the "needs a cluster" gap offline); `helm install -n security` -> every namespaced resource of both charts + SCC user + ClusterRoleBinding subject in `security` (#16 – before, only the DaemonSet was checked: the uptycs-secret could ignore `-n` unnoticed). 3/3 mutations caught.
- Already covered, no new test: #15 tolerations (both charts), #23 IRSA (`IRSA`/`cloudProvider` not declared in values.yaml -> spec has no keys).
- PR #29's own version compare was wrong (component-wise AND, e.g. 5.13.0.0 counted as old); fixed by PR #32 – the spec checks today's behaviour, history is not a bug.
- Generator bug fixed: a true/false key that only flips a word inside the long flags text produced a test with 0 asserts ("no asserts found" -> draft failed). Now such a test is dropped with a WARNING. New test in `generate-tests_test.sh` (18), fails on the old code.

Batch 3 (PRs #30 #31 #33 #34 #35 #36 #37 #38), 2026-12-06:
- All 8 specs checked against the chart code first – every spec line matches today's templates.
- Generated + reviewed: pr30_image-pull-secret (2 per chart), pr31_cluster-name (2), pr33_agentless (2), pr37_go-memory (2 – image passthrough only; the version rule is covered by the 4 existing `[version]` tests, the port case is Bug #3).
- Hand-written: private-registry image + pull secret together, both charts (workload uses the image, runs as the ServiceAccount that has the secret) (#30 edge); `cloudProvider=EKS` -> no `--disable_tables` (#38 negative). 9/9 mutations caught (pull secret dropped, other ServiceAccount name, disable_tables on every cloud, is_agentless hardcoded, hostname ignored, image hardcoded).
- Already covered, no new test: #34 / #36 GKE Autopilot (`gke_test` `[gke-autopilot]`, Protect sidecar off in `protect_inspector_test`) – `isGKEAutopilot` lives only in gke-values.yaml, so the specs have no keys; #35 cloud provider flag + pod label; rest of #31 (generated name, placeholder, NOTES) and #37 (version boundaries).
- Customer edge cases probed: Bug #3 re-confirmed (port in registry -> no GOMEMLIMIT); 3 new observations (tags without a plain version, empty `disableTables`, lower-case `openshift`) – see "Other observations", no tests until the intent is decided.
- Totals: unit 173 (3 skip) + 130 (7 skip); Jenkins expected 407 tests / 14 skipped.

Batches 4–6 + final batch, 2026-12-06 (user: write all remaining batches in one go, then one Jenkins run). Every PR merged
to main now has a spec (53 specs = 57 PRs minus #2 #3 #17 #51, which are not features).
- Batch 4 (#39 #40 #41 #42 #43 #44 #46 #48): generated + reviewed pr44_create-nginx-secret (2+2), pr46_compliance-tag (2),
  pr48_common-metadata (20 k8sosquery – every object in 5 profiles incl. AllowlistSynchronizer, node-group DaemonSets, SCC;
  16 kubequery – 2 removed because they hit Bugs #4/#5). Hand: kubequery pod still mounts the customer's nginx-secret with
  createNginxSecret=false; flag never spelled --disable-tables (#41). New Bug #11. #39/#40/#42 already covered.
- Batch 5 (#49 #50 #52 #54 #55 #58 #59): generated pr49_affinity, pr50_update-strategy, pr52_pod-annotations (6 each, incl.
  node-group profiles), pr54_probes (18), pr58_node-groups (4). Hand: gke-values + affinity; podAnnotations vs
  commonAnnotations kept apart; probe shell command with '||' exact; httpGet/tcpSocket probes passed through;
  requests: null removes requests (both charts); kubequery ephemeral-storage; group ConfigMap keeps the shared flags.
  Spec corrected in review: leaving out `requests` keeps the chart defaults (values merge) – only `requests: null` removes them.
- Batch 6 (#61 #62 #64): generated pr62_node-groups-disable-default (2), pr64_protect-inspector (2). Hand: custom osquery
  command/args + sidecar + node groups -> sidecar keeps /usr/bin/protect-insp.
- Final batch (#1 #13 #14 #20 #24 #25 #26 #27 #32, no values keys): exact osquery flag values (config_refresh=60,
  try_audit_based_events_first=false, ignore_network_home_directories=true) for values.yaml, gke-values.yaml and group
  ConfigMaps; resnotpresentcheck is boolean true on the 5 rules (no-psp, network-policy, resource-quota, limitrange, rbac);
  versions 6.0.0.0 and 5.12.10.0 -> new cert path; exact kubequery ClusterRole rules. Spec claim corrected in review:
  the ClusterRole is NOT read-only (see observation).
- Catalog gaps closed (offline-testable): osquery flag values, ClusterRole rules, PR #60 hostPath `type` (default + group
  DaemonSet), kubequery terminationGracePeriodSeconds, exact --gatekeeper_audit_interval value. Remaining gaps are
  cluster-only (Phase E) or known bugs – listed by name in the catalog.
- Generator fixes (each with a test in generate-tests_test.sh that fails on the old code – 21 tests now):
  (1) a value that REMOVES an object is named "-> NOT created: ..." / "-> still created: ..." (was "rendered in");
  (2) a self-check failure caused by a duplicate YAML key in the chart output says "CHART bug, not a generator bug";
  (3) when the chart refuses the key's default in a profile on purpose (`fail` message) it is a WARNING
      ("cover it with a failedTemplate test"), not an ERROR that failed the whole run.
- 19/19 deliberate chart breaks caught by the new hand tests (flags, version compare, hostPath, probes, annotations,
  sidecar command, group flags, RBAC delete, grace period, audit interval, resources, resnotpresentcheck, nginx mount,
  disable_tables spelling/cloud).
- Consequence for chart branches (C2): a change to an EXISTING value (e.g. grace 10->30) now fails a unit test that names
  it, not only the snapshots – QA confirms it against the PR's spec and updates the test with the reason. Only brand-new
  output (new feature) is snapshot-only (yellow). use-chart-branch_test.sh e2e split into these two cases.
- Totals: unit 251 (3 skip) + 160 (10 skip); Jenkins expected 515 tests / 17 skipped.

## Coverage measures (D5b)
Goal (agreed 2026-12-06): prove 100% coverage with numbers, not claim it – three measures, each with its own script,
tests and Jenkins stage; the only allowed gaps are named in `ci/coverage/exceptions.yaml` (cluster-only, known-bug,
equivalent, intent-question). Report only until all gaps are closed, then a gate. Full mutation run nightly + manual.

### Step 1 – values-key coverage (`check-coverage.sh keys`, stage `coverage`)
- A key counts as covered only when an ACTIVE test gives it a value DIFFERENT from its values.yaml default (setting the
  default proves nothing; skipped known-bug tests check nothing; setting a parent to null does not test the child).
- Lists are one key (set as a whole); a sub-key under an empty map (`podAnnotations.foo`) covers the map.
- Undeclared keys a template reads are part of the list (customers can set them).
- "No effect" detection follows helper calls: a key read only inside a `define` that no template (directly or via other
  helpers) includes changes nothing – the right test is a negative one, plus a question for the chart owners.
- First report (2026-12-06): k8sosquery 40/51 (78.4%), kubequery 48/54 (88.9%) – 17 gaps:
  - not changed by any test: k8sosquery `daemonset.containers.name`, cpu/requests of the osquery container and all 4
    sidecar resource values; kubequery `namespace` (value, not the release namespace), cpu/requests of the container.
  - no effect today: k8sosquery `serviceAccount.create/name/annotations`, kubequery `serviceAccount.create/name`
    (undeclared) – the `serviceAccountName` helper is never called; ServiceAccount names are fixed.
- New observations (questions for chart owners):
  - kubequery `webhook.caBundle` and `webhookServerTLS.crt/key` are declared in values.yaml but NO template reads them –
    the chart generates its own CA and certificate on every render (genCA in validating-webhooks.yaml). A customer who
    sets their own certificate is silently ignored.
  - `serviceAccount.*` in both charts has no effect (helper never called) – same family as nameOverride/fullnameOverride.
- Script bugs found while building it (each now guarded by a test): yq `path` counts from the top of the test file
  (every key looked uncovered – the pinned numbers catch this); yq `,` binds looser than `|`; bash `read` merges empty
  tab fields; `grep -q` in a pipe + pipefail gives random results.
- Tests: check-coverage_test.sh 22 tests; 13/13 deliberate script breaks caught. Jenkins: +105 test cases
  (coverage.keys.<chart>), 17 skipped (the gaps), stage green (report only).

### Step 2 – branch coverage (`check-coverage.sh branches`, same stage `coverage`)
- A block = one `{{ if }}` / `{{ with }}` / `{{ range }}` with its `else if` / `else`. COVERED only when ACTIVE tests
  take EVERY side: if true / every else if / else (or "condition false" when there is no else); with set / empty;
  range with items / empty. Skipped known-bug tests do not count (same rule as step 1).
- How (agreed 2026-12-07, no change to charts/): copy the chart twice, rename templates `.yaml` -> `.txt` (helm-unittest
  then shows the RAW text via matchRegexRaw), put text markers into every block of one copy, rewrite every active test
  (inputs unchanged, checks replaced by a never-matching matchRegexRaw per template, so every test prints its renders),
  run both copies, read which markers each test printed. A `{{ fail }}` stop counts for the blocks around it, placed by
  line AND column (a fail on the same line as its if).
- Accuracy guard – SELF-CHECK; the numbers are only reported when all hold, else exit 2 and the stage is RED even in
  report-only mode:
  - every rewritten test ran in both copies; no helm-unittest output the parser does not understand (an error inside an
    assert once silently dropped a whole template – now caught)
  - with markers removed, the marked copy renders exactly what the plain copy renders. Only noise is cleaned, the same
    way for both (`lib/branch-norm.awk`, unit-tested): whitespace-only lines and trailing spaces (`| trim` /
    `| indent` cannot reach whitespace next to a marker; helm-unittest hides trailing spaces), random webhook certs
    (`tls.crt`, `tls.key`, `caBundle` values, like the snapshots), a generated `<tenant>-<unix time>` name.
  - `{{ fail }}` stops only in tests that expect one (failedTemplate), at the same file:line in both copies.
- Not measured here, listed in the report (step 3 mutation testing covers them): blocks inside helpers whose output is
  used as a VALUE (`eq (include ..)`, `$x := include ..`, `with include ..`, `| fromYaml`, ...) and helpers they call –
  a marker would change the value. Found automatically (only plain printing, optionally `| nindent/indent/trim`, is safe).
- Dead code: blocks in helpers no template calls are NOT REACHED (same family as step 1 "no effect").
- PR runs with SPEC_FILE: the committed generated tests of that PR (ci/generated/pr-<N>/) are counted by the
  coverage stage exactly like the unit stage runs them (shared helper in pr-checks.sh; found by the end-to-end check
  2026-12-07 – before, a PR's own new tests would not have counted).
- Exceptions: `measure: branches`, `item: "<file>: <action text>"` (e.g. `"namespace.yaml: if ne .Release.Namespace \"default\""`)
  – file + condition, not line, so they survive edits above the block.
- Not supported (exit 2 naming file): `{{ block }}`, `{{ break }}`, `{{ continue }}`, an action containing `{{`.
- First report (2026-12-07):
  - k8sosquery 63/82 blocks (76.8%), sides 143/158 – 15 not covered, 4 not reached (fullname, labels,
    serviceAccountName helpers), 12 not measured (namespace, version, nodeGroupExpressions, affinity,
    protectInspectorEnabled, imageVersionAtLeast helpers).
  - kubequery 50/63 (79.4%), sides 110/120 – 8 not covered, 5 not reached, 4 not measured.
  - Notable: `namespace.yaml:1` (both charts) misses "install into default, namespace exists" = Bug #7 (skipped test);
    kubequery Gatekeeper webhook with release namespace `default` is never tested (`_helpers.tpl:98/101`); several
    "list empty" sides are impossible (inside `if len > 0`) -> candidates for `equivalent` exceptions, to be checked one
    by one in step 4.
- Script bugs found while building it (each now guarded by a test or the self-check): values files in tests/ lost in
  the copy; fail on the same line as its if not placed; template file `templates.gatekeeper...yaml` must be named
  `templates/<file>`; awk `exp` is a function name.
- Tests: check-coverage-branches_test.sh 27 tests (probe template with known blocks, both real charts pinned);
  27/27 deliberate script breaks caught. Jenkins: +161 test cases (coverage.branches.<chart>), 48 skipped (gaps,
  dead, not measured), stage green (report only). Runtime ~25 s for both charts.

### Step 3 – mutation testing (`check-coverage.sh mutations`)
Question: when the chart is broken on purpose, does a unit test notice? Steps 1–2 prove the tests REACH the code;
step 3 proves they CHECK its result.
- Design agreed 2026-12-07 (decisions A–C):
  - A: a break counts as KILLED only when a unit test fails. Snapshots would see almost any text change, so counting
    them would give ~100% and prove nothing; survivors are labelled instead: snapshot-only (the YAML of a profile
    changes), same-yaml (only formatting – probably equivalent), unseen (no profile output changes).
  - B: the 19 compliance rules (490 lines of Rego) and the Gatekeeper CRD (315 lines of schema) are broken per object
    (delete the document, change its kind, rename it), not line by line. Named gap: a change inside one rule.
  - C: Jenkins parameter MUTATION = changed (default: only lines the branch changed) | full (by hand, nightly later)
    | off. Report only for now.
- Kinds of break (lib/mutate.awk): if / else if forced true and false; with -> empty; range -> empty list;
  eq<->ne, gt<->ge, lt<->le, and<->or; `not` removed; `| default / quote / trim / required ...` removed; prefix
  `default D V` / `required "m" V` -> V; string "x" -> "x-mut"; number +1 (nindent/indent +2); true<->false; a plain
  line deleted; a plain `key: value` changed. Never inside comments, include/define names, `$x :=` lines, or helpers no
  template calls (that code never runs – step 2 reports it as NOT REACHED).
- Each break: applied in a worker copy (refused when the file does not hold the listed text at that offset), all
  tests run, file put back. Test fails -> chart still renders with default values? KILLED : INVALID (not scored – every
  test fails, proves nothing). All pass -> run again the other way (whole chart in one call): still passing =
  SURVIVED, else FLAKY (exit 2). Suite over MUTATION_TIMEOUT -> TIMEOUT (not scored).
- Trust: the baseline runs in EVERY worker copy with the exact command the breaks use (exit 2 if any test fails or the
  chart does not render with defaults).
- **helm-unittest v1.2.1 bug found:** `-q` / `--failfast` reports a failure in `name_override_test.yaml` on the
  UNCHANGED k8sosquery chart. The first prototype used it and showed 100% killed – false. Now the tool runs suites one
  by one itself and stops at the first failing suite (suite that killed the previous break first, then suites naming the
  template). Old (full run per break) and new runner gave identical results on all 1039 k8sosquery breaks.
- Exceptions file: fields are now separated by the ASCII unit separator, not "|". An item with "|" in it (`| trim`,
  `with include .. | fromYaml` – also possible for branches) was cut apart before. Empty list (`exceptions: []`) is
  read as no exceptions (yq prints an empty line for it).
- First report (2026-12-07, laptop 20 cores):
  - k8sosquery 603/1000 killed (60.3%) – 1039 breaks, 397 survived (319 snapshot-only, 29 same-yaml, 49 unseen),
    39 invalid; 195 survivors are single lines of the osquery flags list (configmapData) no test checks. 9.5 min.
  - kubequery 620/863 killed (71.8%) – 905 breaks, 243 survived (180 snapshot-only, 4 same-yaml, 59 unseen),
    42 invalid; most in validating-webhooks.yaml (73), SCC (34), configmap.yaml (31), deployment.yaml (25). 27 min.
  - Most survivors are deleted lines / changed fixed values: the logic is tested well, many fixed YAML values are not.
- Changed lines only (`MUTATION_BASE=<ref>`, Jenkins MUTATION=changed with the main the chart branch was merged with):
  breaks on template lines added/changed vs that ref; a break counts when ANY line it spans changed (a whole
  compliance rule, a multi-line condition); new template files git does not track yet (use-chart-branch.sh copies
  them in) count fully – `git diff` alone would miss them; removed lines are counted, not broken. Survivor labels
  compare with the CHANGED chart's own render, not the saved snapshots (the branch itself already differs from
  them, so every break would look snapshot-only). Nothing changed -> "nothing to measure", exit 0.
  Real check 2026-12-07, branch CON-7487: k8sosquery nothing to measure; kubequery 7 new lines -> 7 breaks, 3 killed,
  4 survived (NetworkPolicy resources/verbs lines and the --disable_uptycs_protect flag are checked by no unit test).
  43 s instead of ~37 min.
- Tests: check-coverage-mutations_test.sh 25 tests (probe chart with 17 breaks whose result is worked out by hand,
  invalid, timeout and flaky via a fake helm, baseline guards, exceptions/stale/gate, worker split, two real lines per
  chart, every break of both charts applies at its offset, breaks put back before the next, mutate.awk units).
  22/22 deliberate script breaks caught. Two first survived and got a stronger test: a break not put back (every test
  changed one file only -> two-file, one-worker test) and labels compared with the saved snapshots (every changed
  line's breaks changed the output anyway -> a changed line whose breaks change nothing must be "unseen").
- Jenkins (stage **Mutation**, after Coverage; `pr-checks.sh mutation`): parameter `MUTATION` = `changed` (default) |
  `full` | `off`. changed without CHART_BRANCH = no developer change = "nothing to measure" in seconds; changed with
  CHART_BRANCH = `MUTATION_BASE=refs/chart-under-test/main` (left by use-chart-branch.sh; missing -> red, never a
  silent "nothing to measure"); full = every template line (see the Jenkins numbers below). REPORT ONLY like Coverage: red only when the
  measurement itself fails (exit 2) or MUTATION is not one of the three. The stage prints the CPU count (one break per
  CPU at a time) so the run time on the agent can be explained.
- JUnit `junit-mutation.xml`: ONE test case per template file (`coverage.mutations.<chart>` / `<file>`): passed when
  every break is killed or a listed exception; otherwise skipped (report only) or failed (COVERAGE_GATE=1) with the
  counts and the first 5 problems in words (rest: "... N more in the stage log"). Per break would be ~1900 cases a run;
  per file keeps the page readable. Nothing to measure = one passed case saying so; off = one skipped case; NOT MEASURED
  = one failed case "measurement" – the report is never empty or green when no score exists.
- Timeouts: the old 30-min BUILD timeout would stop every full run. Now each step has its own limit (docker pull,
  Chart branch and every stage 30 min; Mutation 60 min changed / 240 min full) and the build has a 5 h backstop. Not
  `options { timeout(time: params...) }`: unsure a declarative option accepts a parameter value – a wrong guess would
  stop the pipeline from starting. `catchError` catches a step timeout, so a timed-out stage is red and the next
  stages still run.
- Tests: mutations 26 (+ JUnit per file / gate / nothing to measure / NOT MEASURED), pr-checks 38 (+ Mutation stage:
  nothing to measure / off / one changed line vs the main ref / survivor = still green / missing ref and MUTATION typo
  red; Jenkinsfile parameter, timeouts, stage order), junit-reports clean run 9 reports / 782 cases. 4/4 deliberate
  breaks of the new code caught.
- Jenkins confirmed 2026-12-07 (commit 6d7dded): CHART_BRANCH empty -> SUCCESS, 782 tests, 82 skipped, Mutation
  "nothing to measure"; CHART_BRANCH=CON-7487 -> UNSTABLE (only the intended snapshot change), Mutation 3/7 killed
  (same 4 survivors as on the laptop), 785 tests / 84 skipped. Found: (1) the single "nothing to measure" case had
  classname `coverage.mutations` -> Jenkins showed it under package `coverage`, real results under
  `coverage.mutations` -> now one case per chart, classname `coverage.mutations.<chart>` (783 tests on a clean run).
  (2) The agent has 5 CPUs and runs unit tests ~5.5x slower than the laptop (kubequery 46 s vs 8.3 s, k8sosquery 5.6 s
  vs 1.0 s); CON-7487 changed mode 184 s vs 27 s. Estimate for MUTATION=full there: ~3.5 h k8sosquery + ~10 h kubequery
  = ~14 h – over the 4 h limit. So: `full` stays an option but its description says not on this agent; full runs (step
  4, closing gaps) are done on a laptop (~40 min on 20 CPUs) or later on a bigger agent / nightly.

### Step 4 – closing every gap (2026-12-07/08)
Goal: every values key, every branch side and every break is either checked by a test or a listed exception with a
reason a reviewer can check (`ci/coverage/exceptions.yaml`). Done in batches, one commit, one Jenkins run.
- **Keys** (batch 1): new tests for every key no test set. Result: k8sosquery 51/51, kubequery 54/54 (0 exceptions).
  "Covered with no effect" (a test sets it, the output does not change): k8sosquery 5, kubequery 6 – asked in
  `ci/coverage/QUESTIONS.md` Q7.
- **Branches** (batch 2): tests for every side reachable with customer values; the rest are exceptions:
  dead helpers (fullname, labels, serviceAccountName – intent-question Q1–Q3), loops inside a "list is not empty"
  guard (unreachable), empty volumes / empty liveness command / volumeMount without mountPath (intent-question Q4–Q6),
  namespace lookup (known bug #7). Result: k8sosquery 67/67 blocks (15 exceptions), kubequery 53/53 (10 exceptions).
  Tool fix: a dead helper's condition used in `eq` was shown as NOT MEASURED instead of its exception (+1 test).
- **Mutations – decision A revised (2026-12-07, agreed with the user):** a break that only the snapshot check shows now
  counts as KILLED "by the snapshot check" (report: "N by a unit test, M by the snapshot check only (x YAML, y
  formatting)"). Why: ~500 survivors were fixed content (apiVersion/kind lines, flag lines, mounts) that every profile
  renders. The alternative was generated "golden" unit tests – a copy of the snapshots, regenerated and accepted the
  same way, so the same protection with two copies to update on every template change. The snapshot check compares
  text, so a formatting-only change ("same-yaml") is also caught. The comparison is with the UNCHANGED chart's own
  render (not the saved snapshots), as before. Only "unseen" breaks (no test, no profile output changes) remain
  survivors. Old decision A's worry ("counting snapshots gives ~100% and proves nothing") is answered by the split in the
  report: the unit-test number is still shown on its own.
- Mutations (batch 3): new tests for real logic gaps (resources, affinity merge, catch-all node group, version boundary
  with a suffix, NOTES first line, gatekeeper webhook name in another namespace, ...). Profile `nodegroups` now writes
  `local_proxy` as a `|` block (ends with a newline, like many customers) – the output is unchanged (the chart trims it)
  and a removed `trim` is now caught (helm-unittest itself cannot see it: its YAML reader drops leading empty lines and
  trailing spaces).
- Mutation exceptions (batch 5), each checked by hand: equivalent (deeper indent of a block under its key, "0" padding
  read as 0, extra empty document, range over nil), cluster-only (webhook certificate CN/SAN/validity – generated at
  random on every render; lookups of cluster-scoped CRDs), known bug #5 / #7, intent-question Q4.
- Tool fix: an exception item names a line by its TEXT, so one item can name several lines (`{{- toYaml . | nindent 4 }}`
  is on 10 lines). It was STALE as soon as one of them was killed; now only when EVERY break it names is killed (+1 test:
  same text on two lines). Accepted risk: a future survivor with exactly the same line text and break is covered by the
  same exception.
- New category `tool-limit` (a real difference helm-unittest cannot see – say which other check catches it); not used
  at the moment (the local_proxy case is now caught by the snapshot check).
- Final numbers (laptop, 2026-12-08, full runs with COVERAGE_GATE=1, both PASSED):
  - keys: k8sosquery 51/51, kubequery 54/54 (0 exceptions; 5 + 6 "covered with no effect" -> QUESTIONS.md Q7).
  - branches: k8sosquery 67/67 blocks (15 exceptions, 12 not measured), kubequery 53/53 (10 exceptions, 4 not measured).
  - mutations: k8sosquery 974/974 (630 by a unit test, 344 by the snapshot check), 26 exceptions, 39 invalid;
    kubequery 817/817 (633 + 184), 46 exceptions, 42 invalid; 0 survived, 0 stale (from 397 / 243 survivors in step 3).
  - Tool tests rewritten where they relied on "the real repo has gaps": each now makes its own gap (a new values key
    no test sets; a real test removed in the copy). All 11 script suites green; pr-checks 40 tests.
- **Gate switched on (batch 6):** Jenkins boolean parameter `COVERAGE_GATE` (default true) -> `-e COVERAGE_GATE=1`
  into the container; only an explicit false turns it off (the first build of a new job has no params -> gate on). With
  the gate, a gap / survivor / STALE exception is a failed test and Coverage or Mutation is red. On a developer branch
  (CHART_BRANCH, MUTATION=changed) a changed template line nothing checks turns Mutation red – the intended gate.
  Expected clean run: 810 test cases (3 lint, 271+167 unit, 15 snapshots, 30 schemas, 56 catalog, 105 + 161 coverage,
  2 mutation), 58 skipped (13 unit + 4 schema known bugs, 41 branch exceptions/not measured), 0 failures.
- Laptop note 2026-12-08: Docker containers on the laptop could not resolve DNS (`bad address
  raw.githubusercontent.com`) – the one schema test that downloads a new schema needs `docker run --network=host`
  there (Jenkins parameter DOCKER_RUN_ARGS does the same on an agent).

## Block chart changes without spec / tests (D6, 2026-12-08)
Plan exit criterion: "required check on main". Split into what the pipeline does (built) and what only a repo admin
can do (documented, `ci/JENKINS_SETUP.md` 4b – we have no admin rights on uptycslabs/kspm-helm-charts).
- Already covered by earlier steps: untested change -> Coverage / Mutation red (COVERAGE_GATE, D5b step 4); incomplete
  spec -> Spec red (D3); drafts not committed -> Generate yellow (D4); merged PR not catalogued -> Catalog (D1).
- New 1 – **a chart change needs a spec:** with CHART_BRANCH the Spec stage always runs (Jenkins `when` and
  `pr-checks.sh all`). Changed chart files = `git diff --name-only refs/chart-under-test/main -- charts/` plus untracked
  files (a new template – git diff alone misses it), the same base as the Mutation stage (only the developer's own
  changes, not ours). Not counted: `tests/`, `.helmignore` (use-chart-branch.sh keeps ours) and `*.md` (docs change
  nothing installed). Chart files changed + no SPEC_FILE -> FAILED with the file list and the fix (JUnit `spec.branch`);
  only docs -> passes; CHART_BRANCH without refs/chart-under-test/main -> exit 2 (never "no spec needed").
- New 2 – **the spec must match the branch** (open item from D3): check-spec.sh gets CHANGED_CHARTS from pr-checks and
  adds the check "charts: match the charts the branch changes": every changed chart listed, no unchanged chart listed.
  Without CHART_BRANCH (SPEC_FILE alone) the check is not run – there is no branch to compare with.
- Tests: use-chart-branch_test.sh +5 end-to-end (fake upstream + real use-chart-branch.sh: no spec red with the file
  named, docs-only passes, charts match ok / wrong chart red, untracked new file + both charts, missing main ref exit 2);
  pr-checks_test.sh +1 (`all` with CHART_BRANCH does not skip spec) and the Jenkinsfile Spec-stage test updated.
  7/7 deliberate breaks of the new code caught (untracked files ignored, *.md counted, match check off, extra chart not
  flagged, missing-ref check removed, no spec passes, `all` skips spec again).
- Required check on main: needs (1) the job reachable for PRs, (2) a PR trigger on the existing job that sets
  CHART_BRANCH / CHART_REPO / SPEC_FILE=ci/specs/pr-<N>.yaml (a Multibranch job would look for the Jenkinsfile in the PR
  branch, where it is not), (3) a commit status `helm-automation`, (4) branch protection requiring it. Admin task.

## Cluster access (E1, 2026-12-08 .. 12-14)
- **Cluster:** the QA cluster (unmanaged, master `kube-masternode-qa` 192.168.144.170, 2 amd64 nodes, Kubernetes v1.30.5,
  cilium, Helm **4.3.2** on the node). Shared with other security tests; `k8sosquery` 1.5.0 + `kubequery` 1.3.5 are already
  installed as releases in `default` (enrolled to stack alphacentauri). Fixed cluster-wide names -> a second copy cannot be
  installed, so later steps upgrade these releases in place and always roll back. Agreed: tests may disturb these agents
  (test cluster); fresh install only on explicit opt-in (E2).
- **Access:** ServiceAccount `helm-automation/helm-automation` with **cluster-admin** (approved 2026-12-11: charts create
  CRDs, ClusterRoles, webhooks), long-lived token Secret, kubeconfig made + proven by `ci/cluster/make-kubeconfig.sh` on the
  master node (CA checked, never insecure). Jenkins credential `qa-cluster-kubeconfig` (Secret file). Jenkins agent reaches
  :6443 (HTTP 200, 2026-12-11).
- **Lock** (`ci/scripts/cluster-lock.sh`): Kubernetes Lease `helm-automation/helm-automation-lock`, never deleted (free =
  empty holder); every change is create or replace-with-resourceVersion (409 = another run won). Heartbeat every 60 s;
  STALE after 300 s without change, judged by the waiter's own clock (no clock-skew issue, like client-go leader
  election). BROKEN state (run stopped half-way through a cluster change) never expires – a human checks and clears it.
  Wait max 30 min. Chosen over `disableConcurrentBuilds`, which would queue every render-only PR build and does not cover
  other jobs or laptops. Proven on the real cluster 2026-12-11 (32 pass, 0 fail, 6 skipped in real mode).
- **Runner** (`cluster-run.sh`): preflight (kubectl, helm4, helm, jq, kubeconfig – before the lock is touched) -> acquire ->
  heartbeat -> steps (all run, worst exit code kept) -> release. Abort: handled at once (background + wait); read-only
  step -> release; changing step -> BROKEN; lost lock -> remaining steps skipped, red (exit 5).
- **Smoke check** (`cluster-check.sh`, read-only, 11 JUnit checks): API, nodes, rights, per release deployed / helm 3 sees
  the same as helm 4 / rolled out / pods ready; baseline.json with revisions, history, images + digests, Protect on/off.
  Never reads values or Secret contents (they hold enrollment secrets).
- **Jenkins:** parameter `CLUSTER_TESTS` (default off), stage **Cluster** last. Found while building: Jenkins Abort stops
  only the `docker run` CLI – the container keeps running unwatched (proven locally: after a KILL of the CLI the container
  was still running). So the container has a fixed name + `--init`, and a `finally` block runs `docker stop -t 90`; proven
  locally against the fake Lease API: normal end, TERM and KILL of the CLI -> lock free; abort during a changing step ->
  BROKEN with reason.
- **Images:** templates parse the image tag (version gates), so never pin by digest in values. Default: keep the running
  image (reuse values), record pod imageID digests before/after as evidence; optional per-chart image parameters later
  (decision #3). Docker Hub facts (2026-12-11, public, no pull secret): k8sosquery `<v4>-Uptycs[-Protect]-<build>` plus
  single-arch `-x86_64/-aarch64/-ppc64le/-s390x`; the tag without suffix is multi-arch. Unit tests for these forms:
  `charts/k8sosquery/tests/image_tags_test.yaml` (17). Questions Q8 (`latest`) and Q9 (single-arch tag) in
  `ci/coverage/QUESTIONS.md`.
- **Bug #12 (was SUSPECTED here; PROVEN read-only 2026-12-14, see the bug table and the E3 section):** the kubequery agent itself applies the Compliance CRD and the
  ComplianceRules (field manager `kubectl-client-side-apply`) right after Helm creates them. Helm 4 uses server-side apply,
  so the next `helm upgrade` fails with a field conflict. Evidence on the QA cluster: kubequery revision 2 FAILED with
  "Apply failed with 2 conflicts: conflicts with kubectl-client-side-apply" on ComplianceRule
  `compliance-rule-automount-service-account-token`; managedFields show Helm then kubectl-client-side-apply 2 s later;
  revision 3 was done with `--force-conflicts`. Proof needed: E3 upgrade as a customer would (no `--force-conflicts`).
- **Tests:** cluster-lock 38 + 17 breaks, make-kubeconfig 18 + 16, cluster-check 43 + 30, cluster-run 28 + 23 (fake APIs,
  no cluster needed); pr-checks `[jenkinsfile] Cluster stage` + 13 one-off breaks. A clean Jenkins run (CLUSTER_TESTS off)
  is now 827 tests (+17 image-tag tests).
- **Confirmed in Jenkins 2026-12-14** (commit b02308d, build #34 of kspm-qa-automation/Helm-automation, CLUSTER_TESTS on):
  SUCCESS, 843 tests / 0 failed / 58 skipped (827 render + 16 cluster: 5 lock + 11 check); the tool container reaches
  the QA cluster API from the agent without extra Docker options; lock holder `jenkins:kspm-qa-automation/Helm-automation#34`,
  released; baseline archived. First try was red with "Could not find credentials entry" – the credential ID had a
  trailing dot (Jenkins IDs cannot be edited: delete and add again).
- **Deferred (security, raise with cluster owners at the end of Phase E):** QA node SSH uses a shared password account –
  effectively cluster-admin for anyone who has it; recommend keys, `PasswordAuthentication no`, per-person accounts.

## Fresh install on a throwaway cluster (E2, started 2026-12-14)
- Where: a throwaway **kind** cluster on the Jenkins controller, never the QA cluster (the QA cluster already runs the charts; a fresh install there would remove them).
- kind **v0.27.0** (sha256 a6875aae…a04b): the only release with node images for 1.29.14, 1.30.10 and 1.33.0 that still runs on cgroup v1 (Kubernetes 1.35+ drops cgroup v1; kind v0.33 only ships 1.34–1.37). Node image pinned by digest.
- Fake values are enough for install tests: osquery runs with the placeholders; kubequery panics (`empty caCert`) unless `secrets.nginx_secret` is a valid PEM, so every run makes a fresh self-signed fake CA. kubequery then fails to enroll (fake cloud) but keeps running.
- Trial 1 (laptop, 2026-12-14): cluster up in 41 s; both charts install with Helm 4; 2 CRDs + 19 ComplianceRules already in revision 1; clean uninstall (namespaces gone in 10–20 s, only CRDs stay); bug #7 confirmed. Bug candidate #12 can't be shown on kind (needs a real tenant), so it stays for E3.
- Trial 2 (Jenkins controller, 2026-12-14, Script Console, background run): kernel 5.4, 5 CPUs, Docker 27.3.1, **cgroup v1**, **inotify 8192/128** -> all PASS. Cluster up in 115 s on the first run (node image pull; 33 s to Ready), both installs OK, both agents Running with 0 restarts, all kube-system pods Running, 19 ComplianceRules, no "too many open files"/inotify errors, namespaces gone in 14 s, cluster and files deleted. **No kernel limit change needed** for a single-node cluster. The node image stays on the controller for reuse.
- Build (2026-12-14): `ci/scripts/fresh-install.sh` + Jenkins stage **Fresh install** (`FRESH_INSTALL_TESTS`, default off; `FRESH_K8S` = `1.30` default ~8 min, or `1.29 1.30 1.33` ~25 min). Decisions:
  - **Runs on the agent, not in the tool image.** kind needs Docker; a container with the Docker socket is root on the agent. helm/kubectl still come from the tool image (`docker run --network=host`, workspace mounted at the same path so the kubeconfig path works).
  - **One new cluster per Kubernetes version x Helm version**, made, used and deleted before the next: every install is really the first one (the Helm 3 run must create the CRDs itself too), and the 5-CPU agent never runs two clusters.
  - **Expected numbers come from the charts**: the CRD names from `charts/kubequery/crds/`, the ComplianceRule count from the template source. Not from a render: the rules template creates them only when the CRD is already in the cluster (`lookup`), so an offline render has none.
  - **Fake CA via helm's `genCA`** (tool image, no openssl needed on the agent).
  - **Known bug #7 = skipped test**; it turns red when the install starts to work, so the fix cannot go unnoticed.
  - **Cleanup**: the script deletes its clusters at the end and on TERM. The Jenkins `finally` block removes any container named `helm-e2-b<build>-*`; the trailing dash means build 35 never removes build 350's clusters.
  - Not checked here, by design: enrolment and data flow (needs a real tenant – E3 on the QA cluster), webhooks (Protect off by default).
- Tests: `fresh-install_test.sh` 46 (fake kind/docker/cluster in `tests/fake-kind-cluster.sh`: positive, preflight, kind download/sha/cache, every failure path, known bug, abort), `fresh-install_breaks.sh` 40/40 caught; `pr-checks_test` Jenkinsfile test for the stage, with 11 one-off Jenkinsfile breaks, all caught.
- Real run on the laptop 2026-12-14, `FRESH_K8S="1.29 1.30 1.33"`, Helm 4 and 3: **62 cases, 0 failures, 12 skipped (bug #7 in every combination)**, 20 min (about 3.3 min per cluster, 1.29/1.33 slower on the first image pull); no containers or work files left.
- **Confirmed in Jenkins build #36** (2026-12-14, commit 038eac5, `FRESH_INSTALL_TESTS` on, `FRESH_K8S=1.30`): SUCCESS. Fresh install stage 6 min 17 s (10:55:28–11:01:45): preflight + fake CA, Helm 4 cluster up in 66 s, Helm 3 cluster in 64 s (node image already cached), pods Running about 80 s after install, every check PASS, bug #7 skipped 4 times as expected; uninstall 16 s (Helm 4) and 30 s (Helm 3); the `finally` cleanup found no containers left. The other stages were unchanged and all passed.

## Upgrades on the QA cluster (E3, started 2026-12-14)
- Design agreed 2026-12-14: upgrade the installed releases in place (k8sosquery, then kubequery: record -> upgrade -> check -> always roll back -> check), Helm 4 only (QA team uses Helm 4; no Helm 3 writes into Helm 4 releases), `--reset-then-reuse-values` (values and secrets stay on the cluster, new chart defaults added), lock + runner from E1, Jenkins option `UPGRADE_TESTS` default off. Rollback with `--force-conflicts` (rollback hits #12 too).
- Facts: the published releases k8sosquery 1.5.0 / kubequery 1.3.5 equal `main` (only comments in Chart.yaml differ) and are what the QA cluster runs, so "release -> branch" and "main -> branch" are one path today. Helm on the QA node is now **4.3.3** (was 4.3.2 on 2026-12-11). Active hooks: none on this cluster (only OpenShift / GKE Autopilot templates have hooks).
- **`helm upgrade --dry-run=server` does NOT test the apply**: it only lets templates read the cluster (`lookup`) – nothing is sent to the API server, so field conflicts never show (step 1, 2026-12-14: exit 0 for both charts although #12 is real). Never use it as an upgrade check. A real server dry-run is `kubectl apply --server-side --field-manager=helm --dry-run=server` on the rendered objects.
- Step 1b (read-only, QA master node, 2026-12-14): bug #12 PROVEN and bug #13 found (see table). Note: the diff also showed Helm's labels/annotations as "removed" – an artifact of the test (the stored manifest has no ownership labels; Helm adds them at apply time), not a finding.
- Step 1c (read-only, 2026-12-14): all 19 rules of revision 3 applied one by one as field manager `helm` with a server dry-run: **18 ok, 1 CONFLICT** – only N032 `compliance-rule-automount-service-account-token` (`.reason`, `.spec.rego`). So #12 today comes entirely from #13: with N032's text matching the tenant's, Helm and the agent would agree on every value and a Helm 4 upgrade would need no `--force-conflicts`. History unchanged (kubequery 3). Consequence for the upgrade script: the #12 check renders the *target* chart's rules and server-dry-run-applies each one as `helm` – conflicts -> known-bug SKIP naming the rules; none -> PASS (e.g. a branch that fixes N032).
- Build (2026-12-14, step 2): `ci/scripts/cluster-upgrade.sh` + step `upgrade` in `cluster-run.sh` + Jenkins `UPGRADE_TESTS`. Decisions:
  - **Reuses `cluster-check.sh`** per release and phase (before / after upgrade / after rollback, JSON + log as evidence) – one definition of "healthy", already tested against the real QA cluster.
  - **Render first** (`helm4 upgrade --dry-run=server --hide-secret`, output kept in memory): a branch that does not render changes nothing. The ComplianceRules of that render are written to a temp folder (not secret) for the #12 server dry-run; the rest of the render is dropped.
  - **Upgrade needs `--force-conflicts` only while #12 conflicts**; the rollback always uses it (proven on kind: without it the rollback fails exactly like the upgrade and leaves the release `failed`).
  - **Exit 4 = a release is not back at its baseline** -> `cluster-run.sh` marks the lock BROKEN and runs no further step; the next release is not touched either. Exit 1 = something was red but everything is back (lock released).
  - **Upgrade only when every earlier step passed** (runner) **and no Jenkins stage is red** (Jenkinsfile): a chart that already failed is not put on the shared cluster.
  - Error text from helm/kubectl is shown with long base64-looking strings replaced by `<redacted>`; helm's normal output (NOTES, release info) goes to /dev/null.
  - Container check after the upgrade compares workload + container + image (a new container is allowed and named); after the rollback image **and digest** must equal the baseline. Lists compared with `comm` (BusyBox `diff` writes unified output only – found by the tests).
- Proven on a local kind cluster (Kubernetes 1.30.10, Helm 4.3.2 in tool image 1.1, both charts installed with Helm 4 like the QA cluster), 2026-12-14: same chart -> all green in 10 s; QA situation rebuilt (N032 applied with the agent's text as `kubectl-client-side-apply`, forced – same managedFields as on QA) -> #12 SKIP naming the rule, upgrade with `--force-conflicts` green; **customer upgrade without `--force-conflicts` fails with exactly the QA error, rollback without it fails too, with it works**; branch with a pod-template change + version bump -> pods really restarted on upgrade and rollback, same digest, revisions right, changed CRD reported as WARNING and NOT applied by Helm; branch that does not render -> red, nothing changed; branch with a crashing container -> upgrade red (helm --wait), rollback, back at baseline; full runner `check upgrade` with the real Lease lock -> released; **Abort (docker stop) during `helm upgrade --wait` -> stopped in 1 s, lock BROKEN with reason, release left `failed`; recovery (rollback to baseline with `--force-conflicts`, check, `cluster-lock.sh clear`) works.** Cluster deleted afterwards.
- Tests: `cluster-upgrade_test.sh` 30 (fake `tests/fake-upgrade.sh` on top of `fake-cluster.sh`; it refuses an upgrade without `--reset-then-reuse-values`/`--wait`, a dry-run without `--hide-secret`, a rollback without `--force-conflicts`, a non-dry-run apply), `cluster-upgrade_breaks.sh` 36/36 caught; `cluster-run_test.sh` +8 (36), `cluster-run_breaks.sh` +6 (29/29); `pr-checks_test` Cluster stage test updated + new `[jenkinsfile] Upgrade tests (E3)`, 9 one-off Jenkinsfile breaks all caught. Bug #13 known-bug unit test (`known_bugs_test.yaml`): skipped today, 3 asserts fail with the skip removed, passes on a fixed copy; clean Jenkins run now 828 tests / 59 skipped.

- **Confirmed in Jenkins build #38** (2026-12-14, commit f3319be, `UPGRADE_TESTS` on, no `CHART_BRANCH` = main, same versions as installed): SUCCESS, 859 tests / 0 failed / 60 skipped (828 render + 31 cluster: 6 lock + 11 check + 14 upgrade). Both releases upgraded, checked and rolled back to their baseline revisions (k8sosquery 2 -> 3 -> 4 "Rollback to 2", kubequery 3 -> 4 -> 5 "Rollback to 3"); same pods, images and digests afterwards. **Bug #12 seen by the pipeline on the real QA cluster** (1 of 19 rules, N032, owned by `kubectl-client-side-apply`) – known-bug SKIP, upgrade with `--force-conflicts`. Lock released by `jenkins:kspm-qa-automation/Helm-automation#38`.
- Decided 2026-12-14 (after build #38): no real developer branch for now. CON-7487 (network-policy support, up to date with main, kubequery 1.3.5 -> 1.3.6) is the first candidate as soon as a spec exists (D6 – specs come from whoever knows the intent, never from AI); `add-resource-override-support` is 28 commits behind main. Prediction for CON-7487: the new `--disable_uptycs_protect` ConfigMap flag would not reach the running agent after an upgrade (no pod restart on ConfigMap change – observation above).

## Cluster-only gaps (E4, started 2026-12-14)
- Found while preparing E4 (template read, then proven on kind): **bug #14** – every second `helm upgrade` with Protect + Gatekeeper deletes the Gatekeeper CRD the chart created, and all ConstraintTemplates with it (see bug table).
- Design (agreed 2026-12-14): only on throwaway kind clusters, inside `fresh-install.sh` (`FRESH_INSTALL_TESTS`), after the clean uninstall – the QA cluster runs Protect OFF, and webhooks on a shared cluster would see every team's objects. Six cases per cluster: Protect install; webhooks + Services + TLS Secret + Gatekeeper CRD (owned by the release) with `failurePolicy: Ignore`; a normal pod in another namespace still accepted; known bug #14 (ConstraintTemplate first, then `helm upgrade` with the same chart and values – CRD gone = SKIP, kept = red "looks FIXED", anything else red); uninstall leaves no webhook; the customer's own Gatekeeper CRD (there first, not Helm's) survives install + upgrade with its ConstraintTemplate. Every install waits until namespace kubequery is really gone (a terminating namespace makes the install fail – seen on kind).
- Unit test for #14 in `known_bugs_test.yaml` (CRD in the faked cluster, owned by release kubequery -> must still render). Verified: skipped today; skip removed -> fails; on a chart copy with a fix (render when absent OR owned by this release) it passes, and all 169 kubequery tests pass (the pr-21 tests for a customer's CRD too).
- Laptop proof 2026-12-14: `FRESH_K8S=1.30 FRESH_HELM="4 3"` on real kind -> PASSED, 34 cases (6 skipped: #7 x4, #14 x2), 7 min in total; the Protect block adds ~25 s per cluster. Probe check proven meaningful on a separate kind cluster: chart's `Ignore` -> pod created; webhook patched to `Fail` -> the same pod rejected ("failed calling webhook kubequery-webhook.kubequery.svc ... connection refused").
- Found while writing the breaks: `test_order` (E2) checked "wrong Helm on a cluster" with `awk ... | grep -q . && fail_if` – under `pipefail` BusyBox awk dies of SIGPIPE when grep stops after the first line, the pipeline counts as failed and the finding is hidden (break "Helm 3 cluster uses helm4" was caught in E2 only by timing luck). Fixed with a variable; the same `cmd | grep -q && fail_if` shape fixed in two more tests (fresh-install bug #7 cleanup, use-chart-branch catchError).
- Tests: fresh-install 46 -> 63 (16 Protect/#14 + 1 slow-namespace edge), breaks 40 -> 60, all caught. Unit: kubequery 169 tests / 12 skipped (19 known bugs). Catalog: #7 gaps now say the real install is checked (E2); admission-controllers gap = bug #14 plus what E4 checks. Not possible here: GKE Autopilot and OpenShift (#9) need those platforms.
- **Confirmed in Jenkins build #40** (2026-12-14, commit 260cba9, `FRESH_INSTALL_TESTS` on, `FRESH_K8S=1.30`): SUCCESS, 863 tests / 0 failed / 66 skipped – exactly as predicted. `fresh` 34 = 28 pass + 6 skip (#7 x4, #14 x2); every Protect check green on Helm 4 and Helm 3; bug #14 seen on the Jenkins agent's clusters too. Stage 9 min; no kind container left (`docker ps ... helm-e2-b40-` empty).

## Cleanup (E5)

Read-only check (2026-12-15) of what a run can leave behind:

| What | Handled? | Finding |
|---|---|---|
| kind clusters after an aborted/timed-out build | yes – script deletes on normal end + TERM; Jenkinsfile `finally` runs `docker rm -f` on `helm-e2-b<build>-*` | **volume leak (proven)**: kind gives each node an unnamed volume for `/var`; `kind delete` removes it, `docker rm -f` without `-v` does not |
| kind clusters when the agent dies and `finally` never runs | **no** | `helm-e2-*` containers stay forever – needs a sweeper |
| `.fresh-install/` work folder | yes – script removes it; `git clean` at the next build start | nothing to do |
| `.cache/` (kind 10 MB, kubeconform 3 MB) | kept on purpose | grows only when pinned versions change |
| QA Helm history (+2 revisions per upgrade run) | yes – helm4 `upgrade`/`rollback` default `--history-max 10` (checked in tool image 1.1) | bounded; the failed rev 2 (#12 evidence) will be pruned after ~3 more runs – #12 is already proven and recorded |
| Lease lock, tool containers | yes – lease expiry/release; `--rm` + `docker stop` in `finally` | nothing to do |

- Laptop proof 2026-12-15 (kind v0.27.0, node 1.30.10): cluster `helm-e5-leaktest`, `/var` = 927 MB. Removed the Jenkins way (`docker rm -f`) -> container gone, volume **left (977.8 MB, 0 links)**. Control: same with `docker rm -f -v` -> volume gone, volume list identical to before the test. Leftover removed; laptop clean.
- Builds #36/#40 ended normally (`kind delete`), so they should not have leaked; only aborted/timed-out builds hit the `finally` path.

### E5 build (2026-12-15)

- **Part 1 – leak fixed:** Jenkinsfile `finally` of the Fresh install stage now `docker rm -f -v` (and the manual command in `JENKINS_SETUP.md` 8). `pr-checks_test` Fresh install test requires `-v` and refuses any `docker rm` without it; 3 one-off breaks caught.
- **Part 2 – sweeper:** `ci/scripts/sweep-kind.sh`, run on the agent in the first stage of **every** build (`|| true`): left-over nodes restart with Docker and use CPU/memory, so it must not wait for the next Fresh install build. Removes a cluster only when kind's label, cluster name `helm-e2-*`, every container name `helm-e2-*` and the YOUNGEST node older than 6 h. Why age, not "not my build": builds may run in parallel (no `disableConcurrentBuilds`); a live cluster is at most ~65 min old (stage 60 + finally 5 min) and a build stops after 5 h, so 6 h is safe even if a stage timer did not fire. Any doubt (creation time unreadable / in the future, inspect fails, odd container name) -> kept with a WARNING; never fails the build; each docker call has a 60 s limit; `SWEEP_HOURS` below 2 refused.
- Tests: `sweep-kind_test.sh` 22 (fake docker `tests/fake-docker-sweep.sh`, fixed "now"), `sweep-kind_breaks.sh` 22/22 caught (one break first MISSED – the label filter – because the fake refused the changed call and the script turned it into a WARNING; the test now also requires the exact labelled `docker ps` call and no WARNING). `pr-checks_test` new `[jenkinsfile] Sweep (E5)`, 7 one-off breaks caught; Groovy parse OK.
- Laptop proof (real kind v0.27.0, 1.30.10): `e5-other` (not ours, oldest), `helm-e2-e5old`, `helm-e2-e5young`; with "now" = old + 6 h 30 s -> only `helm-e2-e5old` removed with its volume, `e5-other` untouched; young at 5 h 59 min -> kept, at 6 h 0 min 30 s -> removed. Volumes identical to before the test at the end. (The first attempt to create `helm-e2-e5young` failed once for an unknown reason – output was hidden; the retry worked.)
- Side risk, not changed now: the cluster prefix `helm-e2-b<build>-` has no job name. If a second Jenkins job ever runs this Jenkinsfile, its build N would get the same names and its `finally` could remove the other job's clusters. Today only `kspm-qa-automation/Helm-automation` runs it. Fix later: add a short job id to `FRESH_PREFIX`.
- Already leaked volumes (before part 1) cannot be swept: anonymous volumes carry no kind label. Part 3 = read-only listing on the Jenkins agent.
- **Part 3 – Jenkins agent checked (2026-12-15, read-only):** no kind containers, **0 volumes** (no dangling ones) -> nothing leaked so far (no Fresh install build was ever aborted). Docker on the agent: 18 images 5.4 GB (kind node image + tool images, kept on purpose so builds need no pulls), build cache 705 B. Nothing to clean.
- **Confirmed in Jenkins** (2026-12-15, commit fd7cb10, default parameters): SUCCESS, 829 tests / 0 failed / 60 skipped (±0 – as predicted). First stage log: `+ ci/scripts/sweep-kind.sh` -> `sweep: nothing to sweep (no helm-e2-* kind clusters)`. The build ran in workspace `Helm-automation@2` – Jenkins gave it a second workspace, so builds of this job really can run side by side (why the sweep goes by age, not by build).

## Behaviour tests (plan step 15) – feasibility probe

Question: what can a RUNNING install prove that rendering cannot? Read-only look into both images (2026-12-15):
the osquery image's `/usr/local/bin/entrypoint.sh` reads FIXED paths (`/etc/osquery/cert/ca.crt`,
`/etc/osquery/flags/osquery.{flags,tags,proxy}`, `/etc/osquery/secrets/uptycs.secret`), copies them to the node
(`$CHROOT_DIR$SOFTWARE_DIR/etc/`) and starts `chroot … osqueryd --tls_server_certs=…/etc/ca.crt …`; it has no
`set -e`, so a failed copy is silent. kubequery's entrypoint copies `/opt/uptycs/config/*` to `/opt/uptycs/etc/`; its
flags point at the chart's mount `/opt/uptycs/etc/nginx/ca.crt` (the image's baked `/opt/uptycs/etc/ca.crt` is unused).
Images have `sh ls cat ps`, no `osqueryi`.

Probe on a throwaway kind cluster on the laptop (`helm-e2-probe15`, node 1.30.10, fake values + a fresh fake CA,
`configmap.data.tags=env/probe15`, `local_proxy=proxy.example.svc.cluster.local`; deleted afterwards):

| What | Image tag 5.23.1.31-Uptycs-… | Image tag `latest` (same digest) |
|---|---|---|
| CA mount | `/etc/osquery/cert` | `/etc/osquery` (old path) |
| CA copied to the node | yes, sha256 = fake CA | **no** – `mkdir: can't create directory '/etc/osquery/cert': Read-only file system`, `cp: can't stat '/etc/osquery/cert/ca.crt'` |
| node `ca.crt` osqueryd uses | the chart's CA | a STALE copy from the install before (hostPath survives uninstall) – on a new node: missing (to prove) |
| tags | node `uptycs_tags` = `env/probe15` | same |
| proxy | chart writes `osquery.local_proxy`; the entrypoint reads `osquery.proxy` -> `cat: can't open '/etc/osquery/flags/osquery.proxy'` -> **customer proxy probably never applied (bug candidate, to prove)** | same |
| osqueryd | running, flags as above, 0 restarts, sees the node's processes (39) | same |

kubequery (5.2.6): Running, runs as uid 1000, uses the chart's CA path, enroll fails only on the fake cloud name (expected).
RBAC as `kubequery-sa` (`kubectl auth can-i`): list pods/secrets in all namespaces, get nodes, list clusterroles, create
events, create CRDs = yes; delete pods/CRDs, create pods, update deployments, patch secrets, create clusterrolebindings
= no – matches the catalog ("read every resource; write only events, CRDs, Gatekeeper and Uptycs rules; no delete").

Side finding: `helm uninstall` leaves osquery's hostPath folder on every node (`/opt/uptycs/osquery`: binary, CA, **enroll
secret**, database) – a reinstall reuses stale files (this is what hid the `latest` failure). Question for chart owners.

Probe 2 (2026-12-15, new kind cluster `helm-e2-probe15b`, node folder wiped between runs, cluster deleted):
1) tag `latest` on a NEW node -> CA copy fails, **node `ca.crt` missing** -> bug #15 (Q8 real). 2) tag 5.23.1.31, chart as
is, `local_proxy=proxy.example.svc.cluster.local:3128` -> CA ok, `.local_flags` = `proxy_hostname=` (empty).
3) CONTROL: same, chart copy with the ConfigMap file named `osquery.proxy` -> `.local_flags` =
`proxy_hostname=proxy.example.svc.cluster.local:3128` -> bug #16 (proxy never applied). Pods were Running 1/1, 0
restarts in all three – a "pods Running" check can never see either bug; only a look at what reached the node can.

### Step 15 piece 1 – built (2026-12-15)

`fresh-install.sh` got 6 cases per cluster, run on the throwaway kind clusters only (fake values):

| Case | How |
|---|---|
| `behaviour: osquery got the chart's CA, enroll secret, flags and tags on the node` | `docker exec <node> cat $SOFTWARE_DIR/etc/<file>` = the chart's Secret/ConfigMap in the cluster (CA must be a real PEM: empty = empty is a failure); tags: the run sets two (`helm-e2/fresh,team/qa`), osquery keeps them as the lines `helm-e2=fresh`, `team=qa` (seen on real nodes) – compared in that form. `SOFTWARE_DIR` read from the DaemonSet, never guessed |
| `known bug #16: the proxy setting reaches osquery` | run sets `local_proxy=helm-e2-proxy.invalid:3128`; `.local_flags` empty AND the ConfigMap holds it only as `osquery.local_proxy` = the bug's signature -> skip; proxy there -> red "looks FIXED"; anything else -> red |
| `behaviour: osqueryd runs with every file it is given` | `ps` on the node: osqueryd with `--flagfile`, `--tls_server_certs`, `--enroll_secret_path`, each file there and not empty; 0 container restarts |
| `behaviour: kubequery uses the chart's CA` | `kubectl exec`: the file kubequery's `--tls_server_certs` names = the chart's nginx-secret |
| `behaviour: kubequery may read everything, write only its own objects, delete nothing` | one SubjectAccessReview per right (exact group + resource, as kubequery's ServiceAccount WITH its groups), 20 fixed rights from the catalog (`RBAC_WANT`; "list secrets" = yes by design today). Not `kubectl auth can-i`: on a real cluster it answered "no" for `create constrainttemplates.templates.gatekeeper.sh` (Gatekeeper CRD not installed -> "the server doesn't have a resource type"), although the ClusterRole allows it – the review said true |
| `known bug #15: image tag without a version -> the CA reaches the node` | after the clean uninstall: node folder wiped (a NEW node – an old copy hid the bug in the first probe), the same osquery image re-tagged on the node (`ctr images tag` -> `…:helm-e2-unversioned`, no pull, same bytes), installed; CA missing + the start script's `can't stat '/etc/osquery/cert/ca.crt'` = skip; CA there -> red "looks FIXED" |

- The run now also passes the fake CA, tags and proxy to k8sosquery (before: only kubequery got the CA).
- Unit: known-bug test #16 in `charts/k8sosquery/tests/known_bugs_test.yaml` (ConfigMap must hold `osquery.proxy`) – verified skipped today, fails today without the skip, passes on a fixed copy. No unit test for #15 until Q8 is answered. Note: the generated `pr18_proxy_test.yaml` asserts today's (wrong) file name – change it with the fix. Pins: k8sosquery 289 tests / 4 skipped, clean Jenkins run 830 / 61 skipped. Catalog gaps for `k8sosquery.proxy` (#16) and `k8sosquery.nginx-cert-path` (#15).
- First real run on the laptop (kind 1.30, Helm 4 + 3) found 3 flaws in the NEW checks, none in the charts: (1) the tags
  form above (`helm-e2=fresh`, not `helm-e2/fresh`), (2) the `can-i` problem above, (3) when the osquery pod never ran
  (laptop: kind cannot pull images – WARP), #15 FAILED ("folder unknown") instead of being skipped -> now skipped. Each
  got a test and a break. Laptop runs need the images loaded into kind (scratch wrapper around kind: `docker save |
  ctr import` after `create cluster`, passed as `KIND=`); Jenkins pulls.
- Tests: `fresh-install_test.sh` 63 -> 87 (fake cluster imitates the start script, node files, Secrets/ConfigMaps, exec, SubjectAccessReview), breaks 60 -> 92, all caught. `pr-checks_test` 45/45 and `junit-reports_test` 18/18 with the new pins.
- Real run on the laptop after the fixes (kind 1.30, Helm 4 + 3, images preloaded): **PASSED, 46 cases, 0 failed, 10 skipped** (#7 x4, #14 x2, #15 x2, #16 x2), 9 min, nothing left behind.
- **Confirmed in Jenkins (build #44, commit 1c72c96)**: SUCCESS, 876 tests, 0 failed, 71 skipped; `fresh` 46 = 36 passed + 10 skipped (same as the laptop), Fresh install stage 12 min for Kubernetes 1.30 (Helm 4 + 3), no kind containers left. Jenkinsfile parameter text updated: ~12 min per Kubernetes version, ~36 min for three.

### Step 15 piece 2 – node groups and update strategy (2026-12-15)
Unit tests prove the chart WRITES the node-group rules (43 tests) and the update strategy (9); nothing proved that
Kubernetes FOLLOWS them on real nodes. Probe on a throwaway 3-node kind cluster (laptop, 1.30.10, Helm 4, osquery 5.23):
all fine – one pod per node from the right DaemonSet (incl. the list value `[large, xlarge]`), group resources, a group's
tags REPLACE the shared ones (as values.yaml says), RollingUpdate replaced all, OnDelete kept all (a deleted pod came back
new), relabel moved the pod without an upgrade, disableDefault + catch-all and back. A watch-format check on kind:
`kubectl get pods --watch --output-watch-events -o jsonpath=…` prints one line per change; a pod being deleted stays
`Running` until its containers stopped, then `Succeeded`, then DELETED – so "two pods Running on one node" (deleting ones
included) is the real overlap; empty fields need a `|` separator.

Built in `fresh-install.sh` (`ng_run`): per Kubernetes version ONE more cluster, 3 nodes (control-plane no label, worker
`node-type=medium`, worker2 `node-type=xlarge`), k8sosquery only, Helm 4 (Helm 3 only when FRESH_HELM has no 4):

| Case | How |
|---|---|
| `node groups: 3-node cluster created …` | kind `--config` with node labels; 3 Ready nodes, right version, right labels |
| `node groups: install …` | groups medium (one value, 500m/500Mi) and large (`[large, xlarge]`, 900m/900Mi, own tags `team/large-nodes`), RollingUpdate maxUnavailable 1, a `helm-e2/rev` pod annotation per step |
| `… one osquery pod per node …` | wait until every node has exactly one Running, ready, not-deleting pod from the expected DaemonSet; group pods' cpu/memory limits |
| `… each node gets its group's tags` | node tags file: worker2 `team=large-nodes`, the others the shared tags |
| `… a node that changes group is handed to …` (added 2026-12-17) | after each relabel: the old pod is being deleted (or gone) and exactly one pod of the new group's DaemonSet is made for the node (its node, or the DaemonSet's node affinity while Pending) – checked on every host |
| `… a node that changes group gets …` | relabel worker medium -> large -> none -> medium (no upgrade), the swap finishes each time. SKIPPED on a cgroup v1 host (kind node `/sys/fs/cgroup` = tmpfs): there only the handover for large and none is checked, and the steps after it are skipped (see below) |
| `update strategy RollingUpdate …` | upgrade rev 2 -> every pod rev 2 (only new pods carry it) |
| `update strategy OnDelete …` | switch to OnDelete, upgrade rev 3 -> after FRESH_NG_HOLD_SECONDS (40) the same pods; delete worker2's pod -> it comes back rev 3, the others stay rev 2 |
| `… upgrade to disableDefault …` | rev 4: catch-all takes the control-plane, default DaemonSet gone; rev 5 back: default back, catch-all gone |
| `… never two osquery pods running on one node` | the watch (a named tool container, stopped with `docker rm -f`; also removed on abort and by the Jenkinsfile's finally) from before the install to the end; fails on any overlap, on lines that are not pod changes, and when pods were moved but it saw no DELETED |

- Tests: `fresh-install_test.sh` 87 -> 116 (the fake cluster got a small scheduler: labelled nodes, one pod per node from
  the values file, both strategies, a pod-change log; 26 switches to break each piece), breaks 92 -> 134, all caught.
  The breaks found 3 weak spots first, each fixed: a second pod from ANOTHER DaemonSet on a node (only the count catches
  it), a fake listing that put the wanted pod first by chance, a filter on the wrong test. A RollingUpdate "old pod still
  there" check was removed: unreachable (all pods rev 2 already means all new).
- No test used the real `docker run` path of `tool()` – the fake `docker run` now hands the command to the fake tool, one
  test runs that way (the watch is the one named container).
- Real run on the laptop (1.30, Helm 4 + 3 + node groups, images preloaded into every node): **PASSED, 55 cases, 0
  failed, 10 skipped**, 13 min (node-group cluster < 5 min), nothing left behind.
- Jenkins: Fresh install stage limit 60 -> 90 min (3 clusters per Kubernetes version; "1.29 1.30 1.33" ~55 min
  expected); parameter text ~18 min per version. Agent memory: 3 kind nodes need ~2 GB more than one (still one cluster
  at a time) – to check on the agent before the first run.
- **Jenkins #46 (169084c): 54 of 55 as expected, `… a node that changes group …` red.** After worker was relabelled
  medium -> large, the old medium pod was deleted (deletionTimestamp = delete + the chart's 30 s grace period) but was
  still `Running` 3.5 min after the grace period ended; the new large pod stayed `Pending` (the podAntiAffinity keeps
  it off the node while the old pod exists – so "never two pods on one node" passed, as it should). The laptop does this
  step in ~1 min; the 3-node cluster also took 2 min to create on Jenkins (laptop 1 min). A container that outlives the
  kill is either stuck in the kernel (e.g. osquery on a host mount: STAT D) or a kubelet starved of memory/CPU – one is
  a chart/osquery bug, the other a too-small agent. The check is NOT loosened (a pod that cannot be stopped would
  block upgrades on a customer node too). Added: **failure diagnostics** – every failed node-group placement shows the
  namespace's last events and, for each node whose pod did not settle, its osquery containers (`crictl ps -a`), its
  osquery processes with STAT and WCHAN, the kubelet's last kill/error lines, then CPU/memory of the kind nodes and the
  host's load and free memory (read-only, throwaway cluster, errors shown, never stop the run). Each call has a limit
  (FRESH_NG_DIAG_SECONDS, 30): a node that does not answer is shown as "(no answer within 30 s: …)", itself a finding.
  `timeout` exits 124 on the agent (GNU) but 143 in the tool image (busybox), where the tests run – both are accepted.
  All commands checked on a real kind 1.30.10 node first. Tests 116 -> 121, breaks 134 -> 149; the breaks found 3
  weak tests first (a pod being deleted but still ready, one hidden error among five, a hang) – each fixed.
- **Jenkins #48 (d583699): only `node groups: 3-node cluster created` red** (lint, unit, snapshots, schemas, catalog,
  coverage, mutation and both normal clusters as expected). Nodes at the check: control-plane Ready (59 s), worker and
  worker2 NotReady (joined 34 s before). Cause: our script, not the chart – `kind create cluster --wait` only waits
  for the control-plane; the workers join later and stay NotReady until their pod network is up, and the script
  checked the nodes once, straight after kind. A race: #46 and the laptop were fast enough. Fix: after kind succeeds,
  check the nodes every FRESH_POLL_SECONDS until all 3 are Ready with the right version and labels, at most
  FRESH_NG_WAIT_SECONDS (240); still not Ready -> the same FAIL with "within 240 s" and the node list. A kind failure
  is still reported at once. Tests 121 -> 124 (workers NotReady for 3 checks -> waits and passes; never Ready ->
  FAILS after the limit, the other 8 skipped, nothing installed; Ready at once -> exactly one check), fake cluster
  switches ng-workers-ready-after / ng-workers-notready; breaks 149 -> 153 (no wait, NotReady accepted, keeps waiting
  after Ready, no time limit) – all 153 caught. First full run: the never-Ready test was flaky with a 1 s limit
  (bash SECONDS counts whole seconds, so on a busy machine the limit can end after one check) – it now uses 3 s.
  The tests need yq: run them in the tool image (on the laptop host they all fail with
  "yq: command not found" – that was the "pre-existing" node-group test failure noted on 2026-12-15).
- **Jenkins #50 (d583699, push had not reached the fork) and #52 (9a7e3ac): the 3-node check passes (#52 with the
  wait), the relabel step fails exactly as in #46 – 3 of 3 runs, reproducible.** The #46 diagnostics answer most of
  it: the old medium pod's container is `Exited`, no osquery process is left (not STAT D), the nodes use 2-37 % CPU and
  ~200-600 MiB, the host has 27 GB free – the agent is not starved. What hangs is containerd: `StopPodSandbox ...
  DeadlineExceeded` / `FailedKillPod ... KillPodSandboxError`, so the pod stays `Running` with a deletionTimestamp and
  the new large pod stays Pending (podAntiAffinity – no overlap, as designed). Two differences to the laptop (passes):
  the agent's kind nodes use **cgroup v1** (kubelet log `/sys/fs/cgroup/devices/...`; laptop cgroup v2), and the
  medium pod was killed **11-16 s after it started** (in the normal clusters, pods that ran for minutes are removed fine
  on the same agent). #52 also shows kubelet could not read the pod's secrets at mount (`failed to sync secret
  cache`). Likely the agent's runtime (kind + containerd on cgroup v1), not the chart – not proven yet; the customer
  impact is real either way (a sandbox that cannot be stopped leaves the node without osquery, by the one-pod-per-node
  rule). The check is NOT loosened. More diagnostics, failure text only: the pods' start and delete times, the time
  the node was relabelled, per stuck node the pod sandboxes (`crictl pods`), containerd's last stop/kill/error lines,
  every process still in a stuck pod's cgroup with its state and kernel wait channel (found by pod uid in both cgroup
  spellings; only uuid characters reach the node's shell – a uid with other characters is refused and shown as
  "(no pod uid known)"), and the kind nodes' cgroup version. Fake pod uids are now uuid-shaped. Tests 124 -> 126,
  breaks 153 -> 161. Next: rerun Jenkins, read what containerd waits for, then decide (agent limitation -> record +
  ask for a cgroup v2 agent; image start script -> ticket).
- **Jenkins #53 (f77a425): the new diagnostics narrow it down.** Medium pod started 08:54:53, worker relabelled
  08:55:18 (pod killed 25 s after start); containerd stopped the osquery container cleanly in 10 s (08:55:19-29,
  inside the 30 s grace), then `StopPodSandbox` hung 2 min (08:55:29 -> 08:57:29 deadline exceeded) and again on
  retry. Left in the pod's cgroup: only `/pause`, state S in sys_pause (idle, not stuck). Kind nodes on the agent:
  cgroup v1 (`tmpfs`) – confirmed. osquery is ruled out as the process that hangs; what hangs is containerd tearing
  down an empty hostPID + hostNetwork sandbox. Open question: who owns it – the agent's runtime (kind/containerd on
  cgroup v1) or our pod setup with the osquery image. Decision (user, option 1 of 3): a **control experiment**, run
  only when the relabel step fails, its result appended to that failure (a finding, not a check of its own, so the
  case counts stay): a plain DaemonSet with the same hostPID, hostNetwork, 30 s grace, image
  registry.k8s.io/pause:3.10 (the kind node's own sandbox image – no download), placed on worker2 by a node label,
  removed FRESH_NG_CTL_AGE_SECONDS (20) after ready by taking the label away, waited for up to
  FRESH_NG_CTL_WAIT_SECONDS (150; containerd gives up at 120). Gone -> the hang needs the osquery pod; still there ->
  the agent's runtime, not the chart or image; apply fails / never ready / unreadable -> said so, never a false
  "removed". The real manifest was run on a laptop kind node: started offline, removed 1 s after the label went
  (cgroup v2). The relabel check stays red until this is decided. Tests 126 -> 131, breaks 161 -> 170.
- **Jenkins #54 (35c06be): the plain control pod is removed fine.** Same picture for osquery (medium pod started
  11:13:59, relabelled 11:14:22, container stopped cleanly 11:14:23-39, `StopPodSandbox` hung from 11:14:39, only
  `/pause` left, cgroup v1), but the control pod on worker2 was removed 12 s after its label went (ready 22 s). So the
  agent's runtime can stop a hostPID/hostNetwork pod; the hang needs something of the osquery pod. That pod has more
  than the control had: hostIPC, privileged, the node's `/` mounted read-only at /host plus hostPath
  /opt/uptycs/osquery, secret/configmap volumes, cpu/memory limits, and the image's start script (copies osqueryd to
  the node and runs it with `chroot /host`; osqueryd loads eBPF programs). Not yet a chart bug; it matters for
  customers on cgroup v1 nodes (e.g. Amazon Linux 2): a node changing group could keep its old osquery pod for
  minutes. Decision (user): narrow it down in one run. The control experiment now places **variants** on worker2 one
  after the other, each = the one before + one part of the osquery pod: v0 plain (as #54), v1 + hostIPC, v2 +
  privileged + osquery's mounts + limits, v3 + the osquery image with its start script replaced by a sleep loop; each
  removed FRESH_NG_CTL_AGE_SECONDS after ready, stop at the first NOT removed. RESULT: v0 stuck -> agent runtime; vN
  stuck -> what vN adds; all removed -> the hang needs osquery running (start script / osqueryd), not the spec or
  image; a variant that cannot run / cannot be read -> "incomplete", never a false "removed" (its label is taken away
  again). Worst case ~10 min more in a failed run. New diagnostic per stuck node: every process that started at most
  5 s before the stuck pod's `/pause` (so its shim too), with state, kernel wait, age and cgroup – a process left
  outside the pod's cgroup by the start script would show here (header + 25 lines, the rest counted). Both checked
  on a real 3-node kind cluster (laptop, cgroup v2): all 4 variants started and were removed in 3-5 s (55 s for the
  whole experiment), v3 offline with the osquery image; the listing showed the shim, /pause and the container with
  their cgroups. Tests 131 -> 134, breaks 170 -> 183.
- **Jenkins #55 (5a54672): all four control variants are removed -> the hang needs osquery running.** Same failure
  (medium pod on worker started 03:05:09, relabelled 03:05:34, container stopped cleanly 03:05:35-45, `StopPodSandbox`
  hung from 03:05:45, kubelet `KillPodSandbox` DeadlineExceeded, sandbox still Ready 4 min later, cgroup v1). On
  worker2 v0 plain, v1 +hostIPC, v2 +privileged/mounts/limits and v3 +osquery image (sleep loop) were all removed 1-12 s
  after their label went. So neither the pod spec nor the image causes it: it needs the start script / osqueryd to have
  run. Listing of processes started since the stuck pod's sandbox: only the shim (Sl, futex) and `/pause` (S, sys_pause)
  - no osquery process, no leftover outside the pod, no runc process. `/pause` sleeping in pause() means SIGKILL never
  reached it (a frozen or killed task would not sit there) -> the shim/runc is stuck before the kill, e.g. on a cgroup v1
  step (freezer) or on something osquery left behind in the kernel (audit rules, eBPF/perf events, mounts). Rest of the
  run green (unit 285/4 + 157/12, snapshots, schemas, catalog, coverage 100%, fresh 1.30 h4+h3 all pass/known skips,
  'never two osquery pods on one node' PASS). NEXT (to agree): which part of osquery and whether customers on cgroup v1
  nodes are affected.
- **Real cgroup v1 node does NOT hang (QA cluster, 2026-12-17, user approved, cluster lock held).** QA nodes: Ubuntu
  20.04.6, kernel 5.4.0-216, containerd 1.7.27, host cgroup v1 (hybrid) - same as the Jenkins agent. osquery pod on
  kube-workernode-qa deleted 3 times: 8-day-old pod gone in 13 s, 10-min-old pod gone in 11 s, pod deleted 25 s after
  its container started (same timing as kind) gone in 13 s; a new pod Running each time, master untouched. So the
  hang needs the kind-in-Docker setup on the cgroup v1 agent (nested containerd), not just cgroup v1 + osquery.
  Difference left: QA osquery enrolls with the real tenant, kind uses fake secrets (enroll fails) - not tested here.
- **Decision (user, 2026-12-17): split the relabel check.** New case `… is handed to the new group's DaemonSet` = the
  chart's and Kubernetes' part (old pod marked for deletion, one new pod made for the node), checked everywhere. The
  swap case is SKIPPED on a cgroup v1 host with the reason above; there the handover is checked for the relabels to
  large and to none only (a DaemonSet makes no new pod while its own old pod is still being deleted, so back to medium
  would be a false red), and RollingUpdate / OnDelete / disableDefault are skipped (a pod stays stuck on worker).
  Host cgroup = `stat -fc %T /sys/fs/cgroup` in the kind control-plane; only `tmpfs` counts as v1, anything else (no
  answer too) runs the full check. The control experiment still runs when the swap fails on a non-v1 host. A
  cgroup v2 agent (e.g. Ubuntu 22.04+) would run the full check in Jenkins too. Node-group cases 9 -> 10 per version.
  Checked: fresh-install tests 134 -> 139 (cgroup v1 agent with the hang, v1 where pods go, v1 + no handover = still
  red, unknown cgroup = full check, two live pods / pod made for another node = red), breaks 183 -> 195 all caught; the
  new pod field read on the QA cluster's real DaemonSet pods (read-only); real laptop run (kind 1.30, cgroup v2,
  Helm 4 + node groups): PASSED, handover + swap + RollingUpdate + OnDelete + disableDefault all pass, nothing left.
- **Jenkins #56 (3f32b45): GREEN.** Fresh install 56 cases = 42 pass + 14 skip (10 known bugs + swap, RollingUpdate,
  OnDelete, disableDefault with the cgroup v1 reason); the handover case passes on the agent; nothing left behind.
- **Automatic PR testing – plan agreed (user, 2026-12-17): `ci/PR_AUTOMATION_PLAN.md`.** Polling (read-only on
  uptycslabs), rule-based generator first and AI only for gaps, deterministic validation, four results (PASS / FAIL /
  INCOMPLETE / PASS WITH LIMITATIONS), benchmark early, no PR code where AI keys or bot credentials exist, fork PRs
  render-only, never the QA cluster. PR-code stages will move to node **Ui-automation** (user's own node; probe
  2026-12-17: 8 CPUs, 47 GB, 82 GB free disk, Ubuntu 22.04, **cgroup v2**, Docker 28, jenkins in the docker group;
  to fix there: `fs.inotify.max_user_instances` 128 -> 512 for 3-node kind; `~/.ssh/id_ed25519` present – purpose to
  confirm; Harbor + test apps run there, our cleanup only touches `helm-e2-*`). Today builds land on the built-in node
  (`agent any`).
- **Piece 1 (P1): `CHART_BRANCH=pr/<N>`.** `use-chart-branch.sh` fetches `refs/pull/<N>/head` (GitHub keeps it for
  open, closed and merged PRs, also forks; no login for a public repo) and combines it with main as for a branch.
  `pr/<digits>` only, no leading zeros (`pr/007` refused, never silently PR #7); `pr/abc`, `pr/7/x` stay branch names;
  a branch literally named `pr/<N>` next to PR #N = refused as ambiguous (uptycslabs has no `pr*` branches today).
  Conflict help does not invent a branch name (refs/pull does not tell it). Build title `charts: PR #<N> @ <commit>`
  (commit also for branches). Checked: chart-branch tests 33 -> 41, new breaks file 14/14 caught; real read-only
  fetch of uptycslabs PR #66 (open, kubequery: new `--disable_uptycs_protect` flag + ClusterRole) and PR #64 (merged:
  "no chart difference"); stages on PR #66: lint, unit, schemas, coverage PASSED, mutation (changed lines) 10/10
  killed, snapshots "output changed" (yellow, as designed), spec red (no spec yet – D6, until specs are drafted
  automatically).
- **Decision (user, 2026-12-17): a chart change without a spec is yellow INCOMPLETE, not red.** Red must mean "the
  change breaks something"; a missing spec means "its NEW behaviour is not tested yet" (the Jenkins run on PR #66, build of 44d44d9, was red
  only for that, every other check passed). Rule kept: it is never a full pass. How: `pr-checks.sh spec` exits 3 with
  `INCOMPLETE` (stage line `STAGE spec: INCOMPLETE – … NOT a failure of the change, NOT a full pass`), JUnit case
  `chart change has a spec` = skipped with the reason (not passed, not failed); `pr-checks.sh all` prints
  `PR CHECKS INCOMPLETE` and exits 3 when nothing failed, and a real failure always wins (exit 1). Jenkins `prCheck`
  reads the exit code: 3 = yellow + `– INCOMPLETE: new behaviour not tested (no spec)` in the build title, only for the
  Spec stage; any other non-zero exit stays red (a rejected spec or one for the wrong charts too). Checked: chart-branch
  tests 41 (D6 tests now expect INCOMPLETE), pr-checks tests +1 (missing spec + broken unit test = FAILED), Jenkinsfile
  tests, Jenkinsfile parses (Groovy); 12/12 deliberate breaks caught (exit 1 or 0 again, JUnit pass or fail, stage line
  FAILED, `all` = full pass / hides a failure / exit 0, exit 3 yellow for every stage, Spec stage red again, title
  without INCOMPLETE, other exit codes no longer red).
- **Piece 2 (P2): PR watcher – job Helm-PR-watch (`ci/jenkins/pr-watch.Jenkinsfile`, `ci/scripts/pr-watch.sh`).** Every
  10 min: 1 GitHub API call (open PRs into main, no login; 6 of the 60 calls/hour) + one git fetch of the new PR refs;
  starts Helm-automation with `CHART_BRANCH=pr/<N>`, `PR_SHA=<commit>` (queued, never waited for, never cancelling).
  User requirements (2026-12-17) and how they are met:
  - **Only the newest commit per PR:** the commit is read from `refs/pull/<N>/head` itself (GitHub's list may lag –
    then the newer one is used); an older commit is never started. A run whose PR moved on before it fetched the PR
    stops itself: `use-chart-branch.sh` with `EXPECT_SHA` exits 4 `SUPERSEDED`, Jenkins marks it NOT_BUILT (grey,
    title `– superseded by a newer commit, not tested`) and runs no further stage.
  - **No duplicate builds:** a commit is remembered (`mark`, `.cache/pr-watch/state` in the watcher's workspace) only
    after its run was queued; seen again = "started before". One watcher run at a time (`disableConcurrentBuilds`),
    pinned to one node (`WATCH_NODE`, default `built-in`). Limit: wiping that workspace or moving the job starts each
    open PR's newest commit once more (documented).
  - **One PR's build never cancels another's:** no abort/cancel anywhere (test checks the code); superseded runs stop
    only themselves.
  - Not started: PRs into other branches, commits that change no chart file (same rule as the Spec stage: tests/,
    .helmignore, *.md do not count; compared from the merge base, so main's own later changes never count) – these
    are remembered as `nochart`. At most `MAX_START` (5) starts per run, the rest next time.
  - Errors never look like "no PRs": an API answer that is not a JSON list (rate-limit message, HTML, empty) or a git
    failure = exit 2, watcher red, nothing started, state unchanged. A single PR ref that cannot be fetched = warning,
    the other PRs still start.
  Found by the tests while building (fixed): an empty PR list crashed the script (bash unset associative array); an
  EMPTY answer from GitHub was read as "no open PRs" and would have forgotten every PR.
  Checked: pr-watch tests 24, breaks 21/21 (+1 missing test found by a break: docs-only PR behind main); chart-branch
  tests 44 (+3 superseded), breaks 18/18; 12/12 deliberate breaks of both Jenkinsfiles caught; both Jenkinsfiles
  parse (Groovy); dry run against the real uptycslabs repo (read-only): `START pr/66 9249e0c… branch CON-7487: …` and
  `START pr/63 e3d5299… fork feat(k8sosquery): …`; after `mark 66` the next run starts only #63.
- **Piece 3 (P3): benchmark – the independent ruler** (`ci/scripts/benchmark.sh`, `ci/benchmark/`), user requirements
  2026-12-17 and how they are met:
  1. *Hand-written specs stay the answer key, never the tools' own logic:* charts, values keys, feature and
     expected_behavior come only from `ci/specs/pr-<N>.yaml`; before/after commits of the 53 PRs, metadata-only
     charts and 13 known bugs are pinned by hand in `ci/benchmark/benchmark.yaml`. The key proves itself before
     anything is scored (exit 2 otherwise): specs exist and match, pins exist, metadata-only charts match the code,
     every fix applies together with the others, every bug test fails on main and with only its bug present and
     passes with every fix.
  2. *Seven measures, each with its denominator, N/A with a reason, no overall score* (report + JSON).
  3. *Known bugs both ways:* a generated test catches bug X only if it FAILS with only X present (main + every other
     fix) and PASSES with every fix. Judged one bug at a time because bugs 4/5 (duplicate YAML keys) break the
     whole render and hid the others. Tests that do the opposite are listed as locking the bug in.
     Bug → PR links: #7 by a test sweep (the bug test flips at PR 11); the others from the git history of the
     feature (first commit with the faulty line). Fixes `fixes/bug-<n>.patch` are minimal benchmark fixes;
     #16's fix breaks 6 existing tests that assert today's wrong file name (incl. generated `pr18_proxy_test.yaml`).
  4. *Version/icon-only changes = metadata, recorded:* PR 20's k8sosquery change (version 1.2.0 -> 1.2.1 + icon)
     is pinned and re-checked from the code every run; the spec (kubequery only) stays the answer, so today's
     analyzer (D6 rule counts any Chart.yaml change) is wrong on PR 20 – piece 4 must learn this.
  5. *Reproducible baselines:* `ci/benchmark/results/2026-12-17-baseline/` (txt + JSON with digests of answer key,
     analyzer, generator, helm 3.22.1, helm-unittest 1.2.1); a second full run gave a byte-identical JSON.
     `benchmark.sh compare` prints every measure and every PR/bug that changed, exit 1 if a measure got worse,
     exit 3 if not comparable (answer key, PR set, partial run).
- **Baseline (today's rules):** 1a charts 52/53; 1b keys: PRs exactly right 32/53, keys found 34/53, 98 extra keys;
  2 feature 0/53; 3 spec lines with a test 0/203; 4 known bugs 0/13 (bug 16: 1 generated test locks the bug in;
  PR 48: 2 broken tests); 5 changed-code mutations caught by generated tests 157/1663 (9.4 %; 1224 only by the
  snapshot check, 282 survived; 20 PRs with no generated test count as all survived; 13 PRs not measurable:
  4 old NOTES.txt with literal "{{" the mutation tool cannot instrument, 9 generator failures); 6/7 N/A.
- **Found by the benchmark while building it (fixed):** generator self-check false pass – a chart without tests/
  ran 0 tests and printed "ok" (now creates tests/ and requires every written test to run; new generator test,
  22/22). Benchmark's own bugs caught by its tests: jq parameter evaluated against the wrong input (deeper keys
  not matched), BusyBox timeout code 143, JUnit `classname=` read as `name=`, jq context bug in the answer-key
  note (crashed the real run on PR 4 – the fixture had no empty map; added).
- **Answer-key note (decision pending with the user):** 51 of 53 specs are D5 backfills written for TODAY's
  behaviour. For PRs 6, 7 and 43 the spec names keys that are not in that PR's own values files (PR 43's own code
  used a cluster lookup; createNginxSecret came with PR 44) – shown in every report.
- Checks: benchmark tests 32/32, breaks 33/33 caught; generator tests 22/22 (+1, break of the fix caught both ways);
  answer key check OK (13 bugs proven).

## Historical answer key + Piece 4 analyzer (2026-12-17)

- **Answer key (user, Option A for all three decisions):** the benchmark judges each PR on its own code, from
  `ci/benchmark/specs/` (live `ci/specs/` unchanged – suite tests depend on them). 23 specs differ, each listed in
  `benchmark.yaml` → `spec_changes` with its reason and marked in its header; `check` refuses an unlisted
  difference or a stale entry. PRs 6, 7, 43 corrected to their original code (6: probe keys read but undeclared;
  7: fixed tolerations, no key; 43: cluster lookup, `createNginxSecret` came with PR 44). Every key added / changed /
  read on a changed line is listed (exceptions: created charts, osquery config text = one key); new lists
  `profile_keys`, `undeclared_keys` (measure 1c), checked against each PR's code (fails closed).
- **Consistency fixes made BEFORE any analyzer existed:** 40/41 (`cloudProvider` only a surrounding condition of a
  replaced line – not listed), 59/62 (`nodeGroups.enabled` added). After the analyzer ran, the key was not touched.
- **Feature without leakage:** analyzer gets only features created before the PR (no `prs`) + the PR's commit
  messages; a PR that created its feature expects `new`; `ambiguous` + candidates allowed, reported apart.
- **Catalog finding (not fixed):** `k8sosquery.configmap-name prs=[19]` – PR 19 did not touch `configmap.name`;
  PR 19's historical feature is `k8sosquery.osquery-flags`.
- **Generator input:** the benchmark hands the generator the spec without `profile_keys` / `undeclared_keys` (the
  live spec checker refuses unknown fields – the first v2 run lost 10 PRs to that format reason).
- **Analyzer rules** (`ci/scripts/analyze-pr.sh` + `lib/template-lines.awk`, bash + jq + yq + BusyBox awk only):
  values leaf diff; keys read on changed template lines (variables resolved by the assignment in force at that
  line; field reads via get/hasKey); keyless line → nearest condition, unless the same hunk under the same
  condition reads a key (a replaced line); moves (same text + conditions, context root normalised) and
  formatting-only hunks skipped; a new / removed block (opening line + ≥ 80 % of lines) does not list keys it only
  reuses; created chart → no keys; Chart.yaml version/icon only → metadata. Feature: catalog key match; unmatched
  added key → new; new + existing or tie → ambiguous (PR text may break a tie); keys pointing to a feature the PR
  text never names → ambiguous (it, new). `changes`: per hunk object, conditions, added / removed lines.
- **Results** (PLAN section 14): charts 53/53, keys found 96/96 + 12/12, PRs exactly right 49/53 + 53/53,
  feature 28/53 (4 confidently wrong), 0 missing explanations. Known limits: same-output refactors into helpers
  (58, 59, 64); PR 19 `uptycsCloud` looks like an answer-key gap – user decision.
- **Real PR #66 (no spec, unseen):** chart kubequery (version bump recorded), key `uptycsProtectDisabled`, changes:
  ClusterRole gets networkpolicies get/create/update/delete + pods patch when Protect is on; ConfigMap gets
  `--disable_uptycs_protect`. Feature answered `kubequery.admission-controllers` (one shared word "protect") – we
  judge it a new feature (network-policy isolation): a miss left for piece 7, the rule was not tuned to it.
- Checks: analyzer tests 28/28, breaks 35/35; benchmark tests 38/38, breaks 52/52; `check` OK; v2 byte-identical.

## Phase F – nightly run + which PR broke it (PROPOSED 2026-12-19, awaiting review)
Built while the user was away, uncommitted, for review before anything is committed or run in Jenkins
(`ci/scripts/regression.sh`, `ci/jenkins/regression.Jenkinsfile`, `ci/JENKINS_SETUP.md` section 12). Choices to confirm:
- **What is tested at night:** the LATEST uptycslabs main's chart code with our committed suite (helm-automation) –
  not helm-automation's own copy of the charts. That is what tells us a merged PR broke something before anyone asks.
- **Range to search:** main's first-parent merges since `merge-base(helm-automation, main)` = the last main our suite
  was brought up to date with (piece 9 / by hand). No stored state between nights (Jenkins keeps each night's archive).
- **Checks:** lint unit snapshots schemas catalog coverage (gate on). Mutation is NOT nightly (hours on this agent);
  cluster tests are not part of it either (a later step, plan E16).
- **Every answer is verified, never assumed:** red check repeated once (FLAKY if green); run on the suite's own main
  (SUITE if red there too – our problem, no PR blamed); otherwise bisect, and the culprit is reported only with BOTH
  sides seen in this run (culprit red, merge before it green). A probe that cannot run, or MAX_PROBES (10) reached
  -> INCOMPLETE with the range, no guess.
- **snapshots / catalog red = BEHIND (yellow), not BROKEN:** main legitimately changes output; until piece 9 adds the
  PR to the suite these two checks are expected to be red. The nightly names the PR to add.
- **Colours:** green = all pass · yellow = only FLAKY / BEHIND · red = INFRA / SUITE / BROKEN / INCOMPLETE.
  Slack only when not green. While piece 9 stage B is off, expect yellow BEHIND nights after output-changing merges.
- **Known limit:** bisect names ONE green -> red step; if main was broken, fixed and broken again, the next night
  (after the first is handled) names the next one.
- **"Cannot run" is not automatically our fault:** a check that cannot run tonight is also run on the suite's own
  main; if it runs there, a main PR made it unrunnable (real case found in the rehearsal: coverage cannot measure a
  chart that no longer renders) -> bisected, BROKEN by that PR. Only when it cannot run on either -> INFRA.
- Checks: nightly tests 35/35; breaks 41/41 (one planted bug at a time, all caught); Jenkinsfile breaks 13/13;
  Groovy parses. Real rehearsal (tool image, real checks, real uptycslabs main bb0a745 + 3 local fake merges:
  #9101 template comment, #9102 template that no longer renders, #9103 README): lint / unit / schemas / coverage
  BROKEN by #9102, snapshots / catalog BEHIND #9101, 27 check runs, ~2.5 min; real main alone: GREEN, 6 runs,
  no Slack message; workspace unchanged, worktree and probe ref removed.

## SPEC_FILE from the PR number (2026-12-19)
Helm-PR-watch starts PR runs with `CHART_BRANCH=pr/<N>` and `PR_SHA` only, so Spec / Generate / Validate never ran
automatically, even after QA committed `ci/specs/pr-<N>.yaml` (found while writing `ci/FRAMEWORK_GUIDE.md`, limitation L2).
Decision: the `Jenkinsfile` environment computes `SPEC_FILE` with `specFileFor(params.SPEC_FILE, params.CHART_BRANCH)`:
a given `SPEC_FILE` wins; else, when `CHART_BRANCH` is exactly `pr/<N>` (no leading zero) and `ci/specs/pr-<N>.yaml`
exists in the checked-out helm-automation, that spec is used; otherwise empty (a chart change stays INCOMPLETE, as before).
Proof: 8 Groovy cases with a fake `fileExists` (found / not committed / given wins / branch / empty / `pr/066` / `pr/66/x` /
`pr/`), static test in `ci/scripts/tests/pr-checks_test.sh` (4 planted Jenkinsfile breaks all caught).
Still manual: the watcher starts a run only for a new PR commit, so after committing a spec press Build once.

## C1 – origin gate for real-cluster steps (review 2026-12-19)
Root cause: only Cluster scenarios checked where the code under test comes from (`pr-prove.sh` reads the `origin:` line of
`ci-results/chart-under-test.txt`). The Jenkinsfile stages **Fresh install** (`when { params.FRESH_INSTALL_TESTS }` →
`freshInstall()`) and **Cluster** (`UPGRADE_TESTS` → `steps = 'check upgrade'`) ran the workspace charts – a fork PR's
charts when `CHART_BRANCH=pr/<fork PR>` – on kind on the agent (privileged kind nodes, images chosen by the chart) and on
the shared QA cluster with a cluster-admin account. Defaults are off and the watcher never sets them: one wrong tick away.
Decision: new `ci/scripts/origin-gate.sh fresh-install|upgrade` (exit 0 allowed / 3 refused / 2 usage), the same rule as
scenarios: no `CHART_BRANCH` = our own charts = allowed; otherwise only when `chart-under-test.txt` is about this exact
branch / PR and says `origin: upstream` (one origin line, use-chart-branch's exact format); everything else refused (fail
closed). Jenkinsfile `originGate(step)`: Fresh install runs only when allowed; the QA **upgrade** step only when allowed –
the read-only check still runs. Refused = stage/build UNSTABLE, reason in the title and in `ci-results/<step>-refused.txt`;
`pr-report.sh` reports it as INCOMPLETE with the reason (never PASS, never the generic "no result").
Not changed: runs without `CHART_BRANCH`, uptycslabs branches / PRs, the read-only QA check, scenarios.
Proof: origin-gate tests 19 (incl. a format contract with use-chart-branch.sh), breaks 18/18; report tests +4, breaks +6
(67/67); Jenkinsfile static test + 8 planted Jenkinsfile breaks caught; `originGate` behaviour in Groovy (rc 0 / 3 / 1,2,127).
Follow-up (not in C1): check the rendered images against `ci/cluster/image-allowlist.yaml` before install / upgrade.

## C2 – validator PASS proves a chart PR; AI plan optional (review 2026-12-20)
Root cause: `pr-report.sh` (AI plan section) added the INCOMPLETE reason "new behaviour not proven: no scenario plan (AI
planner, piece 7, not run)" whenever a chart-changing PR build had a validator report but no `ci-results/ai/result.json`.
Nothing writes that file (the cloud-agent route of piece 7 does not either), so every chart PR was at best INCOMPLETE –
even with validator PASS (guide limitation L3).
Decision (user, 2026-12-20): when the validator says PASS the PR result is PASS. The AI plan is optional: when the file is
there it is checked exactly as before (schema, stale commit, error / limit, rows not written, description mismatch,
undeclared behaviour change, planned cluster rows); when it is missing the AI line says "not used (no ai/result.json –
optional, C2)" and it is never a reason. An `ai/` folder without `result.json` counts as missing; an EMPTY or broken
`result.json` counts as present (INCOMPLETE "does not follow schema 1").
Not changed: validator missing / skipped / GAPS / ERROR / for another PR = INCOMPLETE; validator FAIL = FAIL; spec stage
INCOMPLETE = INCOMPLETE; cluster scenario results; tests/docs-only PRs; helm-automation builds ("not needed").
Trade-off accepted: without an AI plan nobody cross-checks the PR description against the code, and no cluster scenario
is REQUIRED (scenarios in `ci/cluster-cases/pr-N/` still run and count). Existing-test changes are still caught by the
validator (WEAKENED = FAIL, CHANGED = PASS WITH LIMITATIONS).
Proof: report tests 94 (13 new `[C2]`: positive, negative, edge); the 6 whose result C2 changes fail on the old script,
the other 7 pass on both; breaks: the old "no AI plan accepted" break replaced by 5 C2 breaks.

## C1b – images of the chart under test before Fresh install and the QA upgrade (review 2026-12-20)
Root cause: C1 decides WHOSE code may run on a real cluster (origin), not WHAT it runs. Only cluster scenarios compared
the rendered images with `ci/cluster/image-allowlist.yaml`. Fresh install (kind on the agent: privileged nodes) and the
QA upgrade (shared QA cluster, cluster-admin) pulled whatever image an uptycslabs branch's chart rendered – a new
sidecar, init container, webhook or hook Job image.
Decision (user, 2026-12-20, three recommended options):
1. Refused = INCOMPLETE (yellow), like C1: the chart may be fine, the image is not trusted yet; adding one is a reviewed
   change of the list. The check cannot run = red (fail closed).
2. Upgrade baseline: an image that already runs in that QA release is allowed too. The QA cluster runs
   `docker.io/bparekhuptycs/kspm:…` (fixture 2026-12-11) – not under `docker.io/uptycs/`: the list alone would refuse
   every upgrade. **Changed from the approved design (safer, same rule):** the running images come from the baseline
   `cluster-check.sh` records in step 1 (every pod's container image), NOT from `helm get manifest` – the script's
   safety rule (tested) is that it never reads manifests, and a manifest holds the release's Secrets (enroll secret).
3. Cluster scenarios keep their own matcher until H5 (shared library).
Built:
- `ci/scripts/image-gate.sh check <manifest> [--running <manifest>] [--helm-output]` – exit 0 allowed / 3 refused /
  2 error. Every `image:` field anywhere (containers, init / ephemeral, Jobs, CronJobs, hooks); Docker Hub names
  normalised; allow-list entry = prefix ending in `/` or a full image with tag/digest (exact); `docker.io/uptycs` without
  `/`, a whole registry, a not-normalised entry = broken list (exit 2). Fail closed: map / list / number / null / empty /
  line break / space / `..` / `//` image = REFUSED; empty or unreadable manifest = exit 2. `--helm-output` reads only
  HOOKS: + MANIFEST: (NOTES: is not YAML).
- `cluster-upgrade.sh` step 2b after the render: refused → that release is not upgraded or rolled back (skipped case
  naming the image, line in `ci-results/upgrade-refused.txt`), the others go on; last line "UPGRADE TEST: INCOMPLETE";
  exit code unchanged (nothing failed). Check error → FAIL, not upgraded.
- `fresh-install.sh`: (a) before any cluster, `helm template` of every install the run makes (both charts, Protect, the
  unversioned tag, the 3 node-group value sets) checked in one go; (b) EVERY install / upgrade goes through `chart_helm`:
  a server dry-run with exactly the same arguments (`--hide-secret`) on the kind cluster, its images checked, only then
  the real call. Why (b): `helm template` has no cluster, so `lookup` finds nothing – the charts use lookups (namespaces,
  compliance CRD, Gatekeeper CRD), and a chart could render an image only when a lookup finds something. Refused → the
  run stops (cluster deleted, no further cluster), `ci-results/fresh-install-refused.txt`, exit 3. Dry-run fails → that
  install fails (nothing unchecked runs). Stale refusal file removed at the start.
- `Jenkinsfile`: `imageRefused(step)` – UNSTABLE + reason in the title, never red; Fresh install exit 3 → it, other
  non-zero → error (red); Cluster stage: `upgrade-refused.txt` after an upgrade run → it.
- `pr-report.sh`: the refusal file already gave INCOMPLETE (C1); the stage line now says "REFUSED (image not allowed,
  C1b)" instead of the origin wording.
Known limits: image names inside env vars / args / ConfigMaps are not seen (not an `image:` field); the Fresh install
probe pod `registry.k8s.io/pause:3.10` is ours, not the chart's; a refused Fresh install hides other results of that run
(no verdict). Not yet run against real kind / the QA cluster (offline proof only).
Proof: image-gate tests 19, breaks 23/23 (3 gate bugs found by its own tests and fixed: an empty `image: ""` was
skipped = fail open; two misleading allow-list messages). cluster-upgrade tests 38 (+8; the render-failure test now also
requires that no later step runs, after its old break was hidden by the new fail-closed image step), breaks 42/42 (+6).
fresh-install tests 149 (+10; 3 count tests +2 cases; 7 order / "no call" checks now ignore the renders and dry-runs
every case gets first), breaks 209/209 (+14; 2 old anchors moved to `chart_helm`; the "refused before any cluster"
test now also requires that the run ends there – its break was hidden by the later checks). report tests 96 (+2), breaks 73/73
(+2; 2 old C1 anchors updated). pr-checks: new `[jenkinsfile] C1b` test, 7/7 planted Jenkinsfile breaks caught; Jenkinsfile
parses (Groovy) and a Groovy simulation of the rc / refusal rule (0 nothing, 1/2 red, 3 yellow + reason, reason file
missing -> "see the log"). Unchanged and still green: cluster-scenarios 50, cluster-run 36. `fresh-install_breaks.sh`
and `cluster-upgrade_breaks.sh` now take a break-name filter like the other breaks files.

## Piece 7 – cloud agent without uptycslabs access, docker or helm: option 2 (2026-12-20)
Facts (three one-time diagnostic cloud runs, 2026-12-20): the session proxy answers **403** for the GitHub API and web
of uptycslabs ("GitHub access to this repository is not enabled for this session"); `git fetch` of uptycslabs works;
GraphQL is blocked for every repo (so `gh pr view/create` fail, `gh api` REST works on the fork); no docker daemon;
get.helm.sh and GitHub release downloads blocked. A run that tried to pull the tool image's binaries from Docker Hub was
**refused by the cloud session's own safety check** – that route is rejected for good (not reworded, not split).
Decision (user, 2026-12-20):
1. **Option B for the PR list**: Jenkins (Helm-PR-watch, which already reads uptycslabs) writes the open PRs to the
   fork branch `ai-queue`; the agent reads only our fork. Rejected: adding uptycslabs as a source of the task – cloud
   pushes go under the user's identity, so the agent would get the user's rights on uptycslabs.
2. **Option 2 for the tools**: the agent only writes files (git / jq) and opens a draft PR; Jenkins checks the draft
   branch later in the real tool image. Rejected: a custom cloud environment installing pinned tools (GitHub release
   downloads still blocked, a second tool setup to keep equal to the image).
3. Draft PR through `gh api …/pulls -F draft=true` (REST), never GraphQL.
Safety: the queue export pushes only `refs/heads/ai-queue`, never with force, token by credential name after checking
the script is the job's unchanged copy; DRY_RUN uses no credential. Fork ruleset `protect-main` (main + `e2e-*`, empty
bypass list) stops the agent from touching main. The scheduled task stays **paused** until the Jenkins draft check exists.

## H1 – Helm-selftest job + shellcheck (review 2026-12-20, docs 2026-12-21)
Root cause: 60+ self-test files existed, but nothing ran them – a change to one CI script could break another unseen.
Decision (user, 2026-12-20): breaks (planted bugs, slow) only in the nightly full tier; quick tier on every push; fix
all shellcheck warnings and gate on `koalaman/shellcheck:v0.10.0 -S warning`; JOBS=3.
Built: `ci/scripts/selftest.sh` (run / plan / syntax; every file on its own repo copy, own process group, time limits;
GREEN only when the summary line, counts, exit code and result lines all agree – a summary that disagrees with its own
lines is not trusted; no retry), `ci/jenkins/selftest.Jenkinsfile` (pollSCM 5 min + cron 03:00, TIER auto,
`KUBECONFIG=/nonexistent`, no credentials, Slack only when a tier's result changes). Shellcheck: all warnings fixed,
two were real bugs (`benchmark.sh`, `validate-tests.sh` `local n=$1 X=…$n`).
Bug found 2026-12-21 by the first full local run: selftest.sh passed its own `RESULTS_DIR` / `ONLY` / `JOBS` /
`BASE_REF` to the files it runs, which read the same names – with `RESULTS_DIR=/tmp/st` ~70 tests in 6 files failed
falsely. Fixed (`env -u …`), test `[env]` + a planted break. Jenkins never set them, so the job was not affected.
Proof: selftest tests 32, breaks 61/61; quick tier 33/33 GREEN (2026-12-21, validate-schemas needed `--network=host`:
the laptop's Docker DNS cannot resolve names); 102 scripts shellcheck-clean.
Shellcheck gate (built 2026-12-21, user approved the design): the job runs `koalaman/shellcheck:v0.10.0` pinned by
digest, `-S warning -f gcc`, on every tracked `ci/*.sh` (`--network=none`, workspace `:ro`, no credentials), in both
tiers, before the tests. Its exit code (`SHELLCHECK_RC`, by name), output and file list go to `selftest.sh`, which adds
ONE row `shellcheck` to the verdict, summary, JUnit and Slack – chosen over a separate stage so the title and Slack can
never say GREEN while shellcheck is red. Fail closed: GREEN only with exit 0 + empty output + the list equal to the
repo's tracked `ci/*.sh`; exit 1 + findings = RED with them; everything else (exit 0 with output, exit 1 unreadable,
2-4 / 125, not a number, missing file, subset list) = RED "not trusted". The tests still run after a red shellcheck.
`-S warning` means info notes (SC2086) do not fail it – as approved.
Proof: selftest tests 47 (+15 `[shellcheck]`, `[jenkinsfile]` +13 checks), breaks 92/92 (+20 script, +11 job); Groovy
parse OK; real run on a copy of the repo with the Jenkinsfile's exact commands: clean -> GREEN "102 scripts clean";
one planted SC2034 warning -> exit 1, RED row with file:line, JUnit failure, Slack text, repro reproduces it. The gate
caught 2 real directive-parse errors in its own new test file (comments starting `# shellcheck …`) before commit.
Open: job not yet created in Jenkins; first full nightly run not yet seen.

## H2 – watcher memory survives a wiped workspace (review 2026-12-21)
- **Problem:** merge-watch kept its memory only in `.cache/merge-watch/state` of the Helm-PR-watch workspace. A missing
  file meant "first run": every merged PR in the API window became `baseline`, so a PR merged while the memory was lost
  was never sent to Helm-add-to-suite – silently. (pr-watch: a lost state only re-tests open PRs once – wasteful, safe.)
- **Part 1 (built):** no state file -> the memory is rebuilt from `ci/features/catalog.yaml` (the checkout's). A merged
  PR the catalog lists (`features[].prs` or `not_features[].pr`) = handled (`baseline`); one it does not list goes
  through the normal start path (merge commit on main, MAX_START per run, `mark` after the start). check-catalog.sh
  requires every PR on main to be in the catalog, so nothing old is restarted and nothing new is lost. A
  `# WARNING: no state file – memory rebuilt from the catalog …` line is printed. Fail closed: no / unreadable / empty
  catalog or a non-number PR entry -> exit 2, nothing started, no state written. With a state file the catalog is
  not read. After a wipe a merge still waiting for QA may be started once more: harmless (add-to-suite reruns are
  deterministic – the grep -q race fixed 2026-12-21).
- **Rejected:** memory on a git branch of the fork (token write every 10 min), Jenkins archived artifacts (lost with old
  builds, extra plugin).
- **Part 2 (built 2026-12-21):** `ci/scripts/watch-state.sh restore|save` + Helm-PR-watch stage **Memory** (first) and
  `post { always }`. Kept in `$JENKINS_HOME/helm-watch-state/` (made with mode 700): **4 files, not 2** – piece 7 added
  `ai-drafts-started.txt` and `ai-fired.txt`; losing the latter would start the cloud agent again for every PR.
  - restore: the store is the truth (saved at the end of every run); a file the store does not have keeps the
    workspace copy (first run after the switch). Cannot read -> **red, nothing started** (fail closed: running on
    would start PR runs / merges / the agent twice).
  - save: always (also red / aborted runs), atomic (temp file in the store + mv), never deletes a store file, refuses a
    non-file in its place; **only when restore worked** (else a stale workspace copy overwrites good memory). Failure
    -> YELLOW + title note. Only the 4 fixed files; the store may not be inside the workspace.
  - merge-watch's rebuild WARNING -> YELLOW once (merge-watch writes its memory at the end of plan).
  - Not merged line by line (union): the store copy is always at least as new as the workspace's, and a union of
    merge-watch states could hold two statuses for one PR.

## H4 – upgrade matrix from released chart versions on kind (review 2026-12-21)
- **Problem:** E3 upgrades only what the QA cluster runs. An upgrade from an older RELEASED version (what customers
  run) could break – renamed object, immutable field, removed key – with every check green.
- **Decided (user, 2026-12-21):** the newest release of each of the **3 newest minor lines** per chart (`UM_LINES`,
  1–5), from the published Helm repo `uptycslabs.github.io/kspm-helm-charts` (packages = GitHub release assets, sha256
  from the index checked every run, cached). Pre-releases not used. Runs **every night** on tonight's main (Helm-regression,
  `git archive refs/regression/main charts` -> `UM_CHARTS_DIR`) and by hand with the Helm-automation checkbox
  `UPGRADE_MATRIX` (**default off**: ~15–25 min).
- **How:** one new kind cluster per line (both charts share it), Helm 4, Kubernetes 1.30: install released -> healthy ->
  `helm upgrade --reset-then-reuse-values` -> version / healthy / nothing left / CRD diff -> rollback to revision 1 ->
  healthy. Bug #12 (ComplianceRule conflict) = known-bug skip + `--force-conflicts`, as E3. CRD difference = WARNING
  (helm never updates `crds/`). An old release that does not install here = INCOMPLETE (not this build's fault).
  Images through image-gate (C1b); fork code refused (C1 step `upgrade-matrix`).
- **Result never a false PASS:** pr-report.sh reads `upgrade-matrix.txt` (FAIL -> FAIL, INCOMPLETE -> INCOMPLETE,
  summary line cross-checked with the lines, no check at all = INCOMPLETE), not the JUnit file (skipped = "passed").
- **Cleanup:** `finally` removes `helm-um-b<build>-` / `helm-um-n<build>-` with volumes; sweep-kind.sh also sweeps
  `helm-um-*` older than 6 h (agent died).
- **Rejected:** all releases (≈60 installs, hours), upgrading in place on the QA cluster (shared, one version only),
  a bisect for the nightly matrix (each run ~20 min).
- **Real run (2026-12-21):** Jenkins #69 was YELLOW, all 6 packages "not matching the sha256": curl without `-L` saved
  GitHub's redirect as an empty file (the check worked – nothing unverified was installed); fixed in 105ea7b
  (`-L`, https only, max 5 redirects; empty download named). **Jenkins #70 GREEN: 51/51 checks** – k8sosquery
  1.5.0 / 1.4.4 / 1.3.13 and kubequery 1.3.5 / 1.2.9 / 1.1.6 each installed, upgraded to helm-automation's charts
  (k8sosquery 1.5.0, kubequery 1.3.5), healthy, nothing left behind, kubequery CRDs unchanged since 1.1.6, rolled
  back, healthy; 3 clusters in ~21 min, none left. Bug #12 did not appear (fake tenant: the agent never edits the
  rules); the known-bug path stays covered by the tests.

## Piece 7 – draft check + event start of the cloud agent (2026-12-21)
- **Schedules:** Helm-PR-watch 3 runs a weekday, `TZ=Asia/Kolkata` `H(0-29) 9,12,15 * * 1-5` (was every 10 minutes –
  noisy for 1-3 PRs a month); Build Now stays the instant path. Helm-AI-draft-check: started by the watcher + safety
  net `H 18 * * 1-5` IST + `DRAFT_PR=<N>`. The cloud task: **no schedule** – a daily safety-net run was rejected (empty
  runs cost usage and add noise); the watcher is the only clock.
- **Start the agent:** the task's API trigger (research preview, beta header `experimental-cc-routine-2026-04-01`,
  subscription usage, no API key). GitHub-event triggers were rejected for now: they need the Claude GitHub App on
  uptycslabs (org decision). `ai-agent-fire.sh plan` reuses the agent's own planner, so Jenkins starts it exactly when
  the agent would find work. Fix 1: the request names the PR (`Draft ONLY PR #<N>`, `ONLY=<N>` in ai-draft-plan.sh) so a
  PR the agent fails on cannot block newer ones. Fix 2: 2 h grace before "agent started, no draft" turns yellow; no
  automatic re-start after that (a person decides, `AGENT_REFIRE=<N>`) – avoids paying for a loop.
- **Token safety:** credential `claude-ai-drafts-fire-token` only in the last stage, after the exact URL
  (`https://api.anthropic.com/v1/claude_code/routines/<id>/fire`, anchored, dots escaped) and the unchanged
  `ai-agent-fire.sh` were checked; passed by name; curl reads the header from stdin (never in argv / logs); a start is
  remembered only on 2xx. The fire URL is not secret and is the Jenkinsfile default (a declarative `parameters {}`
  block resets defaults typed into Configure, and timed runs use defaults).
- **Draft check:** only OUR scripts run (the draft's own files are copied as data, never executed); guard base = the
  draft's parent, which must be in helm-automation's history (rejects drafts on other bases); only added files are
  copied onto the CURRENT helm-automation; ERROR is never remembered (retried). Verdict -> colour -> next step in plain
  words on every line, in the title and Slack (JENKINS_SETUP 14). Results to the Jenkins build + Slack (option 2a), not
  as a comment on the draft PR (would need a write token in that job).
- **Open:** state files live in the jobs' workspaces (`.cache/pr-watch/ai-fired.txt`, `ai-drafts-started.txt`,
  `.cache/ai-draft-check/checked.txt`); a wiped workspace means at most one extra start / check per PR – H2 part 2
  moves them out with the merge-watch state.

## Piece 7 – first real agent run: push blocked -> permission in the task prompt, branch only (2026-12-21)
- **Seen:** the laptop fire test (HTTP 200) started a real run. The agent drafted PR #63 (spec + tests + notes), the guard
  first REJECTED its commit (a Co-Authored-By line after `AI-Draft-For`), then said OK; the push + draft-PR command was
  **blocked by the cloud session's safety check**. Cause: permission came only from `draft-tests.md` (a file), never from
  the task prompt – the check accepts only the prompt. The fire text ("run Step 1 only") was correctly ignored.
- **Docs facts (code.claude.com/docs/en/routines):** pushes and PRs are made as the owner's GitHub user; `claude/` is only
  a default, not enforced – GitHub rules are the only hard limit ("a rule that access can bypass doesn't block a run's
  push"); fire text is inert unless the prompt opts in.
- **Decided (user):** branch only – the agent pushes `claude/ai-tests-pr-<N>` and opens **no PR** (one action instead of
  two, nothing lost: Jenkins checks the branch, Slack carries a GitHub compare `review:` link, QA can open a PR in one
  click). Task prompt now (a) opts in to exactly `Draft ONLY PR #<N>` from the fire text (else fix 1 never worked) and
  (b) allows exactly that one plain push after the guard said OK – no other branch, force, tags, PR, merge.
  `draft-tests.md`: no PR step, `AI-Draft-For` must be the last line.
- **Open risk, stated plainly:** GitHub would accept a push by the task to `helm-automation` / `ai-queue` (unprotected,
  same identity as Jenkins and the owner). Kept to the draft branch by prompt + instructions + cloud safety check +
  guard, not by GitHub. Recommended: ruleset blocking force push + deletion on both (no bypass).

## Watcher reads GitHub with helm-bot-github-token (2026-12-21)
- **Seen:** Helm-PR-watch red: `could not list open PRs … 403`. Most likely GitHub's limit for requests without login
  (60 an hour per IP address, shared with everything behind the Jenkins machine's IP) ran out after many Build Now
  runs in one day.
- **Options shown:** (A) leave it (fine at 3 runs a day); (B) read with a token – a separate **read-only** token was
  recommended (harmless if it leaks), the existing write token offered as the alternative. **User chose the existing
  `helm-bot-github-token`** ("proceed to use current"), accepting that a write token now also reaches the first two
  stages.
- **Built:** `ci/scripts/lib/github-list.sh` (`gh_list`, used by pr-watch.sh and merge-watch.sh): token from
  `GH_READ_TOKEN` to curl on **stdin** (never argv); characters no GitHub token has -> not sent. Plain reasons: limit
  used up (which limit, refill time HH:MM UTC), network, HTTP code + GitHub's text. **401 (expired / revoked) -> read
  again without login** + `# WARNING …` -> job YELLOW "renew it" – an expired token must never stop PR runs (before
  this change it only affected the AI queue stage). Job: function `readGitHub` – only the plan step gets the token,
  by name, after `git diff --quiet` on the script + lib; credential missing -> read without login + YELLOW; `mark`
  and other stages never see it. The YELLOW title wording changed from "one AI step" to "one step" (memory store and
  token notes are not AI steps).
- **Limits of the mitigation:** the token is still a write token (Contents + Pull requests on the fork) – the scripts in
  those stages only parse GitHub's JSON as data and never run PR code; the unchanged-script check runs first.

## Test case list per build (2026-12-21)
- **Asked (user):** after a build, show every test case by a clear name in simple words, with its result and how to
  reproduce it, in a report file anyone can read.
- **Decided (user):** HTML + text (+ JSON for tools); all groups, coverage as a summary.
- **Built:** `ci/scripts/test-report.sh` (tool image, no credentials) reads only the JUnit files and
  `validate/report.json` the stages already write – no stage changed. Jenkinsfile `testCaseList()` after `pr-report.sh`
  (so the header shows the RESULT) and before Slack (link line added to `slack.json`); `ci-results/*.html` archived.
- **Safety rules kept:** the list never decides or improves the RESULT; an unreadable or missing result file is a FAILED
  row naming it + exit 3 (yellow), never a shorter all-green list; old lists are removed first; names are escaped, no JS.
- **Choices worth knowing:** a changed snapshot is LOOK on a PR/branch build (a reviewer decides) but FAIL on our own
  branch; uncovered spec promises are LOOK. Known-bug reasons come from the test's `skip: reason` (the JUnit message only
  repeats the name). Repro lines use `$T env NAME=value …` (docker `-e` after the image would not work); for PR builds
  the header names the first step `use-chart-branch.sh`. Every Repro form was run once by hand.
- **Also fixed:** a rare false red in `pr-checks_test.sh` (E1 check: `grep -A6 … | grep -q` under pipefail, SIGPIPE) –
  reads the text first, as the file already does elsewhere.

## Piece 7 – approval flow and schedule (2026-12-22)
- **Decided (user):** Helm-PR-watch once a weekday at 09:00 IST + Build Now (both do the same). The draft check follows
  the agent at once. 3 Slack messages, 30 minutes apart; nobody approves -> the build passes. Approved -> Helm-automation
  starts automatically; approved later -> the next watcher run or by hand. No pull request in our fork.
- **Approval = the push to helm-automation**, not a Slack reply (an incoming webhook only sends) and not a Jenkins button
  (the files must be pushed anyway; one action instead of two). Same "reviewed" rule as add-to-suite.sh.
- **The watcher asks a second question.** "Is there a new PR commit?" can never see a late approval (the PR does not
  change). `approved-tests.sh due` compares PR commit + fingerprint of the approved files with one shared memory.
- **One memory for automatic and manual runs:** Helm-automation records every PR run with approved tests. An automatic
  duplicate stops as NOT_BUILT; a run by a person always goes ahead (needed after an infrastructure failure). Aborted runs
  are forgotten. "queued" for more than 12 h without a build = lost, started again.
- **Waiting without an executor** (`agent none`, a few seconds of node per look), no `disableConcurrentBuilds`: one PR
  waiting 90 minutes must not block another. The memory of checked drafts moved from the workspace to
  `$JENKINS_HOME/helm-watch-state`, written under a lock; a draft is taken by exactly one run (4 h limit if that run dies).
- **One Slack message, not two:** a READY / GAPS draft is announced by the approval message only.
- **GitHub API** is asked only after an approval / per reminder (is the PR still open?), without login; no answer = not
  started, asked again.
- **Add to suite is hybrid (2026-12-24, user decision):** after a merge a person can start Helm-add-to-suite at once
  (only `PR_NUMBER` + PUBLISH), else the next Helm-PR-watch run starts it. Both may happen: the job first checks whether
  the PR / the test is already in the suite and adds only what is missing. It never overwrites a person's commits on
  `auto-tests/pr-<N>` (before, every publish forced the branch). Automatic saving stays off (`PUBLISH_MERGES`) until the
  first real merge's practice run was looked at.
- **Helm-nightly is now called Helm-regression (2026-12-24, user decision):** it reruns the whole suite on the latest main, by
  hand too, not only at night. Renamed everywhere: job, `ci/scripts/regression.sh` (+ `-message.sh`, tests),
  `ci/jenkins/regression.Jenkinsfile` (= the job's Script Path), `ci-results/regression/`, `refs/regression/`.
- **Helm-selftest Slack (2026-12-24, user decision):** plain words for the group; every full run (a missing morning message =
  it did not run), a quick run only when its result changes, always when a run did not finish.
- **Helm-selftest: long files in parts (2026-12-25):** the first night run was red because 4 files did not end within their
  time limit. Not the limit was raised: the files run in parts at the same time (`lib/parts.sh`, `SPLIT`), and selftest.sh adds
  the parts up – red when a test ran in no part. Pretend clusters that never get ready wait 2 s (`KIND_WAIT`, tests only).
- **Night jobs in India time (2026-12-24):** Helm-regression ~02:00 IST (since 2026-12-25 ~00:00, see below), Helm-selftest full tier ~03:00 IST (TZ=Asia/Kolkata;
  before, the Jenkins server's clock decided). Both take up to ~4 h, so they end before Helm-PR-watch at 09:00 IST.
- **Cluster tests every night (2026-12-25, user decision):** Helm-regression also runs fresh install, the customers' options and the
  cluster cases of merged PRs on tonight's main (`regression-clusters.sh`), each with a tick box, on by default. Start moved to
  ~00:00 IST so the longer run ends before Helm-selftest (03:00). The three cluster scripts are used unchanged. A PR's cases
  run only when main's history has its merge ("Merge pull request #N" or "(#N)"): approved tests can reach our branch before
  the merge and would be red every night. A cluster that could not be made, or an image that could not be downloaded, is
  yellow, never blamed on the chart. No bisect: one probe would take 10-20 min.

## QA enrollment checks (2026-12-22, real kind run 2026-12-23)
- **Why:** a pod can be Running 1/1 while the agent sends nothing. Kind clusters use a fake Uptycs address, so only the
  QA cluster (stack alphacentauri) can prove enrollment. Split agreed with the user: kind = fast and negative tests,
  QA cluster = real enrollment and features.
- **Built:** `ci/scripts/cluster-agents.sh`, read-only, three groups: settings delivered / enrolled and sending data /
  features active. Statuses PASS, FAIL, BLOCKED, OFF, UNPROVEN, KNOWN, FIXED?.
  - `CLUSTER_TESTS`: once, after the check. `UPGRADE_TESTS`: before, after the upgrade and after the rollback, inside the
    same lock. A red agent check never stops the run and never prevents the rollback.
  - `UPGRADE_AGENT_CHECKS=0` turns them off in `cluster-upgrade.sh`. Stage limit 45 min, with upgrade 120 min (was 90).
- **Choices worth knowing:**
  - "Enrolled" = Uptycs answered 200 on the agent's requests since the window start; a container started inside the window
    must also show a NEW enrollment.
  - Only flags the chart owns (`tls_hostname`, `enroll_secret_path`) are compared with the node: Uptycs rewrites the rest
    of the flags file after enrollment.
  - A switched-on feature whose dependency is missing (Gatekeeper on QA) is BLOCKED, never a pass.
  - Old problems of the QA cluster are listed in `ci/cluster/known-qa-issues.yaml` and matched **per problem line**, so a
    known problem cannot hide a new one on the same check. Secrets are never read; everything shown is masked.
- **Real read-only QA run (2026-12-22):** exit 0, 11 PASS, 5 KNOWN. The upgrade path with agent checks has **not run on
  the QA cluster yet**.
- **Tags follow `helm upgrade`?** Two checks in `fresh-install.sh`, on kind only (tags on QA would change real assets).
  Real run 2026-12-23 (laptop, Kubernetes 1.30, Helm 4): **both FAIL, two different causes:**

| Customer does | What happens | Cause |
|---|---|---|
| changes `configmap.data.tags`, `helm upgrade` | the ConfigMap changes, the node keeps the old tags until someone restarts the pods | chart: no checksum of the ConfigMap on the pod template, so osquery is not restarted (known question under "Other observations") |
| removes all tags, `helm upgrade` | the old tags stay **even after a restart** | image 5.23.1.31, `/usr/local/bin/entrypoint.sh` line 53: runs `osqueryd --osquery_tags` with an empty value; the old tags file is left as it was. Same effect as QA-2 on the QA cluster |

  Behaviour confirmed, **intent open – ask the chart/osquery owners before calling them bugs** (checked 2026-12-23):
  - Changed tags: a running pod is not restarted by a ConfigMap change – normal Kubernetes behaviour; neither values.yaml nor
    PR #4 (CON-4559) says a restart is needed.
  - Removed tags: the same in images 5.12.1.11, 5.22.1.14 and 5.23.1.31. `osqueryd --osquery_tags` replaces tags, but
    refuses an empty value with its own message, and no documented way to clear them was found. Keeping them may be wanted:
    tags are also set by hand on hosts with this flag, and losing those was reported as a problem on Windows (Slack
    #osquery-dev-cs, 2025-09-10). A fix must not wipe hand-set tags.
  Impact: the node's tags file keeps the old tags (not checked in the Uptycs UI). Until this is decided, both checks are red
  on a cgroup v2 host. The current Jenkins agent (cgroup v1) skips them.
- **`FRESH_PRELOAD_IMAGES=1`** (default 0) for a machine whose containers cannot look up names (laptop with Cloudflare
  WARP): pulls the images on the host, after the image check, and copies them into every kind node.
  `docker save | ctr images import`, **not** `kind load docker-image`: that imports with `--all-platforms`, while Docker's
  containerd image store keeps only this machine's platform -> "content digest ... not found" (first real run). The node
  is asked afterwards whether each image is there. Lesson: the fake `kind load` always worked, so only a real run found it.

## Cluster feature tests (2026-12-24)
- **Why:** every cluster run installed with almost only default values. Unit tests prove the YAML of an option, not that
  Kubernetes and the running agents do what it promises.
- **Built:** `ci/scripts/cluster-features.sh` (own temporary kind clusters, never QA), groups `namespace`, `options`,
  `failures`. `ci/scripts/upgrade-matrix.sh` now installs the released versions with a customer's own settings and checks
  that they are still used after the upgrade and the rollback (`UM_CUSTOMER=0` = off).
- **Jenkins:** Helm-automation, tick `CLUSTER_FEATURES` (default off, same origin and image gates as Fresh install). OPEN
  is listed in the report, never red. Not in Helm-regression yet.
- **Real runs (laptop, Kubernetes 1.30, Helm 4):** features 39 PASS, 0 FAIL, 4 OPEN; upgrade from 3 released versions of
  each chart 62 PASS.
- **OPEN = the chart or image does this today, intent not known – ask the owners before calling it a bug.** Shown as a
  skipped test, turns PASS by itself when it changes:

| Question | What happens |
|---|---|
| Both charts in one namespace? | the second install is refused: both create a Secret named `nginx-secret` |
| New CA / enroll secret with `helm upgrade`: osquery? | the node keeps the old files until someone restarts the pods (the image copies them at start, the chart has no checksum) |
| ... kubequery? | the mounted files change after up to ~70 s, but the process is not restarted (its log still showed the old secret) |
| Enroll secret in the log? | kubequery 5.2.6 writes it in plain text (`msg=enrolling ... request=`) – image, not chart |

- Limits: about 3 kind nodes fit into the default 128 inotify instances, so clusters run one at a time. A cgroup v1 host
  (the Jenkins agent) skips the 4 checks that replace an osquery pod. The API server's own call to the webhook is not
  tested: without real enrollment kubequery does not serve it.

## AI drafts: every case tested, and learning from QA (2026-12-24)
- **Why:** the first real draft (PR #66) looked fine but covered 2 of the 7 cases the PR changes; QA found missing ones by
  hand (the setting as the text "false", the setting left at the chart default). An AI that only reads code guesses which
  cases exist, and its own word that all are tested is no proof.
- **Checklist (steps 1 and 3):** `find-cases.sh` renders the chart before and after the PR with every kind of input and
  lists what changes. Helm-PR-watch puts the list next to the PR in `ai-queue`; the agent works through it.
- **Proof (steps 2 and 4):** Helm-AI-draft-check makes the list **again itself** (never the agent's copy), wants a test
  the validator accepted, or a reason, for every case, and repeats every test (flaky check).
- **Learning (step 5):** `draft-score.sh` (numbers per draft), `draft-compare.sh` (what QA kept, changed, deleted, added),
  `lessons.sh` (suggested lessons), `draft-learn.sh` (runs them in Jenkins, JENKINS_SETUP 14b).

| Decision | Why |
|---|---|
| Scripts only suggest lessons; a person commits them | a wrong lesson would spoil every later draft |
| Lessons are our own fixed sentences; from the PR only the name of a setting | text of a PR must never become an instruction for the agent |
| At most 20 lessons; a mistake that comes back becomes a check in code | a long list is not followed, a check always is |
| A score never changes a result or a colour | it measures the AI, not the PR |
| "Not checked" is null, never 0; ERROR / CONFLICT / SUPERSEDED get no score | a missing number must not look like a bad or a perfect draft |
| Tests are compared by what they do, not by name | a renamed test is not a lesson |
| Compared only when every file is `# REVIEWED` and no `REVIEW BEFORE COMMITTING` is left (as `approved-tests.sh`) | else the draft is compared with itself and looks perfect |
| Scores in Jenkins' memory folder, not in Git | no push right for this job; the history is lost if that folder is lost |

- **Measured (rehearsals on a laptop with a fresh agent, before the lessons existed):** PR #66: 2 of 7 -> 7 of 7 cases, READY.
  PR #62: 9 of 15 -> 14 of 15, BROKEN for 1 wrong test of 31. Two PRs only, so a person's review stays necessary.
- **Cluster tests by the agent (2026-12-25):** only data in the fixed scenario format, at most 3 a PR, run only for PRs proven
  to come from uptycslabs, and a draft is never READY before they are proven (fail on main, pass on the PR). Laptop proof with
  fresh agents: 16 of 16 cluster tests correct (PR #30, #49, #58, #61, #62, #66). Not seen in the real Jenkins yet.
- **First try on PRs never used for the rules (2026-12-25, PR #30, #49, #58):** 35 of 39 unit tests correct, 0 flaky; 1 READY,
  2 BROKEN – every wrong test was found by the check. After the rules and two validator fixes it led to, second drafts:
  PR #30 8 of 8, PR #58 25 of 25 (223 of 230 breaks). So a person's review stays necessary.
- **Proven in the real Jenkins:** checklists in `ai-queue` (24 Dec, PR #63 and #66); Helm-AI-draft-check #14 (Learn, nothing to
  do) and #15 (PR #63 CONFLICT -> no score). **Not yet:** saving a score, comparison and lessons after an approval, and
  whether the lessons help – with the next PR that changes a chart.
- **Limits:** two settings changed together, and kinds of list items only the PR introduces, are not on the checklist.

## Helm Automation Test Report (2026-12-25)
- **Why:** the page `test-cases.html` was one long table, and Jenkins showed it without any style. Now: tabs, versions side
  by side, a summary at the top of every test tab, the reason for the result in words, build number, date and commit.
- **Short names** for tabs and stages, chosen by QA: Unit Tests, Feature Catalog, Test Quality (Mutation), PR Tests (Cluster
  scenarios), Install Tests (Fresh install), Upgrade Tests (Upgrade matrix), Feature Tests (Cluster features). Only the
  Helm-automation pipeline and the report; parameters, scripts, result files and Helm-regression keep their names.
- **Style in its own file** (`test-cases.css`) + a copy in the page; no JavaScript. **Proven in the real Jenkins**
  (#78, PR #66, 2026-12-25): colours, tabs and logo show; only the font is the computer's own. Way out for the font: Resource Root URL.
- **Nothing is guessed:** a cluster test shows the Kubernetes version its script recorded (JUnit property), a test without a
  mark shows "not recorded" as author, an INCOMPLETE build says whether it stopped or could not prove something.
- **PR #66** (reviewed before this mark existed): its tests show "AI, file changed in review", because its header only says
  "+ edge 3 and 4". The approved file is left as it is.
- **What we tested:** the top bar shows the PR number on every tab, linked to GitHub ("helm-automation branch (no PR)" without
  one); the Overview has a box with PR, Jira, promise and charts (from `ci/specs/pr-<N>.yaml`) and the commit. No spec or an
  unreadable one = the box says so. The text after "PR #66" in the heading is the last commit's message, not the PR's name.
- **Left for later:** time per step and comparison with the last build (not saved today).

## Helm Regression Test Report (2026-12-28)
- **What:** the same page for Helm-regression (`ci-results/regression/test-cases.html`, link in its Slack message). Same script
  and template (`test-report.sh`, `REPORT_KIND=regression`), started by `regression-page.sh`. Sample pages reviewed by QA first.
- **Page and Slack always agree:** the verdict is read from the Slack message made just before. "All good" with a failed test in
  a result file = INCOMPLETE on the page and a note in Slack.
- **Not tested is not failed:** no cluster, no image, a broken case file, a step that did not start or stopped halfway = "needs
  a look" with the reason; a part that did not finish has its own row, so its passed tests cannot look like a full pass.
- **Only tonight's first run** of each check is listed; repeats and the older commits of the PR search are not. The PR they
  found is on the Overview and on Needs attention, with who acts next.
- **Left out:** AI test cases, PR spec, Test Quality and QA cluster (they belong to one PR's build). Merged PR Tests says that
  only PRs with a saved cluster test (`ci/cluster-cases/`) are repeated on a cluster.
- **A problem with the page never changes the result:** the message is sent with a note instead of the link.
- **Not yet:** seen in the real Jenkins. A second Kubernetes version for the cluster tests is a separate step.

## AI Test Review page (2026-12-28)
- **What:** a page per AI draft for the person who approves (`draft-page.sh`, `lib/draft-page.jq`, `lib/draft-page.css`). Samples of
  PR #66 (first draft) and PR #63 (conflict) were reviewed by QA first.
- **One approval per PR stays, by anyone in QA who can push:** the AI writes both the promises and the tests, so a misunderstanding is in
  both, and no automatic check would notice it.
- **The page never decides:** the verdict comes from `record.json`. READY with a wrong test, a missing situation or no result behind it =
  "The results do not fit together", no approval commands.
- **Rejected drafts:** their files are not kept and not shown, only the reason.
- **Corrected advice:** messages and guide said "fix it on the draft branch". Tried on 2026-12-28: a second commit there = REJECTED. Tests
  are corrected locally, between the approval commands. "Delete the branch for a new draft" was incomplete too: the watcher
  remembers the PR, so Helm-PR-watch also needs `AGENT_REFIRE=<N>`.
- **Slack in the same words (2026-12-28):** the result message comes from the same template as the page, so the two cannot differ. If a
  page cannot be made, Slack gets the line of the check instead.
- **Proven in Jenkins:** page and link in build #18 (PR #63, conflict). Not yet: the link in the approval message (comes with the next AI
  draft that can be approved).

## Images for temporary clusters: downloaded once (2026-12-29)

- **Why:** Helm-regression #15 was red with the same company main that passed three nights before. The build log shows "429 Too Many
  Requests" from Docker Hub: every new cluster downloaded both agent images again, until the download limit was reached. Slack
  said "problem found", as if the charts were broken.
- **Now (`KIND_PRELOAD=1`, `lib/kind.sh`):** the agent downloads an image only when it does not have it yet (the tags are fixed), and
  `kind_create` copies it into every node. The charts use `pullPolicy: IfNotPresent`, so the node downloads nothing.
- **Where:** Helm-regression, all four cluster tests: the Upgrade matrix stage sets it, `regression-clusters.sh` has it on by default (the
  install test uses its own `FRESH_PRELOAD_IMAGES=1`). Since the same evening also Helm-automation (PR Tests, Install Tests, Upgrade Tests,
  Feature Tests) and the cluster tests of Helm-AI-draft-check. Started by hand it stays off.
- **Install Tests:** `fresh-install.sh` makes its clusters itself, so with `KIND_PRELOAD=1` it also looks for the kind node image, and ends
  with exit 3 and `fresh-install-not-tested.txt` when an image cannot be had or copied. Jenkins is yellow and the report says
  INCOMPLETE with the reason; it is not called "image not allowed". A chart failure found before that stays red.
- **An image that cannot be had:** two tries, then "could not be tested" (yellow) with the reason, and no cluster is made. Never "failed".
- **Not covered:** an image that is not one of the charts' fixed test images is still downloaded by the node.

## Test result files Jenkins can always read (2026-12-29)

- **Why:** Helm-selftest #19 passed all 98 files, but Jenkins ended it yellow with an empty Test Result page ("failed-to-read").
  The breaks files shorten test names with `cut -c1-90`; busybox `cut` counts bytes and cut a "…" in half. One such byte and
  a strict XML reader refuses the whole file. Only the night run prints that name, so the runs after a push were green.
- **Now:** `junit_close` (`lib/junit.sh`) repairs such characters for every report, with `jq` in the tool image and `iconv` on the agent.
- **And if a file is still not readable:** `selftest.sh` checks its own `junit.xml` and is RED with the reason, in the summary and in Slack.
