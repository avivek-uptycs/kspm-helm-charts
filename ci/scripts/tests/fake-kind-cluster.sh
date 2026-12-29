#!/usr/bin/env bash
# =============================================================================
# Stand-ins for ci/scripts/fresh-install.sh tests (E2): kind, docker and the tool image (helm, helm4, kubectl), all in
# one script. Called through three small wrappers that the tests write:   fake-kind-cluster.sh kind|docker|tool <args>
#
# State lives in $STUB (one folder per test):
#   calls.log                every call, one line: "<who> <args>"
#   c/<cluster>/             one folder per kind cluster: version, ns/<name>, rel/<name>, crd/<name>, rules (count)
# The kubeconfig that "kind create" writes holds "cluster: <name>"; the tool stand-in reads it to find the cluster.
#
# Behaviour switches (files in $STUB, absent = normal):
#   pull-limit           docker pull of the image named in it: 429 (Docker Hub limit)   pull-once  fails the first time only
#   pull-fail            docker pull of the image named in it fails  save-fail  docker save fails
#   load-fail            ctr import fails on the node named in it    load-partial  the import ends with 0 but the image
#                        named in it is not on the node             no-nodes      kind get nodes lists nothing
#                        (the import writes the images of a node to c/<cluster>/loaded-<node>)
#   kind-create-rc       exit code of kind create (and no cluster)   node-version   node reports this version
#   node-notready        node is NotReady                            docker-info-rc exit code of docker info
#   tool-missing-<cmd>   helm4 | helm | kubectl does not run          no-ca          helm template makes no certificate
# C1b – images: "helm template <rel> charts/<c>" and "helm install|upgrade --dry-run=server" print a fake render with
#   image uptycs/<rel>:1, plus:  render-image-<rel> (both)  dry-image-<rel> (dry-run only: what a lookup would add)
#   render-fail (helm template of a chart fails)  dryrun-fail-<rel> (the server dry-run fails)  dryrun-garbage-<rel> (it
#   prints no HOOKS:/MANIFEST: – the image check cannot read it). */image-gate.sh = the real one
#   install-fail-<rel>   helm install of <rel> fails                 bug7-fixed     install works into an existing namespace
#   bug7-other           install into an existing namespace fails with another error
#   pods-<rel>           pod lines (NAME READY STATUS ...) for that chart's namespace, instead of "1/1 Running"
#   ready-after-<rel>    pods turn Running only after this many "get pods" calls for that namespace
#   no-crds              the kubequery install creates no CRDs       rules          number of ComplianceRules (default 19)
#   kube-system-bad      a kube-system pod is Pending                 journal        text of the node's journal
#   uninstall-fail       helm uninstall fails                         ns-stuck       namespaces stay after uninstall
#   uninstall-crds       the uninstall also deletes the CRDs
#   slow-<cmd>           seconds the first word of a tool command sleeps (helm4, kubectl …)
# E4 – kubequery installed with uptycsProtectDisabled=false (state: c/<cluster>/protect, vwc/<name>, svc/<name>,
# secret/<name>, crd/constrainttemplates… holding the owning release ("" = the customer's), ct/<name>):
#   protect-install-fail     helm install with Protect fails          webhook-missing-<name>  that webhook is not created
#   webhook-policy           failurePolicy of the webhooks (default Ignore)    no-gk-crd   no Gatekeeper CRD created
#   cluster-blocked          kubectl run in another namespace is rejected by the webhook
#   bug14-fixed              helm upgrade keeps the chart's own Gatekeeper CRD (default: deletes it + ConstraintTemplates)
#   bug14-other              helm upgrade deletes the ConstraintTemplate but keeps the CRD
#   upgrade-fail             helm upgrade fails                        webhook-left  helm uninstall leaves the webhooks
#   customer-crd-taken       install takes over the customer's Gatekeeper CRD (owner becomes kubequery)
#   customer-crd-deleted     upgrade deletes the customer's Gatekeeper CRD
#   ct-apply-fail            kubectl apply of the ConstraintTemplate fails
#   gk-crd-kept              helm uninstall keeps the chart's own Gatekeeper CRD (e.g. a fix with resource-policy keep)
#   ns-slow                  after uninstalling kubequery its namespace is Terminating for this many "get namespace"
#                            calls; an install meanwhile fails "because it is being terminated" (as on a real cluster)
# Step 15 – behaviour. k8sosquery install imitates the image's start script: the chart's CA, enroll secret, flags and
# tags are copied to the node folder c/<cluster>/nodefs/opt/uptycs/osquery/etc (kept after uninstall, like hostPath);
# objects in c/<cluster>/obj/<ns>/<name>.<key>; osquery's log in c/<cluster>/osqlog. Switches:
#   bug16-fixed        chart writes osquery.proxy -> .local_flags holds the proxy     proxy-other   .local_flags holds another proxy
#   bug15-fixed        unversioned tag: the CA still reaches the node                  bug15-other   unversioned: CA missing, no cp error
#   bug15-long-log     unversioned: the cp error followed by ~200 KB of log (more than a pipe holds)
#   node-ca-wrong      node ca.crt differs from the chart's    node-flags-missing  no osquery.flags on the node
#   tags-lost          no tags on the node                     no-swdir            DaemonSet has no SOFTWARE_DIR
#   osqueryd-gone      no osqueryd process                     osqueryd-no-certs   osqueryd without --tls_server_certs
#   restarts           osquery container restarted 3 times     ctr-tag-fail        ctr images tag fails
#   unversioned-fail   helm install with the unversioned tag fails    unversioned-notrunning  that pod never runs
#   kq-ca-baked        kubequery's --tls_server_certs file is the image's own CA    kq-no-tls  no --tls_server_certs
#   rbac-flip          lines "<verb> <group> <resource> <namespace>" ("-" = none) whose SubjectAccessReview answer
#                      is the opposite of the catalog's; a review for another user than kubequery's SA answers false
#   osq-ca-empty       the osquery release's nginx-secret is empty (and so is the node's copy)
#   proxy-not-in-cm    the chart puts no proxy in the ConfigMap at all (node proxy empty for ANOTHER reason than #16)
#   proxy-both         the ConfigMap holds the proxy under BOTH names, osquery still has none (not the #16 signature)
#   Tags changed with helm upgrade (--set configmap.data.tags=…): the ConfigMap follows; by default the upgrade restarts
#   osquery (pod uid generation c/<cluster>/osq-gen + 1) and the start script writes the new tags (none = no file).
#   "kubectl rollout restart daemonset" restarts it too. Switches:
#   tags-no-restart    the upgrade does not restart osquery (only a manual rollout restart writes the tags)
#   tags-stale         the start script never removes or rewrites an existing tags file
#   tags-cm-stuck      the upgrade leaves the ConfigMap's tags as they were
# Step 15 piece 2 – node groups. "kind create cluster --config" makes the nodes control-plane, worker, worker2 with the
# config's labels (c/<cluster>/nodes/<node> = node-type). helm install/upgrade of k8sosquery with -f <values> (node
# groups): a small scheduler places one pod per node (c/<cluster>/pods/<pod> = node|DaemonSet|uid|rev|phase|deleting|
# ready|cpu|memory|for – for = the node the DaemonSet made it for), keeps c/<cluster>/ds/<name>, writes the node's tags (nodefs-<node>) and logs every pod change in
# c/<cluster>/podlog (what "kubectl get pods --watch" prints when the watch is stopped: docker rm -f -> $STUB/watch-stop).
# Switches:
#   ng-kind-fail       kind create with --config fails            ng-node-missing     only control-plane and worker
#   ng-install-fail    node-group install fails                   ng-wrong-ds         worker2 gets the default DaemonSet's pod
#   ng-two             worker2 also runs a default pod                 ng-res-wrong        medium's pod gets large's limits
#   ng-tags-shared     worker2 gets the shared tags               ng-relabel-stuck    a label change moves no pod
#   ng-remove-hangs    as on the cgroup v1 agent: after a label change the old pod is marked for deletion but stays
#                      Running (never goes), the new group's pod is made for the node and stays Pending (unscheduled)
#   ng-old-kept        with ng-remove-hangs: the old pod is NOT marked for deletion (two live pods for the node)
#   ng-new-other-node  with ng-remove-hangs: the new pod is made for worker2, not for the relabelled node
#   ng-proc-stuck      failure diagnostics: osqueryd in state D, its container still Running, a FailedKillPod event
#   ng-diag-broken     the failure diagnostics' docker calls (stats, exec crictl/ps/journalctl/sh) fail
#   ng-diag-hang       crictl on a node answers only after 3 s (the tests set the diagnostics' limit to 1 s)
#   ng-sandbox-stuck   failure diagnostics as in Jenkins #50/#52: the pod sandbox cannot be stopped (containerd
#                      StopPodSandbox deadline exceeded), the pause process left in the pod's cgroup in state D
#   ng-bad-uid         worker2's pod uid as shown with ng-pod-state (e.g. shell characters: must never reach a node's sh)
#   control experiment (after a failed relabel; variants v0..v3; state c/<cluster>/ctl-ds, ctl-cur = the variant
#   on worker2, ctl-pod-<v> = phase|ready|deletionTimestamp). The switches ng-ctl-stuck/-notready/-unreadable hold
#   the variant they hit (empty file = v0):
#   ng-ctl-stuck       that control pod is not removed (stays Running with a deletionTimestamp, FailedKillPod)
#   ng-ctl-apply-fail  kubectl apply of the control manifest fails      ng-ctl-notready  that control pod never gets ready
#   ng-ctl-unreadable  reading that control pod fails once it is being removed
#   ng-ctl-gone-after  every control pod is still there (being deleted) for this many reads after its label is removed
#   ng-newproc         what the "processes started since the stuck pod's sandbox" script prints (default: pause only)
#   ng-cgroup          what "stat -fc %T /sys/fs/cgroup" prints on a node (default cgroup2fs)
#   ng-workers-ready-after  the workers are NotReady for this many "get nodes" calls (kind --wait only waits for
#                      the control-plane; workers join later)   ng-workers-notready  the workers never turn Ready
#   ng-rolling-keeps   RollingUpdate replaces nothing             ng-ondelete-replaces  OnDelete replaces like RollingUpdate
#   ng-no-recreate     a deleted pod does not come back           ng-default-left     disableDefault keeps the default DaemonSet
#   ng-catchall-left   the catch-all DaemonSet stays after the group is removed     ng-upgrade-fail  node-group upgrade fails
#   ng-overlap         a replacement pod runs before the old one stopped            ng-watch-garbage  watch prints an error line
#   ng-watch-dead      the watch prints nothing
#   ng-overlap-terminating  the new pod runs while the old one is being deleted but still Running (still an overlap)
#   ng-stopped-late    the old pod has stopped (Succeeded) but is not deleted yet when the new one runs (NO overlap)
#   ng-slow            the node-group install sleeps 3 s (to abort during it)
#   ng-pod-state       "phase|deleting|ready" shown for worker2's pod (e.g. "Pending||true": never settles)
#   ng-deleted-running the old pod disappears while still Running (force delete), then the new one runs (NO overlap)
# =============================================================================
set -uo pipefail
D=$STUB
who=$1; shift
echo "$who $*" >> "$D/calls.log"

ns_of() { case $1 in k8sosquery) echo uptycs ;; kubequery) echo kubequery ;; esac; }
UNV=helm-e2-unversioned
setval() { local k=$1; shift; local v=""; while [ $# -gt 0 ]; do [ "$1" = --set ] && [[ "$2" == "$k="* ]] && v=${2#"$k="}; shift; done; echo "$v"; }
setfile() { local k=$1; shift; local v=""; while [ $# -gt 0 ]; do [ "$1" = --set-file ] && [[ "$2" == "$k="* ]] && v=${2#"$k="}; shift; done; echo "$v"; }
obj() { mkdir -p "$C/obj/$1"; printf '%s' "$4" > "$C/obj/$1/$2.$3"; }   # obj <ns> <name> <key> <value>
osq_start() {   # what the osquery image's start script does on install (see ci/DECISIONS.md, step 15)
  local img=$1 ca=$2 tags=$3 proxy=$4 E=$C/nodefs/opt/uptycs/osquery/etc
  mkdir -p "$E"; : > "$C/osqlog"
  if [ "${img##*:}" = "$UNV" ] && [ ! -f "$D/bug15-fixed" ]; then
    [ -f "$D/bug15-other" ] || printf "mkdir: can't create directory '/etc/osquery/cert': Read-only file system\ncp: can't stat '/etc/osquery/cert/ca.crt': No such file or directory\n" >> "$C/osqlog"
    # bug15-long-log: ~200 KB of log AFTER the copy error (> 64 KB pipe buffer: "logs | grep -q" would hit a broken pipe)
    if [ -f "$D/bug15-long-log" ]; then for i in $(seq 1 2000); do printf 'I1221 10:00:00.000000 osqueryd: long log line %04d ........................................\n' "$i"; done >> "$C/osqlog"; fi
  elif [ -f "$D/node-ca-wrong" ]; then echo WRONG > "$E/ca.crt"
  else printf '%s' "$ca" > "$E/ca.crt"; fi
  printf '%s' "__UPTYCS_SECRET__" > "$E/uptycs.secret"
  [ -f "$D/node-flags-missing" ] || printf '%s' "$(cat "$C/obj/uptycs/uptycs-config.osquery.flags")" > "$E/osquery.flags"
  # osquery keeps "a/1,b/2" as the lines "a=1" "b=2" (seen on real nodes)
  if [ -f "$D/tags-lost" ]; then : > "$E/uptycs_tags"; else tr ',' '\n' <<<"$tags" | sed 's#/#=#' > "$E/uptycs_tags"; fi
  if [ -f "$D/proxy-other" ]; then echo "proxy_hostname=other.proxy:1" > "$E/.local_flags"
  elif [ -f "$D/bug16-fixed" ]; then echo "proxy_hostname=$proxy" > "$E/.local_flags"
  else echo "proxy_hostname=" > "$E/.local_flags"; fi
}
osq_restart() {   # osquery pod restarted: a new uid, and the start script writes the ConfigMap's tags to the node
  local E=$C/nodefs/opt/uptycs/osquery/etc t
  echo $(( $(cat "$C/osq-gen" 2>/dev/null || echo 0) + 1 )) > "$C/osq-gen"
  t=$(cat "$C/obj/uptycs/uptycs-config.osquery.tags" 2>/dev/null | tr -d '[:space:]')
  [ -f "$D/tags-stale" ] && [ -f "$E/uptycs_tags" ] && return 0
  if [ -n "$t" ]; then tr ',' '\n' <<<"$t" | sed 's#/#=#' > "$E/uptycs_tags"; else rm -f "$E/uptycs_tags"; fi
}
GK=constrainttemplates.templates.gatekeeper.sh
# ---- node groups (step 15 piece 2) ----
ng_ev() { echo "$1|$2|$(basename "$C")-$3|$4|$5" >> "$C/podlog"; }   # ng_ev <EVENT> <pod> <node> <phase> <deleting>
ng_want() {   # ng_want <node>: the DaemonSet whose pod belongs there ("" = none)
  local l; l=$(cat "$C/nodes/$1")
  [ "$1" = worker2 ] && [ -f "$D/ng-wrong-ds" ] && { echo uptycs-osquery; return; }
  case $l in
    medium) echo uptycs-osquery-medium ;; large|xlarge) echo uptycs-osquery-large ;;
    *) if [ "$(sed -n 's/^dd=//p' "$C/ngcfg")" = true ]; then grep -q '^catch=1' "$C/ngcfg" && echo uptycs-osquery-catchall
       else echo uptycs-osquery; fi ;;
  esac
}
ng_start() {  # ng_start <node> <ds>: a new pod
  local n=$1 ds=$2 u p res tags E
  u=$(( $(cat "$C/uid" 2>/dev/null || echo 0) + 1 )); echo "$u" > "$C/uid"; p="$ds-p$u"
  case $ds in *-medium) res="500m|500Mi"; [ -f "$D/ng-res-wrong" ] && res="900m|900Mi" ;; *-large) res="900m|900Mi" ;; *) res="1|1Gi" ;; esac
  echo "$n|$ds|$(printf "00000000-0000-4000-8000-%012d" "$u")|$(sed -n 's/^rev=//p' "$C/ngcfg")|Running||true|$res|$n" > "$C/pods/$p"
  ng_ev ADDED "$p" "$n" Pending ""; ng_ev MODIFIED "$p" "$n" Running ""
  tags=$(sed -n 's/^tags=//p' "$C/ngcfg"); { [ "$ds" = uptycs-osquery-large ] && [ ! -f "$D/ng-tags-shared" ]; } && tags=team/large-nodes
  E=$C/nodefs-$n/opt/uptycs/osquery/etc; [ "$n" = control-plane ] && E=$C/nodefs/opt/uptycs/osquery/etc; mkdir -p "$E"; tr ',' '\n' <<<"$tags" | sed 's#/#=#' > "$E/uptycs_tags"
}
ng_stop() {   # ng_stop <pod>
  local n; n=$(cut -d'|' -f1 "$C/pods/$1")
  ng_ev MODIFIED "$1" "$n" Running "2026-12-15T10:00:00Z"; ng_ev MODIFIED "$1" "$n" Succeeded "2026-12-15T10:00:00Z"
  ng_ev DELETED "$1" "$n" Succeeded "2026-12-15T10:00:00Z"; rm -f "$C/pods/$1"
}
ng_replace() {  # ng_replace <node> <old pod> <new DaemonSet or "">: the order of the pod changes, as the switches say
  local n=$1 p=$2 want=$3
  if [ -z "$want" ]; then ng_stop "$p"
  elif [ -f "$D/ng-overlap" ]; then ng_start "$n" "$want"; ng_stop "$p"
  elif [ -f "$D/ng-overlap-terminating" ]; then ng_ev MODIFIED "$p" "$n" Running "2026-12-15T10:00:00Z"; ng_start "$n" "$want"; ng_stop "$p"
  elif [ -f "$D/ng-deleted-running" ]; then ng_ev DELETED "$p" "$n" Running "2026-12-15T10:00:00Z"; rm -f "$C/pods/$p"; ng_start "$n" "$want"
  elif [ -f "$D/ng-stopped-late" ]; then
    ng_ev MODIFIED "$p" "$n" Running "2026-12-15T10:00:00Z"; ng_ev MODIFIED "$p" "$n" Succeeded "2026-12-15T10:00:00Z"
    ng_start "$n" "$want"; ng_ev DELETED "$p" "$n" Succeeded "2026-12-15T10:00:00Z"; rm -f "$C/pods/$p"
  else ng_stop "$p"; ng_start "$n" "$want"; fi
}
ng_hang() {   # ng_hang: a label change with ng-remove-hangs – per node, the pod that is not being deleted and belongs to
  # another DaemonSet: Pending -> gone at once, Running -> marked for deletion, stays; then a Pending pod of the right one
  local n want f p ds u
  # shellcheck disable=SC2045  # the fake's own file names (no spaces); ls gives the order
  for n in $(ls "$C/nodes"); do
    want=$(ng_want "$n"); p=""
    for f in "$C"/pods/*; do [ -f "$f" ] || continue
      awk -F'|' -v n="$n" '($1 == n || $10 == n) && $6 == "" { f = 1 } END { exit !f }' "$f" && p=${f##*/}; done
    [ -n "$p" ] && [ "$(cut -d'|' -f2 "$C/pods/$p")" = "$want" ] && continue
    if [ -n "$p" ] && [ "$(cut -d'|' -f5 "$C/pods/$p")" = Pending ]; then ng_ev DELETED "$p" "" Pending ""; rm -f "$C/pods/$p"
    elif [ -n "$p" ] && [ ! -f "$D/ng-old-kept" ]; then
      awk -F'|' -v OFS='|' '{ $6 = "2026-12-17T03:06:04Z"; $7 = "false"; print }' "$C/pods/$p" > "$C/pods/$p.t" && mv "$C/pods/$p.t" "$C/pods/$p"
      ng_ev MODIFIED "$p" "$n" Running "2026-12-17T03:06:04Z"
    fi
    [ -n "$want" ] || continue
    u=$(( $(cat "$C/uid" 2>/dev/null || echo 0) + 1 )); echo "$u" > "$C/uid"; ds=$want
    echo "|$ds|$(printf "00000000-0000-4000-8000-%012d" "$u")|$(sed -n 's/^rev=//p' "$C/ngcfg")|Pending|||1|1Gi|$([ -f "$D/ng-new-other-node" ] && echo worker2 || echo "$n")" > "$C/pods/$ds-p$u"
    ng_ev ADDED "$ds-p$u" "" Pending ""
  done
}
ng_reconcile() {   # ng_reconcile <why: helm|label|delete>
  local n want p cur rev strat
  [ "$1" = label ] && [ -f "$D/ng-remove-hangs" ] && { ng_hang; return; }
  rev=$(sed -n 's/^rev=//p' "$C/ngcfg"); strat=$(sed -n 's/^strategy=//p' "$C/ngcfg")
  [ -f "$D/ng-rolling-keeps" ] && [ "$strat" = RollingUpdate ] && strat=OnDelete
  [ -f "$D/ng-ondelete-replaces" ] && [ "$strat" = OnDelete ] && strat=RollingUpdate
  # shellcheck disable=SC2045  # the fake's own file names (no spaces); ls gives the order
  for n in $(ls "$C/nodes"); do
    want=$(ng_want "$n"); p=$(grep -l "^$n|" "$C"/pods/* 2>/dev/null | head -1); p=${p##*/}
    if [ -z "$p" ]; then
      [ -n "$want" ] && { [ "$1" != delete ] || [ ! -f "$D/ng-no-recreate" ]; } && ng_start "$n" "$want"
      continue
    fi
    cur=$(cut -d'|' -f2 "$C/pods/$p")
    if [ "$cur" != "$want" ]; then
      [ "$1" = label ] && [ -f "$D/ng-relabel-stuck" ] && continue
      ng_replace "$n" "$p" "$want"
    elif [ "$(cut -d'|' -f4 "$C/pods/$p")" != "$rev" ] && [ "$strat" = RollingUpdate ] && [ "$1" = helm ]; then
      ng_replace "$n" "$p" "$want"
    fi
  done
  rm -rf "$C/ds"; mkdir -p "$C/ds"
  { [ "$(sed -n 's/^dd=//p' "$C/ngcfg")" != true ] || [ -f "$D/ng-default-left" ]; } && touch "$C/ds/uptycs-osquery"
  grep -q '^catch=1' "$C/ngcfg" && touch "$C/ds/uptycs-osquery-catchall"
  [ -f "$D/ng-catchall-left" ] && [ -f "$C/was-catchall" ] && touch "$C/ds/uptycs-osquery-catchall"
  grep -q '^catch=1' "$C/ngcfg" && touch "$C/was-catchall"
  touch "$C/ds/uptycs-osquery-medium" "$C/ds/uptycs-osquery-large"
  if [ -f "$D/ng-two" ] && [ ! -f "$C/two-done" ]; then touch "$C/two-done"; ng_start worker2 uptycs-osquery; fi
}
ng_cfg() {    # ng_cfg <values file>: what the fake reads from the run's values
  { echo "rev=$(sed -n 's/.*helm-e2\/rev: "\([0-9]*\)".*/\1/p' "$1")"
    grep -q 'type: OnDelete' "$1" && echo strategy=OnDelete || echo strategy=RollingUpdate
    echo "dd=$(sed -n 's/^ *disableDefault: //p' "$1")"
    grep -q 'name: catchall' "$1" && echo catch=1 || echo catch=0
    echo "tags=$(sed -n 's/^    tags: "\(.*\)"$/\1/p' "$1")"; } > "$C/ngcfg"
}
valfile() { while [ $# -gt 0 ]; do [ "$1" = -f ] && { echo "$2"; return; }; shift; done; }
# fake_render <release> <extra images, one per line>: the chart's workload (allowed image) + one container per extra image
fake_render() {
  printf -- '---\n# Source: %s/templates/workload.yaml\napiVersion: apps/v1\nkind: DaemonSet\nmetadata: {name: %s}\nspec:\n  template:\n    spec:\n      containers:\n      - {name: main, image: "uptycs/%s:1"}\n' "$1" "$1" "$1"
  local i; while IFS= read -r i; do [ -n "$i" ] && printf '      - {name: extra, image: "%s"}\n' "$i"; done <<<"$2"
}

case $who in
# ------------------------------------------------------------------ kind ---
kind)
  case "$1 ${2:-}" in
    "version "*) echo "kind v0.27.0 go1.23 linux/amd64" ;;
    "create cluster")
      shift 2; name=""; image=""; kc=""
      cfg=""
      while [ $# -gt 0 ]; do case $1 in --name) name=$2; shift ;; --image) image=$2; shift ;; --kubeconfig) kc=$2; shift ;; --config) cfg=$2; shift ;; esac; shift; done
      [ -n "$cfg" ] && [ -f "$D/ng-kind-fail" ] && { echo "ERROR: failed to create cluster: could not join worker"; exit 1; }
      rc=$(cat "$D/kind-create-rc" 2>/dev/null || echo 0)
      [ "$rc" = 0 ] || { echo "ERROR: failed to create cluster: node(s) already exist for a cluster with the name"; exit "$rc"; }
      v=${image#kindest/node:}; v=${v%%@*}
      mkdir -p "$D/c/$name/ns" "$D/c/$name/rel" "$D/c/$name/crd"
      for n in default kube-system; do touch "$D/c/$name/ns/$n"; done
      echo "${v}" > "$D/c/$name/version"
      if [ -n "$cfg" ]; then
        mkdir -p "$D/c/$name/nodes" "$D/c/$name/pods"; : > "$D/c/$name/nodes/control-plane"; : > "$D/c/$name/podlog"
        i=0; for l in $(sed -n 's/.*labels: {node-type: \([a-z]*\)}.*/\1/p' "$cfg"); do
          i=$((i + 1)); w=worker; [ "$i" -gt 1 ] && w=worker$i
          [ "$w" = worker2 ] && [ -f "$D/ng-node-missing" ] && continue
          echo "$l" > "$D/c/$name/nodes/$w"
        done
      fi
      printf 'cluster: %s\n' "$name" > "$kc"
      echo "Creating cluster \"$name\" ..." ;;
    "get nodes")   # FRESH_PRELOAD_IMAGES=1: which nodes get the images
      [ "$3" = --name ] || { echo "fake kind get nodes: expected --name" >&2; exit 9; }
      if [ -f "$D/no-nodes" ] || [ ! -d "$D/c/$4" ]; then echo "No kind nodes found for cluster \"$4\"." >&2; exit 0; fi
      if [ -d "$D/c/$4/nodes" ]; then for n in "$D/c/$4/nodes"/*; do echo "$4-${n##*/}"; done; else echo "$4-control-plane"; fi ;;
    "delete cluster")
      shift 2; [ "$1" = --name ] && rm -rf "${D:?}/c/$2"; echo "Deleting cluster \"$2\" ..." ;;
    *) echo "fake kind: unknown: $*" >&2; exit 9 ;;
  esac ;;
# ---------------------------------------------------------------- docker ---
docker)
  if [ -f "$D/ng-diag-broken" ]; then   # the failure diagnostics' own calls fail
    case "$1 ${3:-} ${4:-}" in "stats "*|"exec crictl ps"|"exec crictl pods"|"exec sh -c"|"exec journalctl -u"|"exec stat -fc") echo "Error response from daemon: container is not running" >&2; exit 1 ;; esac
    [ "$1 ${3:-} ${5:-}" = "exec ps pid,stat,etime,wchan:24,args" ] && { echo "Error response from daemon: container is not running" >&2; exit 1; }
  fi
  case $1 in
    info) exit "$(cat "$D/docker-info-rc" 2>/dev/null || echo 0)" ;;
    image) grep -qxF -- "$3" "$D/have-image" 2>/dev/null ;;   # image inspect: already on this machine?
    pull) [ "${2:-}" = -q ] || { echo "fake docker pull: expected -q" >&2; exit 9; }
          if [ -f "$D/pull-limit" ] && [ "$3" = "$(cat "$D/pull-limit")" ]; then echo "error from registry: 429 Too Many Requests" >&2; exit 1; fi
          if [ -f "$D/pull-once" ] && [ "$3" = "$(cat "$D/pull-once")" ]; then rm "$D/pull-once"; echo "timeout" >&2; exit 1; fi
          if [ -f "$D/pull-fail" ] && [ "$3" = "$(cat "$D/pull-fail")" ]; then
            echo "Error response from daemon: Get \"https://registry-1.docker.io/v2/\": dial tcp: lookup registry-1.docker.io: i/o timeout" >&2; exit 1; fi
          echo "docker.io/$3" ;;
    save) [ -f "$D/save-fail" ] && { echo "Error response from daemon: fake save failure" >&2; exit 1; }
          shift; printf '%s\n' "$@" ;;   # the "tar" = the image names
    rm) touch "$D/watch-stop" ;;
    stats) for n in "${@: -3}"; do echo "$n cpu=1.5% mem=300MiB / 7.6GiB"; done ;;
    run)   # the tool image (tool() without FRESH_TOOL_RUNNER): options, image, command -> the tool stand-in
      shift; kc=""
      while [ $# -gt 0 ]; do
        case $1 in
          --rm|--network=*) ;;
          -u|-v|-w|--name) shift ;;
          -e) [[ "$2" == KUBECONFIG=* ]] && kc=${2#KUBECONFIG=}; shift ;;
          -*) echo "fake docker run: unknown option $1" >&2; exit 9 ;;
          *) shift; break ;;
        esac; shift
      done
      KUBECONFIG=$kc exec "$0" tool "$@" ;;
    exec)
      if [ "$2" = -i ]; then   # images from this machine into a node (stdin = docker save)
        [ "${*:4}" = "ctr --namespace=k8s.io images import --digests --snapshotter=overlayfs -" ] || { echo "fake docker exec -i: unknown: $*" >&2; exit 9; }
        imgs=$(cat); [ -f "$D/load-fail" ] && [ "$3" = "$(cat "$D/load-fail")" ] && { echo "ctr: fake import failure" >&2; exit 1; }
        for d in "$D"/c/*/; do d=${d%/}; case $3 in "${d##*/}"-control-plane|"${d##*/}"-worker|"${d##*/}"-worker2)
          grep -vxF -- "$(cat "$D/load-partial" 2>/dev/null || echo -)" <<<"$imgs" > "$d/loaded-$3" ;; esac; done
        exit 0
      fi
      case $2 in
        *-control-plane) C=$D/c/${2%-control-plane}; NF=nodefs ;;
        *-worker|*-worker2) C=$D/c/${2%-worker*}; NF=nodefs-${2##*-} ;;
      esac
      shift 2
      case $1 in
        journalctl)
          if [ "$2 ${3:-}" = "-u containerd" ]; then   # containerd's log (failure diagnostics)
            echo 'containerd: level=info msg="StopPodSandbox for p1"'
            [ -f "$D/ng-sandbox-stuck" ] && echo 'containerd: level=error msg="StopPodSandbox for \"p1\" failed" error="failed to stop sandbox container p1 in SANDBOX_READY state: context deadline exceeded"'
            exit 0
          fi
          if [ "$2" = -u ]; then   # the kubelet's log (failure diagnostics)
            echo "kubelet: I1215 SyncLoop (probe) pod=uptycs/uptycs-osquery-medium-x"
            [ -f "$D/ng-proc-stuck" ] && echo 'kubelet: E1215 "KillContainer from runtime service failed" err="rpc error: code = DeadlineExceeded" containerName="uptycs-osquery"'
            exit 0
          fi
          cat "$D/journal" 2>/dev/null; exit 0 ;;
        cat) cat "$C/$NF$2" 2>/dev/null || { echo "cat: $2: No such file or directory" >&2; exit 1; } ;;
        ls) ls -la "$C/$NF$3" 2>&1 ;;
        test) [ -s "$C/$NF$3" ] ;;
        rm) rm -rf "${C:?}/$NF$3" ;;
        crictl) if [ "$2" = inspecti ]; then nd=${NF#nodefs}; nd=${nd#-}; grep -qsxF -- "$4" "$C/loaded-${C##*/}-${nd:-control-plane}"; exit; fi
                [ -f "$D/ng-diag-hang" ] && sleep 3
                if [ "$2" = pods ]; then
                  printf 'POD ID  CREATED  STATE  NAME  NAMESPACE  ATTEMPT\np1  5m  %s  uptycs-osquery-medium-x  uptycs  0\n' \
                    "$([ -f "$D/ng-sandbox-stuck" ] && echo Ready || echo NotReady)"; exit 0
                fi
                printf 'CONTAINER  IMAGE  CREATED  STATE  NAME  ATTEMPT  POD ID  POD\nabc123  x  5m  %s  uptycs-osquery  0  p1  uptycs-osquery-medium-x\n' \
                  "$([ -f "$D/ng-proc-stuck" ] && echo Running || echo Exited)" ;;
        sh)   # only what the command asks for
          if [[ "$3" == *"ps -eo pid=,ppid=,etimes="* ]]; then   # processes started since the stuck pod's sandbox; args = uids
            echo "${*:5}" >> "$D/newproc-args"   # sh -c <script> sh <uid…>: the uids
            if [ -f "$D/ng-newproc" ]; then cat "$D/ng-newproc"; else echo "(the pod's /pause: pid 812, started 60 s ago)"; echo "812 S do_sys_pause 60s pod_x/cri-containerd-abc /pause"; fi
            exit 0
          fi
          if [[ "$3" == *"cgroup.procs"* ]]; then   # processes in the stuck pods' cgroups: the pause process when stuck
            [ -f "$D/ng-sandbox-stuck" ] && echo "812 D (disk sleep) cgroup_freeze /pause"
            exit 0
          fi
          [[ "$3" == *"cat /proc/loadavg"* ]] && echo "0.42 0.30 0.20 1/300 99"
          [[ "$3" == *'grep -E "^(MemTotal|MemAvailable|SwapFree):" /proc/meminfo'* ]] && printf 'MemTotal: 8000000 kB\nMemAvailable: 5000000 kB\nSwapFree: 0 kB\n'
          exit 0 ;;
        ps)
          if [ "$1 $2 ${3:-}" = "ps -eo pid,stat,etime,wchan:24,args" ]; then
            echo "    PID STAT     ELAPSED WCHAN                    COMMAND"; echo "      1 Ss         10:00 do_epoll_wait            /sbin/init"
            echo "   4242 $([ -f "$D/ng-proc-stuck" ] && echo Dl || echo Sl)        05:00 $([ -f "$D/ng-proc-stuck" ] && echo fuse_wait || echo futex_wait_queue) /opt/uptycs/osquery/bin/osqueryd --flagfile=x"
            exit 0
          fi
          [ -f "$C/rel/k8sosquery" ] && [ ! -f "$D/osqueryd-gone" ] || exit 0
          E=/opt/uptycs/osquery/etc; certs="--tls_server_certs=$E/ca.crt "; [ -f "$D/osqueryd-no-certs" ] && certs=""
          echo "/opt/uptycs/osquery/bin/osqueryd --flagfile=$E/osquery.flags --software_update=false ${certs}--enroll_secret_path=$E/uptycs.secret"
          echo "/opt/uptycs/osquery/bin/osqueryd" ;;
        stat) cat "$D/ng-cgroup" 2>/dev/null || echo cgroup2fs ;;
        ctr) [ -f "$D/ctr-tag-fail" ] && { echo "ctr: image \"$7\": not found" >&2; exit 1; }; echo "$8" ;;
        *) echo "fake docker exec: unknown: $*" >&2; exit 9 ;;
      esac ;;
    *) echo "fake docker: unknown: $*" >&2; exit 9 ;;
  esac ;;
# ------------------------------------------------------------------ tool ---
tool)
  cmd=$1; shift
  [ -f "$D/slow-$cmd" ] && sleep "$(cat "$D/slow-$cmd")"
  [ -f "$D/tool-missing-$cmd" ] && { echo "exec: \"$cmd\": executable file not found" >&2; exit 127; }
  C=""; [ -n "${KUBECONFIG:-}" ] && [ -f "$KUBECONFIG" ] && C=$D/c/$(sed -n 's/^cluster: //p' "$KUBECONFIG")
  case "$cmd $1" in
    "helm4 version"|"helm version") echo "v4.3.2"; exit 0 ;;
    "kubectl version") echo "Client Version: v1.30.14"; exit 0 ;;
    "helm template")
      case " $* " in *" --show-only "*) printf 'apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: %s\n' "$GK"; exit 0 ;; esac
      case ${3:-} in charts/*)   # C1b: a chart render (the fake CA chart is $2 alone)
        [ -f "$D/render-fail" ] && { echo "Error: template: fake render failure" >&2; exit 1; }
        fake_render "$2" "$(cat "$D/render-image-$2" 2>/dev/null)"; exit 0 ;; esac
      [ -f "$D/no-ca" ] && { echo "Error: template: parse error"; exit 1; }
      printf -- '---\n# Source: fakeca/templates/ca.yaml\napiVersion: v1\nkind: ConfigMap\ndata:\n  ca.crt: |\n    -----BEGIN CERTIFICATE-----\n    MIIBfakefake\n    -----END CERTIFICATE-----\n'; exit 0 ;;
  esac
  case $cmd in */image-gate.sh) exec "$cmd" "$@" ;; esac    # C1b: the real image check (needs yq, jq: tool image)
  [ -n "$C" ] && [ -d "$C" ] || { echo "error: no cluster (kubeconfig '${KUBECONFIG:-}')" >&2; exit 1; }
  case $cmd in
  helm|helm4)
    case " $* " in *" --dry-run=server "*)   # C1b: server dry-run before every install / upgrade – changes nothing
      [ "$1" = install ] || [ "$1" = upgrade ] || { echo "fake: unexpected dry-run: $*" >&2; exit 9; }
      case " $* " in *" --hide-secret "*) ;; *) echo "fake: dry-run without --hide-secret would print Secrets" >&2; exit 98 ;; esac
      [ -f "$D/dryrun-fail-$2" ] && { echo "Error: fake server dry-run failure for $2"; exit 1; }
      [ -f "$D/dryrun-garbage-$2" ] && { echo "garbage, not helm output"; exit 0; }
      printf 'NAME: %s\nSTATUS: pending-%s\nDESCRIPTION: Dry run complete\nHOOKS:\nMANIFEST:\n' "$2" "$1"
      fake_render "$2" "$(cat "$D/render-image-$2" "$D/dry-image-$2" 2>/dev/null)"
      printf 'NOTES:\nimage: evil.io/notes/never-read:1\n'; exit 0 ;;
    esac
    case $1 in
      install|upgrade)
        vf=$(valfile "$@")
        if [ -n "$vf" ] && [ "$2" = k8sosquery ]; then   # node groups (step 15 piece 2)
          [ "$1" = install ] && [ -f "$D/ng-slow" ] && sleep 3
          [ "$1" = install ] && [ -f "$D/ng-install-fail" ] && { echo "Error: INSTALLATION FAILED: fake node-group failure"; exit 1; }
          [ "$1" = upgrade ] && [ -f "$D/ng-upgrade-fail" ] && { echo "Error: UPGRADE FAILED: fake node-group failure"; exit 1; }
          touch "$C/rel/k8sosquery"; mkdir -p "$C/ns"; touch "$C/ns/uptycs"
          ng_cfg "$vf"; ng_reconcile helm; echo "STATUS: deployed"; exit 0
        fi ;;&
      install)
        rel=$2; ns=$(ns_of "$rel")
        [ -s "$C/terminating-$ns" ] && { echo "Error: INSTALLATION FAILED: serviceaccounts is forbidden: unable to create new content in namespace $ns because it is being terminated"; exit 1; }
        [ -f "$D/install-fail-$rel" ] && { echo "Error: INSTALLATION FAILED: fake failure for $rel"; exit 1; }
        if [ -f "$C/ns/$ns" ] && [ ! -f "$D/bug7-fixed" ]; then
          [ -f "$D/bug7-other" ] && { echo "Error: INSTALLATION FAILED: context deadline exceeded"; exit 1; }
          echo "Error: INSTALLATION FAILED: Unable to continue with install: Namespace \"$ns\" in namespace \"\" exists and cannot be imported into the current release: invalid ownership metadata"; exit 1
        fi
        if [ "$rel" = kubequery ] && [[ " $* " == *" uptycsProtectDisabled=false "* ]]; then
          [ -f "$D/protect-install-fail" ] && { echo "Error: INSTALLATION FAILED: fake Protect failure"; exit 1; }
          mkdir -p "$C/vwc" "$C/svc" "$C/secret" "$C/ct"; touch "$C/protect"
          for w in kubequery-webhook kubequery-webhook-gatekeeper; do
            [ -f "$D/webhook-missing-$w" ] || { cat "$D/webhook-policy" 2>/dev/null || echo Ignore; } > "$C/vwc/$w"
            touch "$C/svc/$w"
          done
          touch "$C/secret/webhook-server-tls"
          if [ ! -f "$C/crd/$GK" ]; then [ -f "$D/no-gk-crd" ] || echo kubequery > "$C/crd/$GK"
          elif [ -f "$D/customer-crd-taken" ]; then echo kubequery > "$C/crd/$GK"; fi
        fi
        touch "$C/ns/$ns" "$C/rel/$rel"; echo "$cmd" > "$C/rel/$rel"
        caf=$(setfile secrets.nginx_secret "$@"); ca=__UPTYCS_NGINX_CRT__; [ -n "$caf" ] && ca=$(cat "$caf")
        [ "$rel" = k8sosquery ] && [ -f "$D/osq-ca-empty" ] && ca=""
        obj "$ns" nginx-secret ca.crt "$ca"
        if [ "$rel" = k8sosquery ]; then
          img=$(setval daemonset.containers.image_name "$@")
          [ "${img##*:}" = "$UNV" ] && [ -f "$D/unversioned-fail" ] && { rm -f "$C/rel/$rel"; echo "Error: INSTALLATION FAILED: fake unversioned failure"; exit 1; }
          tags=$(setval configmap.data.tags "$@"); tags=${tags//\\,/,}; proxy=$(setval configmap.data.local_proxy "$@")
          obj uptycs uptycs-secret uptycs.secret "__UPTYCS_SECRET__"
          obj uptycs uptycs-config osquery.flags "--config_refresh=60"$'\n'"--fake_flag=1"
          obj uptycs uptycs-config osquery.tags "$tags"$'\n'
          if [ -f "$D/proxy-not-in-cm" ]; then :
          elif [ -f "$D/proxy-both" ]; then obj uptycs uptycs-config osquery.proxy "$proxy"$'\n'; obj uptycs uptycs-config osquery.local_proxy "$proxy"$'\n'
          elif [ -f "$D/bug16-fixed" ]; then obj uptycs uptycs-config osquery.proxy "$proxy"$'\n'
          else obj uptycs uptycs-config osquery.local_proxy "$proxy"$'\n'; fi
          echo "$img" > "$C/osq-image"
          osq_start "$img" "$ca" "$tags" "$proxy"
        fi
        if [ "$rel" = kubequery ] && [ ! -f "$D/no-crds" ]; then
          touch "$C/crd/compliancerules.compliance.uptycs.io" "$C/crd/rules.security.events.uptycs.io"
          cat "$D/rules" 2>/dev/null > "$C/rules" || echo 19 > "$C/rules"; [ -s "$C/rules" ] || echo 19 > "$C/rules"
        fi
        echo "STATUS: deployed" ;;
      upgrade)
        rel=$2
        [ -f "$C/rel/$rel" ] || { echo "Error: UPGRADE FAILED: \"$rel\" has no deployed releases"; exit 1; }
        [ -f "$D/upgrade-fail" ] && { echo "Error: UPGRADE FAILED: fake upgrade failure"; exit 1; }
        if [ "$rel" = k8sosquery ] && [[ " $* " == *" configmap.data.tags="* ]]; then   # tags changed
          tags=$(setval configmap.data.tags "$@"); tags=${tags//\\,/,}
          if [ ! -f "$D/tags-cm-stuck" ]; then
            if [ -n "$tags" ]; then obj uptycs uptycs-config osquery.tags "$tags"$'\n'; else rm -f "$C/obj/uptycs/uptycs-config.osquery.tags"; fi
          fi
          [ -f "$D/tags-no-restart" ] || osq_restart
        fi
        if [ -f "$C/protect" ]; then
          if [ -f "$C/crd/$GK" ] && [ "$(cat "$C/crd/$GK")" = kubequery ]; then
            if [ -f "$D/bug14-other" ]; then rm -f "$C"/ct/*
            elif [ ! -f "$D/bug14-fixed" ]; then rm -f "$C/crd/$GK" "$C"/ct/*; fi
          elif [ ! -f "$C/crd/$GK" ]; then echo kubequery > "$C/crd/$GK"
          elif [ -f "$D/customer-crd-deleted" ]; then rm -f "$C/crd/$GK" "$C"/ct/*; fi
        fi
        echo "Release \"$rel\" has been upgraded" ;;
      uninstall)
        rel=$2
        [ -f "$D/uninstall-fail" ] && { echo "Error: uninstall: fake failure"; exit 1; }
        if [ "$rel" = kubequery ] && [ -f "$C/protect" ]; then
          [ -f "$D/webhook-left" ] || rm -f "$C"/vwc/*
          rm -f "$C"/svc/* "$C"/secret/* "$C/protect"
          if [ -f "$C/crd/$GK" ] && [ "$(cat "$C/crd/$GK")" = kubequery ] && [ ! -f "$D/gk-crd-kept" ]; then rm -f "$C/crd/$GK" "$C"/ct/*; fi
        fi
        rm -f "$C/rel/$rel"; rm -rf "${C:?}/obj/$(ns_of "$rel")"
        if [ -f "$D/ns-slow" ] && [ "$rel" = kubequery ]; then cp "$D/ns-slow" "$C/terminating-kubequery"
        elif [ ! -f "$D/ns-stuck" ]; then rm -f "$C/ns/$(ns_of "$rel")"; fi
        [ "$rel" = kubequery ] && rm -f "$C/rules"
        [ -f "$D/uninstall-crds" ] && rm -f "$C"/crd/*
        echo "release \"$rel\" uninstalled" ;;
      *) echo "fake $cmd: unknown: $*" >&2; exit 9 ;;
    esac ;;
  kubectl)
    ctl_hit() { [ -f "$D/$1" ] || return 1; local w; w=$(cat "$D/$1"); [ "${w:-v0}" = "$2" ]; }   # ctl_hit <switch> <variant>: the switch hits it
    ns=""; [ "$1" = -n ] && { ns=$2; shift 2; }
    case "$1 ${2:-}" in
      "get nodes")
        if [ -d "$C/nodes" ]; then
          v=$(cat "$D/node-version" 2>/dev/null || cat "$C/version"); k=$(( $(cat "$C/nodes-calls" 2>/dev/null || echo 0) + 1 )); echo "$k" > "$C/nodes-calls"
          ws=Ready; { [ -f "$D/ng-workers-notready" ] || { [ -f "$D/ng-workers-ready-after" ] && [ "$k" -le "$(cat "$D/ng-workers-ready-after")" ]; }; } && ws=NotReady
          # shellcheck disable=SC2045  # the fake's own file names (no spaces); ls gives the order
          for n in $(ls "$C/nodes"); do st=Ready; [ "$n" = control-plane ] || st=$ws; echo "$(basename "$C")-$n   $st   x   1m   $v   $(cat "$C/nodes/$n")"; done; exit 0
        fi
        st=Ready; [ -f "$D/node-notready" ] && st=NotReady
        v=$(cat "$D/node-version" 2>/dev/null || cat "$C/version")
        echo "$(basename "$C")-control-plane   $st   control-plane   1m   $v" ;;
      "get pods")
        if [ "$ns" = helm-e2-control ]; then
          [ "${3:-}" = -l ] && [[ "${4:-}" == app=ctl-v[0-9] ]] || { echo "fake: control pods are read by their variant's label, got: $*" >&2; exit 9; }
          v=${4#app=ctl-}; P=$C/ctl-pod-$v
          [ -f "$P" ] && ctl_hit ng-ctl-unreadable "$v" && [[ "$(cat "$P")" == *Z ]] && { echo "Unable to connect to the server: EOF" >&2; exit 1; }
          if [ -f "$C/ctl-left-$v" ]; then   # being deleted for a few more reads
            k=$(( $(cat "$C/ctl-left-$v") - 1 )); echo "$k" > "$C/ctl-left-$v"; [ "$k" -lt 0 ] && rm -f "$P" "$C/ctl-left-$v"
          fi
          [ -f "$P" ] && echo "ctl-$v-x7k2p|$(cat "$P")"; exit 0
        fi
        if [ -d "$C/pods" ]; then
          if [[ " $* " == *" --watch "* ]]; then
            rm -f "$D/watch-stop"; for _ in $(seq 1 600); do [ -f "$D/watch-stop" ] && break; sleep 0.05; done
            [ -f "$D/ng-watch-dead" ] && exit 0
            [ -f "$D/ng-watch-garbage" ] && echo "error: watch closed by the server"
            cat "$C/podlog"; exit 0
          fi
          if [[ " $* " == *ownerReferences* ]]; then
            for p in "$C"/pods/*; do
              [ -f "$p" ] || continue
              if [ -f "$D/ng-pod-state" ] && grep -q '^worker2|' "$p"; then
                IFS='|' read -r a b c d _ _ _ h i j < "$p"; [ -f "$D/ng-bad-uid" ] && c=$(cat "$D/ng-bad-uid")
                echo "$(basename "$C")-$a|$b|$c|$d|$(cat "$D/ng-pod-state")|$h|$i|$(basename "$C")-$j"
              else awk -F'|' -v OFS='|' -v p="$(basename "$C")-" '{ if ($1 != "") $1 = p $1; $10 = p $10; print }' "$p"; fi
            done; exit 0
          fi
          if [[ " $* " == *custom-columns=POD* ]]; then   # failure diagnostics: start and delete times
            echo "POD   NODE   STARTED   DELETING"
            for p in "$C"/pods/*; do [ -f "$p" ] || continue; IFS='|' read -r a _ _ _ _ f _ < "$p"; echo "$(basename "$p")   $(basename "$C")-$a   2026-12-16T06:43:50Z   ${f:-<none>}"; done; exit 0
          fi
          # -o name: reverse name order, so "the first pod" is not by chance the one a check wants
          # shellcheck disable=SC2045  # the fake's own file names (no spaces); ls gives the order
          if [[ " $* " == *" -o name "* ]]; then for p in $(ls -r "$C/pods"); do echo "pod/$p"; done; exit 0; fi
        fi
        if [[ " $* " == *"metadata.uid"* ]]; then [ -f "$C/rel/k8sosquery" ] && printf 'uid-%s' "$(cat "$C/osq-gen" 2>/dev/null || echo 0)"; exit 0; fi
        if [[ " $* " == *" -o jsonpath="* ]]; then [ -f "$D/restarts" ] && echo 3 || echo 0; exit 0; fi
        if [ "$ns" = uptycs ] && [ -f "$C/rel/k8sosquery" ] && [ -f "$D/unversioned-notrunning" ] && [[ "$(cat "$C/osq-image" 2>/dev/null)" == *":$UNV" ]]; then echo "uptycs-osquery-x   0/1   ImagePullBackOff   0   1m"; exit 0; fi
        if [ "$ns" = kube-system ]; then
          echo "coredns-1   1/1   Running   0   1m"
          [ -f "$D/kube-system-bad" ] && echo "coredns-2   0/1   Pending   0   1m"
          exit 0
        fi
        [ -f "$C/ns/$ns" ] || exit 0
        rel=""; for r in k8sosquery kubequery; do [ "$(ns_of $r)" = "$ns" ] && rel=$r; done
        [ -f "$C/rel/$rel" ] || exit 0
        n=$(( $(cat "$D/getpods-$ns" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$D/getpods-$ns"
        if [ -f "$D/ready-after-$rel" ] && [ "$n" -lt "$(cat "$D/ready-after-$rel")" ]; then echo "$rel-x   0/1   ContainerCreating   0   1s"
        elif [ -f "$D/pods-$rel" ]; then cat "$D/pods-$rel"
        else echo "$rel-x   1/1   Running   0   1m"; fi ;;
      "get events") echo "LAST SEEN  TYPE  REASON  OBJECT  MESSAGE"
        if [ "$ns" = helm-e2-control ]; then
          for v in $(cat "$C/ctl-placed" 2>/dev/null); do   # every control pod placed so far (a removed one keeps its Killing event)
            echo "2m  Normal  Killing  pod/ctl-$v-x7k2p  Stopping container ctl"
            ctl_hit ng-ctl-stuck "$v" && echo "1m  Warning  FailedKillPod  pod/ctl-$v-x7k2p  error killing pod: failed to \"KillPodSandbox\" with KillPodSandboxError: \"rpc error: code = DeadlineExceeded\""
          done
          exit 0
        fi
        [ -f "$D/ng-proc-stuck" ] && echo "1m  Warning  FailedKillPod  pod/uptycs-osquery-medium-x  error killing pod: context deadline exceeded"
        echo "2m  Normal  Killing  pod/uptycs-osquery-medium-x  Stopping container uptycs-osquery"; exit 0 ;;
      "describe pods") printf 'Name: x\nEvents:\n  Warning  BackOff  fake back-off restarting failed container\n' ;;
      "get crd") [ -f "$C/crd/$3" ] || { echo "Error from server (NotFound): customresourcedefinitions \"$3\" not found" >&2; exit 1; }
                 [[ "${5:-}" == jsonpath=* ]] && printf '%s|' "$(cat "$C/crd/$3")"; exit 0 ;;
      "delete crd") rm -f "$C/crd/$3" "$C"/ct/* ;;
      "get validatingwebhookconfiguration")
        [ -f "$C/vwc/$3" ] || { echo "Error from server (NotFound): validatingwebhookconfigurations \"$3\" not found" >&2; exit 1; }
        [[ "${5:-}" == jsonpath=* ]] && printf '%s' "$(cat "$C/vwc/$3")"; exit 0 ;;
      "get service") [ -f "$C/svc/$3" ] || { echo "Error from server (NotFound): services \"$3\" not found" >&2; exit 1; } ;;
      "get secret")
        if [[ "${5:-}" == jsonpath=* ]]; then
          k=${5#jsonpath=\{.data.}; k=${k%\}}; k=${k//\\./.}
          [ -f "$C/obj/$ns/$3.$k" ] || exit 1; base64 < "$C/obj/$ns/$3.$k" | tr -d '\n'; exit 0
        fi
        [ -f "$C/secret/$3" ] || { echo "Error from server (NotFound): secrets \"$3\" not found" >&2; exit 1; } ;;
      "get configmap")
        k=${5#jsonpath=\{.data.}; k=${k%\}}; k=${k//\\./.}
        [ -f "$C/obj/$ns/$3.$k" ] && cat "$C/obj/$ns/$3.$k"; exit 0 ;;
      "rollout restart")
        [ "${3:-}" = daemonset ] && [ "${4:-}" = -l ] && [ "${5:-}" = app.kubernetes.io/name=uptycs-osquery ] || { echo "fake: unexpected rollout: $*" >&2; exit 9; }
        osq_restart; echo "daemonset.apps/uptycs-osquery restarted" ;;
      "get daemonset")
        if [[ "${3:-}" != -* ]] && [ -n "${3:-}" ]; then [ -f "$C/ds/$3" ]; exit; fi
        [ -f "$D/no-swdir" ] || printf /opt/uptycs/osquery ;;
      "label node")
        n=${3#"$(basename "$C")-"}; [ -f "$C/nodes/$n" ] || { echo "Error from server (NotFound): nodes \"$3\" not found" >&2; exit 1; }
        case $4 in node-type-) : > "$C/nodes/$n" ;; node-type=*) echo "${4#node-type=}" > "$C/nodes/$n" ;;
          helm-e2-control=v[0-3]) v=${4#helm-e2-control=}
            [ -f "$C/ctl-cur" ] && { echo "fake: worker2 still has control label $(cat "$C/ctl-cur") while $v is set" >&2; exit 9; }
            echo "$v" > "$C/ctl-cur"; echo "$v" >> "$C/ctl-placed"
            [ -f "$C/ctl-ds" ] && { ctl_hit ng-ctl-notready "$v" && echo "Pending||" > "$C/ctl-pod-$v" || echo "Running|true|" > "$C/ctl-pod-$v"; } ;;
          helm-e2-control-) v=$(cat "$C/ctl-cur" 2>/dev/null); rm -f "$C/ctl-cur"
            if [ -z "$v" ]; then :
            elif [ "$(cat "$C/ctl-pod-$v" 2>/dev/null)" = "Pending||" ]; then rm -f "$C/ctl-pod-$v"
            elif ctl_hit ng-ctl-stuck "$v" || ctl_hit ng-ctl-unreadable "$v"; then echo "Running|false|2026-12-16T08:56:10Z" > "$C/ctl-pod-$v"
            elif [ -f "$D/ng-ctl-gone-after" ]; then echo "Running|false|2026-12-16T08:56:10Z" > "$C/ctl-pod-$v"; cp "$D/ng-ctl-gone-after" "$C/ctl-left-$v"
            else rm -f "$C/ctl-pod-$v"; fi ;;
        esac
        ng_reconcile label; echo "node/$3 labeled" ;;
      "delete pod/"*) [ -f "$C/pods/${2#pod/}" ] || exit 1; ng_stop "${2#pod/}"; ng_reconcile delete ;;
      "get deploy") printf kubequery-sa ;;
      "exec deploy/kubequery")
        case $5 in
          /opt/uptycs/etc/kubequery.flags) [ -f "$D/kq-no-tls" ] || echo "--tls_server_certs=/opt/uptycs/etc/nginx/ca.crt"; echo "--enroll_secret_path=/opt/uptycs/config/enroll/secret" ;;
          /opt/uptycs/etc/nginx/ca.crt) if [ -f "$D/kq-ca-baked" ]; then echo "BAKED IMAGE CA"; else cat "$C/obj/kubequery/nginx-secret.ca.crt"; fi ;;
          *) echo "cat: can't open '$5': No such file or directory"; exit 1 ;;
        esac ;;
      "create -f")
        case $3 in
          *sar.json)   # SubjectAccessReview: the ClusterRole of the chart, as the catalog describes it
            j=$(cat "$3"); f() { sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p" <<<"$j"; }
            user=$(f user); verb=$(f verb); grp=$(f group); res=$(f resource); n=$(f namespace)
            q="$verb ${grp:--} $res ${n:--}"
            case "$verb $res" in
              "list "*|"watch "*|"get "*|"create events"|"create customresourcedefinitions"|"create constrainttemplates"|"patch compliancerules"|"create rules") a=true ;;
              *) a=false ;;
            esac
            if grep -qxF "$q" "$D/rbac-flip" 2>/dev/null; then [ "$a" = true ] && a=false || a=true; fi
            [[ "$j" == *'"groups":["system:serviceaccounts","system:serviceaccounts:kubequery","system:authenticated"]'* ]] || a=false
            [ "$user" = system:serviceaccount:kubequery:kubequery-sa ] || a=false
            printf '%s' "$a" ;;
          *) echo "fake kubectl create: unknown file $3" >&2; exit 9 ;;
        esac ;;
      "get constrainttemplate") [ -f "$C/ct/$3" ] || { echo "Error from server (NotFound)" >&2; exit 1; } ;;
      "wait "*) [ -f "$C/crd/$GK" ] || { echo "error: no matching resources found" >&2; exit 1; } ;;
      "apply -f")
        case $3 in
          *ct.yaml)
            [ -f "$D/ct-apply-fail" ] && { echo "error: fake apply failure" >&2; exit 1; }
            [ -f "$C/crd/$GK" ] || { echo "error: resource mapping not found for kind \"ConstraintTemplate\"" >&2; exit 1; }
            mkdir -p "$C/ct"; touch "$C/ct/helm-e4-demo"; echo "constrainttemplate.templates.gatekeeper.sh/helm-e4-demo created" ;;
          *ctl.yaml)
            [ -f "$D/ng-ctl-apply-fail" ] && { echo "error: fake apply failure (control)" >&2; exit 1; }
            # each variant = the one before + one part of the osquery pod (the script's NG_CTL_VARIANTS)
            osq=${FRESH_OSQUERY_IMAGE:-uptycs/k8sosquery:5.23.1.31-Uptycs-202611250834}
            all='.hostPID == true and .hostNetwork == true and .terminationGracePeriodSeconds == 30 and .containers[0].imagePullPolicy == "IfNotPresent"'
            pause='.containers[0].image == "registry.k8s.io/pause:3.10" and .containers[0].command == null'
            spec2='(.containers[0].securityContext.privileged == true) and .containers[0].resources.limits.cpu == "500m" and .containers[0].resources.limits.memory == "500Mi"
              and ([.volumes[] | select(.hostPath.path == "/" and .name == "host")] | length == 1) and ([.containers[0].volumeMounts[] | select(.name == "host" and .mountPath == "/host" and .readOnly == true)] | length == 1)
              and ([.volumes[] | select(.hostPath.path == "/opt/uptycs/osquery")] | length == 1) and ([.volumes[] | select(.secret.secretName == "ctl-secret")] | length == 2)
              and ([.volumes[] | select(.configMap.name == "ctl-config")] | length == 1)'
            no2='(.containers[0].securityContext.privileged // false) == false and .volumes == null and .containers[0].resources == null'
            for chk in "v0|(.hostIPC // false) == false and $pause and $no2" "v1|.hostIPC == true and $pause and $no2" "v2|.hostIPC == true and $pause and $spec2" \
                "v3|.hostIPC == true and $spec2 and .containers[0].image == \"$osq\" and (.containers[0].command | join(\" \")) == \"/bin/sh -c while :; do sleep 1; done\""; do
              v=${chk%%|*}
              yq -e "select(.kind == \"DaemonSet\" and .metadata.name == \"ctl-$v\" and .metadata.namespace == \"helm-e2-control\") | .spec.template.spec
                | select(.nodeSelector[\"helm-e2-control\"] == \"$v\" and $all and ${chk#*|})" "$3" >/dev/null 2>&1 \
                || { echo "fake apply: control DaemonSet ctl-$v missing or not as designed" >&2; exit 1; }
            done
            for o in "Namespace|helm-e2-control" "Secret|ctl-secret" "ConfigMap|ctl-config"; do
              yq -e "select(.kind == \"${o%|*}\" and .metadata.name == \"${o#*|}\")" "$3" >/dev/null 2>&1 || { echo "fake apply: control manifest lacks ${o%|*} ${o#*|}" >&2; exit 1; }
            done
            cp "$3" "$D/ctl-applied.yaml"; : > "$C/ctl-ds"; echo "daemonset.apps/ctl-v0 created" ;;
          *gk-crd.yaml) grep -q "kind: CustomResourceDefinition" "$3" || { echo "error: no objects passed to apply" >&2; exit 1; }
            : > "$C/crd/$GK"; echo "customresourcedefinition.apiextensions.k8s.io/$GK created" ;;
          *) echo "fake kubectl apply: unknown file $3" >&2; exit 9 ;;
        esac ;;
      "run "*)
        [ -f "$D/cluster-blocked" ] && { echo "Error from server (InternalError): Internal error occurred: failed calling webhook \"validate.kubequery\": no endpoints available" >&2; exit 1; }
        echo "pod/$2 created" ;;
      "get compliancerules") for i in $(seq 1 "$(cat "$C/rules" 2>/dev/null || echo 0)"); do echo "rule-$i 1m"; done ;;
      "get namespace")
        if [ -n "${3:-}" ] && [ "$3" != --no-headers ]; then
          if [ -s "$C/terminating-$3" ]; then
            left=$(( $(cat "$C/terminating-$3") - 1 ))
            if [ "$left" -le 0 ]; then rm -f "$C/terminating-$3" "$C/ns/$3"; exit 1; fi
            echo "$left" > "$C/terminating-$3"; echo "$3 Terminating 1m"; exit 0
          fi
          [ -f "$C/ns/$3" ] || exit 1; echo "$3 Active 1m"
        else ls "$C/ns"; fi ;;
      "create namespace") touch "$C/ns/$3"; echo "namespace/$3 created" ;;
      "delete namespace") rm -f "$C/ns/$3" ;;
      # a reader that stops early (broken pipe) kills cat -> exit 141, as it stops a real kubectl; never hidden as exit 0
      "logs "*) if [ "$ns" = uptycs ] && [ -f "$C/osqlog" ]; then cat "$C/osqlog"; exit $?; fi; exit 0 ;;
      *) echo "fake kubectl: unknown: $*" >&2; exit 9 ;;
    esac ;;
  *) echo "fake tool: unknown command $cmd" >&2; exit 9 ;;
  esac ;;
esac
