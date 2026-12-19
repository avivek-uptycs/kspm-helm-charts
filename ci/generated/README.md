# ci/generated/ – reviewed tests generated from PR specs (D4)

`pr-<N>/<chart>_test.yaml` = helm-unittest tests that `ci/scripts/generate-tests.sh` wrote from
`ci/specs/pr-<N>.yaml`, **reviewed by QA** and committed here.

How they get here:
1. Jenkins run with `SPEC_FILE=ci/specs/pr-<N>.yaml` (and `CHART_BRANCH`). Stage **Generate** writes a DRAFT to
   Build Artifacts `ci-results/generated/pr-<N>/` and the build turns **yellow**.
   (Laptop: `ci/scripts/generate-tests.sh ci/specs/pr-<N>.yaml` with the branch's charts in `charts/`.)
2. Review the draft against the spec's `expected_behavior` (checklist at the top of the file). Spec lines the
   draft does not cover (list keys, WARNINGs) -> write those tests by hand in the same file.
   **Piece 8b:** put the spec line each test proves into its name, e.g. `[spec positive 2]` (`positive` /
   `negative` / `edge` + the line number in `expected_behavior`). The Validate stage (`ci/scripts/validate-tests.sh`)
   rejects a test without it; `[baseline-same]` marks a negative / edge test that must also pass on main.
3. Commit it as `ci/generated/pr-<N>/` on helm-automation, re-run: Generate does nothing, **Unit tests** run the
   generated tests together with ours against the developer branch.
4. After the PR is merged to main and main is merged into helm-automation, move the file to
   `charts/<chart>/tests/pr<N>_<feature>_test.yaml` so it runs on every build, and add it to the feature's
   `tests:` in `ci/features/catalog.yaml`.

Merged PRs (D5 backfill, and #45): already moved – the `pr<N>_<feature>_test.yaml` files in `charts/*/tests/`.

Generate once, never on every run: an existing `pr-<N>/` is never overwritten (only `--force`, when the spec changed).
