# =============================================================================
# branch-raw.awk – D5b step 2: read the output of `helm unittest` on a branch-coverage copy (every test
# rewritten to one matchRegexRaw per template that never matches, so every test FAILS and prints the
# raw rendered text of every template under "Actual:").
# Prints one record per line:
#   T <TAB> test                                  a test that was run
#   A <TAB> test <TAB> template                   start of one rendered template (may be empty)
#   C <TAB> test <TAB> template <TAB> text line   one line of that template's output
#   E <TAB> test <TAB> file <TAB> line <TAB> col <TAB> msg   the render stopped at {{ fail }} / {{ required }}
#   K <TAB> test <TAB> file <TAB> line <TAB> col <TAB> msg   the chart CRASHED there (nil pointer, wrong type, …); msg = the
#                                                 whole message on one line, places inside helpers included
#   X <TAB> test <TAB> message                    anything else the parser does not understand
# Format seen with helm-unittest v1.2.1 (lines start with tabs):
#   \t- COVT-3-7                     \t\tError: execution error at (chart/templates/x.txt:3:4): msg
#   \t\t\tTemplate:\tchart/templates/x.txt   \t\t\tActual:   \t\t\t\t<text line>
#   crash: \t\tError: chart/templates/x.txt:1:23, then lines WITHOUT a leading tab up to an empty line:
#   '  executing "chart/templates/x.txt" at <.Values.a.b>:' and '    nil pointer evaluating interface {}.b'.
#   crash on one line: \t\tError: template: chart/templates/x.txt:1:23: executing "chart/templates/x.txt" at <len .x>: error calling len: …
#   Only a place followed by such an "executing" line is a crash; anything else stays X (unknown).
# =============================================================================
BEGIN { cap = 0; test = ""; tpl = ""; crash = "" }
function crash_end(   part, n, f) {
  if (crash == "") return
  if (crash_msg !~ /^ *executing "/) print "X\t" test "\tError: " crash
  else { n = split(crash, part, ":"); f = part[1]; sub(/^.*\//, "", f); gsub(/\t/, " ", crash_msg)
         print "K\t" test "\t" f "\t" part[2] "\t" part[3] "\t" crash_msg }
  crash = ""
}
END { crash_end() }
{
  if (crash != "") {
    if ($0 != "" && substr($0, 1, 1) != "\t") { crash_msg = crash_msg (crash_msg == "" ? "" : " ") $0; next }
    crash_end()
  }
  if (cap) {
    if (substr($0, 1, 4) == "\t\t\t\t") { print "C\t" test "\t" tpl "\t" substr($0, 5); next }
    cap = 0
  }
  if ($0 ~ /^\t- COVT-[0-9]+-[0-9]+$/) { test = substr($0, 4); print "T\t" test; next }
  if ($0 ~ /^\t\t\tTemplate:\t/) { tpl = $0; sub(/^.*\//, "", tpl); next }
  if ($0 ~ /^\t\t\tActual:$/) { if (test == "" || tpl == "") { print "X\t" test "\tActual: without test/template"; next }
                                print "A\t" test "\t" tpl; cap = 1; next }
  if ($0 ~ /^\t\tError: execution error at \(/) {
    m = $0; sub(/^\t\tError: execution error at \(/, "", m)
    loc = m; sub(/\).*$/, "", loc); msg = m; sub(/^[^)]*\): ?/, "", msg)
    n = split(loc, part, ":"); f = part[1]; sub(/^.*\//, "", f)
    print "E\t" test "\t" f "\t" part[2] "\t" part[3] "\t" msg; next }
  if ($0 ~ /^\t\tError: [^ ]+\/templates\/[^ :]+:[0-9]+:[0-9]+$/) { crash = $0; sub(/^\t\tError: /, "", crash); crash_msg = ""; next }
  if ($0 ~ /^\t\tError: template: [^ ]+\/templates\/[^ :]+:[0-9]+:[0-9]+: executing "/) {
    m = $0; sub(/^\t\tError: template: /, "", m); loc = m; sub(/: executing ".*$/, "", loc); msg = substr(m, length(loc) + 3)
    n = split(loc, part, ":"); f = part[1]; sub(/^.*\//, "", f); gsub(/\t/, " ", msg)
    print "K\t" test "\t" f "\t" part[2] "\t" part[3] "\t" msg; next }
  # any other error, at test level (\t\tError: msg) or inside an assert (\t\t\tError: + message on the next
  # line, e.g. 'template "x" not exists or not selected in test suite'): something was not rendered
  if ($0 ~ /^\t\t\t?Error:/) { m = $0; sub(/^\t+/, "", m)
    if (m == "Error:" && (getline nx) > 0) { sub(/^\t+/, "", nx); m = m " " nx }
    print "X\t" test "\t" m; next }
  if ($0 ~ /Execution Error|^### Error/) { print "X\t" test "\t" $0; next }
  if ($0 ~ /^ PASS /) { print "X\t-\ta suite PASSED – every rewritten test must fail: " $0; next }
}
