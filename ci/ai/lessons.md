# Lessons for the next AI draft

What earlier drafts got wrong and QA had to correct. The agent reads this list before it writes a spec or a test
(`draft-tests.md`, step 2d). `ci/scripts/lessons.sh suggest <N>` proposes lines; **a person decides and commits them**.

Rules (checked by `ci/scripts/lessons.sh check`): one line per lesson, `- PR #<N>: <what to do>`; at most 20; none twice;
at most 200 characters. When a lesson does not help (the mistake comes back), make it a check in code and delete the line.

## Lessons

- PR #66: Also test a setting given as text (in quotes), for example `uptycsProtectDisabled`
- PR #66: Also test a setting left at the chart default, for example `uptycsProtectDisabled`
- PR #62: Before the push, go through the checklist case by case: each needs a test or a reason to leave it out
- PR #62: Cases with the same values and templates belong into one test that names all their case IDs, not into several
- PR #62: Use `[baseline-same]` only when main renders the same with the same values, profile and template; else leave it out
