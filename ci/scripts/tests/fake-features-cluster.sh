#!/usr/bin/env bash
# =============================================================================
# Stand-in for ci/scripts/cluster-features.sh tests: kind, docker (incl. the kind nodes) and the tool image's helm4 and
# kubectl. Keeps just enough state to behave like the real clusters of 2026-12-24; real helm renders the charts for the
# image check, real openssl is not needed (docker exec ... openssl answers from switches).
#   fake-features-cluster.sh kind|docker <args>  ·  fake-features-cluster.sh tool <cmd...>
# State in $STUB: calls.log, c/<cluster>/ (nodes, taint, <ns>/{chart,ca,sec: what the Secret holds; ca.use,sec.use: what the
#   running agent has; gen: pod generation; restarts; wait: pods wait for the CA secret; tol; probe; protect}).
# Switches (files in $STUB, absent = the charts as they are today): see "sw" below; each breaks one thing.
# =============================================================================
set -uo pipefail
ME=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
who=$1; shift
echo "$who $*" >> "$STUB/calls.log"
sw() { [ -f "$STUB/$1" ]; }
KQNS=acme-kq; OSNS=acme-osq
start() { cp "$1/ca" "$1/ca.use" 2>/dev/null; cp "$1/sec" "$1/sec.use" 2>/dev/null; echo $(($(cat "$1/gen" 2>/dev/null || echo 0) + 1)) > "$1/gen"; echo 0 > "$1/restarts"; }

case $who in
docker)
  case ${1:-} in
    info) sw docker-down && exit 1; exit 0 ;;
    image) sw no-image && exit 1; exit 0 ;;
    pull) sw no-image && exit 1; exit 0 ;;
    save) exit 0 ;;
    restart) n=${*: -1}; D="$STUB/c/${n%-*}"; sw node-restart-fails && exit 1; sw node-stays-down && exit 0
      echo 1 > "$D/$OSNS/restarts"; sw kq-lost-after-restart && : > "$D/$KQNS/down"; exit 0 ;;
    exec) shift; [ "$1" != -i ] || shift; n=$1; shift; D="$STUB/c/${n%-control-plane}"; D=${D%-worker}; O="$D/$OSNS"
      case "$*" in
        *"images import"*) cat >/dev/null; exit 0 ;;
        *"crictl inspecti"*) sw no-image-on-node && exit 1; exit 0 ;;
        *"stat -fc"*) if sw cgroup-v1; then echo tmpfs; else echo cgroup2fs; fi ;;
        *etc/ca.crt) cat "$O/ca.use" 2>/dev/null ;;
        *etc/uptycs.secret) cat "$O/sec.use" 2>/dev/null ;;
        *etc/uptycs_tags) if sw no-tags; then :; else echo "env=prod"; fi ;;
        *pgrep*) sw osqueryd-dead && exit 1; echo 77 ;;
        *openssl*) sw openssl-missing && { echo "sh: openssl: not found"; exit 127; }
          # which revision is asked: cert-after = only after the upgrade
          if sw cert-bad || { sw cert-bad-after && [ -f "$D/upgraded" ]; }; then echo "not trusted for x: error 20"; fi
          echo "done" ;;
      esac; exit 0 ;;
  esac; exit 0 ;;
kind)
  case ${1:-} in
    version) echo "kind v0.27.0 (fake)" ;;
    create) name="" kc="" cfg=""; shift
      while [ $# -gt 0 ]; do case $1 in --name) name=$2; shift ;; --kubeconfig) kc=$2; shift ;; --config) cfg=$2; shift ;; esac; shift; done
      sw kind-create-fail && { echo "ERROR: failed to create cluster: fake"; exit 1; }
      sw "kind-create-fail-${name##*-}" && { echo "ERROR: failed to create cluster: fake"; exit 1; }
      sw kind-hangs && sleep 60
      mkdir -p "$STUB/c/$name"; echo "$name-control-plane" > "$STUB/c/$name/nodes"; ! grep -q 'role: worker' "$cfg" || echo "$name-worker" >> "$STUB/c/$name/nodes"
      n=$(ls "$STUB/c" | wc -l); echo "clusters at once: $n" >> "$STUB/calls.log"
      printf 'cluster: %s\n' "$name" > "$kc" ;;
    get) cat "$STUB/c/$4/nodes" 2>/dev/null ;;   # get nodes --name <cluster>
    delete) name=""; while [ $# -gt 0 ]; do case $1 in --name) name=$2; shift ;; esac; shift; done
      [ -n "$name" ] || { echo "DANGER empty-name-delete" >> "$STUB/calls.log"; exit 1; }
      rm -rf "${STUB:?}/c/$name" ;;
  esac; exit 0 ;;
tool)
  mkdir -p "$STUB/bin"
  for b in helm4 kubectl; do printf '#!/usr/bin/env bash\nexec "%s" %s "$@"\n' "$ME" "$b" > "$STUB/bin/$b.$$"; chmod +x "$STUB/bin/$b.$$"; mv "$STUB/bin/$b.$$" "$STUB/bin/$b"; done
  PATH="$STUB/bin:$PATH" exec "$@" ;;
esac

case "$who ${1:-}" in
  "helm4 version") echo v4.0.0+fake; exit 0 ;;
  "helm4 template") shift; exec helm template "$@" ;;
  "kubectl version") echo "Client Version: v1.30.0 (fake)"; exit 0 ;;
esac
CL=$(sed -n 's/^cluster: //p' "${KUBECONFIG:-/dev/null}" 2>/dev/null); D="$STUB/c/$CL"; [ -n "$CL" ] && [ -d "$D" ] || { echo "no such cluster" >&2; exit 1; }
A="$*"; ns=""; prev=""; for x in "$@"; do [ "$prev" != -n ] || ns=$x; prev=$x; done; R="$D/$ns"

if [ "$who" = helm4 ]; then
  rel=$2; chart=${3:-}
  case $1 in
    install|upgrade)
      if [[ "$A" == *--dry-run=server* ]]; then
        if sw same-ns-ok; then exit 0; elif sw same-ns-other; then echo "Error: INSTALLATION FAILED: something else"; exit 1; fi
        echo "Error: INSTALLATION FAILED: unable to continue with install: Secret \"nginx-secret\" in namespace \"$ns\" exists and cannot be imported into the current release"; exit 1
      fi
      sw "$1-fail-$rel" && { echo "Error: ${1^^} FAILED: fake reason"; exit 1; }
      mkdir -p "$R"; echo "$chart" > "$R/chart"; prev=""
      [ "$1" != install ] || { printf __UPTYCS_ENROLL_SECRET__ > "$R/sec"; }
      for x in "$@"; do
        case $x in
          secrets.nginx_secret=*) cp "${x#*=}" "$R/ca" ;;
          secrets.enroll_secret=*) printf '%s' "${x#*=}" > "$R/sec" ;;
          */options-*.yaml) : > "$R/wait"; : > "$R/tol"; : > "$R/opts" ;;
          */protect-osq.yaml) : > "$R/protect" ;;
          *livenessProbe.exec.command*) sw probe-ignored || echo 1 > "$R/probe" ;;
        esac
      done
      if [ "$1" = install ]; then [ -f "$R/wait" ] || start "$R"; [ -f "$R/gen" ] || echo 1 > "$R/gen"; [ -f "$R/restarts" ] || echo 0 > "$R/restarts"
        ! sw default-ns-made || : > "$D/default-ns"
      else : > "$D/upgraded"
        # kubelet updates kubequery's mounted files; osquery keeps its copies; no restart – the charts today
        if [ "$ns" = $KQNS ] && ! sw kq-files-stay; then cp "$R/ca" "$R/ca.use"; cp "$R/sec" "$R/sec.use"; fi
        if [ "$ns" = $OSNS ] && sw osq-follows; then start "$R"; fi
        if [ "$ns" = $KQNS ] && sw kq-restarts; then start "$R"; fi
        [ ! -f "$R/probe" ] || echo 2 > "$R/restarts"
      fi
      echo "STATUS: deployed" ;;
    uninstall) sw uninstall-fail && { echo "Error: uninstall failed"; exit 1; }
      ! sw uninstall-takes-secret || rm -f "$R/own"; rm -f "$R/chart"; echo "release \"$rel\" uninstalled" ;;
  esac; exit 0
fi

# ------------------------------------------------------------- kubectl ---
podline() {   # podline <ns dir> <node> <index> <containers ready> <restarts>
  local ph=Running rd=true, why="" rs; rs=$(cat "$1/restarts" 2>/dev/null || echo 0),
  [ ! -f "$1/protect" ] || { rd=true,true,; rs=0,$rs; }
  if [ -f "$1/wait" ] && ! sw runs-without-ca; then ph=Pending rd=false, why=ContainerCreating; fi
  [ ! -f "$1/down" ] || { rd=false,; why=CrashLoopBackOff; }
  if [ "$(basename "$1")" = $KQNS ] && grep -q "not a certificate" "$1/ca.use" 2>/dev/null && ! sw bad-ca-runs; then rd=false, rs=2, why=CrashLoopBackOff; fi
  ! sw "notready-$(basename "$1")" || rd=false,
  echo "p-$(cat "$1/gen")-$3|$ph||$rd|$rs|$2|uid-$(cat "$1/gen")-$3|$why"
}
case "$A" in
  "get nodes"*) while read -r n; do echo "$n Ready role 1m v1.30.10"; done < "$D/nodes" ;;
  *"get pods"*".metadata.uid"*)
    [ -f "$R/chart" ] || exit 0
    i=0; while read -r n; do
      if [ "$ns" = $KQNS ]; then case $n in *-worker) ;; *) [ "$(wc -l < "$D/nodes")" = 1 ] || continue ;; esac; sw kq-wrong-node && n=${n%-worker}-control-plane
      else case $n in *-worker) [ ! -f "$D/taint" ] || [ -f "$R/tol" ] || sw taint-ignored || continue ;; esac; [[ $n != *-worker ]] || ! sw no-osq-on-worker || continue; fi
      i=$((i + 1)); podline "$R" "$n" "$i"
    done < "$D/nodes" ;;
  *"get pods"*spec.priority*) if sw no-priority; then echo "0||true|"; elif [ "$ns" = $KQNS ]; then echo "100000|acme-registry|true|"; else echo "100000|acme-registry|true|false"; fi ;;
  *"get pods"*containerStatuses*name*) for i in 1 2; do if sw no-sidecar; then echo "uptycs-osquery=true:0 "; elif sw sidecar-crashes; then echo "osquery-protect-inspector=false:4 uptycs-osquery=true:0 "; else echo "osquery-protect-inspector=true:0 uptycs-osquery=true:0 "; fi; done ;;
  "get namespace "*) [ ! -f "$D/default-ns" ] || echo "namespace/$3" ;;
  "get secret webhook-server-tls"*) sw no-webhook-secret || echo QQ== ;;
  "get secret nginx-secret"*) [ ! -f "$R/own" ] || echo secret/nginx-secret ;;
  "get validatingwebhookconfiguration"*) sw no-webhook || echo "$(sw webhook-other-ns && echo kubequery || echo $KQNS)|443|QQ==" ;;
  "get endpoints"*) sw webhook-no-endpoint || echo 10.244.0.5 ;;
  "get ds,deploy"*) sw no-objects && exit 0
    echo "ConfigMap/x $(sw no-label && echo "" || echo acme-sec) sec-team"; echo "Secret/webhook-server-tls  " ;;
  "auth can-i"*) if sw no-rights; then echo no; exit 1; else echo yes; fi ;;
  "exec "*nginx/ca.crt*) cat "$R/ca.use" 2>/dev/null ;;
  "exec "*enroll.secret*) cat "$R/sec.use" 2>/dev/null ;;
  "exec "*kubequery.flags*) for f in is_agentless=true compliance_tag=acme-compliance cloud_provider=EKS disable_eks_audit=false eks_log_group=/aws/eks/acme/cluster eks_log_stream=kube-apiserver-audit eks_log_region=us-east-1 tls_hostname=acme.uptycs.invalid; do
      sw flag-missing && [[ $f = compliance_tag* ]] && continue; echo "--$f"; done ;;
  "logs "*)
    sw no-log && exit 0
    if grep -q "not a certificate" "$R/ca.use" 2>/dev/null; then sw bad-ca-silent && { echo "bye"; exit 0; }; echo "panic: Error while creating uptycsClient: empty caCert"; exit 0; fi
    if sw log-clean; then echo "msg=enrolling"; else echo "msg=enrolling request=\"&{$(cat "$R/sec.use")"; fi ;;
  "taint node "*NoSchedule) : > "$D/taint" ;;
  "taint node "*) sw taint-ignored || rm -f "$D/taint" ;;
  "create secret generic nginx-secret"*) for x in "$@"; do case $x in --from-file=ca.crt=*) mkdir -p "$R"; cp "${x#--from-file=ca.crt=}" "$R/ca" ;; esac; done
    ! sw own-ca-ignored || echo other > "$R/ca"
    : > "$R/own"; rm -f "$R/wait"; [ -f "$R/chart" ] && start "$R" ;;
  "delete pod "*) if sw "not-replaced-$ns"; then : > "$R/down"; else start "$R"; fi ;;
  "rollout restart"*) sw restart-keeps-old || start "$R"; rm -f "$R/down" ;;
esac
exit 0
