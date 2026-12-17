# =============================================================================
# template-lines.awk – plan piece 4 (analyzer): what every line of one Helm template reads, and the conditions
# around it. BusyBox awk (CI tool image). Used by ci/scripts/analyze-pr.sh, one file at a time.
#
# Output (tab separated), in line order:
#   F <frame id> <open line> <kind> <keys> <includes> <vars> <norm text> <action text>   a block opens (if/with/range/define/block);
#                                                                          "else if"/"else with" repeat the F row of
#                                                                          the open block with their own condition
#   (V rows end with the line number of the assignment: a name can be assigned again further down)
#   D <frame id> <helper name>                                             the frame is a define "<name>"
#   E <frame id> <end line>                                                the block closes ({{ end }})
#   V <var> <keys> <includes> <vars>                                       $var := / = <expr> (range $k, $v := too)
#   K <doc> <kind> / N <doc> <name>                                        the Kubernetes object of YAML document <doc>
#                                                                          (documents are counted at each "---" line)
#   L <line> <frames> <keys> <includes> <vars> <struct> <norm text> <doc> <text>   one per line (text: trimmed)
#     frames   ids of the blocks open when the line starts, outermost first (";"); a header's own block is not one
#     keys     values keys read in the line's actions: .Values.a.b, $.Values, .global.Values, $root.Values -> a.b
#     includes helpers named by include/template in the line
#     vars     template variables read, with their field path ($pi.enabled -> pi.enabled); assigned ones excluded
#     struct   1 = no behaviour of its own: blank, a YAML/text comment, only end/else/comment actions
#     norm     the line without spaces, trim markers, indent/nindent, with every .Values spelling as .Values
#              (to find code that only moved)
# Strings in actions are blanked before keys are read: ".Values.namespace" in quotes is text, not a read.
# =============================================================================
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function add(list, x) { if (x == "") return list; if (index("," list ",", "," x ",")) return list; return list == "" ? x : list "," x }
function keys_of(a,    out, t, k) {
  out = ""; t = a
  while (match(t, /(\$root|\$|\.global)?\.Values(\.[A-Za-z0-9_]+)+/)) {
    k = substr(t, RSTART, RLENGTH); sub(/^.*\.Values\./, "", k); out = add(out, k); t = substr(t, RSTART + RLENGTH)
  }
  return out
}
function incl_of(a,    out, t, n) {
  out = ""; t = a
  while (match(t, /(include|template)[ \t]+"[^"]+"/)) {
    n = substr(t, RSTART, RLENGTH); sub(/^[a-z]+[ \t]+"/, "", n); sub(/"$/, "", n); out = add(out, n); t = substr(t, RSTART + RLENGTH)
  }
  return out
}
function vars_of(a, skip,    out, t, v) {
  out = ""; t = a
  while (match(t, /\$[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)*/)) {
    v = substr(t, RSTART + 1, RLENGTH - 1); t = substr(t, RSTART + RLENGTH)
    if (v ~ /^root(\.|$)/) continue
    if (index("," skip ",", "," v ",")) continue
    out = add(out, v)
  }
  return out
}
function norm(s) {
  gsub(/[ \t]/, "", s); gsub(/\{\{-/, "{{", s); gsub(/-\}\}/, "}}", s)
  gsub(/\|n?indent[0-9]+/, "", s)   # (the context root – $.Values, .global.Values – is normalised by the analyzer)
  return s
}
function text(s) { gsub(/\t/, " ", s); return trim(s) }
BEGIN { OFS = "\t"; depth = 0; incomment = 0; nf = 0; doc = 0 }
{
  line = $0; frames = ""
  if ($0 ~ /^---/) doc++
  if ($0 ~ /^kind:[ \t]*[A-Za-z]/) { kd = $0; sub(/^kind:[ \t]*/, "", kd); print "K", doc, text(kd) }
  if (!(doc in named) && $0 ~ /^  name:[ \t]*[^ \t]/) { nm = $0; sub(/^  name:[ \t]*/, "", nm); named[doc] = 1; print "N", doc, text(nm) }
  for (i = 1; i <= depth; i++) frames = frames (i > 1 ? ";" : "") stack[i]
  # comments {{/* ... */}} – also over several lines
  if (incomment) { if (index(line, "*/")) { sub(/^.*\*\/-?\}\}/, "", line); incomment = 0 } else { print "L", NR, frames, "", "", "", 1, "", doc, ""; next } }
  while (match(line, /\{\{-?[ \t]*\/\*/)) {
    pre = substr(line, 1, RSTART - 1); rest = substr(line, RSTART + RLENGTH)
    if (index(rest, "*/")) { sub(/^.*\*\/[ \t]*-?\}\}/, "", rest); line = pre rest } else { line = pre; incomment = 1; break }
  }
  lkeys = ""; lincl = ""; lvars = ""; behaviour = 0; outside = line
  t = line; n = 0
  while (match(t, /\{\{[^}]*\}\}/)) {
    raw = substr(t, RSTART, RLENGTH); t = substr(t, RSTART + RLENGTH); n++
    a = raw; sub(/^\{\{-?/, "", a); sub(/-?\}\}$/, "", a); a = trim(a)
    inc = incl_of(a)
    # get $pi "minImageVersion" / hasKey $pi "x" / index $v "x" / dig "a" ... $v: a field of a variable, named in a string
    lit = ""; tt = a
    while (match(tt, /(get|hasKey|index)[ \t]+\$[A-Za-z0-9_]+[ \t]+"[A-Za-z0-9_]+"/)) {
      g = substr(tt, RSTART, RLENGTH); tt = substr(tt, RSTART + RLENGTH)
      vn = g; sub(/^[a-zA-Z]+[ \t]+\$/, "", vn); sub(/[ \t].*$/, "", vn); fl = g; sub(/^.*"([^"]*)"$/, "&", fl); gsub(/^.*[ \t]"|"$/, "", fl)
      lit = add(lit, vn "." fl)
    }
    s = a; gsub(/"[^"]*"/, "\"\"", s); gsub(/`[^`]*`/, "\"\"", s)
    word = s; sub(/[ \t(].*$/, "", word)
    if (word == "end") { if (depth > 0) { print "E", stack[depth], NR; depth-- }; continue }
    if (word == "else") {
      c = s; sub(/^else[ \t]*/, "", c)
      if (c != "" && depth > 0) { k = keys_of(c); print "F", stack[depth], fline[stack[depth]], "else", k, incl_of(a), vars_of(c, ""), norm(raw), text(raw); lkeys = add(lkeys, k); lvars = add(lvars, vars_of(c, "")); lincl = add(lincl, inc); behaviour = 1 }
      continue
    }
    # assignments: $x := expr, $x = expr, range $k, $v := expr
    assigned = ""
    if (match(s, /\$[A-Za-z0-9_]+([ \t]*,[ \t]*\$[A-Za-z0-9_]+)?[ \t]*:?=/)) {
      lhs = substr(s, RSTART, RLENGTH); expr = substr(s, RSTART + RLENGTH); gsub(/[ \t:=]/, "", lhs); gsub(/\$/, "", lhs)
      # includes from the raw action (strings are blanked in s, and the helper name is a string)
      rexpr = a; if (match(rexpr, /\$[A-Za-z0-9_]+([ \t]*,[ \t]*\$[A-Za-z0-9_]+)?[ \t]*:?=/)) rexpr = substr(rexpr, RSTART + RLENGTH)
      m = split(lhs, names, ","); ek = keys_of(expr); ev = vars_of(expr, ""); ei = incl_of(rexpr)
      for (j = 1; j <= m; j++) { print "V", names[j], ek, ei, ev, NR; assigned = add(assigned, names[j]) }
    }
    k = keys_of(s); v = vars_of(s, assigned); split(lit, lits, ","); for (j in lits) if (lits[j] != "") v = add(v, lits[j])
    lkeys = add(lkeys, k); lvars = add(lvars, v); lincl = add(lincl, inc); behaviour = 1
    if (word == "if" || word == "with" || word == "range" || word == "define" || word == "block") {
      nf++; id = NR "." n; depth++; stack[depth] = id; fline[id] = NR
      c = s; sub(/^[a-z]+[ \t]*/, "", c)
      print "F", id, NR, word, keys_of(c), incl_of(a), vars_of(c, assigned), norm(raw), text(raw)
      if (word == "define" || word == "block") { dn = a; sub(/^[a-z]+[ \t]+"/, "", dn); sub(/".*$/, "", dn); print "D", id, dn }
    }
  }
  gsub(/\{\{[^}]*\}\}/, "", outside); outside = trim(outside)
  if (outside != "" && outside !~ /^#/) behaviour = 1
  if (outside ~ /^#/ && lkeys == "" && lincl == "" && lvars == "") behaviour = 0
  print "L", NR, frames, lkeys, lincl, lvars, (behaviour ? 0 : 1), norm(line), doc, text($0)
}
