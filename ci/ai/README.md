# ci/ai/ – AI DRAFT of spec + tests for new PRs (scheduled Claude cloud agent)

Plan piece 7 without the paid API: a **Claude Code cloud scheduled task** (runs on Anthropic's cloud under the
user's Claude Business subscription) drafts `ci/specs/pr-<N>.yaml` + `ci/generated/pr-<N>/` for new uptycslabs PRs
and opens a **draft PR into helm-automation of our fork**. QA reviews it like any generated test (ci/generated/README.md).

| File | What |
|---|---|
| `draft-tests.md` | the agent's instructions (the scheduled task's prompt only says: follow this file) |
| `ci/scripts/ai-draft-plan.sh` | which PR needs a draft (cheap, no AI): at most 1 per run, one draft per PR ever |
| `ci/scripts/ai-draft-guard.sh` | the last check before a push: only the 3 allowed files, all marked draft, one commit |

Tests: `ci/scripts/tests/ai-draft_test.sh` (38) and `ai-draft_breaks.sh` (41 planted breaks, all must be CAUGHT).

## Cost
Jenkins jobs use no tokens. Each scheduled run uses some of the subscription's usage: an empty run (no new PR)
little, a draft much more. Schedule: hourly on workdays 09:07-19:07 Asia/Kolkata (`CRON_TZ=Asia/Kolkata 7 9-19 * * 1-5`).
Later option: Helm-PR-watch starts it only when a new PR appears (no empty runs).

## Setup (once)
1. claude.ai: GitHub connected; the **Claude GitHub App installed on `avivek-uptycs/kspm-helm-charts` only** (never on
   uptycslabs – it is read with public access).
2. Fork → Settings → Rules → Rulesets → new branch ruleset, **Active**, no bypass list, targets `main`,
   `helm-automation`, `e2e-*`: restrict deletions, block force pushes, **restrict updates** – so the agent can only
   create `claude/*` branches. (Jenkins' helm-bot pushes to helm-automation: add the Jenkins token's path, or leave
   `helm-automation` out and rely on the guard – decide when creating the ruleset.)
3. Create the scheduled task (Claude Code `/schedule`, or claude.ai/code/routines): environment Default, sources
   the fork, model claude-sonnet-5-5, **no connectors**, prompt:
   `Read ci/ai/draft-tests.md on branch helm-automation and follow it exactly.`
4. Delete or pause: claude.ai/code/routines.

## Review (QA)
Open the draft PR, check spec + tests against the uptycslabs PR, edit on the branch, replace
`REVIEW BEFORE COMMITTING` with `# REVIEWED <date> <who>`, mark ready, merge into helm-automation. To get a new
draft: delete branch `claude/ai-tests-pr-<N>`.
