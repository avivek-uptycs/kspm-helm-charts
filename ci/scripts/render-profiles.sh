#!/usr/bin/env bash
# =============================================================================
# render-profiles.sh – render every values profile of every chart to YAML files.
#
# Usage:   ci/scripts/render-profiles.sh <output-dir>
# Output:  <output-dir>/<chart>/<profile>.yaml   (one file per entry in ci/values-profiles/profiles.yaml)
#
# Each file is exactly what "helm template" produces for that customer setup, except values
# that are random on every render (webhook TLS cert/key, caBundle), which are replaced by a
# fixed marker so two renders of the same chart are always identical.
# Run from the repo root. Needs helm and yq (both are in the CI tool image).
# Env: RENDER_CHARTS = space-separated charts to render (default: every chart in profiles.yaml).
# =============================================================================
set -euo pipefail

OUT=${1:?"usage: $0 <output-dir>"}
PROFILES=ci/values-profiles/profiles.yaml
[ -f "$PROFILES" ] || { echo "ERROR: $PROFILES not found – run from the repo root" >&2; exit 2; }

# kubequery generates a new self-signed webhook certificate on every render (genCA in
# templates/validating-webhooks.yaml). Mask it, otherwise every snapshot check would fail.
MASK='s/^([[:space:]]*(tls\.crt|tls\.key|caBundle):).*/\1 "<MASKED: random cert generated on every render>"/'

for chart in ${RENDER_CHARTS:-$(yq 'keys | .[]' "$PROFILES")}; do   # RENDER_CHARTS: only these charts (mutation testing)
  default_ns=$(yq ".\"$chart\".namespace" "$PROFILES")
  count=$(yq ".\"$chart\".profiles | length" "$PROFILES")
  mkdir -p "$OUT/$chart"
  for i in $(seq 0 $((count - 1))); do
    p=".\"$chart\".profiles[$i]"
    name=$(yq "$p.name" "$PROFILES")
    base=$(yq "$p.base" "$PROFILES")
    file=$(yq "$p.file" "$PROFILES")
    ns=$(yq "$p.namespace // \"$default_ns\"" "$PROFILES")
    args=$(yq "$p.helmArgs // \"\"" "$PROFILES")
    # shellcheck disable=SC2086  # helmArgs must split into separate words
    if ! helm template "$chart" "charts/$chart" -n "$ns" \
          -f "charts/$chart/$base" -f "ci/values-profiles/$file" $args > "$OUT/$chart/$name.yaml.tmp" 2> "$OUT/$chart/$name.err"; then
      echo "ERROR: helm template failed for $chart/$name:" >&2
      cat "$OUT/$chart/$name.err" >&2
      echo "Repro: helm template $chart charts/$chart -n $ns -f charts/$chart/$base -f ci/values-profiles/$file $args" >&2
      exit 1
    fi
    sed -E "$MASK" "$OUT/$chart/$name.yaml.tmp" > "$OUT/$chart/$name.yaml"
    rm -f "$OUT/$chart/$name.yaml.tmp" "$OUT/$chart/$name.err"
  done
done
