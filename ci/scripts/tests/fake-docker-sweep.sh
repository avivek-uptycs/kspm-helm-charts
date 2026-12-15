#!/usr/bin/env bash
# Fake "docker" for sweep-kind_test.sh. State: $STUB/containers, one line per container:
#   <id> <name> <kind cluster label or -> <Created as Docker prints it>
# Switches (files in $STUB): docker-down (info fails), ps-fails, rm-fails, inspect-fails-<id>.
# Every call is appended to $STUB/calls.log.
set -uo pipefail
S=${STUB:?}
echo "docker $*" >> "$S/calls.log"
touch "$S/containers"
case ${1:-} in
  info) [ ! -e "$S/docker-down" ] ;;
  ps)
    [ ! -e "$S/ps-fails" ] || exit 1
    # only what sweep-kind.sh asks: ps -a --filter label=io.x-k8s.kind.cluster --format "{{.ID}} {{.Names}} {{.Label ...}}"
    [ "$*" = 'ps -a --filter label=io.x-k8s.kind.cluster --format {{.ID}} {{.Names}} {{.Label "io.x-k8s.kind.cluster"}}' ] \
      || { echo "fake docker: unexpected ps call: $*" >&2; exit 99; }
    awk '$3 != "-" { print $1, $2, $3 }' "$S/containers" ;;
  inspect)
    [ "$2 $3" = "-f {{.Created}}" ] || { echo "fake docker: unexpected inspect call: $*" >&2; exit 99; }
    [ ! -e "$S/inspect-fails-$4" ] || exit 1
    awk -v id="$4" '$1 == id { print $4; f = 1 } END { exit !f }' "$S/containers" ;;
  rm)
    [ ! -e "$S/rm-fails" ] || exit 1
    shift; ids=()
    for a in "$@"; do case $a in -*) ;; *) ids+=("$a") ;; esac; done
    for id in "${ids[@]}"; do awk -v id="$id" '$1 != id' "$S/containers" > "$S/c.tmp" && mv "$S/c.tmp" "$S/containers"; done ;;
  *) echo "fake docker: unexpected call: $*" >&2; exit 99 ;;
esac
