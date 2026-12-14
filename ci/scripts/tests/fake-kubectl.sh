#!/usr/bin/env bash
# =============================================================================
# fake-kubectl.sh – a tiny stand-in for kubectl + the Kubernetes API, for the cluster-lock tests (no cluster needed).
# Stores Lease objects as JSON files in $FAKE_KUBE_DIR and behaves like the real API in what the lock relies on
# (each rule was checked on the QA cluster on 2026-12-11, same error texts):
#   create  existing object                     -> "Error from server (AlreadyExists)"  exit 1
#   get     missing object                      -> "Error from server (NotFound)"       exit 1
#   replace resourceVersion differs from stored -> "Error from server (Conflict) ... the object has been modified"
#   every successful create/replace gives the object a new resourceVersion
# Stricter than the real API on purpose, to catch lock-script bugs:
#   replace WITHOUT resourceVersion -> refused (the lock must never overwrite blindly)
#   spec.acquireTime / spec.renewTime not in MicroTime format (2026-12-11T10:00:00.000000Z) -> refused (real API does too)
# Fault injection:  FAKE_KUBE_DOWN=1 -> every call fails like an unreachable API server.
#                   file $FAKE_KUBE_DIR/fail-next-<verb> holding N -> the next N calls of that verb fail like that.
#                   file $FAKE_KUBE_DIR/bump-next-replace holding N -> before each of the next N replaces another writer
#                   changes the object (new resourceVersion), so that replace gets Conflict – like a heartbeat in between.
# Every call is appended to $FAKE_KUBE_DIR/calls.log ("<verb> <name>"), so tests can check e.g. that nothing is deleted.
# Supported: kubectl -n <ns> get lease <name> -o json | create -f - | replace -f - | delete lease <name>
# =============================================================================
set -uo pipefail
D=${FAKE_KUBE_DIR:?FAKE_KUBE_DIR not set}
mkdir -p "$D"
ns=""; args=()
while [ $# -gt 0 ]; do
  case $1 in -n) ns=$2; shift 2 ;; *) args+=("$1"); shift ;; esac
done
set -- "${args[@]}"
verb=${1:-}
down() { echo "Unable to connect to the server: dial tcp 192.168.144.170:6443: i/o timeout" >&2; exit 1; }

exec 9>"$D/.flock"; flock 9      # one API call at a time, like the API server's atomic writes
input=""; [ "$verb" = create ] || [ "$verb" = replace ] && input=$(cat)

[ "${FAKE_KUBE_DOWN:-0}" = 1 ] && { echo "$verb (down)" >> "$D/calls.log"; down; }
if [ -f "$D/fail-next-$verb" ]; then
  n=$(cat "$D/fail-next-$verb")
  if [ "$n" -gt 0 ]; then echo $((n - 1)) > "$D/fail-next-$verb"; echo "$verb (injected failure)" >> "$D/calls.log"; down; fi
fi

file_of() { echo "$D/lease_${ns}_$1.json"; }
next_rv() { local rv; rv=$(cat "$D/.rv" 2>/dev/null || echo 100); rv=$((rv + 1)); echo "$rv" > "$D/.rv"; echo "$rv"; }
check_times() {
  local t
  for t in $(jq -r '.spec.acquireTime // empty, .spec.renewTime // empty' <<<"$1"); do
    [[ "$t" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}Z$ ]] \
      || { echo "The Lease \"x\" is invalid: spec.renewTime: Invalid value: \"$t\": not a MicroTime" >&2; exit 1; }
  done
}

case $verb in
  get)
    name=$3; echo "get $name" >> "$D/calls.log"; f=$(file_of "$name")
    [ -f "$f" ] || { echo "Error from server (NotFound): leases.coordination.k8s.io \"$name\" not found" >&2; exit 1; }
    cat "$f" ;;
  create)
    name=$(jq -r .metadata.name <<<"$input"); echo "create $name" >> "$D/calls.log"; f=$(file_of "$name")
    [ "$(jq -r .kind <<<"$input")" = Lease ] || { echo "fake: only Lease supported" >&2; exit 1; }
    [ ! -f "$f" ] || { echo "Error from server (AlreadyExists): error when creating \"STDIN\": leases.coordination.k8s.io \"$name\" already exists" >&2; exit 1; }
    check_times "$input"
    jq --arg rv "$(next_rv)" '.metadata.resourceVersion = $rv' <<<"$input" > "$f.tmp" && mv "$f.tmp" "$f"
    echo "lease.coordination.k8s.io/$name created" ;;
  replace)
    name=$(jq -r .metadata.name <<<"$input"); echo "replace $name" >> "$D/calls.log"; f=$(file_of "$name")
    [ -f "$f" ] || { echo "Error from server (NotFound): error when replacing \"STDIN\": leases.coordination.k8s.io \"$name\" not found" >&2; exit 1; }
    if [ -f "$D/bump-next-replace" ] && [ "$(cat "$D/bump-next-replace")" -gt 0 ]; then
      # simulate another writer (e.g. a heartbeat renew) between the caller's read and this write
      echo $(( $(cat "$D/bump-next-replace") - 1 )) > "$D/bump-next-replace"
      jq --arg rv "$(next_rv)" '.metadata.resourceVersion = $rv' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    fi
    want=$(jq -r '.metadata.resourceVersion // ""' <<<"$input")
    [ -n "$want" ] || { echo "fake: replace WITHOUT resourceVersion refused (would overwrite blindly)" >&2; exit 1; }
    [ "$want" = "$(jq -r .metadata.resourceVersion "$f")" ] || { echo "Error from server (Conflict): error when replacing \"STDIN\": Operation cannot be fulfilled on leases.coordination.k8s.io \"$name\": the object has been modified; please apply your changes to the latest version and try again" >&2; exit 1; }
    check_times "$input"
    jq --arg rv "$(next_rv)" '.metadata.resourceVersion = $rv' <<<"$input" > "$f.tmp" && mv "$f.tmp" "$f"
    echo "lease.coordination.k8s.io/$name replaced" ;;
  delete)
    name=$3; echo "delete $name" >> "$D/calls.log"; f=$(file_of "$name")
    [ -f "$f" ] || { echo "Error from server (NotFound): leases.coordination.k8s.io \"$name\" not found" >&2; exit 1; }
    rm -f "$f"; echo "lease.coordination.k8s.io \"$name\" deleted" ;;
  *) echo "fake-kubectl: unsupported: $*" >&2; exit 1 ;;
esac
