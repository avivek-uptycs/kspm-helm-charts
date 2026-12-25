#!/usr/bin/env bash
# =============================================================================
# check-spec.sh – D3: is a PR spec file complete and correct?
#
# A spec (ci/specs/pr-<N>.yaml, written by the pipeline runner) says what a chart PR must do. D4 will
# generate tests from it, so a vague or wrong spec means wrong tests. This check rejects every spec that
# is incomplete – it never fills anything in. Format and rules: ci/specs/README.md.
#
# Usage (from the repo root, inside the CI tool image):
#   ci/scripts/check-spec.sh ci/specs/pr-60.yaml
#   SPEC_FILE=ci/specs/pr-60.yaml ci/scripts/check-spec.sh
#
# Checks against the charts in this workspace: in Jenkins with CHART_BRANCH set these are the developer
# branch's charts (Chart branch stage runs first), so values keys added by the PR are found.
# Env: JUNIT_FILE (write JUnit XML), CATALOG (default ci/features/catalog.yaml),
#      PROFILES (default ci/values-profiles/profiles.yaml, lists the charts).
#      CHANGED_CHARTS (D6, set by pr-checks.sh when CHART_BRANCH is tested): the charts the branch really changes
#      (space-separated, may be empty) -> extra check: the spec's charts: list must be exactly these.
#      CHANGED_FILES: the changed chart files (one per line) – only used to name them in the message.
# Exit codes: 0 = spec OK (warnings possible), 1 = spec rejected, 2 = usage error.
# =============================================================================
set -uo pipefail

CATALOG=${CATALOG:-ci/features/catalog.yaml}
PROFILES=${PROFILES:-ci/values-profiles/profiles.yaml}
SPEC=${1:-${SPEC_FILE:-}}
# shellcheck source=lib/junit.sh
. "$(dirname "$0")/lib/junit.sh"

[ -n "$SPEC" ] || { echo "Usage: $0 ci/specs/pr-<N>.yaml   (or SPEC_FILE=...)" >&2; exit 2; }
[ -f "$PROFILES" ] || { echo "ERROR: run from the repo root ($PROFILES not found)" >&2; exit 2; }
[ -f "$CATALOG" ] || { echo "ERROR: $CATALOG not found" >&2; exit 2; }

ALLOWED_TOP="pr jira type title charts feature values_keys expected_behavior"
OPTIONAL_TOP="untested_cases"   # FIND cases (find-cases.sh) not tested on purpose, each with a reason – check-cases.sh
TYPES="feature bugfix regression refactor"
CHARTS=$(yq 'keys | .[]' "$PROFILES" | tr '\n' ' ')
CLASS="spec.$(basename "$SPEC" .yaml)"
junit_open "${JUNIT_FILE:-}" "spec"
REJECTED=0; WARNINGS=()

# Unfinished text: TODO & co, or "..." standing alone or ending the line. Inside a value it is an example, not a gap
# (host:5000/...:5.0.7 – a good line was rejected for it, unbiased test on PR 37)
UNFINISHED='\b(TODO|TBD|FIXME|XXX)\b|(^|[[:space:]])\.\.\.|\.\.\.[[:space:]]*$'
# report <check name> <errors...> – one result line per check, one JUnit case per check
ERRS=()
err()  { ERRS+=("$1"); }
warn() { WARNINGS+=("$1"); }
report() {
  if [ ${#ERRS[@]} -eq 0 ]; then
    echo "ok    $1"; junit_pass "$CLASS" "$1"
  else
    echo "FAIL  $1"; printf '        - %s\n' "${ERRS[@]}"
    junit_fail "$CLASS" "$1" "${ERRS[0]}" "$(printf '%s\n' "${ERRS[@]}")"; REJECTED=1
  fi
  ERRS=()
}
finish() {
  local w
  for w in "${WARNINGS[@]}"; do echo "WARNING: $w"; done
  junit_close
  echo
  if [ "$REJECTED" = 0 ]; then echo "PASSED: spec $SPEC is complete."; exit 0; fi
  echo "FAILED: spec $SPEC is rejected – fix every line marked '-' above (format: ci/specs/README.md)."
  exit 1
}
q() { yq "$1" "$SPEC" 2>/dev/null; }      # read from the spec
in_list() { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }

echo "Spec: $SPEC   charts known: $CHARTS"

# ------------------------------------------------------------------ 1. file
case "$SPEC" in
  /*|*..*)       err "path must be relative inside the repo, without '..' (got $SPEC)" ;;
  ci/specs/*)    ;;
  *)             err "spec files live in ci/specs/ (got $SPEC)" ;;
esac
NAME=$(basename "$SPEC")
[[ "$NAME" =~ ^pr-([1-9][0-9]*)\.yaml$ ]] || err "file name must be pr-<PR number>.yaml, e.g. pr-70.yaml (got $NAME)"
FILE_PR=${BASH_REMATCH[1]:-}
if [ ${#ERRS[@]} -eq 0 ]; then
  if [ ! -f "$SPEC" ]; then err "file not found: $SPEC (is it committed on helm-automation?)"
  elif ! yq '.' "$SPEC" > /dev/null 2>&1; then err "not valid YAML: $(yq '.' "$SPEC" 2>&1 | head -1)"
  elif [ "$(q 'tag')" != "!!map" ]; then err "must be a YAML map (key: value lines), see ci/specs/TEMPLATE.yaml"
  fi
fi
if [ ${#ERRS[@]} -eq 0 ]; then
  # yq keeps only the LAST of two equal keys – a doubled block would silently lose half the spec
  dup=$(grep -E '^[A-Za-z_]+:' "$SPEC" | cut -d: -f1 | sort | uniq -d | tr '\n' ' ')
  [ -z "$dup" ] || err "key written twice: $dup– merge them into one"
  dup=$(grep -E '^  (positive|negative|edge):' "$SPEC" | cut -d: -f1 | sort | uniq -d | tr -d ' ' | tr '\n' ' ')
  [ -z "$dup" ] || err "expected_behavior: key written twice: $dup– merge them into one list"
fi
report "file: ci/specs/pr-<N>.yaml, valid YAML"
[ "$REJECTED" = 0 ] || finish

# ------------------------------------------------------------------ 2. fields
for k in $(q 'keys | .[]'); do
  in_list "$k" "$ALLOWED_TOP $OPTIONAL_TOP" || err "unknown key '$k' (typo?) – allowed: $ALLOWED_TOP (optional: $OPTIONAL_TOP)"
done
for k in $ALLOWED_TOP; do
  [ "$(q "has(\"$k\")")" = true ] || err "missing key '$k' – copy it from ci/specs/TEMPLATE.yaml"
done
PR=$(q '.pr'); TYPE=$(q '.type'); JIRA=$(q '.jira'); TITLE=$(q '.title')
if [ "$(q 'has("pr")')" = true ]; then
  if [ "$(q '.pr | tag')" != "!!int" ]; then err "pr must be a plain number like 70 (got '$PR')"
  elif [ -n "$FILE_PR" ] && [ "$PR" != "$FILE_PR" ]; then err "pr: $PR does not match the file name $NAME – one of them is wrong"
  fi
fi
if [ "$(q 'has("jira")')" = true ]; then
  [ "$(q '.jira | tag')" = "!!str" ] && [[ "$JIRA" =~ ^([A-Z][A-Z0-9]+-[1-9][0-9]*|none)$ ]] \
    || err "jira must be a Jira key like CON-1234, or none if the PR has no ticket (got '$JIRA')"
fi
if [ "$(q 'has("type")')" = true ]; then
  in_list "$TYPE" "$TYPES" || err "type must be one of: $TYPES (got '$TYPE')"
fi
if [ "$(q 'has("title")')" = true ]; then
  if [ "$(q '.title | tag')" != "!!str" ] || [ "${#TITLE}" -lt 10 ]; then err "title must be one line of at least 10 characters describing the change (got '$TITLE')"
  elif [ "$(printf '%s' "$TITLE" | wc -l)" != 0 ]; then err "title must be ONE line"
  fi
fi
SPEC_CHARTS=""
if [ "$(q 'has("charts")')" = true ]; then
  if [ "$(q '.charts | tag')" != "!!seq" ] || [ "$(q '.charts | length')" = 0 ]; then
    err "charts must be a list with at least one chart, e.g. [k8sosquery] (known: $CHARTS)"
  else
    SPEC_CHARTS=$(q '.charts[]' | tr '\n' ' ')
    for c in $SPEC_CHARTS; do in_list "$c" "$CHARTS" || err "charts: unknown chart '$c' (known: $CHARTS)"; done
    d=$(q '.charts[]' | sort | uniq -d | tr '\n' ' '); [ -z "$d" ] || err "charts: listed twice: $d"
  fi
fi
report "fields: pr, jira, type, title, charts"

# ------------------------------------------------------------------ 3. feature id (link to the catalog)
FEATURE=$(q '.feature')
if [ "$(q 'has("feature")')" = true ]; then
  if ! [[ "$FEATURE" =~ ^([a-z0-9]+)\.[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
    err "feature must be a catalog id <chart>.<feature-name>, e.g. k8sosquery.priority-class (got '$FEATURE')"
  else
    fchart=${BASH_REMATCH[1]}
    in_list "$fchart" "$SPEC_CHARTS" || err "feature '$FEATURE' belongs to chart '$fchart', which is not in charts: [$SPEC_CHARTS]"
    known=$(yq ".features[] | select(.id == \"$FEATURE\") | .id" "$CATALOG")
    if [ -z "$known" ]; then
      if [ "$TYPE" = feature ]; then
        warn "feature '$FEATURE' is NEW (not in $CATALOG yet) – add it to the catalog when the PR is merged"
      else
        err "feature '$FEATURE' is not in $CATALOG – a $TYPE changes an EXISTING feature; use its id (ci/scripts/check-catalog.sh lists them)"
      fi
    fi
  fi
fi
report "feature: catalog id"

# ------------------------------------------------------------------ 4. values keys
NKEYS=0
if [ "$(q 'has("values_keys")')" = true ]; then
  if [ "$(q '.values_keys | tag')" != "!!map" ]; then
    err "values_keys must be a map chart -> list of keys, e.g. {k8sosquery: [daemonset.priorityClassName]} (use {} for none)"
  else
    for c in $(q '.values_keys | keys | .[]'); do
      in_list "$c" "$SPEC_CHARTS" || { err "values_keys: chart '$c' is not in charts: [$SPEC_CHARTS]"; continue; }
      if [ "$(q ".values_keys.\"$c\" | tag")" != "!!seq" ]; then err "values_keys.$c must be a list of keys"; continue; fi
      d=$(q ".values_keys.\"$c\"[]" | sort | uniq -d | tr '\n' ' '); [ -z "$d" ] || err "values_keys.$c: listed twice: $d"
      while IFS= read -r key; do
        [ -n "$key" ] || continue
        NKEYS=$((NKEYS + 1))
        if ! [[ "$key" =~ ^[A-Za-z0-9_-]+(\[\])?(\.[A-Za-z0-9_-]+(\[\])?)*$ ]]; then
          err "values_keys.$c: '$key' is not a values path – write it like daemonset.priorityClassName (list items: daemonset.volumes[].hostPath)"
          continue
        fi
        # check the part before the first [] (list items may be empty by default) exists in values.yaml
        path=${key%%\[\]*}; expr="."; IFS=. read -ra parts <<<"$path"; last=${parts[-1]}
        for p in "${parts[@]::${#parts[@]}-1}"; do expr+=" | .[\"$p\"]"; done
        expr+=" | has(\"$last\")"
        if [ "$(yq "$expr" "charts/$c/values.yaml" 2>/dev/null)" != true ]; then
          err "values_keys.$c: '$path' is not in charts/$c/values.yaml of the branch under test – typo, or the PR does not add it to values.yaml (document every new key there)"
        fi
      done < <(q ".values_keys.\"$c\"[]")
    done
    for c in $SPEC_CHARTS; do
      [ "$(q ".values_keys | has(\"$c\")")" = true ] || [ "$TYPE" != feature ] \
        || warn "values_keys has no entry for chart '$c' – D4 can only generate tests from values keys"
    done
    [ "$NKEYS" -gt 0 ] || [ "$TYPE" != feature ] \
      || warn "feature without values_keys (always on) – D4 cannot generate tests for it; write them by hand"
  fi
fi
report "values_keys: every key exists in the chart's values.yaml"

# ------------------------------------------------------------------ 5. expected behaviour
case "$TYPE" in
  feature) NEED="positive negative edge" ;;
  bugfix)  NEED="positive negative" ;;
  *)       NEED="positive" ;;
esac
if [ "$(q 'has("expected_behavior")')" = true ]; then
  if [ "$(q '.expected_behavior | tag')" != "!!map" ]; then
    err "expected_behavior must be a map with lists positive / negative / edge"
  else
    for k in $(q '.expected_behavior | keys | .[]'); do
      in_list "$k" "positive negative edge" || err "expected_behavior: unknown key '$k' – allowed: positive, negative, edge"
    done
    for k in positive negative edge; do
      [ "$(q ".expected_behavior | has(\"$k\")")" = true ] || { in_list "$k" "$NEED" && err "expected_behavior.$k is missing – a $TYPE needs: $NEED"; continue; }
      if [ "$(q ".expected_behavior.$k | tag")" != "!!seq" ]; then err "expected_behavior.$k must be a list of sentences (- \"...\")"; continue; fi
      n=$(q ".expected_behavior.$k | length")
      [ "$n" -gt 0 ] || ! in_list "$k" "$NEED" || err "expected_behavior.$k is empty – a $TYPE needs at least one $k line"
      i=0
      while [ "$i" -lt "$n" ]; do
        line=$(q ".expected_behavior.${k}[$i]"); tag=$(q ".expected_behavior.${k}[$i] | tag"); i=$((i + 1))
        if [ "$tag" != "!!str" ]; then err "expected_behavior.$k line $i must be a sentence in quotes (got $tag '$line')"; continue; fi
        if [[ "$line" =~ ^\<.*\>$ ]] || grep -qiE "$UNFINISHED" <<<"$line"; then
          err "expected_behavior.$k line $i is a placeholder ('$line') – write what the chart must render"
        elif [ "${#line}" -lt 15 ]; then
          err "expected_behavior.$k line $i is too short to test ('$line') – say the situation AND the expected output"
        fi
      done
    done
    d=$(q '.expected_behavior[][]' | sort | uniq -d | head -1)
    [ -z "$d" ] || err "expected_behavior: same line written twice: '$d'"
  fi
fi
report "expected_behavior: positive / negative / edge complete for type ${TYPE:-?}"

# ------------------------------------------------------------------ 5b. untested_cases (optional)
# A FIND case nobody tests must say why, so QA can judge it; whether the case exists and may be skipped (a question
# case may not) is checked by check-cases.sh against cases.json.
if [ "$(q 'has("untested_cases")')" = true ]; then
  if [ "$(q '.untested_cases | tag')" != "!!seq" ]; then
    err "untested_cases must be a list of {case: <case ID>, reason: \"...\"}"
  else
    n=$(q '.untested_cases | length'); i=0
    while [ "$i" -lt "$n" ]; do
      e=".untested_cases[$i]"; i=$((i + 1))
      if [ "$(q "$e | tag")" != "!!map" ]; then err "untested_cases entry $i must be {case: <case ID>, reason: \"...\"}"; continue; fi
      for k in $(q "$e | keys | .[]"); do in_list "$k" "case reason" || err "untested_cases entry $i: unknown key '$k' – allowed: case, reason"; done
      cid=$(q "$e.case // \"\""); why=$(q "$e.reason // \"\"")
      [[ "$cid" =~ ^[a-z0-9-]+\.[A-Za-z0-9_.-]+:[a-z0-9-]+$ ]] \
        || err "untested_cases entry $i: case '$cid' is not a case ID like kubequery.uptycsProtectDisabled:text – copy it from cases.json"
      if [ "$(q "$e.reason | tag")" != "!!str" ] || [ "${#why}" -lt 15 ] || grep -qiE "$UNFINISHED" <<<"$why"; then
        err "untested_cases entry $i ($cid): reason missing, too short or a placeholder – say why no test is needed"
      fi
    done
    d=$(q '.untested_cases[].case' | sort | uniq -d | head -1)
    [ -z "$d" ] || err "untested_cases: case '$d' written twice"
  fi
  report "untested_cases: every entry a case ID with a reason"
fi

# ------------------------------------------------------------------ 6. charts match the branch (D6)
# Only when a chart branch is tested: a spec for the wrong chart generates tests for the wrong chart, and the
# chart the branch really changes gets none.
if [ -n "${CHANGED_CHARTS+x}" ]; then
  for c in $CHANGED_CHARTS; do
    in_list "$c" "$SPEC_CHARTS" || err "the branch changes charts/$c ($(grep "^charts/$c/" <<<"${CHANGED_FILES:-}" | head -3 | tr '\n' ' ')...) but charts: [${SPEC_CHARTS% }] does not list $c – add it"
  done
  for c in $SPEC_CHARTS; do
    in_list "$c" "$CHANGED_CHARTS" || err "charts: lists $c, but the branch changes nothing in charts/$c – remove it (or is the branch incomplete?)"
  done
  n=${CHANGED_CHARTS% }; report "charts: match the charts the branch changes (${n:-none})"
fi

finish
