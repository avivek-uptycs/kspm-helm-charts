# ci/benchmark/ – the independent ruler for the PR test automation (plan piece 3)

The benchmark replays **53 old chart PRs** (each with a hand-written spec in `ci/benchmark/specs/`) on their real code and
**13 known chart bugs** (each with a known-bug unit test), and scores whatever analyzer and test generator we
have – today's rules (baseline), later piece 4 (analyzer) and piece 7 (AI). Script: `ci/scripts/benchmark.sh`.

## The answer key – written by people, never by the tools it judges

| What is right | Comes from |
|---|---|
| charts, keys, feature, expected_behavior lines of each PR | its **historical** spec `ci/benchmark/specs/pr-<N>.yaml` (as of that PR's own code – see below) |
| which feature existed before each PR | `ci/features/catalog.yaml` (`prs`: the first PR of a feature created it) |
| which code is compared (before = where the PR branched off main, after = the PR's commit) | `benchmark.yaml` → `prs` (pinned commit ids) |
| charts changed only in Chart.yaml version/icon/description (**metadata only**, recorded, not behaviour) | `benchmark.yaml` → `metadata_only`; re-checked against the code on every run |
| the buggy implementation | `benchmark.yaml` → `main` (upstream main that still has every bug) |
| the fixed implementation, per bug | `fixes/bug-<n>.patch` – a minimal hand-written fix, **for the benchmark only** (not the product fix) |
| which PR introduced each bug | `benchmark.yaml` → `bugs[].pr` with its evidence |

No score uses the analyzer's or generator's own logic. Before scoring, every run proves the key (otherwise
exit 2, nothing scored): every spec exists and matches its PR, every pinned commit exists, the metadata-only
charts match the code, every fix applies together with the others, and every bug test (skip removed)
**fails on main, fails with only that bug present, and passes with every fix**.

### Historical answer key (decided 2026-12-17)

The live specs `ci/specs/` describe **today's** behaviour (51 of 53 are D5 backfills) and feed the generated suite
tests, so they stay as they are. The benchmark judges what a PR changed **in its own code**, so it has its own copy,
`ci/benchmark/specs/`: identical to the live spec unless `benchmark.yaml` → `spec_changes` lists the PR with the
reason (every difference must be listed, every listed PR must differ – `check` refuses otherwise; each changed spec
also says so in its header). 23 specs differ (e.g. PR 6: the probe keys were read but not declared; PR 43: the
nginx secret came from a cluster lookup – `createNginxSecret` arrived with PR 44).

Rule for the key lists (header of `benchmark.yaml`): every key the PR adds, removes or changes the default of (a
list and `configmap.data.osquery` are one key each); every key a changed template line reads, directly or through a
template variable; for a changed line that reads no key (not even through a helper) the keys of the conditions
around it. Not listed: keys of a chart the PR creates, code that only moved or is reused with the same output.
Each key goes in the list matching that PR's own code (checked by `check`, fails closed):

| List | The key is |
|---|---|
| `values_keys` | declared in `values.yaml` (before or after the PR) |
| `profile_keys` | declared only in a profile file (`gke-values.yaml`, ...), or changed only there – measure 1c |
| `undeclared_keys` | read by a template but in no values file – measure 1c |

**Feature without leakage:** the analyzer gets `ANALYZER_CATALOG` = only the features created **before** the PR
(id, chart, title, values – no `prs`), plus `ANALYZER_PR_TEXT` (the PR's commit messages). A PR that created its
feature (the catalog's first PR for it) is expected to answer **`new`**. An analyzer may answer `ambiguous` with
`feature_candidates` – counted as not right, but reported apart (and whether the right one was a candidate).

"Only bug X" = main + every fix except X's. Bugs are judged one at a time like this because some hide each
other (bugs 4 and 5 put a duplicate YAML key into the output, which breaks the whole render).

## The seven measures (plan section 9) – each with its denominator, no overall score

| # | Measure | Right when |
|---|---|---|
| 1a | charts | the analyzer's charts = the spec's charts |
| 1b | values keys | every spec key found (a found key inside a spec key counts: spec `a`, found `a.b`) and no extra key; also reported: keys found / keys in specs, extra keys. A spec key with `[]` (`daemonset.volumes[].hostPath`) is the list key itself (`daemonset.volumes`): a list is one key |
| 1c | profile + undeclared keys | the same, for `profile_keys` and `undeclared_keys` (a key in the wrong list is missing in one and extra in the other) |
| 2 | feature | the analyzer's answer = the expected one (the spec's catalog id, or `new` when the PR created it); also reported: new / existing right, ambiguous (right one among the candidates), and **explanations missing** – every chart, key and the feature should carry a reason in `explain` |
| 3 | spec lines with a test | a generated test's `it:` names the line: `[spec positive 2]` (1-based, must exist in the spec). A claim only – piece 5's validator and measure 5 check that such tests really test something |
| 4 | known bugs caught | a test generated for the bug's PR (generated on the buggy code) **fails with only that bug present and passes with every fix**. Also listed: tests that do the opposite (they **lock the bug in**) and tests that fail on both (broken). Tests a failed generator run still wrote are judged too |
| 5 | changed-code mutations | breaks on the PR's changed template lines (`check-coverage.sh mutations`, `MUTATION_BASE` = the PR's base) caught by the **generated tests alone**; snapshot-only kills are reported but not credited. A PR with no generated test counts all its breaks as survived (a placeholder test that cannot kill a scored break), never left out; PRs the tool cannot measure are listed with the reason. Slow: `BENCH_MUTATIONS=1` |
| 6 | validator | N/A until piece 5 |
| 7 | wrong PASS on live PRs | N/A until piece 10 |

## Run it

```bash
# full run (~10 min with mutations on 20 CPUs; fetches the upstream repo once into .cache/benchmark/)
docker run --rm --network=host -u $(id -u):$(id -g) -e HOME=/tmp -e BENCH_MUTATIONS=1 \
  -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/benchmark.sh run
# answer-key checks only (~30 s)
...  ci/scripts/benchmark.sh check
# a few PRs while working on a piece (marked partial – not comparable with a full run)
...  -e BENCH_PRS="45 48" ci/scripts/benchmark.sh run
# a new analyzer / generator: same answer key, then compare with the saved baseline
...  -e ANALYZER=<cmd> -e GENERATOR=<cmd> -e BENCH_MUTATIONS=1 -e BENCH_OUT=ci/benchmark/results/<date>-<name> ci/scripts/benchmark.sh run
...  ci/scripts/benchmark.sh compare ci/benchmark/results/2026-12-17-baseline/benchmark.json ci/benchmark/results/<date>-<name>/benchmark.json
```

`compare` prints every measure old → new and every PR / bug whose result changed; exit 1 when a measure got
worse, exit 3 when the runs cannot be compared (answer key, PR set or partial run differ).

Contracts for a new tool: **analyzer** `<cmd> <before-dir> <after-dir>` (each holds `charts/`; environment
`ANALYZER_CATALOG`, `ANALYZER_PR_TEXT` as above) → JSON `{"charts": [..], "values_keys": {"<chart>": [..]},
"feature": "<id>|new|ambiguous"}`, optional `profile_keys`, `undeclared_keys` (maps of lists), `feature_candidates`,
`explain: {charts: {c: why}, keys: {"c:k": why}, feature: why}`; **generator** runs in a folder with `charts/` (the
code) and `ci/`, `<cmd> ci/specs/pr-<N>.yaml` with `OUT_DIR` → `<OUT_DIR>/<chart>_test.yaml`. The generator gets
the spec in the live format: `profile_keys` / `undeclared_keys` are removed (answer-key-only fields; the live spec
checker refuses unknown fields).

## Saved results (`results/`)

Each folder holds `benchmark.txt` (report) and `benchmark.json` (everything, with input digests: answer key,
analyzer, generator, helm and helm-unittest versions). Same inputs give byte-identical JSON. Keep every
baseline; a later run is only comparable when `inputs.answer_key` is the same.

| Folder | Analyzer | Answer key |
|---|---|---|
| `2026-12-17-baseline/` | today's rules (`analyzers/baseline.sh`) | v1: live specs (schema 1) |
| `2026-12-17-baseline-v2-historical-key/` | today's rules | v2: historical specs, catalog, spec_changes |
| `2026-12-17-piece4-analyzer/` | `ci/scripts/analyze-pr.sh` (piece 4) | v2 |

v1 and v2 cannot be compared measure by measure (the ruler changed): `compare` says NOT COMPARABLE (exit 3) and
shows them side by side for information only.

## Changing the answer key

- **New spec** (a merged PR): add `ci/specs/pr-<N>.yaml` and its copy `ci/benchmark/specs/pr-<N>.yaml` (changed
  only if the PR's own code differs from today's – then with a `spec_changes` entry and the header), then pin it in `prs` with its before/after commits
  (before = `git merge-base` of main and the PR head; for a merge commit: of the merge's first parent and the
  PR head) and `metadata_only`. Run `check`.
- **New known bug**: its skipped test in `charts/<chart>/tests/known_bugs_test.yaml`, a minimal fix in
  `fixes/bug-<n>.patch` (against `main`, applying together with the others), the PR that introduced it with
  evidence. Run `check` – the bug must fail on main and with only itself present, and pass with every fix.
- **A bug fixed upstream**: keep `main` pinned (the benchmark keeps measuring old behaviour) – or move `main`
  and remove the bug together, never one without the other.
- Any change of the key changes `inputs.answer_key`: re-run the baseline before comparing.

Measured limits: bugs without a unit test are N/A with the reason (`not_testable`: #9 OpenShift, #12 tenant,
#15 open question Q8). The fixes are minimal benchmark fixes; bug #16's fix breaks 6 existing tests that assert
today's wrong file name (`osquery.local_proxy`), including the generated `pr18_proxy_test.yaml` – they must
change with the real fix.
