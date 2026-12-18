#!/usr/bin/env bash
# =============================================================================
# lib/scenario.sh – plan piece 6: the YAML/JSON part of ci/scripts/cluster-scenarios.sh. Runs INSIDE the CI tool image
# (jq, yq, helm, helm4, kubectl), called by the runner through "tool"; the runner itself needs only bash, Docker, kind.
# Scenario values reach helm / kubectl only as separate arguments (never through a shell), and every field is
# checked against a fixed format first – a scenario is data, it cannot run a command.
#
#   validate <work> <file>...   check every scenario; per scenario n (1..) writes <work>/s/<n>/: scenario.json,
#                               id, it, chart, wait, bs (1 = [baseline-same]), layout (kind config), args (helm
#                               arguments, one per line), install_fails (expected message, only if expected),
#                               problems (empty = valid). Prints "n<TAB>id<TAB>problems" per scenario.
#   images <chart dir> <args file>   images of the rendered chart (normalised: uptycs/x -> docker.io/uptycs/x),
#                               one per line; "RENDER ERROR <message>" when it does not render
#   check <scenario.json> <cluster> <out.json>   one look at the live cluster: every expect + whether the workloads
#                               settled; prints "PASS|FAIL <check>: <detail>" lines; exit 0 = settled and all pass
#   cleanup <release> <chart dir> <wait s>   uninstall, delete the chart's CRDs, wait until the release's namespaces
#                               are gone, nothing of it left; exit 0 = clean, else prints what is left
#
# Scenario format (one YAML file per scenario):
#   id: sc-01                       [a-z0-9-], 1-30, unique in the run
#   it: "<what it proves> [spec positive 1]"   [baseline-same] = must ALSO pass on main
#   chart: k8sosquery                a chart folder under charts/
#   nodes: {worker: {disk: ssd}, worker2: {}}  optional: workers to add (worker, then worker2) and labels per node
#                                   (control-plane may get labels too); default = control-plane only
#   values: {a.b: 1, c[0].d: x}     optional, as helm --set-json (path -> any JSON value)
#   wait: 180                       optional seconds to wait for the expects (10-600, default 120)
#   expect:                         at least one, each exactly one of:
#     - pods_running: {selector: k=v[,k=v], count: N | min: N}   Ready pods (min 1 by default)
#     - pods_on:      {selector: ..., nodes: [worker, ...]}      nodes with a scheduled pod = exactly these
#     - not_on:       {selector: ..., nodes: [...]}              no pod scheduled on these nodes
#     - object_exists / object_absent: {kind: DaemonSet, name: x, namespace: y (optional)}
#     - field_equals: {kind: ..., name: ..., namespace: ..., path: spec.template.spec.containers[0].command,
#                      value: <any JSON>}     path: a.b[0].c, a["x.y"] for keys with dots
#     - install_fails: {message: "<text the helm error contains>"}   alone (nothing else to check then)
# All checks are judged only once the workloads settled (every DaemonSet scheduled what it wants, every
# Deployment created its pods) – else "no pod on worker" would pass before any pod exists.
# =============================================================================
set -uo pipefail
cmd=${1:-}; shift || true

validate() {
  local work=$1 f n=0 j; shift
  local seen=""
  for f in "$@"; do
    n=$((n + 1)); local d="$work/s/$n"; rm -rf "$d"; mkdir -p "$d"
    if ! j=$(yq -o=json -I0 '.' "$f" 2>/dev/null) || [ -z "$j" ]; then j='"__unreadable__"'; fi
    jq -c --arg file "$(basename "$f")" --arg seen "$seen" '
      def lst: if type == "array" then . else [] end;
      def str($re): type == "string" and test($re);
      def node_ok($lay): . as $x | ["control-plane"] + $lay | index($x) != null;
      (if type == "object" then . else {} end) as $s
      | ([$s.nodes // {} | if type == "object" then keys[] else empty end | select(. != "control-plane")] | sort) as $lay
      | [ (if type != "object" then "not a YAML map (\($file))" else empty end),
          ($s | keys - ["id", "it", "chart", "nodes", "values", "wait", "expect"] | .[] | "unknown field: \(.)"),
          (if ($s.id | str("^[a-z0-9]([a-z0-9-]{0,28}[a-z0-9])?$")) | not then "id: [a-z0-9-], 1-30 characters" else empty end),
          (if ($s.id | type) == "string" and any($seen | split(" ")[]; . == $s.id) then "id \($s.id) is used twice" else empty end),
          (if ($s.it | type) != "string" or ($s.it | length) == 0 then "it: a description is needed" else empty end),
          (if ($s.chart | str("^[a-z0-9][a-z0-9-]*$")) | not then "chart: a chart folder name" else empty end),
          (if $s.nodes != null and ($s.nodes | type) != "object" then "nodes: a map of node -> labels" else empty end),
          ($s.nodes // {} | if type == "object" then to_entries[] else empty end
           | (if (.key | IN("control-plane", "worker", "worker2")) | not then "nodes: \(.key) – only control-plane, worker, worker2" else empty end),
             (if (.value // {} | type) != "object" then "nodes.\(.key): labels must be a map" else
                (.value // {} | to_entries[] | select((.key | str("^([a-z0-9.-]+/)?[A-Za-z0-9]([A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$") | not)
                  or ((.value | str("^([A-Za-z0-9]([A-Za-z0-9._-]{0,61}[A-Za-z0-9])?)?$")) | not)) | "label \(.key): \(.value) is not a valid label") end)),
          (if ($lay | index("worker2")) != null and ($lay | index("worker")) == null then "nodes: worker2 needs worker" else empty end),
          (if $s.values != null and ($s.values | type) != "object" then "values: a map of path -> value" else empty end),
          ($s.values // {} | if type == "object" then keys[] else empty end | select(str("^[A-Za-z0-9_-]+(\\[[0-9]+\\])?(\\.[A-Za-z0-9_-]+(\\[[0-9]+\\])?)*$") | not) | "values: bad path \(.)"),
          (if $s.wait != null and (($s.wait | type) != "number" or $s.wait != ($s.wait | floor) or $s.wait < 10 or $s.wait > 600) then "wait: whole seconds, 10-600" else empty end),
          (if ($s.expect | type) != "array" or ($s.expect | length) == 0 then "expect: at least one check" else empty end),
          ($s.expect | lst | to_entries[] | .key as $i | .value as $e
           | if ($e | type) != "object" or ($e | length) != 1 then "expect[\($i)]: exactly one check per item"
             else ($e | keys[0]) as $k | $e[$k] as $p
             | if ($k | IN("pods_running", "pods_on", "not_on", "object_exists", "object_absent", "field_equals", "install_fails")) | not then "expect[\($i)]: unknown check \($k)"
               elif ($p | type) != "object" then "expect[\($i)] \($k): parameters must be a map"
               else
                 ({pods_running: ["selector", "count", "min"], pods_on: ["selector", "nodes"], not_on: ["selector", "nodes"],
                   object_exists: ["kind", "name", "namespace"], object_absent: ["kind", "name", "namespace"],
                   field_equals: ["kind", "name", "namespace", "path", "value"], install_fails: ["message"]}[$k]) as $allowed
                 | ($p | keys - $allowed | .[] | "expect[\($i)] \($k): unknown parameter \(.)"),
                   (if ($k | IN("pods_running", "pods_on", "not_on")) and (($p.selector | str("^[A-Za-z0-9./_-]+=[A-Za-z0-9._-]*(,[A-Za-z0-9./_-]+=[A-Za-z0-9._-]*)*$")) | not) then "expect[\($i)] \($k): selector key=value[,key=value]" else empty end),
                   (if $k == "pods_running" and ($p | has("count")) and ($p | has("min")) then "expect[\($i)] pods_running: count or min, not both" else empty end),
                   (if $k == "pods_running" and ($p | has("count")) and (($p.count | type) != "number" or $p.count < 0 or $p.count != ($p.count | floor)) then "expect[\($i)] pods_running: count is a whole number >= 0" else empty end),
                   (if $k == "pods_running" and ($p | has("min")) and (($p.min | type) != "number" or $p.min < 1 or $p.min != ($p.min | floor)) then "expect[\($i)] pods_running: min is a whole number >= 1" else empty end),
                   (if ($k | IN("pods_on", "not_on")) then
                      (if ($p.nodes | type) != "array" or ($p.nodes | length) == 0 then "expect[\($i)] \($k): nodes is a non-empty list"
                       else ($p.nodes[] | select(node_ok($lay) | not) | "expect[\($i)] \($k): node \(.) is not in this cluster (control-plane\($lay | map(", " + .) | join("")))") end)
                    else empty end),
                   (if ($k | IN("object_exists", "object_absent", "field_equals")) then
                      (if ($p.kind | str("^[A-Za-z][A-Za-z0-9]*$")) | not then "expect[\($i)] \($k): kind like DaemonSet" else empty end),
                      (if ($p.name | str("^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$")) | not then "expect[\($i)] \($k): name of the object" else empty end),
                      (if ($p | has("namespace")) and (($p.namespace | str("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")) | not) then "expect[\($i)] \($k): namespace" else empty end)
                    else empty end),
                   (if $k == "field_equals" and ((($p.path | str("^[A-Za-z0-9_-]+(\\[[0-9]+\\]|\\[\"[^\"]+\"\\])*(\\.[A-Za-z0-9_-]+(\\[[0-9]+\\]|\\[\"[^\"]+\"\\])*)*$")) | not)) then "expect[\($i)] field_equals: path like a.b[0].c or a[\"x.y\"]" else empty end),
                   (if $k == "field_equals" and ($p | has("value") | not) then "expect[\($i)] field_equals: value is needed" else empty end),
                   (if $k == "install_fails" and (($p.message | type) != "string" or ($p.message | length) == 0) then "expect[\($i)] install_fails: message is needed" else empty end),
                   (if $k == "install_fails" and ($s.expect | length) > 1 then "expect: install_fails must be the only check" else empty end)
               end end)
        ] as $problems
      | {scenario: $s, problems: $problems, layout: $lay}' <<<"$j" > "$d/v.json" || { echo "validator error" > "$d/problems"; continue; }
    jq -c '.scenario' "$d/v.json" > "$d/scenario.json"
    jq -j '.problems | join("; ")' "$d/v.json" > "$d/problems"
    jq -r '.scenario.id // "" | if type == "string" then . else "" end' "$d/v.json" > "$d/id"
    [ -s "$d/problems" ] || { seen+=" $(cat "$d/id")"; }
    jq -r '.scenario.it // "" | tostring' "$d/v.json" > "$d/it"
    jq -r '.scenario.chart // "" | tostring' "$d/v.json" > "$d/chart"
    jq -r '.scenario.wait // 120 | tostring' "$d/v.json" > "$d/wait"
    jq -r 'if (.scenario.it // "" | tostring | test("\\[baseline-same\\]")) then 1 else 0 end' "$d/v.json" > "$d/bs"
    jq -r '.scenario.values // {} | if type == "object" then to_entries[] | "--set-json", "\(.key)=\(.value | tojson)" else empty end' "$d/v.json" > "$d/args"
    jq -r '[.scenario.expect // [] | if type == "array" then .[] else empty end | objects | .install_fails? // empty | .message? // empty] | first // empty' "$d/v.json" > "$d/install_fails"
    [ -s "$d/install_fails" ] || rm -f "$d/install_fails"
    jq -r '. as $root
      | def lbl($n): ($root.scenario.nodes // {} | if type == "object" then .[$n] // {} else {} end) as $l
        | if ($l | type) == "object" and ($l | length) > 0 then "  labels:", ($l | to_entries[] | "    \(.key | tojson): \(.value | tostring | tojson)") else empty end;
      "kind: Cluster", "apiVersion: kind.x-k8s.io/v1alpha4", "nodes:",
      "- role: control-plane", lbl("control-plane"),
      (.layout[] | "- role: worker", lbl(.))' "$d/v.json" > "$d/layout"
    printf '%s\t%s\t%s\n' "$n" "$(cat "$d/id")" "$(cat "$d/problems")"
  done
}

images() {  # images <chart dir> <args file>
  local a=() out
  mapfile -t a < "$2"
  if ! out=$(helm template img "$1" -n default "${a[@]}" 2>&1); then echo "RENDER ERROR $(printf '%s' "$out" | head -1)"; return 0; fi
  local imgs
  # fail closed: images that cannot be read are reported, never treated as "no image"
  imgs=$(printf '%s\n' "$out" | yq ea -r '[.. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")] | .[]' 2>&1) \
    || { echo "UNREADABLE $(head -1 <<<"$imgs")"; return 0; }
  printf '%s\n' "$imgs" \
    | awk 'NF { i = $0
        n = split(i, p, "/")
        if (n == 1) i = "docker.io/library/" i
        else if (p[1] !~ /[.:]/ && p[1] != "localhost") i = "docker.io/" i
        print i }' | sort -u
}

check() {  # check <scenario.json> <cluster> <out.json>
  # cluster answers go through FILES (--slurpfile): a real cluster's pod list is far too big for an argument
  local s=$1 cl=$2 out=$3 w i kind name ns o
  w=$(mktemp -d); trap 'rm -rf "$w"' RETURN
  kubectl get pods -A -o json > "$w/pods" 2> "$w/err" || { echo "FAIL cluster: kubectl get pods: $(head -1 "$w/err")"; echo '{"settled":false,"checks":[]}' > "$out"; return 2; }
  kubectl get daemonsets,deployments -A -o json > "$w/wl" 2>/dev/null || echo '{"items":[]}' > "$w/wl"
  echo '{}' > "$w/objs"
  while IFS=$'\t' read -r i kind name ns; do
    [ -n "$i" ] || continue
    if [ -n "$ns" ]; then o=$(kubectl get "$kind" -n "$ns" --field-selector "metadata.name=$name" -o json 2>&1)
    else o=$(kubectl get "$kind" -A --field-selector "metadata.name=$name" -o json 2>&1); fi
    printf '%s' "$o" > "$w/o"
    jq -c '{items: .items}' "$w/o" > "$w/o.json" 2>/dev/null || jq -cn --rawfile e "$w/o" '{error: ($e | split("\n")[0])}' > "$w/o.json"
    jq -c --arg i "$i" --slurpfile o "$w/o.json" '.[$i] = $o[0]' "$w/objs" > "$w/objs.new" && mv "$w/objs.new" "$w/objs"
  done < <(jq -r '.expect | to_entries[] | .key as $i | .value | to_entries[0]
                   | select(.key | IN("object_exists", "object_absent", "field_equals"))
                   | [$i, (.value.kind | ascii_downcase), .value.name, (.value.namespace // "")] | @tsv' "$s")
  jq -c -n --slurpfile s "$s" --slurpfile P "$w/pods" --slurpfile W "$w/wl" --slurpfile O "$w/objs" --arg cl "$cl" '
    $P[0] as $pods | $W[0] as $wl | $O[0] as $objs |
    def short: sub("^" + $cl + "-"; "");
    def sel($q): ($q | split(",") | map(split("=") | {(.[0]): (.[1:] | join("="))}) | add) as $want
      | [$pods.items[] | select(.metadata.deletionTimestamp == null) | select(.metadata.labels as $l | all($want | to_entries[]; $l[.key] == .value))];
    def ready: .status.phase == "Running" and ((.status.containerStatuses // []) | length > 0 and all(.ready));
    def podline: "\(.metadata.name)@\(.spec.nodeName // "unscheduled" | short) \(.status.phase // "?")\(if ready then " ready" else "" end)";
    def ppath: [scan("\\[\"([^\"]+)\"\\]|\\[([0-9]+)\\]|([A-Za-z0-9_-]+)") | if .[0] then .[0] elif .[1] then (.[1] | tonumber) else .[2] end];
    ($wl.items | map(select(.metadata.namespace | IN("kube-system", "local-path-storage") | not))) as $w
    | ([$w[] | if .kind == "DaemonSet" then
          select(((.status.observedGeneration // 0) < .metadata.generation) or (.status.desiredNumberScheduled // -1) != (.status.currentNumberScheduled // -2) or (.status.numberMisscheduled // 0) != 0)
          | "DaemonSet \(.metadata.name): scheduled \(.status.currentNumberScheduled // 0) of \(.status.desiredNumberScheduled // "?")"
        else select(((.status.observedGeneration // 0) < .metadata.generation) or (.status.replicas // 0) < (.spec.replicas // 1))
          | "Deployment \(.metadata.name): \(.status.replicas // 0) of \(.spec.replicas // 1) pods made" end]) as $unsettled
    | {settled: ($unsettled == []), unsettled: $unsettled,
       checks: [$s[0].expect | to_entries[] | .key as $i | (.value | to_entries[0]) as $c | $c.value as $p
         | {n: $i, check: $c.key} + (
           if $c.key == "pods_running" then sel($p.selector) as $ps | ($ps | map(select(ready)) | length) as $r
             | {ok: (if $p | has("count") then $r == $p.count and ($ps | length) == $p.count else $r >= ($p.min // 1) end),
                detail: "\($p.selector): \($r) ready of \($ps | length), want \(if $p | has("count") then "exactly \($p.count)" else "at least \($p.min // 1)" end)\(if $ps != [] then " – " + ($ps | map(podline) | join(", ")) else "" end)"}
           elif $c.key == "pods_on" then sel($p.selector) as $ps | ([$ps[] | .spec.nodeName // empty | short] | unique) as $on
             | {ok: ($on == ($p.nodes | unique)), detail: "\($p.selector): pods on [\($on | join(", "))], want exactly [\($p.nodes | unique | join(", "))]\(if $ps != [] then " – " + ($ps | map(podline) | join(", ")) else "" end)"}
           elif $c.key == "not_on" then sel($p.selector) as $ps | ([$ps[] | .spec.nodeName // empty | short] | unique) as $on
             | ([$on[] | select(. as $x | $p.nodes | index($x))]) as $bad
             | {ok: ($bad == []), detail: "\($p.selector): pods on [\($on | join(", "))], none allowed on [\($p.nodes | join(", "))]"}
           else ($objs[$i | tostring]) as $o
             | if $o.error then {ok: false, detail: "\($p.kind) \($p.name): kubectl: \($o.error)"}
               elif $c.key == "object_exists" then {ok: (($o.items | length) > 0), detail: "\($p.kind) \($p.name)\(if $p.namespace then " in " + $p.namespace else "" end): \(if ($o.items | length) > 0 then "there" else "not there" end)"}
               elif $c.key == "object_absent" then {ok: (($o.items | length) == 0), detail: "\($p.kind) \($p.name): \(if ($o.items | length) > 0 then "there (in \($o.items | map(.metadata.namespace // "cluster") | join(", ")))" else "not there" end)"}
               elif ($o.items | length) != 1 then {ok: false, detail: "\($p.kind) \($p.name): \($o.items | length) objects found, want exactly 1 (give namespace)"}
               else ($o.items[0] | try getpath($p.path | ppath) catch null) as $got
                 | {ok: ($got == $p.value), detail: "\($p.kind) \($p.name) \($p.path) = \($got | tojson), want \($p.value | tojson)"} end end)]}' > "$out" \
    || { echo "FAIL check: could not judge the cluster state"; return 2; }
  jq -r '(.checks[] | "\(if .ok then "PASS" else "FAIL" end) \(.check): \(.detail)"), (if .settled then empty else "WAIT workloads not settled: \(.unsettled | join("; "))" end)' "$out"
  jq -e '.settled and all(.checks[]; .ok)' "$out" > /dev/null
}

cleanup() {  # cleanup <release> <chart dir> <wait>
  local rel=$1 cd=$2 wait=$3 nss n left="" deadline
  nss=$(helm4 get manifest "$rel" -n default 2>/dev/null | yq ea -r 'select(.kind == "Namespace") | .metadata.name' 2>/dev/null | grep -v '^---$' | grep .)
  if helm4 status "$rel" -n default > /dev/null 2>&1; then
    helm4 uninstall "$rel" -n default > /dev/null 2>&1 || left+="helm uninstall $rel failed; "
  fi
  [ -d "$cd/crds" ] && { kubectl delete -f "$cd/crds" --ignore-not-found > /dev/null 2>&1 || left+="chart CRDs not deleted; "; }
  deadline=$((SECONDS + wait))
  for n in $nss; do
    while kubectl get namespace "$n" > /dev/null 2>&1; do
      [ "$SECONDS" -ge "$deadline" ] && { left+="namespace $n still there after $wait s; "; break; }
      sleep "${SCEN_POLL:-5}"
    done
  done
  [ -z "$(helm4 list -A -q 2>/dev/null)" ] || left+="releases left: $(helm4 list -A -q | paste -sd' '); "
  [ -z "$left" ] || { echo "$left"; return 1; }
}

case $cmd in
  validate|images|check|cleanup) "$cmd" "$@" ;;
  *) echo "usage: scenario.sh validate|images|check|cleanup ..." >&2; exit 2 ;;
esac
