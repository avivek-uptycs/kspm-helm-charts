#!/usr/bin/env bash
# =============================================================================
# Proves the cluster-scenario tests can FAIL: breaks ci/scripts/cluster-scenarios.sh, lib/scenario.sh and
# lib/kind.sh on purpose, one rule at a time, in a COPY of ci/scripts + ci/cluster (the real files are never
# touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, ~60 min):
#   docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/cluster-scenarios_breaks.sh          # add a part of a break description to run only those
# =============================================================================
set -uo pipefail
TESTS=ci/scripts/tests/cluster-scenarios_test.sh
[ -f ci/scripts/cluster-scenarios.sh ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
ONLY=${1:-}
# shellcheck source=../lib/parts.sh
. ci/scripts/lib/parts.sh   # PARTS=4 PART=0..3: run a part of this file
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CAUGHT=0; MISSED=0; MISSED_LIST=()

# brk <what it breaks, in words> <tests to run (name part)> <file under ci/scripts> <exact old text> <new text>
#     [<old text 2> <new text 2>]   (a second edit in the same file, for a rule guarded twice)
brk() {
  local what=$1 filter=$2 file=$3 old=$4 new=$5 old2=${6:-} new2=${7:-} src rest n=0
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  mine || return 0
  rm -rf "$TMP/ci"; mkdir -p "$TMP/ci"; cp -r ci/scripts ci/cluster "$TMP/ci/"
  src=$(<"ci/scripts/$file"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then
    echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return
  fi
  shopt -u patsub_replacement 2>/dev/null
  src=${src/"$old"/"$new"}
  if [ -n "$old2" ]; then
    [[ "$src" == *"$old2"* ]] || { echo "ERROR   second break text not found: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text 2 not found)"); return; }
    src=${src/"$old2"/"$new2"}
  fi
  printf '%s\n' "$src" > "$TMP/ci/scripts/$file"
  RUN_SCRIPT="$TMP/ci/scripts/cluster-scenarios.sh" timeout 1800 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then
    echo "ERROR   no test matches '$filter' – fix the filter: $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return
  fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}
R=cluster-scenarios.sh; L=lib/scenario.sh; K=lib/kind.sh

# ---- usage / preflight / safety
brk "SCEN_ORIGIN defaults to upstream (a fork would run)" "SCEN_ORIGIN missing" $R \
    'case ${SCEN_ORIGIN:-} in upstream|fork) ;;' 'SCEN_ORIGIN=${SCEN_ORIGIN:-upstream}; case ${SCEN_ORIGIN:-} in upstream|fork) ;;'
brk "fork PR scenarios run" "[safety] fork PR" $R \
    'if [ "$SCEN_ORIGIN" = fork ]; then result "$n" SKIPPED' 'if false; then result "$n" SKIPPED'
brk "image allow-list ignored" "[safety] image outside" $R \
    '[ -z "$bad" ] || result "$n" SKIPPED "image not in' 'true || result "$n" SKIPPED "image not in'
brk "image check that cannot run counts as allowed" "image check cannot run" $R \
    '"$WORK/s/$n/$side.args" || echo "UNREADABLE the image check did not run")' '"$WORK/s/$n/$side.args")'
brk "Docker Hub names not normalised" "[lib] images" $L \
    'else if (p[1] !~ /[.:]/ && p[1] != "localhost") i = "docker.io/" i' ''
brk "Docker not checked in preflight" "[preflight]" $K \
    '"$DOCKER" info >/dev/null 2>&1 || pre+=' 'true || pre+='
brk "scenario text reaches a shell (eval of the values)" "shell text" $R \
    '  mapfile -t a < "$d/$s.args"' '  eval "a=($(cat "$d/$s.args"))"'
brk "KIND set inside \$( ) (lost: cached kind never used)" "KIND not set" $R \
    'if [ "$SCEN_ORIGIN" = upstream ]; then kind_preflight; PRE=$KIND_PRE; else' 'if [ "$SCEN_ORIGIN" = upstream ]; then PRE=$(kind_preflight; printf "%s" "$KIND_PRE"); else'
brk "cluster answers passed as arguments (too long on a real cluster)" "big pod list" $L \
    'jq -c -n --slurpfile s "$s" --slurpfile P "$w/pods"' 'jq -c -n --slurpfile s "$s" --argjson P "[$(cat "$w/pods")]"'
# ---- verdicts
brk "scenario passing on main counted as PROVED" "[verdict][neg] scenario that also passes" $R \
    'elif [ "$bs" != 1 ] && [ "${R[main]}" = pass ]; then' 'elif false; then'
brk "[baseline-same] differing on main counted as PROVED" "but main behaves differently" $R \
    'elif [ "$bs" = 1 ] && [ "${R[main]}" != pass ]; then' 'elif false; then'
brk "chart missing in the PR not named" "chart absent in the PR" $R \
    'elif [ "${R[pr]}" = nochart ]; then result "$n" "FAILS ON PR" "the chart does not exist in the PR code"' 'elif false; then result "$n" "FAILS ON PR" "x"'
brk "cluster problem judged as a chart verdict" "cluster unreadable" $R \
    'if [ "${R[pr]}" = error ] || [ "${R[main]}" = error ]; then result "$n" INCOMPLETE' 'if false; then result "$n" INCOMPLETE'
brk "PR side run before main" "main side first" $R \
    '    for s in main pr; do' '    for s in pr main; do'
brk "install_fails: any failure counts" "another message" $R \
    'elif grep -qF -- "$want" <<<"$out"; then SIDE=pass' 'elif true; then SIDE=pass'
brk "install_fails: a working install not caught" "PR refuses the value" $R \
    'if [ "$rc" = 0 ]; then SIDE=fail; SIDE_TXT="FAIL install_fails: the install worked' 'if false; then SIDE=fail; SIDE_TXT="FAIL install_fails: the install worked'
brk "failed install counted as pass" "install fails when it should not" $R \
    'elif [ "$rc" != 0 ]; then SIDE=fail; SIDE_TXT="FAIL install:' 'elif [ "$rc" != 0 ]; then SIDE=pass; SIDE_TXT="FAIL install:'
# ---- checks (lib/scenario.sh check)
brk "checks judged before the workloads settled" "workloads not settled" $L \
    "jq -e '.settled and all(.checks[]; .ok)'" "jq -e 'all(.checks[]; .ok)'"
brk "pods_on = subset instead of exactly" "nodeSelector scenario" $L \
    '{ok: ($on == ($p.nodes | unique)),' '{ok: ($p.nodes | all(. as $x | $on | index($x))),'
brk "not_on never fails" "[check] not_on" $L \
    '{ok: ($bad == []),' '{ok: true,'
brk "pods_running counts not-ready pods" "pods not ready" $L \
    'def ready: .status.phase == "Running" and ((.status.containerStatuses // []) | length > 0 and all(.ready));' 'def ready: .status.phase == "Running";'
brk "pods_running count = at least" "count is exact" $L \
    'then $r == $p.count and ($ps | length) == $p.count' 'then $r >= $p.count'
brk "selector ignored (every pod matches)" "the selector picks only its pods" $L \
    '| [$pods.items[] | select(.metadata.deletionTimestamp == null) | select(.metadata.labels as $l | all($want | to_entries[]; $l[.key] == .value))];' '| [$pods.items[] | select(.metadata.deletionTimestamp == null)];'
brk "field_equals only checks that the field exists" "with another value" $L \
    '{ok: ($got == $p.value),' '{ok: ($got != null),'
brk "unknown kind counted as absent" "does not know" $L \
    'if $o.error then {ok: false,' 'if $o.error then {ok: true,'
brk "object_absent never fails" "object_absent of an object" $L \
    'elif $c.key == "object_absent" then {ok: (($o.items | length) == 0),' 'elif $c.key == "object_absent" then {ok: true,'
brk "object_exists never fails" "object_exists of an object" $L \
    'elif $c.key == "object_exists" then {ok: (($o.items | length) > 0),' 'elif $c.key == "object_exists" then {ok: true,'
brk "field path [\"key\"] not understood" "[\"key\"]" $L \
    'def ppath: [scan("\\[\"([^\"]+)\"\\]|\\[([0-9]+)\\]|([A-Za-z0-9_-]+)") | if .[0] then .[0] elif .[1] then (.[1] | tonumber) else .[2] end];' \
    'def ppath: split(".");'
# ---- cleanup / clusters
brk "CRDs not deleted between sides" "main side first" $L \
    '[ -d "$cd/crds" ] && { kubectl delete -f' 'false && { kubectl delete -f'
brk "namespaces not waited for" "cleanup leaves something" $L \
    '    while kubectl get namespace "$n" > /dev/null 2>&1; do' '    while false; do'
brk "failed uninstall not reported" "release left" $L \
    'helm4 uninstall "$rel" -n default > /dev/null 2>&1 || left+="helm uninstall $rel failed; "' 'helm4 uninstall "$rel" -n default > /dev/null 2>&1 || true'
brk "releases left not checked" "release left" $L \
    '[ -z "$(helm4 list -A -q 2>/dev/null)" ] || left+=' 'true || left+='
brk "dirty cluster reused" "cleanup leaves something" $R \
    '[ "$CLEAN" = 1 ] || { ALIVE=0;' 'true || { ALIVE=0;'
brk "every scenario gets its own cluster (no sharing)" "same nodes share" $R \
    '    say "-- scenario $(name_of "$n")"' '    ALIVE=0; say "-- scenario $(name_of "$n")"'
brk "clusters not deleted at the end" "nodeSelector scenario" $R \
    '[ -n "$c" ] && kind_delete "$c"; done   # never an empty name' '[ -n "$c" ] && true; done   # never an empty name'
brk "empty cluster name deleted (both guards removed: list keeps '' + no check at the end)" "cleanup leaves something" $R \
    '  if [ -n "$CL" ]; then kind_delete "$CL"; local k keep=(); for k in "${CLUSTERS[@]}"; do [ "$k" = "$CL" ] || keep+=("$k"); done; CLUSTERS=("${keep[@]+"${keep[@]}"}"); fi' \
    '  [ -z "$CL" ] || { kind_delete "$CL"; CLUSTERS=("${CLUSTERS[@]/$CL}"); }' \
    '[ -n "$c" ] && kind_delete "$c"; done   # never an empty name' 'kind_delete "$c"; done   # never an empty name'
brk "nodes not waited for (NotReady used)" "nodes never Ready" $K \
    '    if [ "$got" -ge "$need" ]; then' '    if true; then'
brk "kind create failure ignored" "kind cannot make" $K \
    '[ "$rc" = 0 ] || { printf '"'"'kind create cluster failed' 'true || { printf '"'"'kind create cluster failed'
brk "node labels not put in the kind config" "nodeSelector scenario" $L \
    '(.layout[] | "- role: worker", lbl(.), tnt(.))' '(.layout[] | "- role: worker", tnt(.))'
brk "values not passed to helm" "nodeSelector scenario" $L \
    'if type == "object" then to_entries[] | "--set-json", "\(.key)=\(.value | tojson)" else empty end' 'empty'
# ---- format
brk "unknown fields accepted" "invalid scenario" $L \
    '| .[] | "unknown field: \(.)"),' '| .[] | empty),'
brk "duplicate ids accepted" "same id twice" $L \
    'any($seen | split(" ")[]; . == $s.id)' 'false'
brk "node not in the cluster accepted" "every format rule" $L \
    'def node_ok($lay): . as $x | ["control-plane"] + $lay | index($x) != null;' 'def node_ok($lay): true;'
brk "any selector text accepted" "every format rule" $L \
    'str("^[A-Za-z0-9./_-]+=[A-Za-z0-9._-]*(,[A-Za-z0-9./_-]+=[A-Za-z0-9._-]*)*$")' 'str(".")'
brk "install_fails with other checks accepted" "every format rule" $L \
    '(if $k == "install_fails" and ($s.expect | length) > 1 then "expect: install_fails must be the only check" else empty end)' 'empty'
brk "invalid scenarios still run" "only invalid scenarios" $R \
    '  [ -z "$p" ] || result "$n" INVALID "$p"' '  true'
# ---- step 1a: pod_logs, container_file, can_i (lib/scenario.sh reads + check + validate)
brk "1a: pod list for reads passed as arguments (too long on a real cluster)" "big pod list" $L \
    'done < <(jq -r --slurpfile P "$w/pods"' 'done < <(jq -r --argjson P "[$(cat "$w/pods")]"'
# one test only: with every [1a] test this break reads ~4000 pods of the big-list test one by one (23 min)
brk "1a: reads ignore the selector (every pod is read)" "[check][1a] pod_logs contains: PR logs" $L \
    '| [$P[0].items[] | select(.metadata.deletionTimestamp == null) | select(.metadata.labels as $l | all($want | to_entries[]; $l[.key] == .value))];' '| [$P[0].items[] | select(.metadata.deletionTimestamp == null)];'
brk "1a: text always counted as found" "[check][1a]" $L \
    '    has=false; [ -z "$e" ] && grep -qF -- "$t" "$w/read" && has=true' '    has=true'
brk "1a: a pod that could not be read is judged anyway" "cannot be read" $L \
    '{ok: ($rs != [] and $errs == [] and $good == ($rs | length)),' '{ok: ($rs != [] and $good == ($rs | length)),' \
    '([$rs[] | select(.err | not) | select(.has == $want)] | length) as $good' '([$rs[] | select(.has == $want)] | length) as $good'
brk "1a: no matching pod counts as pass" "no pod matches" $L \
    '{ok: ($rs != [] and $errs == []' '{ok: ($errs == []'
brk "1a: not_contains judged as contains" "not_contains, true on PR" $L \
    '| ($p | has("contains")) as $want |' '| true as $want |'
brk "1a: one pod with the text is enough" "every matching pod" $L \
    '$good == ($rs | length)),' '$good > 0),'
brk "1a: file read without a size limit" "big file" $L \
    ' 2> "$w/read.err" | head -c "$READ_MAX" > "$w/read"' ' 2> "$w/read.err" > "$w/read"'
brk "1a: stopping at the size limit counted as an error" "big file" $L \
    '141) [ "$cut" = true ] || e=' '141) e='
brk "1a: kubectl exec without a time limit" "never answers" $L \
    'timeout "$READ_SECS" kubectl exec' 'kubectl exec'
brk "1a: can_i answer ignored" "can_i want no, but" $L \
    '{ok: ($a.allowed == ($p.want == "yes")),' '{ok: true,'
brk "1a: API server refusal counted as ok" "refuses the question" $L \
    'if $a.err then {ok: false, detail: "\($q): could not ask' 'if $a.err then {ok: true, detail: "\($q): could not ask'
brk "1a: can_i namespace not asked" "PR gives a new right" $L \
    '+ (if $p.namespace then {namespace: $p.namespace} else {} end))}}' '+ {})}}'
brk "1a: can_i group not asked" "yes / no / group" $L \
    'group: ($p.group // ""), resource:' 'group: "", resource:'
brk "1a: ServiceAccount's namespace not part of the question" "yes / no / group" $L \
    'user: "system:serviceaccount:\($p.serviceaccount | sub("/"; ":"))"' 'user: "system:serviceaccount:app-ns:\($p.serviceaccount | split("/")[1])"'
brk "1a: new checks unknown to the format" "[format][1a]" $L \
    '"pod_logs", "container_file", "can_i")) | not then' '"x")) | not then'
brk "1a: relative / odd paths accepted" "every format rule" $L \
    '(if (($p.path | str("^(/[A-Za-z0-9._-]+)+$")) | not) or' '(if false or'
brk "1a: . and .. parts in a path accepted" "every format rule" $L \
    ' or ($p.path | test("(^|/)\\.\\.?(/|$)")) then' ' then'
brk "1a: paths under /dev /proc /sys accepted" "every format rule" $L \
    'elif ($p.path | test("^/(dev|proc|sys)(/|$)")) then' 'elif false then'
brk "1a: both or none of contains / not_contains accepted" "every format rule" $L \
    '(if (($p | has("contains")) and ($p | has("not_contains"))) or' '(if false and'
brk "1a: two-line text accepted" "[format][1a]" $L \
    ' or ($t | test("[\n\r\t]")) then' ' then'
brk "1a: any container name accepted" "every format rule" $L \
    '(if ($p | has("container")) and (($p.container | str(' '(if false and (($p.container | str('
brk "1a: any serviceaccount text accepted" "every format rule" $L \
    '(if ($p.serviceaccount | str("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?/[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$")) | not then' '(if false then'
brk "1a: can_i may name another user" "every format rule" $L \
    'can_i: ["serviceaccount", "verb", "group", "resource", "namespace", "want"]' 'can_i: ["serviceaccount", "verb", "group", "resource", "namespace", "want", "user"]'
brk "1a: can_i want not checked" "every format rule" $L \
    '(if ($p.want | IN("yes", "no")) | not then' '(if false then'
brk "1a: verb not checked" "every format rule" $L \
    '(if ($p.verb | str("^[a-z]+$")) | not then' '(if false then'
brk "1a: resource not checked" "every format rule" $L \
    '(if ($p.resource | str("^[a-z0-9-]+(/[a-z0-9-]+)?$")) | not then' '(if false then'
# ---- 1b: taints
brk "1b: taints unknown to the format" "[format][1b]" $L \
    '"chart", "nodes", "taints", "values"' '"chart", "nodes", "values"'
brk "1b: taints on control-plane accepted" "every format rule" $L \
    'if ($nd | IN("worker", "worker2")) | not then' 'if ($nd | IN("control-plane", "worker", "worker2")) | not then'
brk "1b: taints on a node the cluster does not have accepted" "every format rule" $L \
    'elif ($lay | index($nd)) == null then' 'elif false then'
brk "1b: more than 5 taints accepted" "every format rule" $L \
    'or ($tl | length) > 5 then' 'or ($tl | length) > 99 then'
brk "1b: unknown field in a taint accepted" "every format rule" $L \
    '(($t | keys - ["key", "value", "effect"])[] | "\($w): unknown field \(.)"),' ''
brk "1b: taint key not checked" "every format rule" $L \
    'if ($t.key | str("^([a-z0-9.-]+/)?[A-Za-z0-9]([A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$")) | not then "\($w): key' 'if false then "\($w): key'
brk "1b: taint value not checked" "every format rule" $L \
    'if ($t | has("value")) and (($t.value | str(' 'if false and (($t.value | str('
brk "1b: taint effect not checked" "every format rule" $L \
    'if ($t.effect | IN("NoSchedule", "PreferNoSchedule", "NoExecute")) | not then' 'if false then'
brk "1b: the same taint twice accepted" "every format rule" $L \
    '| select(length > 1) | "taints.' '| select(length > 99) | "taints.'
brk "1b: taints never reach the kind config" "[1b]" $L \
    '(.layout[] | "- role: worker", lbl(.), tnt(.))' '(.layout[] | "- role: worker", lbl(.))'
brk "1b: every worker gets the first tainted worker's taints" "[1b]" $L \
    '(.layout[] | "- role: worker", lbl(.), tnt(.))' '(.layout[] | "- role: worker", lbl(.), tnt($root.scenario.taints | keys[0]))'
brk "1b: taint check never run after the cluster is made" "[1b]" $R \
    'CLERR=$(tool "$DIR/lib/scenario.sh" taints "$1/scenario.json" "$CL" 2>&1) && return 0' 'return 0'
brk "1b: taint check failure ignored by the runner" "[1b]" $R \
    'CLERR=$(tool "$DIR/lib/scenario.sh" taints "$1/scenario.json" "$CL" 2>&1) && return 0' 'CLERR=$(tool "$DIR/lib/scenario.sh" taints "$1/scenario.json" "$CL" 2>&1); return 0'
brk "1b: taint check ignores the value" "[1b]" $L \
    'and (.value // "") == ($t.value // "") and .effect == $t.effect)' 'and .effect == $t.effect)'
brk "1b: taint check ignores the effect" "[1b]" $L \
    'and (.value // "") == ($t.value // "") and .effect == $t.effect)' 'and (.value // "") == ($t.value // ""))'
brk "1b: taint check counts unreadable nodes as ok" "[1b]" $L \
    '{ echo "kubectl get nodes: $(head -1 "$w/err")"; return 2; }' '{ return 0; }'
brk "1b: taint check looks at the wrong node name" "[1b]" $L \
    'select(.metadata.name == "\($cl)-\($nd)")' 'select(.metadata.name == "\($nd)")'

# ---- fix 1: image download / fix 2: weak checks
brk "fix1: download failures never recorded" "[pull]" $L \
    'pull_failed: $pullfail,' 'pull_failed: [],'
brk "fix1: the image name from the status (docker.io/...), not the chart's" "[pull]" $L \
    '| $img[.name] // .image | strings]' '| .image | strings]'
brk "fix1: ImagePullBackOff not seen as a download failure" "[pull]" $L \
    'IN("ErrImagePull", "ImagePullBackOff")' 'IN("ErrImagePull")'
brk "fix1: shared and own images swapped" "[pull]" $R \
    '(($other | index($img)) != null) == ($m == "shared")' '(($other | index($img)) != null) != ($m == "shared")'
brk "fix1: the other side's images ignored (every image counted as shared)" "[pull]" $R \
    '($b[0].images // []) as $other' '($a[0].pull_failed // []) as $other'
brk "fix1: image both sides use blamed on the PR" "[pull]" $R \
    'elif [ "${R[pr]}" = fail ] && [ -n "$pf_shared" ]; then' 'elif false; then'
brk "fix1: main failing on a download counted against main (false PROVED)" "[pull]" $R \
    'elif [ "${R[main]}" = fail ] && [ -n "$pf_main" ]; then' 'elif false; then'
brk "fix1: the PR's own broken image not named" "[pull]" $R \
    'elif [ "${R[pr]}" != pass ] && [ -n "$pf_own" ]; then' 'elif false; then'
brk "fix2: weak-check note never shown" "[weak]" $R \
    '${weak:+ – note: $weak pass(es) on main too, so it proves nothing about this PR}' ''
brk "fix2: checks that fail on main named as weak" "[weak]" $R \
    'select(any($m[0].checks[]; .n == $c.n and .ok))' 'select(any($m[0].checks[]; .n == $c.n))'
brk "fix2: note also on [baseline-same]" "[weak]" $R \
    'elif [ "$bs" = 1 ]; then result "$n" PROVED "passes on the PR and on main ([baseline-same])" "$det"' 'elif false; then :'

# ---- report / exit
brk "PROVED reported as skipped in JUnit" "nodeSelector scenario" $R \
    '    PROVED) junit_pass scenarios "$nm" ;;' '    PROVED) junit_skip scenarios "$nm" x ;;'
brk "SKIPPED does not give exit 3" "[safety] fork PR" $R \
    'junit_skip scenarios "$nm" "${STATUS[$n]}: ${REASON[$n]}"; [ "$RC" = 1 ] || RC=3 ;;' 'junit_skip scenarios "$nm" "${STATUS[$n]}: ${REASON[$n]}" ;;'
brk "report text not written" "nodeSelector scenario" $R \
    '} | tee "$RESULTS_DIR/cluster-scenarios.txt"' '} | cat'

echo; parts_line
echo "Cluster scenario breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
