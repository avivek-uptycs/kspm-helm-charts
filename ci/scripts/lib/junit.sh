# shellcheck shell=bash
# =============================================================================
# junit.sh – tiny helper to write JUnit XML reports (C4). Source it, then:
#
#   junit_open  <file> <suite-name>
#   junit_pass  <classname> <test-name>
#   junit_fail  <classname> <test-name> <one-line message> [<details, may be multi-line>]
#   junit_skip  <classname> <test-name> <reason>
#   junit_close                       # writes the file (counts are computed here)
#
# Jenkins (JUnit plugin) shows one row per test case with its history. All text is XML-escaped,
# so test names and diffs may contain < > & " ' safely. Does nothing when <file> is empty.
# =============================================================================

_JUNIT_FILE=""; _JUNIT_SUITE=""; _JUNIT_BODY=""; _JUNIT_TESTS=0; _JUNIT_FAILS=0; _JUNIT_SKIPS=0

junit_escape() {   # escape XML special characters and drop control characters XML 1.0 forbids
  # sed, not ${s//&/...}: bash 5.2 treats "&" in a replacement as "the matched text" (patsub_replacement)
  printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037' \
    | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}
junit_open()  { _JUNIT_FILE=$1; _JUNIT_SUITE=$2; _JUNIT_BODY=""; _JUNIT_TESTS=0; _JUNIT_FAILS=0; _JUNIT_SKIPS=0; }
_junit_case() {   # _junit_case <classname> <name> <inner xml>
  [ -n "$_JUNIT_FILE" ] || return 0
  _JUNIT_TESTS=$((_JUNIT_TESTS + 1))
  _JUNIT_BODY+="    <testcase classname=\"$(junit_escape "$1")\" name=\"$(junit_escape "$2")\">$3</testcase>"$'\n'
}
junit_pass()  { _junit_case "$1" "$2" ""; }
junit_fail()  {
  [ -n "$_JUNIT_FILE" ] || return 0
  _JUNIT_FAILS=$((_JUNIT_FAILS + 1))
  _junit_case "$1" "$2" "<failure message=\"$(junit_escape "$3")\">$(junit_escape "${4:-$3}")</failure>"
}
junit_skip()  {
  [ -n "$_JUNIT_FILE" ] || return 0
  _JUNIT_SKIPS=$((_JUNIT_SKIPS + 1))
  _junit_case "$1" "$2" "<skipped message=\"$(junit_escape "$3")\"/>"
}
junit_close() {
  [ -n "$_JUNIT_FILE" ] || return 0
  mkdir -p "$(dirname "$_JUNIT_FILE")"
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo "<testsuites>"
    echo "  <testsuite name=\"$(junit_escape "$_JUNIT_SUITE")\" tests=\"$_JUNIT_TESTS\" failures=\"$_JUNIT_FAILS\" errors=\"0\" skipped=\"$_JUNIT_SKIPS\">"
    printf '%s' "$_JUNIT_BODY"
    echo "  </testsuite>"
    echo "</testsuites>"
  } > "$_JUNIT_FILE"
}
