#!/usr/bin/env bash
# =============================================================================
# slack-send.sh – plan piece 8: post the Slack message ci/scripts/pr-report.sh wrote. The ONLY step that sees the
# webhook (Jenkins credential helm-slack-webhook -> env SLACK_WEBHOOK); it runs after every step that touches PR code.
#
# NOT USED any more (2026-12-24): every pipeline posts with sendSlack() = Jenkins' Slack plugin. Kept until the first real
# Helm-automation message arrived, then it is removed together with its tests in tests/pr-report_*.sh.
#
# Never changes the build result: every problem is a WARNING and the exit code is always 0.
# The webhook URL is never printed: it reaches curl on stdin (curl -K -), not on the command line.
#
# Usage (agent, needs curl):  SLACK_WEBHOOK=https://hooks.slack.com/... ci/scripts/slack-send.sh <slack.json>
#   no file       -> nothing to send (pr-report.sh decided no message is due)
#   no webhook    -> skipped (not configured yet)
# Environment: SLACK_TIMEOUT (20) seconds · CURL (curl; tests use a stand-in)
# =============================================================================
set -uo pipefail
F=${1:-}; CURL=${CURL:-curl}; TO=${SLACK_TIMEOUT:-20}
say() { echo "Slack: $*"; }
[ -n "$F" ] || { say "WARNING – usage: $0 <slack.json>; nothing sent"; exit 0; }
[ -f "$F" ] || { say "no message due ($F not written) – nothing sent"; exit 0; }
[ -s "$F" ] || { say "WARNING – $F is empty; nothing sent"; exit 0; }
W=${SLACK_WEBHOOK:-}
[ -n "$W" ] || { say "no webhook configured (Jenkins credential helm-slack-webhook) – skipped"; exit 0; }
case $W in
  https://*) ;;
  *) say "WARNING – the webhook is not an https:// URL; nothing sent"; exit 0 ;;
esac
case $W in *'"'*|*$'\n'*|*'\'*) say "WARNING – the webhook contains characters a URL cannot have; nothing sent"; exit 0 ;; esac
command -v "$CURL" >/dev/null 2>&1 || { say "WARNING – $CURL not found; nothing sent"; exit 0; }
code=$(printf 'url = "%s"\n' "$W" | "$CURL" -sS -o /dev/null -w '%{http_code}' --max-time "$TO" -K - \
         -H 'Content-Type: application/json' --data-binary "@$F" 2>&1) ; rc=$?
code=${code//"$W"/<webhook>}   # never print the URL, even inside a curl error
if [ "$rc" = 0 ] && [ "$code" = 200 ]; then say "sent"
else say "WARNING – not sent (curl exit $rc, HTTP $(printf '%s' "$code" | tr -d '\n' | cut -c1-200)); the build result is not changed"; fi
exit 0
