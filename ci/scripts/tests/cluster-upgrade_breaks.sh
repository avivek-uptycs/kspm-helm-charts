#!/usr/bin/env bash
# =============================================================================
# Proves the cluster-upgrade tests can FAIL: breaks ci/scripts/cluster-upgrade.sh on purpose, one break at a time (in a
# copy – the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
# A break that is NOT caught means a test is missing or too weak.
#
# Run (from the repo root, ~3 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/cluster-upgrade_breaks.sh
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/cluster-upgrade.sh; TESTS=ci/scripts/tests/cluster-upgrade_test.sh; VAR=UPGRADE_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export IMAGE_GATE=$PWD/ci/scripts/image-gate.sh   # the copy runs from $TMP: use the real image check (C1b)
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
# The old text must occur exactly once in the script (plain text, no regex).
ONLY=${1:-}   # a part of a break description: run only those
brk() {
  # shellcheck disable=SC2155  # basename cannot fail
  local what=$1 filter=$2 copy="$TMP/$(basename "$SCRIPT")"
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  mkdir -p "$TMP/lib"; cp ci/scripts/lib/junit.sh "$TMP/lib/"; cp ci/scripts/cluster-check.sh "$TMP/"   # the copy runs the real check
  local src old=$3 new=$4 rest n=0; src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null   # bash 5.2: "&" in the new text must stay "&"
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"
  chmod +x "$copy"
  env "$VAR=$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 300 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- usage
brk "arguments silently ignored" "[usage]" '[ $# -eq 0 ] || usage' 'true'
brk "malformed UPGRADE_RELEASES accepted" "[usage]" \
    '    || { echo "ERROR: UPGRADE_RELEASES entry '"'"'$r'"'"' is not <namespace>/<release>" >&2; exit 2; }' '    || true'
brk "UPGRADE_TIMEOUT=0 accepted" "[usage]" 'for v in TIMEOUT WAIT CALL_TIMEOUT; do' 'for v in WAIT CALL_TIMEOUT; do'
# ---- baseline
brk "unhealthy release upgraded anyway" "kubequery pod not ready before" \
    $'Repro: CHECK_RELEASES=$r ci/scripts/cluster-check.sh"\n    worst 1; continue' $'Repro: CHECK_RELEASES=$r ci/scripts/cluster-check.sh"\n    worst 1'
brk "API unreachable is not exit 3" "API unreachable" '    worst 3; later=0' '    worst 1; later=0'
brk "chart folder with another chart upgraded anyway" "another chart than the release runs" \
    'if [ "${bchart%-*}" != "${target%-*}" ]; then' 'if false; then'
brk "missing chart folder goes on" "chart folder missing" '    worst 2; continue' '    worst 2'
# ---- render + secrets
brk "render failure still upgrades" "does not render" $'    worst 1; out=""; continue\n  fi\n  pass "$T_RENDER"' $'    worst 1; out=""\n  fi\n  pass "$T_RENDER"'
brk "dry-run without --hide-secret (Secrets printed)" "[normal][safety] flags" \
    '          --dry-run=server --hide-secret 2>"$TMP/err"); hrc=$?' '          --dry-run=server 2>"$TMP/err"); hrc=$?'
brk "values not reused (customer's values and secrets lost)" "[normal] healthy" \
    '--reset-then-reuse-values --wait \' '--wait \'
brk "error text not redacted" "does not render" 'redact() { sed -E '"'"'s#[A-Za-z0-9+/]{40,}={0,2}#<redacted>#g'"'"'; }' 'redact() { cat; }'
brk "helm's normal output (NOTES, release info) shown" "Secrets: helm stdout" \
    '      --timeout "${TIMEOUT}s" "${FORCE[@]}" >/dev/null 2>"$TMP/err"; urc=$?' '      --timeout "${TIMEOUT}s" "${FORCE[@]}" 2>"$TMP/err"; urc=$?'
brk "text after NOTES: read as objects" "chart without ComplianceRules" \
    '    /^NOTES:/    { if (m) flush(); m = 0 }' '    /^NOTES:/    { next }'
brk "inner checks write their own JUnit (duplicate cluster.check cases)" "[normal] evidence" \
    'JUNIT_FILE=/dev/null BASELINE_FILE' 'BASELINE_FILE'
# ---- bug #12
brk "conflicts counted as no conflict" "agent re-applied N032" \
    "      if grep -q 'Apply failed with .* conflict' <<<\"\$ao\"; then" "      if false; then"
brk "conflict found but upgrade without --force-conflicts" "agent re-applied N032" '      FORCE=(--force-conflicts)' '      :'
brk "--force-conflicts always (hides bug #12 when it is fixed)" "[normal][safety] flags" '  FORCE=()' '  FORCE=(--force-conflicts)'
brk "server dry-run errors ignored" "not a conflict" '    if [ -n "$errors" ]; then' '    if false; then'
# ---- CRDs
brk "CRD difference not reported" "crds/ file differs" '    elif [ -n "$diffs" ]; then' '    elif false; then'
brk "CRD difference made red (a warning only)" "crds/ file differs" \
    '      skip "$T_CRD" "WARNING:' '      worst 1; skip "$T_CRD" "WARNING:'
brk "CRD compare errors ignored" "kubectl diff errors" '    if [ -n "$derr" ]; then' '    if false; then'
# ---- upgrade + after
brk "no --wait on the upgrade" "[normal] healthy" '--reset-then-reuse-values --wait \' '--reset-then-reuse-values \'
brk "after-upgrade check not repeated (slow rollouts red)" "rollout still in progress" \
    '    [ "$(date +%s)" -ge "$end" ] && return 1' '    return 1'
brk "image change after the upgrade not noticed" "changed the image" '      [ -z "$gone" ] || probs+=' '      true || probs+='
brk "no new revision after the upgrade not noticed" "no new revision exists" \
    '      [ "$ach" = "$target" ] && [ "$ast" = deployed ] && [ "$ar" -gt "$B" ] 2>/dev/null \' '      true \'
brk "unhealthy after the upgrade not noticed" "pods crash after the upgrade" \
    $'    if [ "$hrc" != 0 ]; then\n      probs+="not healthy within $WAIT s after the upgrade:' $'    if false; then\n      probs+="not healthy within $WAIT s after the upgrade:'
# ---- rollback + back
brk "no rollback after a failed upgrade" "helm4 upgrade fails" \
    '  run timeout "$((TIMEOUT + 120))" "$HELM4" rollback "$name" "$B"' '  [ "$urc" = 0 ] && run timeout "$((TIMEOUT + 120))" "$HELM4" rollback "$name" "$B"'
brk "rollback to the wrong revision" "[normal] healthy" \
    '"$HELM4" rollback "$name" "$B" -n "$ns"' '"$HELM4" rollback "$name" "$((B + 1))" -n "$ns"'
brk "rollback without --force-conflicts (fails on bug #12)" "[normal] healthy" \
    '--wait --timeout "${TIMEOUT}s" --force-conflicts \' '--wait --timeout "${TIMEOUT}s" \'
brk "failed rollback is not exit 4 (lock would be released)" "rollback fails" \
    $'the rollback failed – a human must check the release first"\n    worst 4; STOP=$r; continue\n  fi\n  pass "$T_RB"' \
    $'the rollback failed – a human must check the release first"\n    worst 1; STOP=$r; continue\n  fi\n  pass "$T_RB"'
brk "next release touched after a failed rollback" "rollback fails" \
    $'"the rollback failed – a human must check the release first"\n    worst 4; STOP=$r; continue' $'"the rollback failed – a human must check the release first"\n    worst 4; continue'
brk "digest after rollback not compared" "another digest after the rollback" \
    '    if [ "$(images "$BEFORE" full)" != "$(images "$CJSON" full)" ]; then' '    if [ "$(images "$BEFORE" tag)" != "$(images "$CJSON" tag)" ]; then'
brk "chart after rollback not compared" "shows another chart" \
    '    [ "$bch" = "$bchart" ] && [ "$bst" = deployed ]' '    [ "$bst" = deployed ]'
brk "unhealthy after rollback is not exit 4" "pods not healthy after the rollback" \
    $'not back at the baseline – a human must check the release first"\n    worst 4; STOP=$r; continue' \
    $'not back at the baseline – a human must check the release first"\n    worst 1; continue'
# ---- abort
brk "TERM not handled (Jenkins Abort waits for helm --wait)" "[abort]" 'trap aborted TERM INT HUP' 'trap - TERM'
brk "helm run in the foreground (abort waits up to 5 min)" "[abort]" \
    'run() { "$@" & CHILD=$!; wait "$CHILD"; local rc=$?; CHILD=""; return "$rc"; }' 'run() { "$@"; }'
# ---- C1b images
brk "image refusal ignored (upgraded anyway)" "[images]" '       REFUSED+=("$r"); out=""; continue ;;' '       REFUSED+=("$r") ;;'
brk "running baseline not passed (QA registry refused)" "already runs" ' --helm-output --running "$TMP/running.json" 2>&1); grc=$?' ' --helm-output 2>&1); grc=$?'
brk "refusal not written to upgrade-refused.txt" "not-allowed image -> that release" '&& printf '"'"'image check REFUSED the QA upgrade of %s (not upgraded): %s\n'"'"' "$r" "$why" >> "$RESULTS_DIR/upgrade-refused.txt"' '&& true'
brk "image check error -> upgraded anyway" "cannot run" '       worst 1; out=""; continue ;;' '       worst 1 ;;'
brk "refused run says PASSED" "not-allowed image -> that release" 'if [ "$RC" = 0 ] && [ "${#REFUSED[@]}" -gt 0 ]; then' 'if false; then'
brk "image check skipped entirely" "[images]" 'gout=$(run "$GATE" check' 'gout=$(true "$GATE" check'
# ---- agent checks (cluster-agents.sh at before / after-upgrade / after-rollback)
brk "agent check 'before' never runs" "[agents]" $'echo "      revision $B, chart $bchart -> target $target ($chart)"\n  agents "$r" before' 'echo "      revision $B, chart $bchart -> target $target ($chart)"'
brk "agent check 'after-upgrade' never runs" "[agents]" '    agents "$r" after-upgrade "$UP_START"' '    true'
brk "agent check 'after-rollback' never runs" "[agents]" 'pass "$T_BACK"; agents "$r" after-rollback "$RB_START"' 'pass "$T_BACK"'
brk "agent check 'after-rollback' runs BEFORE the rollback" "normal run -> per release" \
    '    agents "$r" after-upgrade "$UP_START"' '    agents "$r" after-upgrade "$UP_START"; agents "$r" after-rollback "$UP_START"'
brk "an agent failure after the upgrade skips the rollback" "fails after the upgrade" \
    '    agents "$r" after-upgrade "$UP_START"' '    agents "$r" after-upgrade "$UP_START"; [ "$RC" = 0 ] || continue'
brk "an agent failure before the upgrade stops the upgrade" "fails before the upgrade" \
    $'  agents "$r" before\n' $'  agents "$r" before; [ "$RC" = 0 ] || continue\n'
brk "agent failure not counted (exit 0)" "fails after the upgrade" $'Repro: AGENT_RELEASES=$r ci/scripts/cluster-agents.sh $ph"\n       worst 1 ;;\n    *)' $'Repro: AGENT_RELEASES=$r ci/scripts/cluster-agents.sh $ph"\n       ;;\n    *)'
brk "agent check that cannot run counted as a pass" "cannot run" '    0) pass "$T_AG"; echo "      $sum" ;;' '    0|2|3) pass "$T_AG"; echo "      $sum" ;;'
brk "'before' results not passed on as baseline" "[agents]" '  [ -z "$AGENTS_BASE" ] || opt+=("AGENT_BASELINE=$AGENTS_BASE")' '  true'
brk "no window start (AGENT_SINCE) for the later checks" "normal run -> per release" '  [ -z "$since" ] || opt+=(' '  true || opt+=('
brk "agent checks not per release (all releases at once)" "normal run -> per release" '  run env AGENT_RELEASES="$r" "${opt[@]}"' '  run env "${opt[@]}"'
brk "UPGRADE_AGENT_CHECKS=0 ignored" "UPGRADE_AGENT_CHECKS=0" '  if [ "$AGENT_CHECKS" = 0 ]; then skip' '  if false; then skip'
brk "bad UPGRADE_AGENT_CHECKS accepted" "UPGRADE_AGENT_CHECKS=0" '|| { echo "ERROR: UPGRADE_AGENT_CHECKS must be 0 or 1" >&2; exit 2; }' '|| true'
brk "abort during an agent check not named" "[abort]" '  PHASE="$r agent checks $ph"' '  :'
brk "after-upgrade agent check not marked skipped when the upgrade failed" "helm upgrade fails" \
    '    [ "$AGENT_CHECKS" = 0 ] || skip "$r: agents after-upgrade' '    true || skip "$r: agents after-upgrade'
echo
echo "Cluster-upgrade breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
