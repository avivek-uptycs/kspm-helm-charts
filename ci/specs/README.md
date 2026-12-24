# ci/specs/ – what a chart PR must do (D3)

One file per chart PR: `ci/specs/pr-<PR number>.yaml`. It says, in plain sentences, what the chart must
render after the PR. Phase D4 generates tests from it, so the spec decides what "correct" means –
tests and AI never invent expected behaviour.

**Who writes it:** the person who runs the pipeline for the PR (QA), on the `helm-automation` branch
(agreed 2026-12-04). Developers change nothing. Ask the developer when the intent is unclear.

## How to use

1. Copy `TEMPLATE.yaml` to `pr-<N>.yaml` and replace every `<...>`.
2. Check it (needs the developer branch's charts if the PR adds values keys – see step 3):

       docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace \
         bparekhuptycs/kspm:helm-ci-tools-1.0 ci/scripts/check-spec.sh ci/specs/pr-<N>.yaml

3. Commit + push to helm-automation, run Jenkins with `CHART_BRANCH=<developer branch>` and
   `SPEC_FILE=ci/specs/pr-<N>.yaml`. The **Spec** stage runs right after the developer's charts are
   checked out, so new values keys are found. A rejected spec turns the build **red**.

4. Stage **Generate** then writes draft tests from the spec (D4) – see `ci/generated/README.md`.

Examples: `pr-60.yaml` (bugfix), `pr-45.yaml` (feature, both charts).

**Backfill (D5):** merged PRs get a spec too, written from the commit message, diff and values.yaml
comments (`pr-4.yaml` … `pr-29.yaml` so far). Their reviewed tests go straight to `charts/<chart>/tests/` –
see `ci/DECISIONS.md` "Backfill of merged PRs (D5)".

## Fields (all required)

| Field | Rule |
|---|---|
| `pr` | PR number, same as in the file name |
| `jira` | Jira key like `CON-1234`, or `none` (e.g. external contributor PR) |
| `type` | `feature` (new behaviour) · `bugfix` (wrong output fixed) · `regression` (re-adds lost behaviour) · `refactor` (output must not change) |
| `title` | One line, what the customer gets or what is fixed |
| `charts` | Charts the PR changes: `[k8sosquery]`, `[kubequery]` or both |
| `feature` | Catalog id from `ci/features/catalog.yaml` (`<chart>.<name>`). Only `type: feature` may use a NEW id – it is then added to the catalog after merge |
| `values_keys` | Per chart, the values keys the PR adds or changes, one per line; list items as `daemonset.volumes[].hostPath`. Each must exist in that chart's `values.yaml` on the branch under test. `{}` if none (a feature without keys gets a warning: D4 cannot generate tests for it) |
| `expected_behavior` | Lists `positive`, `negative`, `edge` of testable sentences: *situation -> expected chart output* |

Which `expected_behavior` lists must have at least one line:

| type | positive | negative | edge |
|---|---|---|---|
| feature | required | required | required |
| bugfix | required (the fixed output) | required (the wrong output must not appear) | optional |
| regression / refactor | required (what must stay the same) | optional | optional |

## Optional field: `untested_cases`

`find-cases.sh` (FIND) lists every case a PR creates; `check-cases.sh` requires an accepted test for each. A case
that needs no test is listed here with its ID from `cases.json` and a reason QA can judge:

```yaml
untested_cases:                             # made-up example: write your own case ID and your own reason
  - case: kubequery.madeUpExampleKey:text
    reason: the template only checks whether the key is set, the case "true" already tests that branch
```

A **question** case (text "false" vs false, or ""/null) can never be listed: its behaviour stays locked by a test
until the developer answers. check-spec rejects a list that is not `{case, reason}` entries, a case that is no case
ID (`<chart>.<key>:<input name>`), a reason under 15 characters or a placeholder, and a case listed twice.

## What gets a spec rejected

Unknown or missing keys (typos like `expected_behaviour`), a key written twice (YAML keeps only the
last one, so half the spec would vanish silently), file name and `pr` not matching, unknown chart,
`feature` id of another chart or – for non-features – not in the catalog, values keys that are not in
`values.yaml`, empty required lists, placeholder lines (`<...>`, TODO, TBD, `...`), lines under 15
characters, the same line twice, a wrong `untested_cases` entry. Every message says what to fix.

Tests of the check itself: `ci/scripts/tests/check-spec_test.sh`.
