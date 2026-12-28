#!/usr/bin/env bash
# =============================================================================
# Proves the draft-page tests can FAIL: breaks ci/scripts/draft-page.sh or its page template on purpose, one break at a time (in a
# copy – the real files are never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, ~1 min; parts: PARTS=4 PART=0..3):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/draft-page_breaks.sh
# =============================================================================
# shellcheck disable=SC2016  # the break texts are literal script text, never expanded
set -uo pipefail
TESTS=ci/scripts/tests/draft-page_test.sh
[ -f "$TESTS" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT; mkdir "$TMP/s"; cp -r ci/scripts/lib ci/scripts/approved-tests.sh "$TMP/s/"
CAUGHT=0; MISSED=0; MISSED_LIST=()
# shellcheck source=ci/scripts/lib/parts.sh
. ci/scripts/lib/parts.sh
shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
miss() { echo "$1"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$2"); }

# brk <page|html> <what it breaks, in words> <tests to run (name part)> <exact old text, once in the file> <new text>
brk() {
  mine || return 0
  local kind=$1 what=$2 filter=$3 old=$4 new=$5 file var copy val src rest n=0 rc
  if [ "$kind" = page ]; then file=ci/scripts/draft-page.sh; var=RUN_SCRIPT; copy=$TMP/s/draft-page.sh; val=$copy
  else file=ci/scripts/lib/draft-page.jq; var=DRAFT_PAGE_LIB; rm -rf "${TMP:?}/lib"; cp -r ci/scripts/lib "$TMP/lib"; copy=$TMP/lib/draft-page.jq; val=$TMP/lib; fi
  src=$(<"$file"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  [ "$n" = 1 ] || { miss "ERROR   break text found $n times (must be exactly 1): $what" "$what (text found $n times)"; return; }
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"; chmod +x "$copy"
  env "$var=$val" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then miss "ERROR   no test gave a result for '$filter': $what" "$what (no test ran)"
  elif [ "$kind" = html ] && grep -q "jq: error\|compile error" "$TMP/out"; then miss "ERROR   the break is no valid template: $what" "$what (template does not run)"
  elif [ "$rc" = 0 ]; then miss "MISSED  $what   (tests '$filter' all passed)" "$what"
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- the result in words
brk html "READY with a wrong test shown as ready" "[never] READY, but" '(($prob | length) > 0 or $V == null or ($acc | length) == 0)' '(false)'
brk html "READY without a result shown as ready" "[never] READY without" ' or $V == null or ($acc | length) == 0' ''
brk page "page and results do not fit: nobody told" "[never] READY, but" "grep -q '<body class=\"odd\">'" "grep -q '<body class=\"never\">'"
brk html "BROKEN shown as ready" "[broken]" 'BROKEN: ["fail", "Do not use yet: something is wrong"]' 'BROKEN: ["pass", "Ready to approve"]'
brk html "unknown result shown as good" "[error]" '// ["fail", "Could not be checked"]' '// ["pass", "Ready to approve"]'
brk html "conflict: approval commands offered" "[conflict]" '| ($v | IN("READY", "GAPS", "BROKEN")) as $canapprove' '| true as $canapprove'
brk html "rejected files linked" "[rejected]" 'if $v == "REJECTED" or $v == "SUPERSEDED" or $S == null then "" else " · <a' 'if false then "" else " · <a'
brk html "new draft: half of the way told" "[rejected]" ', then start Helm-PR-watch with <code>AGENT_REFIRE=\($n)</code>' ''
brk html "rejected draft praised" "[rejected]" 'if $v == "REJECTED" then row("Did the AI follow' 'if false then row("Did the AI follow'
# ---- what is wrong or missing
brk html "wrong tests not counted" "[broken] a wrong" '(if ($rej | length) > 0 then "<b>\(many($rej' '(if false then "<b>\(many($rej'
brk html "reason of a wrong test missing" "[broken] a wrong" '"Why: \($x.reason | h)"' '"Why: see the log"'
brk html "wrong test shown as working" "[broken] a wrong" 'elif $x.status == "rejected" then pill("fail"; "Wrong")' 'elif $x.status == "rejected" then pill("pass"; "Works")'
brk html "test that is not steady shown as working" "[broken] a test that" 'def one: . as $t | ([$vt[]' 'def one: [] as $unst | . as $t | ([$vt[]'
brk html "'same answer every time' with a flaky test" "[broken] a test that" 'r2("Do the tests always give the same answer?"; (if ($unst | length) == 0' 'r2("Do the tests always give the same answer?"; (if true'
brk html "advice: correct on the AI's branch" "[broken] a wrong" 'corrects the tests on their own computer' 'corrects the tests on the branch'
brk html "warning before approving broken tests missing" "[broken] a wrong" 'if $v == "BROKEN" then "<p class=\"warnbox\">' 'if false then "<p class=\"warnbox\">'
brk html "promise problem not shown" "[broken] promises" '(if ($speclog | length) > 0' '(if false'
brk html "missing situations not counted" "[gaps]" '(if ($miss | length) > 0 then "<b>\(many($miss' '(if false then "<b>\(many($miss'
brk html "partly tested counted as tested" "[gaps] a situation only" ' or .status == "partly"' ''
brk html "parts with a test shown as missing" "[gaps]" 'any($need[]; . as $y | $x | endswith("/" + $y))' 'true'
brk html "what the PR takes away not shown" "[gaps]" 'select(startswith("-")) | .[1:]' 'select(false)'
brk html "unfinished situation check shown as 0 missing" "[never] the situations" 'if $nocases != "" then "?" else' 'if false then "?" else'
brk html "unfinished situation check not said" "[never] the situations" '(if $nocases != "" then "<b>We do not know' '(if false then "<b>We do not know'
brk html "unnoticed mistake not named" "[never] a deliberate" 'select(.status == "SURVIVED")' 'select(false)'
brk html "PR moved on not said" "[never] the PR changed" '($now != "" and $now == $head) as $fresh' 'true as $fresh'
brk html "no tests called yes" "[never] a draft without" 'elif $s.accepted == 0 then ["review", "No tests"]' 'elif false then ["review", "No tests"]'
brk html "'All 0 pass'" "[never] a draft without" 'elif $s.accepted == 0 then "There is no test to check."' 'elif false then "x"'
brk html "left out situations hidden" "[edge] a situation left" 'if ($skip | length) > 0' 'if false'
# ---- details people act on
brk html "question without the difference" "[details] text that" '+ block("Only the real value (without quotes) adds this too:"; $only)' ''
brk html "question for the developer not marked" "[details] text that" 'if $c.question then pill("review"; "Ask the developer")' 'if false then pill("review"; "Ask the developer")'
brk html "broken installation not said" "[details] a value" 'if any($show[]; .template == "RENDER-FAILED")' 'if false'
brk html "failed cluster test shown as working" "[cluster] a cluster test" '"FAILS ON PR": "Fails with the PR: a wrong test, or a bug in the chart."' '"FAILS ON PR": "Passes"'
brk page "cluster tests not listed" "[cluster] a proved" '"$d"/draft/cluster/*.yaml' '"$d"/nothing/*.yaml'
brk page "cluster tests left out of the approval" "[cluster] a proved" ' commands "$1" $cl' ' commands "$1"'
brk html "test without a promise hidden" "[details] a test without" 'if ($rest + $crest | length) > 0' 'if false'
brk html "approval commands changed" "[approve]" '"git add " + $cc[1]' '"git add -A " + $cc[1]'
brk html "AI's notes used as markup" "[security]" 'map("<li>\(h)</li>")' 'map("<li>\(.)</li>")'
brk html "reason used as markup" "[security]" '"Why: \($x.reason | h)"' '"Why: \($x.reason)"'
brk html "PR title used as markup" "[security]" '"not written down" | ar | h)' '"not written down" | ar)'
brk page "clock of the server instead of India" "[details] the time" 'TZ=IST-5:30' 'TZ=UTC'
# ---- the script
brk page "message not replaced" "[slack] conflict" 'if [ -n "$TEXT" ]' 'if false'
brk page "no link to the page in Slack" "[slack] links" 'TEXT+=$'"'"'\n'"'"'"<${BUILD_URL}artifact' ': "<${BUILD_URL}artifact'
brk page "no link to the build in Slack" "[slack] links" 'TEXT+="<$BUILD_URL|' ': "<$BUILD_URL|'
brk page "page missing: Slack silent" "[slack] a page that" 'TEXT+=":warning:' ': ":warning:'
brk page "page missing: the line of another PR" "[slack] a page that" 'PR #$1 "' 'PR #$1"'
brk page "page missing: line used as markup" "[slack] a page that" 's/</\&lt;/g; ' ''
brk page "message invented" "[slack] the check wrote" ' && [ -f "$OUT/slack.json" ]' ''
brk html "Slack: wrong colour" "[slack] conflict" 'review: ":large_yellow_circle:"' 'review: ":large_green_circle:"'
brk html "Slack: approval announced for wrong tests" "[slack] wrong tests" 'if $v == "READY" or $v == "GAPS" then "Another' 'if $tried then "Another'
brk html "Slack: approval announced though results do not fit" "[slack] results" 'if $v == "READY" or $v == "GAPS" then "Another' 'if $R.verdict == "READY" then "Another'
brk html "Slack: 'nobody approves' missing" "[slack] conflict" 'else "Nobody has to approve anything now." end) ]' 'else empty end) ]'
brk html "Slack: problems hidden" "[slack] many" 'if ($points | length) > 4' 'if false'
brk html "Slack: what is missing not said" "[slack] not complete" '($points[:4][] | "• \(.)")' 'empty'
brk html "Slack: next step missing" "[slack] conflict" '($todo | to_entries[] |' '($todo[:1] | to_entries[] |'
brk html "Slack: text of others calls people" "[slack] text of" '| gsub("<"; "&lt;")' ''
brk html "Slack: long reason not cut" "[slack] text of" 'if length > 300' 'if false'
brk html "Slack: page markup" "[slack] conflict" ' | gsub("<[^>]*>"; "")' ''
brk html "Slack: PR changed, not said" "[slack] the PR changed" '($fresh | not) then ":warning:' 'false then ":warning:'
brk html "Slack: warning of the check lost" "[slack] any other" 'elif ($R.warn // "") != "" then ":warning:' 'elif false then ":warning:'
brk html "Slack: failed cluster test praised" "[slack] cluster test failed" 'if $cl == "ok" then "Also' 'if $cl != "none" then "Also'
brk page "style not beside the page" "[slack]" 'cp "$TMP/css" "$OUT/pr-$n/review.css" && ' ''
brk page "old page stays" "[edge] one of two" 'else rm -f "$OUT/pr-$n/review.html" "$OUT/pr-$n/review.css"; echo' 'else echo'
brk page "missing page not reported" "[edge] one of two" 'is not affected)" >&2; rc=1' 'is not affected)" >&2'
brk page "link without a build" "[edge] without BUILD_URL" '[ -z "${BUILD_URL:-}" ] || TEXT' 'TEXT'

echo; parts_line
echo "draft-page breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
