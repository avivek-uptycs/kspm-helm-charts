#!/usr/bin/env bash
# =============================================================================
# pr-checks.sh – C1: the fast checks every chart PR must pass. The Jenkinsfile calls one stage at a
# time; developers run "all" on their laptop before pushing. Same script, same result everywhere.
#
# Usage (from the repo root, inside the CI tool image):
#   ci/scripts/pr-checks.sh all         # every stage; keeps going after a failure, summary at the end
#   ci/scripts/pr-checks.sh <stage>     # one stage: lint | unit | snapshots | schemas
#
#   lint       helm lint --strict, every chart with every base values file used by a profile
#   unit       helm unittest for every chart (charts/<chart>/tests/*_test.yaml)
#   snapshots  ci/scripts/check-snapshots.sh – chart output unchanged vs. reviewed snapshots
#   schemas    ci/scripts/validate-schemas.sh – Kubernetes would accept the output (K8S_VERSIONS)
#
# Each stage also writes its output to $RESULTS_DIR/<stage>.log (default ci-results/), which Jenkins archives.
# Exit codes: 0 = passed, 1 = a check failed, 2 = usage error.
# =============================================================================
set -uo pipefail

STAGES="lint unit snapshots schemas"
PROFILES=ci/values-profiles/profiles.yaml
RESULTS_DIR=${RESULTS_DIR:-ci-results}
usage() { echo "Usage: $0 all | $(tr ' ' '|' <<<"$STAGES")" >&2; exit 2; }

[ $# -eq 1 ] || usage
[ -f "$PROFILES" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
case " $STAGES all " in *" $1 "*) ;; *) echo "ERROR: unknown stage '$1'" >&2; usage ;; esac
CHARTS=$(yq 'keys | .[]' "$PROFILES") || { echo "ERROR: $PROFILES is not valid YAML" >&2; exit 2; }

stage_lint() {
  local chart base rc=0
  for chart in $CHARTS; do
    for base in $(yq ".\"$chart\".profiles[].base" "$PROFILES" | sort -u); do
      echo "--- helm lint --strict charts/$chart -f charts/$chart/$base"
      helm lint --strict "charts/$chart" -f "charts/$chart/$base" || rc=1
    done
  done
  return $rc
}
stage_unit() {
  local chart rc=0
  for chart in $CHARTS; do
    echo "--- helm unittest charts/$chart"
    helm unittest "charts/$chart" || rc=1
  done
  return $rc
}
stage_snapshots() { ci/scripts/check-snapshots.sh; }
stage_schemas()   { ci/scripts/validate-schemas.sh; }

repro() {   # how to run the same stage by hand
  echo "docker run --rm --network=host -u \$(id -u):\$(id -g) -v \$PWD:/workspace bparekhuptycs/kspm:helm-ci-tools-1.0 ci/scripts/pr-checks.sh $1"
}

run_stage() {   # run_stage <stage> – prints and logs, returns the stage result
  local s=$1 rc
  mkdir -p "$RESULTS_DIR"
  echo "================================================================ $s"
  "stage_$s" 2>&1 | tee "$RESULTS_DIR/$s.log"
  rc=${PIPESTATUS[0]}
  if [ "$rc" = 0 ]; then echo "STAGE $s: PASSED"
  else echo "STAGE $s: FAILED – see the messages above (log: $RESULTS_DIR/$s.log)"; echo "  Repro: $(repro "$s")"; fi
  return "$rc"
}

if [ "$1" != all ]; then run_stage "$1"; exit $?; fi

declare -A RESULT; failed=0
for s in $STAGES; do
  if run_stage "$s"; then RESULT[$s]=PASSED; else RESULT[$s]=FAILED; failed=1; fi
done
echo
echo "================================================================ summary"
for s in $STAGES; do printf '  %-10s %s\n' "$s" "${RESULT[$s]}"; done
if [ "$failed" = 0 ]; then echo "ALL PR CHECKS PASSED"; exit 0; fi
echo "PR CHECKS FAILED – fix the FAILED stages above; repro one stage with: $(repro '<stage>')"
exit 1
