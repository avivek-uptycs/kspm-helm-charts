#!/usr/bin/env bash
# =============================================================================
# Proves the image-gate tests can FAIL: breaks ci/scripts/image-gate.sh on purpose, one rule at a time (in a copy –
# the real script is never touched), and runs the tests that must notice it. Every break must be CAUGHT.
#
# Run (from the repo root, ~3 min):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/image-gate_breaks.sh          # add a part of a break description to run only those
# =============================================================================
set -uo pipefail
SCRIPT=ci/scripts/image-gate.sh; TESTS=ci/scripts/tests/image-gate_test.sh
[ -f "$SCRIPT" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
ONLY=${1:-}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
# the copy sits in <tmp>/scripts/ so that its default allow-list <tmp>/cluster/image-allowlist.yaml is the real one
mkdir -p "$TMP/scripts" "$TMP/cluster"; cp ci/cluster/image-allowlist.yaml "$TMP/cluster/"
CAUGHT=0; MISSED=0; MISSED_LIST=()
# brk <what it breaks> <tests to run (name part)> <exact old text> <new text>   (old text: exactly once in the script)
brk() {
  local what=$1 filter=$2 old=$3 new=$4 src rest n=0 copy="$TMP/scripts/image-gate.sh"
  [ -n "$ONLY" ] && [[ "$what" != *"$ONLY"* ]] && return
  src=$(<"$SCRIPT"); rest=$src
  while [[ "$rest" == *"$old"* ]]; do n=$((n + 1)); rest=${rest#*"$old"}; done
  if [ "$n" != 1 ]; then echo "ERROR   break text found $n times (must be exactly 1): $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (text found $n times)"); return; fi
  shopt -u patsub_replacement 2>/dev/null
  printf '%s\n' "${src/"$old"/"$new"}" > "$copy"; chmod +x "$copy"
  RUN_SCRIPT="$copy" timeout 300 "$TESTS" "$filter" > "$TMP/out" 2>&1; local rc=$?
  if ! grep -qE '^(PASS|FAIL)  ' "$TMP/out"; then echo "ERROR   no test matches '$filter': $what"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what (no test ran)"); return; fi
  if [ "$rc" = 0 ]; then echo "MISSED  $what   (tests '$filter' all passed)"; MISSED=$((MISSED + 1)); MISSED_LIST+=("$what")
  else echo "CAUGHT  $what   by: $(grep '^FAIL' "$TMP/out" | head -2 | sed 's/^FAIL  //' | cut -c1-90 | paste -sd '|' -)"; CAUGHT=$((CAUGHT + 1)); fi
}

# ---- control: the unbroken copy passes (else every "CAUGHT" below means nothing)
cp "$SCRIPT" "$TMP/scripts/image-gate.sh"
RUN_SCRIPT="$TMP/scripts/image-gate.sh" "$TESTS" > "$TMP/out" 2>&1 || { echo "ERROR: the unbroken copy fails its tests – fix that first"; tail -20 "$TMP/out"; exit 2; }

# ---- normalisation
brk "bare name not made docker.io/library/" "bare 'nginx'" '*) echo "docker.io/library/$i"; return ;;' '*) echo "$i"; return ;;'
brk "index.docker.io not normalised" "registry-1.docker.io/ forms" 'index.docker.io/*) i=docker.io/${i#index.docker.io/} ;;' 'index.docker.io/*) ;;'
brk "org/name not given docker.io/" "registry-1.docker.io/ forms" '[[ "$f" == *.* || "$f" == *:* || "$f" == localhost ]] || i=docker.io/$i' 'true'
brk "docker.io/nginx not made docker.io/library/nginx" "docker.io/nginx:1" 'docker.io/*) i=docker.io/library/${i#docker.io/} ;;' 'docker.io/*) ;;'
# ---- matching
brk "prefix match not anchored (look-alike org passes)" "look-alike" '[[ "$1" == "$e"* ]] && { echo "$e"; return 0; }' '[[ "$1" == *"${e%/}"* ]] && { echo "$e"; return 0; }'
brk "exact entry matches any tag" "exact allow-list entry" '[ "$1" = "$e" ] && { echo "$e"; return 0; }' '[[ "$1" == "${e%:*}"* ]] && { echo "$e"; return 0; }'
brk "running images ignored" "--running" 'elif [ -n "${RUN[$i]:-}" ]; then' 'elif false; then'
brk "refusal exits 0" "bare 'nginx'" "echo \"IMAGES: REFUSED: \$(printf '%s; ' \"\${REF[@]}\" | sed 's/; \$//')\"; exit 3" "echo \"IMAGES: REFUSED: \$(printf '%s; ' \"\${REF[@]}\" | sed 's/; \$//')\"; exit 0"
# ---- fail closed
brk "non-string image passes as text" "map / list" '"!BAD " + tojson end' 'tostring end'
brk "empty image dropped" "map / list" 'if type == "string" and . != "" and' 'if type == "string" and'
brk "image with a line break split into two" "map / list" ' and (test("[\\n\\r]") | not) then' ' then'
brk "'..' in an image accepted" "map / list" '[[ "$1" != *..* ]] && ' ''
brk "invalid image not refused" "map / list" 'for b in "${BAD[@]+"${BAD[@]}"}"; do printf '"'"'  REFUSED  %s\n'"'"' "$b"; REF+=("$b"); done' ':'
brk "only top-level containers read" "CronJob" "'.. | select(tag == \"!!map\" and has(\"image\")) | .image'" "'.spec.template.spec.containers[] | .image'"
# ---- helm output
brk "NOTES: read as YAML" "--helm-output" '/^NOTES:[[:space:]]*$/ { on = 0 }' ''
brk "HOOKS: section not read" "--helm-output" "awk '/^(HOOKS|MANIFEST):[[:space:]]*\$/ { on = 1; next }" "awk '/^HOOKS:/ { next } /^MANIFEST:[[:space:]]*\$/ { on = 1; next }"
# ---- errors
brk "empty manifest accepted" "manifest missing / empty" '|| die "manifest $MF is empty – nothing to check (fail closed)"' '|| true'
brk "unreadable manifest accepted" "manifest missing / empty" '|| die "manifest $MF cannot be read: $(printf '"'"'%s'"'"' "$RAW" | head -1)"' '|| true'
brk "missing allow-list = allow all" "broken allow-list" '[ -r "$ALLOW" ] || die "allow-list $ALLOW not found"' '[ -r "$ALLOW" ] || exit 0'
brk "whole registry accepted as entry" "broken allow-list" '&& die "allow-list entry '"'"'$e'"'"' is a whole registry' '&& true "'
brk "entry without / or tag accepted" "broken allow-list" '|| die "allow-list entry '"'"'$e'"'"' is neither a prefix' '|| true "'
brk "not-normalised prefix accepted" "broken allow-list" "[ \"\${n%x}\" = \"\$e\" ] || die" "[ \"\${n%x}\" = \"\$e\" ] || true"
brk "usage: unknown flag ignored" "usage" '    *) usage ;;
  esac
done' '    *) shift ;;
  esac
done'

echo
echo "Image gate breaks: $CAUGHT caught, $MISSED missed, $((CAUGHT + MISSED)) total"
[ "$MISSED" = 0 ] || { printf '  missed: %s\n' "${MISSED_LIST[@]}"; exit 1; }
