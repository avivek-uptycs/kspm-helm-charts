#!/usr/bin/env bash
# =============================================================================
# Proves the ai-agent-fire tests can FAIL: breaks ci/scripts/ai-agent-fire.sh (the watcher job part is
# checked in pr-watch_breaks.sh) on purpose, one break at a time, in a copy – the real files are never touched –
# and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, in the CI tool image, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/ai-agent-fire_breaks.sh ["part of a break name"]
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/ai-agent-fire.sh; TESTS=ci/scripts/tests/ai-agent-fire_test.sh; VAR=RUN_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
ONLY=${1:-}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
brk() {
  [ -n "$ONLY" ] && [[ "$1" != *"$ONLY"* ]] && return
  # shellcheck disable=SC2155  # basename cannot fail
  local what=$1 filter=$2 copy="$TMP/$(basename "$SCRIPT")"
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"
  chmod +x "$copy"
  env "$VAR=$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 300 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- plan: who gets the agent
brk "planner asked for one PR only"        "[plan] nothing"     'out=$(MAX_DRAFTS=9 "$PLAN" 2>&1); rc=$?' 'out=$("$PLAN" 2>&1); rc=$?'
brk "planner error read as 'nothing'"       "planner exit 2"     '  if [ "$rc" != 0 ]; then
    echo "# the planner could not read' '  if false; then
    echo "# the planner could not read'
brk "started PRs started again"            "30 min"             '    if [ -n "$ep" ] && [ "${REFIRE:-}" != "$n" ] && [[ "$ep" =~ ^[0-9]+$ ]]; then' '    if false; then'
brk "REFIRE ignored"                       "REFIRE=5"           ' && [ "${REFIRE:-}" != "$n" ]' ''
brk "no grace period (yellow at once)"     "30 min"             '      if [ "$age" -ge "$STUCK_MIN" ]; then' '      if true; then'
brk "never STUCK (no yellow)"              "120 min"            '      if [ "$age" -ge "$STUCK_MIN" ]; then' '      if false; then'
brk "grace off by one (> instead of >=)"   "120 min"            '"$age" -ge "$STUCK_MIN"' '"$age" -gt "$STUCK_MIN"'
brk "older commit counts as started"       "OLDER commit"       '$1 == n && $2 == s { print $3; exit }' '$1 == n { print $3; exit }'
brk "MAX_FIRES ignored"                    "MAX_FIRES=1"        '    elif [ "$fired" -lt "$MAX_FIRES" ]; then' '    elif true; then'
brk "malformed DRAFT lines fired"          "malformed"          '[[ "$line" =~ ^DRAFT\ pr/([1-9][0-9]{0,5})\ ([0-9a-f]{40})( |$) ]] || continue' '[[ "$line" =~ ^.*DRAFT\ pr/([^ ]+)\ ([^ ]+) ]] || continue'
brk "REFIRE not validated"                 "[plan][usage]"      '[ -z "${REFIRE:-}" ] || [[ "$REFIRE" =~ ^[1-9][0-9]{0,5}$ ]] || die' 'true || die'
# ---- fire: token, URL, memory, reasons
brk "token in curl's arguments"            "API says 200"       '"$CURL" -sS -m 30 -o "$resp"' '"$CURL" -H "Authorization: Bearer $CLAUDE_FIRE_TOKEN" -sS -m 30 -o "$resp"'
brk "token not given to curl"              "API says 200"       "printf 'header = \"Authorization: Bearer %s\"\\n' \"\$CLAUDE_FIRE_TOKEN\" |" "printf '' |"
brk "URL not checked (token sent anywhere)" "not exactly"       '[[ "${AGENT_FIRE_URL:-}" =~ $URL_RE ]] || die' 'true || die'
brk "URL check without end anchor"         "not exactly"        "URL_RE='^https://api\\.anthropic\\.com/v1/claude_code/routines/[A-Za-z0-9_-]+/fire\$'" "URL_RE='^https://api\\.anthropic\\.com/v1/claude_code/routines/'"
brk "URL check without host dot escape"    "not exactly"        "URL_RE='^https://api\\.anthropic\\.com/" "URL_RE='^https://api.anthropic.com/"
brk "empty token sent"                     "no token"           '[ -n "${CLAUDE_FIRE_TOKEN:-}" ] || die' 'true || die'
brk "token characters not checked"         "space or quote"     '[[ "$CLAUDE_FIRE_TOKEN" =~ ^[A-Za-z0-9._~+/=-]+$ ]] || die' 'true || die'
brk "non-2xx counted as started"           "401"                '  elif [[ "$code" =~ ^2[0-9][0-9]$ ]]; then' '  elif true; then'
brk "302 counted as started"               "302"                '  elif [[ "$code" =~ ^2[0-9][0-9]$ ]]; then' '  elif [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then'
brk "network error counted as started"     "network down"       '  if [ "$rc" != 0 ]; then
    msg="could not reach' '  if false; then
    msg="could not reach'
brk "start not remembered"                 "API says 200"       '    echo "$n $sha $(now) ' '    echo "x $sha $(now) '
brk "failure exits 0"                      "401"                '  echo "agent NOT started for PR #$n: $msg" | tee "$FIRE_RESULT"
  rm -f "$resp" "$err"; return 1' '  echo "agent NOT started for PR #$n: $msg" | tee "$FIRE_RESULT"
  rm -f "$resp" "$err"; return 0'
brk "no plain reason for 401"              "401"                'msg="HTTP $code – the token was refused (wrong, expired or revoked): generate a new one' 'msg="HTTP $code – error'
brk "no plain reason for 404"              "404"                'msg="HTTP 404 – no such task' 'msg="HTTP 404 – error'
brk "API message dropped"                  "400"                '    [ -z "$detail" ] || msg+=" (API said: $detail)"' '    :'
brk "request text carries no PR number"    "API says 200"       'Draft ONLY PR #$n (ci/scripts/ai-draft-plan.sh with ONLY=$n).' 'Draft a PR.'
brk "session url not kept"                 "API says 200"       "url=\$(jq -r '[.. | strings | select(test(\"^https://claude\\\\.ai/\"))] | first // \"-\"' \"\$resp\" 2>/dev/null); url=\${url:--}" 'url=-'
brk "bad sha accepted"                     "[fire][usage]"      '[[ "$3" =~ ^[0-9a-f]{40}$ ]] || usage; fire' 'true || usage; fire'

echo
echo "AI agent fire breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
