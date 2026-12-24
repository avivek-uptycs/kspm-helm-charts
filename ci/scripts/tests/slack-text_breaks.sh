#!/usr/bin/env bash
# =============================================================================
# Proves slack-text_test.sh can FAIL: breaks slack-text.sh / sendSlack() on purpose, one rule at a time, in a copy
# (the real files are never touched). Every break must be CAUGHT.
#
# Run (from the repo root, under a minute):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/slack-text_breaks.sh
# =============================================================================
# shellcheck disable=SC2016  # the break texts are literal script text, never expanded
set -uo pipefail
TESTS=ci/scripts/tests/slack-text_test.sh
[ -f "$TESTS" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d) || exit 2; trap 'rm -rf "${TMP:?}"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()
miss() { echo "$1"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$2"); }
# brk <what> <tests to run> <file: script | all | main (Jenkinsfile) | a pipeline name> <exact old text, once per file> <new text>
brk() {
  local what=$1 filter=$2 where=$3 old=$4 new=$5 c f src rest n files=()
  c=$(mktemp -d "$TMP/XXXXXX") || exit 2          # a fresh copy per break
  cp -r ci/jenkins "$c/jenkins"; cp Jenkinsfile "$c/Jenkinsfile"; cp ci/scripts/slack-text.sh "$c/"
  case $where in
    script) files=("$c/slack-text.sh") ;;
    all) for f in ai-draft-check pr-watch regression selftest add-to-suite; do files+=("$c/jenkins/$f.Jenkinsfile"); done; files+=("$c/Jenkinsfile") ;;
    main) files=("$c/Jenkinsfile") ;;
    *) files=("$c/jenkins/$where.Jenkinsfile") ;;
  esac
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  for f in "${files[@]}"; do
    src=$(<"$f"); rest=$src; n=0
    while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
    [ "$n" = 1 ] || { miss "ERROR   break text found $n times in ${f##*/} (must be exactly 1): $what" "$what (text found $n times)"; return; }
    printf '%s\n' "${src/"$old"/"$new"}" > "$f"
  done
  RUN_SCRIPT="$c/slack-text.sh" RUN_JENKINS="$c/jenkins" RUN_JENKINSFILE="$c/Jenkinsfile" timeout 120 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  grep -E '^(PASS|FAIL)  ' "$TMP/out" > /dev/null || { miss "ERROR   no test matches '$filter': $what" "$what (no test ran)"; return; }
  if [ "$rc" = 0 ]; then miss "MISSED  $what   (tests '$filter' all passed)" "$what"
  else echo "CAUGHT  $what   by: $(sed -n 's/^FAIL  //p' "$TMP/out" | sed -n 1p | cut -c1-90)"; CAUGHT=$((CAUGHT + 1)); fi
}

brk "text printed as JSON (quotes, \\n)"   "[text] lines"   script 'jq -r .text "$F"' 'jq .text "$F"'
brk "missing file not refused"            "file missing"   script '[ -f "$F" ] || no "$F does not exist"' ':'
brk "more than one file accepted"         "usage"          script '[ $# = 1 ] && ' ''
brk "empty message sent"                  "empty file"     script ' and test("[^[:space:]]")' ''
brk "number sent as message"              "empty file"     script 'type == "string" and test(' 'tostring | test('
brk "two objects accepted"                "empty file"     script 'length == 1 and ' ''
brk "problem reported as success"         "file missing"   script 'exit 1; }' 'exit 0; }'
brk "one pipeline posts elsewhere"        "same sendSlack" regression "channel: '#helm-automation-results'" "channel: '#general'"
brk "second, unguarded slackSend"         "same sendSlack" selftest "          sendSlack('ci-results/selftest/slack.json')" "          slackSend(message: 'x')"
brk "add-to-suite posts elsewhere"        "same sendSlack" add-to-suite "channel: '#helm-automation-results'" "channel: '#general'"
brk "main pipeline posts elsewhere"       "same sendSlack" main "channel: '#helm-automation-results'" "channel: '#general'"
brk "main: report never sent"             "Helm-automation sends" main " { sendSlack('ci-results/slack.json') }" " { echo 'x' }"
brk "main: sent although no message due"  "Helm-automation sends" main " && fileExists('ci-results/slack.json')) { sendSlack" ") { sendSlack"
brk "main: report sent twice"             "Helm-automation sends" main "{ sendSlack('ci-results/slack.json') }" "{ sendSlack('ci-results/slack.json') }
  sendSlack('ci-results/slack.json')"
brk "main: old webhook back"              "old webhook"    main "// sendSlack(slack.json):" "// helm-slack-webhook sendSlack(slack.json):"
brk "wrong channel"                       "sendSlack():"   all "channel: '#helm-automation-results'" "channel: '#general'"
brk "wrong credential"                    "sendSlack():"   all "tokenCredentialId: 'slack-integration-token'" "tokenCredentialId: 'helm-slack-webhook'"
brk "refused message counts as sent"      "sendSlack():"   all ", failOnError: true)" ")"
brk "failure returned as sent"            "sendSlack():"   all "bot Jenkins-AI in #helm-automation-results\"
    return false" "bot Jenkins-AI in #helm-automation-results\"
    return true"
brk "SLACK_NOTIFY ignored"                "sendSlack():"   all "if (params.SLACK_NOTIFY == false) {" "if (false) {"
brk "no time limit"                       "sendSlack():"   all "    timeout(time: 2, unit: 'MINUTES') {
      String text" "    script {
      String text"
brk "Slack problem fails the build"       "sendSlack():"   all '    echo "Slack: NOT sent' '    error("x"); echo "Slack: NOT sent'
brk "workspace writable"                  "sendSlack():"   all '"$WORKSPACE":/workspace:ro -w /workspace "$SLACK_IMAGE"' '"$WORKSPACE":/workspace -w /workspace "$SLACK_IMAGE"'
brk "network open"                        "sendSlack():"   all '--network=none -u "$(id -u):$(id -g)" -v "$WORKSPACE":/workspace:ro -w /workspace "$SLACK_IMAGE"' '-u "$(id -u):$(id -g)" -v "$WORKSPACE":/workspace:ro -w /workspace "$SLACK_IMAGE"'
brk "old webhook back"                    "old webhook"    pr-watch "// sendSlack(slack.json):" "// helm-slack-webhook sendSlack(slack.json):"

echo
echo "Slack text breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
