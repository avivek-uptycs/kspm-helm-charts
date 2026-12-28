#!/usr/bin/env bash
# =============================================================================
# Proves the approved-tests tests can FAIL: breaks ci/scripts/approved-tests.sh (and Helm-automation's part in the
# Jenkinsfile) on purpose, one break at a time, in a copy, and runs the tests that must notice it. All must be CAUGHT.
#
# Run (repo root, in the CI tool image, ~30 s; JOBS breaks at the same time, default 4):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/approved-tests_breaks.sh
# =============================================================================
set -uo pipefail
TESTS=ci/scripts/tests/approved-tests_test.sh; JOBS=${JOBS:-4}
[ -f "$TESTS" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
NO=0
one() {  # one <number> <what> <tests> <file> <variable> <old> <new>
  local d=$TMP/$1 src rest n=0 rc; mkdir -p "$d/lib"; cp ci/scripts/lib/github-list.sh "$d/lib/"
  src=$(<"$4"); rest=$src
  while [[ "$rest" == *"$6"* ]]; do n=$((n + 1)); rest=${rest#*"$6"}; done
  [ "$n" = 1 ] || { echo "ERROR   break text found $n times (must be exactly 1): $2" > "$d/res"; return; }
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$6"/"$7"}" > "$d/copy"; chmod +x "$d/copy"
  env "$5=$d/copy" timeout 120 "$TESTS" "$3" > "$d/out" 2>&1; rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$d/out"; then echo "ERROR   no test matches '$3': $2" > "$d/res"
  elif [ "$rc" = 0 ]; then echo "MISSED  $2" > "$d/res"
  else echo "CAUGHT  $2   by: $(grep -m1 '^FAIL' "$d/out" | cut -c7-96)" > "$d/res"; fi
}
go() { NO=$((NO + 1)); while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n; done; one "$NO" "$@" & }
brk() { go "$1" "$2" ci/scripts/approved-tests.sh RUN_SCRIPT "$3" "$4"; }
jbrk() { go "job: $1" "[jenkinsfile]" Jenkinsfile RUN_JENKINSFILE "$2" "$3"; }

brk "draft marker ignored"              "still marked"   '! grep -q "$MARK" <<<"$c" ||' 'true ||'
brk "REVIEWED line not needed"          "without a REVIEWED" "|| { WHY=\"\$f is pushed but has no" "|| true || { WHY=\"\$f is pushed but has no"
brk "spec alone is enough"              "only the spec"  '[ "$tests" -gt 0 ] ||' 'true ||'
brk "Your Name accepted"                "not filled"     '[ "$WHO" != "Your Name" ] ||' 'true ||'
brk "unreadable fork = not approved"    "cannot be read" '|| die "could not read branch' '|| true || die "could not read branch'
brk "closed PR started"                 "PR is closed"   '[ "$PR_OPEN" = yes ] || { echo "CLOSED $1 $WHO"' 'true || { echo "CLOSED $1 $WHO"'
brk "started twice"                     "START once"     'do_claim() { [ -z "$(ran_by "$1" "$2" "$3")" ] || exit 1;' 'do_claim() {'
brk "no lock"                           "is writing"    'flock -w 60 9 ||' 'true ||'
brk "watcher ignores the memory"        "next day"       '[ -z "$by" ] || { echo "# PR #$n: approved tests already' 'true || { echo "# PR #$n: approved tests already'
brk "edited tests not seen"             "edited later"   'ID=$(g hash-object --stdin <<<"$list")' 'ID=$(g hash-object --stdin <<<"$n")'
brk "commit without a run started here" "no run yet"     'if [ "${kind:-}" != started ] ||' 'if false ||'
brk "new commit + approval = two runs"  "one run"        'if [[ " ${STARTED_NOW:-} " == *" $n "* ]]; then' 'if false; then'
brk "lost start blocks for ever"        "never built"    ' && !($4 == "queued" && now - $5 > max)' ''
brk "bad PR list read as nothing"       "list unreadable" "jq -e 'type == \"array\"' \"\$PULLS_FILE\" > /dev/null 2>&1 ||" 'true ||'
brk "automatic duplicate runs"          "automatic build" 'if [ "${5:-}" = auto ] &&' 'if false &&'
brk "a person's run is refused"         "always runs"    'if [ "${5:-}" = auto ] &&' 'if true &&'
brk "release forgets every build"       "stopped build"  ' && $4 == b)' ')'
brk "title can call @channel"           "[slack] request" 's/</\&lt;/g; ' ''
brk "GAPS called valid"                 "3rd message"    '[ "$verdict" = READY ] ||' 'true ||'
brk "last message says next reminder"   "3rd message"    'if [ "$round" -lt "$rounds" ]; then' 'if true; then'
brk "half-finished approval not said"   "what is missing" 'case $WHY in *pushed*)' 'case $WHY in never)'
brk "asks for a closed PR"              "closed meanwhile" '[ "$PR_OPEN" = yes ] || { echo "CLOSED $n"; exit 4; }' 'true'
brk "commands keep the draft note"      "commands in"    'git rm -qf ci/generated/pr-$1/ai-draft.yaml' 'true'
brk "commands do not mark REVIEWED"     "commands in"    '|# REVIEWED \$(date' '|# SEEN \$(date'
brk "unreviewed cluster test approved"  "cluster test still" ' || $2 ~ /^ci\/cluster-cases\//' ''
brk "commands leave the cluster test out" "with a cluster test" 'approve_commands "$n" "${ncl#0}"' 'approve_commands "$n"'
brk "review page not linked"            "with a review page" '${PAGE_URL:+<' '${NO_PAGE:+<'
brk "cluster tests left out of 'commands'" "with a review page" 'approve_commands "$2" "${3:-}"' 'approve_commands "$2"'
jbrk "run not recorded"                 '          approvedRunRecord()
' ''
jbrk "stopped build counts as done"     '    aborted { script { approvedRunForget() } }' '    aborted { script { echo "x" } }'
jbrk "manual run refused"               "\${env.PR_SHA ? ' auto' : ''}" " auto"
wait
cat "$TMP"/*/res | sort
c=$(cat "$TMP"/*/res | grep -c '^CAUGHT'); echo; echo "Approved tests breaks: $c caught, $((NO - c)) missed, $NO total"
[ "$c" = "$NO" ]
