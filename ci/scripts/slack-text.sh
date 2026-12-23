#!/usr/bin/env bash
# =============================================================================
# slack-text.sh – prints the message text of a slack.json ({"text": "…"}) for the pipelines' sendSlack(): Jenkins' Slack
# plugin (slackSend, bot Jenkins-AI, credential slack-integration-token) sends plain text, our scripts write slack.json.
# No network, no credential: the token stays inside the Slack plugin and never reaches a shell.
#
# Usage (CI tool image, needs jq):  ci/scripts/slack-text.sh <slack.json>
# Exit: 0 the text is on stdout · 1 nothing to send (file missing, not JSON, no text) – the reason is on stderr
# =============================================================================
set -uo pipefail
F=${1:-}
no() { echo "slack-text.sh: $*" >&2; exit 1; }
[ $# = 1 ] && [ -n "$F" ] || no "usage: $0 <slack.json>"
[ -f "$F" ] || no "$F does not exist"
# one JSON object with a text that is more than white space
jq -es 'length == 1 and (.[0] | type == "object" and (.text | type == "string" and test("[^[:space:]]")))' "$F" > /dev/null 2>&1 \
  || no "$F has no message ({\"text\": \"…\"} expected)"
jq -r .text "$F"
