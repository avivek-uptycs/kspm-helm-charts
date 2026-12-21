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
| `pr-checks.sh all\|spec\|lint\|unit\|snapshots\|schemas\|catalog\|coverage\|mutation` | The PR checks. Jenkins runs one stage at a time; `all` runs every stage, keeps going after a failure and prints a summary. Logs in `ci-results/<stage>.log` | C1 |
| `test-report.sh` | Test case list of a build (Jenkinsfile `testCaseList()`, after `pr-report.sh`, before Slack): reads `$RESULTS_DIR/junit-*.xml` + `validate/report.json`, writes `test-cases.txt` / `.html` / `.json` – every test case in plain words, its result, Repro; failed / need a look / skipped first; coverage as a summary in the text. Adds a link line to `slack.json` when `BUILD_URL` is set. Env `RESULTS_DIR` (ci-results), `CHART_BRANCH`, `CHART_REPO`, `SPEC_FILE`, `BUILD_URL`, `TOOL_IMAGE`. Exit 0 / 3 incomplete (unreadable or no results) / 2 not written | – |
| `use-chart-branch.sh <repo> <branch>` | Puts the charts of a developer branch, combined with the latest main of that repo, into the workspace (our tests stay). Fails if the branch conflicts with main (developer must pull main). Nothing is committed or pushed. `<branch>` = `pr/<N>`: the PR's newest commit (`refs/pull/<N>/head`). `EXPECT_SHA` (from the PR watcher): the PR moved on -> exit 4 SUPERSEDED, nothing tested | C2, P1, P2 |
| `pr-watch.sh plan` / `pr-watch.sh mark <N> <sha>` | P2 PR watcher logic (Jenkins job Helm-PR-watch, `ci/jenkins/pr-watch.Jenkinsfile`): lists open PRs into uptycslabs main (GitHub API, read-only; with `GH_READ_TOKEN` = helm-bot-github-token from Jenkins: 5000 requests/h, else 60/h without login – `lib/github-list.sh`, plain reasons for limit / refused token / network), prints `START pr/<N> <sha> <branch\|fork> <title>` for each PR whose newest commit changes chart files and was not started before (D6 rule: tests/, .helmignore, *.md do not count; compared from where the PR branched off). `mark` remembers a commit after its run was queued (`.cache/pr-watch/state`). `MAX_START` (5) per run. API/git errors: exit 2, nothing started, state unchanged | P2 |
| `merge-watch.sh plan` / `merge-watch.sh mark <N> <merge sha>` | Piece 9 merge watcher (stage "Watch merges" of Helm-PR-watch, param `WATCH_MERGES`, on by default; stage A: starts Helm-add-to-suite as a dry run, `PUBLISH=false`): lists recently closed PRs into uptycslabs main (GitHub API, read-only; with `GH_READ_TOKEN` = helm-bot-github-token from Jenkins: 5000 requests/h, else 60/h without login – `lib/github-list.sh`, plain reasons for limit / refused token / network), prints `MERGED pr/<N> <merge sha> <title>` for each merged PR not handled yet whose merge commit is on main, oldest first, `MAX_START` (3) per run. No state file (first run / wiped workspace, H2): memory rebuilt from `ci/features/catalog.yaml` – merges it lists = `baseline`, the others started; no/broken/empty catalog: exit 2, nothing started, no state written. `mark` after the Helm-add-to-suite run was queued (`.cache/merge-watch/state`, never forgotten). API/git errors: exit 2, nothing started, state unchanged | 9 |
| `watch-state.sh restore\|save <store dir>` | H2 part 2: Helm-PR-watch's 4 memory files (`.cache/pr-watch/state`, `.cache/merge-watch/state`, `.cache/pr-watch/ai-drafts-started.txt`, `.cache/pr-watch/ai-fired.txt`) kept outside the workspace in `$JENKINS_HOME/helm-watch-state/`: restore (store = truth; first stage, exit 2 = red, nothing started), save (atomic temp + mv, never deletes, only after a good restore). Runs on the agent (cp/mv/mkdir only). Tests: `tests/watch-state_test.sh`, `tests/watch-state_breaks.sh` | H2 |
| `nightly.sh run` | Phase F nightly (job Helm-nightly, `ci/jenkins/nightly.Jenkinsfile`): tonight's uptycslabs main (`MAIN_REF`, fetched by the job) with our suite – lint unit snapshots schemas catalog coverage in a git worktree (main's chart code, our tests). Each red check: INFRA (cannot run) / FLAKY (green on repeat) / SUITE (red on the suite's own main too) / BROKEN by PR #N or BEHIND PR #N (snapshots, catalog) – bisect over main's first-parent merges since merge-base(HEAD, main), culprit red + the merge before it green, at most `MAX_PROBES` (10) runs – / INCOMPLETE. `ci-results/nightly/` summary.txt, result.json, slack.json. Exit 0 GREEN, 3 YELLOW, 1 RED, 2 usage | F |
| `add-to-suite.sh prepare <N> <merge sha>` / `check <N>` / `publish <N>` | Piece 9 (Jenkins job Helm-add-to-suite, `ci/jenkins/add-to-suite.Jenkinsfile`): bot branch `auto-tests/pr-<N>` from helm-automation – merge main at the PR's merge commit (conflict: exit 1, nothing published), snapshots updated, reviewed `ci/generated/pr-<N>/<chart>_test.yaml` MOVED to `charts/<chart>/tests/pr<N>_<feature>_test.yaml`, catalog: PR + tests added to the spec's feature (new feature / no spec / docs-only = DRAFT for QA), `manifest.yaml`. `check`: no weakening (bot commit = identical moves + manifest + snapshots + catalog additions only, no test name lost) + lint unit snapshots schemas catalog coverage (gate on, catalog against the merged main commit). Decision automerge / needs-qa / blocked / nothing / conflict, `report.md`. `publish`: the only step with `GH_TOKEN` (never in argv): push to OUR fork only (uptycslabs refused), open/update the fork PR, automerge = fast-forward helm-automation to the checked commit (never forced). `DRY_RUN=1` | 9 |
| `benchmark.sh run` / `check` / `compare OLD.json NEW.json` | P3 benchmark – the independent ruler: replays the 53 spec'd PRs (pinned commits) and 13 known bugs (hand-written fixes) from `ci/benchmark/benchmark.yaml` and scores the analyzer (`ANALYZER`, default `ci/benchmark/analyzers/baseline.sh` = today's rules) and generator (`GENERATOR`) on 7 separate measures with denominators; the hand-written specs are the answer key; proves the key first (exit 2, nothing scored, if wrong). `compare`: exit 1 when a measure got worse. See `ci/benchmark/README.md` | P3 |
| `analyze-pr.sh <before> <after>` | P4 analyzer – which BEHAVIOUR a chart PR changes, rules only, every answer explained: charts (Chart.yaml version/icon only = metadata, apart), keys the PR adds / removes / changes the default of or reads on a changed template line (variables resolved by the line in force; a keyless line takes its nearest condition; moves, formatting-only hunks, keys a new or removed block only reuses and keys of a created chart left out) sorted into `values_keys` / `profile_keys` / `undeclared_keys`, the catalog feature or `new` / `ambiguous` with candidates (never a silent pick; PR text breaks ties and flags keys-vs-text disagreement), and `changes`: per hunk the object (kind + name), its conditions and the added / removed lines. Template reader: `lib/template-lines.awk`. Tests `tests/analyze-pr_test.sh` (28), breaks `tests/analyze-pr_breaks.sh` (35) | P4 |
| `check-spec.sh ci/specs/pr-<N>.yaml` | Checks a PR spec is complete: fields, catalog id, values keys exist in the charts under test, positive/negative/edge lines per type, no placeholders. Rejects, never fills in. With `CHANGED_CHARTS` (set by pr-checks for a chart branch): `charts:` must be exactly the charts the branch changes. Stage `spec`: with `SPEC_FILE`, and with `CHART_BRANCH` alone (D6: chart files changed + no spec = red; docs-only = ok) | D3, D6 |
| `generate-tests.sh [--force] ci/specs/pr-<N>.yaml` | D4 rule-based generator: per values key and profile, renders the chart with a generated value vs. the chart default, finds where it shows up and writes draft tests (set -> rendered, default -> not rendered) to `ci/generated/pr-<N>/` (or `OUT_DIR`). Random output (certs, time-based names) is never asserted; a key that changes nothing is an ERROR; list keys are WARNINGs (write by hand); the draft must pass on the charts it came from, with every written test run (a chart without tests/ once gave 0 run = "ok"; found by P3). Stage `generate` | D4 |
| `check-catalog.sh` | Checks the feature catalog `ci/features/catalog.yaml`: every PR merged to `MAIN_REF` (default `origin/main`) is listed, every test/profile it names is real; prints coverage per feature (unit / snapshot only / none) and the known gaps | D1 |
| `check-coverage.sh keys [chart ...]` | D5b values-key coverage: lists every key of values.yaml / gke-values.yaml plus every `.Values.x` a template reads without declaring it, and reports which keys no active test changes to a NON-default value (via `set:` or a `values:` file). Marks keys that have no effect (read by nothing, or only by a helper no template calls). Exceptions in `ci/coverage/exceptions.yaml`. Report only by default; `COVERAGE_GATE=1` (Jenkins: parameter COVERAGE_GATE, on by default since D5b step 4) makes gaps and stale exceptions fail. Stage `coverage` | D5b |
| `check-coverage.sh branches [chart ...]` | D5b branch coverage: does an active test take every side of every `if` / `with` / `range` in the templates? Runs the unit tests on a marked copy of the chart (charts/ untouched) and SELF-CHECKS that the markers changed nothing (else exit 2, no numbers). Lists NOT COVERED (missing side in words + the test that took the other), NOT REACHED (dead helper), NOT MEASURED (helper used as a value). Exceptions keyed `"<file>: <action>"`. Report only by default; `COVERAGE_GATE=1` (Jenkins: parameter COVERAGE_GATE, on by default since D5b step 4) makes gaps fail. Stage `coverage` | D5b |
| `check-coverage.sh mutations [chart ...]` | D5b mutation testing: breaks the chart on purpose, one small break at a time (lib/mutate.awk), in temp copies, and checks a unit test fails (KILLED); a break only the snapshot check shows (YAML or text of a profile changes) counts as KILLED "by the snapshot check" (decision A revised in step 4), SURVIVED = nothing notices it; INVALID (chart no longer renders) and TIMEOUT not scored. Baseline in every copy and a second run of each survivor, else exit 2 and no score. `MUTATION_JOBS`, `MUTATION_TIMEOUT`, `MUTATION_ONLY="<file>:<line> ..."`, `MUTATION_BASE=<git ref>` (only lines changed vs that ref – a chart branch: ~1 min). Full run: ~10 min k8sosquery, ~27 min kubequery on 20 cores (~14 h on the 5-CPU Jenkins agent: run full on a laptop). JUnit: one case per template file. Stage `mutation` with `MUTATION=changed` (default: lines CHART_BRANCH changed vs main; no CHART_BRANCH = nothing to measure) \| `full` \| `off` | D5b |
| `fresh-install.sh` | E2: on a NEW throwaway kind cluster per Kubernetes version (`FRESH_K8S`, default `1.30`) x Helm 4 and 3: installs both charts with fake values, checks pods, CRDs + ComplianceRules, cluster health, uninstall, known bug #7 (skipped while present). E4: then kubequery with Protect + both admission webhooks (webhooks with failurePolicy Ignore, a normal pod still accepted, known bug #14 skipped while present, uninstall leaves no webhook, the customer's own Gatekeeper CRD kept). Step 15 behaviour: what the RUNNING agents got – the chart's CA, enroll secret, flags and tags in osquery's folder on the node, osqueryd and the files it is started with, kubequery's CA, kubequery's rights (a SubjectAccessReview per right, fixed list), known bugs #16 (proxy) and #15 (tag without a version, on a cleaned node) skipped while present. Step 15 piece 2: per Kubernetes version one more cluster with 3 labelled nodes (k8sosquery, Helm 4): one osquery pod per node from the right node-group DaemonSet with the group's resources and tags, a relabelled node moves to its new group, RollingUpdate replaces / OnDelete keeps the pods, disableDefault with a catch-all group and back, and – watched from before the install – never two osquery pods running on one node (`FRESH_NODEGROUPS=0` skips it). Runs on the machine itself (needs Docker for kind, not inside the tool image); kind v0.27.0 is downloaded and sha256-checked. `FRESH_KEEP=1` keeps the clusters for debugging. C1b: images checked before any cluster (`helm template` of every install) and at every install / upgrade (server dry-run with the same arguments, then `image-gate.sh`); refused -> the run stops, `ci-results/fresh-install-refused.txt`, exit 3. JUnit `fresh.*`. Tests: `tests/fresh-install_test.sh` (fake kind/docker/cluster), `tests/fresh-install_breaks.sh` | E2, E4 |
| `sweep-kind.sh` | E5: removes OLD left-over kind clusters of the Fresh install tests (agent died mid-build, so neither the script nor the Jenkinsfile's finally cleaned up): only containers with kind's label `io.x-k8s.kind.cluster`, cluster and container names `helm-e2-*` (Fresh install), `helm-sc-*` (cluster scenarios) or `helm-um-*` (upgrade matrix), every node older than `SWEEP_HOURS` (default 6, at least 2), `docker rm -f -v` (volumes too). Any doubt -> kept. Never fails (WARNING, exit 0). Runs on the agent in the first stage of every build. `SWEEP_DRY_RUN=1` only lists. Tests: `tests/sweep-kind_test.sh` (fake docker `tests/fake-docker-sweep.sh`), `tests/sweep-kind_breaks.sh` | E5 |
| `upgrade-matrix.sh` | H4: per chart the newest release of each of the `UM_LINES` (3) newest minor lines from the published Helm repo (sha256 from the index, cached in `.cache/upgrade-matrix/`), installed on a NEW kind cluster per line (`helm-um-<run>-<n>`, Kubernetes `UM_K8S` 1.30, Helm 4), upgraded to `UM_CHARTS_DIR` (default `charts`; Helm-nightly: tonight's main) with `--reset-then-reuse-values`, checked (version, healthy, nothing left, CRD diff = WARNING), rolled back to revision 1, checked. Bug #12 = known-bug skip + `--force-conflicts`. Images via `image-gate.sh` (C1b). Runs on the agent (Docker for kind). `UM_SLACK=1`: `slack.json` when not green. Exit 0 · 1 a check failed · 2 usage / preflight · 3 something could not be checked. `upgrade-matrix.txt` + JUnit `upgrade.*`. Tests: `tests/upgrade-matrix_test.sh` (fake `tests/fake-upgrade-cluster.sh`), `tests/upgrade-matrix_breaks.sh` | H4 |
| `image-gate.sh check <manifest> [--running <manifest>] [--helm-output]` | C1b: may the images of a rendered chart run on a real cluster? Every `image:` field (containers, init / ephemeral containers, Jobs, CronJobs, Helm hooks) normalised (`nginx` -> `docker.io/library/nginx`, `uptycs/x` -> `docker.io/uptycs/x`) and matched against `ci/cluster/image-allowlist.yaml` (prefix ending in `/`, or a full image) or `--running` (images already in the release). Fail closed: a non-string / empty / odd image is REFUSED; an unreadable manifest or allow-list = exit 2. Exit 0 allowed · 3 refused · 2 error. Used by `fresh-install.sh` and `cluster-upgrade.sh`. Tests: `tests/image-gate_test.sh`, `tests/image-gate_breaks.sh` | C1b |
| `cluster-run.sh <step>...` | E1/E3: runs cluster steps under the cluster lock (Lease): preflight, acquire, heartbeat, steps, release. Steps: `check` (`cluster-check.sh`, read-only smoke check + baseline) and `upgrade` (`cluster-upgrade.sh`, only when every earlier step passed). Abort during `upgrade`, or `upgrade` ending with exit 4 (a release not back at its baseline), marks the lock BROKEN. Tests: `tests/cluster-run_test.sh`, `tests/cluster-run_breaks.sh` | E1, E3 |
| `cluster-upgrade.sh` | E3: upgrades the releases on the QA cluster to the workspace charts with Helm 4 (`--reset-then-reuse-values --wait`), checks them, always rolls back (`--force-conflicts`) and proves they are back at the baseline (revision chart, containers, images + digests). Known bug #12 found by a real server dry-run of every ComplianceRule (`kubectl apply --server-side --dry-run=server`, NOT `helm --dry-run=server`, which sends nothing); CRDs in `crds/` compared with the cluster (WARNING). C1b: the dry-run's images must be in the allow-list or already run in the release (baseline pods) – else that release is NOT upgraded (skipped case, `ci-results/upgrade-refused.txt`). Never reads values/Secrets. JUnit `cluster.upgrade`, evidence `ci-results/cluster/upgrade-*`. Run through `cluster-run.sh check upgrade`. Tests: `tests/cluster-upgrade_test.sh` (fake cluster `tests/fake-upgrade.sh`), `tests/cluster-upgrade_breaks.sh` | E3 |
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

`tests/pr-checks_test.sh` – 41 tests for the PR check script and the Jenkinsfile (each stage passing/failing,
later stages still run after a failure, logs, usage errors, Jenkinsfile runs exactly the script's stages; catalog
stage: up to date, uncatalogued PR, wording for developer branches, fetch of main, fetch failure, bad MAIN_REPO;
spec stage: passed, rejected with Repro, SPEC_FILE unset = SKIPPED in `all`, other stages keep going, Jenkins
stage order Chart branch -> Spec -> Generate -> Lint; generate stage: draft + NEEDS_REVIEW, nothing to generate,
committed tests run in unit and are removed after, committed tests catch a branch break; Jenkins UNSTABLE + archive;
coverage stage: keys + branches report only, with COVERAGE_GATE=1 a new untested key turns it red, committed generated tests of the PR counted like in unit, a failed
branch self-check turns the stage red; mutation stage: nothing to measure without CHART_BRANCH, off, one changed line
measured vs refs/chart-under-test/main, survivor stays green, missing main ref / MUTATION typo red; Jenkinsfile MUTATION
parameter, per-step timeouts, 4 h for full).

`tests/generate-tests_test.sh` – 21 tests for the generator: text key (incl. node groups, no duplicate profile
tests), non-empty default, true/false removing a resource, empty map on every resource + OpenShift api-versions,
random certs and time-based hostname never asserted, new key only on the developer branch (passes there, fails on
main), generated tests fail when the chart breaks, key rendering nowhere, list keys, value that breaks rendering,
broken charts, incomplete spec, no overwrite without --force, self-check catches a bad draft, usage, backslash/newline
values, 0-assert tests dropped, names for removed objects ('NOT created'), duplicate-key chart bug reported as a CHART
bug, chart refusing a default on purpose = WARNING (~6 minutes).

`tests/check-spec_test.sh` – 31 tests for the spec check: committed example, every type, new vs existing feature,
both charts, list-item keys, key only on the developer branch, every way a field can be wrong (typos, duplicates
YAML would silently drop, placeholders, too short, wrong shapes), the untouched template, all errors in one run,
shell injection in SPEC_FILE, usage errors.

`tests/use-chart-branch_test.sh` – 33 tests (5 for D6: chart change without spec red, docs-only ok, spec charts match / wrong chart, untracked new file, missing main ref): every state a developer branch can be in (up to date, behind,
conflict, already merged), what it changes (add/delete template, new chart, our tests, .helmignore, docs only),
bad input (missing branch, case, slashes, injection attempts, wrong repo, no main), workspace reuse, and end to end
with pr-checks (regression -> red, intended change -> only snapshots differ, syntax error -> lint red).
Uses a local fake upstream repo – never touches GitHub.

`tests/check-catalog_test.sh` – 25 tests for the catalog check: PR merged but not catalogued (squash and merge
button), PR typo, test renamed or deleted, profile typo, duplicate/badly named ids, missing fields, broken/empty
catalog, missing main branch, known-bug tests not counted as coverage, JUnit report. Builds a fake `main` from the
real commit subjects of `origin/main` – your git history is never touched.

`tests/check-coverage_test.sh` – 22 tests for the values-key coverage: key changed via `set:` (test and suite level)
or a `values:` file -> covered; default value, skipped test or parent set to null -> NOT covered; new / undeclared
keys; keys with no effect (unread, uncalled helper) and helper chains; lists and empty maps; exceptions (100% gate,
stale, unknown key, bad file); gate; JUnit; broken test file; usage. 13/13 deliberate script breaks caught.

`tests/check-coverage-branches_test.sh` – 28 tests for branch coverage: probe template with known blocks (if / else if /
else, with, range with an inner if, {{ fail }} on its own line and on the if line), suite set: and values: files,
skipped tests, dead and value helpers, text glued by {{- -}}, exceptions (line shift, stale, gate), JUnit; the
self-check catching changed output, unexpected / missing failures, unknown helm errors and parser format drift; the
noise cleanup (lib/branch-norm.awk) on sample lines; both real charts pinned. 27/27 deliberate script breaks caught.

`tests/check-coverage-mutations_test.sh` – 27 tests for mutation testing (4 for MUTATION_BASE changed lines: changed +
removed line, change inside a per-object document, untracked new file, nothing changed, bad input): a probe chart with 17 breaks whose result was
worked out by hand (10 killed by a test, 4 by the snapshot check: 3 YAML + 1 formatting, 3 survived), invalid breaks not scored,
timeout and flaky via a fake helm, baseline guards (failing test, chart not rendering, no suites), exceptions / stale
(also: one item naming the same line text on two lines) / gate, 1 vs 5 workers identical, MUTATION_ONLY, charts/ untouched, two known lines of each real chart, every break of both
charts applies at its offset, each break put back before the next (two files, one worker), and unit tests of
lib/mutate.awk (kinds, refusals, per-object blob mode), JUnit one case per template file. ~4 min. 24/24 deliberate script breaks caught.

`lib/github-list.sh` – `gh_list <url> <what>`: reads one GitHub API list for pr-watch.sh / merge-watch.sh (token on curl's stdin, never argv; 401 -> read again without login + `# WARNING`; limit used up -> plain reason with the refill time). Tests in pr-watch_test.sh / merge-watch_test.sh `[github]`.

`lib/junit.sh` – helper that writes JUnit XML (used by pr-checks.sh, check-snapshots.sh, validate-schemas.sh;
`JUNIT_FILE=<file>` enables it in the two check scripts; `junit_group` puts helm-unittest cases into `unit.<chart>`).

`tests/test-report_test.sh` – 24 tests for the test case list (normal / negative / edge): every case once with the right totals,
plain-word names (arrows, schema versions, lint/snapshot sentences, fresh/upgrade/QA sub-groups), unit repro = its file, known-bug
reason from `skip:`, failures first with their own Repro, changed snapshot LOOK on a PR / FAIL on ours, validator rows, Slack link,
unreadable / missing results -> exit 3 + named row, HTML escaping, one-case files, `<error>`, long details cut, RESULTS_DIR.
`tests/test-report_breaks.sh` – 34 planted bugs, all caught.

`tests/junit-reports_test.sh` – 18 tests for the reports: counts per stage, unit grouping `unit.<chart>.<suite>`, known bugs skipped, failures carry the
reason/diff, crashes still reported, broken unit test file never looks green, stale reports replaced, XML escaping,
developer-branch wording, Jenkinsfile junit step.

