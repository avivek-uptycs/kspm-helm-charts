# ci/generated/ – reviewed tests generated from PR specs (D4)

`pr-<N>/<chart>_test.yaml` = helm-unittest tests that `ci/scripts/generate-tests.sh` wrote from
`ci/specs/pr-<N>.yaml`, **reviewed by QA** and committed here.

How they get here:
1. Jenkins run with `SPEC_FILE=ci/specs/pr-<N>.yaml` (and `CHART_BRANCH`). Stage **Generate** writes a DRAFT to
   Build Artifacts `ci-results/generated/pr-<N>/` and the build turns **yellow**.
   (Laptop: `ci/scripts/generate-tests.sh ci/specs/pr-<N>.yaml` with the branch's charts in `charts/`.)
2. Review the draft against the spec's `expected_behavior` (checklist at the top of the file). When done, replace the
   `REVIEW BEFORE COMMITTING` header line with `# REVIEWED <date> <who>` – piece 9 only adds a file with that line
   (and without the old header) to the suite without asking QA again. For an AI draft the approve command writes
   `# REVIEWED <date> <who> – AI draft`; leave ` – AI draft` there, the test report uses it. **A test you add yourself to
   an AI file:** put `# added by: <your name>` on its own line right above its `- it:`, so the report shows who wrote it. Spec lines the
   draft does not cover (list keys, WARNINGs) -> write those tests by hand in the same file.
   **Piece 8b:** put the spec line each test proves into its name, e.g. `[spec positive 2]` (`positive` /
   `negative` / `edge` + the line number in `expected_behavior`). The Validate stage (`ci/scripts/validate-tests.sh`)
   rejects a test without it; `[baseline-same]` marks a negative / edge test that must also pass on main.
3. Commit it as `ci/generated/pr-<N>/` on helm-automation, re-run: Generate does nothing, **Unit Tests** run the
   generated tests together with ours against the developer branch.
4. After the PR is merged to main, **piece 9 does this** (job Helm-add-to-suite, `ci/scripts/add-to-suite.sh`,
   ci/JENKINS_SETUP.md section 11): merges main into helm-automation, moves the file unchanged to
   `charts/<chart>/tests/pr<N>_<feature>_test.yaml` (feature = the spec's `feature:` without the chart) so it runs on
   every build, adds it to the feature's `tests:` in `ci/features/catalog.yaml` and leaves
   `ci/generated/pr-<N>/manifest.yaml` (where the tests came from). By hand: the same steps.

Merged PRs (D5 backfill, and #45): already moved – the `pr<N>_<feature>_test.yaml` files in `charts/*/tests/`.

Generate once, never on every run: an existing `pr-<N>/` is never overwritten (only `--force`, when the spec changed).
