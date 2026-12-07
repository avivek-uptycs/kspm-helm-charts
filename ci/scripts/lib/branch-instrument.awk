# =============================================================================
# branch-instrument.awk – D5b step 2 (branch coverage): find every branch of one Helm template file
# and (mode=instrument) write a copy of the file with coverage markers in it.
#
# A branch = one {{ if }} / {{ with }} / {{ range }} block with its {{ else if }} / {{ else }} parts.
# Markers are plain text the template prints, so they show up in the rendered output:
#   @@COV:<id>:R@@   printed when the block is REACHED (right before the {{ if }} action)
#   @@COV:<id>:<n>@@ printed at the start of side n (1 = if/with/range body, 2.. = else if, E = else)
# "Not taken" (no else block) = reached, but no side marker before the next reach / end of output.
#
# Accuracy rules (the caller checks them: rendered output with markers removed must be identical):
#   - a marker copies the whitespace trim of the action next to it ({{- / -}}), so removing the
#     marker text gives back exactly the original output
#   - no markers inside helpers listed in `exclude` (their output is used as a VALUE, e.g.
#     eq (include "x" .) "true" – a marker would change the value and so the chart's behaviour)
#   - nothing else in the file changes: the file is read whole (RS=\001) and written back byte by byte
#
# Variables (awk -v): file  = name shown in the report (e.g. daemonset.yaml)
#                     first = first branch id to use (ids are unique across the chart)
#                     exclude = space-separated helper (define) names not to instrument
#                     mode  = instrument (print the new file) | list (print nothing)
#                     calls = (optional) file to APPEND helper calls to (see record_calls)
#                     table = file to APPEND the branch table to, one line per branch:
#   id <TAB> file <TAB> line <TAB> kind <TAB> sides <TAB> helper <TAB> excluded(0/1) <TAB> side start lines <TAB> end line <TAB> condition
#   sides = side labels in order, e.g. "1 2 E" or "1 N" (N = implicit: no side taken)
#   side starts = line:column of the action that opens each side ("3:1 5:1 9:1"; N has none);
#   end = line:column of its {{ end }} (columns let a {{ fail }} on the same line as its if be placed)
# Exit 3 with a message on anything it does not understand (unbalanced blocks, unclosed action).
# =============================================================================
BEGIN { RS = "\001"; n_ex = split(exclude, ex_list, " "); for (i = 1; i <= n_ex; i++) ex[ex_list[i]] = 1 }
{ s = $0 }
END {
  if (s == "") exit 0
  out = ""; pos = 1; line = 1; col = 1; id = first - 1; depth = 0; helper = "-"; skip_depth = 0
  L = length(s)
  while (pos <= L) {
    rest = substr(s, pos)
    p = index(rest, "{{")
    if (p == 0) { out = out rest; break }
    text = substr(rest, 1, p - 1)
    advance(text); at = line ":" col                        # where this action starts (line:column)
    a = substr(rest, p)                                     # starts with {{
    # comment {{/* ... */}} or {{- /* ... */ -}}: may span lines and contain {{ }}
    if (a ~ /^\{\{-?[ \t\n]*\/\*/) {
      c = index(a, "*/"); if (c == 0) die("unclosed comment")
      e = index(substr(a, c), "}}"); if (e == 0) die("unclosed comment action")
      act = substr(a, 1, c + e)
      out = out text act; advance(act); pos += p - 1 + length(act); continue
    }
    e = index(a, "}}"); if (e == 0) die("unclosed action")
    act = substr(a, 1, e + 1)
    if (index(substr(act, 3), "{{") > 0) die("action contains {{ (not supported): " act)
    lt = (act ~ /^\{\{-/); rt = (act ~ /-\}\}$/)
    inner = act; sub(/^\{\{-?/, "", inner); sub(/-?\}\}$/, "", inner)
    gsub(/^[ \t\n]+|[ \t\n]+$/, "", inner)
    kw = inner; sub(/[ \t\n(].*$/, "", kw)
    pre = ""; post = ""
    if (calls != "") record_calls(inner)
    if (kw == "define") {
      d = inner; sub(/^define[ \t]+"/, "", d); sub(/".*$/, "", d)
      depth++; type[depth] = "define"; saved_helper[depth] = helper; helper = d
      if (d in ex) skip_depth++
      ex_here[depth] = (d in ex)
    } else if (kw == "if" || kw == "with" || kw == "range") {
      id++; depth++; type[depth] = kw; bid[depth] = id; nsides[depth] = 1; has_else[depth] = 0
      b_file[id] = file; b_line[id] = line; b_kind[id] = kw; b_helper[id] = helper
      b_ex[id] = (skip_depth > 0); b_cond[id] = inner; b_sides[id] = "1"; b_sl[id] = at
      ex_here[depth] = 0
      if (!b_ex[id]) { pre = mark(id, "R", lt, 0); post = mark(id, "1", 0, rt) }
      order[++nb] = id
    } else if (kw == "else") {
      if (depth == 0 || type[depth] == "define") die("else outside a block at line " line)
      i = bid[depth]
      if (inner ~ /^else[ \t\n]+(if|with)[ \t\n(]/) { nsides[depth]++; lab = nsides[depth] }
      else if (inner == "else") { lab = "E"; has_else[depth] = 1 }
      else die("unknown else form at line " line ": " act)
      b_sides[i] = b_sides[i] " " lab; b_sl[i] = b_sl[i] " " at
      if (!b_ex[i]) post = mark(i, lab, 0, rt)
    } else if (kw == "end") {
      if (depth == 0) die("end without a block at line " line)
      if (type[depth] == "define") { if (ex_here[depth]) skip_depth--; helper = saved_helper[depth] }
      else { if (!has_else[depth]) b_sides[bid[depth]] = b_sides[bid[depth]] " N"; b_end[bid[depth]] = at }
      depth--
    } else if (kw == "block") die("{{ block }} is not supported (line " line ")")
    else if (kw == "break" || kw == "continue") die("{{ " kw " }} is not supported (line " line ")")
    out = out text pre act post
    advance(act); pos += p - 1 + length(act)
  }
  if (depth != 0) die("unbalanced blocks: " depth " not closed")
  for (k = 1; k <= nb; k++) {
    i = order[k]; cond = b_cond[i]; gsub(/[\t\n]+/, " ", cond)
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", i, b_file[i], b_line[i], b_kind[i], b_sides[i], b_helper[i], b_ex[i], b_sl[i], b_end[i], cond >> table
  }
  if (mode == "instrument") printf "%s", out
}
# calls file: "helper <TAB> called helper <TAB> use" for every include/template in an action.
# use = print: the action only prints the helper's output ({{ include "x" . }}, optionally piped to
#       nindent / indent / trim); a marker inside it ends up in the output, which is what we want
#       value: anything else (inside ( ), compared with eq, assigned to a variable, piped to fromYaml,
#       quote, ...): a marker would change the value -> the helper must not get markers
function record_calls(inner,   r, k, nm, use, first_ok) {
  first_ok = (inner ~ /^(include|template)[ \t]+"[^"]+"/) && print_only_pipeline(inner)
  r = inner; k = 0
  while (match(r, /(include|template)[ \t]+"[^"]+"/)) {
    nm = substr(r, RSTART, RLENGTH); sub(/^(include|template)[ \t]+"/, "", nm); sub(/"$/, "", nm)
    k++; use = (k == 1 && first_ok) ? "print" : "value"
    printf "%s\t%s\t%s\n", helper, nm, use >> calls
    r = substr(r, RSTART + RLENGTH)
  }
}
# 1 when every pipe stage after the first command is nindent N / indent N / trim. Only "|" outside
# ( ) and "..." splits stages: include "x" (dict "a" (.b | default 1)) | nindent 2 has one stage.
function print_only_pipeline(t,   i, ch, d, q, n, st, cur) {
  d = 0; q = 0; n = 0; cur = ""
  for (i = 1; i <= length(t); i++) {
    ch = substr(t, i, 1)
    if (q) { if (ch == "\\") { cur = cur ch substr(t, i + 1, 1); i++; continue } if (ch == "\"") q = 0; cur = cur ch; continue }
    if (ch == "\"") q = 1
    else if (ch == "(") d++
    else if (ch == ")") d--
    else if (ch == "|" && d == 0) { st[++n] = cur; cur = ""; continue }
    cur = cur ch
  }
  st[++n] = cur
  for (i = 2; i <= n; i++) if (st[i] !~ /^[ \t]*(nindent[ \t]+[0-9]+|indent[ \t]+[0-9]+|trim)[ \t]*$/) return 0
  return 1
}
function count_nl(t,   n) { n = gsub(/\n/, "\n", t); return n }
# move line and col (1-based column of the next character) past the text t
function advance(t,   n, k) {
  n = count_nl(t)
  if (n == 0) { col += length(t); return }
  line += n; k = length(t); while (substr(t, k, 1) != "\n") k--; col = length(t) - k + 1
}
# a marker action: copies the left trim of the action it stands before (lt) or the right trim of the
# action it follows (rt), so whitespace around the original action is trimmed exactly as before
function mark(i, side, lt, rt) { return "{{" (lt ? "- " : " ") "\"@@COV:" i ":" side "@@\"" (rt ? " -" : " ") "}}" }
function die(m) { printf "branch-instrument: %s: %s\n", file, m > "/dev/stderr"; exit 3 }
