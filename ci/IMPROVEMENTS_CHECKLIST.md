# Improvement checklist (from the technical review, 2026-12-19)

Legend: ✅ done (tests green, uncommitted until approved) · 🔄 in progress · ⏳ pending · ❌ failed / blocked · ⏸ needs a decision or approval

| # | Priority | Improvement | Status | Notes |
|---|---|---|---|---|
| 0 | – | `SPEC_FILE` from the PR number (guide limitation L2) | ✅ | Jenkinsfile `specFileFor()`; pr-checks 48/48 |
| C1 | Critical | Origin gate on Fresh install + QA upgrade | ✅ | `ci/scripts/origin-gate.sh`; DECISIONS "C1" |
| C1b | Medium | Rendered images vs `ci/cluster/image-allowlist.yaml` before install / upgrade | ✅ | `ci/scripts/image-gate.sh`; tests + breaks green; DECISIONS "C1b"; not yet run on real kind / QA |
| C2 | Critical | "Proven" rule so chart PRs can be PASS (no AI plan required) | ✅ | validator PASS = proven; AI plan optional; report tests 94/94, breaks; DECISIONS "C2" |
| C3 | Critical | Result on the GitHub PR (commit status / required check) | ⏸ | needs org approval + token with statuses:write on uptycslabs |
| H1 | High | `Helm-selftest` job + shellcheck | ✅ | `ci/scripts/selftest.sh` + `ci/jenkins/selftest.Jenkinsfile` (quick every push, full nightly, shellcheck gate both tiers: pinned digest, `-S warning`, fail-closed row); selftest tests 47, breaks 92/92; 102 scripts clean; quick tier 33/33 GREEN 2026-12-21; real gate run clean + planted warning; JENKINS_SETUP 13; DECISIONS "H1". Left: create the job in Jenkins, see the first nightly |
| H2 | High | Watcher state outside the Jenkins workspace | ✅ | Part 1 ✅ merge-watch rebuilds its memory from the catalog when the state file is missing (tests 31, breaks 31/31). Part 2 ✅ `ci/scripts/watch-state.sh` + Helm-PR-watch stage Memory / post: all 4 memory files (PR commits, merges, AI drafts, agent starts) kept in `$JENKINS_HOME/helm-watch-state/` (red if unreadable, atomic save, yellow once on a catalog rebuild); tests 15, breaks 21/21; pr-watch [jenkinsfile] + 9 breaks; JENKINS_SETUP 10. **Real run pending** |
| H3 | High | Org-owned repo / image / token | ⏸ | organisational |
| H4 | High | Upgrade matrix from released chart versions (kind) | ✅ | `ci/scripts/upgrade-matrix.sh` (3 newest minor lines, Helm repo, sha256) – Helm-automation `UPGRADE_MATRIX` (off) + Helm-regression every night on tonight's main; report reads `upgrade-matrix.txt`; sweep covers `helm-um-*`; tests + breaks green; DECISIONS "H4"; JENKINS_SETUP 15. **Real: Jenkins #70 GREEN** (51/51 checks, 3 kind clusters, ~21 min; #69 found the redirect bug, fixed 105ea7b) |
| H5 | High | Shared Bash library, one kind library | ⏳ | |
