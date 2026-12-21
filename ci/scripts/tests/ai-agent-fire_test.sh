#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/ai-agent-fire.sh (piece 7: Helm-PR-watch starts the Claude cloud agent only when a PR needs a
# draft, through the task's API trigger). A stand-in planner prints the DRAFT lines the test sets (PLAN_OUT / PLAN_RC);
# a stand-in curl records its arguments (the token must NEVER be among them) and what came on stdin (where the token
# must be), and answers with the HTTP code / body / exit code the test sets (FAKE_CODE / FAKE_BODY / FAKE_RC).
#
# Run (repo root, in the CI tool image – needs jq; a few seconds):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace \
#     bparekhuptycs/kspm:helm-ci-tools-1.1 ci/scripts/tests/ai-agent-fire_test.sh ["part of a test name"]
# RUN_SCRIPT = a copy of ai-agent-fire.sh to test instead (ai-agent-fire_breaks.sh)
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/ai-agent-fire.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/ai-agent-fire.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-ai-agent-fire.sh}")
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
unset FIRED FIRE_RESULT MAX_FIRES STUCK_MIN PLAN CURL NOW_EPOCH REFIRE CLAUDE_FIRE_TOKEN AGENT_FIRE_URL AGENT_FIRE_BETA
S5=5555555555555555555555555555555555555555; S7=7777777777777777777777777777777777777777; S5B=5bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
TOKEN='sk-ant-fire-TESTtoken_123'
URL=https://api.anthropic.com/v1/claude_code/routines/trig_01ABCdef/fire
NOW=1766300000

cat > "$T/plan" <<'EOF'
#!/usr/bin/env bash
echo "planner MAX_DRAFTS=$MAX_DRAFTS" >> "$CALLS"
printf '%b' "${PLAN_OUT:-# nothing\n}"
exit "${PLAN_RC:-0}"
EOF
cat > "$T/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CALLS.curl-args"; cat > "$CALLS.curl-stdin"
out=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done
[ "${FAKE_RC:-0}" = 0 ] || { echo "curl: (6) Could not resolve host: api.anthropic.com" >&2; exit "$FAKE_RC"; }
printf '%s' "${FAKE_BODY:-{\}}" > "$out"; printf '%s' "${FAKE_CODE:-200}"
EOF
chmod +x "$T/plan" "$T/curl"

run() { OUT=$(cd "$R" && timeout -k 5 60 env "${E[@]}" "$SCRIPT" "$@" 2>&1); RC=$?; }
want_rc()   { [ "$RC" = "$1" ] || ERR+="  - exit code: expected $1, got $RC"$'\n'; }
want_text() { grep -qF -- "$1" <<<"$OUT" || ERR+="  - output should contain: $1"$'\n'; }
want_no()   { ! grep -qF -- "$1" <<<"$OUT" || ERR+="  - output must NOT contain: $1"$'\n'; }
want_line() { grep -qxE -- "$1" <<<"$OUT" || ERR+="  - output should have a line matching: $1"$'\n'; }
want_result() { grep -qF -- "$1" "$R/.cache/pr-watch/ai-fire-result.txt" 2>/dev/null || ERR+="  - ai-fire-result.txt should contain: $1 (has: $(cat "$R/.cache/pr-watch/ai-fire-result.txt" 2>/dev/null))"$'\n'; }
fired() { cat "$R/.cache/pr-watch/ai-fired.txt" 2>/dev/null; }
want_nofire_state() { [ -z "$(fired)" ] || ERR+="  - nothing may be remembered as started, ai-fired.txt has: $(fired)"$'\n'; }
want_nocurl() { [ ! -e "$CALLS.curl-args" ] || ERR+="  - curl must NOT be called (the token must not be sent)"$'\n'; }
fail_if() { ERR+="  - $1"$'\n'; }
state() { mkdir -p "$R/.cache/pr-watch"; printf '%s\n' "$@" > "$R/.cache/pr-watch/ai-fired.txt"; }

t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; R=$T/r; rm -rf "$R" "$T/calls"*; mkdir -p "$R"; CALLS=$T/calls
  E=(CALLS="$CALLS" PLAN="$T/plan" CURL="$T/curl" NOW_EPOCH="$NOW")
  "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
       echo "  Output:"; sed 's/^/    | /' <<<"$OUT" | head -30; fi
}
RP="ci/scripts/tests/ai-agent-fire_test.sh"

# ================================================================ plan: who needs the agent?
t_none() { E+=(PLAN_OUT='# 0 PR(s) to draft now\n'); run plan; want_rc 0; want_text "# 0 PR(s) to draft now"; want_no "FIRE"; grep -q 'MAX_DRAFTS=9' "$CALLS" || fail_if "the planner must be asked for every PR (MAX_DRAFTS=9)"; }
t "[plan] nothing needs a draft -> no FIRE line, exit 0, planner asked with MAX_DRAFTS=9" "$RP '[plan] nothing'" t_none

t_new() { E+=(PLAN_OUT="DRAFT pr/5 $S5 Add sidecar\n"); run plan; want_rc 0; want_line "FIRE    pr/5 $S5"; }
t "[plan] PR #5 needs a draft, never started -> FIRE pr/5 <sha>" "$RP 'never started'" t_new

t_wait() { state "5 $S5 $((NOW - 1800)) 2026-12-21T09:05Z https://claude.ai/code/s1"; E+=(PLAN_OUT="DRAFT pr/5 $S5 t\n"); run plan; want_line "WAITING pr/5 $S5 30 2026-12-21T09:05Z"; want_no "FIRE"; }
t "[plan][grace] started 30 min ago, no draft branch yet -> WAITING (a note, not yellow), not started again" "$RP '30 min'" t_wait

t_119() { state "5 $S5 $((NOW - 119*60)) x -"; E+=(PLAN_OUT="DRAFT pr/5 $S5 t\n"); run plan; want_line "WAITING pr/5 $S5 119 x"; }
t "[plan][grace] 119 min -> still WAITING" "$RP '119 min'" t_119

t_120() { state "5 $S5 $((NOW - 120*60)) x -"; E+=(PLAN_OUT="DRAFT pr/5 $S5 t\n"); run plan; want_line "STUCK   pr/5 $S5 120 x"; want_no "FIRE"; }
t "[plan][grace] 120 min (STUCK_MIN) -> STUCK (yellow: a person looks), still not started again" "$RP '120 min'" t_120

t_stuckmin() { state "5 $S5 $((NOW - 600)) x -"; E+=(STUCK_MIN=5 PLAN_OUT="DRAFT pr/5 $S5 t\n"); run plan; want_line "STUCK   pr/5 $S5 10 x"; }
t "[plan][grace] STUCK_MIN=5, started 10 min ago -> STUCK" "$RP 'STUCK_MIN=5'" t_stuckmin

t_moved() { state "5 $S5 $((NOW - 60)) x -"; E+=(PLAN_OUT="DRAFT pr/5 $S5B t\n"); run plan; want_line "FIRE    pr/5 $S5B"; }
t "[plan] started for an OLDER commit of PR #5, the PR moved on (no draft yet) -> FIRE for the new commit" "$RP 'OLDER commit'" t_moved

t_refire() { state "5 $S5 $((NOW - 9000)) x -"; E+=(REFIRE=5 PLAN_OUT="DRAFT pr/5 $S5 t\n"); run plan; want_line "FIRE    pr/5 $S5"; }
t "[plan] REFIRE=5 after STUCK -> FIRE again (QA asks for a new try)" "$RP 'REFIRE=5'" t_refire

t_stuck_noblock() { state "5 $S5 $((NOW - 9000)) x -"; E+=(PLAN_OUT="DRAFT pr/5 $S5 t\nDRAFT pr/7 $S7 t\n"); run plan; want_line "STUCK   pr/5 $S5 150 x"; want_line "FIRE    pr/7 $S7"; }
t "[plan][fix 1] stuck PR #5 + new PR #7 -> PR #7 is started anyway (a stuck PR never blocks a newer one)" "$RP 'never blocks'" t_stuck_noblock

t_max() { E+=(MAX_FIRES=1 PLAN_OUT="DRAFT pr/5 $S5 t\nDRAFT pr/7 $S7 t\n"); run plan; want_line "FIRE    pr/5 $S5"; want_line "LATER   pr/7 $S7"; }
t "[plan] MAX_FIRES=1, two PRs -> FIRE the first, LATER the second" "$RP 'MAX_FIRES=1'" t_max

t_planerr() { E+=(PLAN_RC=2 PLAN_OUT='ERROR: could not read the AI queue\n'); run plan; want_rc 2; want_text "the planner could not read the AI queue / draft branches (exit 2) – no agent started"; want_text "ERROR: could not read the AI queue"; want_no "FIRE"; }
t "[plan] planner exit 2 (queue unreadable) -> exit 2, no FIRE, reason shown (never 'nothing to do')" "$RP 'planner exit 2'" t_planerr

t_garbage() { E+=(PLAN_OUT="DRAFT pr/5 abc t\nDRAFT pr/x $S5 t\nDRAFT pr/0 $S5 t\nXDRAFT pr/7 $S7\n"); run plan; want_rc 0; want_no "FIRE"; }
t "[plan] malformed DRAFT lines (bad sha / number / prefix) -> ignored, never fired" "$RP 'malformed'" t_garbage

t_badstate() { state "5 $S5 notanumber x -"; E+=(PLAN_OUT="DRAFT pr/5 $S5 t\n"); run plan; want_line "FIRE    pr/5 $S5"; }
t "[plan] broken line in ai-fired.txt (time not a number) -> treated as not started (FIRE), never crashes" "$RP 'broken line'" t_badstate

t_plan_usage() {
  E+=(MAX_FIRES=0); run plan; want_rc 2; E=("${E[@]/MAX_FIRES=0/MAX_FIRES=x}"); run plan; want_rc 2
  E=("${E[@]/MAX_FIRES=x/STUCK_MIN=0}"); run plan; want_rc 2
  E=("${E[@]/STUCK_MIN=0/REFIRE=5;x}"); run plan; want_rc 2
  E=("${E[@]/REFIRE=5;x/X=1}"); run plan extra; want_rc 2
}
t "[plan][usage] MAX_FIRES 0/x, STUCK_MIN 0, REFIRE '5;x', extra argument -> exit 2" "$RP '[plan][usage]'" t_plan_usage

# ================================================================ fire: start the task
t_fire_ok() {
  E+=(CLAUDE_FIRE_TOKEN="$TOKEN" AGENT_FIRE_URL="$URL" FAKE_BODY='{"type":"routine_fire","claude_code_session_url":"https://claude.ai/code/session_01XYZ"}')
  run fire 5 "$S5"; want_rc 0; want_text "agent started for PR #5 (5555555), session: https://claude.ai/code/session_01XYZ"
  grep -qxE "5 $S5 $NOW [0-9T:-]+Z https://claude.ai/code/session_01XYZ" <<<"$(fired)" || fail_if "ai-fired.txt must get '5 <sha> <epoch> <time> <session url>', has: $(fired)"
  want_result "agent started for PR #5"
  grep -qF -- "$TOKEN" "$CALLS.curl-args" && fail_if "the TOKEN must never be in curl's arguments (visible in ps / logs)"
  grep -qxF "header = \"Authorization: Bearer $TOKEN\"" "$CALLS.curl-stdin" || fail_if "the token must reach curl on stdin (--config -)"
  grep -qxF -- "$URL" "$CALLS.curl-args" || fail_if "must POST to AGENT_FIRE_URL"
  grep -qxF -- "anthropic-beta: experimental-cc-routine-2026-04-01" "$CALLS.curl-args" || fail_if "the beta header must be sent"
  local body; body=$(awk 'p{print; exit} $0=="--data"{p=1}' "$CALLS.curl-args")
  [ "$(jq -r .text <<<"$body" 2>/dev/null)" = "Helm-PR-watch: PR #5 needs an AI draft (head commit 5555555). Draft ONLY PR #5 (ci/scripts/ai-draft-plan.sh with ONLY=5)." ] \
    || fail_if "request text must name only the PR number + short commit (no PR content): $body"
  grep -qF -- "$TOKEN" <<<"$OUT" && fail_if "the token must never be printed"
}
t "[fire] API says 200 -> exit 0, remembered with session url; token only on curl's stdin; text names ONLY the PR (no PR content)" "$RP '[fire] API says 200'" t_fire_ok

t_fire_nourl() { E+=(CLAUDE_FIRE_TOKEN="$TOKEN" AGENT_FIRE_URL="$URL" FAKE_CODE=201 FAKE_BODY='{"ok":true}'); run fire 5 "$S5"; want_rc 0; grep -qE "^5 $S5 $NOW .* -$" <<<"$(fired)" || fail_if "no session url -> '-' recorded, has: $(fired)"; }
t "[fire] 201 without a session url -> started, '-' recorded" "$RP '201 without'" t_fire_nourl

t_fire_twice() { E+=(CLAUDE_FIRE_TOKEN="$TOKEN" AGENT_FIRE_URL="$URL"); run fire 5 "$S5"; run fire 7 "$S7"; [ "$(fired | wc -l)" = 2 ] || fail_if "two starts -> two lines, has: $(fired)"; }
t "[fire] two PRs started -> both remembered (appended)" "$RP 'both remembered'" t_fire_twice

fire_fail() {  # fire_fail <code> <expected text> [body]
  E+=(CLAUDE_FIRE_TOKEN="$TOKEN" AGENT_FIRE_URL="$URL" FAKE_CODE="$1" FAKE_BODY="${3:-{\}}")
  run fire 5 "$S5"; want_rc 1; want_nofire_state; want_text "agent NOT started for PR #5: $2"; want_result "agent NOT started for PR #5: $2"
}
t_401() { fire_fail 401 "HTTP 401 – the token was refused (wrong, expired or revoked): generate a new one in claude.ai"; }
t "[fire][fail] 401 -> exit 1, NOT remembered (retried next run), plain reason: generate a new token, update the credential" "$RP '401'" t_401
t_403() { fire_fail 403 "HTTP 403 – the token was refused"; }
t "[fire][fail] 403 -> same as 401" "$RP '403'" t_403
t_404() { fire_fail 404 "HTTP 404 – no such task: the id in AGENT_FIRE_URL is wrong"; }
t "[fire][fail] 404 -> wrong task id / task deleted" "$RP '404'" t_404
t_429() { fire_fail 429 "HTTP 429 – too many starts (limit 30 an hour per task); tried again next run"; }
t "[fire][fail] 429 -> rate limit, retried" "$RP '429'" t_429
t_400() { fire_fail 400 "HTTP 400 – the request was refused; the preview API may have changed" '{"error":{"message":"unknown beta header"}}'; want_text "(API said: unknown beta header)"; }
t "[fire][fail] 400 with an API message -> 'preview API may have changed' + the API's message" "$RP '400'" t_400
t_500() { fire_fail 503 "HTTP 503 – Anthropic API error; tried again next run"; }
t "[fire][fail] 503 -> API error, retried" "$RP '503'" t_500
t_302() { fire_fail 302 "HTTP 302 – unexpected answer"; }
t "[fire][fail] 302 (not 2xx) -> never counted as started" "$RP '302'" t_302
t_net() { E+=(CLAUDE_FIRE_TOKEN="$TOKEN" AGENT_FIRE_URL="$URL" FAKE_RC=6); run fire 5 "$S5"; want_rc 1; want_nofire_state; want_text "could not reach api.anthropic.com (curl exit 6: curl: (6) Could not resolve host"; }
t "[fire][fail] network down (curl exit 6) -> exit 1, not remembered, reason names it" "$RP 'network down'" t_net

t_notoken() { E+=(AGENT_FIRE_URL="$URL"); run fire 5 "$S5"; want_rc 2; want_nocurl; want_nofire_state; want_result "claude-ai-drafts-fire-token is missing or empty"; }
t "[fire][setup] no token -> exit 2, curl not called, reason names the Jenkins credential" "$RP 'no token'" t_notoken

t_badtoken() { E+=(CLAUDE_FIRE_TOKEN='abc def' AGENT_FIRE_URL="$URL"); run fire 5 "$S5"; want_rc 2; want_nocurl; want_text "characters a token cannot have"
  E=("${E[@]/CLAUDE_FIRE_TOKEN=abc def/CLAUDE_FIRE_TOKEN=abc\"x}"); run fire 5 "$S5"; want_rc 2; want_nocurl; }
t "[fire][setup] token with a space or quote (bad copy) -> exit 2, never sent (could break the curl config)" "$RP 'space or quote'" t_badtoken

t_badurl() {
  local u
  for u in https://evil.example/v1/claude_code/routines/x/fire http://api.anthropic.com/v1/claude_code/routines/x/fire \
           https://api.anthropic.com.evil.example/v1/claude_code/routines/x/fire https://api-anthropic-com/v1/claude_code/routines/x/fire \
           https://api.anthropic.com/v1/claude_code/routines/x/fire/../../other \
           "https://api.anthropic.com/v1/claude_code/routines/x/fire?u=1" ""; do
    E=(CALLS="$CALLS" PLAN="$T/plan" CURL="$T/curl" NOW_EPOCH="$NOW" CLAUDE_FIRE_TOKEN="$TOKEN" AGENT_FIRE_URL="$u")
    run fire 5 "$S5"; want_rc 2; want_nocurl; want_text "the token was NOT sent"
  done
}
t "[fire][setup] AGENT_FIRE_URL not exactly https://api.anthropic.com/v1/claude_code/routines/<id>/fire (other host, http, look-alike, path, query, empty) -> exit 2, token NOT sent" "$RP 'not exactly'" t_badurl

t_fire_usage() { E+=(CLAUDE_FIRE_TOKEN="$TOKEN" AGENT_FIRE_URL="$URL"); run fire 5 abc; want_rc 2; run fire x "$S5"; want_rc 2; run fire 5; want_rc 2; run; want_rc 2; want_nocurl; }
t "[fire][usage] bad PR number / sha / missing args -> exit 2, curl not called" "$RP '[fire][usage]'" t_fire_usage

echo
echo "AI agent fire tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
