#!/usr/bin/env bash
# =============================================================================
# baseline.sh – the analyzer we have TODAY, as the benchmark measures it (plan piece 3). Piece 4 replaces it.
#
# It uses only the rules already in the pipeline:
#   charts      = chart folders with a changed file, except tests/, .helmignore and *.md (the D6 rule of the
#                 Spec stage and the PR watcher). It does NOT know "metadata only" (Chart.yaml version/icon):
#                 that is piece 4's job, and the benchmark shows what it costs.
#   values_keys = values.yaml / gke-values.yaml leaves that were added, removed or got a new default
#                 (a list or an empty map counts as one leaf). Keys whose MEANING changed with the same
#                 default, and keys the templates read without a default, are not seen.
#   feature     = "" (no rule finds the catalog feature today).
#
# Usage: baseline.sh <before-dir> <after-dir>     each dir holds charts/<chart>/...
# Output (stdout, one JSON object – the analyzer contract of ci/scripts/benchmark.sh):
#   {"charts": ["kubequery"], "values_keys": {"kubequery": ["a.b"]}, "feature": ""}
# Exit codes: 0 = ok, 2 = usage error.
# =============================================================================
set -uo pipefail
[ $# -eq 2 ] && [ -d "$1" ] && [ -d "$2" ] || { echo "Usage: $0 <before-dir> <after-dir>" >&2; exit 2; }
B=$1 A=$2

# every file under charts/ with its checksum, both sides; a path that differs (or exists on one side) = changed
sums() { (cd "$1" && find charts -type f 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$(md5sum < "$f" | cut -c1-32)" "$f"; done); }
changed=$(LC_ALL=C comm -3 <(sums "$B" | LC_ALL=C sort) <(sums "$A" | LC_ALL=C sort) | sed -E 's/^\t//; s/^[0-9a-f]{32} //' | LC_ALL=C sort -u)
charts=$(grep -vE '^charts/[^/]+/(tests/|\.helmignore$)|\.md$' <<<"$changed" | sed -nE 's|^charts/([^/]+)/.*|\1|p' | LC_ALL=C sort -u)

# leaf "path<TAB>json value" of one values file (empty if the file is missing or not YAML)
leaves() {
  [ -f "$1" ] || return 0
  yq -r '.. | select((tag == "!!seq") or (tag == "!!map" and length == 0) or (tag != "!!map" and tag != "!!seq"))
         | select((path | length) > 0) | select(path | map(tag == "!!int") | any | not)
         | (path | join(".")) + "	" + (. | to_json(0))' "$1" 2>/dev/null
}

json='{}'
for c in $charts; do
  keys=$(for f in values.yaml gke-values.yaml; do
    LC_ALL=C comm -3 <(leaves "$B/charts/$c/$f" | LC_ALL=C sort) <(leaves "$A/charts/$c/$f" | LC_ALL=C sort) | sed -E 's/^\t//' | cut -f1
  done | LC_ALL=C sort -u)
  json=$(jq -c --arg c "$c" --arg k "$keys" '. + {($c): ($k | split("\n") | map(select(. != "")))}' <<<"$json")
done
jq -cn --arg charts "$charts" --argjson keys "$json" \
  '{charts: ($charts | split("\n") | map(select(. != ""))), values_keys: $keys, feature: ""}'
