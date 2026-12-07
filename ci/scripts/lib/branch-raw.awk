# =============================================================================
# branch-raw.awk – D5b step 2: read the output of `helm unittest` on a branch-coverage copy (every test
# rewritten to one matchRegexRaw per template that never matches, so every test FAILS and prints the
# raw rendered text of every template under "Actual:").
# Prints one record per line:
#   T <TAB> test                                  a test that was run
#   A <TAB> test <TAB> template                   start of one rendered template (may be empty)
#   C <TAB> test <TAB> template <TAB> text line   one line of that template's output
#   E <TAB> test <TAB> file <TAB> line <TAB> col <TAB> msg   the render stopped at {{ fail }} / {{ required }}
#   X <TAB> test <TAB> message                    anything else the parser does not understand
# Format seen with helm-unittest v1.2.1 (lines start with tabs):
#   \t- COVT-3-7                     \t\tError: execution error at (chart/templates/x.txt:3:4): msg
#   \t\t\tTemplate:\tchart/templates/x.txt   \t\t\tActual:   \t\t\t\t<text line>
# =============================================================================
BEGIN { cap = 0; test = ""; tpl = "" }
{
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
  # any other error, at test level (\t\tError: msg) or inside an assert (\t\t\tError: + message on the next
  # line, e.g. 'template "x" not exists or not selected in test suite'): something was not rendered
  if ($0 ~ /^\t\t\t?Error:/) { m = $0; sub(/^\t+/, "", m)
    if (m == "Error:" && (getline nx) > 0) { sub(/^\t+/, "", nx); m = m " " nx }
    print "X\t" test "\t" m; next }
  if ($0 ~ /Execution Error|^### Error/) { print "X\t" test "\t" $0; next }
  if ($0 ~ /^ PASS /) { print "X\t-\ta suite PASSED – every rewritten test must fail: " $0; next }
}
