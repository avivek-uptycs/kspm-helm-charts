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
#   kind-create-rc       exit code of kind create (and no cluster)   node-version   node reports this version
#   node-notready        node is NotReady                            docker-info-rc exit code of docker info
#   tool-missing-<cmd>   helm4 | helm | kubectl does not run          no-ca          helm template makes no certificate
#   install-fail-<rel>   helm install of <rel> fails                 bug7-fixed     install works into an existing namespace
#   bug7-other           install into an existing namespace fails with another error
#   pods-<rel>           pod lines (NAME READY STATUS ...) for that chart's namespace, instead of "1/1 Running"
#   ready-after-<rel>    pods turn Running only after this many "get pods" calls for that namespace
#   no-crds              the kubequery install creates no CRDs       rules          number of ComplianceRules (default 19)
#   kube-system-bad      a kube-system pod is Pending                 journal        text of the node's journal
#   uninstall-fail       helm uninstall fails                         ns-stuck       namespaces stay after uninstall
#   uninstall-crds       the uninstall also deletes the CRDs
#   slow-<cmd>           seconds the first word of a tool command sleeps (helm4, kubectl …)
# =============================================================================
set -uo pipefail
D=$STUB
who=$1; shift
echo "$who $*" >> "$D/calls.log"

ns_of() { case $1 in k8sosquery) echo uptycs ;; kubequery) echo kubequery ;; esac; }

case $who in
# ------------------------------------------------------------------ kind ---
kind)
  case "$1 ${2:-}" in
    "version "*) echo "kind v0.27.0 go1.23 linux/amd64" ;;
    "create cluster")
      shift 2; name=""; image=""; kc=""
      while [ $# -gt 0 ]; do case $1 in --name) name=$2; shift ;; --image) image=$2; shift ;; --kubeconfig) kc=$2; shift ;; esac; shift; done
      rc=$(cat "$D/kind-create-rc" 2>/dev/null || echo 0)
      [ "$rc" = 0 ] || { echo "ERROR: failed to create cluster: node(s) already exist for a cluster with the name"; exit "$rc"; }
      v=${image#kindest/node:}; v=${v%%@*}
      mkdir -p "$D/c/$name/ns" "$D/c/$name/rel" "$D/c/$name/crd"
      for n in default kube-system; do touch "$D/c/$name/ns/$n"; done
      echo "${v}" > "$D/c/$name/version"
      printf 'cluster: %s\n' "$name" > "$kc"
      echo "Creating cluster \"$name\" ..." ;;
    "delete cluster")
      shift 2; [ "$1" = --name ] && rm -rf "${D:?}/c/$2"; echo "Deleting cluster \"$2\" ..." ;;
    *) echo "fake kind: unknown: $*" >&2; exit 9 ;;
  esac ;;
# ---------------------------------------------------------------- docker ---
docker)
  case $1 in
    info) exit "$(cat "$D/docker-info-rc" 2>/dev/null || echo 0)" ;;
    exec) cat "$D/journal" 2>/dev/null; exit 0 ;;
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
      [ -f "$D/no-ca" ] && { echo "Error: template: parse error"; exit 1; }
      printf -- '---\n# Source: fakeca/templates/ca.yaml\napiVersion: v1\nkind: ConfigMap\ndata:\n  ca.crt: |\n    -----BEGIN CERTIFICATE-----\n    MIIBfakefake\n    -----END CERTIFICATE-----\n'; exit 0 ;;
  esac
  [ -n "$C" ] && [ -d "$C" ] || { echo "error: no cluster (kubeconfig '${KUBECONFIG:-}')" >&2; exit 1; }
  case $cmd in
  helm|helm4)
    case $1 in
      install)
        rel=$2; ns=$(ns_of "$rel")
        [ -f "$D/install-fail-$rel" ] && { echo "Error: INSTALLATION FAILED: fake failure for $rel"; exit 1; }
        if [ -f "$C/ns/$ns" ] && [ ! -f "$D/bug7-fixed" ]; then
          [ -f "$D/bug7-other" ] && { echo "Error: INSTALLATION FAILED: context deadline exceeded"; exit 1; }
          echo "Error: INSTALLATION FAILED: Unable to continue with install: Namespace \"$ns\" in namespace \"\" exists and cannot be imported into the current release: invalid ownership metadata"; exit 1
        fi
        touch "$C/ns/$ns" "$C/rel/$rel"; echo "$cmd" > "$C/rel/$rel"
        if [ "$rel" = kubequery ] && [ ! -f "$D/no-crds" ]; then
          touch "$C/crd/compliancerules.compliance.uptycs.io" "$C/crd/rules.security.events.uptycs.io"
          cat "$D/rules" 2>/dev/null > "$C/rules" || echo 19 > "$C/rules"; [ -s "$C/rules" ] || echo 19 > "$C/rules"
        fi
        echo "STATUS: deployed" ;;
      uninstall)
        rel=$2
        [ -f "$D/uninstall-fail" ] && { echo "Error: uninstall: fake failure"; exit 1; }
        rm -f "$C/rel/$rel"; [ -f "$D/ns-stuck" ] || rm -f "$C/ns/$(ns_of "$rel")"
        [ "$rel" = kubequery ] && rm -f "$C/rules"
        [ -f "$D/uninstall-crds" ] && rm -f "$C"/crd/*
        echo "release \"$rel\" uninstalled" ;;
      *) echo "fake $cmd: unknown: $*" >&2; exit 9 ;;
    esac ;;
  kubectl)
    ns=""; [ "$1" = -n ] && { ns=$2; shift 2; }
    case "$1 ${2:-}" in
      "get nodes")
        st=Ready; [ -f "$D/node-notready" ] && st=NotReady
        v=$(cat "$D/node-version" 2>/dev/null || cat "$C/version")
        echo "$(basename "$C")-control-plane   $st   control-plane   1m   $v" ;;
      "get pods")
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
      "describe pods") printf 'Name: x\nEvents:\n  Warning  BackOff  fake back-off restarting failed container\n' ;;
      "get crd") [ -f "$C/crd/$3" ] || { echo "Error from server (NotFound): customresourcedefinitions \"$3\" not found" >&2; exit 1; } ;;
      "get compliancerules") for i in $(seq 1 "$(cat "$C/rules" 2>/dev/null || echo 0)"); do echo "rule-$i 1m"; done ;;
      "get namespace")
        if [ -n "${3:-}" ] && [ "$3" != --no-headers ]; then [ -f "$C/ns/$3" ] || exit 1; echo "$3 Active 1m"
        else ls "$C/ns"; fi ;;
      "create namespace") touch "$C/ns/$3"; echo "namespace/$3 created" ;;
      "delete namespace") rm -f "$C/ns/$3" ;;
      "logs "*) exit 0 ;;
      *) echo "fake kubectl: unknown: $*" >&2; exit 9 ;;
    esac ;;
  *) echo "fake tool: unknown command $cmd" >&2; exit 9 ;;
  esac ;;
esac
