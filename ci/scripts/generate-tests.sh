#!/usr/bin/env bash
# =============================================================================
# generate-tests.sh – D4: rule-based test generator. Reads a PR spec (ci/specs/pr-<N>.yaml) and writes
# DRAFT helm-unittest tests for every values key in it: "key set -> rendered here" and
# "key at chart default -> not rendered / default kept", for every values profile where the key shows up
# somewhere new (e.g. node-group DaemonSets).
#
# How it finds WHERE a key renders (auto-detect, agreed 2026-12-04): for each profile it renders the
# chart with the key at its chart default and again with a marker value (gen-marker-<n> for text,
# the opposite for true/false, +1 for numbers, {gen-marker-<n>: gen-marker-<n>} for an empty map) and
# compares the two outputs field by field. Fields that differ between two renders WITHOUT any change
# (random certs) are ignored. A key that changes nothing in any profile is an ERROR: the spec says it
# must render.
#
# The spec decides what is correct; the generator only finds where. The output is a DRAFT: the
# pipeline runner reviews it against the spec's expected_behavior before committing.
#
# Usage (from the repo root, inside the CI tool image, with the charts to generate from in charts/ –
# in Jenkins the developer branch's charts after the Chart branch stage):
#   ci/scripts/generate-tests.sh ci/specs/pr-<N>.yaml            # writes ci/generated/pr-<N>/<chart>_test.yaml
#   ci/scripts/generate-tests.sh --force ci/specs/pr-<N>.yaml    # overwrite an existing draft
# Env: OUT_DIR (default ci/generated/pr-<N>), PROFILES (default ci/values-profiles/profiles.yaml)
# Exit codes: 0 = tests written and they pass on these charts (warnings possible),
#             1 = a key renders nowhere / generated tests fail / spec rejected, 2 = usage error.
# =============================================================================
set -uo pipefail

FORCE=no
[ "${1:-}" = --force ] && { FORCE=yes; shift; }
SPEC=${1:-}
PROFILES=${PROFILES:-ci/values-profiles/profiles.yaml}
[ -n "$SPEC" ] && [ $# -eq 1 ] || { echo "Usage: $0 [--force] ci/specs/pr-<N>.yaml" >&2; exit 2; }
[ -f "$PROFILES" ] || { echo "ERROR: run from the repo root ($PROFILES not found)" >&2; exit 2; }

# ------------------------------------------------------------------ spec must be valid first
if ! out=$(ci/scripts/check-spec.sh "$SPEC" 2>&1); then
  echo "$out"; echo; echo "ERROR: fix the spec first – tests are only generated from a complete spec."; exit 1
fi
PR=$(yq '.pr' "$SPEC"); TITLE=$(yq '.title' "$SPEC"); TYPE=$(yq '.type' "$SPEC")
OUT_DIR=${OUT_DIR:-ci/generated/pr-$PR}
TAG="gen pr-$PR"
if [ -d "$OUT_DIR" ] && [ -n "$(ls -A "$OUT_DIR" 2>/dev/null)" ] && [ "$FORCE" != yes ]; then
  echo "ERROR: $OUT_DIR already has generated tests – tests are generated ONCE and then reviewed/committed."
  echo "  To regenerate on purpose (spec changed): $0 --force $SPEC"; exit 1
fi

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT_DIR"
ERRORS=(); WARNINGS=(); MARK_N=0

# ------------------------------------------------------------------ helpers
# flatten <render dir> <chart> -> TSV: template kind apiVersion name pathJSON pathString valueJSON (one line per leaf)
flatten() {
  local dir=$1 chart=$2 f t
  [ -d "$dir/$chart/templates" ] || return 0
  for f in $(cd "$dir/$chart/templates" && find . -name '*.yaml' | sort); do
    t="templates/${f#./}"
    yq -o=json -I0 '.' "$dir/$chart/templates/$f" | jq -r --arg t "$t" '
      select(. != null and type == "object")
      | [.kind // "", .apiVersion // "", (.metadata.name // "")] as $id
      | paths((type != "object" and type != "array") or length == 0) as $p
      | [$t, $id[0], $id[1], $id[2], ($p | tojson),
         ($p | map(if type == "number" then "[\(.)]"
                   elif test("^[A-Za-z0-9_]+$") then ".\(.)"
                   else "[\"\(.)\"]" end) | join("") | ltrimstr(".")),
         (getpath($p) | tojson)] | join("\t")'
  done
}
# render <chart> <ns> <base> <profile file> <args> <override file or ""> <out dir>
render() {
  local extra=(); [ -n "$6" ] && extra=(-f "$6")
  # shellcheck disable=SC2086  # helmArgs must split into words
  helm template "$1" "charts/$1" -n "$2" -f "charts/$1/$3" -f "ci/values-profiles/$4" $5 "${extra[@]}" --output-dir "$7" > /dev/null 2> "$7.err"
}
pfield() { yq ".\"$1\".profiles[$2].$3 // \"${4:-}\"" "$PROFILES"; }   # pfield <chart> <index> <field> [default]
yq_path() { local out="" s; local IFS=.; for s in $1; do out+=".\"$s\""; done; printf '%s' "$out"; }   # a.b-c -> ."a"."b-c"

# ------------------------------------------------------------------ per chart
for chart in $(yq '.values_keys | keys | .[]' "$SPEC"); do
  default_ns=$(yq ".\"$chart\".namespace" "$PROFILES")
  nprof=$(yq ".\"$chart\".profiles | length" "$PROFILES")
  # profile order: default first, then the rest as listed
  order=$(yq ".\"$chart\".profiles | to_entries | sort_by(.value.name != \"default\") | .[].key" "$PROFILES")
  TESTS="$WORK/$chart.tests"; : > "$TESTS"
  NT=0
  # Baseline per profile, rendered twice with >= 1 s in between: leaves that differ are random (webhook certs,
  # time-based names) and are never asserted. The key at its chart default = the profile as it is.
  for pass in 1 2; do
    [ $pass = 2 ] && sleep 1
    for i in $order; do
      pname=$(pfield "$chart" "$i" name); B0="$WORK/base-$chart-$pname"; mkdir -p "$B0"
      if ! render "$chart" "$(pfield "$chart" "$i" namespace "$default_ns")" "$(pfield "$chart" "$i" base)" \
                  "$(pfield "$chart" "$i" file)" "$(pfield "$chart" "$i" helmArgs)" "" "$B0/A$pass"; then
        echo "ERROR: $chart profile $pname does not render on these charts: $(head -2 "$B0/A$pass.err")"; exit 1
      fi
      [ $pass = 1 ] || { flatten "$B0/A1" "$chart" | sort > "$B0/a1.tsv"; flatten "$B0/A2" "$chart" | sort > "$B0/a2.tsv"; }
    done
  done

  while IFS= read -r key; do
    [ -n "$key" ] || continue
    if [[ "$key" == *"[]"* ]]; then
      WARNINGS+=("$chart: '$key' is a list-item key – the generator cannot invent list entries; write these tests by hand (see spec expected_behavior)")
      continue
    fi
    MARK_N=$((MARK_N + 1)); marker="gen-marker-$MARK_N"
    ypath=$(yq_path "$key")
    SEEN="$WORK/seen"; : > "$SEEN"           # locations already covered by an emitted test (template|kind|name|path)
    found=no; manual=""
    for i in $order; do
      p=".\"$chart\".profiles[$i]"
      pname=$(yq "$p.name" "$PROFILES"); base=$(yq "$p.base" "$PROFILES"); pfile=$(yq "$p.file" "$PROFILES")
      ns=$(yq "$p.namespace // \"$default_ns\"" "$PROFILES"); hargs=$(yq "$p.helmArgs // \"\"" "$PROFILES")
      # chart default of the key = chart values.yaml, overridden by the profile's base file
      dflt=$(yq -o=json -I0 "$ypath" "charts/$chart/$base" 2>/dev/null)
      { [ -n "$dflt" ] && [ "$dflt" != null ]; } || dflt=$(yq -o=json -I0 "$ypath" "charts/$chart/values.yaml" 2>/dev/null)
      [ -n "$dflt" ] || dflt=null
      dtype=$(jq -r 'type' <<<"$dflt")
      case "$dtype" in
        string|null) mval="\"$marker\"" ;;
        boolean)     mval=$(jq -c 'not' <<<"$dflt") ;;
        number)      mval=$(jq -c '. + 1' <<<"$dflt") ;;
        object)      if [ "$(jq 'length' <<<"$dflt")" = 0 ]; then mval="{\"$marker\": \"$marker\"}"
                     else manual="default is a non-empty map – the generator cannot choose a changed value"; break; fi ;;
        array)       manual="default is a list – the generator cannot invent list entries"; break ;;
      esac
      R="$WORK/r-$chart-$MARK_N-$pname"; mkdir -p "$R"; B0="$WORK/base-$chart-$pname"
      yq -n "$ypath = $mval" > "$R/b.yaml"
      if ! render "$chart" "$ns" "$base" "$pfile" "$hargs" "$R/b.yaml" "$R/B"; then
        manual="setting $key=$mval breaks rendering in profile $pname: $(head -1 "$R/B.err")"; break
      fi
      flatten "$R/B" "$chart" | sort > "$R/b.tsv"
      # "not set by the customer" = key at its chart default. The shared baseline is the profile as it is; if
      # the profile itself sets the key (e.g. nodegroups sets priorityClassName), render a baseline with the
      # key at its chart default instead – twice, 1 s apart, so time-based defaults are seen as random.
      A1="$B0/a1.tsv"; A2="$B0/a2.tsv"
      if [ "$(yq "$ypath != null" "ci/values-profiles/$pfile")" = true ]; then
        yq -n "$ypath = $dflt" > "$R/a.yaml"
        render "$chart" "$ns" "$base" "$pfile" "$hargs" "$R/a.yaml" "$R/A1" && sleep 1 \
          && render "$chart" "$ns" "$base" "$pfile" "$hargs" "$R/a.yaml" "$R/A2" \
          || { if grep -q 'execution error at' "$R/A1.err"; then
                 # the chart REFUSES this combination on purpose (a fail message) – a valid negative case, not a
                 # generator problem: no test generated for this profile, QA covers it with a failedTemplate test
                 WARNINGS+=("$chart/$pname: chart refuses $key at its chart default $dflt for this profile (on purpose: $(grep -o 'execution error at.*' "$R/A1.err" | head -1 | cut -c1-160)) – no test generated here; cover it by hand with a 'failedTemplate' test")
               else
                 ERRORS+=("$chart/$pname: chart does not render with $key at its chart default $dflt: $(head -1 "$R/A1.err")")
               fi; continue; }
        flatten "$R/A1" "$chart" | sort > "$R/a1.tsv"; flatten "$R/A2" "$chart" | sort > "$R/a2.tsv"
        A1="$R/a1.tsv"; A2="$R/a2.tsv"
      fi
      # changes A -> B, ignoring leaves that are random (differ between A1 and A2)
      awk -F'\t' -v OFS='\t' -v marker="$marker" '
        FNR == 1 { fi++ }
        { k = $1 FS $2 FS $3 FS $4 FS $5; d = $1 FS $2 FS $3 FS $4 }
        fi == 1 { a1[k] = $7; ps[k] = $6; da[d] = 1; next }
        fi == 2 { if (!(k in a1) || a1[k] != $7) rnd[k] = 1; next }
        { b[k] = $7; ps[k] = $6; db[d] = 1 }
        END {
          for (d in db) if (!(d in da)) print "DOC_ADD", d
          for (d in da) if (!(d in db)) print "DOC_DEL", d
          for (k in b) { split(k, f, FS); d = f[1] FS f[2] FS f[3] FS f[4]
            if (k in rnd) { if (index(b[k], marker) && (d in da)) print "RND_MARK", k, ps[k], b[k]; continue }
            if (!(d in da)) { if (index(b[k], marker)) print "NEW_DOC_MARK", k, ps[k], b[k]; continue }
            if (!(k in a1)) print "SET", k, ps[k], "-", b[k]
            else if (a1[k] != b[k]) print "CHG", k, ps[k], a1[k], b[k] }
          for (k in a1) { split(k, f, FS); d = f[1] FS f[2] FS f[3] FS f[4]
            if ((k in rnd) || !(d in db) || (k in b)) continue
            print "DEL", k, ps[k], a1[k] } }' "$A1" "$A2" "$R/b.tsv" | sort > "$R/changes.tsv"
      [ -s "$R/changes.tsv" ] || continue
      found=yes
      # emit only if this profile shows the key somewhere not covered yet
      awk -F'\t' '{ print $2 "|" $3 "|" $5 "|" $6 }' "$R/changes.tsv" | sort -u > "$R/sig"
      new=$(comm -23 "$R/sig" "$SEEN")
      [ -n "$new" ] || continue
      sort -u "$SEEN" "$R/sig" -o "$SEEN"

      # ---- write the two tests (key set / key at chart default) for this profile
      vals="[$( [ "$base" != values.yaml ] && printf '../%s, ' "$base")../../../ci/values-profiles/$pfile]"
      caps=$(grep -o -- '--api-versions [^ ]*' <<<"$hargs" | awk '{print $2}' | paste -sd, - | sed 's/,/, /g')
      templates=$(cut -f2 "$R/changes.tsv" | sort -u | paste -sd, - | sed 's/,/, /g')
      where=$(awk -F'\t' '{ print $3 " " $5 }' "$R/changes.tsv" | sort -u | head -3 | paste -sd, - | sed 's/,/, /g')
      ndocs=$(awk -F'\t' '{ print $3 " " $5 }' "$R/changes.tsv" | sort -u | wc -l)
      [ "$ndocs" -gt 3 ] && where+=" (+$((ndocs - 3)) more)"
      # objects the generated value REMOVES (DOC_DEL) are named as such – "rendered in" would be wrong
      list3() { sort -u | awk 'NR<=3' | paste -sd, - | sed 's/,/, /g'; }
      where_del=$(awk -F'\t' '$1=="DOC_DEL" { print $3 " " $5 }' "$R/changes.tsv" | list3)
      where_add=$(awk -F'\t' '$1!="DOC_DEL" { print $3 " " $5 }' "$R/changes.tsv" | list3)
      repro="helm template $chart charts/$chart -n $ns -f charts/$chart/$base -f ci/values-profiles/$pfile $hargs"
      shown_d=$(jq -c '.' <<<"$dflt")
      for side in set default; do
        NT=$((NT + 1)); pos=$(wc -c < "$TESTS")
        if [ $side = set ]; then
          if [ -z "$where_del" ]; then name="[$TAG] $key set (profile $pname) -> rendered in $where"
          elif [ -z "$where_add" ]; then name="[$TAG] $key set (profile $pname) -> NOT created: $where"
          else name="[$TAG] $key set (profile $pname) -> rendered in $where_add; NOT created: $where_del"; fi
          setv=$mval
          cmt="Customer: sets $key (generated value $mval) on top of profile $pname.
  #   Expect:   the value reaches $where – as the spec says (review: matches expected_behavior.positive?)."
        else
          if [ -z "$where_add" ]; then name="[$TAG] $key left at chart default $shown_d (profile $pname) -> still created: $where"
          elif [ -n "$where_del" ]; then name="[$TAG] $key left at chart default $shown_d (profile $pname) -> not rendered: $where_add; still created: $where_del"
          else name="[$TAG] $key left at chart default $shown_d (profile $pname) -> generated value not rendered in $where"; fi
          setv=$dflt
          cmt="Customer: does not set $key (chart default $shown_d) on top of profile $pname.
  #   Expect:   nothing from the set-case appears – same output as before the PR (review: matches expected_behavior.negative?)."
        fi
        {
          echo "  # $cmt"
          echo "  # Repro:    $repro --set-json '$key=$setv'"
          echo "  - it: $(jq -Rn --arg s "$name" '$s')"
          echo "    templates: [$templates]"
          echo "    release: {namespace: $ns}"
          [ -n "$caps" ] && echo "    capabilities: {apiVersions: [$caps]}"
          echo "    values: $vals"
          echo "    set:"
          echo "      $key: $setv"
          echo "    asserts:"
        } >> "$TESTS"
        NA=0
        while IFS=$'\t' read -r what tpl kind api dname pjson pstr aval bval; do
          sel="        template: $tpl"
          [ -n "$dname" ] && sel+=$'\n'"        documentSelector: {path: metadata.name, value: $(jq -Rn --arg s "$dname" '$s')}"
          doc="{kind: $kind, apiVersion: $api, name: $(jq -Rn --arg s "$dname" '$s'), any: true}"
          qp=$(jq -Rn --arg s "$pstr" '$s')
          case "$what" in
            DOC_ADD) if [ $side = set ]; then echo "      - containsDocument: $doc"; else echo "      - containsDocument: $doc"; echo "        not: true"; fi
                     echo "        template: $tpl" ;;
            DOC_DEL) if [ $side = set ]; then echo "      - containsDocument: $doc"; echo "        not: true"; else echo "      - containsDocument: $doc"; fi
                     echo "        template: $tpl" ;;
            RND_MARK) # random by default (e.g. time-based), the marker when set
                     bval=$aval
                     if [ $side = set ]; then
                       if [ "$bval" = "\"$marker\"" ]; then echo "      - equal: {path: $qp, value: $bval}"
                       else echo "      - matchRegex: {path: $qp, pattern: $marker}"; fi
                     else echo "      - notMatchRegex: {path: $qp, pattern: $marker}  # default value is random (changes per render)"; fi
                     echo "$sel" ;;
            NEW_DOC_MARK)  # document only exists in the set-case: check the marker field there
                     bval=$aval
                     [ $side = set ] || continue
                     if [ "$bval" = "\"$marker\"" ]; then echo "      - equal: {path: $qp, value: $bval}"
                     else echo "      - matchRegex: {path: $qp, pattern: $marker}"; fi
                     echo "$sel" ;;
            SET|CHG) v=$bval; [ $side = default ] && v=$aval
                     if [ $side = default ] && [ "$what" = SET ]; then echo "      - notExists: {path: $qp}"
                     elif [ ${#v} -gt 200 ] && [[ "$v" == *"$marker"* ]]; then
                       echo "      - matchRegex: {path: $qp, pattern: $marker}"
                     elif [ ${#v} -gt 200 ] && [ $side = default ] && [[ "$bval" == *"$marker"* ]]; then
                       echo "      - notMatchRegex: {path: $qp, pattern: $marker}"
                     elif [ ${#v} -gt 200 ]; then
                       echo "      # long text at $pstr changes too – not asserted here (covered by the snapshot)"; continue
                     else echo "      - equal: {path: $qp, value: $v}"; fi
                     echo "$sel" ;;
            DEL)     if [ $side = set ]; then echo "      - notExists: {path: $qp}"; else echo "      - equal: {path: $qp, value: $aval}"; fi
                     echo "$sel" ;;
          esac
          NA=$((NA + 1))
        done < "$R/changes.tsv" >> "$TESTS"
        echo >> "$TESTS"
        if [ "$NA" = 0 ]; then   # only long text changed (no marker in it): a test without asserts is an error
          head -c "$pos" "$TESTS" > "$TESTS.cut" && mv "$TESTS.cut" "$TESTS"; NT=$((NT - 1))
          [ $side = set ] && WARNINGS+=("$chart: '$key' (profile $pname) only changes long text (e.g. the flags list) – not asserted, the snapshot covers it; write a test by hand if the spec needs it")
        fi
      done
    done
    if [ -n "$manual" ]; then
      WARNINGS+=("$chart: '$key' – $manual; write these tests by hand")
    elif [ "$found" = no ]; then
      ERRORS+=("$chart: '$key' changes NOTHING in any profile (${nprof} profiles tried) – the spec says it must render. Typo in the spec, the key only works together with another setting (write that test by hand), or the PR does not use it in a template yet")
    fi
  done < <(yq ".values_keys.\"$chart\"[]" "$SPEC")

  [ "$NT" -gt 0 ] || continue
  F="$OUT_DIR/${chart}_test.yaml"
  {
    echo "# ============================================================================="
    echo "# GENERATED DRAFT by ci/scripts/generate-tests.sh from $SPEC (D4, rule-based) – $TYPE: $TITLE"
    echo "#"
    echo "# Each values key of the spec was set to a generated value (gen-marker-<n>, the opposite true/false,"
    echo "# +1, or {gen-marker-<n>: gen-marker-<n>}) and the chart output compared with the key at its chart"
    echo "# default, per values profile. Only profiles where the key shows up somewhere NEW get tests."
    echo "#"
    echo "# REVIEW BEFORE COMMITTING (the spec decides what is correct, not this file):"
    echo "#   1. Every '-> rendered in ...' place is what expected_behavior says (positive / edge)."
    echo "#   2. Every 'left at chart default' test matches expected_behavior.negative."
    echo "#   3. Spec lines no generated test covers -> write those tests by hand (see WARNINGs of the run)."
    echo "# Run:  docker run --rm -v \"\$PWD\":/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 helm unittest -f 'tests/pr${PR}_generated_test.yaml' charts/$chart"
    echo "#       (copy this file to charts/$chart/tests/pr${PR}_generated_test.yaml first)"
    echo "# ============================================================================="
    echo "suite: $(jq -Rn --arg s "$chart | generated pr-$PR: $TITLE" '$s')"
    echo "release: {name: $chart}"
    echo "tests:"
    cat "$TESTS"
  } > "$F"
  echo "wrote $F ($NT tests)"

  # ---- self-check: the draft must pass on the charts it was generated from
  C="$WORK/selfcheck/$chart"; mkdir -p "$WORK/selfcheck"
  cp -r "charts/$chart" "$C"; mkdir -p "$WORK/ci"; cp -r ci/values-profiles "$WORK/ci/"
  # tests/ may not exist (a chart without tests yet): create it, else the copy fails and 0 tests "pass"
  rm -f "$C"/tests/*_test.yaml; mkdir -p "$C/tests"; cp "$F" "$C/tests/pr${PR}_generated_test.yaml"
  if ! sc=$(cd "$WORK/selfcheck" && helm unittest "$chart" 2>&1); then
    if grep -qE 'unmarshal errors|already (defined|set in map)' <<<"$sc"; then
      # helm template accepts duplicate YAML keys, helm-unittest does not: the CHART output is broken
      ERRORS+=("$chart: some generated tests FAIL because the chart renders a duplicate YAML key for that profile (CHART bug, not a generator bug – see known_bugs_test.yaml). Remove those tests from the draft; the known-bug test covers the case:"$'\n'"$(grep -E -B1 'unmarshal errors|already (defined|set in map)' <<<"$sc" | grep -E -- '- \[' | head -10)")
    else
      ERRORS+=("$chart: the generated tests FAIL on the charts they were generated from (generator bug – do not commit):"$'\n'"$(grep -E 'FAIL|Error|- \[' <<<"$sc" | head -10)")
    fi
  else
    # passing is not enough: every written test must have RUN (0 of N run = nothing proven)
    np=$(grep -oE 'Tests: +[0-9]+ passed' <<<"$sc" | grep -oE '[0-9]+'); np=${np:-0}
    if [ "$np" -ne "$NT" ]; then
      ERRORS+=("$chart: the self-check ran $np of the $NT generated tests – nothing proves the draft passes (generator bug – do not commit)")
    else
      echo "ok    $F passes on the current charts (Tests: $np passed, all $NT written)"
    fi
  fi
done

echo
for w in "${WARNINGS[@]}"; do echo "WARNING: $w"; done
for e in "${ERRORS[@]}"; do echo "ERROR: $e"; done
if [ ${#ERRORS[@]} -gt 0 ]; then echo "FAILED: see ERROR lines above."; exit 1; fi
if [ -z "$(ls -A "$OUT_DIR" 2>/dev/null)" ]; then
  rmdir "$OUT_DIR" 2>/dev/null
  echo "NOTHING GENERATED: no key of $SPEC can be generated – write the tests by hand."; exit 0
fi
echo "DONE: review $OUT_DIR against the spec's expected_behavior, then commit it."
