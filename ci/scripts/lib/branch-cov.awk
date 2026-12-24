# =============================================================================
# branch-cov.awk – D5b step 2: which side of every branch did the tests take?
# Input files (in this order):
#   1. branch table from branch-instrument.awk (id file line kind sides helper excluded sidelines end cond)
#   2. test map: COVT id <TAB> suite file <TAB> test name
#   3. records from branch-raw.awk of the INSTRUMENTED run (A / C / E lines are used)
# A render = the output of one template in one test. Markers in it, in output order:
#   @@COV:<id>:R@@ = block reached, @@COV:<id>:<side>@@ = that side taken.
#   Implicit side N (no side taken) = a reach followed by no side marker before the next reach of the
#   same block or the end of the render (also right for a range: each reach is one pass over the list).
# A render that stopped at {{ fail }} (E record) prints nothing; the fail line itself proves which side
# of every block around it was taken (innermost and all outer blocks of that file).
# A chart crash (K record: nil pointer, wrong type) proves NO side: a condition that crashed was never decided. Its
# test simply counts for nothing here – another test must take the side (never a false 100%).
# Output, one line per block:
#   id <TAB> reached(0/1) <TAB> seen sides <TAB> missing sides <TAB> first test per seen side ("1=suite: it|E=...")
#   plus "UNMAPPED <TAB> test <TAB> file:line" for a {{ fail }} line that is in no block (caller: error)
# -v bytest=<file> (optional, piece 5 validator): also write EVERY test that took each side there, one line per
#   block, side and test: id <TAB> side <TAB> test (COVT id). The normal output does not change.
# =============================================================================
BEGIN { FS = "\t" }
FILENAME == ARGV[1] {
  id = $1; ids[++nid] = id; file[id] = $2; sides[id] = $5; ex[id] = $7; sl[id] = $8; endl[id] = $9
  next }
FILENAME == ARGV[2] { tname[$1] = $2 ": \"" $3 "\""; next }
$1 == "A" { flush(); cur = $2 SUBSEP $3; curtest = $2; buf = ""; next }
$1 == "C" { buf = buf $4 "\n"; next }
$1 == "E" { flush(); fail_at($2, $3, $4, $5); next }
END {
  flush()
  for (k = 1; k <= nid; k++) {
    id = ids[k]; n = split(sides[id], sd, " "); seen = ""; miss = ""; by = ""
    for (j = 1; j <= n; j++) {
      s = sd[j]
      if ((id SUBSEP s) in hit) { seen = seen (seen == "" ? "" : " ") s; by = by (by == "" ? "" : "|") s "=" tname[hit[id, s]] }
      else miss = miss (miss == "" ? "" : " ") s
    }
    printf "%s\t%d\t%s\t%s\t%s\n", id, (id in reached), seen, miss, by
  }
}
function flush(   r, m, mk, id, s, p) {
  if (cur == "") return
  r = buf; delete open; delete had
  while (match(r, /@@COV:[0-9]+:[0-9A-Z]+@@/)) {
    mk = substr(r, RSTART + 6, RLENGTH - 8); r = substr(r, RSTART + RLENGTH)
    p = index(mk, ":"); id = substr(mk, 1, p - 1); s = substr(mk, p + 1)
    if (s == "R") { if ((id in open) && !had[id]) take(id, "N"); open[id] = 1; had[id] = 0; reached[id] = 1 }
    else { take(id, s); had[id] = 1 }
  }
  for (id in open) if (!had[id]) take(id, "N")
  cur = ""
}
function take(id, s) { if (!((id SUBSEP s) in hit)) hit[id, s] = curtest; all_(id, s, curtest) }
function all_(id, s, t) { if (bytest != "" && !((id SUBSEP s SUBSEP t) in allhit)) { allhit[id, s, t] = 1; printf "%s\t%s\t%s\n", id, s, t > bytest } }
# the render stopped at file:line:col (positions of the real file, from the base run) – every block of
# that file whose side contains that position was taken. A side runs from the action that opens it to
# the action that opens the next side, or to {{ end }}. pos() turns "line:col" into one number.
function fail_at(test, f, line, col,   k, id, n, j, st, nx, lab, base, found, here) {
  here = pos(line ":" col)
  sub(/\.txt$/, "", f)
  for (k = 1; k <= nid; k++) {
    id = ids[k]; base = file[id]; sub(/\.(yaml|yml|txt)$/, "", base)
    if (base != f || ex[id]) continue
    n = split(sl[id], st, " "); split(sides[id], lab, " ")
    for (j = 1; j <= n; j++) {
      nx = (j < n) ? st[j + 1] : endl[id]
      if (here > pos(st[j]) && here < pos(nx)) {
        reached[id] = 1; found = 1; if (!((id SUBSEP lab[j]) in hit)) hit[id, lab[j]] = test; all_(id, lab[j], test) }
    }
  }
  if (!found) printf "UNMAPPED\t%s\t%s:%s:%s\n", test, f, line, col
}
function pos(lc,   a) { split(lc, a, ":"); return a[1] * 100000 + a[2] }
