# =============================================================================
# branch-norm.awk – D5b step 2: make two branch-coverage runs comparable (records from branch-raw.awk;
# the instrumented run must have its markers removed BEFORE this). Applied to BOTH runs in the same way.
#   C lines (rendered text):
#     - trailing whitespace removed: helm-unittest does not show it, but spaces that `| indent N` puts
#       before a marker are no longer trailing, so they would show up once the marker is removed
#     - lines left with no text are dropped: `| trim` and helm-unittest's trim of a whole template cannot
#       remove whitespace next to a marker, so a marker leaves an empty line behind
#     - random values masked like in the snapshots (render-profiles.sh): kubequery makes a new webhook
#       certificate on every render (tls.crt, tls.key, caBundle – the key line itself stays) and a
#       cluster name <tenant>-<unix time> when none is set (the two runs can be seconds apart)
#   E lines ({{ fail }}): the column is blanked – markers shift columns in the instrumented copy
#   K lines (chart crash): the columns are blanked, in the message too (places inside helpers); lines are kept
# Everything else – every character of every line with content, indentation included – is kept.
# =============================================================================
BEGIN { FS = OFS = "\t" }
$1 == "C" {
  sub(/[ \t]+$/, "", $4)
  if ($4 == "") next
  if ($4 ~ /^[ \t]*(tls\.crt|tls\.key|caBundle):/) sub(/:.*$/, ": <MASKED: random cert>", $4)
  while (match($4, /-1[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]([^0-9]|$)/))
    $4 = substr($4, 1, RSTART) "<unix time>" substr($4, RSTART + 11)
}
$1 == "E" { $5 = "" }
$1 == "K" { $5 = ""; r = $6; $6 = ""
  while (match(r, /\.(txt|tpl|yaml|yml):[0-9]+:[0-9]+/)) {
    p = substr(r, RSTART, RLENGTH); sub(/:[0-9]+$/, "", p); $6 = $6 substr(r, 1, RSTART - 1) p; r = substr(r, RSTART + RLENGTH) }
  $6 = $6 r
}
{ print }
