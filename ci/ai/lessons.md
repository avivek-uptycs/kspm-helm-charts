# Lessons for the next AI draft

What earlier drafts got wrong and QA had to correct. The agent reads this list before it writes a spec or a test
(`draft-tests.md`, step 2d). `ci/scripts/lessons.sh suggest <N>` proposes lines; **a person decides and commits them**.

Rules (checked by `ci/scripts/lessons.sh check`): one line per lesson, `- PR #<N>: <what to do>`; at most 20; none twice;
at most 200 characters. When a lesson does not help (the mistake comes back), make it a check in code and delete the line.

## Lessons

