#!/usr/bin/env bash
# =============================================================================
# Proves the cluster-agents tests can FAIL: breaks ci/scripts/cluster-agents.sh on purpose, one break at a time (in a
# copy – the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
# A break that is NOT caught means a test is missing or too weak.
#
# Each break replaces one exact piece of text (no regex – what is replaced is exactly what is written below).
#
# Run (from the repo root, ~6 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace <tool image 1.1> ci/scripts/tests/cluster-agents_breaks.sh
# =============================================================================
set -uo pipefail
shopt -u patsub_replacement 2>/dev/null || true   # bash 5.2: "&" in a replacement is literal, as written
SCRIPT=ci/scripts/cluster-agents.sh; TESTS=ci/scripts/tests/cluster-agents_test.sh; VAR=CHECK_SCRIPT
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <exact old text> <new text>
brk() {
  local what=$1 filter=$2 old=$3 new=$4 copy="$TMP/scripts/${SCRIPT##*/}" src
  rm -rf "$TMP/scripts"; mkdir -p "$TMP/scripts/lib" "$TMP/cluster"
  cp ci/scripts/lib/junit.sh "$TMP/scripts/lib/"; cp ci/cluster/known-qa-issues.yaml "$TMP/cluster/"
  src=$(cat "$SCRIPT"; echo x); src=${src%x}
  if [[ "$src" != *"$old"* ]]; then
    echo "ERROR   break did not change the script (text not found): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text not found)"); return
  fi
  printf '%s' "${src/"$old"/"$new"}" > "$copy"; chmod +x "$copy"
  env "$VAR=$copy" timeout 600 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  [ "$rc" != 124 ] && [ "$rc" != 143 ] || { echo "CAUGHT  $what   by: tests did not finish within 600 s (script hangs)"; CAUGHT=$((CAUGHT + 1)); return; }
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- config
brk "chart-owned flags never compared with the node" "[config]" \
    'if [ "$vc" != "$vn" ]; then' 'if false; then'
brk "CA / enroll secret that DIFFERS from the mounted one passes" "node CA differs" \
    'case $RC in 0) ;; 1) bad+=' 'case $RC in 0|1) ;; 9) bad+='
brk "missing node file (CA / secret) passes" "node CA differs" \
    'if [ "$RC" != 0 ]; then bad+="node $node: $E/$f is MISSING' 'if false; then bad+="node $node: $E/$f is MISSING'
brk "empty node file passes" "node CA differs" \
    '[ "${size:-0}" -gt 0 ] 2>/dev/null || { bad+="node $node: $E/$f is EMPTY"' 'true || { bad+="node $node: $E/$f is EMPTY"'
brk "cp / mkdir errors of the start script not looked for" "[config]" \
    'grep -E "^(cp|mkdir|ln|chmod|chown): "' 'grep -E "^(ln|chmod|chown): "'
# ---- tags
brk "extra (left-over) tags on a node not reported" "[tags]" \
    '[ -n "$tg" ] && bad+="node $node: extra tag' 'false && bad+="node $node: extra tag'
brk "missing tags on a node not reported" "[tags]" \
    '[ -n "$tg" ] && bad+="node $node: missing tag' 'false && bad+="node $node: missing tag'
# ---- enrolled
brk "requests rejected by Uptycs (4xx/5xx) ignored" "[enrolled]" \
    'Status: [^2]" <<<"$inwin"' 'Status: 9" <<<"$inwin"'
brk "'Failed enrollment' lines ignored" "[enrolled]" \
    'failedenr=$(grep -iE "failed enrol|enrol[a-z]* fail|enrol[a-z]* error"' 'failedenr=$(grep -iE "zzz-never"'
brk "the time window ignored (old lines count)" "[enrolled]" \
    "inwin=\$(awk -v f=\"\$from\" '\$1 >= f' <<<\"\$L\")" 'inwin=$L'
brk "a node that sends nothing passes" "[enrolled]" \
    'elif [ "$data200" = 0 ]; then' 'elif false; then'
brk "a restart inside the window not noticed (data from before the restart counts)" "[enrolled-restart]" \
    '[ "$st_e" -gt "$SINCE" ] && { from=$st_e; restarted=1; }' 'true'
brk "no new enrollment required after a restart" "[enrolled-restart]" \
    'elif [ "$restarted" = 1 ] && [ "$enr200" = 0 ]; then' 'elif false; then'
brk "restart-unaware: a NEW enrollment demanded even when the pod did not restart" "[enrolled-restart]" \
    'elif [ "$restarted" = 1 ] && [ "$enr200" = 0 ]; then' 'elif [ "$enr200" = 0 ]; then'
brk "no retry: gives up after the first look" "[retry]" \
    '[ "$(date -u +%s)" -ge "$end" ] && break
    echo "   osquery: not shown yet' 'break
    echo "   osquery: not shown yet'
brk "kubequery: rejected data (4xx) ignored" "[kubequery]" \
    'rej=$(grep -E "response code: [013-9][0-9][0-9]"' 'rej=$(grep -E "zzz-never"'
brk "kubequery: no accepted data passes" "[kubequery]" \
    'elif [ "$ok" = 0 ]; then' 'elif false; then'
brk "kubequery: flags file never compared with the ConfigMap" "[kubequery]" \
    "elif [ \"\$(sed '/^\$/d' <<<\"\$flags_pod\")\" != \"\$(sed '/^\$/d' <<<\"\$flags_cm\")\" ]; then" 'elif false; then'
brk "kubequery: missing CA file passes" "[kubequery]" \
    'if [ "$RC" = 0 ] && [ "${size:-0}" -gt 0 ] 2>/dev/null; then record config "$C: the CA file' 'if true; then record config "$C: the CA file'
# ---- feature
brk "settings from Uptycs that are too old pass" "[feature]" \
    '[ "$lastcfg" -lt "$cfrom" ]' 'false'
brk "a rejected settings request is not a failure" "[feature]" \
    'if [ -n "$badcfg" ]; then f_bad+=' 'if false; then f_bad+='
brk "events switched off not recognised (OFF reported as UNPROVEN)" "[feature]" \
    'if [ "$(flag disable_events "$nf")" = true ]; then' 'if false; then'
brk "UNPROVEN counted as a failure (a quiet node would fail the run)" "[feature]" \
    'UNPROVEN) junit_skip' 'UNPROVEN) FAILS=$((FAILS + 1)); junit_skip'
brk "webhook service without endpoint passes" "[webhook]" \
    '|| nob+="$s "' '|| true'
# ---- gatekeeper
brk "a single watch error counts as repeated" "[gatekeeper]" \
    "awk '\$1 >= 2" "awk '\$1 >= 1"
brk "watch errors never counted" "[gatekeeper]" \
    "awk '\$1 >= 2" "awk '\$1 >= 999"
brk "Gatekeeper missing: (3) passes" "[known]" \
    'if [ "$inst" = 0 ]; then' 'if false; then'
brk "Gatekeeper missing reported as OFF (a warning) instead of BLOCKED" "[known]" \
    'record feature "$G: (2) Gatekeeper installed" BLOCKED' 'record feature "$G: (2) Gatekeeper installed" OFF'
brk "BLOCKED not counted as a failure" "[known]" \
    'BLOCKED)  FAILS=$((FAILS + 1));' 'BLOCKED)  FAILS=$((FAILS + 0));'
brk "CRD NotFound treated as a lookup error (FAIL, not BLOCKED)" "[known]" \
    'elif grep -q NotFound <<<"$OUT"; then' 'elif false; then'
# ---- known / baseline
brk "known list matches if ANY problem line is known (a new problem hides behind a known one)" "[tags]" \
    '($hits | all(. != null))' '($hits | any(. != null))'
brk "known list ignored" "[qa-today]" \
    '($hits | all(. != null))' 'false'
brk "baseline: new problem lines on a check that failed before are ignored" "[baseline]" \
    '($lines - $blines | length) == 0' 'true'
brk "baseline ignored (an old problem fails after the upgrade)" "[baseline]" \
    'elif $b != null and ($b.status == "FAIL" or $b.status == "KNOWN" or $b.status == "BLOCKED") and ($lines | length) > 0' 'elif false and ($lines | length) > 0'
brk "problem text of 'settings rejected' holds the log time (same problem looks new after the upgrade)" "new log line" \
    "\$REPRO\" \"\$(sed -E 's/: the last settings request was REJECTED: .*Status: ([0-9]+).*/: settings REJECTED (Status \\1)/' <<<\"\$f_bad\")\"" '$REPRO" "$f_bad"'
brk "FIXED? not shown (failed before, passes now looks like a plain PASS)" "[baseline]" \
    '. + {status:"FIXED?",' '. + {status:"PASS",'
# ---- safety
brk "secret files compared by READING them (content shown)" "[safety]" \
    'node_read "$ns" "$name" "$c" cmp -s "$d/$f" "$E/$f"' 'kc exec -n "$ns" "$name" -c "$c" -- cat "$E/$f"; echo "$OUT"; RC=0'
brk "secret-like key=value not masked" "[safety]" \
    "-e 's/((secret|token|passw" "-e 's/((zzzz|tokenzz|passw"
brk "Bearer tokens not masked" "[safety]" \
    "-e 's/(Bearer" "-e 's/(Zearer"
brk "long base64 not masked" "[safety]" \
    '{39,}={0,2}' '{399,}={0,2}'
brk "base64 rule masks file paths too (known problems no longer recognised)" "[safety]" \
    '(^|[^/A-Za-z0-9+])[A-Za-z0-9+][A-Za-z0-9+/]{39,}' '()[A-Za-z0-9+/]{40,}'
brk "a non-reading call slips in (kubectl delete)" "[read-only]" \
    'kc get daemonsets,deployments -A -o json; WL_RC=$RC; WL=$OUT' 'kc delete pod x -n uptycs; kc get daemonsets,deployments -A -o json; WL_RC=$RC; WL=$OUT'
# ---- edges
brk "API unreachable reported as a normal failure (exit 1)" "[api]" \
    'nothing checked"; exit 3' 'nothing checked"; exit 1'
brk "osquery log dates of last year (New Year) read as the future" "New Year" \
    'if $e > $now + 86400 then' 'if false then'
brk "release without workload: no failure recorded" "[edge]" \
    'record "${x%%|*}" "${x#*|}" FAIL "$WHY" "Repro: kubectl get deployments -A" "no workload"; done' 'true; done'
brk "AGENT_SINCE not validated" "[usage]" \
    '|| { echo "ERROR: AGENT_SINCE must look like' '|| true || { echo "ERROR: AGENT_SINCE must look like'

echo
echo "Cluster-agents breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
