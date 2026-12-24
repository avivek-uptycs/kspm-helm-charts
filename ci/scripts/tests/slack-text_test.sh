#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/slack-text.sh (text of a slack.json) and for sendSlack(), the function every pipeline
# (Jenkinsfile and ci/jenkins/) uses to post it with Jenkins' Slack plugin: same function everywhere, right channel and credential, a
# refused message is noticed, a Slack problem never changes the build, no webhook left.
#
# Run (from the repo root, a few seconds):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/slack-text_test.sh          # all;  add a part of a test name to run only those
# RUN_SCRIPT = a copy of slack-text.sh, RUN_JENKINS = a copy of the folder ci/jenkins, RUN_JENKINSFILE = a copy of Jenkinsfile
# (slack-text_breaks.sh)
# =============================================================================
# shellcheck disable=SC2016  # the searched texts are literal Groovy, never expanded
set -uo pipefail
[ -f ci/scripts/slack-text.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=${RUN_SCRIPT:-ci/scripts/slack-text.sh}; JD=${RUN_JENKINS:-ci/jenkins}; JF=${RUN_JENKINSFILE:-Jenkinsfile}; FILTER=${1:-}
T=$(mktemp -d) || exit 2; trap 'rm -rf "${T:?}"' EXIT
PASS=0; FAILN=0; FAILED=(); ERR=""
fail_if() { ERR+="  - $1"$'\n'; }
t() {  # t <name> <repro> <function>
  [[ "$1" == *"$FILTER"* ]] || return 0
  ERR=""; rm -f "${T:?}/s.json"; "$3"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $1"
  else FAILN=$((FAILN + 1)); FAILED+=("$1"); printf 'FAIL  %s\n%s  Repro: %s\n' "$1" "$ERR" "$2"; fi
}
run() { "$SCRIPT" "$@" > "$T/out" 2> "$T/err"; RC=$?; }
refused() {  # refused <why, part of the reason>
  [ "$RC" = 1 ] || fail_if "exit must be 1, got $RC"
  [ ! -s "$T/out" ] || fail_if "nothing may be on stdout: $(<"$T/out")"
  grep -qF "$1" "$T/err" || fail_if "the reason must say '$1', got: $(<"$T/err")"
}
RP="ci/scripts/slack-text.sh <slack.json>"

t_text() {
  local want=$'*Bold* "quoted" & <https://j/1/|Open> – ünï\n```\nPASS  a\\b $HOME `x`\n```'
  jq -n --arg t "$want" '{text: $t}' > "$T/s.json"; run "$T/s.json"
  [ "$RC" = 0 ] || fail_if "exit must be 0, got $RC: $(<"$T/err")"
  [ "$(<"$T/out")" = "$want" ] || fail_if "text changed, got: $(<"$T/out")"
}
t "[text] lines, quotes, links, code block, backslash and \$ come out unchanged" "$RP" t_text
t_missing() { run "$T/none.json"; refused "does not exist"; }
t "[text][neg] file missing -> exit 1 with the reason" "$RP" t_missing
t_usage() { run; refused "usage"; run "$T/a" "$T/b"; refused "usage"; }
t "[text][neg] no file or two files -> usage, exit 1" "$RP" t_usage
t_bad() {
  local c
  for c in '' 'not json' '{}' '[]' '"x"' '{"text":""}' '{"text":" \n\t"}' '{"text":null}' '{"text":5}' '{"text":"a"} {"text":"b"}'; do
    printf '%s' "$c" > "$T/s.json"; run "$T/s.json"; refused "has no message"
  done
}
t "[text][neg] empty file, broken JSON, no / empty / non-text message, two objects -> exit 1, never an empty message" "$RP" t_bad

# ------------------------------------------------------------ sendSlack() ---
fn() { sed -n '/^boolean sendSlack(/,/^}/p' "$1"; }
USERS=("$JD/ai-draft-check.Jenkinsfile" "$JD/pr-watch.Jenkinsfile" "$JD/regression.Jenkinsfile" "$JD/selftest.Jenkinsfile" "$JD/add-to-suite.Jenkinsfile" "$JF")
t_same() {
  local n first; first=$(fn "${USERS[0]}")
  [ -n "$first" ] || fail_if "no sendSlack() in ${USERS[0]}"
  for n in "${USERS[@]}"; do
    [ "$(fn "$n")" = "$first" ] || fail_if "${n##*/}: sendSlack() differs from ${USERS[0]##*/}"
    [ "$(grep -c 'slackSend(' "$n")" = 1 ] || fail_if "${n##*/}: slackSend only inside sendSlack()"
  done
}
t "[pipelines] every pipeline that posts has the same sendSlack()" "grep -n -A24 '^boolean sendSlack' Jenkinsfile ci/jenkins/*.Jenkinsfile" t_same
t_fn() {
  local f; f=$(fn "$JD/ai-draft-check.Jenkinsfile")
  grep -qF "channel: '#helm-automation-results'," <<<"$f" || fail_if "channel must be #helm-automation-results"
  grep -qF "message: text, tokenCredentialId: 'slack-integration-token', failOnError: true)" <<<"$f" || fail_if "credential slack-integration-token + failOnError: true (else a refused message counts as sent)"
  grep -qF "if (params.SLACK_NOTIFY == false) {" <<<"$f" || fail_if "SLACK_NOTIFY off -> nothing is sent"
  grep -qF "timeout(time: 2, unit: 'MINUTES')" <<<"$f" || fail_if "a hanging Slack must not hold the build"
  grep -qF 'docker run --rm --network=none ' <<<"$f" && grep -qF -- '-v "$WORKSPACE":/workspace:ro ' <<<"$f" || fail_if "slack-text.sh: no network, workspace read-only"
  grep -qF '"$SLACK_IMAGE" ci/scripts/slack-text.sh "$SLACK_FILE"' <<<"$f" || fail_if "file + image go in through the environment"
  [ "$(sed -n '/} catch (e) {/,$p' <<<"$f" | grep -c 'return false')" = 1 ] || fail_if "a Slack problem -> false"
  [ "$(grep -n 'return true' <<<"$f" | cut -d: -f1)" -gt "$(grep -n 'slackSend(' <<<"$f" | cut -d: -f1)" ] || fail_if "true only after Slack took the message"
  grep -E "unstable\(|error\(|currentBuild.result *=|throw" <<<"$f" > /dev/null && fail_if "a Slack problem must never change the build result"
}
t "[pipelines] sendSlack(): channel, credential, refused message noticed, 2 min limit, never changes the result" "grep -n -A24 '^boolean sendSlack' ci/jenkins/ai-draft-check.Jenkinsfile" t_fn
t_main() {
  local b; b=$(sed -n '/^def buildReport()/,/^}/p' "$JF")
  grep -qF "if (params.SLACK_NOTIFY != false && fileExists('ci-results/slack.json')) { sendSlack('ci-results/slack.json') }" <<<"$b" \
    || fail_if "buildReport() must send ci-results/slack.json when it exists (no file = pr-report.sh decided: no message)"
  [ "$(grep -vE '^ *//' "$JF" | grep -c "sendSlack('")" = 1 ] || fail_if "Helm-automation must send exactly one message per build"
}
t "[pipelines] Helm-automation sends its build report once, only when there is one" "sed -n '/^def buildReport()/,/^}/p' Jenkinsfile" t_main
t_old() {
  local g; g=$(grep -nE "helm-slack-webhook|slack-send\.sh|SLACK_WEBHOOK" "$JF" "$JD"/*.Jenkinsfile)
  [ -z "$g" ] || fail_if "old webhook still used: $g"
}
t "[pipelines][neg] no pipeline uses the old webhook" "grep -n 'helm-slack-webhook' Jenkinsfile ci/jenkins/*" t_old

echo
echo "Slack text tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
