# Improvement checklist (from the technical review, 2026-12-19)

Legend: ✅ done (tests green, uncommitted until approved) · 🔄 in progress · ⏳ pending · ❌ failed / blocked · ⏸ needs a decision or approval

| # | Priority | Improvement | Status | Notes |
|---|---|---|---|---|
| 0 | – | `SPEC_FILE` from the PR number (guide limitation L2) | ✅ | Jenkinsfile `specFileFor()`; pr-checks 48/48 |
| C1 | Critical | Origin gate on Fresh install + QA upgrade | ✅ | `ci/scripts/origin-gate.sh`; DECISIONS "C1" |
| C1b | Medium | Rendered images vs `ci/cluster/image-allowlist.yaml` before install / upgrade | ✅ | `ci/scripts/image-gate.sh`; tests + breaks green; DECISIONS "C1b"; not yet run on real kind / QA |
| C2 | Critical | "Proven" rule so chart PRs can be PASS (no AI plan required) | ✅ | validator PASS = proven; AI plan optional; report tests 94/94, breaks; DECISIONS "C2" |
| C3 | Critical | Result on the GitHub PR (commit status / required check) | ⏸ | needs org approval + token with statuses:write on uptycslabs |
| H1 | High | `Helm-selftest` job + shellcheck | ⏳ | |
| H2 | High | Watcher state outside the Jenkins workspace | ⏳ | |
| H3 | High | Org-owned repo / image / token | ⏸ | organisational |
| H4 | High | Upgrade matrix from released chart versions (kind) | ⏳ | |
| H5 | High | Shared Bash library, one kind library | ⏳ | |
