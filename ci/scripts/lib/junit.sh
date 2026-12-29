# shellcheck shell=bash
# =============================================================================
# junit.sh – tiny helper to write JUnit XML reports (C4). Source it, then:
#
#   junit_open  <file> <suite-name>
#   junit_pass  <classname> <test-name>
#   junit_fail  <classname> <test-name> <one-line message> [<details, may be multi-line>]
#   junit_skip  <classname> <test-name> <reason>
#   junit_prop  <name> <value>        # a fact about the whole report (after junit_open), e.g. kubernetes 1.30
#   junit_close                       # writes the file (counts are computed here)
#   junit_group <file> <group> [<strip>]  # rewrite every classname of an existing report to <group>.<name>
#
# Jenkins (JUnit plugin) shows one row per test case with its history. All text is XML-escaped,
# so test names and diffs may contain < > & " ' safely. Half a character (a text cut by bytes: busybox "cut -c1-90" inside a "…")
# is repaired in junit_close: one such byte and Jenkins refuses the whole file (Helm-selftest #19). Does nothing when <file> is empty.
# =============================================================================

_JUNIT_FILE=""; _JUNIT_SUITE=""; _JUNIT_PROPS=""; _JUNIT_BODY=""; _JUNIT_TESTS=0; _JUNIT_FAILS=0; _JUNIT_SKIPS=0

junit_escape() {   # escape XML special characters and drop control characters XML 1.0 forbids
  # sed, not ${s//&/...}: bash 5.2 treats "&" in a replacement as "the matched text" (patsub_replacement)
  printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037' \
    | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}
_junit_utf8() {   # _junit_utf8 <file>: only whole UTF-8 characters stay (jq in the tool image, iconv on the agent); a problem = file unchanged
  if command -v jq >/dev/null 2>&1; then jq -Rr . "$1" > "$1.utf8" 2>/dev/null
  else iconv -c -f UTF-8 -t UTF-8 "$1" > "$1.utf8" 2>/dev/null; fi
  if [ "$(tail -n 1 "$1.utf8" 2>/dev/null)" = "</testsuites>" ]; then cat "$1.utf8" > "$1"; fi
  rm -f "$1.utf8"
}
junit_open()  { _JUNIT_FILE=$1; _JUNIT_SUITE=$2; _JUNIT_PROPS=""; _JUNIT_BODY=""; _JUNIT_TESTS=0; _JUNIT_FAILS=0; _JUNIT_SKIPS=0; }
_junit_case() {   # _junit_case <classname> <name> <inner xml>
  [ -n "$_JUNIT_FILE" ] || return 0
  _JUNIT_TESTS=$((_JUNIT_TESTS + 1))
  _JUNIT_BODY+="    <testcase classname=\"$(junit_escape "$1")\" name=\"$(junit_escape "$2")\">$3</testcase>"$'\n'
}
junit_prop()  { _JUNIT_PROPS+="      <property name=\"$(junit_escape "$1")\" value=\"$(junit_escape "$2")\"/>"$'\n'; }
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
    [ -z "$_JUNIT_PROPS" ] || printf '    <properties>\n%s    </properties>\n' "$_JUNIT_PROPS"
    printf '%s' "$_JUNIT_BODY"
    echo "  </testsuite>"
    echo "</testsuites>"
  } > "$_JUNIT_FILE"
  _junit_utf8 "$_JUNIT_FILE"
}

# junit_group <file> <group> [<strip>] – put every test case of an existing report (e.g. from helm-unittest)
# into the group <group> on the Jenkins Test Result page. Jenkins splits a classname at its LAST dot into
# package and class, so: drop <strip> from the start of the name, change remaining dots to "-" (e.g.
# "NOTES.txt" -> "NOTES-txt") and prefix "<group>.". Example: "kubequery | Deployment basics" with
# group "unit.kubequery", strip "kubequery | " -> "unit.kubequery.Deployment basics".
junit_group() {
  [ -f "$1" ] || return 0
  awk -v group="$2" -v strip="${3:-}" '
    { out = ""; line = $0
      while (match(line, /classname="[^"]*"/)) {
        val = substr(line, RSTART + 11, RLENGTH - 12)           # text between classname=" and "
        if (strip != "" && index(val, strip) == 1) val = substr(val, length(strip) + 1)
        gsub(/\./, "-", val); if (val == "") val = "(no suite name)"
        out = out substr(line, 1, RSTART - 1) "classname=\"" group "." val "\""
        line = substr(line, RSTART + RLENGTH)
      }
      print out line }' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}
