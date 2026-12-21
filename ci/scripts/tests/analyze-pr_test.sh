#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/analyze-pr.sh (plan piece 4 – which BEHAVIOUR does a chart PR change?) and its template
# reader ci/scripts/lib/template-lines.awk.
#
# The "customer" is the test writer of pieces 5-7 (and the QA lead reading the PR report): it gets the list of
# charts, keys and the feature a PR changes, and writes tests for exactly those – a missed key means an untested
# change, an extra key means wasted or misleading tests, a silently guessed feature means tests filed under the
# wrong feature. So every rule is checked both ways (what must be listed AND what must not be), and every answer
# must carry its reason.
#
# Offline and fast: each test builds a small chart "app" before and after the PR in a temp folder:
#   values.yaml: name, namespace, feat.enabled, list   templates/cm.yaml reads name + namespace
#   templates/_helpers.tpl: define "app.ns" reads namespace
#   catalog: app.ns "Namespace handling" [namespace], app.meta "Metadata labels" [name]
#
# Run (from the repo root, inside the CI tool image):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/analyze-pr_test.sh            # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of analyze-pr.sh> / RUN_AWK=<copy of template-lines.awk> run the tests against that copy
# (used by analyze-pr_breaks.sh).
# Each test: Situation, Expect (+ why), Repro.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/analyze-pr.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/analyze-pr.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-analyze-pr.sh}")
ANALYZE_AWK=$(cd "$(dirname "${RUN_AWK:-ci/scripts/lib/template-lines.awk}")" && pwd)/$(basename "${RUN_AWK:-template-lines.awk}")
export ANALYZE_AWK
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()

# ---------------------------------------------------------------- fixture ---
base() {  # base <dir>: the chart before the PR
  local c=$1/charts/app; mkdir -p "$c/templates" "$c/tests"
  printf 'apiVersion: v2\nname: app\nversion: 0.1.0\n' > "$c/Chart.yaml"
  printf 'name: demo\nnamespace: ns1\nfeat:\n  enabled: false\nlist: [a]\n' > "$c/values.yaml"
  printf 'name: demo\n' > "$c/gke-values.yaml"
  cat > "$c/templates/cm.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .Values.name }}
  namespace: {{ .Values.namespace }}
data:
  x: "1"
{{- if .Values.feat.enabled }}
  t: fixed
  items:
  -
    name: x
{{- end }}
EOF
  cat > "$c/templates/_helpers.tpl" <<'EOF'
{{- define "app.ns" -}}
namespace: {{ .Values.namespace }}
{{- end }}
EOF
  printf 'tests: []\n' > "$c/tests/a_test.yaml"
}
CAT0='[{"id":"app.ns","chart":"app","title":"Namespace handling","values":["namespace"]},{"id":"app.meta","chart":"app","title":"Metadata labels","values":["name"]}]'

# ---------------------------------------------------------------- helpers ---
ERR=""; OUT=""; RC=""
fail_if() { ERR+="  - $1"$'\n'; }
an() {  # an [args...]: run the analyzer on $B $A (or the given args); OUT, RC
  printf '%s' "$CAT" > "$T/catalog.json"; printf '%s' "$TEXT" > "$T/pr.txt"
  OUT=$(ANALYZER_CATALOG="$T/catalog.json" ANALYZER_PR_TEXT="$T/pr.txt" "$SCRIPT" "$@" 2>"$T/err"); RC=$?
  [ "$RC" = 0 ] || OUT+=$'\n'"(stderr) $(cat "$T/err")"
}
run() { an "$B" "$A"; [ "$RC" = 0 ] || fail_if "analyzer must exit 0, got $RC: $(head -3 "$T/err")"; }
want() {  # want <jq expr> <expected compact json> <why>
  local got; got=$(jq -c "$1" <<<"$OUT" 2>/dev/null)
  [ "$got" = "$2" ] || fail_if "$1 must be $2 ($3), got ${got:-<no json>}"
}
edit() { cat > "$A/charts/app/$1"; }                 # edit <file> <<EOF: the file after the PR
addto() { printf '%s\n' "$2" >> "$A/charts/app/$1"; }  # addto <file> <line>
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; T=$(mktemp -d); B=$T/before; A=$T/after; base "$B"; base "$A"; CAT=$CAT0; TEXT=""
  "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output:"; jq -c '{charts, values_keys, profile_keys, undeclared_keys, feature, feature_candidates}' <<<"$OUT" 2>/dev/null | sed 's/^/    | /' || head -5 <<<"$OUT" | sed 's/^/    | /'
  fi
  rm -rf "$T"
}
R="ci/scripts/analyze-pr.sh <before> <after>"

# ================================================================ CHARTS ===

# Situation: called without two folders. Expect: usage, exit 2 (a caller mistake must never read as "no change").
test_usage() { an "$B"; [ "$RC" = 2 ] || fail_if "one argument must exit 2, got $RC"; an "$B" "$T/missing"; [ "$RC" = 2 ] || fail_if "a missing folder must exit 2, got $RC"; }
t "[usage] missing or wrong folder -> exit 2" "$R (one argument)" test_usage

# Situation: only Chart.yaml version + icon, a test file and a README change. Expect: no chart changed (metadata
# only is recorded apart with its keys) – tests/ and *.md are not chart behaviour.
test_metadata_only() {
  printf 'apiVersion: v2\nname: app\nversion: 0.2.0\nicon: https://x/i.png\n' > "$A/charts/app/Chart.yaml"
  addto tests/a_test.yaml '# more'; echo doc > "$A/charts/app/README.md"
  run; want .charts '[]' "version/icon only is not behaviour"; want .metadata_only '{"app":["icon","version"]}' "recorded as metadata"
  want '.explain.metadata_only.app | test("metadata")' true "metadata-only explained"
}
t "[charts] Chart.yaml version+icon, tests/, README -> no chart, metadata_only recorded" "$R" test_metadata_only

# Situation: Chart.yaml gets a dependency (not metadata). Expect: the chart IS changed.
test_chart_dependency() {
  printf 'apiVersion: v2\nname: app\nversion: 0.2.0\ndependencies:\n  - name: x\n    version: 1.0.0\n' > "$A/charts/app/Chart.yaml"
  run; want .charts '["app"]' "a dependency changes what is installed"; want .metadata_only '{}' "not metadata only"
}
t "[charts][neg] Chart.yaml dependency added -> chart counted (not metadata only)" "$R" test_chart_dependency

# Situation: the PR creates chart "new". Expect: chart listed, NO keys (every key is new – the spec rule), explained.
test_created_chart() {
  mkdir -p "$A/charts/new/templates"; printf 'apiVersion: v2\nname: new\nversion: 0.1.0\n' > "$A/charts/new/Chart.yaml"
  printf 'k: 1\n' > "$A/charts/new/values.yaml"; printf 'a: {{ .Values.k }}\n' > "$A/charts/new/templates/x.yaml"
  run; want .charts '["new"]' "created chart"; want .values_keys.new '[]' "a created chart lists no keys"
  want '.explain.charts.new | test("new chart")' true "explained as a new chart"
}
t "[charts] PR creates a chart -> listed, no keys, explained 'new chart'" "$R" test_created_chart

# ================================================================ VALUES ===

# Situation: values.yaml: name changed, extra added, feat (with enabled) removed, list gets a 2nd item.
# Expect: every added / removed / changed leaf; a list is ONE key (list, not list.0).
test_values_diff() {
  printf 'name: demo2\nnamespace: ns1\nlist: [a, b]\nextra: 1\n' > "$A/charts/app/values.yaml"
  run; want .values_keys.app '["extra","feat.enabled","list","name"]' "added, removed, list = one key, changed"
  want '.explain.keys["app:name"] | test("values.yaml: changed")' true "reason says what changed"
  want '.explain.keys["app:feat.enabled"] | test("removed")' true "removed key explained"
}
t "[values] added / removed / changed default / list = one key, each explained" "$R" test_values_diff

# Situation: only gke-values.yaml changes: name (declared in values.yaml too) and a new autopilot key.
# Expect: both are PROFILE keys (changed only in a profile file), no values key.
test_profile_keys() {
  printf 'name: other\nautopilot: true\n' > "$A/charts/app/gke-values.yaml"
  run; want .profile_keys.app '["autopilot","name"]' "changed only in a profile file"; want .values_keys.app '[]' "values.yaml untouched"
}
t "[values][profile] change only in gke-values.yaml -> profile_keys, not values_keys" "$R" test_profile_keys

# ============================================================== TEMPLATES ===

# Situation: added template lines read feat.enabled (declared) and replicas (in no values file).
# Expect: feat.enabled in values_keys, replicas in undeclared_keys, both explained with file:line.
test_template_reads() {
  addto templates/cm.yaml '  mode: {{ .Values.feat.enabled | quote }}'
  addto templates/cm.yaml '  replicas: {{ .Values.replicas }}'
  run; want .values_keys.app '["feat.enabled"]' "read by a changed line, declared"
  want .undeclared_keys.app '["replicas"]' "read but declared in no values file"
  want '.explain.keys["app:replicas"] | test("templates/cm.yaml:[0-9]+ reads it")' true "file:line reason"
}
t "[template] changed line reads keys -> declared = values_keys, undeclared = undeclared_keys" "$R" test_template_reads

# Situation: added '{{- $f := .Values.feat }}' and a line reading '{{ $f.enabled }}'.
# Expect: feat.enabled (the variable is resolved to its key + field).
test_variable() {
  addto templates/cm.yaml '{{- $f := .Values.feat }}'; addto templates/cm.yaml '  on: {{ $f.enabled }}'
  run; want '.values_keys.app | index("feat.enabled") != null' true "\$f.enabled = feat.enabled"
}
t "[template][var] \$f := .Values.feat; \$f.enabled -> feat.enabled" "$R" test_variable

# Situation: \$v is assigned twice (from name, then by a range over list); the PR changes a line inside the range.
# Expect: list only – the definition in force at that line, not the other one.
test_variable_scope() {
  for d in "$B" "$A"; do cat >> "$d/charts/app/templates/cm.yaml" <<'EOF'
{{- $v := .Values.name }}
  n: {{ $v }}
{{- range $k, $v := .Values.list }}
  - {{ $v }}
{{- end }}
EOF
  done
  sed -i 's/^  - {{ \$v }}$/  - {{ $v }}-x/' "$A/charts/app/templates/cm.yaml"
  run; want .values_keys.app '["list"]' "the \$v in force is the range variable"
}
t "[template][var] same variable name assigned twice -> the one in force at the changed line" "$R" test_variable_scope

# Situation: an added line only includes the helper app.ns (which reads namespace). Expect: no key – a line that
# reads a key only through a helper does not list the helper's keys (the helper did not change), and it is not a
# keyless line either, so no condition keys.
test_include_only() {
  addto templates/cm.yaml '{{- include "app.ns" . }}'
  run; want .values_keys.app '[]' "helper keys are not the line's own"
}
t "[template][helper][neg] added include of an unchanged helper -> no key" "$R" test_include_only

# Situation: a keyless line is added inside the existing 'if .Values.feat.enabled' block, which is nested in an
# outer 'with .Values.list' (both before and after). Expect: feat.enabled only – the NEAREST condition (you must
# set it to see the new line; the outer one is already needed for the block itself).
test_keyless_condition() {
  for d in "$B" "$A"; do sed -i 's/^{{- if .Values.feat.enabled }}$/{{- with .Values.list }}\n{{- if $.Values.feat.enabled }}/; s/^{{- end }}$/{{- end }}\n{{- end }}/' "$d/charts/app/templates/cm.yaml"; done
  sed -i 's/^  t: fixed$/  t: fixed\n  t2: also-fixed/' "$A/charts/app/templates/cm.yaml"
  grep -q 'with .Values.list' "$A/charts/app/templates/cm.yaml" && grep -q 't2: also-fixed' "$A/charts/app/templates/cm.yaml" || fail_if "fixture: the edit did not apply"
  run; want .values_keys.app '["feat.enabled"]' "keyless line -> its condition"
  want '.explain.keys["app:feat.enabled"] | test("nearest condition")' true "explained as a condition"
}
t "[template][condition] keyless line added in a nested if block -> the NEAREST condition key only" "$R" test_keyless_condition

# Situation: a keyless line is REPLACED by a line that reads name, under the same condition (same hunk).
# Expect: name only – it is one changed line that reads a key, so the condition does not count.
test_same_hunk() {
  sed -i 's/^  t: fixed$/  t: {{ .Values.name }}/' "$A/charts/app/templates/cm.yaml"
  run; want .values_keys.app '["name"]' "replaced keyless line = one line reading name"
}
t "[template][condition][neg] keyless line replaced by a line reading a key -> no condition key" "$R" test_same_hunk

# Situation: a line moves down (same text, same conditions) and another one is rewritten with \$.Values instead of
# .Values. Expect: nothing – moves and context-root changes do not change behaviour.
test_moves() {
  edit templates/cm.yaml <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  namespace: {{ $.Values.namespace }}
  name: {{ .Values.name }}
data:
  x: "1"
{{- if .Values.feat.enabled }}
  t: fixed
  items:
  -
    name: x
{{- end }}
EOF
  run; want .values_keys.app '[]' "moved / same line with \$.Values"
}
t "[template][move][neg] moved line and \$.Values rewrite -> no key" "$R" test_moves

# Situation: '-' + newline + 'name: x' becomes '- name: x' (YAML formatting, same output). Expect: nothing.
test_format_only() {
  reformatted=$(awk '/^  -$/ { getline n; sub(/^ +/, "", n); print "  - " n; next } { print }' "$A/charts/app/templates/cm.yaml")
  printf '%s\n' "$reformatted" > "$A/charts/app/templates/cm.yaml"
  grep -q '^  - name: x$' "$A/charts/app/templates/cm.yaml" || fail_if "fixture: the edit did not apply"
  run; want .values_keys.app '[]' "formatting only"
}
t "[template][format][neg] YAML list item reformatted -> no key (formatting only)" "$R" test_format_only

# Situation: a NEW block 'if .Values.feat.enabled' reads namespace (already read before the PR) and newkey.
# Expect: feat.enabled (the block's condition) + newkey (new); namespace is only reused by the new block.
test_new_block() {
  cat >> "$A/charts/app/templates/cm.yaml" <<'EOF'
{{- if .Values.feat.enabled }}
  ns2: {{ .Values.namespace }}
  nk: {{ .Values.newkey }}
{{- end }}
EOF
  run; want .values_keys.app '["feat.enabled"]' "reused namespace not listed"; want .undeclared_keys.app '["newkey"]' "a new key in the new block counts"
}
t "[template][new-block] new if block -> its condition + new keys, not keys it only reuses" "$R" test_new_block

# Situation: an EXISTING block gets a new opening line ('if and .Values.feat.enabled .Values.name') and one inner
# line now reads namespace; the rest of the block is unchanged. Expect: feat.enabled, name (the opening line) AND
# namespace – this is not a new block (most of its lines are old), so a key it reads on a changed line counts.
test_not_new_block() {
  sed -i 's/^{{- if .Values.feat.enabled }}$/{{- if and .Values.feat.enabled .Values.name }}/; s/^  t: fixed$/  t: {{ .Values.namespace }}/' "$A/charts/app/templates/cm.yaml"
  run; want .values_keys.app '["feat.enabled","name","namespace"]' "an old block with a new opening line is not new"
}
t "[template][new-block][neg] existing block with a changed opening line -> inner changed line still counts" "$R" test_not_new_block

# Situation: the PR REMOVES a block 'if .Values.feat.enabled' that read name (still read elsewhere).
# Expect: feat.enabled only (mirror of the new-block rule).
test_removed_block() {
  # shellcheck disable=SC2066  # one copy today; a loop so more copies can be added
  for d in "$B"; do cat >> "$d/charts/app/templates/cm.yaml" <<'EOF'
{{- if .Values.feat.enabled }}
  n2: {{ .Values.name }}
  n3: {{ .Values.name | upper }}
{{- end }}
EOF
  done
  run; want .values_keys.app '["feat.enabled"]' "keys still read after the PR were only reused"
}
t "[template][removed-block] removed if block -> its condition only" "$R" test_removed_block

# Situation: an added line has '.Values.secret' inside a string literal. Expect: no key (strings are not reads).
test_string_literal() {
  addto templates/cm.yaml '  note: {{ "see .Values.secret" }}'
  run; want .undeclared_keys '{}' "a string is not a read"; want .values_keys.app '[]' "nothing read"
}
t "[template][neg] .Values inside a string literal -> not a key" "$R" test_string_literal

# Situation: a template comment block spanning lines mentions .Values.secret. Expect: no key.
test_comment() {
  printf '{{/*\n uses {{ .Values.secret }} here\n*/}}\n' >> "$A/charts/app/templates/cm.yaml"
  run; want .undeclared_keys '{}' "a comment is not a read"
}
t "[template][neg] .Values inside a {{/* */}} comment -> not a key" "$R" test_comment

# =============================================================== FEATURE ===

# Situation: the PR adds key extra that no catalog feature covers. Expect: feature "new", explained.
test_feature_new() {
  printf 'name: demo\nnamespace: ns1\nfeat:\n  enabled: false\nlist: [a]\nextra: 1\n' > "$A/charts/app/values.yaml"
  run; want .feature '"new"' "added key no feature covers"; want '.explain.feature | test("extra")' true "names the key"
}
t "[feature] added key no feature covers -> new" "$R" test_feature_new

# Situation: the PR changes the namespace default. Expect: app.ns (the one feature covering it).
test_feature_existing() {
  sed -i 's/^namespace: ns1/namespace: ns2/' "$A/charts/app/values.yaml"
  run; want .feature '"app.ns"' "unique match"; want .feature_candidates '["app.ns"]' "candidates"
}
t "[feature] changed key covered by one feature -> that feature" "$R" test_feature_existing

# Situation: the namespace key (feature app.ns) changes, and the PR text talks about something else ('Add network
# policy isolation'). Expect: ambiguous (app.ns, new) – keys and text disagree, the PR may add a new behaviour on
# an existing key. With the text 'Fix namespace handling' the two agree -> app.ns.
test_feature_text_disagrees() {
  sed -i 's/^namespace: ns1/namespace: ns2/' "$A/charts/app/values.yaml"
  TEXT="Add network policy isolation"; run; want .feature '"ambiguous"' "keys and text disagree"; want .feature_candidates '["app.ns","new"]' "both named"
  want '.explain.feature | test("never mentions")' true "explained"
  TEXT="Fix namespace handling"; run; want .feature '"app.ns"' "keys and text agree"
}
t "[feature][ambiguous] key points to a feature the PR text never mentions -> ambiguous (it, new)" "$R" test_feature_text_disagrees

# Situation: two features both cover namespace; no PR text. Expect: ambiguous with both – never a silent pick.
# Then the PR text 'Fix metadata labels' shares words with app.meta only -> app.meta (candidates still both).
test_feature_tie() {
  CAT='[{"id":"app.ns","chart":"app","title":"Namespace handling","values":["namespace"]},{"id":"app.meta","chart":"app","title":"Metadata labels","values":["namespace"]}]'
  sed -i 's/^namespace: ns1/namespace: ns2/' "$A/charts/app/values.yaml"
  run; want .feature '"ambiguous"' "tie, no text"; want '.feature_candidates | sort' '["app.meta","app.ns"]' "both candidates"
  TEXT="Fix metadata labels"; run; want .feature '"app.meta"' "text breaks the tie"; want '.feature_candidates | sort' '["app.meta","app.ns"]' "candidates kept"
}
t "[feature][ambiguous] tie -> ambiguous with candidates; PR text breaks it" "$R" test_feature_tie

# Situation: the PR changes namespace (app.ns) AND adds extra (no feature). Expect: ambiguous, candidates app.ns + new.
test_feature_new_and_existing() {
  printf 'name: demo\nnamespace: ns2\nfeat:\n  enabled: false\nlist: [a]\nextra: 1\n' > "$A/charts/app/values.yaml"
  run; want .feature '"ambiguous"' "both new and existing"; want .feature_candidates '["app.ns","new"]' "both named"
}
t "[feature][ambiguous] existing key + new key -> ambiguous (app.ns, new)" "$R" test_feature_new_and_existing

# Situation: no key changes (a keyless line outside any condition); PR text mentions namespace handling, then none.
# Expect: app.ns from the text; without text: ambiguous with no candidates (never a guess).
test_feature_text() {
  addto templates/cm.yaml '  static: "2"'
  TEXT="Improve namespace handling"; run; want .feature '"app.ns"' "text match"
  TEXT=""; run; want .feature '"ambiguous"' "nothing decides"; want .feature_candidates '[]' "no candidates"
}
t "[feature] no key decides -> PR text match, else ambiguous with no candidates" "$R" test_feature_text

# ================================================================ CHANGES ===

# Situation: a new block in the ConfigMap adds a keyless line under 'if .Values.feat.enabled', and a removed line.
# Expect: one change per hunk naming the object (ConfigMap demo-cm... from metadata.name), its condition and the
# added / removed lines – WHAT behaviour changed, not only which key.
test_changes() {
  sed -i 's/^  name: {{ .Values.name }}$/  name: app-cm/' "$B/charts/app/templates/cm.yaml" "$A/charts/app/templates/cm.yaml"
  sed -i 's/^  t: fixed$/  t: fixed\n  extra-rule: on/; /^  x: "1"$/d' "$A/charts/app/templates/cm.yaml"
  run
  want '.changes.app | length' '2' "two hunks"
  want '[.changes.app[] | .object] | unique' '["ConfigMap app-cm"]' "object = kind + metadata.name"
  want '[.changes.app[] | select(.added == ["extra-rule: on"]) | .condition]' '[["{{- if .Values.feat.enabled }}"]]' "added line with its condition"
  want '[.changes.app[] | select(.removed == ["x: \"1\""]) | .condition]' '[[]]' "removed line, no condition"
}
t "[changes] each hunk: object (kind + name), condition, added / removed lines" "$R" test_changes

# Situation: a line only moved. Expect: no change listed for it.
test_changes_move() {
  sed -i '/^  namespace: {{ .Values.namespace }}$/d; s/^  x: "1"$/  x: "1"\n  namespace: {{ .Values.namespace }}/' "$A/charts/app/templates/cm.yaml"
  run; want '.changes.app' '[]' "a move is not a behaviour change"
}
t "[changes][neg] moved line -> no change listed" "$R" test_changes_move

# ================================================================ EXPLAIN ===

# Situation: a PR with values, undeclared and condition keys. Expect: every chart, key and the feature explained.
test_explain_all() {
  sed -i 's/^name: demo/name: d2/' "$A/charts/app/values.yaml"; addto templates/cm.yaml '  r: {{ .Values.replicas }}'
  sed -i 's/^  t: fixed$/  t: fixed2/' "$A/charts/app/templates/cm.yaml"
  run
  want '[.charts[] as $c | .explain.charts[$c] | select(. == null)] | length' '0' "every chart explained"
  want '[(.values_keys, .profile_keys, .undeclared_keys) | .[] | .[]] | length' '3' "3 keys found (name, replicas, feat.enabled)"
  want '. as $o | [(.values_keys, .profile_keys, .undeclared_keys) | to_entries[] | .key as $c | .value[] | "\($c):\(.)" | select($o.explain.keys[.] == null)] | length' '0' "every key explained"
  want '.explain.feature | length > 0' true "feature explained"
}
t "[explain] every chart, key and the feature carry a reason" "$R" test_explain_all

# ---------------------------------------------------------------- summary ---
echo
echo "Analyzer tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
