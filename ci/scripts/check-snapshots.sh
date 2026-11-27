#!/usr/bin/env bash
# =============================================================================
# check-snapshots.sh – Step 5: has the chart output changed?
#
# A snapshot is the saved, reviewed output of "helm template" for one customer profile:
#   charts/<chart>/tests/snapshots/<profile>.yaml
#
# Usage (from the repo root):
#   ci/scripts/check-snapshots.sh            # CHECK: fail if any output differs from its snapshot
#   ci/scripts/check-snapshots.sh --update   # UPDATE: rewrite snapshots after an intended change
#
# Exit codes: 0 = all match (or updated), 1 = output changed / snapshot missing or extra, 2 = usage error.
# =============================================================================
set -euo pipefail

MODE=check
case "${1:-}" in
  "")       ;;
  --update) MODE=update ;;
  *) echo "ERROR: unknown option '$1'. Usage: $0 [--update]" >&2; exit 2 ;;
esac

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
"$(dirname "$0")/render-profiles.sh" "$TMP"

if [ "$MODE" = update ]; then
  for dir in "$TMP"/*/; do
    chart=$(basename "$dir")
    dest="charts/$chart/tests/snapshots"
    rm -rf "$dest"; mkdir -p "$dest"
    cp "$dir"*.yaml "$dest/"
    echo "updated $dest ($(ls "$dest" | wc -l) profiles)"
  done
  echo "Review the change with 'git diff charts/*/tests/snapshots' and commit it with your chart change."
  exit 0
fi

failed=0; checked=0
for dir in "$TMP"/*/; do
  chart=$(basename "$dir")
  snapdir="charts/$chart/tests/snapshots"
  for new in "$dir"*.yaml; do
    profile=$(basename "$new" .yaml); snap="$snapdir/$profile.yaml"; checked=$((checked + 1))
    if [ ! -f "$snap" ]; then
      echo "FAIL  $chart/$profile – no snapshot yet (new profile?). Create it with: ci/scripts/check-snapshots.sh --update"
      failed=1; continue
    fi
    if diff -q "$snap" "$new" > /dev/null; then
      echo "ok    $chart/$profile"
    else
      echo "FAIL  $chart/$profile – chart output changed (- snapshot / + now):"
      # dyff names the resource and field that changed (e.g. "...resources.limits.memory (apps/v1/DaemonSet/uptycs/uptycs-osquery)").
      # It ignores pure formatting/order changes, so fall back to a line diff when it reports nothing.
      details=$(dyff between --omit-header "$snap" "$new" 2>/dev/null || true)
      if [ -z "$(echo "$details" | tr -d '[:space:]')" ]; then
        details=$(diff -u --label "snapshot $snap" --label "now" "$snap" "$new" || true)
      fi
      echo "$details" | sed 's/^/      /'
      failed=1
    fi
  done
  # snapshots whose profile was removed from profiles.yaml
  for snap in "$snapdir"/*.yaml; do
    [ -e "$snap" ] || continue
    [ -f "$dir$(basename "$snap")" ] || { echo "FAIL  $chart/$(basename "$snap" .yaml) – snapshot exists but the profile is no longer in profiles.yaml (delete it or run --update)"; failed=1; }
  done
done

echo
if [ "$failed" = 0 ]; then
  echo "PASSED: $checked profiles, chart output identical to the snapshots."
else
  cat <<'EOF'
FAILED: the chart output is different from the saved snapshots.
  - Change NOT intended?  It is a regression: fix the chart. The diff above shows which resource/line moved.
  - Change intended?      Run  ci/scripts/check-snapshots.sh --update , check 'git diff charts/*/tests/snapshots'
                          and commit the updated snapshots in the same PR so the reviewer sees the output change.
  Repro one profile:      helm template <chart> charts/<chart> -n <ns> -f charts/<chart>/<base> -f ci/values-profiles/<file>
                          (exact values per profile: ci/values-profiles/profiles.yaml)
EOF
  exit 1
fi
