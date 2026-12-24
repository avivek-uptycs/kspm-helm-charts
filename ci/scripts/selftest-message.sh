#!/usr/bin/env bash
# =============================================================================
# selftest-message.sh – the Slack message of a Helm-selftest run, for the whole group: plain words, only facts that are in
# the recorded results. The job (ci/jenkins/selftest.Jenkinsfile) decides when it is sent: every full run, a quick run
# only when its result changed, and always when a run did not finish.
#
# "Our testing tools work" is written only when everything agrees: no RED line, the verdict line GREEN with the same
# number of files, the script check (shellcheck) present and clean, and Jenkins' own result SUCCESS.
#
# Usage (repo root, CI tool image, needs jq):  ci/scripts/selftest-message.sh
# Reads:  OUT/summary.txt, OUT/plan.txt (selftest.sh)
# Env:    TIER quick | full (anything else: not known) · ONLY part of a file name · JOB_RESULT Jenkins' result ·
#         WAS_RED yes = the run before it was red · BUILD_URL (optional) · OUT (ci-results/selftest)
# Writes: OUT/slack.json ({"text": …}), at most 8 problems. Exit: 0 written · 2 could not write
# =============================================================================
set -uo pipefail
OUT=${OUT:-ci-results/selftest}; MSG="$OUT/slack.json"; SUM="$OUT/summary.txt"; JOB=${JOB_RESULT:-unknown}
G=":large_green_circle:"; R=":red_circle:"
mkdir -p "$OUT" && rm -f "$MSG" || { echo "ERROR: cannot write in $OUT" >&2; exit 2; }
esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }          # text from files: no @channel, no hidden link

case "${TIER:-}" in
  full) kind="Full run (tests + deliberate breaks)" ;;
  quick) kind="Quick run (tests, no deliberate breaks)" ;;
  *) kind="Run" ;;
esac
[ -z "${ONLY:-}" ] || kind+=", only files named \"$(esc <<<"$ONLY")\""

# why <file> <reason of selftest.sh>: the reason in plain words
why() {
  local r=$2
  if [[ "$r" =~ ^([1-9][0-9]*)\ failed:\ (.*)$ ]]; then echo "${BASH_REMATCH[1]} test(s) failed: ${BASH_REMATCH[2]}"
  elif [[ "$r" =~ ^([1-9][0-9]*)\ missed:\ (.*)$ ]]; then echo "${BASH_REMATCH[1]} deliberate break(s) not noticed by our tests: ${BASH_REMATCH[2]}"
  elif [[ "$r" == TIMEOUT* ]]; then echo "did not finish in time (stopped)"
  elif [[ "$r" == "no summary line"* ]]; then echo "crashed or stopped early"
  elif [[ "$r" =~ ^0\ (tests|breaks)\ ran ]]; then echo "nothing ran"
  elif [[ "$r" =~ ^no\ .*_test\.sh$ ]]; then echo "has deliberate breaks but no tests"
  elif [ "$1" = shellcheck ]; then echo "$r"
  else echo "result cannot be trusted: $r"; fi
}
last=$(tail -1 "$SUM" 2>/dev/null)
if [[ "$last" =~ ^SELFTEST:\ (GREEN|RED)\ –\  ]]; then
  ok=0; bad=0; n=0; sc=""; problems=""
  while read -r v f count rest; do
    case "$v" in GREEN|RED) ;; *) continue ;; esac
    if [ "$f" = shellcheck ]; then
      sc=$v; [ "$v" = RED ] || { scn=$count; continue; }
      problems+="• *script check*: $(why shellcheck "$rest" | cut -c1-220 | esc)"$'\n'; continue
    fi
    if [ "$v" = GREEN ]; then ok=$((ok + 1)); n=$((n + count)); continue; fi
    bad=$((bad + 1)); [[ "$count" =~ ^[0-9]+$ ]] || rest="$count $rest"
    rest=$(sed -E 's/^[0-9?]+s +//' <<<"$rest")
    part="tests"; [[ "$f" != *_breaks.sh ]] || part="deliberate breaks"
    tool=${f%.sh}; tool=${tool%_test}; tool=${tool%_breaks}
    problems+="• *$tool* ($part): $(why "$f" "$rest" | cut -c1-220 | esc)"$'\n'
  done < "$SUM"
  what="tests"; [ "${TIER:-}" != full ] || what="tests and deliberate breaks"
  facts="$kind: $ok of $((ok + bad)) files passed"
  [ "$ok" = 0 ] || facts+=" ($n $what in them)"
  later=$(grep -c '^LATER ' "$OUT/plan.txt" 2>/dev/null)
  [ "${later:-0}" = 0 ] || facts+=$'\n'"Not run now: $later slow file(s) that nothing changed for; the night run has them"
  if [ -z "$problems" ] && [ "$JOB" = SUCCESS ] && [ "$sc" = GREEN ] && [ "$ok" -gt 0 ] \
     && [[ "$last" == "SELFTEST: GREEN – $ok file(s), $n tests/breaks"* ]]; then
    again=""; [ "${WAS_RED:-}" != yes ] || again=" again"
    text="$G *Helm-selftest: our testing tools work$again*"$'\n'"$facts"$'\n'"Script check: no mistakes found in $scn scripts"
  elif [ -n "$problems" ]; then
    text="$R *Helm-selftest: our testing tools have a problem*"$'\n'"$facts"$'\n\n'"$(head -8 <<<"${problems%$'\n'}")"
    m=$(grep -c . <<<"$problems"); [ "$m" -le 8 ] || text+=$'\n'"• … and $((m - 8)) more in the build"
    text+=$'\n\n'"Next: Helm-automation team: fix them (the command to repeat each one is in summary.txt of the build). Until then, results that use these tools may be wrong."
  else
    text="$R *Helm-selftest: the results do not match*"$'\n'"$facts"$'\n'"No failed file is listed, but the build ended $(esc <<<"$JOB") or a part of the result is missing."$'\n'"Next: Helm-automation team: open the build log."
  fi
else
  stop="it could not run to the end (for example, a script does not start)"; [ "$JOB" != ABORTED ] || stop="it was stopped (by a person or the time limit)"
  text="$R *Helm-selftest: the run did not finish*"$'\n'"$kind: no result – $stop. Nothing is known about our testing tools from this run."$'\n'"Next: Helm-automation team: open the build log, fix the reason, start it again."
fi
[ -z "${BUILD_URL:-}" ] || text+=$'\n\n'"Build: $BUILD_URL"
jq -n --arg t "$text" '{text: $t}' > "$MSG" || { rm -f "$MSG"; echo "ERROR: could not write $MSG" >&2; exit 2; }
echo "Slack message written: $MSG"
