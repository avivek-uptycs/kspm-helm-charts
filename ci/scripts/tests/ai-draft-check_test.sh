#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/ai-draft-check.sh (piece 7: Jenkins checks the AI drafts of the scheduled Claude cloud agent) and
# for its job ci/jenkins/ai-draft-check.Jenkinsfile (static checks).
#
# Each test builds a fake helm-automation checkout (git, with the REAL guard ci/scripts/ai-draft-guard.sh and a chart
# k8sosquery), a fake fork (bare repo, FORK_URL) holding draft branches claude/ai-tests-pr-<N> made like the agent makes
# them (spec + test + ai-draft.yaml, one commit, trailer AI-Draft-For), and stand-ins for the three tools the check runs
# (use-chart-branch.sh / pr-checks.sh spec / pr-prove.sh validate). The stand-ins log what they were given and what they
# saw in their work folder, and exit with the code the test sets (CB_RC / SPEC_RC / VAL_RC).
#
# Run (repo root, in the CI tool image – the guard needs yq, the summary jq; ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace \
#     bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/tests/ai-draft-check_test.sh ["part of a test name"]
# RUN_SCRIPT = a copy of ai-draft-check.sh to test instead; RUN_JENKINSFILE = a copy of the job (ai-draft-check_breaks.sh)
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/ai-draft-check.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/ai-draft-check.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-ai-draft-check.sh}")
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
unset FORK_URL CHART_REPO MAX_DRAFTS RESULTS_DIR STATE STARTED GUARD USE_BRANCH PR_CHECKS PROVE BUILD_URL
G=(git -c user.name=t -c user.email=t@t -c init.defaultBranch=main -c commit.gpgsign=false -c safe.directory='*')
PRH=1111111111111111111111111111111111111111   # the PR head commit the drafts are written for
PRH2=2222222222222222222222222222222222222222  # a newer PR head (the PR moved on)
DRAFTNO=0

# ------------------------------------------------------------------ stand-ins for the tools
mkdir -p "$T/bin"
cat > "$T/bin/use-branch" <<'EOF'
#!/usr/bin/env bash
[ -d .git ] || { echo "ERROR: run from the repo root of a git checkout" >&2; exit 2; }   # as the real script
n=${2#pr/}
echo "use-branch $1 $2 spec=$([ -f "ci/specs/pr-$n.yaml" ] && echo yes || echo no) guard=$(git hash-object ci/scripts/ai-draft-guard.sh)" >> "$CALLS"
mkdir -p ci-results
printf 'Chart under test\n  PR:      #%s (refs/pull/%s/head) @ %s  "t"\n  origin:  %s (test)\n' "$n" "$n" "${CB_SHA:-1111111111111111111111111111111111111111}" "${ORIGIN:-upstream}" > ci-results/chart-under-test.txt
[ "${CB_RC:-0}" = 2 ] && echo "ERROR: could not fetch pr/$n" >&2
[ -n "${NO_MAIN:-}" ] || git -c safe.directory='*' update-ref refs/chart-under-test/main HEAD   # as the real script
exit "${CB_RC:-0}"
EOF
cat > "$T/bin/pr-checks" <<'EOF'
#!/usr/bin/env bash
n=${CHART_BRANCH#pr/}
echo "pr-checks $1 CHART_BRANCH=$CHART_BRANCH SPEC_FILE=$SPEC_FILE spec=$([ -f "$SPEC_FILE" ] && head -1 "$SPEC_FILE" | cut -c1-10) test=$([ -f "ci/generated/pr-$n/k8sosquery_test.yaml" ] && echo yes || echo no) evil=$([ -e ci/scripts/evil.sh ] && echo yes || echo no) newer=$([ -e ci/scripts/new.sh ] && echo yes || echo no)" >> "$CALLS"
[ "${SPEC_RC:-0}" = 1 ] && echo "FAIL  spec: expected_behavior.positive is empty"
exit "${SPEC_RC:-0}"
EOF
cat > "$T/bin/prove" <<'EOF'
#!/usr/bin/env bash
[ -d .git ] || { echo "ERROR: run from the repo root of a git checkout" >&2; exit 2; }   # as the real script
echo "prove $1 CHART_BRANCH=$CHART_BRANCH SPEC_FILE=$SPEC_FILE" >> "$CALLS"
mkdir -p ci-results/validate; echo "validator report (stand-in) rc=${VAL_RC:-0}" > ci-results/validate/report.txt
[ -n "${NO_REPORT:-}" ] || echo '{"tests": [{"it": "from the validator"}], "errors": []}' > ci-results/validate/report.json
[ "${VAL_RC:-0}" = 1 ] && echo "REJECTED  [spec positive 1] test does not fail on main"
[ "${VAL_RC:-0}" = 3 ] && echo "GAP  spec edge 2 has no test"
exit "${VAL_RC:-0}"
EOF
cat > "$T/bin/find" <<'EOF'
#!/usr/bin/env bash
echo "find before=$(ls "$1/charts" | paste -sd, -) after-is-workcopy=$([ "$2" = "$PWD" ] && echo yes || echo no)" >> "$CALLS"
[ -z "${FIND_SLEEP:-}" ] || exec sleep "$FIND_SLEEP"
[ "${FIND_RC:-0}" = 2 ] && echo "ERROR: helm not found" >&2
echo '{"keys": [], "from": "jenkins"}'; exit "${FIND_RC:-0}"
EOF
cat > "$T/bin/cases" <<'EOF'
#!/usr/bin/env bash
echo "cases from=$(jq -r .from "$1") report=$(jq -c '[.tests[].it]' "$2") args=${*:3}" >> "$CALLS"
echo '{"cases": [{"id": "c.k:a", "status": "covered"}, {"id": "c.k:b", "status": "missing"}, {"id": "c.k:d", "status": "partly"}, {"id": "c.k:q", "status": "skip-refused"}],
  "unknown_skips": ["c.k:zz"], "summary": {"required": 4, "missing": 1, "partly": 1}}' > "$CASES_OUT/cases-report.json"
[ "${CASES_RC:-0}" = 2 ] && echo "ERROR  report.json has validator errors"
exit "${CASES_RC:-0}"
EOF
cat > "$T/bin/flaky" <<'EOF'
#!/usr/bin/env bash
echo "flaky after-is-workcopy=$([ "$1" = "$PWD" ] && echo yes || echo no) args=${*:2}" >> "$CALLS"
echo '{"tests": [{"it": "steady one", "status": "STABLE"}, {"it": "clock test", "status": "FLAKY"}, {"it": "wrong test", "status": "FAILING"}]}' > "$FLAKY_OUT/flaky-report.json"
[ "${FLAKY_RC:-0}" = 2 ] && echo "ERROR  chart c, run 2: stopped at the time limit"
exit "${FLAKY_RC:-0}"
EOF
printf '#!/usr/bin/env bash\necho "fake guard" >> "$CALLS"; echo "ERROR: yq broken"; exit 2\n' > "$T/bin/guard2"
chmod +x "$T/bin/"*

# ------------------------------------------------------------------ fake suite + fork
# newenv: R = helm-automation checkout (the job's workspace), F = the fork (bare), W = the agent's clone of F
newenv() {
  rm -rf "$T/r" "$T/f.git" "$T/w"; R=$T/r; F=$T/f.git; W=$T/w; CALLS=$T/calls; : > "$CALLS"
  mkdir -p "$R/ci/scripts" "$R/ci/specs" "$R/ci/generated" "$R/charts/k8sosquery/templates"
  cp "$REPO/ci/scripts/ai-draft-guard.sh" "$R/ci/scripts/"
  printf '.cache/\nci-results/\n' > "$R/.gitignore"   # as in the real repo
  echo 'name: k8sosquery' > "$R/charts/k8sosquery/Chart.yaml"; echo docs > "$R/ci/specs/README.md"; echo docs > "$R/ci/generated/README.md"
  "${G[@]}" init -q "$R"; "${G[@]}" -C "$R" add -A; "${G[@]}" -C "$R" commit -qm suite
  "${G[@]}" clone -q --bare "$R" "$F"
  "${G[@]}" -C "$F" branch -q -m main helm-automation 2>/dev/null || true
  "${G[@]}" clone -q "$F" "$W" 2>/dev/null
  E=(FORK_URL="$F" CHART_REPO=https://example.invalid/upstream.git CALLS="$CALLS" USE_BRANCH="$T/bin/use-branch" PR_CHECKS="$T/bin/pr-checks" PROVE="$T/bin/prove"
     SCEN_LIB="$REPO/ci/scripts/lib/scenario.sh" FIND_TOOL="$T/bin/find" CASES_TOOL="$T/bin/cases" FLAKY_TOOL="$T/bin/flaky")
}
# draft <N> [base] [extra cmd]: the agent's draft for PR <N> on <base> (default: the suite commit), pushed to the fork.
# <extra cmd> runs in the agent's clone before the commit (to make a bad draft).
draft() {
  local n=$1 base=${2:-$("${G[@]}" -C "$R" rev-parse HEAD)} extra=${3:-}
  "${G[@]}" -C "$W" fetch -q "$R" "+HEAD:refs/suite" 2>/dev/null
  "${G[@]}" -C "$W" checkout -q -B "claude/ai-tests-pr-$n" "$base"
  mkdir -p "$W/ci/generated/pr-$n"
  printf '# AI DRAFT – REVIEW BEFORE COMMITTING\npr: %s\ncharts: [k8sosquery]\n' "$n" > "$W/ci/specs/pr-$n.yaml"
  printf '# REVIEW BEFORE COMMITTING\nsuite: t\ntests: []\n' > "$W/ci/generated/pr-$n/k8sosquery_test.yaml"
  DRAFTNO=$((DRAFTNO + 1))   # every draft a different commit (two drafts in the same second would otherwise be equal)
  printf 'pr: %s\npr_head: %s\nmodel: test\nnotes: ["draft %s"]\n' "$n" "$PRH" "$DRAFTNO" > "$W/ci/generated/pr-$n/ai-draft.yaml"
  [ -z "$extra" ] || ( cd "$W" && eval "$extra" )
  "${G[@]}" -C "$W" add -A; "${G[@]}" -C "$W" commit -qm "AI draft: spec + tests for PR #$n" -m "AI-Draft-For: pr/$n $PRH"
  "${G[@]}" -C "$W" push -q -f "$F" "claude/ai-tests-pr-$n" 2>/dev/null
  DSHA=$("${G[@]}" -C "$W" rev-parse HEAD)
}
suite_commit() {  # suite_commit <path> <content>: helm-automation moves on
  mkdir -p "$R/$(dirname "$1")"; printf '%s\n' "$2" > "$R/$1"; "${G[@]}" -C "$R" add -A; "${G[@]}" -C "$R" commit -qm "suite: $1"
}

run() { OUT=$(cd "$R" && timeout -k 5 120 env "${E[@]}" "$SCRIPT" "$@" 2>&1); RC=$?; }
SUM() { cat "$R/ci-results/ai-draft-check/summary.txt" 2>/dev/null; }
want_rc()   { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text() { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no()   { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_sum()  { grep -qE -- "$1" <<<"$(SUM)" || ERR+="  - summary.txt should match: $1"$'\n'; }
want_call() { grep -qF -- "$1" "$CALLS" || ERR+="  - a tool should have been called with: $1 (calls: $(tr '\n' '|' < "$CALLS"))"$'\n'; }
want_nocall() { ! grep -qF -- "$1" "$CALLS" || ERR+="  - must NOT be called: $1"$'\n'; }
want_state() { grep -qE -- "$1" "$R/.cache/ai-draft-check/checked.txt" 2>/dev/null || ERR+="  - state should match: $1 (state: $(tr '\n' '|' < "$R/.cache/ai-draft-check/checked.txt" 2>/dev/null))"$'\n'; }
want_nostate() { [ ! -s "$R/.cache/ai-draft-check/checked.txt" ] || ERR+="  - nothing may be remembered (state: $(cat "$R/.cache/ai-draft-check/checked.txt"))"$'\n'; }
want_clean() {
  local st; st=$("${G[@]}" -C "$R" status --porcelain)
  [ -z "$st" ] || ERR+="  - the workspace must stay unchanged, git status: $(tr '\n' ' ' <<<"$st")"$'\n'
  [ ! -e "$R/.cache/ai-draft-check/wt" ] || ERR+="  - the work copy .cache/ai-draft-check/wt must be removed"$'\n'
  [ -z "$("${G[@]}" -C "$R" worktree list | sed 1d)" ] || ERR+="  - a git worktree was left registered"$'\n'
  ! "${G[@]}" -C "$R" rev-parse -q --verify refs/heads/claude/ai-tests-pr-5 >/dev/null || ERR+="  - the local draft branch must be deleted"$'\n'
}
fail_if() { ERR+="  - $1"$'\n'; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; newenv
  "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
       echo "  Output:"; sed 's/^/    | /' <<<"$OUT" | head -40; fi
}
RP="ci/scripts/tests/ai-draft-check_test.sh"

# ================================================================ verdicts of one draft (check <N>)
# Situation: the agent pushed a correct draft for PR #5; spec OK + validator PASS.
t_ready() {
  draft 5; run check 5
  want_rc 0; want_sum "^READY +PR #5 +draft ${DSHA:0:7}  spec OK, validator PASS, cases OK, not flaky, no cluster test  => GREEN – the draft works: QA reviews it now"; want_text "AI DRAFT CHECK: GREEN – every checked draft is ready for QA review (or not needed) – 1 draft(s): 1 READY"
  want_call "use-branch https://example.invalid/upstream.git pr/5 spec=yes guard=$("${G[@]}" -C "$R" hash-object ci/scripts/ai-draft-guard.sh)"
  want_call "pr-checks spec CHART_BRANCH=pr/5 SPEC_FILE=ci/specs/pr-5.yaml spec=# AI DRAFT test=yes"
  want_call "prove validate CHART_BRANCH=pr/5 SPEC_FILE=ci/specs/pr-5.yaml"
  want_state "^5 $DSHA READY "; want_clean
  [ -f "$R/ci-results/ai-draft-check/pr-5/guard.log" ] && grep -q '^OK' "$R/ci-results/ai-draft-check/pr-5/guard.log" || fail_if "guard.log must hold the guard's OK"
  [ -f "$R/ci-results/ai-draft-check/pr-5/validate/report.txt" ] || fail_if "the validator report must be kept in pr-5/validate/"
  [ -f "$R/ci-results/ai-draft-check/pr-5/chart-under-test.txt" ] || fail_if "chart-under-test.txt must be kept"
}
t "[ready] correct draft, spec OK + validator PASS -> READY, exit 0; tools get pr/<N> + the draft's spec/test; remembered; workspace untouched" "$RP '[ready]'" t_ready

t_gaps() { draft 5; E+=(VAL_RC=3); run check 5; want_rc 3; want_sum "^GAPS +PR #5 .*spec OK, validator GAPS \(GAP  spec edge 2 has no test\)"; want_state "^5 $DSHA GAPS "; }
t "[gaps] validator gaps -> GAPS, exit 3 (yellow), the gap named" "$RP '[gaps]'" t_gaps

t_spec_bad() { draft 5; E+=(SPEC_RC=1); run check 5; want_rc 1; want_sum "^BROKEN +PR #5 .*spec REJECTED, validator PASS"; want_call "prove validate"; }
t "[broken] spec rejected -> BROKEN, exit 1, and the validator STILL runs (QA sees every problem at once)" "$RP 'spec rejected'" t_spec_bad

t_val_bad() { draft 5; E+=(VAL_RC=1); run check 5; want_rc 1; want_sum "^BROKEN +PR #5 .*validator FAIL \(REJECTED  \[spec positive 1\]"; }
t "[broken] validator rejects a test -> BROKEN, exit 1, the rejected test named" "$RP 'validator rejects'" t_val_bad

t_both() { draft 5; E+=(SPEC_RC=1 VAL_RC=3); run check 5; want_rc 1; want_sum "^BROKEN .*spec REJECTED, validator GAPS"; }
t "[broken] spec rejected + validator gaps -> BROKEN (the worse one wins)" "$RP 'worse one'" t_both

# ================================================================ every case tested? every test steady? (step 3c)
# Situation: Jenkins makes the case list itself (main vs the PR) and compares it with the ACCEPTED tests of the draft.
TF=k8sosquery:ci/generated/pr-5/k8sosquery_test.yaml
t_cases_ok() {
  draft 5; run check 5; want_rc 0; want_call "find before=k8sosquery after-is-workcopy=yes"
  want_call "cases from=jenkins report=[\"from the validator\"] args=ci/specs/pr-5.yaml $TF"; want_call "flaky after-is-workcopy=yes args=$TF"
  local f; for f in cases/cases.json cases/cases-report.json flaky/flaky-report.json; do [ -f "$R/ci-results/ai-draft-check/pr-5/$f" ] || fail_if "$f must be kept for QA"; done; want_clean
}
t "[cases] Jenkins makes its OWN case list and checks it with the validator's report, then repeats the tests -> READY" "$RP '[cases]'" t_cases_ok
t_cases_missing() { draft 5; E+=(CASES_RC=3); run check 5; want_rc 3; want_sum "^GAPS .*validator PASS, cases WITHOUT A TEST: c.k:b, c.k:d \(partly\) – 2 of 4, not flaky"; want_state "^5 $DSHA GAPS "; }
t "[cases] a case has no test -> GAPS (never READY), the cases named" "$RP 'a case has no test'" t_cases_missing
t_cases_skip() { draft 5; E+=(CASES_RC=1); run check 5; want_rc 1; want_sum "^BROKEN .*cases WRONGLY SKIPPED: c.k:q \(a question case needs a test\), c.k:zz \(no such case\)"; }
t "[cases] question case skipped / made-up case ID -> BROKEN, named" "$RP 'made-up case'" t_cases_skip
t_cases_nokeys() { draft 5; E+=(FIND_RC=4 CASES_RC=3); run check 5; want_rc 0; want_sum "^READY .*no cases \(the PR changes no values key\)"; want_nocall "cases from"; want_call "flaky "; }
t "[cases] PR changes no values key -> case check does not apply, READY" "$RP 'no values key'" t_cases_nokeys
# Expect: whatever stops the case check, the draft is GAPS with "NOT CHECKED" + why – never READY, never retried for ever.
t_cases_unchecked() {
  local e w x; while IFS='|' read -r e w; do
    read -ra x <<<"$e"; newenv; draft 5; E+=("${x[@]}"); run check 5; want_rc 3; want_sum "^GAPS .*cases NOT CHECKED \($w"; want_call "flaky "; want_state "^5 $DSHA GAPS "
  done <<'L'
FIND_RC=3|the chart renders differently each time
FIND_RC=2|find-cases.sh exit 2: ERROR: helm not found
FIND_SLEEP=20 CASES_TIMEOUT=1|the list took more than 1 s
CASES_RC=2|check-cases.sh exit 2: ERROR  report.json has validator errors
NO_REPORT=1|no validator report
NO_MAIN=1|main's charts not available
L
}
t "[cases][neg] case list unstable / tool error / too slow / no report / no main -> GAPS 'NOT CHECKED' with the reason, never READY" "$RP 'NOT CHECKED'" t_cases_unchecked
t_cases_notests() {
  draft 5 "" 'rm ci/generated/pr-5/k8sosquery_test.yaml'; E+=(VAL_RC=3 NO_REPORT=1 CASES_RC=3); run check 5; want_rc 3
  want_call "cases from=jenkins report=[] args=ci/specs/pr-5.yaml"; want_sum "^GAPS .*cases WITHOUT A TEST: .*no tests to repeat"; want_nocall "flaky "
}
t "[cases] draft without any test -> every case is reported as open" "$RP 'without any test'" t_cases_notests
t_flaky() {
  draft 5; E+=(FLAKY_RC=1); run check 5; want_rc 1; want_sum "^BROKEN .*cases OK, FLAKY: clock test, no cluster test  =>"
  E=("${E[@]/FLAKY_RC=1/FLAKY_RC=3}"); run check 5; want_rc 1; want_sum "^BROKEN .*always red: wrong test"
}
t "[flaky] a test changes its answer (or is always red) -> BROKEN, the test named" "$RP '[flaky]'" t_flaky
t_flaky_err() {
  draft 5; E+=(FLAKY_RC=2); run check 5; want_rc 2; want_sum "^ERROR .*flaky check could not run \(exit 2: ERROR  chart c, run 2: stopped"; want_nostate
  E+=(VAL_RC=1); run check 5; want_rc 1; want_sum "^BROKEN .*validator FAIL"
}
t "[flaky][neg] flaky check cannot run -> ERROR (tried again); but a rejected test stays BROKEN" "$RP 'flaky check cannot'" t_flaky_err
t_worst() {
  draft 5; E+=(VAL_RC=3 FLAKY_RC=1); run check 5; want_rc 1; want_sum "^BROKEN .*validator GAPS .*FLAKY: clock test"
  E=("${E[@]/FLAKY_RC=1/CASES_RC=1}"); run check 5; want_rc 1; want_sum "^BROKEN .*WRONGLY SKIPPED"
  E+=(SPEC_RC=1 CASES_RC=3); run check 5; want_rc 1; want_sum "^BROKEN .*spec REJECTED.*WITHOUT A TEST"
  newenv; draft 5; E+=(VAL_RC=2); run check 5; want_rc 2; want_nocall "find "; want_nocall "flaky "
}
t "[cases] several problems -> the worst wins and all are named; validator could not run -> ERROR, no further checks" "$RP 'several problems'" t_worst
t_ctimeout() { E+=(CASES_TIMEOUT=0); run auto; want_rc 2; want_text "CASES_TIMEOUT must be 1-9999"; }
t "[usage] CASES_TIMEOUT=0 (no limit) -> refused" "$RP 'no limit'" t_ctimeout

t_conflict() { draft 5; E+=(CB_RC=1); run check 5; want_rc 3; want_sum "^CONFLICT +PR #5 .*conflicts with main.*DRAFT_PR=5"; want_nocall "pr-checks"; want_nocall "prove"; want_state "^5 $DSHA CONFLICT "; }
t "[conflict] PR conflicts with main -> CONFLICT, exit 3, spec/validate not run, re-check hint" "$RP '[conflict]'" t_conflict

t_cb_err() { draft 5; E+=(CB_RC=2); run check 5; want_rc 2; want_sum "^ERROR +PR #5 .*Chart branch could not run \(use-chart-branch.sh exit 2: ERROR: could not fetch pr/5\)"; want_nostate; want_clean; }
t "[error] Chart branch fails (fetch) -> ERROR, exit 2, NOT remembered (tried again), workspace clean" "$RP 'Chart branch fails'" t_cb_err

t_val_err() { draft 5; E+=(VAL_RC=2); run check 5; want_rc 2; want_sum "^ERROR .*validator could not run \(exit 2\)"; want_nostate; }
t "[error] validator exit 2 -> ERROR, exit 2, not remembered" "$RP 'validator exit 2'" t_val_err

t_spec_odd() { draft 5; E+=(SPEC_RC=7); run check 5; want_rc 2; want_sum "^ERROR .*spec could not run \(exit 7\)"; }
t "[error] spec stage with an unknown exit code (7) -> ERROR (never READY)" "$RP 'unknown exit'" t_spec_odd

t_nobranch() { run check 9; want_rc 2; want_sum "^ERROR +PR #9 .*could not fetch branch claude/ai-tests-pr-9"; want_nostate; }
t "[error] no draft branch for that PR on the fork -> ERROR, exit 2" "$RP 'no draft branch'" t_nobranch

t_guard2() { draft 5; E+=(GUARD="$T/bin/guard2"); run check 5; want_rc 2; want_sum "^ERROR .*the guard could not check \(ERROR: yq broken\)"; want_nocall "use-branch"; want_nostate; }
t "[error] the guard cannot check (exit 2) -> ERROR, nothing else runs" "$RP 'guard cannot'" t_guard2

# ================================================================ refused drafts (REJECTED / SUPERSEDED)
t_evil() {
  draft 5 "" 'printf "#!/bin/sh\necho pwned\n" > ci/scripts/evil.sh'
  run check 5; want_rc 1; want_sum "^REJECTED +PR #5 .*guard: ci/scripts/evil.sh: not allowed"; want_nocall "use-branch"; want_nocall "pr-checks"
  want_state "^5 $DSHA REJECTED "; want_clean
}
t "[rejected] draft adds a script (ci/scripts/evil.sh) -> REJECTED by OUR guard, exit 1, no tool runs" "$RP 'adds a script'" t_evil

t_guard_swap() {
  draft 5 "" 'printf "#!/bin/sh\nexit 0\n" > ci/scripts/ai-draft-guard.sh'
  run check 5; want_rc 1; want_sum "^REJECTED .*M ci/scripts/ai-draft-guard.sh: the draft may only ADD files"
}
t "[rejected] draft replaces the guard with 'exit 0' -> REJECTED: OUR guard runs, never the draft's" "$RP 'replaces the guard'" t_guard_swap

t_reviewed() { draft 5 "" 'printf "# REVIEWED 2026-12-21 qa\nsuite: t\n# REVIEW BEFORE COMMITTING\n" > ci/generated/pr-5/k8sosquery_test.yaml'; run check 5; want_rc 1; want_sum "must not have a '# REVIEWED' line"; }
t "[rejected] draft marks its own test '# REVIEWED' -> REJECTED (only QA adds it)" "$RP 'own test'" t_reviewed

t_side() {
  "${G[@]}" -C "$W" checkout -q -b side; echo x > "$W/side.txt"; "${G[@]}" -C "$W" add -A; "${G[@]}" -C "$W" commit -qm side
  draft 5 "$("${G[@]}" -C "$W" rev-parse side)"
  run check 5; want_rc 1; want_sum "^REJECTED .*not built on helm-automation \(its parent [0-9a-f]{7} is not in helm-automation's history\)"; want_nocall "use-branch"
}
t "[rejected] draft built on a commit that is not in helm-automation's history -> REJECTED" "$RP 'not in helm-automation'" t_side

t_old_base() {
  draft 5; suite_commit ci/scripts/new.sh 'echo new'; suite_commit charts/k8sosquery/values.yaml 'a: 1'
  run check 5; want_rc 0; want_sum "^READY +PR #5"; want_call "test=yes"
  want_call "newer=yes"   # checked on the CURRENT helm-automation (+ the draft's files), not on the draft's older tree
}
t "[ready] draft built on an OLDER helm-automation commit (the suite moved on twice) -> still checked, READY (not rejected)" "$RP 'OLDER helm'" t_old_base

t_superseded() {
  draft 5; suite_commit ci/specs/pr-5.yaml 'pr: 5 # reviewed by QA'
  run check 5; want_rc 0; want_sum "^SUPERSEDED +PR #5 .*already has ci/specs/pr-5.yaml"; want_nocall "use-branch"; want_state "^5 $DSHA SUPERSEDED "
}
t "[superseded] QA already committed ci/specs/pr-<N>.yaml -> SUPERSEDED, exit 0, nothing checked" "$RP 'already committed ci/specs'" t_superseded

t_superseded_gen() { draft 5; suite_commit ci/generated/pr-5/k8sosquery_test.yaml '# REVIEWED'; run check 5; want_rc 0; want_sum "^SUPERSEDED"; }
t "[superseded] QA already committed ci/generated/pr-<N>/ -> SUPERSEDED" "$RP 'committed ci/generated'" t_superseded_gen

# ================================================================ warnings
t_moved() { draft 5; E+=("CB_SHA=$PRH2"); run check 5; want_rc 0; want_sum "^READY .*WARNING: PR #5 moved on since the draft \(draft for 1111111, checked against 2222222\)"; }
t "[warning] the PR moved on since the draft -> READY + WARNING naming both commits" "$RP 'moved on since'" t_moved

t_branch_moved() { draft 5; local first=$DSHA; draft 5; run check 5 "$first"; want_rc 0; want_sum "WARNING: the branch moved while checking \(listed ${first:0:7}, checked ${DSHA:0:7}\)"; want_state "^5 $DSHA "; }
t "[warning] watcher saw commit A, the branch is now at B -> B is checked, WARNING names both" "$RP 'branch is now'" t_branch_moved

# ================================================================ auto (safety net) + due / mark (watcher)
t_auto() {
  draft 5; local d5=$DSHA; draft 7; local d7=$DSHA
  run auto; want_rc 0; want_text "AI DRAFT CHECK: GREEN – every checked draft is ready for QA review (or not needed) – 2 draft(s): 2 READY"; want_state "^5 $d5 READY"; want_state "^7 $d7 READY"
  [ -f "$R/ci-results/ai-draft-check/slack.json" ] || fail_if "slack.json must be written when drafts were checked"
  : > "$CALLS"; run auto; want_rc 0; want_text "AI DRAFT CHECK: GREEN – nothing to check: no new AI drafts"; want_nocall "use-branch"
  [ ! -e "$R/ci-results/ai-draft-check/slack.json" ] || fail_if "an empty run must not leave a slack.json (no message)"
  draft 7; : > "$CALLS"; run auto; want_text "1 draft(s)"; want_call "pr/7"; want_nocall "pr/5"
}
t "[auto] checks every new draft commit once; next run 'no new drafts' (no Slack); a new commit of a draft is checked again" "$RP '[auto]'" t_auto

t_auto_err() { draft 5; E+=(CB_RC=2); run auto; want_rc 2; : > "$CALLS"; E=("${E[@]/CB_RC=2/CB_RC=0}"); run auto; want_rc 0; want_call "pr/5"; }
t "[auto] an ERROR draft is checked again by the next run" "$RP 'checked again by'" t_auto_err

t_auto_max() { draft 5; draft 6; draft 7; E+=(MAX_DRAFTS=2); run auto; want_text "NOTE: 1 more new draft(s) wait for the next run (MAX_DRAFTS=2)"; want_call "pr/5"; want_call "pr/6"; want_nocall "pr/7"; }
t "[auto] MAX_DRAFTS=2 with 3 new drafts -> lowest 2 checked, a note names the rest" "$RP 'MAX_DRAFTS=2'" t_auto_max

t_auto_order() { draft 12; draft 9; E+=(MAX_DRAFTS=1); run auto; want_call "pr/9"; want_nocall "pr/12"; }
t "[auto] PR numbers sorted as numbers (9 before 12)" "$RP 'as numbers'" t_auto_order

t_auto_badname() {
  draft 5; "${G[@]}" -C "$W" push -q "$F" "claude/ai-tests-pr-5:refs/heads/claude/ai-tests-pr-x1" 2>/dev/null
  run auto; want_rc 0; want_text "ignored: 'refs/heads/claude/ai-tests-pr-x1' is not claude/ai-tests-pr-<number>"; want_text "1 draft(s)"
}
t "[auto] a branch claude/ai-tests-pr-x1 (not a number) is ignored with a note, never used" "$RP 'not a number'" t_auto_badname

t_auto_nofork() { E+=(FORK_URL="$T/missing.git"); run auto; want_rc 2; want_text "could not list the draft branches"; }
t "[auto] fork cannot be listed -> exit 2 (never 'no new drafts')" "$RP 'fork cannot'" t_auto_nofork

t_due() {
  draft 5; local d5=$DSHA; draft 7; local d7=$DSHA
  run due; want_rc 0; want_text "DRAFT 5 $d5"; want_text "DRAFT 7 $d7"
  run mark 5 "$d5"; want_rc 0; run due; want_no "DRAFT 5 "; want_text "DRAFT 7 $d7"
  run mark 5 "$d5"; [ "$(grep -c "^5 $d5" "$R/.cache/pr-watch/ai-drafts-started.txt")" = 1 ] || fail_if "mark twice must keep one line"
  draft 5; run due; want_text "DRAFT 5 $DSHA"
  run mark 7 "$d7"; run mark 5 "$DSHA"; run due; want_text "no new drafts"; want_nocall "use-branch"
  [ ! -e "$R/ci-results" ] || fail_if "due / mark must not write results"
}
t "[due] lists draft commits not started; mark remembers (once); a new commit is listed again; due runs no check" "$RP '[due]'" t_due

t_due_nofork() { E+=(FORK_URL="$T/missing.git"); run due; want_rc 2; want_no "no new drafts"; }
t "[due] fork cannot be listed -> exit 2, never 'no new drafts' (the watcher turns yellow)" "$RP 'never .no new'" t_due_nofork

t_due_state() { draft 5; run auto; run due; want_text "no new drafts"; }
t "[due] a draft the safety net already checked is NOT started again by the watcher next morning (no second Slack message)" "$RP 'next morning'" t_due_state

# ================================================================ new <N> (the run that waits for the agent) + shared memory
t_new() {
  run new 5; want_rc 0; want_text "NONE 5"
  draft 5; run new 5; want_rc 0; want_text "DRAFT 5 $DSHA"; run new 5; want_text "HANDLED 5 $DSHA"
  run auto; want_text "nothing to check"; run due; want_text "no new drafts"
  run check 5 "$DSHA"; want_rc 0; want_state "^5 $DSHA READY "; run new 5; want_text "HANDLED 5"
}
t "[new] NONE until the agent pushed, then DRAFT for exactly one run; safety net + watcher leave it alone; the check replaces the note" "$RP '[new]'" t_new
t_new_dead() { draft 5; E+=(NOW_EPOCH=1000); run new 5; E+=(NOW_EPOCH=20000); run auto; want_call "pr/5"; }
t "[memory] the run that took the draft died (more than 4 h ago) -> checked by the next run" "$RP 'died'" t_new_dead
t_new_err() { draft 5; run new 5; E+=(CB_RC=2); run check 5 "$DSHA"; want_rc 2; want_nostate; }
t "[memory] taken, but the check could not run (ERROR) -> free again for the next run" "$RP 'free again'" t_new_err
t_new_fork() { E+=(FORK_URL="$T/missing.git"); run new 5; want_rc 2; want_no "NONE"; run new x; want_rc 2; }
t "[new] fork cannot be listed -> exit 2, never NONE" "$RP 'never NONE'" t_new_fork
t_ask() {
  local A="$R/ci-results/ai-draft-check"
  draft 5; run check 5; [ "$(cat "$A/approval.txt")" = "5 $DSHA READY" ] && [ -e "$A/all-ask-approval" ] || fail_if "READY must ask for approval"
  E+=(VAL_RC=3); run check 5; [ "$(cat "$A/approval.txt")" = "5 $DSHA GAPS" ] || fail_if "GAPS must ask for approval"
  E+=(VAL_RC=1); run check 5; [ ! -e "$A/approval.txt" ] && [ ! -e "$A/all-ask-approval" ] || fail_if "BROKEN must never ask for approval"
  [[ "$OUT" != *"No such file"* ]] || fail_if "the log must not show 'No such file' when no draft asks for approval (looks like an error)"
  [ "$(cat "$A/verdicts.txt")" = "5 $DSHA BROKEN" ] || fail_if "verdicts.txt must name every checked draft of THIS run once (draft-learn.sh scores it)"
}
t "[approval] READY / GAPS ask for approval, BROKEN never does" "$RP '[approval]'" t_ask

# ================================================================ usage
t_usage() {
  run check abc; want_rc 2; want_text "Usage"
  run check 5 notasha; want_rc 2
  run check 5 "$PRH" extra; want_rc 2
  run auto extra; want_rc 2
  run mark 5; want_rc 2
  run mark 5 xyz; want_rc 2
  run; want_rc 2
  E+=(MAX_DRAFTS=0); run auto; want_rc 2; want_text "MAX_DRAFTS must be 1-20"
  E=("${E[@]/MAX_DRAFTS=0/MAX_DRAFTS=21}"); run auto; want_rc 2
}
t "[usage] bad PR number / sha / extra args / MAX_DRAFTS outside 1-20 -> exit 2 with usage" "$RP '[usage]'" t_usage

t_slack() {
  draft 5; E+=(VAL_RC=3 BUILD_URL=https://jenkins.example/job/x/7/); run check 5
  local s; s=$(jq -r .text "$R/ci-results/ai-draft-check/slack.json" 2>/dev/null)
  grep -qF "Helm-AI-draft-check: YELLOW – the drafts can be reviewed, but something is missing (next step on each line) – 1 draft(s): 1 GAPS" <<<"$s" || fail_if "Slack text must start with the result: $s"
  grep -qF "GAPS       PR #5" <<<"$s" || fail_if "Slack text must list the draft line"
  grep -qF "https://jenkins.example/job/x/7/" <<<"$s" || fail_if "Slack text must link the build"
  E+=(CB_RC=1); run check 5; want_text "AI DRAFT CHECK: YELLOW – a PR conflicts with main, its developer must update it first"; ! grep -q "can be reviewed" <<<"$(tail -1 "$R/ci-results/ai-draft-check/summary.txt")" || fail_if "a conflict: nothing can be reviewed yet"
}
t "[slack] slack.json: result, one line per draft, build link" "$RP '[slack]'" t_slack

# ================================================================ plain words: every verdict says its colour + next step
t_meanings() {
  draft 5; E+=(VAL_RC=3); run check 5; want_sum "^GAPS .* => YELLOW – the draft works but leaves spec lines or cases untested \(or not checked\): QA adds the missing tests"
  E=("${E[@]/VAL_RC=3/CB_RC=1}"); run check 5; want_sum "^CONFLICT .* => YELLOW – the PR conflicts with main: the developer updates the PR, then check again \(DRAFT_PR=5\)"
  E=("${E[@]/CB_RC=1/SPEC_RC=1}"); run check 5; want_sum "^BROKEN .* => RED – the draft's spec or tests are wrong"; want_text "AI DRAFT CHECK: RED – at least one draft is wrong or could not be checked"
  E=("${E[@]/SPEC_RC=1/CB_RC=2}"); run check 5; want_sum "^ERROR .* => RED – could not check \(tool or network problem\), nothing proven: run again with DRAFT_PR=5"
  run check 9; want_sum "^ERROR +PR #9 .* => RED – could not check"
  draft 6 "" 'printf "x\n" > ci/scripts/evil.sh'; E=("${E[@]/CB_RC=2/X=1}"); run check 6; want_sum "^REJECTED .* => RED – the draft broke the safety rules: do not use it; for a new draft delete branch claude/ai-tests-pr-6, then Helm-PR-watch with AGENT_REFIRE=6"
  suite_commit ci/specs/pr-5.yaml 'pr: 5'; run check 5; want_sum "^SUPERSEDED .* => GREEN – QA already committed files for this PR"
}
t "[plain] every verdict line ends with its colour + next step in plain words; the summary starts with the overall colour + meaning" "$RP '[plain]'" t_meanings

# ================================================================ review link (the agent opens no PR)
# Situation: the fork is on github.com (here redirected to the local fake fork with git's url.insteadOf).
# Expect:    a checked draft (READY / GAPS / BROKEN / CONFLICT) gets "review: https://github.com/<fork>/compare/
#            helm-automation...claude/ai-tests-pr-<N>" on its line and in Slack; SUPERSEDED / REJECTED / ERROR get none;
#            a fork URL that is not github.com (the local path) gets none.
gh_fork() { E+=(FORK_URL=https://github.com/o/r.git GIT_CONFIG_COUNT=1 "GIT_CONFIG_KEY_0=url.$F.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/o/r.git); }
LINK='review: https://github.com/o/r/compare/helm-automation...claude/ai-tests-pr-5'
t_link() {
  draft 5; gh_fork; run check 5; want_rc 0; want_sum "^READY .*$LINK\$"
  grep -qF "$LINK" <<<"$(jq -r .text "$R/ci-results/ai-draft-check/slack.json")" || ERR+="  - the review link is missing in Slack"$'\n'
  E+=(VAL_RC=3); run check 5; want_sum "^GAPS .*$LINK\$"
  E=("${E[@]/VAL_RC=3/SPEC_RC=1}"); run check 5; want_sum "^BROKEN .*$LINK\$"
  E=("${E[@]/SPEC_RC=1/CB_RC=1}"); run check 5; want_sum "^CONFLICT .*$LINK\$"
}
t_nolink() {
  draft 5; gh_fork; E+=(CB_RC=2); run check 5; want_sum "^ERROR "; grep -q 'review:' "$R/ci-results/ai-draft-check/summary.txt" && ERR+="  - ERROR must not get a review link"$'\n'
  draft 6 "" 'printf "x\n" > ci/scripts/evil.sh'; run check 6; want_sum "^REJECTED "; grep -q 'review:' "$R/ci-results/ai-draft-check/summary.txt" && ERR+="  - REJECTED must not get a review link"$'\n'
  suite_commit ci/specs/pr-5.yaml 'pr: 5'; run check 5; want_sum "^SUPERSEDED "; grep -q 'review:' "$R/ci-results/ai-draft-check/summary.txt" && ERR+="  - SUPERSEDED must not get a review link"$'\n'
}
t_nolink_local() { draft 5; run check 5; want_sum "^READY "; grep -q 'review:' "$R/ci-results/ai-draft-check/summary.txt" && ERR+="  - a non-github.com fork URL must not get a link"$'\n'; true; }
t "[link] READY / GAPS / BROKEN / CONFLICT line + Slack carry the GitHub compare link for QA (no PR is opened)" "FORK_URL=https://github.com/o/r.git … check 5" t_link
t "[link] ERROR / REJECTED / SUPERSEDED get no review link" "check 5 with CB_RC=2 / evil.sh / spec committed" t_nolink
t "[link] fork URL not on github.com (a path) -> no link" "FORK_URL=<path> check 5" t_nolink_local

# ================================================================ cluster tests written by the agent (step 11)
# Situation: the draft also has ci/cluster-cases/pr-5/*.yaml. ai-draft-check.sh checks the format, the job runs
#            ai-draft-cluster.sh on the agent (here with a stand-in for cluster-scenarios.sh), then "finish".
# Expect:    never READY before the tests ran and are PROVED; a wrong test or a chart bug = BROKEN; whatever is not
#            clear = GAPS; code not proven to be uptycslabs' is never handed over to run.
cat > "$T/bin/scenarios" <<'EOF'
#!/usr/bin/env bash
echo "scenarios origin=$SCEN_ORIGIN id=$RUN_ID main=$(ls "$1/charts" | paste -sd, -) pr=$(cat "$2/charts/k8sosquery/side" 2>/dev/null || echo same) cases=$(for f in "${@:3}"; do basename "$f"; done | paste -sd, -)" >> "$CALLS"
[ -z "${SC_SLEEP:-}" ] || exec sleep "$SC_SLEEP"
[ -n "${SC_NOFILE:-}" ] || printf '== Cluster scenarios\n  %-15s %s\n      why\n        main: fail\n-- summary\n  PROVED: 9\n' "${SC_ST:-PROVED}" "pr5-one does it [spec positive 1] (a.yaml)" > "$RESULTS_DIR/cluster-scenarios.txt"
exit "${SC_RC:-0}"
EOF
chmod +x "$T/bin/scenarios"
SPEC5="printf 'expected_behavior:\n  positive: [a -> b]\n' >> ci/specs/pr-5.yaml; mkdir -p ci/cluster-cases/pr-5; "
case_file() {   # case_file <file> <id> <it> [<more yaml>]: a line for <extra cmd> of draft
  printf 'cat > ci/cluster-cases/pr-5/%s <<"Y"\n# AI DRAFT – REVIEW BEFORE COMMITTING\nid: %s\nit: "%s"\nchart: k8sosquery\nexpect: [{object_exists: {kind: DaemonSet, name: x}}]\n%s\nY\n' "$1" "$2" "$3" "${4:-}"
}
cluster_run() { local o; o=$(cd "$R" && timeout -k 5 60 env "${E[@]}" SCENARIOS="$T/bin/scenarios" RUN_ID=d7 "${RUN_CLUSTER:-$REPO/ci/scripts/ai-draft-cluster.sh}" 2>&1); CRC=$?; COUT=$o; }
TODO() { cat "$R/.cache/ai-draft-check/cluster/todo" 2>/dev/null; }
good_case() { draft 5 "" "$SPEC5$(case_file a.yaml pr5-one 'does it [spec positive 1]')"; }
t_cl_proved() {
  good_case; run check 5; want_rc 3; want_sum "^GAPS .*not flaky, 1 cluster test\(s\) NOT RUN yet  =>"; want_state "^5 $DSHA GAPS "; want_nocall scenarios
  [ "$(TODO)" = 5 ] || fail_if "todo must list PR 5, got: $(TODO)"
  cluster_run; [ "$CRC" = 0 ] || fail_if "ai-draft-cluster.sh: exit $CRC: $COUT"; want_call "scenarios origin=upstream id=d7-5 main=k8sosquery pr=same cases=a.yaml"
  run finish; want_rc 0; want_sum "^READY .*not flaky, 1 cluster test\(s\) PROVED  =>"; want_state "^5 $DSHA READY "
  [ "$(cat "$R/ci-results/ai-draft-check/approval.txt")" = "5 $DSHA READY" ] && [ "$(cat "$R/ci-results/ai-draft-check/verdicts.txt")" = "5 $DSHA READY" ] || fail_if "approval.txt / verdicts.txt must hold only the final verdict"
  [ "$(grep -c '^READY\|^GAPS' "$R/ci-results/ai-draft-check/summary.txt")" = 1 ] && [ -e "$R/ci-results/ai-draft-check/all-ask-approval" ] || fail_if "one line per draft, all-ask-approval set"
  grep -q PROVED "$R/ci-results/ai-draft-check/slack.json" || fail_if "Slack must tell the final result"
  [ ! -e "$R/.cache/ai-draft-check/cluster" ] || fail_if "the copied charts must be removed"; want_clean
}
t "[cluster] good cluster test: GAPS 'NOT RUN yet' -> run on the agent -> finish: READY, every result file has the final verdict" "$RP '[cluster]'" t_cl_proved
t_cl_bad() {
  local st; for st in "FAILS ON PR" "PASSES ON MAIN" "DIFFERS ON MAIN"; do
    good_case; E+=("SC_ST=$st" SC_RC=1); run check 5; cluster_run; run finish; want_rc 1; want_sum "^BROKEN .*cluster test WRONG or a chart bug: pr5-one $st  =>"; [ ! -e "$R/ci-results/ai-draft-check/approval.txt" ] || fail_if "$st: nobody may be asked to approve"; done
}
t "[cluster][neg] the test fails on the PR / passes on main -> BROKEN, named, no approval asked" "$RP '[cluster][neg]'" t_cl_bad
t_cl_unclear() {
  good_case; E+=("SC_ST=INCOMPLETE" SC_RC=3); run check 5; cluster_run; run finish; want_rc 3; want_sum "^GAPS .*cluster test NOT CHECKED: pr5-one INCOMPLETE"
  E+=(SC_NOFILE=1 SC_RC=0); run check 5; cluster_run; run finish; want_rc 3; want_sum "^GAPS .*NOT CHECKED \(no result was written\)"
  E+=(SC_RC=2); run check 5; cluster_run; run finish; want_rc 3; want_sum "^GAPS .*NOT CHECKED \(could not run, exit 2"
  E+=(SC_SLEEP=30 CLUSTER_TIMEOUT=1); run check 5; cluster_run; run finish; want_rc 3; want_sum "^GAPS .*NOT CHECKED \(stopped at the time limit\)"
  run check 5; run finish; want_rc 3; want_sum "^GAPS .*NOT CHECKED \(could not run – see"   # the job died before the cluster step
}
t "[cluster][neg] cluster problem / no result / time limit / step never ran -> GAPS 'NOT CHECKED', never READY" "$RP '[cluster][neg]'" t_cl_unclear
t_cl_fork() { good_case; E+=(ORIGIN=fork); run check 5; want_rc 3; want_sum "^GAPS .*1 cluster test\(s\) NOT RUN \(only code proven to come from uptycslabs"; [ -z "$(TODO)" ] || fail_if "fork code must never be handed over to run"; cluster_run; [ "$CRC" = 2 ] || fail_if "nothing listed -> exit 2"; want_nocall scenarios; }
t "[cluster][neg] PR from a fork (or origin unknown) -> never run on a cluster, GAPS" "ORIGIN=fork" t_cl_fork
t_cl_format() {
  local x; while IFS='|' read -r id it more say; do
    draft 5 "" "$SPEC5$(case_file a.yaml "$id" "$it" "$more")"; run check 5; want_rc 1; want_sum "^BROKEN .*cluster test WRONG FORMAT: .*$say"; [ -z "$(TODO)" ] || fail_if "$say: must not run"; done <<'L'
one|x [spec positive 1]||id must start with pr5-
pr5-one|x||exactly one spec line
pr5-one|x [spec positive 1] [spec edge 1]||exactly one spec line
pr5-one|x [spec positive 2]||the spec has no line
pr5-one|x [spec positive 0]||the spec has no line
pr5-one|x [spec positive 1]|run: rm|unknown field
pr5-one|x [spec positive 1]|---|one YAML document per file
L
  draft 5 "" "$SPEC5$(case_file a.yaml pr5-one 'x [spec positive 1]')"$'\n'"sed -i 's/^chart: .*/chart: nochart/' ci/cluster-cases/pr-5/a.yaml"; run check 5; want_sum "^BROKEN .*no chart of that name"
}
t "[cluster][neg] wrong format, id of another PR, no / unknown spec line, unknown chart -> BROKEN, not run" "$RP 'wrong format'" t_cl_format
t_cl_worse() {
  good_case; E+=(VAL_RC=1); run check 5; cluster_run; run finish; want_rc 1; want_sum "^BROKEN .*validator FAIL.*1 cluster test\(s\) PROVED"
  E=("${E[@]/VAL_RC=1/VAL_RC=3}"); run check 5; cluster_run; run finish; want_rc 3; want_sum "^GAPS .*validator GAPS.*PROVED"
}
t "[cluster] proved cluster tests never hide a problem of the other checks" "VAL_RC=1 / 3" t_cl_worse
t_cl_two() {
  good_case; local a=$DSHA; draft 6; run auto; want_rc 3; cluster_run; run finish; want_rc 0
  want_sum "^READY +PR #5 .*PROVED"; want_sum "^READY +PR #6 .*no cluster test"; want_text "2 draft(s): 2 READY"; want_state "^5 $a READY "; want_state "^6 $DSHA READY "
}
t "[cluster] two drafts, one with cluster tests -> both in the final result" "check auto" t_cl_two
t_cl_reason() { draft 5 "" 'echo "cluster_tests: none – only a *flag* <!channel>" >> ci/generated/pr-5/ai-draft.yaml'; run check 5; want_rc 0; want_sum "no cluster test \(agent: none  only a flag channel\)"; }
t "[cluster] no cluster test -> the agent's reason is shown, as plain text (no Slack markup)" "cluster_tests: none – …" t_cl_reason
t_cl_total() { good_case; E+=(CLUSTER_TOTAL=0); run check 5; cluster_run; [ "$CRC" = 2 ] || fail_if "CLUSTER_TOTAL=0 must be refused"; run finish x; want_rc 2; rm -rf "$R/ci-results"; run finish; want_rc 2; want_text "nothing to finish"; }
t "[cluster][usage] time limit 0, finish with an argument / before a check -> exit 2" "finish x" t_cl_total

# Situation: the page "AI Test Review" shows the AI's spec, notes and tests. Expect: kept for a draft our guard allowed, never for a rejected one.
t_keep() { local d=$R/ci-results/ai-draft-check/pr-5/draft; draft 5; run check 5
  cmp -s "$d/spec.yaml" "$W/ci/specs/pr-5.yaml" && cmp -s "$d/ai-draft.yaml" "$W/ci/generated/pr-5/ai-draft.yaml" && cmp -s "$d/tests/k8sosquery_test.yaml" "$W/ci/generated/pr-5/k8sosquery_test.yaml" || fail_if "spec, notes and tests must be kept unchanged in pr-5/draft/"
  draft 5 "" "echo x > ci/scripts/evil.sh"; run check 5; want_rc 1; [ ! -e "$d" ] || fail_if "files of a rejected draft must not be kept"; }
t "[page] the AI's files are kept for the review page, but never those of a rejected draft" "$RP '[page]'" t_keep

# ================================================================ the job (static)
# Situation: someone edits ci/jenkins/ai-draft-check.Jenkinsfile.
t_jenkinsfile() {
  local J=${RUN_JENKINSFILE:-$REPO/ci/jenkins/ai-draft-check.Jenkinsfile} main
  [ -f "$J" ] || { fail_if "ci/jenkins/ai-draft-check.Jenkinsfile missing"; return; }
  main=$(awk "/^    stage\\('Check drafts'\\)/{f=1} /^      post \\{/{f=0} f && !/^ *\\/\\//" "$J")   # the checking steps only
  local tool; tool=$(sed -n '/^String tool(/,/^}/p' "$J")
  grep -qF "cron('''TZ=Asia/Kolkata" "$J" && grep -qxF "H 18 * * 1-5''')" "$J" || fail_if "safety net: weekdays ~18:00 IST (TZ=Asia/Kolkata + H 18 * * 1-5)"
  grep -qE "pollSCM|cron\\('H/" "$J" && fail_if "no frequent timer (the watcher starts the checks)"
  grep -qF "disableConcurrentBuilds" "$J" && fail_if "several PRs must be able to wait for approval at the same time"
  grep -qxF "  agent none      // each stage takes a node only while it works, never while it waits" "$J" || fail_if "a waiting run must hold no executor (agent none)"
  grep -qF "if (!(pr ==~ /([1-9][0-9]{0,5})?/))" "$J" || fail_if "DRAFT_PR must be validated"
  grep -qF "if (!(sha ==~ /([0-9a-f]{40})?/))" "$J" || fail_if "DRAFT_SHA must be validated"
  grep -qF "if (sha && !pr) { error('DRAFT_SHA needs DRAFT_PR') }" "$J" || fail_if "DRAFT_SHA without DRAFT_PR must be refused"
  grep -qF 'withEnv(["DRAFT_PR=${pr}", "DRAFT_SHA=${sha}", "TOOL_IMAGE=${image}"])' "$J" || fail_if "validated values go into the environment"
  grep -qF -- " -e KUBECONFIG=/nonexistent -e DRAFT_PR -e DRAFT_SHA -e BUILD_URL" <<<"$tool" || fail_if "values by NAME, no kubeconfig"
  local mounts; mounts=$(grep -oE -- ' -v +[^ ]+' "$J" | sort -u | tr '\n' '|')
  [ "$mounts" = ' -v "$JENKINS_HOME/helm-watch-state":/state| -v "$WORKSPACE":/workspace| -v "$WORKSPACE":/workspace:ro|' ] || fail_if "only the workspace + the shared memory folder may be mounted, found: $(tr '\n' ' ' <<<"$mounts")"
  grep -qF 'then exec ci/scripts/ai-draft-check.sh check "$DRAFT_PR" $DRAFT_SHA; else exec ci/scripts/ai-draft-check.sh auto; fi' "$J" || fail_if "DRAFT_PR -> check <N> [sha], empty -> auto"
  grep -qF "sh 'git clean -ffdxq -e .cache/'" <<<"$main" || fail_if "clean workspace (an old approval.txt must never be used)"
  grep -qF "if (rc == 0) { currentBuild.result = 'SUCCESS' }" "$J" || fail_if "0 -> SUCCESS"
  grep -qF "else if (rc == 3) { unstable(" "$J" || fail_if "3 (GAPS / CONFLICT) -> UNSTABLE"
  grep -qF "else if (rc == 1) { currentBuild.result = 'FAILURE' }" "$J" || fail_if "1 (BROKEN / REJECTED) -> FAILURE"
  grep -A2 -F 'else {   // not error()' "$J" | grep -F "currentBuild.result = 'FAILURE'" > /dev/null || fail_if "any other exit -> FAILURE (never green)"
  local creds; creds=$(grep -oE "[a-zA-Z]*[cC]redential(s)?Id: *[^,)]+" "$J" | sort -u)
  [ "$creds" = "tokenCredentialId: 'slack-integration-token'" ] || fail_if "the only credential allowed is slack-integration-token (inside slackSend), found: $creds"
  grep -q withCredentials "$J" && fail_if "no credential may reach a shell of this job"
  grep -qE "sendSlack|slackSend" <<<"$main" && fail_if "Slack only in post / Approval, never while checking"
  grep -qF "if (params.SLACK_NOTIFY != false && fileExists('ci-results/ai-draft-check/slack.json') && !fileExists('ci-results/ai-draft-check/all-ask-approval'))" "$J" || fail_if "Slack only when a draft was checked (slack.json exists)"
  grep -qF "archiveArtifacts artifacts: 'ci-results/ai-draft-check/**'" "$J" || fail_if "results must be archived"
  # the page: after the check, before Slack, own try, its exit code never sets a colour; the approval message links it only when it exists
  local pg; pg=$(sed -n "/fileExists('ci-results\/ai-draft-check\/drafts.txt')/,/env.PAGES = pages/p" "$J")
  grep -qF "int prc = sh(returnStatus: true, script: tool('ci/scripts/draft-page.sh'))" <<<"$pg" && grep -qF "} catch (e) { echo" <<<"$pg" && ! grep -qE "unstable\(|error\(|currentBuild.result" <<<"$pg" || fail_if "page: own try, never changes the result"
  [ "$(grep -n "ci/scripts/draft-page.sh" "$J" | cut -d: -f1)" -lt "$(grep -n "sendSlack('ci-results/ai-draft-check/slack.json')" "$J" | cut -d: -f1)" ] 2>/dev/null || fail_if "page: before the Slack message (it adds the link)"
  grep -qF 'if (n && fileExists("ci-results/ai-draft-check/pr-${n}/review.html")) { pages += " ${n} " }' <<<"$pg" || fail_if "approval message: a link only when the page exists"
  grep -qF "env.BUILD_URL + 'artifact/ci-results/ai-draft-check/pr-' + n + '/review.html' : ''}\"]) {" "$J" && grep -qF -- "-e PAGE_URL" <<<"$tool" || fail_if "approval message: gets the page's link"
  grep -qiE 'git push|--force' "$J" && fail_if "the check job never pushes"
  [ "$(grep -c 'build job' "$J")" = 1 ] && sed -n "/f\[0\] == 'START'/,/RAN/p" "$J" | grep -F "build job: (params.TARGET_JOB ?: 'Helm-automation'), wait: false," > /dev/null || fail_if "exactly one job is started: Helm-automation, only on START (approved)"
  sed -n "/build job/,/still.add/p" "$J" | grep -F 'approved-tests.sh release ${n} ${f[2]} queued' > /dev/null || fail_if "a failed start must be given back (tried again)"
  grep -qF "int rounds = 3, minutes = 30" "$J" || fail_if "3 messages, 30 minutes apart"
  grep -qF "NOT_APPROVED_TIMEOUT" "$J" || fail_if "the title must say that nobody approved"
  sed -n '/^void askForApproval/,/^}/p' "$J" | grep -E 'unstable\(|error\(|FAILURE' > /dev/null && fail_if "nobody approving is not a fault: the colour must not change"
  grep -qF "when { expression { (env.ASK ?: '') != '' } }" "$J" || fail_if "approval only for READY / GAPS drafts"
  grep -qF "long end = currentBuild.duration + 120 * 60000L" "$J" || fail_if "wait at most 2 hours for the draft"
  grep -qF 'unstable("PR #${n}: the cloud agent pushed no draft within 2 hours")' "$J" || fail_if "no draft after 2 hours -> yellow"
  # step 5d (score + learn): only extra information – it may never change the colour, the approval or the test start
  local sc le; sc=$(grep -n "tool('ci/scripts/draft-learn.sh score')" "$J" | cut -d: -f1); le=$(grep -n "tool('ci/scripts/draft-learn.sh learn')" "$J" | cut -d: -f1)
  [ -n "$sc" ] && [ -n "$le" ] || fail_if "the job must run draft-learn.sh score and learn"
  grep -qF 'returnStatus: true' <<<"$(grep -F 'ci/scripts/draft-learn.sh score' "$J")" || fail_if "a failed score must not turn the build red"
  [ "$sc" -gt "$(grep -n "currentBuild.description = (currentBuild.description ?: '').replace(' running', '') + ': '" "$J" | cut -d: -f1)" ] \
    && [ "$sc" -lt "$(grep -n "archiveArtifacts artifacts: 'ci-results/ai-draft-check/\*\*'" "$J" | cut -d: -f1)" ] || fail_if "score: after the title is made, before the results are kept"
  [ "$le" -gt "$(grep -n "stage('Approval')" "$J" | cut -d: -f1)" ] || fail_if "learn comes after the approval"
  grep -qF "when { expression { env.DRAFT_WAIT != 'stop' } }" <<<"$(grep -A3 "stage('Learn')" "$J")" || fail_if "Learn: not in a run that stopped because another run has the draft"
  grep -qF "catchError(buildResult: 'SUCCESS', stageResult: 'UNSTABLE'" <<<"$(awk '/^void learn\(\)/,/^}/' "$J")" || fail_if "a problem while learning must never change the build's colour"
  grep -qF 'checkout(' <<<"$(awk '/^void learn\(\)/,/^}/' "$J")" || fail_if "Learn needs a fresh checkout (tests approved during the wait)"
  grep -qF 'git clean -ffdxq -e .cache/' <<<"$(awk '/^void learn\(\)/,/^}/' "$J")" || fail_if "Learn: nothing left over from the check may count as approved; .cache is kept"
  grep -qE 'unstable\(|currentBuild.result|error\(' <<<"$(awk '/^void learn\(\)/,/^}/' "$J")" && fail_if "Learn must not set a result"
  grep -qF -- '-e LEARN_DIR=/state' "$J" || fail_if "scores must be kept in the shared memory folder, not in the workspace"
  grep -qE '(^|[^a-zA-Z])retry *\(' "$J" && fail_if "no retry"
  # cluster tests: after the check, before its colour is set; always cleaned up; then the results are written again
  local cl; cl=$(sed -n '/^int clusterTests(/,/^}/p' "$J")
  [ "$(grep -n "fileExists('.cache/ai-draft-check/cluster/todo')) { rc = clusterTests(image) }" "$J" | cut -d: -f1)" -lt "$(grep -n "if (rc == 0) { currentBuild.result = 'SUCCESS' }" "$J" | cut -d: -f1)" ] 2>/dev/null || fail_if "the cluster tests' result must count for the colour"
  grep -qF "script: 'ci/scripts/ai-draft-cluster.sh'" <<<"$cl" && grep -qF "return sh(returnStatus: true, script: tool('ci/scripts/ai-draft-check.sh finish'))" <<<"$cl" || fail_if "clusterTests: run on the agent, then finish in the tool image"
  grep -qE '^ *withEnv\(\["RUN_ID=.*"KIND_PRELOAD=1"\]\)' <<<"$cl" || fail_if "clusterTests: images must be copied from the agent (Docker Hub limit)"
  grep -qF 'withEnv(["RUN_ID=d${env.BUILD_NUMBER}"' <<<"$cl" && sed -n '/finally/,$p' <<<"$cl" | grep -F 'name=^helm-sc-${RUN_ID}-' > /dev/null || fail_if "this run's clusters (own name, d<build>) must be removed after an abort"
}
t "[jenkinsfile] Helm-AI-draft-check: 18:00 IST safety net only, validated DRAFT_PR/DRAFT_SHA by name, no kubeconfig/extra mounts, 0/3/1/other -> green/yellow/red/red, 2 h draft wait without executor, 3 x 30 min approval, Helm-automation only on START" \
  "grep -n 'cron\|rc ==\|credentialsId\|-e \|DRAFT_' ci/jenkins/ai-draft-check.Jenkinsfile" t_jenkinsfile

echo
echo "AI draft check tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
