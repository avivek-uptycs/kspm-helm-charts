# ci/ai/ – AI DRAFT of spec + tests for new PRs (scheduled Claude cloud agent)

Plan piece 7 without the paid API: a **Claude Code cloud scheduled task** (runs on Anthropic's cloud under the
user's Claude Business subscription) drafts `ci/specs/pr-<N>.yaml` + `ci/generated/pr-<N>/` for new uptycslabs PRs
and opens a **draft PR into helm-automation of our fork**. QA reviews it like any generated test (ci/generated/README.md).

## Flow (option 2, decided 2026-12-20)

```
uptycslabs (public) --API--> Jenkins Helm-PR-watch (every 10 min)
                              stage "AI queue": ci/scripts/ai-queue-export.sh -> branch ai-queue of our fork
                                                (queue/pr-<N>.json: title, description, head commit, ...)
cloud agent (hourly) --reads--> our fork: ai-queue + helm-automation
                     --git fetch--> uptycslabs refs/pull/<N>/head (the PR's code)
                     --writes--> spec + tests by hand (no tools run) -> guard -> push claude/ai-tests-pr-<N>
                     --gh api--> draft PR into helm-automation
Jenkins (to build)   --checks--> claude/ai-tests-pr-* in the real tool image (check-spec, validate) -> reports on the PR
```

The agent only WRITES; it never runs helm or our check scripts. Jenkins checks the draft afterwards.

## What the cloud session can do (measured 2026-12-20, three one-time diagnostic runs)

| | |
|---|---|
| Machine | Ubuntu 24.04, 4 CPU, 15 GB, root; git, jq, gh present; yq present but an unknown build (`0.0.0`) |
| GitHub API for our fork | works (the session is authenticated for the repos it was given) |
| GitHub API / web for uptycslabs | **403** "GitHub access to this repository is not enabled for this session" -> the ai-queue branch |
| `git fetch` / `git ls-remote` of uptycslabs | works (`refs/pull/<N>/head` included) |
| `gh pr ...` (GraphQL) | **blocked** -> the PR is opened with `gh api repos/<fork>/pulls -F draft=true` (REST) |
| docker | **no daemon** (client only) -> the tool image cannot run |
| helm, get.helm.sh, GitHub release downloads | not installed / blocked. Getting the tools another way (e.g. unpacking the tool image from Docker Hub) was refused by the session's own safety check – **not an option**. A custom cloud environment set up by the user is a possible later option 1 |

## Files

| File | What |
|---|---|
| `draft-tests.md` | the agent's instructions (the scheduled task's prompt only says: follow this file) |
| `ci/scripts/ai-queue-export.sh` | Jenkins (Helm-PR-watch, stage AI queue): the open PRs -> branch `ai-queue` of our fork |
| `ci/scripts/ai-draft-plan.sh` | which PR needs a draft (cheap, no AI, no GitHub API): reads `ai-queue`; at most 1 per run, one draft per PR ever |
| `ci/scripts/ai-draft-guard.sh` | the last check before a push: only the 3 allowed files, all marked draft, one commit; stops if yq misbehaves |

Tests: `ai-queue-export_test.sh` (21) + `_breaks.sh` (30); `ai-draft_test.sh` (47) + `_breaks.sh` (61, incl. 11 on
`draft-tests.md`); `pr-watch_test.sh` (30) + `_breaks.sh` (36, incl. 10 on the AI queue stage). All breaks CAUGHT.

## Cost
Jenkins jobs use no tokens. Each scheduled run uses some of the subscription's usage: an empty run (no new PR)
little, a draft much more. Schedule: hourly on workdays 09:07-19:07 Asia/Kolkata (`CRON_TZ=Asia/Kolkata 7 9-19 * * 1-5`).
Later option: Helm-PR-watch starts it only when a new PR appears (no empty runs).

## Setup (once)
1. claude.ai: GitHub connected; the **Claude GitHub App installed on `avivek-uptycs/kspm-helm-charts` only** (never on
   uptycslabs – it is read with public access). Done 2026-12-20.
2. Fork → Settings → Rules → Rulesets → branch ruleset `protect-main`, **Active**, **empty bypass list**, targets the
   default branch (`main`) and `e2e-*`: restrict updates (with **Allow fork syncing**), restrict deletions, block force
   pushes. `helm-automation` and `ai-queue` are NOT in it (Jenkins helm-bot pushes there). Done 2026-12-20 (id 30050507).
3. Jenkins: Helm-PR-watch on the commit with the AI queue stage (ci/JENKINS_SETUP.md section 10a); after its first
   live run the fork has the branch `ai-queue`.
4. The scheduled task "Helm AI test drafts" (trig_017tGp5F4YyLbfQs8Pck8V3R): environment Default, source the fork,
   model claude-sonnet-5-5, **no connectors**, prompt `Read ci/ai/draft-tests.md on branch helm-automation and follow
   it exactly.` Created 2026-12-20, **paused** until steps 3 and the Jenkins draft check exist. Pause / delete:
   claude.ai/code/routines.

## Review (QA)
Open the draft PR, check spec + tests against the uptycslabs PR (and, once built, the Jenkins check result), edit on
the branch, replace `REVIEW BEFORE COMMITTING` with `# REVIEWED <date> <who>`, mark ready, merge into
helm-automation. To get a new draft: delete branch `claude/ai-tests-pr-<N>`.
