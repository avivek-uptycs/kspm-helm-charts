#!/usr/bin/env bash
# =============================================================================
# validate-schemas.sh – B4: would Kubernetes accept what the chart produces?
#
# Renders every values profile (ci/values-profiles/profiles.yaml) and checks each resource
# against the official Kubernetes schema of every Kubernetes version in K8S_VERSIONS, using
# kubeconform in strict mode. Catches, without a cluster: misspelled fields, wrong types
# ("4" vs 4), fields removed in a newer Kubernetes, missing required fields.
#
# Usage (from the repo root):
#   ci/scripts/validate-schemas.sh
#   K8S_VERSIONS="1.29.0 1.33.0" SCHEMA_CACHE=.cache/kubeconform ci/scripts/validate-schemas.sh
#
# Settings (environment variables; Jenkins passes them as job parameters):
#   K8S_VERSIONS   Kubernetes versions to check, space separated   (default "1.29.0 1.33.0")
#   SCHEMA_CACHE   folder for downloaded schemas, reused next run   (default .cache/kubeconform)
#                  First run downloads them; later runs need no network for known kinds.
#   CHECK_TIMEOUT  seconds one profile/version check may take             (default 120)
# Non-standard kinds (OpenShift SecurityContextConstraints) use pinned schemas in ci/schemas/.
# Kinds that CANNOT be schema-checked are skipped by name (SKIP_KINDS below) and shown in every
# result line as "Skipped: N"; the real API server checks them in the cluster install tests (Phase E).
#
# Known chart bugs are listed in ci/schemas/known-failures.yaml (override: KNOWN_FAILURES=<file>).
# JUNIT_FILE=<file> also writes a JUnit report: one test case per profile and Kubernetes version,
# known chart bugs as "skipped" (with bug id and jira) – used by Jenkins (C4).
#
# Exit codes: 0 = all valid (or only known bugs), 1 = a resource is invalid / has no schema / chart does not render,
#             2 = usage or setup error (bad version, wrong folder, unknown option).
# =============================================================================
set -euo pipefail

[ $# -eq 0 ] || { echo "ERROR: unknown argument '$1'. Settings are environment variables, see the header of $0" >&2; exit 2; }
[ -f ci/values-profiles/profiles.yaml ] || { echo "ERROR: run from the repo root" >&2; exit 2; }

K8S_VERSIONS=${K8S_VERSIONS:-"1.29.0 1.33.0"}
SCHEMA_CACHE=${SCHEMA_CACHE:-.cache/kubeconform}
CHECK_TIMEOUT=${CHECK_TIMEOUT:-120}   # seconds per profile/version
[ -n "$(echo "$K8S_VERSIONS" | tr -d '[:space:]')" ] || { echo "ERROR: K8S_VERSIONS is empty" >&2; exit 2; }
for v in $K8S_VERSIONS; do
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "ERROR: K8S_VERSIONS: '$v' is not a full version like 1.33.0" >&2; exit 2; }
done
mkdir -p "$SCHEMA_CACHE"

# Kinds without a usable schema. Keep this list short; each entry needs a reason.
#   CustomResourceDefinition – kubequery's Gatekeeper ConstraintTemplate CRD (Protect + Gatekeeper).
#       The public schema refers to itself and kubeconform hangs on it (tested 2026-11-27).
#   AllowlistSynchronizer    – k8sosquery GKE Autopilot allowlist (auto.gke.io/v1). Google publishes no schema.
SKIP_KINDS="CustomResourceDefinition,AllowlistSynchronizer"
echo "Kubernetes versions: $K8S_VERSIONS   schema cache: $SCHEMA_CACHE   not schema-checked: $SKIP_KINDS"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
# shellcheck source=lib/junit.sh
. "$(dirname "$0")/lib/junit.sh"
junit_open "${JUNIT_FILE:-}" "schemas"
if ! "$(dirname "$0")/render-profiles.sh" "$TMP" > "$TMP/render.log" 2>&1; then
  cat "$TMP/render.log" >&2
  echo "FAILED: a profile does not render, so nothing could be validated (see the error above)." >&2
  exit 1
fi

# Known chart bugs: a failure is "known" when its profile is listed and the error text is EXACTLY "error".
KNOWN=${KNOWN_FAILURES:-ci/schemas/known-failures.yaml}
[ -f "$KNOWN" ] || { echo "ERROR: $KNOWN not found" >&2; exit 2; }
nknown=$(yq '.known // [] | length' "$KNOWN") || { echo "ERROR: $KNOWN is not valid YAML" >&2; exit 2; }
for i in $(seq 0 $((nknown - 1))); do
  for field in bug profiles error impact jira owner review_by; do
    val=$(yq ".known[$i].$field // \"\"" "$KNOWN")
    [ -n "$val" ] || { echo "ERROR: $KNOWN entry $((i + 1)) has no '$field' (every field is required, see the file header)" >&2; exit 2; }
  done
  rb=$(yq ".known[$i].review_by" "$KNOWN")
  [[ "$rb" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "ERROR: $KNOWN entry $((i + 1)): review_by '$rb' must be YYYY-MM-DD" >&2; exit 2; }
done
declare -A USED   # known entry index -> 1 when it matched at least once
# known_bug <chart/profile> <error text> : prints the entry index that explains it exactly, or nothing
known_bug() {
  local i
  for i in $(seq 0 $((nknown - 1))); do
    if yq -e ".known[$i].profiles[] | select(. == \"$1\")" "$KNOWN" > /dev/null 2>&1 &&
       [ "$(yq ".known[$i].error" "$KNOWN")" = "$2" ]; then echo "$i"; return; fi
  done
}

failed=0; checked=0; nknownhits=0
for v in $K8S_VERSIONS; do
  echo "== Kubernetes $v"
  for f in "$TMP"/*/*.yaml; do
    chart=$(basename "$(dirname "$f")"); profile=$(basename "$f" .yaml); checked=$((checked + 1))
    # -strict: unknown fields and duplicate keys are errors, not silently ignored.
    # No -ignore-missing-schemas: a new kind without a schema must fail, not be skipped.
    # ci/schemas/ first: otherwise kubeconform asks GitHub for the OpenShift schema, gets a 404,
    # and that request sometimes hangs for minutes (seen 2026-11-27: 137 s for one profile).
    # timeout: a schema download from GitHub can hang for minutes (seen with 404s); fail clearly instead.
    rc=0
    res=$(timeout "$CHECK_TIMEOUT" kubeconform -strict -summary -skip "$SKIP_KINDS" -kubernetes-version "$v" -cache "$SCHEMA_CACHE" \
            -schema-location 'ci/schemas/{{.ResourceKind}}_{{.Group}}_{{.ResourceAPIVersion}}.json' \
            -schema-location default \
            "$f" 2>&1) || rc=$?
    if [ "$rc" = 0 ]; then
      echo "ok    $chart/$profile  ($(grep '^Summary' <<<"$res" | sed 's/Summary: //'))"
      junit_pass "schemas.k8s-$v.$chart" "$profile"
      continue
    fi
    # kubeconform itself exits 1 for invalid resources; timeout kills it with 124 (GNU) or 143 (busybox, tool image)
    if [ "$rc" = 124 ] || [ "$rc" = 143 ]; then
      echo "FAIL  $chart/$profile on Kubernetes $v: no result after ${CHECK_TIMEOUT}s – a schema download hung."
      echo "      Re-run the job; if it repeats, check that the agent can reach raw.githubusercontent.com."
      junit_fail "schemas.k8s-$v.$chart" "$profile" "no result after ${CHECK_TIMEOUT}s – a schema download hung"
      failed=1; continue
    fi
    new_errors=""; known_ids=""; kid=""
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      # same text on every machine: drop the temp file name, make the schema path repo-relative
      line=$(sed -E 's|file://[^ ]*/ci/schemas/|ci/schemas/|g' <<<"${line#"$f - "}")
      id=$(known_bug "$chart/$profile" "$line")
      if [ -n "$id" ]; then USED[$id]=1; kid=$id; known_ids+=" $(yq ".known[$id].bug" "$KNOWN")"
      else new_errors+="      $line"$'\n'; fi
    done < <(grep -v '^Summary' <<<"$res")
    if [ -z "$new_errors" ]; then
      echo "known $chart/$profile  (known chart bug$(tr ' ' '\n' <<<"$known_ids" | sort -u | sed '/^$/d; s/^/ #/' | tr -d '\n'), see $KNOWN)"
      nknownhits=$((nknownhits + 1))
      junit_skip "schemas.k8s-$v.$chart" "$profile" "known chart bug #$(yq ".known[$kid].bug" "$KNOWN") (jira: $(yq ".known[$kid].jira" "$KNOWN"), owner: $(yq ".known[$kid].owner" "$KNOWN")) – see $KNOWN"
    else
      echo "FAIL  $chart/$profile on Kubernetes $v:"
      printf '%s' "$new_errors"
      junit_fail "schemas.k8s-$v.$chart" "$profile" "Kubernetes would reject a resource: $(head -1 <<<"$new_errors" | sed 's/^ *//' | cut -c1-200)" "$new_errors"
      failed=1
    fi
  done
done

# Stale entries: the bug no longer shows up, so the chart was probably fixed.
today=$(date +%Y-%m-%d)
for i in $(seq 0 $((nknown - 1))); do
  bug=$(yq ".known[$i].bug" "$KNOWN")
  if [ -z "${USED[$i]:-}" ]; then
    echo "FAIL  known bug #$bug ($(yq ".known[$i].profiles | join(\", \")" "$KNOWN")) in $KNOWN did not occur any more – if the chart was fixed, delete this entry (and update ci/DECISIONS.md); if the error text changed, check the FAIL lines above."
    junit_fail "schemas.known-failures" "bug #$bug ($(yq ".known[$i].profiles | join(\", \")" "$KNOWN"))" "known bug did not occur any more – delete the entry if the chart was fixed"
    failed=1
  fi
  rb=$(yq ".known[$i].review_by" "$KNOWN")
  [[ "$rb" < "$today" ]] && echo "WARNING: known bug #$bug review date $rb has passed – check whether it is still needed (jira: $(yq ".known[$i].jira" "$KNOWN"), owner: $(yq ".known[$i].owner" "$KNOWN"))."
done

junit_close
echo
if [ "$failed" = 0 ]; then
  echo "PASSED: $checked profile/version checks for Kubernetes $K8S_VERSIONS; $nknownhits only show known chart bugs."
  exit 0
fi
cat <<'EOF'
FAILED: Kubernetes would reject (or silently change) at least one resource above.
  "additional properties ... not allowed"  -> misspelled or wrong-level field in the template
  "expected X, but got Y"                  -> wrong type, e.g. a number that must be quoted
  "missing properties"                     -> a required field is not set
  "could not find schema"                  -> a new non-standard kind: add its schema to ci/schemas/
  "failed downloading schema"              -> no internet and schema not in the cache: re-run, or check the agent can reach raw.githubusercontent.com
  Repro one profile:
    helm template <chart> charts/<chart> -n <ns> -f charts/<chart>/<base> -f ci/values-profiles/<file> > /tmp/out.yaml
    kubeconform -strict -summary -skip CustomResourceDefinition,AllowlistSynchronizer -kubernetes-version <version> \
      -schema-location 'ci/schemas/{{.ResourceKind}}_{{.Group}}_{{.ResourceAPIVersion}}.json' -schema-location default /tmp/out.yaml
  (exact values per profile: ci/values-profiles/profiles.yaml)
  Known chart bug that cannot be fixed in this PR? Add it to ci/schemas/known-failures.yaml with a Jira ticket.
EOF
exit 1
