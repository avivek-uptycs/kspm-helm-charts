# =============================================================================
# mutate.awk – D5b step 3 (mutation testing): list every small deliberate break ("mutant") of one Helm
# template file (mode=list), or write the file with ONE mutant applied (mode=apply).
#
# A mutant = replace `len` bytes at byte offset `off` of the file by `repl`. Kinds:
#   cond-true / cond-false  {{ if X }} / {{ else if X }}  -> X replaced by true / false
#   with-empty              {{ with X }}                  -> with ""        (block skipped)
#   with-always             {{ with X }} -> with (X) | default (dict "mut" "mut") (block runs when X is empty;
#                           same as before when X is set) – ONLY with -v always=1 (piece 5 validator: the
#                           "condition forced true" break of a changed with; coverage numbers do not use it)
#   range-empty             {{ range [$k, $v :=] X }}     -> X replaced by list (loop runs 0 times)
#   op                      eq<->ne, gt->ge, ge->gt, lt->le, le->lt, and<->or (function words only)
#   not-drop                (not X) -> (X)
#   pipe-drop               | default D, | quote, | trim, | required .., | lower ...  -> stage removed
#   call-drop               default D V / required "m" V   (prefix form)       -> V
#   string                  "x" -> "x-mut" ("" -> "mut"); not include/template/define names
#   number                  N -> N+1 (nindent/indent N -> N+2)
#   bool                    true <-> false (literal inside an action)
#   line-delete             a whole line with only plain text or output actions ({{ .x }}, no if/end...)
#   value                   plain text line `key: scalar` -> scalar changed (string-mut, N+1, bool flipped)
#   doc-delete              (blob files only) a whole YAML document removed
# blob=1 (big fixed-content files, e.g. 19 compliance rules): plain lines get only doc-delete and value mutants
# of `kind:` and metadata `  name:` – per object, not per line (agreed design B); actions are mutated as usual.
# Nothing inside {{/* comments */}}. Mutants in helpers listed in `dead` (no template calls them) are
# not listed: that code never runs (step 2 reports it as NOT REACHED).
#
# Variables (awk -v): file = name shown in the report; dead = space-separated dead helper names; always=1 adds
#   with-always mutants;
#   mode = list | apply; for apply: off, len (numbers) and env MUT_REPL / MUT_ORIG (escaped as in the list;
#   env, not -v, so awk does no escape processing). apply exits 4 when the file at off does not hold MUT_ORIG.
# list output, one line per mutant (TAB separated; text fields have \t \n \\ escaped):
#   file  line  col  off  len  kind  helper  repl ("-" = removed)  original  line-text(trimmed)
# Exit 3 with a message on anything it does not understand (same rules as branch-instrument.awk).
# =============================================================================
BEGIN {
  RS = "\001"; n_dead = split(dead, dl, " "); for (i = 1; i <= n_dead; i++) isdead[dl[i]] = 1
  OPS["eq"] = "ne"; OPS["ne"] = "eq"; OPS["gt"] = "ge"; OPS["ge"] = "gt"; OPS["lt"] = "le"; OPS["le"] = "lt"
  OPS["and"] = "or"; OPS["or"] = "and"
  split("default quote squote trim trimSuffix trimPrefix lower upper b64enc toString required int atoi replace trunc", pd, " ")
  for (i in pd) PIPEDROP[pd[i]] = 1
}
{ s = $0 }
END {
  if (mode == "apply") {                                  # refuse when the bytes at off are not the listed original
    if (substr(s, off, len) != unesc(ENVIRON["MUT_ORIG"])) { printf "mutate: %s: offset %d does not hold the listed original text\n", file, off > "/dev/stderr"; exit 4 }
    printf "%s%s%s", substr(s, 1, off - 1), unesc(ENVIRON["MUT_REPL"]), substr(s, off + len); exit 0 }
  if (s == "") exit 0
  L = length(s); pos = 1; line = 1; col = 1; depth = 0; helper = "-"
  # pass 1: actions (with byte offsets), helper context per action, lines that hold control actions
  while (pos <= L) {
    rest = substr(s, pos); p = index(rest, "{{")
    if (p == 0) break
    advance(substr(rest, 1, p - 1)); apos = pos + p - 1; aline = line; acol = col
    a = substr(rest, p)
    if (a ~ /^\{\{-?[ \t\n]*\/\*/) {
      c = index(a, "*/"); if (c == 0) die("unclosed comment")
      e = index(substr(a, c), "}}"); if (e == 0) die("unclosed comment action")
      act = substr(a, 1, c + e); mark_lines(aline, act, 1)
      advance(act); pos = apos + length(act); continue
    }
    e = index(a, "}}"); if (e == 0) die("unclosed action")
    act = substr(a, 1, e + 1)
    if (index(substr(act, 3), "{{") > 0) die("action contains {{ (not supported): " act)
    inner = act; sub(/^\{\{-?[ \t\n]*/, "", inner); sub(/[ \t\n]*-?\}\}$/, "", inner)
    kw = inner; sub(/[ \t\n(].*$/, "", kw)
    ctl = (kw ~ /^(if|else|with|range|end|define|block|template)$/ || index(act, "\n") > 0 || inner ~ /^\$[A-Za-z0-9_]*[ \t]*:?=/)
    mark_lines(aline, act, ctl)
    if (kw == "define") {
      d = inner; sub(/^define[ \t]+"/, "", d); sub(/".*$/, "", d)
      depth++; type[depth] = "define"; saved[depth] = helper; helper = d
    } else if (kw == "if" || kw == "with" || kw == "range") { depth++; type[depth] = kw }
    else if (kw == "end") { if (depth == 0) die("end without a block at line " aline); if (type[depth] == "define") helper = saved[depth]; depth-- }
    if (!(helper in isdead) && kw != "define") action_mutants(act, apos, aline, acol, inner, kw)
    advance(act); pos = apos + length(act); hend[line] = helper
  }
  if (depth != 0) die("unbalanced blocks: " depth " not closed")
  # pass 2: plain-text lines (helper context = the helper open at the start of the line)
  n = split(s, ln, "\n"); off = 1; ds = 0
  for (k = 1; k <= n; k++) {
    t = ln[k]; full = t "\n"; if (k == n) full = t
    plain = (t ~ /[^ \t]/ && !(k in ctl_line) && !(k in out_line) && !(t ~ /^[ \t]*#/))
    if (blob) {
      # big fixed-content file (agreed design B): per object only – delete the whole document, change its
      # kind, rename it (metadata.name). A document = a run of plain lines up to a --- line or an action line.
      if (!(k in ctl_line) && !(k in out_line) && t !~ /^---[ \t]*$/) {   # blank and comment lines stay in the document
        if (!ds && !plain) { off += length(t) + 1; continue }
        if (!ds) { ds = k; doff = off; dtext = ""; dkind = "?"; dname = "?" }
        dtext = dtext full
        if (t ~ /^kind:[ \t]/) { dkind = t; sub(/^kind:[ \t]*/, "", dkind); value_mutant(t, k, off) }
        if (t ~ /^  name:[ \t]/) { dname = t; sub(/^  name:[ \t]*/, "", dname); value_mutant(t, k, off) }
      } else doc_end()
    } else if (plain || (k in out_line && !(k in ctl_line) && t !~ /^[ \t]*#/)) {
      if (!(cur_helper_at(k) in isdead)) {
        if (k < n || t != "") emit(k, 1, off, length(full), "line-delete", cur_helper_at(k), "", full, t)
        if (plain) value_mutant(t, k, off)
      }
    }
    off += length(t) + 1
  }
  if (blob) doc_end()
}
function doc_end() {
  if (!ds) return
  emit(ds, 1, doff, length(dtext), "doc-delete", "-", "", dtext, "document kind=" dkind " name=" dname)
  ds = 0
}
# remember per line whether a control (ctl_line) or output-only (out_line) action is on it
function mark_lines(l0, act, isctl,   nl, j) {
  nl = gsub(/\n/, "\n", act)
  for (j = l0; j <= l0 + nl; j++) { if (isctl) ctl_line[j] = 1; else out_line[j] = 1 }
}
# helper in force on a plain-text line k = the helper after the last action on an earlier line
function cur_helper_at(k,   j) { for (j = k - 1; j >= 1; j--) if (j in hend) return hend[j]; return "-" }

function action_mutants(act, apos, aline, acol, inner, kw,   m, cs, ce, cond, cpos, r, rl, q) {
  # condition span: after "{{- [else ]if|with|range " up to the trailing whitespace before -}}
  if (kw == "if" || kw == "with" || kw == "range" || (kw == "else" && inner ~ /^else[ \t\n]+if[ \t\n(]/)) {
    match(act, /^\{\{-?[ \t\n]*(else[ \t\n]+)?(if|with|range)[ \t\n]+/); cs = RLENGTH + 1
    match(act, /[ \t\n]*-?\}\}$/); ce = RSTART
    cond = substr(act, cs, ce - cs); cpos = apos + cs - 1
    if (kw == "with") {
      emit(aline, acol, cpos, length(cond), "with-empty", helper, "\"\"", cond, act)
      if (always) {                                       # block forced to run when X is empty; X itself kept
        q = index(cond, ":=")
        if (q > 0) { r = substr(cond, q + 2); rl = match(r, /[^ \t\n]/); r = substr(r, rl)
                     emit(aline, acol, cpos + q + 1 + rl - 1, length(r), "with-always", helper, "(" r ") | default (dict \"mut\" \"mut\")", r, act) }
        else emit(aline, acol, cpos, length(cond), "with-always", helper, "(" cond ") | default (dict \"mut\" \"mut\")", cond, act)
      }
    }
    else if (kw == "range") {
      q = index(cond, ":=")
      if (q > 0) { r = substr(cond, q + 2); rl = match(r, /[^ \t\n]/); emit(aline, acol, cpos + q + 1 + rl - 1, length(r) - rl + 1, "range-empty", helper, "list", substr(r, rl), act) }
      else emit(aline, acol, cpos, length(cond), "range-empty", helper, "list", cond, act)
    } else {
      emit(aline, acol, cpos, length(cond), "cond-true", helper, "true", cond, act)
      emit(aline, acol, cpos, length(cond), "cond-false", helper, "false", cond, act)
    }
  }
  words(act, apos, aline, acol)
}
# scan an action for function words, literals and pipe stages (outside strings)
function words(act, apos, aline, acol,   i, ch, prev, w, ws, q, qs, lastw, j, st, d, k, nx, lit, beg, ai, a2) {
  i = 3; if (substr(act, 3, 1) == "-") i = 4
  lastw = ""; prev = " "
  while (i <= length(act) - 2) {
    ch = substr(act, i, 1)
    if (ch == "\"" || ch == "`") {                       # string literal
      qs = i; q = ch; i++
      while (i <= length(act) && substr(act, i, 1) != q) { if (q == "\"" && substr(act, i, 1) == "\\") i++; i++ }
      lit = substr(act, qs, i - qs + 1)
      if (lastw !~ /^(include|template|define)$/ && q == "\"") {
        if (lit == "\"\"") emit(aline, acol, apos + qs - 1, 2, "string", helper, "\"mut\"", lit, act)
        else emit(aline, acol, apos + qs - 1, length(lit), "string", helper, substr(lit, 1, length(lit) - 1) "-mut\"", lit, act)
      }
      lastw = "\"str"; prev = q; i++; continue
    }
    if (ch ~ /[A-Za-z_]/ && prev !~ /[.$A-Za-z0-9_]/) {  # a bare word (function name, keyword, true/false)
      ws = i; while (i <= length(act) && substr(act, i, 1) ~ /[A-Za-z0-9_]/) i++
      w = substr(act, ws, i - ws); nx = substr(act, i, 1)
      if (nx != "." ) {
        if (w in OPS) emit(aline, acol, apos + ws - 1, length(w), "op", helper, OPS[w], w, act)
        else if (w == "not") { k = i; while (substr(act, k, 1) ~ /[ \t\n]/) k++; emit(aline, acol, apos + ws - 1, k - ws, "not-drop", helper, "", substr(act, ws, k - ws), act) }
        else if (w == "true" || w == "false") emit(aline, acol, apos + ws - 1, length(w), "bool", helper, (w == "true" ? "false" : "true"), w, act)
        else if ((w == "default" || w == "required") && lastw != "|") {
          a2 = arg_end(act, i)                              # end of the first argument
          if (a2 > 0) { k = a2; while (substr(act, k, 1) ~ /[ \t\n]/) k++
            if (substr(act, k, 1) !~ /[)|-]/ && k < length(act) - 1) emit(aline, acol, apos + ws - 1, k - ws, "call-drop", helper, "", substr(act, ws, k - ws), act) }
        }
        if (lastw == "|" && (w in PIPEDROP)) {            # | w args...  -> removed (up to next | or ) at this depth)
          st = pipe_start; k = i; d = 0; q = 0
          while (k <= length(act) - 2) { ch = substr(act, k, 1)
            if (q) { if (ch == "\\") k++; else if (ch == "\"") q = 0 }
            else if (ch == "\"") q = 1; else if (ch == "(") d++
            else if (ch == ")") { if (d == 0) break; d-- }
            else if (ch == "|" && d == 0) break
            else if (ch == "-" && substr(act, k, 3) ~ /^-\}\}/) break
            k++ }
          while (k - 1 > st && substr(act, k - 1, 1) ~ /[ \t\n]/) k--
          emit(aline, acol, apos + st - 1, k - st, "pipe-drop", helper, "", substr(act, st, k - st), act)
        }
      }
      lastw = w; prev = "a"; continue
    }
    if (ch ~ /[0-9]/ && prev !~ /[.$A-Za-z0-9_]/) {      # number literal
      ws = i; while (substr(act, i, 1) ~ /[0-9]/) i++
      if (substr(act, i, 1) !~ /[.A-Za-z_]/) {
        w = substr(act, ws, i - ws)
        emit(aline, acol, apos + ws - 1, length(w), "number", helper, (lastw ~ /^n?indent$/ ? w + 2 : w + 1), w, act)
      }
      lastw = "num"; prev = "0"; continue
    }
    if (ch == "|") { pipe_start = i; lastw = "|" }
    else if (ch !~ /[ \t\n]/) lastw = ch
    prev = ch; i++
  }
}
# position just after one argument starting at/after i (string, ( ... ), or bare token); 0 if none
function arg_end(act, i,   ch, d, q) {
  while (substr(act, i, 1) ~ /[ \t\n]/) i++
  ch = substr(act, i, 1)
  if (ch == "\"") { i++; while (i <= length(act) && substr(act, i, 1) != "\"") { if (substr(act, i, 1) == "\\") i++; i++ } return i + 1 }
  if (ch == "(") { d = 0; q = 0
    while (i <= length(act)) { ch = substr(act, i, 1)
      if (q) { if (ch == "\\") i++; else if (ch == "\"") q = 0 }
      else if (ch == "\"") q = 1; else if (ch == "(") d++; else if (ch == ")") { d--; if (d == 0) return i + 1 }
      i++ }
    return 0 }
  if (ch == ")" || ch == "|" || ch == "}" ) return 0
  while (i <= length(act) && substr(act, i, 1) !~ /[ \t\n)|]/) i++
  return i
}
# plain YAML line `key: scalar` -> change the scalar
function value_mutant(t, k, off,   m, pre, v, nv, vs) {
  if (!match(t, /^[ \t]*(- )?[A-Za-z0-9_.\/"-]+:[ \t]+/)) return
  pre = substr(t, 1, RLENGTH); v = substr(t, RLENGTH + 1); sub(/[ \t]+$/, "", v)
  if (v == "" || v ~ /^[|>{\[&*!#]/) return
  if (v == "true") nv = "false"; else if (v == "false") nv = "true"
  else if (v ~ /^[0-9]+$/) nv = v + 1
  else if (v ~ /^".*"$/) nv = substr(v, 1, length(v) - 1) "-mut\""
  else if (v ~ /^'.*'$/) nv = substr(v, 1, length(v) - 1) "-mut'"
  else nv = v "-mut"
  emit(k, length(pre) + 1, off + length(pre), length(v), "value", cur_helper_at(k), nv, v, t)
}
function emit(l, c, o, n, kind, h, repl, orig, ctx) {
  ctx2 = ctx; gsub(/^[ \t]+|[ \t]+$/, "", ctx2)
  printf "%s\t%d\t%d\t%d\t%d\t%s\t%s\t%s\t%s\t%s\n", file, l, c, o, n, kind, h, (repl == "" ? "-" : esc(repl)), esc(orig), esc(ctx2)
}
function esc(t) { gsub(/\\/, "\\\\", t); gsub(/\t/, "\\t", t); gsub(/\n/, "\\n", t); return t }
function advance(t,   n, k) {
  n = gsub(/\n/, "\n", t)
  if (n == 0) { col += length(t); return }
  line += n; k = length(t); while (substr(t, k, 1) != "\n") k--; col = length(t) - k + 1
}
function die(m) { printf "mutate: %s: %s\n", file, m > "/dev/stderr"; exit 3 }
function unesc(t,   r, i, c) {                             # reverse of esc()
  r = ""
  for (i = 1; i <= length(t); i++) { c = substr(t, i, 1)
    if (c == "\\" && i < length(t)) { i++; c = substr(t, i, 1); r = r (c == "n" ? "\n" : c == "t" ? "\t" : c) }
    else r = r c }
  return r
}
