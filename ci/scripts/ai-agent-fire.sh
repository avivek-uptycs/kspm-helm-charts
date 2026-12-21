#!/usr/bin/env bash
# =============================================================================
# ai-agent-fire.sh – piece 7 (ci/ai/README.md): Helm-PR-watch starts the Claude cloud agent ("Helm AI test drafts")
# only when a PR really needs an AI draft – the task has NO schedule. Uses the task's API trigger (research preview,
# https://code.claude.com/docs/en/routines): POST <AGENT_FIRE_URL> with the task's own token (claude.ai -> the task ->
# Edit -> API -> Generate token; works for that one task only). Runs on the claude.ai subscription, no API key.
#
#   plan                which PRs need the agent? Runs the agent's OWN planner (ci/scripts/ai-draft-plan.sh, MAX_DRAFTS=9:
#                       open PR into main, changes charts, no spec / tests on helm-automation, no draft branch on the
#                       fork) – so Jenkins and the agent can never disagree. For each DRAFT line:
#                         FIRE    pr/<N> <sha>              not started for this commit yet (at most MAX_FIRES lines)
#                         LATER   pr/<N> <sha>              also needs it, waits for the next run (MAX_FIRES reached)
#                         WAITING pr/<N> <sha> <min> <when> started <min> minutes ago, no draft branch yet (< STUCK_MIN)
#                         STUCK   pr/<N> <sha> <min> <when> started <min> minutes ago and still no draft (>= STUCK_MIN):
#                                                           a person looks at the task's run in claude.ai
#                       REFIRE=<N>: that PR counts as not started (QA asks for a new try after STUCK).
#   fire <N> <sha>      start the task for PR <N>: the request text names the PR (and nothing from the PR itself), so
#                       the agent drafts that PR. Remembered in $FIRED ONLY after the API accepted it (2xx).
#                       The reason of any failure, in plain words with the next step, goes to $FIRE_RESULT.
#
# Token: env CLAUDE_FIRE_TOKEN – handed to curl on stdin (--config -), never in a command line, never printed.
# AGENT_FIRE_URL must be exactly https://api.anthropic.com/v1/claude_code/routines/<id>/fire (else the token is not sent).
# Env: AGENT_FIRE_BETA (default experimental-cc-routine-2026-04-01) · FIRED (default .cache/pr-watch/ai-fired.txt:
# "<N> <sha> <epoch> <UTC time> <session url or ->") · FIRE_RESULT (default .cache/pr-watch/ai-fire-result.txt) ·
# MAX_FIRES (1-9, default 3) · STUCK_MIN (default 120) · PLAN (the planner; tests use a stand-in) · CURL (tests) ·
# NOW_EPOCH (tests) · FORK_URL / BASE_REF (passed to the planner).
# Exit: plan 0 ok / 2 the planner could not read the queue (nothing started) · fire 0 started / 1 not started (reason in
# $FIRE_RESULT; tried again next run) / 2 usage or setup error (no token, bad URL).
# =============================================================================
set -uo pipefail
REPO=$(pwd)
die() { echo "ERROR: $*" >&2; [ -n "${FIRE_RESULT:-}" ] && echo "$*" > "$FIRE_RESULT" 2>/dev/null; exit 2; }
abs() { case $1 in /*) echo "$1" ;; *) echo "$REPO/$1" ;; esac; }

FIRED=$(abs "${FIRED:-.cache/pr-watch/ai-fired.txt}")
FIRE_RESULT=$(abs "${FIRE_RESULT:-.cache/pr-watch/ai-fire-result.txt}")
MAX_FIRES=${MAX_FIRES:-3}
STUCK_MIN=${STUCK_MIN:-120}
PLAN=${PLAN:-ci/scripts/ai-draft-plan.sh}
CURL=${CURL:-curl}
BETA=${AGENT_FIRE_BETA:-experimental-cc-routine-2026-04-01}
URL_RE='^https://api\.anthropic\.com/v1/claude_code/routines/[A-Za-z0-9_-]+/fire$'

usage() { sed -n '8,9p;17,17p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
now() { echo "${NOW_EPOCH:-$(date +%s)}"; }

plan() {
  local out rc n sha line fired=0 ep when age
  [[ "$MAX_FIRES" =~ ^[1-9]$ ]] || die "MAX_FIRES must be 1-9, got '$MAX_FIRES'"
  [[ "$STUCK_MIN" =~ ^[1-9][0-9]*$ ]] || die "STUCK_MIN must be whole minutes, got '$STUCK_MIN'"
  [ -z "${REFIRE:-}" ] || [[ "$REFIRE" =~ ^[1-9][0-9]{0,5}$ ]] || die "REFIRE must be a PR number, got '$REFIRE'"
  out=$(MAX_DRAFTS=9 "$PLAN" 2>&1); rc=$?
  if [ "$rc" != 0 ]; then
    echo "# the planner could not read the AI queue / draft branches (exit $rc) – no agent started:"; sed 's/^/#   /' <<<"$out" | head -5
    exit 2
  fi
  grep '^#' <<<"$out" | head -20
  while IFS= read -r line; do
    [[ "$line" =~ ^DRAFT\ pr/([1-9][0-9]{0,5})\ ([0-9a-f]{40})( |$) ]] || continue
    n=${BASH_REMATCH[1]}; sha=${BASH_REMATCH[2]}
    ep=$(awk -v n="$n" -v s="$sha" '$1 == n && $2 == s { print $3; exit }' "$FIRED" 2>/dev/null)
    if [ -n "$ep" ] && [ "${REFIRE:-}" != "$n" ] && [[ "$ep" =~ ^[0-9]+$ ]]; then
      age=$(( ($(now) - ep) / 60 )); when=$(awk -v n="$n" -v s="$sha" '$1 == n && $2 == s { print $4; exit }' "$FIRED")
      if [ "$age" -ge "$STUCK_MIN" ]; then echo "STUCK   pr/$n $sha $age $when"; else echo "WAITING pr/$n $sha $age $when"; fi
    elif [ "$fired" -lt "$MAX_FIRES" ]; then echo "FIRE    pr/$n $sha"; fired=$((fired + 1))
    else echo "LATER   pr/$n $sha"; fi
  done <<<"$out"
}

fire() {
  local n=$1 sha=$2 body code resp err rc url msg
  rm -f "$FIRE_RESULT"; mkdir -p "$(dirname "$FIRE_RESULT")" "$(dirname "$FIRED")" || die "cannot write $FIRE_RESULT"
  [ -n "${CLAUDE_FIRE_TOKEN:-}" ] || die "no token (CLAUDE_FIRE_TOKEN is empty) – the Jenkins credential claude-ai-drafts-fire-token is missing or empty"
  [[ "$CLAUDE_FIRE_TOKEN" =~ ^[A-Za-z0-9._~+/=-]+$ ]] || die "the token has characters a token cannot have (space, quote, line break?) – copy it again into claude-ai-drafts-fire-token"
  [[ "${AGENT_FIRE_URL:-}" =~ $URL_RE ]] || die "AGENT_FIRE_URL '${AGENT_FIRE_URL:-}' is not https://api.anthropic.com/v1/claude_code/routines/<id>/fire – the token was NOT sent"
  body=$(jq -cn --arg t "Helm-PR-watch: PR #$n needs an AI draft (head commit ${sha:0:7}). Draft ONLY PR #$n (ci/scripts/ai-draft-plan.sh with ONLY=$n)." '{text: $t}') \
    || die "jq could not build the request"
  resp=$(mktemp); err=$(mktemp)
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$CLAUDE_FIRE_TOKEN" |
         "$CURL" -sS -m 30 -o "$resp" -w '%{http_code}' -X POST "$AGENT_FIRE_URL" \
           -H "anthropic-beta: $BETA" -H "anthropic-version: 2023-06-01" -H 'content-type: application/json' \
           --data "$body" --config - 2>"$err"); rc=$?
  if [ "$rc" != 0 ]; then
    msg="could not reach api.anthropic.com (curl exit $rc: $(grep -m1 . "$err" | cut -c1-120)) – network problem; tried again next run"
  elif [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
    url=$(jq -r '[.. | strings | select(test("^https://claude\\.ai/"))] | first // "-"' "$resp" 2>/dev/null); url=${url:--}
    echo "$n $sha $(now) $(date -u -d "@$(now)" +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u +%Y-%m-%dT%H:%MZ) $url" >> "$FIRED" || { rm -f "$resp" "$err"; die "started, but could not remember it in $FIRED"; }
    echo "agent started for PR #$n (${sha:0:7}), session: $url" | tee "$FIRE_RESULT"
    rm -f "$resp" "$err"; return 0
  else
    local detail; detail=$(jq -r '.error.message // .message // empty' "$resp" 2>/dev/null | head -1 | cut -c1-120)
    case $code in
      401|403) msg="HTTP $code – the token was refused (wrong, expired or revoked): generate a new one in claude.ai (task 'Helm AI test drafts' -> Edit -> API) and update the Jenkins credential claude-ai-drafts-fire-token" ;;
      404) msg="HTTP 404 – no such task: the id in AGENT_FIRE_URL is wrong or the task was deleted (copy the fire URL again from claude.ai)" ;;
      429) msg="HTTP 429 – too many starts (limit 30 an hour per task); tried again next run" ;;
      400|422) msg="HTTP $code – the request was refused; the preview API may have changed (see https://code.claude.com/docs/en/routines)" ;;
      5[0-9][0-9]) msg="HTTP $code – Anthropic API error; tried again next run" ;;
      *) msg="HTTP ${code:-none} – unexpected answer; tried again next run" ;;
    esac
    [ -z "$detail" ] || msg+=" (API said: $detail)"
  fi
  echo "agent NOT started for PR #$n: $msg" | tee "$FIRE_RESULT"
  rm -f "$resp" "$err"; return 1
}

command -v jq > /dev/null || die "jq is needed (run in the CI tool image)"
case ${1:-} in
  plan) [ $# = 1 ] || usage; plan ;;
  fire) [ $# = 3 ] && [[ "$2" =~ ^[1-9][0-9]{0,5}$ ]] && [[ "$3" =~ ^[0-9a-f]{40}$ ]] || usage; fire "$2" "$3" ;;
  *) usage ;;
esac
