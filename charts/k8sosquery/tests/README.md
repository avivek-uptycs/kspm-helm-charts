# tests/

helm-unittest tests for the `k8sosquery` chart. One file per feature area; `profiles_test.yaml` checks the
values profiles in `ci/values-profiles/k8sosquery/`; `known_bugs_test.yaml` holds confirmed bugs (skipped until fixed).

Run (from repo root):

    docker run --rm -v "$PWD":/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 helm unittest charts/k8sosquery
    # one file only, with each test name listed:
    docker run --rm -v "$PWD":/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 helm unittest -d -f 'tests/<file>_test.yaml' charts/k8sosquery

Every test has a clear name `[area] <customer situation> -> <expected result>` and a comment with
Customer / Expect / Repro. When a test fails: read its comment, run the Repro command, compare.

This folder is excluded from the packaged chart via `.helmignore`.

## Snapshots (`snapshots/`)

`snapshots/<profile>.yaml` is the full, reviewed `helm template` output for each customer profile in
`ci/values-profiles/profiles.yaml`. The PR check fails if the chart output changes and the snapshot was not updated.

- Check:   `ci/scripts/check-snapshots.sh` (from the repo root, in the CI tool image)
- Intended change? `ci/scripts/check-snapshots.sh --update`, review `git diff charts/*/tests/snapshots`, commit with the chart change.
- Never edit snapshot files by hand. Webhook TLS certs are random on every render, so they are masked.
