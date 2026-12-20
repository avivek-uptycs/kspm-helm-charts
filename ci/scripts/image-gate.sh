#!/usr/bin/env bash
# =============================================================================
# image-gate.sh – C1b: may the images of a rendered chart run on a real cluster?
#
# Before Fresh install (kind on the agent) and the QA upgrade (the shared QA cluster) put the chart under test on a
# cluster, every image it renders must be in ci/cluster/image-allowlist.yaml – or, for the upgrade, already run in that
# release (--running: the release's current manifest, `helm get manifest`). Anything else is REFUSED: the step does not
# run, the report says INCOMPLETE with the image named (never PASS). Adding an image is a reviewed change of the list.
#
# Images = every `image:` field anywhere in the manifest (containers, initContainers, ephemeralContainers, Jobs,
# CronJobs, Helm hooks). Docker Hub names are normalised: nginx -> docker.io/library/nginx, uptycs/x ->
# docker.io/uptycs/x, index.docker.io/ and registry-1.docker.io/ -> docker.io/, docker.io/nginx -> docker.io/library/nginx.
# Fail closed: an `image:` that is not a plain image reference (map, list, number, empty, spaces, "..") is REFUSED;
# a manifest that cannot be read and a broken allow-list are errors (exit 2) – never "no image".
# Allow-list (key `allowed`, a non-empty list of strings), entries in normalised form, each either
#   ending in "/"   a prefix: every image below it        (docker.io/uptycs/)
#   a full image    with a tag or digest: exact match only (docker.io/library/nginx:1.27)
# "docker.io/uptycs" (no "/") is not a valid entry: it would also allow docker.io/uptycs-evil/...
# Not covered: image names inside env vars, args or ConfigMaps (not an `image:` field).
#
# Usage: image-gate.sh check <manifest file> [--running <manifest file>] [--helm-output]
#        image-gate.sh images <manifest file> [--helm-output]       the normalised images, one per line
#   --helm-output   the manifest file is the output of `helm install|upgrade --dry-run`: only the YAML of its HOOKS:
#                   and MANIFEST: sections is read (the header and NOTES: are not YAML)
# Env: IMAGE_ALLOWLIST (default: ci/cluster/image-allowlist.yaml next to this script)
# Output (check): one line per image – allowed / running / REFUSED – then "IMAGES: ALLOWED (<n> image(s))" or
#   "IMAGES: REFUSED: <image> (<why>); ..."
# Exit: 0 every image allowed · 3 refused · 2 usage, unreadable manifest or allow-list
# Needs: bash, yq (v4), jq – the CI tool image.
# =============================================================================
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ALLOW=${IMAGE_ALLOWLIST:-$HERE/../cluster/image-allowlist.yaml}
die()   { echo "ERROR: $*" >&2; exit 2; }
usage() { sed -n '/^# Usage/,/^# Needs/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[ $# -ge 2 ] || usage
CMD=$1; MF=$2; shift 2
RUNNING=""; HO=0
while [ $# -gt 0 ]; do
  case $1 in
    --running) [ $# -ge 2 ] && [ -n "$2" ] || usage; RUNNING=$2; shift 2 ;;
    --helm-output) HO=1; shift ;;
    *) usage ;;
  esac
done
case $CMD in check) ;; images) [ -z "$RUNNING" ] || usage ;; *) usage ;; esac
for t in yq jq; do command -v $t >/dev/null || die "$t not found – run inside the CI tool image"; done
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

REF_RX='^[A-Za-z0-9][A-Za-z0-9._/:@_-]*$'
valid_ref() { [[ "$1" =~ $REF_RX ]] && [[ "$1" != *..* ]] && [[ "$1" != *//* ]] && [[ "$1" != *: ]] && [[ "$1" != */ ]]; }
norm() {   # norm <image>: Docker Hub names in full
  local i=$1 f
  case $i in index.docker.io/*) i=docker.io/${i#index.docker.io/} ;; registry-1.docker.io/*) i=docker.io/${i#registry-1.docker.io/} ;; esac
  case $i in */*) f=${i%%/*} ;; *) echo "docker.io/library/$i"; return ;; esac
  [[ "$f" == *.* || "$f" == *:* || "$f" == localhost ]] || i=docker.io/$i
  case $i in docker.io/*/*) ;; docker.io/*) i=docker.io/library/${i#docker.io/} ;; esac
  echo "$i"
}
# raw <file> <helm-output 0|1>: every image: value, one per line – a string as it is, anything else "!BAD <json>"
raw() {
  local y=$T/y.yaml out
  if [ "$2" = 1 ]; then
    grep -qE '^(HOOKS|MANIFEST):[[:space:]]*$' "$1" || { echo "not helm --dry-run output (no HOOKS:/MANIFEST: section)"; return 1; }
    awk '/^(HOOKS|MANIFEST):[[:space:]]*$/ { on = 1; next } /^NOTES:[[:space:]]*$/ { on = 0 } on' "$1" > "$y"
  else cp "$1" "$y" || return 1; fi
  out=$(yq ea -o=json -I=0 '.. | select(tag == "!!map" and has("image")) | .image' "$y" 2>&1) || { head -3 <<<"$out"; return 1; }
  # one value per line: an empty string or one with a line break would vanish or split – both are "!BAD" too
  [ -z "$out" ] || jq -r 'if type == "string" and . != "" and (test("[\\n\\r]") | not) then . else "!BAD " + tojson end' <<<"$out" 2>&1
}

[ -r "$MF" ] || die "manifest $MF not found or not readable"
[ -n "$(grep -vE '^[[:space:]]*(#.*)?$|^---[[:space:]]*$' "$MF" | head -1)" ] || die "manifest $MF is empty – nothing to check (fail closed)"
RAW=$(raw "$MF" "$HO") || die "manifest $MF cannot be read: $(printf '%s' "$RAW" | head -1)"
IMGS=(); BAD=()
while IFS= read -r i; do
  [ -n "$i" ] || continue
  if [[ "$i" == '!BAD '* ]]; then BAD+=("${i#!BAD } (not a plain image reference)")
  elif ! valid_ref "$i"; then BAD+=("'$i' (not a valid image reference)")
  else IMGS+=("$(norm "$i")"); fi
done <<<"$RAW"
mapfile -t IMGS < <(printf '%s\n' "${IMGS[@]+"${IMGS[@]}"}" | sed '/^$/d' | sort -u)

if [ "$CMD" = images ]; then
  printf '%s\n' "${IMGS[@]+"${IMGS[@]}"}"; for b in "${BAD[@]+"${BAD[@]}"}"; do echo "INVALID $b"; done; exit 0
fi

# ------------------------------------------------------------------ allow-list ---
[ -r "$ALLOW" ] || die "allow-list $ALLOW not found"
ENTS=$(yq -o=json -I=0 '.allowed' "$ALLOW" 2>&1) || die "allow-list $ALLOW is not valid YAML: $(head -1 <<<"$ENTS")"
jq -e 'type == "array" and length > 0 and all(.[]; type == "string")' <<<"$ENTS" >/dev/null 2>&1 \
  || die "allow-list $ALLOW: 'allowed' must be a non-empty list of strings"
mapfile -t AL < <(jq -r '.[]' <<<"$ENTS")
for e in "${AL[@]}"; do
  base=${e%/}
  valid_ref "$base" || die "allow-list entry '$e' is not an image or prefix"
  if [[ "$e" == */ ]]; then
    [[ "$base" != */* && ( "$base" == *.* || "$base" == *:* || "$base" == localhost ) ]] \
      && die "allow-list entry '$e' is a whole registry – name at least one folder (e.g. $e<org>/)"
    n=$(norm "${e}x"); [ "${n%x}" = "$e" ] || die "allow-list entry '$e' is not in normalised form – write ${n%x}"
  else
    last=${e##*/}; [[ "$last" == *:* || "$last" == *@* ]] \
      || die "allow-list entry '$e' is neither a prefix (ending in /) nor a full image with a tag or digest"
    [ "$(norm "$e")" = "$e" ] || die "allow-list entry '$e' is not in normalised form – write $(norm "$e")"
  fi
done
allowed_by() { local e; for e in "${AL[@]}"; do
  if [[ "$e" == */ ]]; then [[ "$1" == "$e"* ]] && { echo "$e"; return 0; }; else [ "$1" = "$e" ] && { echo "$e"; return 0; }; fi
done; return 1; }

# ------------------------------------------------------------- running images ---
declare -A RUN=()
if [ -n "$RUNNING" ]; then
  if [ ! -r "$RUNNING" ]; then echo "  WARNING  running images unknown ($RUNNING not readable) – only the allow-list counts"
  elif ! RR=$(raw "$RUNNING" 0); then echo "  WARNING  running images unknown ($RUNNING cannot be read) – only the allow-list counts"
  else
    while IFS= read -r i; do [ -n "$i" ] && [[ "$i" != '!BAD '* ]] && valid_ref "$i" && RUN[$(norm "$i")]=1; done <<<"$RR"
  fi
fi

# ------------------------------------------------------------------- verdict ---
REF=()
for i in "${IMGS[@]+"${IMGS[@]}"}"; do
  if e=$(allowed_by "$i"); then printf '  allowed  %s  (allow-list %s)\n' "$i" "$e"
  elif [ -n "${RUN[$i]:-}" ]; then printf '  running  %s  (already runs in this release)\n' "$i"
  else printf '  REFUSED  %s  (not in ci/cluster/image-allowlist.yaml)\n' "$i"; REF+=("$i (not in ci/cluster/image-allowlist.yaml)"); fi
done
for b in "${BAD[@]+"${BAD[@]}"}"; do printf '  REFUSED  %s\n' "$b"; REF+=("$b"); done
if [ "${#REF[@]}" -gt 0 ]; then
  echo "IMAGES: REFUSED: $(printf '%s; ' "${REF[@]}" | sed 's/; $//')"; exit 3
fi
echo "IMAGES: ALLOWED (${#IMGS[@]} image(s))"; exit 0
