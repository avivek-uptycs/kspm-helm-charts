#!/usr/bin/env bash
# =============================================================================
# Proves the selftest tests can FAIL: breaks ci/scripts/selftest.sh on purpose, one break at a time (in a copy),
# and runs the tests that must notice it. Every break must be CAUGHT.
# Run (repo root, in the CI tool image, ~5 min): ci/scripts/tests/selftest_breaks.sh ["part of a break name"]
# =============================================================================
set -uo pipefail
TESTS=ci/scripts/tests/selftest_test.sh SCRIPT=ci/scripts/selftest.sh
[ -f "$TESTS" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/lib"; cp ci/scripts/lib/junit.sh "$TMP/lib/"   # the copy sources lib/junit.sh next to itself
ONLY=${1:-}
CAUGHT=0; MISSED=0; MISSED_LIST=()
brk() {  # brk <what> <tests filter> <exact old text> <new text>
  local what=$1 filter=$2 old=$3 new=$4 src rest n=0
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  [ "$n" = 1 ] || { echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text $n times)"); return; }
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$TMP/selftest.sh"; chmod +x "$TMP/selftest.sh"
  RUN_SCRIPT=$TMP/selftest.sh "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  grep -qE '^(PASS|FAIL)  ' "$TMP/out" || { echo "ERROR   no test matches '$filter': $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test)"); return; }
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -1 | sed 's/^FAIL  //' | cut -c1-80)"; CAUGHT=$((CAUGHT + 1)); fi
}
# control: the unbroken copy must pass (else every CAUGHT below means nothing)
cp "$SCRIPT" "$TMP/selftest.sh"
if [ -z "$ONLY" ] && ! RUN_SCRIPT=$TMP/selftest.sh "$TESTS" > "$TMP/out" 2>&1; then
  echo "ERROR   the UNBROKEN copy fails its tests – fix that first:"; grep '^FAIL' "$TMP/out"; exit 2; fi

# ---- tiers / selection
brk "quick runs the breaks files too"        "[tiers]"            'elif [[ "$f" == *_breaks.sh ]] && [ "$tier" = quick ]; then continue' 'elif false; then continue'
brk "ONLY ignored"                           "[only]"             'if [ -n "${ONLY:-}" ]; then [[ "$f" == *"$ONLY"* ]] || continue' 'if false; then :'
brk "slow test never runs in quick"          "slow test runs"     '      WHY="$p changed"; return 0' '      WHY="$p changed"; return 1'
brk "shared lib/ / charts/ changes ignored"  "slow test runs"     ' || [[ "$p" =~ $SHARED ]]' ''
brk "scripts a slow test names ignored"      "slow test runs"     ' || grep -qxF -- "$p" <<<"$refs"' ''
brk "slow test always runs (LATER never)"    "slow test whose"    'elif WHY=""; uses_changed "$n" "$changed"; then' 'elif WHY="x"; true; then'
brk "no BASE_REF -> slow tests skipped"      "BASE_REF or"        'if [ "$base_ok" = 0 ]; then echo "RUN   $f   (slow, runs: $why)"' 'if [ "$base_ok" = 0 ]; then echo "LATER $f"; continue'
brk "unknown BASE_REF not named"             "BASE_REF or"        'elif ! git rev-parse -q --verify "${BASE_REF}^{commit}" >/dev/null 2>&1; then base_ok=0; why="BASE_REF $BASE_REF not found"' 'elif false; then :'
brk "plan runs the files"                    "[plan]"             '  plan)   [[ "${2:-}" =~ ^(quick|full)$ ]] && [ $# = 2 ] || usage; plan "$2"; exit 0 ;;' '  plan)   [[ "${2:-}" =~ ^(quick|full)$ ]] && [ $# = 2 ] || usage; run "$2"; exit 0 ;;'
brk "quick tests start before slow ones"     "[order]"            'FILES=("${slow_first[@]}" "${rest[@]}")' 'FILES=("${rest[@]}" "${slow_first[@]}")'
brk "selftest settings leak into the files" "[env]"              'exec env -u RESULTS_DIR -u ONLY -u JOBS -u BASE_REF -u' 'exec env -u'
brk "breaks file without tests accepted"     "without its test"   'if [[ "$f" == *_breaks.sh ]] && [ ! -e "$DIR/${n}_test.sh" ]; then' 'if false; then'
brk "nothing to run = GREEN"                 "[usage] bad tier"   '[ "${#FILES[@]}" -gt 0 ] || [ "${#PLAN_RED[@]}" -gt 0 ] || die' 'true || die'
brk "unreadable junit.xml not noticed"       "could not read"     "if ! yq -p xml --xml-strict-mode -o json '.' \"\$OUT/junit.xml\"" 'if false && ! yq -p xml "$OUT/junit.xml"'
brk "unreadable junit.xml not counted"       "could not read"     '+ scrow + jrow))' '+ scrow))'
sed -i 's/^  _junit_utf8 "$_JUNIT_FILE"$/  :/' "$TMP/lib/junit.sh"; ! cmp -s ci/scripts/lib/junit.sh "$TMP/lib/junit.sh" || { echo "ERROR   break text not found: half a character"; MISSED=$((MISSED + 1)); MISSED_LIST+=("half a character (text)"); }
brk "half a character kept in junit.xml"     "middle of a character" 'local jrow=0 ' 'local jrow=0  '
cp ci/scripts/lib/junit.sh "$TMP/lib/"
# ---- running
brk "runs in the real workspace (no copy)"   "[copy] each file"   '( cd "$w" && exec env' '( cd "$REPO" && exec env'
brk "ci-results copied into the copy"        "is not copied"      'tar -C "$REPO" --exclude=./ci-results -cf' 'tar -C "$REPO" -cf'
brk "schema cache not copied"                "schema cache"       'tar -C "$REPO" --exclude=./ci-results -cf' 'tar -C "$REPO" --exclude=./ci-results --exclude=./.cache -cf'
brk "JOBS ignored (all at once)"             "[jobs]"             '-ge "$JOBS" ]; do wait -n; done' '-ge 99 ]; do wait -n; done'
brk "timeout + cleanup kill only the file, not its children" "hangs" $'kill -TERM -- "-$pid" 2>/dev/null; }\n        k=$((k + 1)); [ "$k" -le 10 ] || { kill -KILL -- "-$pid" 2>/dev/null; break; }   # ~10 s to stop by itself\n      fi\n      sleep 1\n    done ) &\n  local dog=$!\n  wait "$pid"; rc=$?\n  kill "$dog" 2>/dev/null; wait "$dog" 2>/dev/null\n  kill -KILL -- "-$pid" 2>/dev/null' $'kill -TERM "$pid" 2>/dev/null; }\n        k=$((k + 1)); [ "$k" -le 10 ] || { kill -KILL "$pid" 2>/dev/null; break; }\n      fi\n      sleep 1\n    done ) &\n  local dog=$!\n  wait "$pid"; rc=$?\n  kill "$dog" 2>/dev/null; wait "$dog" 2>/dev/null\n  true'
brk "watchdog sleeps the whole limit again"  "watchdog never"     $'      sleep 1\n    done ) &' $'      sleep "$to"\n    done ) &'
brk "file that ignores TERM never killed"    "stop signal"        '[ "$k" -le 10 ] || { kill -KILL -- "-$pid" 2>/dev/null; break; }' 'true'
brk "leftover background process not killed" "background process" '  kill -KILL -- "-$pid" 2>/dev/null   # nothing it started may outlive it' ''
brk "breaks files get the test timeout"      "BREAKS_TIMEOUT"     '  [[ "$f" == *_breaks.sh ]] && to=$BREAKS_TIMEOUT' ''
brk "earlier results kept"                   "earlier"            'rm -rf "$OUT"; mkdir -p "$OUT"' 'mkdir -p "$OUT"'
brk "RESULTS_DIR ignored"                    "RESULTS_DIR"        'RD=${RESULTS_DIR:-ci-results}' 'RD=ci-results'
# ---- parts
brk "SPLIT ignored"                          "[parts] SPLIT"      'parts_of() { local e; for e in $SPLIT; do' 'parts_of() { local e; for e in; do'
brk "last part never started"                "[parts] SPLIT"      $'    n=$(parts_of "$f")\n    for ((p = 0; p < n; p++)); do' $'    n=$(parts_of "$f")\n    for ((p = 0; p < n - (n > 1); p++)); do'
brk "part crash not noticed"                 "part crashes"       'if [ -z "$s" ]; then why=${why:-"no summary line in part' 'if [ -z "$s" ]; then : ${x:-"no summary line in part'
brk "exit code of a part lost"               "failure in one part" 'if [ -s "$OUT/$f.parts" ]; then' 'if true; then V=GREEN; return; fi; if false; then'
brk "part timeout lost"                      "part hangs"         '[ ! -e "$i.timeout" ] || : > "$OUT/$f.timeout"' 'true'
brk "file that ignores PART accepted"        "ignores PART"       'elif [ -z "$line" ]; then why=' 'elif [ -z "$line" ]; then sum=1; all=1; : why='
brk "test that no part ran not noticed"      "no part ran"        '[ -n "$why" ] || [ "$sum" = "$all" ] ||' 'true ||'
brk "result missing in a part not noticed"   "no part ran"        '[ "$((good + bad))" = "${line% of *}" ] ||' 'true ||'
brk "parts that disagree not noticed"        "no part ran"        '[ "$all" = "${line#* of }" ] ||' 'true ||'
brk "reason of the parts not used"           "part crashes"       'if [ -s "$OUT/$f.parts" ]; then' 'if false; then'
brk "PART reaches other files"               "reach only"         'local -a penv=(-u PART -u PARTS)' 'local -a penv=()'
brk "bad SPLIT accepted"                     "bad SPLIT"          '_(test|breaks):[2-9]$ ]] || die' '_(test|breaks):[2-9]$ ]] || true'
brk "default SPLIT names a missing file"     "default SPLIT"      'SPLIT=${SPLIT-pr-checks_test:4' 'SPLIT=${SPLIT-pr-check_test:4'
brk "default SPLIT names a file without PART" "default SPLIT"     'SPLIT=${SPLIT-pr-checks_test:4' 'SPLIT=${SPLIT-image-gate_test:4'
# ---- verdict
brk "timeout not reported as TIMEOUT"        "hangs"              'if [ -e "$OUT/$f.timeout" ]; then' 'if false; then'
brk "crash without summary = GREEN"          "crashes"            'if [ -z "$s" ]; then WHY=' 'if [ -z "$s" ]; then V=GREEN; return; WHY='
brk "0 tests = GREEN"                        "0 tests"            'if [ "$N" = 0 ] && [ "$m" = 0 ]; then WHY=' 'if false; then WHY='
brk "FAIL lines / failed count ignored"      "[red]"              'if [ "$m" != 0 ] || [ "$bad" != 0 ]; then' 'if false; then'
brk "exit code ignored"                      "exit code 3"        'if [ "$rc" != 0 ]; then WHY="exit $rc although' 'if false; then WHY="exit $rc although'
brk "lying summary trusted"                  "not match"          'if [ "$lines" != "$N" ]; then' 'if false; then'
brk "breaks judged like tests"               "MISSED"             "pos=caught; neg=missed; okre='^CAUGHT  '" "pos=passed; neg=failed; okre='^CAUGHT  '"
brk "RED run exits 0"                        "FAIL line"          $'  [ "${#red[@]}" = 0 ]\n}' $'  true\n}'
brk "failure details missing in JUnit"       "FAIL line"          '{ gsub(/\\/, "\\\\"); gsub(/\t/, " "); d = d $0 "\\n"; next }' '{ next }'
brk "no repro in the summary"                "FAIL line"          "         Repro: %s\\n' \"\$f\" \"\$N\" \"\$secs\" \"\$WHY\" \"\$(repro \"\$f\")\"" "\\n' \"\$f\" \"\$N\" \"\$secs\" \"\$WHY\""
# ---- shellcheck row (H1 gate)
brk "shellcheck row never judged"            "[shellcheck] exit 1 with"  '    judge_sc; scrow=1' '    SC_V=GREEN; scrow=1'
brk "red shellcheck does not fail the run"   "[shellcheck] exit 1 with"  '    else red+=("shellcheck ($SC_WHY)");' '    else true;'
brk "shellcheck exit code alone trusted"     "exit 0 but output"         '    0) if grep -q '"'"'[^[:space:]]'"'"' "$SC_OUT"; then' '    0) if false; then'
brk "findings counted but GREEN"            "[shellcheck] exit 1 with"       '         SC_WHY="$n finding(s) in' '         SC_V=GREEN; SC_WHY="$n finding(s) in'
brk "exit 1 without findings = GREEN"        "no readable finding"       '       else SC_WHY="exit 1 but no finding could be read' '       else SC_V=GREEN; SC_WHY="exit 1 but no finding could be read'
brk "other exit codes = GREEN"               "exit 3 (bad"               '    *) SC_WHY="shellcheck could not run (exit $rc)' '    *) SC_V=GREEN; SC_WHY="shellcheck could not run (exit $rc)'
brk "non-number exit code accepted"          "not a number"              '[[ "$rc" =~ ^[0-9]+$ ]] || { SC_WHY=' 'true || { SC_WHY='
brk "missing output file accepted"           "no output file"            '[ -f "$SC_OUT" ] && [ -r "$SC_OUT" ] ||' 'true ||'
brk "missing list accepted"                  "no list"                   '[ -f "$SC_FILES" ] && [ -r "$SC_FILES" ] ||' 'true ||'
brk "empty list accepted"                    "empty list"                '[ "$SC_N" -gt 0 ] || { SC_WHY=' 'true || { SC_WHY='
brk "subset list accepted"                   "list missing"              '[ -n "$want" ] && [ "$want" = "$got" ] ||' 'true ||'
brk "no detail which script is missing"      "list missing"              """sed 's/^/missing /'""" """sed 's/^/x /'"""
brk "row skipped with ONLY"                  "with ONLY too"             '  if [ -n "${SHELLCHECK_RC+x}" ]; then' '  if [ -n "${SHELLCHECK_RC+x}" ] && [ -z "${ONLY:-}" ]; then'
brk "row shown when not set"                 "not set (run"              '  if [ -n "${SHELLCHECK_RC+x}" ]; then' '  if true; then'
brk "no repro for shellcheck"                "[shellcheck] exit 1 with"  '"$SC_WHY" "$(sc_repro)" >> "$OUT/summary.txt"' '"$SC_WHY" "" >> "$OUT/summary.txt"'
brk "repro image not pinned"                 "[shellcheck] exit 1 with"  'SC_IMAGE=${SHELLCHECK_IMAGE:-koalaman/shellcheck:v0.10.0@sha256:' 'SC_IMAGE=${SHELLCHECK_IMAGE:-koalaman/shellcheck:latest #'
brk "job image ignored in repro"             "image in the repro"        'SC_IMAGE=${SHELLCHECK_IMAGE:-' 'SC_IMAGE=${NOPE:-'
brk "no shellcheck JUnit row"                "[shellcheck] exit 1 with"  '  if [ -n "$SC_V" ]; then' '  if false; then'
brk "GREEN row hidden from the verdict"      "[shellcheck] exit 0, no"   'scnote=", shellcheck clean ($SC_N scripts)"' 'scnote=""'
brk "SHELLCHECK_* leak into the files"       "[env]"                     ' -u SHELLCHECK_RC -u SHELLCHECK_OUT -u SHELLCHECK_FILES -u SHELLCHECK_IMAGE "${penv[@]}" setsid' ' "${penv[@]}" setsid'
# ---- usage / syntax
brk "JOBS not limited to 1-8"                "[usage] bad tier"   '[[ "$JOBS" =~ ^[1-8]$ ]] ||' '[[ "$JOBS" =~ ^[0-9]+$ ]] ||'
brk "extra arguments accepted"               "[usage] bad tier"   '  run)    [[ "${2:-}" =~ ^(quick|full)$ ]] && [ $# = 2 ] || usage' '  run)    [[ "${2:-}" =~ ^(quick|full)$ ]] || usage'
brk "bad timeout accepted"                   "[usage] bad tier"   '[[ "$TEST_TIMEOUT" =~ ^[1-9][0-9]*$ ]] && [[ "$BREAKS_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die' 'true || die'
brk "broken script passes the syntax check"  "[syntax]"           'if ! out=$(bash -n "$f" 2>&1); then' 'if ! out=$(true); then'
# ---- the Jenkins job (ci/jenkins/selftest.Jenkinsfile), checked by the static [jenkinsfile] test
JF=ci/jenkins/selftest.Jenkinsfile
jbrk() {  # jbrk <what> <exact old text> <new text>
  local what=$1 old=$2 new=$3 src rest n=0
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  src=$(<"$JF"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  [ "$n" = 1 ] || { echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text $n times)"); return; }
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$TMP/selftest.Jenkinsfile"
  RUN_JENKINSFILE=$TMP/selftest.Jenkinsfile "$TESTS" "[jenkinsfile]" > "$TMP/out" 2>&1
  if [ $? = 0 ]; then echo "MISSED  job: $what   (tests '[jenkinsfile]' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("job: $what")
  else echo "CAUGHT  job: $what   by: $(grep '^  - ' "$TMP/out" | head -1 | cut -c5-84)"; CAUGHT=$((CAUGHT + 1)); fi
}
jbrk "shellcheck image not downloaded first" "          sh(returnStatus: true, script: 'docker image inspect" "          // sh(returnStatus: true, script: 'docker image inspect"
jbrk "shellcheck step removed"         "          int scRc = sh(returnStatus: true," "          int scRc = 0; sh(returnStatus: true,"
jbrk "shellcheck with network"         " && docker run --rm --network=none -u" " && docker run --rm -u"
jbrk "shellcheck mount writable"       "-v \"\$WORKSPACE\":/workspace:ro -w /workspace \"\$SHELLCHECK_IMAGE\"" "-v \"\$WORKSPACE\":/workspace -w /workspace \"\$SHELLCHECK_IMAGE\""
jbrk "shellcheck image by tag only"    "SHELLCHECK_IMAGE = 'koalaman/shellcheck:v0.10.0@sha256:2097951f02e735b613f4a34de20c40f937a6c8f18ecb170612c88c34517221fb'" "SHELLCHECK_IMAGE = 'koalaman/shellcheck:v0.10.0'"
jbrk "shellcheck image pasted"         "/workspace \"\$SHELLCHECK_IMAGE\"'" "/workspace koalaman/shellcheck:stable'"
jbrk "shellcheck on a subset"          "git ls-files \"ci/*.sh\" > ci-results" "git ls-files \"ci/scripts/*.sh\" > ci-results"
jbrk "shellcheck severity lowered"     " -S warning -f gcc" " -S error -f gcc"
jbrk "shellcheck stderr lost"          "ci-results/shellcheck/out.txt 2>&1')" "ci-results/shellcheck/out.txt')"
jbrk "shellcheck rc not passed"        ", \"SHELLCHECK_RC=\${scRc}\"])" "])"
jbrk "shellcheck rc not to docker"     " -e SHELLCHECK_RC -e SHELLCHECK_IMAGE'" " -e SHELLCHECK_IMAGE'"
jbrk "shellcheck output not archived"  "'ci-results/selftest/**, ci-results/shellcheck/**'" "'ci-results/selftest/**'"
jbrk "no push trigger"                 "    pollSCM('H/5 * * * *')" "    // no poll"
jbrk "no nightly run"                  "    cron('''TZ=Asia/Kolkata
H 3 * * *''')" "    // no cron"
jbrk "nightly on the server's clock"   "    cron('''TZ=Asia/Kolkata
H 3 * * *''')" "    cron('H 3 * * *')"
jbrk "nightly at another hour"         "H 3 * * *''')" "H 9 * * *''')"
jbrk "second timer"                    "H 3 * * *''')" "H 3 * * *''')
    cron('H * * * *')"
jbrk "two runs at once"                "    disableConcurrentBuilds()" "    // concurrent"
jbrk "nightly runs only the quick tier" "? 'full' : 'quick'" "? 'quick' : 'quick'"
jbrk "JOBS not validated"              "if (!(jobs ==~ /[1-8]/))" "if (false)"
jbrk "any BASE_REF passed on"          "if (!(base ==~ /([0-9a-f]{40})?/)) { base = '' }" ""
jbrk "kubeconfig may reach the tests"  " -e KUBECONFIG=/nonexistent" ""
jbrk "agent home mounted"              "' -v \"\$WORKSPACE\":/workspace" "' -v \"\$HOME\":/root -v \"\$WORKSPACE\":/workspace"
jbrk "warm-up mounts the agent home"    "' -e RESULTS_DIR=/tmp/warm -v \"\$WORKSPACE\":/workspace" "' -e RESULTS_DIR=/tmp/warm -v \"\$HOME\":/root -v \"\$WORKSPACE\":/workspace"
jbrk "value pasted into the command"   " -e ONLY -e JOBS" " -e ONLY=\${only} -e JOBS"
jbrk "syntax check skipped"            "ci/scripts/selftest.sh syntax && ci/scripts/selftest.sh run" "ci/scripts/selftest.sh run"
jbrk "red run marked green"            "else if (rc == 1) { currentBuild.result = 'FAILURE' }" "else if (rc == 1) { currentBuild.result = 'SUCCESS' }"
jbrk "could-not-run passes"            'else { error("selftest.sh could not run' 'else { echo("selftest.sh could not run'
jbrk "flaky tests retried"             "          int rc" "          retry(2) { echo 'x' }
          int rc"
jbrk "credential while tests run"      "          int rc" "          withCredentials([string(credentialsId: 'slack-integration-token', variable: 'W')]) { echo 'x' }
          int rc"
jbrk "another credential"              "tokenCredentialId: 'slack-integration-token'" "tokenCredentialId: 'qa-cluster-kubeconfig'"
jbrk "message never sent"              "          sendSlack('ci-results/selftest/slack.json')" "          echo 'x'"
jbrk "Slack on every push"             "|| changed || !finished" "|| true"
jbrk "silent when it did not finish"   "|| changed || !finished" "|| changed"
jbrk "night run silent when green"     "(key == '[full]' || changed" "(changed"
jbrk "older result reported"           "          sh 'rm -rf ci-results/selftest'" "          echo 'x'"
jbrk "silent when no message is made"  "            writeFile file: 'ci" "            echo 'x' // 'ci"
jbrk "Jenkins' result not passed"      "-e JOB_RESULT -e WAS_RED" "-e WAS_RED"
jbrk "change compared wrongly"         "((prev.result != 'SUCCESS') != nowRed)" "nowRed"
jbrk "no JUnit"                        "      junit testResults: 'ci-results/selftest/junit.xml', allowEmptyResults: true" ""
jbrk "results not archived"            "      archiveArtifacts artifacts: 'ci-results/selftest/**, ci-results/shellcheck/**', allowEmptyArchive: true" ""
jbrk "schema cache wiped every build"  "git clean -ffdxq -e .cache/'" "git clean -ffdxq'"
jbrk "schema cache not warmed"         "ci/scripts/validate-schemas.sh > /dev/null 2>&1" "true > /dev/null 2>&1"
jbrk "job pushes"                      "          int rc" "          sh 'git push origin HEAD'
          int rc"

echo
echo "Selftest breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
