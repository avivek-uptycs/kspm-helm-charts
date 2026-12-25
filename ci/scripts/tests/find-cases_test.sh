#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/find-cases.sh (FIND – which test cases does a chart PR create, found by rendering).
#
# The "customer" is the test writer (Claude's draft, later QA): it gets cases.json and must write one test per case.
# A case FIND misses is a test nobody writes (PR #66: the placeholder, text "false" and ""/null were all missed by
# hand); two inputs wrongly merged hide a case; a case FIND "decides" would put a guess into the spec. So every rule
# is checked both ways, and FIND must never decide what is correct.
#
# Offline and fast: a small chart "app" built like PR #66 (before and after) in a temp folder:
#   values.yaml   protectDisabled: _PROTECT_DISABLED_ (placeholder text, used as a condition), admission.enabled false
#   PR adds       configmap line --protect_disabled={{ .Values.protectDisabled }}
#                 clusterrole rules (networkpolicies) under {{- if not .Values.protectDisabled }}
#   unchanged     webhook.yaml (if not protectDisabled and admission.enabled; random cert -> masked),
#                 deployment.yaml (name only – differs per profile, never per input), NOTES.txt (reads the key)
#   chart "other" reads the same key; profiles: default (key true), admission (key false, admission on)
# Plus one test on the REAL PR #66 (git refs origin/pr/66 + origin/main; skipped when they are missing).
#
# Run (from the repo root, inside the CI tool image, ~1 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/find-cases_test.sh            # all;  add a part of a test name to run only those
# RUN_SCRIPT=<copy of find-cases.sh> runs the tests against that copy (used by find-cases_breaks.sh).
# Each test: Situation, Expect (+ why), Repro.
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/find-cases.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=$(cd "$(dirname "${RUN_SCRIPT:-ci/scripts/find-cases.sh}")" && pwd)/$(basename "${RUN_SCRIPT:-find-cases.sh}")
FILTER=${1:-}
PASS=0; FAILN=0; SKIPN=0; FAILED=()
SHARED=$(mktemp -d); trap 'rm -rf "$SHARED"' EXIT

# ---------------------------------------------------------------- fixture ---
chart() {  # chart <dir> before|after
  local c=$1/charts/app; mkdir -p "$c/templates" "$1/charts/other/templates"
  printf 'apiVersion: v2\nname: app\nversion: 0.1.0\n' > "$c/Chart.yaml"
  cat > "$c/values.yaml" <<'EOF'
name: demo
protectDisabled: _PROTECT_DISABLED_
admission:
  enabled: false
items: [a]
labels: {x: y}
replicas: 1
EOF
  cat > "$c/templates/configmap.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .Values.name }}-cfg
data:
  flags: |
    --a=1
EOF
  [ "$2" = after ] && echo '    --protect_disabled={{ .Values.protectDisabled }}' >> "$c/templates/configmap.yaml"
  cat > "$c/templates/clusterrole.yaml" <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: app
rules:
- apiGroups: [""]
  resources: ["configmaps"]
  verbs: ["get"]
EOF
  [ "$2" = after ] && cat >> "$c/templates/clusterrole.yaml" <<'EOF'
{{- if not .Values.protectDisabled }}
- apiGroups: ["networking.k8s.io"]
  resources: ["networkpolicies"]
  verbs: ["get", "create", "update", "delete"]
{{- end }}
EOF
  cat > "$c/templates/webhook.yaml" <<'EOF'
{{- if and (not .Values.protectDisabled) .Values.admission.enabled }}
{{- $ca := genCA "app" 365 }}
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata:
  name: {{ .Values.name }}-wh
webhooks:
- name: check.app.io
  clientConfig:
    caBundle: {{ $ca.Cert | b64enc }}
{{- end }}
EOF
  cat > "$c/templates/deployment.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Values.name }}
spec:
  replicas: {{ .Values.replicas }}
  template:
    metadata:
      labels: {{ toJson .Values.labels }}
      annotations:
        items: {{ toJson .Values.items | quote }}
EOF
  echo 'Protect: {{ if .Values.protectDisabled }}off{{ else }}on{{ end }}' > "$c/templates/NOTES.txt"
  printf 'apiVersion: v2\nname: other\nversion: 0.1.0\n' > "$1/charts/other/Chart.yaml"
  printf 'protectDisabled: true\n' > "$1/charts/other/values.yaml"
  printf 'kind: ConfigMap\ndata:\n  p: "{{ .Values.protectDisabled }}"\n' > "$1/charts/other/templates/cm.yaml"
}
repo() {  # repo <dir>: profiles + an existing test that mentions the key
  mkdir -p "$1/ci/values-profiles/app" "$1/charts/app/tests"
  cat > "$1/ci/values-profiles/profiles.yaml" <<'EOF'
app:
  namespace: appns
  profiles:
  - {name: default,   base: values.yaml, file: app/default.yaml}
  - {name: admission, base: values.yaml, file: app/admission.yaml}
EOF
  printf 'name: d1\nprotectDisabled: true\n' > "$1/ci/values-profiles/app/default.yaml"
  printf 'name: a1\nprotectDisabled: false\nadmission:\n  enabled: true\n' > "$1/ci/values-profiles/app/admission.yaml"
  printf 'suite: x\ntests:\n  - it: protect\n    set: {protectDisabled: false}\n' > "$1/charts/app/tests/protect_test.yaml"
}

# ---------------------------------------------------------------- helpers ---
ERR=""; OUT=""; RC=""
fail_if() { ERR+="  - $1"$'\n'; }
fnd() {  # fnd [env...]: run FIND on $B $A with FIND_REPO=$RP (env words like FIND_KEYS=... before); OUT, RC
  OUT=$(env FIND_REPO="$RP" "$@" "$SCRIPT" "$B" "$A" 2>"$T/err"); RC=$?
}
main() {  # the PR-#66-like run, once per test run (shared by the tests that only read it)
  if [ ! -f "$SHARED/main.json" ]; then
    local t=$T; T=$SHARED; B=$SHARED/before; A=$SHARED/after; RP=$SHARED/repo
    chart "$B" before; chart "$A" after; repo "$RP"
    fnd FIND_KEYS=app:protectDisabled; echo "$RC" > "$SHARED/main.rc"; printf '%s' "$OUT" > "$SHARED/main.json"
    cp "$SHARED/err" "$SHARED/main.err"; T=$t
  fi
  OUT=$(cat "$SHARED/main.json"); RC=$(cat "$SHARED/main.rc")
  B=$SHARED/before; A=$SHARED/after; RP=$SHARED/repo
  [ "$RC" = 0 ] || fail_if "FIND must exit 0 on the fixture, got $RC: $(head -3 "$SHARED/main.err")"
}
want() {  # want <jq expr> <expected compact json> <why>
  local got; got=$(jq -c "$1" <<<"$OUT" 2>/dev/null)
  [ "$got" = "$2" ] || fail_if "$1 must be $2 ($3), got ${got:-<no json>}"
}
case_of() { printf '.keys[0].cases[] | select(any(.inputs[]; .label == %s))' "$(jq -n -c --arg l "$1" '$l')"; }  # case holding input <label>
t() {
  local name=$1 repro=$2 fn=$3
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; SKIP=""; T=$(mktemp -d); B=$T/before; A=$T/after; RP=$T/repo
  "$fn"
  if [ -n "$SKIP" ]; then SKIPN=$((SKIPN + 1)); echo "SKIP  $name ($SKIP)"
  elif [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else
    FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: $repro"
    echo "  Output:"; jq -c '.summary, [.keys[]?.cases[]? | {id, i: [.inputs[].label], status}]' <<<"$OUT" 2>/dev/null | sed 's/^/    | /' \
      || head -5 <<<"$OUT" | sed 's/^/    | /'
  fi
  rm -rf "$T"
}
R="FIND_KEYS=app:protectDisabled FIND_REPO=<repo> ci/scripts/find-cases.sh <before> <after>   (fixture: see the file header)"

# ================================================================= USAGE ===

# Situation: called without two chart folders, with no keys, with an unknown chart.
# Expect: exit 2 every time – a caller mistake must never look like "no cases".
test_usage() {
  chart "$B" before; chart "$A" after; repo "$RP"
  OUT=$("$SCRIPT" "$B" 2>/dev/null); [ $? = 2 ] || fail_if "one argument must exit 2"
  OUT=$("$SCRIPT" "$B" "$T/missing" 2>/dev/null); [ $? = 2 ] || fail_if "a missing folder must exit 2"
  fnd FIND_KEYS=" "; [ "$RC" = 2 ] || fail_if "no keys must exit 2, got $RC"
  fnd FIND_KEYS=nochart:x; [ "$RC" = 2 ] || fail_if "an unknown chart must exit 2, got $RC"
  grep -q "nochart" "$T/err" || fail_if "the unknown chart must be named in the error"
}
t "[usage] wrong folders, no keys, unknown chart -> exit 2" "ci/scripts/find-cases.sh <before>   /   FIND_KEYS=' ' ..." test_usage

# Situation: no FIND_KEYS. Expect: the keys come from analyze-pr.sh – the PR's changed lines read protectDisabled.
test_keys_from_analyzer() {
  chart "$B" before; chart "$A" after; repo "$RP"; fnd FIND_ONLY_PROFILES=default
  [ "$RC" = 0 ] || fail_if "must exit 0, got $RC: $(head -3 "$T/err")"
  want '[.keys[] | "\(.chart):\(.key)"]' '["app:protectDisabled"]' "the analyzer finds the key the changed lines read"
}
t "[keys] no FIND_KEYS -> keys taken from analyze-pr.sh" "FIND_REPO=<repo> FIND_ONLY_PROFILES=default ci/scripts/find-cases.sh <before> <after>" test_keys_from_analyzer

# Situation: a PR that changes no values key (only a comment in a template). Expect: exit 4 "nothing to find", no
# JSON – the queue export records "no-keys" instead of a failure (exit 2 stays for caller mistakes).
test_no_keys() {
  chart "$B" before; chart "$B/../after2" before; A=$T/after2; repo "$RP"; echo '# a comment' >> "$A/charts/app/templates/configmap.yaml"
  fnd FIND_ONLY_PROFILES=default; [ "$RC" = 4 ] || fail_if "no changed key must exit 4, got $RC: $(head -2 "$T/err")"
  grep -q "changes no values keys" "$T/err" || fail_if "must say why"; [ -z "$OUT" ] || fail_if "no JSON when there is nothing to find"
}
t "[keys] PR changes no values key -> exit 4 'nothing to find', no JSON" "FIND_REPO=<repo> ci/scripts/find-cases.sh <before> <after> (after: only a comment added)" test_no_keys

# ================================================================= TYPES ===

# Situation: the key's default is placeholder TEXT and templates use it as a condition (if not ...).
# Expect: true/false AND text inputs (7 + 2 = 9 tried) – PR #66: a text default hides that it acts as true/false.
test_type_placeholder() {
  main; want '.keys[0].types' '["flag","string"]' "text default used as a condition"; want '.keys[0].inputs_tried' '9' "7 true/false + 2 extra text inputs"
  want '[.keys[0].cases[].inputs[].label] | sort' '["\"\"","\"false\"","\"some-text\"","\"text with spaces: and colon\"","\"true\"","false","null","true","unset"]' "every input of both types, once"
}
t "[types] placeholder text used as a condition -> true/false + text inputs (9)" "$R" test_type_placeholder

# Situation: keys of other types: list (items), map (labels), number (replicas), text never used as condition (name),
# true/false default (protectDisabled: false). Expect: each gets ITS input list.
test_type_each() {
  chart "$B" before; chart "$A" after; repo "$RP"
  sed -i 's/^protectDisabled: .*/protectDisabled: false/' "$B/charts/app/values.yaml" "$A/charts/app/values.yaml"
  fnd FIND_ONLY_PROFILES=default "FIND_KEYS=app:items app:labels app:replicas app:name app:protectDisabled"
  [ "$RC" = 0 ] || fail_if "must exit 0, got $RC: $(head -3 "$T/err")"
  want '[.keys[] | {k: .key, t: .types, n: .inputs_tried}]' \
    '[{"k":"items","t":["list"],"n":5},{"k":"labels","t":["map"],"n":4},{"k":"replicas","t":["number"],"n":6},{"k":"name","t":["string"],"n":5},{"k":"protectDisabled","t":["flag"],"n":7}]' \
    "list / map / number / text / true-false each get their own inputs"
  want '[.keys[] | select(.key == "items") | .cases[].inputs[].label] | sort' '["[]","[one item]","[two items]","null","unset"]' "list: empty, one, two, null, unset"
}
t "[types] list / map / number / text / true-false -> each its own input list" "FIND_ONLY_PROFILES=default FIND_KEYS='app:items app:labels app:replicas app:name app:protectDisabled' ..." test_type_each

# ============================================================ REAL LIST ITEMS ===
groups_chart() {  # chart app reads a list of groups (name, sel, res); default [], profile default has 2 real groups
  chart "$B" before; chart "$A" after; repo "$RP"; local d
  for d in "$B" "$A"; do echo 'groups: []' >> "$d/charts/app/values.yaml"; done
  printf '{{- range .Values.groups }}\n---\nkind: G\nname: {{ .name }}\nres: {{ toJson .res }}\n{{- end }}\n' > "$B/charts/app/templates/groups.yaml"
  printf '{{- range .Values.groups }}\n---\nkind: G\nname: {{ .name }}\nres: {{ toJson .res }}\nsel: {{ if .sel }}{{ toJson .sel }}{{ else }}any{{ end }}\n{{- end }}\n' > "$A/charts/app/templates/groups.yaml"
  cat >> "$RP/ci/values-profiles/app/default.yaml" <<'EOF'
groups:
- name: small
- name: big
  nodeSel: "it's"
  sel: {type: big}
  res: {cpu: 1}
EOF
}
GR="FIND_ONLY_PROFILES=default FIND_KEYS=app:groups ... (chart default [], profile default.yaml has 2 real groups)"

# Situation: the chart default is an empty list, a profile has two real groups. Expect: no made-up "item-1"; instead
# the real item with the MOST fields, the whole real list, and the item without each field; source and fields named;
# IDs lower case (check-spec.sh allows only that in untested_cases). A real group is what customers write.
test_real_items() {
  groups_chart; fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:groups
  [ "$RC" = 0 ] || fail_if "must exit 0, got $RC: $(head -3 "$T/err")"
  want '[.keys[0].cases[].inputs[].slug] | sort' '["list-empty","list-real","list-real-several","list-without-name","list-without-node-sel","list-without-res","list-without-sel","null","unset"]' "real inputs instead of made-up ones"
  want '[.keys[0].cases[].inputs[] | select(.slug == "list-real") | .value | fromjson]' '[[{"name":"big","nodeSel":"it'"'"'s","sel":{"type":"big"},"res":{"cpu":1}}]]' "the item with the most fields, unchanged"
  want '[.keys[0].cases[].inputs[] | select(.slug == "list-real-several") | .value | fromjson | map(.name)]' '[["small","big"]]' "the whole real list"
  want '[.keys[0].cases[].inputs[] | select(.slug == "list-without-sel") | .value | fromjson | .[0] | keys]' '[["name","nodeSel","res"]]' "only that field left out"
  want '.keys[0].real_items' '{"source":"profile app/default.yaml","fields":["name","nodeSel","res","sel"],"left_out":[]}' "source and fields named"
  want '[.keys[0].cases[] | .id | select(test("^[a-z0-9-]+\\.[A-Za-z0-9_.-]+:[a-z0-9-]+$") | not)]' '[]' "IDs check-spec.sh accepts"
  want "[$(case_of '[real item without sel]') | .status, ([.changed_by_pr[].templates[].lines[]] | index(\"+sel: any\") != null)]" '["observed",true]' "the PR's else branch is found"
}
t "[items] real item from a profile: one, several, without each field; no made-up item" "$GR" test_real_items

# Situation: the chart's own default already has a real item, and a profile another one. Expect: the default wins.
test_items_default_first() {
  groups_chart; local d; for d in "$B" "$A"; do sed -i 's/^groups: .*/groups: [{name: dflt, res: {}}]/' "$d/charts/app/values.yaml"; done
  fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:groups
  want '.keys[0].real_items' '{"source":"values.yaml","fields":["name","res"],"left_out":[]}' "the chart's default first"
  want '[.keys[0].cases[].inputs[].slug | select(. == "list-real-several")]' '[]' "one real item only: no list of several is invented"
}
t "[items] chart default has a real item -> used before the profiles; one item: no 'several'" "$GR, default [{name: dflt, res: {}}]" test_items_default_first

# Situation: no real item anywhere (empty default, no profile); and a list of plain texts. Expect: both keep the
# made-up items; only the first says so in a note (for plain texts "item-1" has the right shape).
test_items_none() {
  groups_chart; yq -i 'del(.groups)' "$RP/ci/values-profiles/app/default.yaml"
  fnd FIND_ONLY_PROFILES=default "FIND_KEYS=app:groups app:items"
  want '[.keys[] | .real_items]' '[null,null]' "no real item"
  want '[.keys[] | [.cases[] | select(any(.inputs[]; .slug == "list-one")) | .notes[] | test("made-up")]]' '[[true],[]]' "said for groups, not for plain texts"
}
t "[items][neg] no real item anywhere -> made-up items kept + note; plain text list: no note" "$GR, groups removed from the profile" test_items_none

# Situation: more fields than allowed (per key; per run over two keys). Expect: the first fields only, every other one
# listed in left_out AND in a note of the real item's case – a limit must never look like full coverage.
test_items_cap() {
  groups_chart; fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:groups FIND_ITEM_FIELDS=1
  want '.keys[0].real_items.left_out' '["nodeSel","sel","res"]' "left out fields listed"
  want "[$(case_of '[real item]') | .notes[] | test(\"not tried.*nodeSel, sel, res\")]" '[true]' "and in the note the agent reads"
  fnd FIND_ONLY_PROFILES=default "FIND_KEYS=app:groups app:groups" FIND_ITEM_FIELDS_TOTAL=5
  want '[.keys[].real_items.left_out]' '[[],["nodeSel","sel","res"]]' "the limit per run counts over all keys"
  fnd FIND_KEYS=app:groups FIND_ITEM_FIELDS=x; [ "$RC" = 2 ] || fail_if "a wrong limit must exit 2, got $RC"
}
t "[items] field limits (per key, per run) -> left-out fields listed + note; wrong limit exit 2" "$GR FIND_ITEM_FIELDS=1 / FIND_ITEM_FIELDS_TOTAL=5" test_items_cap

# Situation: the key has no default at all, only a profile sets it (a list). Expect: type list with the real items,
# not true/false and text inputs.
test_items_no_default() {
  groups_chart; local d; for d in "$B" "$A"; do yq -i 'del(.groups)' "$d/charts/app/values.yaml"; done
  fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:groups
  want '.keys[0].types' '["list"]' "the profile shows it is a list"; want '.keys[0].real_items.source' '"profile app/default.yaml"' "real items used"
}
t "[items] no default, a profile sets a list -> type list" "$GR, groups removed from values.yaml" test_items_no_default

# Situation: the repro of a real-item case; a value holds a single quote. Expect: the command runs and renders it.
test_items_repro() {
  groups_chart; fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:groups
  local d=$T/co r out; mkdir -p "$d"; cp -R "$A/charts" "$d/"; cp -R "$RP/ci" "$d/"
  r=$(jq -r "$(case_of '[real item without sel]') | .repro" <<<"$OUT"); out=$(cd "$d" && bash -c "$r" 2>&1)
  grep -q '^sel: any' <<<"$out" && grep -q '^name: big' <<<"$out" || fail_if "repro must render group big without sel: $r -> $(tail -2 <<<"$out")"
}
t "[items][repro] repro of a real-item case runs, also with a quote in the value" "$GR, then run .repro" test_items_repro

# ========================================================= THE PR 66 CASES ===

# Situation: the key left at the chart's placeholder. Expect: its own case (rendered differently from every other
# input), the placeholder note, status observed (not decided) – PR #66 edge 3, missed by Claude.
test_unset_placeholder() {
  main; want "[$(case_of unset) | .inputs | length]" '[1]' "unset is a case of its own"
  want "[$(case_of unset) | .notes[] | test(\"placeholder _PROTECT_DISABLED_\")]" '[true]' "placeholder note"
  want "[$(case_of unset) | .changed_by_pr[] | select(.profile == \"default\") | .templates[].lines[]]" '["+    --protect_disabled=_PROTECT_DISABLED_"]' "the placeholder text reaches the flag"
  want "[$(case_of unset) | .status]" '["observed"]' "observed, not decided"
}
t "[pr66] unset -> own case: placeholder reaches the flag, note, no rules (edge 3)" "$R" test_unset_placeholder

# Situation: text "false" vs real false. Expect: two DIFFERENT cases; "false" is a question (text-vs-typed) that
# names the real false's case and where they differ (clusterrole; in profile admission also the webhook)
# – PR #66 edge 4, missed by Claude.
test_text_false() {
  main
  local cf ct; cf=$(jq -r "$(case_of false) | .id" <<<"$OUT"); ct=$(jq -r "$(case_of '"false"') | .id" <<<"$OUT")
  [ -n "$cf" ] && [ -n "$ct" ] && [ "$cf" != "$ct" ] || fail_if "false ($cf) and \"false\" ($ct) must be different cases"
  want "[$(case_of '"false"') | .status]" '["question"]' "text vs real false is a question for the developer"
  want "[$(case_of '"false"') | .questions[] | select(.kind == \"text-vs-typed\") | .question | test(\"$cf\")]" '[true]' "the question names the real false's case"
  want "[$(case_of '"false"') | .questions[0].differs_in[] | {p: .profile, t: .templates}]" \
    '[{"p":"default","t":["app/templates/clusterrole.yaml"]},{"p":"admission","t":["app/templates/clusterrole.yaml","app/templates/webhook.yaml"]}]' "where they differ, per profile"
  want "[$(case_of false) | .status]" '["observed"]' "the real false is no question"
}
t "[pr66] text \"false\" vs false -> 2 cases, \"false\" = question naming where they differ (edge 4)" "$R" test_text_false

# Situation: text "true" vs real true render the same. Expect: ONE case, no question (no bloat, no false alarm).
test_text_true_merged() {
  main; want "[$(case_of true) | [.inputs[].label]]" '[["true","\"true\""]]' "same output -> one case"
  want "[$(case_of true) | .questions | length]" '[0]' "same output is no question"
}
t "[pr66][neg] text \"true\" renders like true -> one case, no question" "$R" test_text_true_merged

# Situation: "" and null (both render an empty flag and the new rules). Expect: one case, ALWAYS a question
# (empty-or-null), never accepted as expected behaviour – PR #66: missed by Claude AND QA.
test_empty_null() {
  main; want "[$(case_of '""') | [.inputs[].label]]" '[["\"\"","null"]]' "\"\" and null render the same -> one case"
  want "[$(case_of '""') | .status]" '["question"]' "empty/null is a developer question"
  want "[$(case_of '""') | .questions[] | .kind]" '["empty-or-null"]' "kind empty-or-null"
  want "[$(case_of '""') | .questions[0].differs_from_unset[] | select(.profile == \"default\") | .templates]" \
    '[["app/templates/clusterrole.yaml","app/templates/configmap.yaml"]]' "says how it differs from unset"
  want "[$(case_of '""') | .changed_by_pr[] | select(.profile == \"default\") | .templates[] | select(.template | test(\"configmap\")) | .lines[]]" \
    '["+    --protect_disabled="]' "the empty flag is shown"
}
t "[pr66] \"\" and null -> one case, always a developer question (missed by Claude and QA)" "$R" test_empty_null

# Situation: the fixture's 7 cases. Expect: stable IDs named after the first input (<chart>.<key>:<name>), never a
# number – a skip list (spec untested_cases) names cases by ID, and numbers would shift when a PR changes.
test_ids() {
  main; want '[.keys[0].cases[].id]' '["app.protectDisabled:unset","app.protectDisabled:true","app.protectDisabled:false","app.protectDisabled:text-false","app.protectDisabled:empty","app.protectDisabled:text","app.protectDisabled:text-special"]' "name-based IDs"
  want "[$(case_of null) | .inputs[] | .slug]" '["empty","null"]' "every input carries its name"
}
t "[ids] case IDs named after the first input, never a number" "$R" test_ids

# Situation: any case. Expect: FIND never decides – every case "not decided", no expected / accepted field.
test_never_decides() {
  main; want '[.keys[0].cases[] | .decision] | unique' '["not decided – FIND only shows what renders"]' "never decided"
  want '[.keys[0].cases[] | keys[] | select(test("expect|accept|correct"))]' '[]' "no field that claims what is correct"
}
t "[decision] every case 'not decided', no expected/accepted field" "$R" test_never_decides

# Situation: real false. Expect: the exact lines the PR adds, per template, per profile.
test_diff_lines() {
  main
  want "[$(case_of false) | .changed_by_pr[] | select(.profile == \"default\") | .templates[] | {t: .template, l: .lines}]" \
    '[{"t":"app/templates/clusterrole.yaml","l":["+- apiGroups: [\"networking.k8s.io\"]","+  resources: [\"networkpolicies\"]","+  verbs: [\"get\", \"create\", \"update\", \"delete\"]"]},{"t":"app/templates/configmap.yaml","l":["+    --protect_disabled=false"]}]' \
    "the PR's rendered lines"
  want '.summary' '{"keys":1,"cases":7,"pr_changes_output":7,"questions":2,"unstable_renders":0}' "7 cases, 2 questions"
}
t "[diff] case lists the exact rendered lines the PR changes, per template and profile" "$R" test_diff_lines

# ================================================================= IMPACT ===

# Situation: impact map of protectDisabled. Expect: definition (line + default, before and after); every template
# line reading it (condition or not, other chart too); templates whose output it changes (webhook only shows up in
# the admission profile – interactions are found by rendering, deployment differs only per PROFILE so it is NOT
# listed); NOTES.txt read but never rendered; the existing test and the profiles that set it.
test_impact() {
  main
  want '.keys[0].impact.defined' '[{"side":"before","file":"charts/app/values.yaml","line":2,"default":"_PROTECT_DISABLED_"},{"side":"after","file":"charts/app/values.yaml","line":2,"default":"_PROTECT_DISABLED_"}]' "where it is defined"
  want '[.keys[0].impact.templates_reading_key[] | {f: .file, c: .in_condition}]' \
    '[{"f":"charts/app/templates/NOTES.txt","c":true},{"f":"charts/app/templates/clusterrole.yaml","c":true},{"f":"charts/app/templates/configmap.yaml","c":false},{"f":"charts/app/templates/webhook.yaml","c":true},{"f":"charts/other/templates/cm.yaml","c":false}]' "every reading line"
  want '.keys[0].impact.templates_changed_by_key_rendered' '["app/templates/clusterrole.yaml","app/templates/configmap.yaml","app/templates/webhook.yaml"]' "rendered impact, not deployment"
  want '.keys[0].impact.read_but_never_rendered' '["templates/NOTES.txt"]' "not checked by rendering – said so"
  want '.keys[0].impact.other_charts_reading_key' '["charts/other/templates/cm.yaml"]' "other chart"
  want '.keys[0].impact.existing_tests' '[{"file":"charts/app/tests/protect_test.yaml","line":4}]' "existing test"
  want '.keys[0].impact.profiles_setting_key' '["app/admission.yaml","app/default.yaml"]' "profiles"
}
t "[impact] definition, reading lines, rendered impact (webhook via profile), never rendered, tests, profiles" "$R" test_impact

# ============================================================ OTHER ROWS ===

# Situation: a PR that changes nothing the key renders (before = after). Expect: every case unchanged-by-pr, no
# questions – also not for ""/null (a question is about what the PR changes).
test_unchanged() {
  chart "$B" after; chart "$A" after; repo "$RP"; fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:protectDisabled
  [ "$RC" = 0 ] || fail_if "must exit 0, got $RC"
  want '[.keys[0].cases[] | .status] | unique' '["unchanged-by-pr"]' "the PR changes nothing"
  want '.summary.pr_changes_output' '0' "none"; want '.summary.questions' '0' "no questions"
  want '[.keys[0].cases[] | .questions[]] | length' '0' "no question text either (not even for \"\"/null)"
  want '[.keys[0].cases[] | .changed_by_pr | length] | unique' '[0]' "no profile listed without a change"
}
t "[neg] PR changes nothing the key renders -> unchanged-by-pr, no questions" "FIND_ONLY_PROFILES=default FIND_KEYS=app:protectDisabled ... (before = after)" test_unchanged

# Situation: the PR adds a template that fails for a list of plain text items (.name of a text). Expect: the render
# error is an output like any other (RENDER-FAILED, with helm's message; the whole render fails, so the other
# templates' output is gone) – FIND exits 0 and shows it, never crashes or hides it. [] still renders: no error.
test_render_failed() {
  chart "$B" before; chart "$A" after; repo "$RP"
  printf 'kind: X\nusers:\n{{- range .Values.items }}\n- {{ .name }}\n{{- end }}\n' > "$A/charts/app/templates/users.yaml"
  fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:items
  [ "$RC" = 0 ] || fail_if "a render error must not stop FIND, got $RC: $(head -3 "$T/err")"
  want "[$(case_of '[one item]') | .changed_by_pr[].templates[] | select(.template == \"RENDER-FAILED\") | .lines | map(select(test(\"can.t evaluate field name\"))) | length > 0]" '[true]' "the error with helm's message"
  want "[$(case_of '[one item]') | .changed_by_pr[].templates[] | select(.template == \"app/templates/configmap.yaml\") | .lines[0]]" '["(template output removed)"]' "the rest of the output is gone – said so"
  want "[$(case_of '[]') | .changed_by_pr[].templates[].template | select(. == \"RENDER-FAILED\")]" '[]' "an empty list renders fine"
}
t "[render] render error for an input -> shown as RENDER-FAILED, exit 0" "FIND_ONLY_PROFILES=default FIND_KEYS=app:items ... (users.yaml reads .name of text items)" test_render_failed

crash_charts() {  # main fails for groups without sel (len of nil); the PR fixes that and changes only clusterrole + helper
  groups_chart; local d
  for d in "$B" "$A"; do printf '{{- define "app.role" -}}\nrole: r1\n{{- end }}\n' > "$d/charts/app/templates/_helpers.tpl"
    printf 'kind: ViaHelper\n{{ include "app.role" . }}\n' > "$d/charts/app/templates/viahelper.yaml"
    printf 'kind: Plain\nname: {{ .Values.name }}\n' > "$d/charts/app/templates/plain.yaml"; done
  sed -i 's/r1/r2/' "$A/charts/app/templates/_helpers.tpl"; echo 'kind: Fresh' > "$A/charts/app/templates/fresh.yaml"
  printf '{{- range .Values.groups }}\n---\nkind: G\nn: {{ len .sel }}\n{{- end }}\n' > "$B/charts/app/templates/groups.yaml"
}
CO='.changed_by_pr[].templates[] | select(.collateral != null) | .template | sub(".*/"; "")'
CR="FIND_ONLY_PROFILES=default FIND_KEYS=app:groups ... (main: len of a missing field fails; the PR fixes it)"

# Situation: main crashes for an input, the PR fixes the crash. Expect: templates that are the same on main (rendered
# alone) are collateral; what the PR really changes is NOT: its own lines (configmap), via a helper (viahelper), a new
# template (fresh), the template that crashed (groups), the crash itself. PR #62: nginx-secret & co were asked for.
test_crash_fixed() {
  crash_charts; fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:groups; [ "$RC" = 0 ] || fail_if "must exit 0, got $RC: $(head -3 "$T/err")"
  want "[$(case_of '[real item without sel]') | $CO]" '["clusterrole.yaml","deployment.yaml","plain.yaml"]' "same output only (the PR's clusterrole rules are off in this profile)"
  want "[$(case_of '[real item without sel]') | .changed_by_pr[].templates[] | select(.collateral == null) | .template | sub(\".*/\"; \"\")]" \
    '["RENDER-FAILED","configmap.yaml","fresh.yaml","groups.yaml","viahelper.yaml"]' "everything the PR changes still asks for a test"
  want "[$(case_of '[real item without sel]') | .changed_by_pr[].templates[] | select(.template | test(\"viahelper\")) | .lines[]]" '["-role: r1","+role: r2"]' "the real changed lines, not 'new output'"
  want "[$(case_of '[real item]') | $CO]" '[]' "no crash: nothing is collateral"
}
t "[collateral] main crashes, the PR does not -> only templates unchanged on main are collateral" "$CR" test_crash_fixed

# Situation: a template main cannot render alone either (its helper crashes). Expect: not collateral – in doubt, ask.
test_crash_doubt() {
  crash_charts; local d; for d in "$B" "$A"; do printf 'kind: Doubt\n{{ include "app.n" . }}\n' > "$d/charts/app/templates/doubt.yaml"; done
  printf '{{- define "app.n" -}}\n{{ range .Values.groups }}n: {{ len .sel }}{{ end }}\n{{- end }}\n' >> "$B/charts/app/templates/_helpers.tpl"
  printf '{{- define "app.n" -}}\nn: 1\n{{- end }}\n' >> "$A/charts/app/templates/_helpers.tpl"
  fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:groups
  want "[$(case_of '[real item without sel]') | .changed_by_pr[].templates[] | select(.template | test(\"doubt\")) | .collateral]" '[null]' "cannot be compared -> a test is asked for"
}
t "[collateral][neg] template that main cannot render alone -> not collateral" "$CR + a helper that fails" test_crash_doubt

# Situation: the other way round: main renders, the PR refuses the input. Expect: all templates that went away are
# collateral (no test can render them), the failure itself is not.
test_refused() {
  chart "$B" before; chart "$A" after; repo "$RP"
  printf '{{- if eq (toString .Values.protectDisabled) "true" }}{{ fail "no" }}{{ end }}\n' > "$A/charts/app/templates/stop.yaml"
  fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:protectDisabled
  want "[$(case_of true) | .changed_by_pr[].templates[] | select(.collateral == null) | .template]" '["RENDER-FAILED"]' "only the failure asks for a test"
  want "[$(case_of true) | $CO]" '["clusterrole.yaml","configmap.yaml","deployment.yaml"]' "the rest is listed with the reason"
}
t "[collateral] the PR refuses an input -> gone templates are collateral, the failure is not" "a new template that fails for true" test_refused

# Situation: main and the PR both crash for the same input. Expect: same reason, only another line number or another
# helper on the way = unchanged-by-pr (no test can tell the two apart: PR 37 text-special, PR 64 null); another
# message = a change that asks for a test.
same_crash() {  # same_crash <main: templates/stop.yaml> <PR: templates/stop.yaml>
  chart "$B" before; chart "$A" after; repo "$RP"; local d
  for d in "$B" "$A"; do printf '{{- define "app.cut" -}}\n{{ trunc 3 .Values.name }}\n{{- end }}\n' > "$d/charts/app/templates/_helpers.tpl"; done
  printf '{{- define "app.via" -}}\n{{ include "app.cut" . }}\n{{- end }}\n' >> "$A/charts/app/templates/_helpers.tpl"
  printf "$1" > "$B/charts/app/templates/stop.yaml"; printf "$2" > "$A/charts/app/templates/stop.yaml"
  fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:name; [ "$RC" = 0 ] || fail_if "must exit 0, got $RC: $(head -3 "$T/err")"
}
test_same_crash() {
  same_crash 'kind: S\nn: {{ include "app.cut" . }}\n' 'kind: S\nm: 1\nn: {{ include "app.via" . }}\n'
  want "$(case_of null) | .status" '"unchanged-by-pr"' "null: the same error, reached through another helper"
  want "$(case_of null) | .questions" '[]' "nothing to ask about something the PR does not change"
  want "$(case_of unset) | .status" '"observed"' "an input that renders is still a change"
  same_crash 'kind: S\nn: x: {{ .Values.replicas }}\n' 'kind: S\nm: 1\nn: x: {{ .Values.replicas }}\n'
  want "$(case_of unset) | .status" '"unchanged-by-pr"' "the same YAML error one line further down"
}
t "[same-crash] both sides crash for the same reason -> unchanged-by-pr" "FIND_ONLY_PROFILES=default FIND_KEYS=app:name ... (trunc of null, YAML error one line lower)" test_same_crash
test_other_crash() {
  same_crash '{{ fail "name is wrong" }}\n' '{{ fail "name must be a text" }}\n'
  want "$(case_of unset) | [.changed_by_pr[].templates[].template]" '["RENDER-FAILED"]' "the installer reads another message"
}
t "[same-crash][neg] both sides crash, another message -> still a case" "... ({{ fail }} with another text)" test_other_crash

# Situation: the PR adds a whole chart. Expect: before = CHART-ABSENT, every case shows new output, exit 0.
test_chart_absent() {
  chart "$B" before; chart "$A" after; repo "$RP"; mkdir -p "$A/charts/new/templates"
  printf 'apiVersion: v2\nname: new\nversion: 0.1.0\n' > "$A/charts/new/Chart.yaml"; printf 'k: true\n' > "$A/charts/new/values.yaml"
  printf 'kind: ConfigMap\ndata:\n  k: "{{ .Values.k }}"\n' > "$A/charts/new/templates/cm.yaml"
  yq -i '.new = {"namespace": "n", "profiles": [{"name": "p", "base": "values.yaml", "file": "app/default.yaml"}]}' "$RP/ci/values-profiles/profiles.yaml"
  fnd FIND_KEYS=new:k; [ "$RC" = 0 ] || fail_if "must exit 0, got $RC: $(head -3 "$T/err")"
  want "[$(case_of true) | .changed_by_pr[0].templates | map(.template)]" '[["CHART-ABSENT","new/templates/cm.yaml"]]' "absent before, new output after"
}
t "[chart] chart created by the PR -> before CHART-ABSENT, cases show new output" "FIND_KEYS=new:k ... (chart new only after)" test_chart_absent

# ============================================================== STABILITY ===

# Situation: the webhook's random certificate (genCA) is rendered in the admission profile. Expect: masked like
# render-profiles.sh – no unstable render, exit 0.
test_mask() { main; want '.summary.unstable_renders' '0' "random certificate masked"; want '.unstable' '[]' "nothing unstable"; }
t "[stable] random webhook certificate masked -> stable" "$R" test_mask

# Situation: the PR adds a random value no mask knows (randAlphaNum). Expect: exit 3 (incomplete), listed under
# unstable with the template – an unstable render must never be compared as if it were a behaviour change.
test_unstable() {
  chart "$B" before; chart "$A" after; repo "$RP"; echo '  r: {{ randAlphaNum 8 }}' >> "$A/charts/app/templates/configmap.yaml"
  fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:protectDisabled
  [ "$RC" = 3 ] || fail_if "an unstable render must exit 3, got $RC"
  want '[.unstable[] | .templates[]] | unique' '["app/templates/configmap.yaml"]' "the unstable template is named"
  want '[.unstable[] | .side] | unique' '["after"]' "only the PR side is unstable"
}
t "[stable] random output in a template -> exit 3, template listed under unstable" "... + '  r: {{ randAlphaNum 8 }}' in configmap.yaml" test_unstable

# ============================================================ BIG / PARALLEL ===

# Situation: the PR's changed lines are very long (30 lines x 6000 characters, more than one command argument may
# hold). Expect: exit 0 and every case with its lines – PR #62 gave an EMPTY list with exit 0 here (2026-12-24).
test_big() {
  chart "$B" before; chart "$A" after; repo "$RP"
  printf 'kind: Big\nd:\n{{- range $i := until 40 }}\n- "{{ $i }}{{ $.Values.protectDisabled }}{{ repeat 6000 "x" }}"\n{{- end }}\n' > "$A/charts/app/templates/big.yaml"
  fnd FIND_ONLY_PROFILES=default FIND_KEYS=app:protectDisabled; [ "$RC" = 0 ] || fail_if "must exit 0, got $RC: $(head -c 300 "$T/err")"
  want '.summary.cases' '7' "all cases there"
  want "[$(case_of true) | .changed_by_pr[].templates[] | select(.template | test(\"big\")) | (.lines | length), .truncated]" '[30,13]' "30 lines kept, the rest counted"
}
t "[big] changed lines over 128 KB -> complete list (not empty with exit 0)" "$R + a template with 40 lines of 6000 characters" test_big

# Situation: the last step (writing cases.json) fails. Expect: exit 2, never 0 – an empty list must not look like "done".
test_write_fails() {
  chart "$B" before; chart "$A" after; repo "$RP"; mkdir -p "$T/bin"; local real; real=$(command -v jq)
  printf '#!/bin/sh\ncase "$*" in *not_covered_yet*) exit 5;; esac\nexec %s "$@"\n' "$real" > "$T/bin/jq"; chmod +x "$T/bin/jq"
  fnd "PATH=$T/bin:$PATH" FIND_ONLY_PROFILES=default FIND_KEYS=app:protectDisabled; [ "$RC" = 2 ] || fail_if "must exit 2, got $RC"
}
t "[big][neg] cases.json cannot be written -> exit 2, not an empty list with exit 0" "a jq that fails on the last step" test_write_fails

# Situation: 1 render at a time vs 8. Expect: exactly the same cases.json; a wrong number exits 2.
test_jobs() {
  chart "$B" before; chart "$A" after; repo "$RP"; local one
  fnd FIND_JOBS=1 FIND_KEYS=app:protectDisabled; one=$OUT; fnd FIND_JOBS=8 FIND_KEYS=app:protectDisabled
  [ -n "$one" ] && [ "$one" = "$OUT" ] || fail_if "FIND_JOBS=8 must give the same output as FIND_JOBS=1"
  fnd FIND_JOBS=0 FIND_KEYS=app:protectDisabled; [ "$RC" = 2 ] || fail_if "FIND_JOBS=0 must exit 2, got $RC"
}
t "[jobs] 8 renders at the same time -> same result as one by one; FIND_JOBS=0 -> exit 2" "FIND_JOBS=1 / 8 / 0 ..." test_jobs

# ================================================================= REPRO ===

# Situation: the repro command of a case. Expect: run from a checkout of the PR, it renders exactly what the case
# says (text "false": flag false, no networkpolicies; unset: the placeholder).
test_repro() {
  main; local d=$T/co; mkdir -p "$d"; cp -R "$A/charts" "$d/"; cp -R "$RP/ci" "$d/"
  local r out; r=$(jq -r "$(case_of '"false"') | .repro" <<<"$OUT"); out=$(cd "$d" && bash -c "$r" 2>&1)
  grep -q -- '--protect_disabled=false' <<<"$out" || fail_if "repro of \"false\" must render the flag false: $r"
  grep -q networkpolicies <<<"$out" && fail_if "repro of \"false\" must NOT render networkpolicies (text false is truthy)"
  r=$(jq -r "$(case_of unset) | .repro" <<<"$OUT"); out=$(cd "$d" && bash -c "$r" 2>&1)
  grep -q -- '--protect_disabled=_PROTECT_DISABLED_' <<<"$out" || fail_if "repro of unset must render the placeholder: $r"
  r=$(jq -r "$(case_of null) | .repro" <<<"$OUT"); out=$(cd "$d" && bash -c "$r" 2>&1)
  grep -q networkpolicies <<<"$out" || fail_if "repro of null must render networkpolicies: $r"
}
t "[repro] repro commands reproduce the case (\"false\", unset, null)" "$R, then run .repro of the case in a PR checkout" test_repro

# ============================================================ REAL PR 66 ===

# Situation: the real PR #66 (origin/pr/66 vs its merge base with origin/main), profiles default + protect-admission.
# Expect: FIND alone rediscovers all three missed cases: unset placeholder, text "false" (question), ""/null (question).
test_real_pr66() {
  if ! git -C "$REPO" rev-parse -q --verify origin/pr/66 > /dev/null || ! git -C "$REPO" rev-parse -q --verify origin/main > /dev/null; then
    SKIP="git refs origin/pr/66 or origin/main missing – git fetch origin pull/66/head:refs/remotes/origin/pr/66"; return; fi
  local mb; mb=$(git -C "$REPO" merge-base origin/main origin/pr/66); mkdir -p "$B" "$A"
  git -C "$REPO" archive "$mb" charts | tar -x -C "$B"; git -C "$REPO" archive origin/pr/66 charts | tar -x -C "$A"; RP=$REPO
  fnd "FIND_ONLY_PROFILES=default protect-admission"; [ "$RC" = 0 ] || fail_if "must exit 0, got $RC: $(head -3 "$T/err")"
  want '[.keys[] | "\(.chart):\(.key)"]' '["kubequery:uptycsProtectDisabled"]' "the changed key, found by the analyzer"
  want "[$(case_of unset) | (.inputs | length), (.notes[0] | test(\"_UPTYCS_PROTECT_DISABLED_\"))]" '[1,true]' "edge 3: placeholder"
  want "[$(case_of '"false"') | .status, (.inputs | length)]" '["question",1]' "edge 4: text false is its own case, a question"
  want "[$(case_of '""') | .status, [.inputs[].label]]" '["question",["\"\"","null"]]' "empty/null: a question"
  want '.keys[0].impact.templates_changed_by_key_rendered' '["kubequery/templates/clusterrole.yaml","kubequery/templates/configmap.yaml","kubequery/templates/service-webhook-gatekeeper.yaml","kubequery/templates/service-webhook.yaml","kubequery/templates/templates.gatekeeper.sh_constrainttemplate.yaml","kubequery/templates/validating-webhooks.yaml"]' "all 6 templates the key changes"
  want '.keys[0].impact.read_but_never_rendered' '["templates/NOTES.txt"]' "NOTES.txt said not checked"
}
t "[pr66-real] real PR #66 -> placeholder, text \"false\" and \"\"/null rediscovered, 6 templates" \
  "git archive <merge-base>/origin/pr/66 charts into before/after; FIND_ONLY_PROFILES='default protect-admission' ci/scripts/find-cases.sh before after" test_real_pr66

# ---------------------------------------------------------------- summary ---
echo
echo "FIND tests: $PASS passed, $FAILN failed, $SKIPN skipped, $((PASS + FAILN + SKIPN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
