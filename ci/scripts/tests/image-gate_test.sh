#!/usr/bin/env bash
# =============================================================================
# Tests for ci/scripts/image-gate.sh (C1b – images of the chart under test before Fresh install / QA upgrade).
# Each test writes a small manifest (and, when needed, its own allow-list) and checks the exit code, the line per
# image and the last line. The real charts of this repo are rendered too (they must pass the real allow-list).
#
# Run (from the repo root, inside the CI tool image, ~30 s):
#   docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $PWD:/workspace -w /workspace bparekhuptycs/kspm:helm-ci-tools-1.1 \
#     ci/scripts/tests/image-gate_test.sh            # add a part of a test name to run only those
# RUN_SCRIPT = a copy of image-gate.sh to test instead (image-gate_breaks.sh)
# =============================================================================
set -uo pipefail
REPO=$(pwd)
[ -f "$REPO/ci/scripts/image-gate.sh" ] || { echo "ERROR: run from the repo root" >&2; exit 2; }
SCRIPT=${RUN_SCRIPT:-$REPO/ci/scripts/image-gate.sh}
FILTER=${1:-}
PASS=0; FAILN=0; FAILED=()

fail_if() { ERR+="  - $1"$'\n'; }
# pod <image...>: a Deployment with one container per image (written as given: quote YAML yourself)
pod() { printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: x\nspec:\n  template:\n    spec:\n      containers:\n'
        local i; for i in "$@"; do printf '      - name: c\n        image: %s\n' "$i"; done; }
allow() { printf 'allowed:\n'; local e; for e in "$@"; do printf '  - "%s"\n' "$e"; done; }
gate() { (cd "$REPO" && "$SCRIPT" "$@") > "$W/out" 2>&1; RC=$?; OUT=$(cat "$W/out"); }
rc()     { [ "$RC" = "$1" ] || fail_if "exit code must be $1 ($2), got $RC"; }
has()    { grep -qF -- "$1" <<<"$OUT" || fail_if "output must contain: $1"; }
hasnt()  { ! grep -qF -- "$1" <<<"$OUT" || fail_if "output must NOT contain: $1"; }
last()   { [ "$(tail -1 <<<"$OUT")" = "$1" ] || fail_if "last line must be: $1 – got: $(tail -1 <<<"$OUT")"; }
t() {
  local name=$1 fn=$2
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return
  ERR=""; OUT=""; RC=""; W=$(mktemp -d); unset IMAGE_ALLOWLIST
  "$fn"
  if [ -z "$ERR" ]; then echo "PASS  $name"; PASS=$((PASS + 1)); rm -rf "$W"
  else
    echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/image-gate_test.sh '$name'"
    echo "  Output:"; tail -15 <<<"$OUT" | sed 's/^/    | /'; echo "  work dir kept: $W"
    FAILN=$((FAILN + 1)); FAILED+=("$name")
  fi
}

# ================================================================ positive ===
p_real() {
  local c
  for c in k8sosquery kubequery; do
    helm template x "$REPO/charts/$c" --set secrets.nginx_secret=x --set uptycsProtectDisabled=false \
      --set admissionControllerParameters.disable_image_admission_controller=false \
      --set admissionControllerParameters.disable_gatekeeper_controller=false > "$W/m.yaml" 2>"$W/err" || { fail_if "helm template $c failed: $(head -2 "$W/err")"; continue; }
    gate check "$W/m.yaml"; rc 0 "$c with Protect passes the real allow-list"; has "(allow-list docker.io/uptycs/)" "named"; last "IMAGES: ALLOWED (1 image(s))"
  done
}
t "[pos] real charts (both, Protect + admission controllers on) pass the real allow-list -> exit 0" p_real
p_forms() { pod uptycs/a:1 docker.io/uptycs/b:2 index.docker.io/uptycs/c:3 registry-1.docker.io/uptycs/d:4 > "$W/m.yaml"; gate check "$W/m.yaml"; rc 0 "all Docker Hub forms of uptycs/"
  local i; for i in a:1 b:2 c:3 d:4; do has "allowed  docker.io/uptycs/$i  (allow-list docker.io/uptycs/)"; done; last "IMAGES: ALLOWED (4 image(s))"; }
t "[pos] uptycs/x, docker.io/, index.docker.io/, registry-1.docker.io/ forms -> normalised to docker.io/uptycs/, allowed" p_forms
p_digest() { pod 'uptycs/a@sha256:0123abcd' > "$W/m.yaml"; gate check "$W/m.yaml"; rc 0 "digest"; has "allowed  docker.io/uptycs/a@sha256:0123abcd"; }
t "[pos] image by digest under an allowed prefix -> allowed" p_digest
p_exact() { allow docker.io/uptycs/ docker.io/library/nginx:1.27 > "$W/a.yaml"; export IMAGE_ALLOWLIST=$W/a.yaml
  pod nginx:1.27 > "$W/m.yaml"; gate check "$W/m.yaml"; rc 0 "exact entry"; has "allowed  docker.io/library/nginx:1.27  (allow-list docker.io/library/nginx:1.27)"
  pod nginx:1.28 > "$W/m.yaml"; gate check "$W/m.yaml"; rc 3 "other tag of an exact entry"; has "REFUSED  docker.io/library/nginx:1.28"; }
t "[pos][neg] exact allow-list entry nginx:1.27 -> 1.27 allowed, 1.28 refused" p_exact
p_running() { pod evil.io/x/agent:7 > "$W/run.yaml"; pod uptycs/a:1 evil.io/x/agent:7 > "$W/m.yaml"
  gate check "$W/m.yaml" --running "$W/run.yaml"; rc 0 "already running"; has "running  evil.io/x/agent:7  (already runs in this release)"; last "IMAGES: ALLOWED (2 image(s))"
  pod evil.io/x/agent:8 > "$W/m.yaml"; gate check "$W/m.yaml" --running "$W/run.yaml"; rc 3 "a NEW tag of a running image"; has "REFUSED  evil.io/x/agent:8"; }
t "[pos][neg] --running: an image already in the release is allowed; a new tag of it is refused" p_running
p_where() { cat > "$W/m.yaml" <<'EOF'
apiVersion: batch/v1
kind: CronJob
spec:
  jobTemplate:
    spec:
      template:
        spec:
          initContainers: [{name: i, image: "uptycs/init:1"}]
          containers: [{name: c, image: "uptycs/cron:1"}]
          ephemeralContainers: [{name: e, image: "evil.io/x/debug:1"}]
---
apiVersion: v1
kind: Pod
spec: {containers: [{name: c, image: "uptycs/pod:1"}]}
EOF
  gate check "$W/m.yaml"; rc 3 "ephemeral container image refused"; has "allowed  docker.io/uptycs/init:1"; has "allowed  docker.io/uptycs/cron:1"; has "allowed  docker.io/uptycs/pod:1"; has "REFUSED  evil.io/x/debug:1"; }
t "[pos] images found in CronJob jobTemplate, initContainers, ephemeralContainers and a 2nd document" p_where
p_none() { printf 'apiVersion: v1\nkind: ConfigMap\ndata: {a: b}\n' > "$W/m.yaml"; gate check "$W/m.yaml"; rc 0 "no workload"; last "IMAGES: ALLOWED (0 image(s))"; }
t "[edge] manifest without any image (ConfigMap only) -> exit 0, 0 images" p_none
p_helmout() { { printf 'NAME: kubequery\nLAST DEPLOYED: now\nSTATUS: pending-upgrade\nHOOKS:\n---\n'; pod evil.io/x/hook:1 | sed 's/Deployment/Job/'
    printf 'MANIFEST:\n---\n'; pod uptycs/a:1; printf 'NOTES:\nimage: evil.io/x/notes:1\n  {{ not yaml\n'; } > "$W/m.yaml"
  gate check "$W/m.yaml" --helm-output; rc 3 "hook image refused"; has "REFUSED  evil.io/x/hook:1"; has "allowed  docker.io/uptycs/a:1"; hasnt "notes" "NOTES: is not read"; }
t "[pos] --helm-output: HOOKS: and MANIFEST: read (hook image refused), header and NOTES: ignored" p_helmout
p_images() { pod nginx uptycs/a:1 uptycs/a:1 > "$W/m.yaml"; gate images "$W/m.yaml"; rc 0 "images"
  [ "$OUT" = $'docker.io/library/nginx\ndocker.io/uptycs/a:1' ] || fail_if "images must list normalised, sorted, unique: got $OUT"; }
t "[pos] images: normalised, sorted, unique list" p_images

# ================================================================ negative ===
n_bare() { pod nginx > "$W/m.yaml"; gate check "$W/m.yaml"; rc 3 "bare name"; has "REFUSED  docker.io/library/nginx  (not in ci/cluster/image-allowlist.yaml)"
  last "IMAGES: REFUSED: docker.io/library/nginx (not in ci/cluster/image-allowlist.yaml)"; }
t "[neg] bare 'nginx' -> docker.io/library/nginx, refused (exit 3) and named in the last line" n_bare
n_prefix() { pod docker.io/uptycs-evil/m:1 uptycsx/m:1 > "$W/m.yaml"; gate check "$W/m.yaml"; rc 3 "look-alike org"
  has "REFUSED  docker.io/uptycs-evil/m:1"; has "REFUSED  docker.io/uptycsx/m:1"; }
t "[neg] look-alike orgs docker.io/uptycs-evil/, uptycsx/ do NOT match docker.io/uptycs/" n_prefix
n_hub1() { pod docker.io/nginx:1 > "$W/m.yaml"; gate check "$W/m.yaml"; rc 3 "docker.io/nginx"; has "REFUSED  docker.io/library/nginx:1"; }
t "[neg] docker.io/nginx:1 -> docker.io/library/nginx:1, refused" n_hub1
n_other() { pod host:5000/uptycs/a:1 localhost/uptycs/a:1 ghcr.io/uptycs/a:1 > "$W/m.yaml"; gate check "$W/m.yaml"; rc 3 "other registries"
  has "REFUSED  host:5000/uptycs/a:1"; has "REFUSED  localhost/uptycs/a:1"; has "REFUSED  ghcr.io/uptycs/a:1"; }
t "[neg] same org on another registry (port, localhost, ghcr.io) -> refused" n_other
n_bad() { cat > "$W/m.yaml" <<'EOF'
kind: Pod
spec:
  containers:
  - {name: a, image: {repository: uptycs/a, tag: "1"}}
  - {name: b, image: [uptycs/a]}
  - {name: c, image: 7}
  - {name: d, image: ""}
  - {name: e, image: "uptycs/a b"}
  - {name: f, image: "uptycs/../evil/x:1"}
  - {name: g, image: "uptycs//a:1"}
  - {name: h, image: "-uptycs/a:1"}
  - {name: i, image: null}
  - {name: j, image: "uptycs/a:1\nevil.io/x/m:1"}
EOF
  gate check "$W/m.yaml"; rc 3 "invalid image fields"
  has '{"repository":"uptycs/a","tag":"1"} (not a plain image reference)'; has '["uptycs/a"] (not a plain image reference)'; has '7 (not a plain image reference)'
  has '"" (not a plain image reference)'; has '"uptycs/a:1\nevil.io/x/m:1" (not a plain image reference)'; has "'uptycs/a b' (not a valid image reference)"; has "'uptycs/../evil/x:1' (not a valid image reference)"
  has "'uptycs//a:1' (not a valid image reference)"; has "'-uptycs/a:1' (not a valid image reference)"; has 'null (not a plain image reference)'; }
t "[neg][fail closed] image as map / list / number / null / empty / line break / space / .. / // / leading '-' -> refused, named" n_bad
n_mixed() { pod uptycs/a:1 nginx > "$W/m.yaml"; gate check "$W/m.yaml"; rc 3 "one bad image is enough"; has "allowed  docker.io/uptycs/a:1"; }
t "[neg] one refused image among allowed ones -> refused (exit 3), allowed ones still listed" n_mixed
n_runbad() { pod nginx > "$W/m.yaml"; gate check "$W/m.yaml" --running "$W/none.yaml"; rc 3 "running list unknown = stricter"; has "WARNING  running images unknown"
  printf 'a: [\n' > "$W/run.yaml"; gate check "$W/m.yaml" --running "$W/run.yaml"; rc 3 "running unreadable"; has "WARNING  running images unknown"; }
t "[edge][fail closed] --running file missing or not YAML -> WARNING, only the allow-list counts (refused)" n_runbad

# ================================================================== errors ===
e_allow() {
  local case
  pod uptycs/a:1 > "$W/m.yaml"
  export IMAGE_ALLOWLIST=$W/none.yaml; gate check "$W/m.yaml"; rc 2 "allow-list missing"; has "allow-list $W/none.yaml not found"
  for case in "a: [|not valid YAML" "allowed: []|non-empty list of strings" "other: [x]|non-empty list of strings" "allowed: docker.io/uptycs/|non-empty list of strings" \
              "allowed: [docker.io/uptycs/, 3]|non-empty list of strings" "allowed: [docker.io/uptycs]|neither a prefix" "allowed: [\"uptycs/\"]|write docker.io/uptycs/" \
              "allowed: [\"ghcr.io/\"]|whole registry" "allowed: [\"docker.io/\"]|whole registry" "allowed: [docker.io/library/nginx]|neither a prefix" "allowed: [\"nginx:1\"]|write docker.io/library/nginx:1" \
              "allowed: [\"docker.io/up tycs/\"]|not an image or prefix"; do
    printf '%s\n' "${case%%|*}" > "$W/a.yaml"; export IMAGE_ALLOWLIST=$W/a.yaml; gate check "$W/m.yaml"
    [ "$RC" = 2 ] || fail_if "allow-list '${case%%|*}': exit must be 2, got $RC"; grep -qF -- "${case#*|}" <<<"$OUT" || fail_if "allow-list '${case%%|*}': must say '${case#*|}', got: $OUT"
  done
}
t "[error] broken allow-list (missing, not YAML, empty, not a list, non-string, no '/', not normalised, whole registry, no tag) -> exit 2" e_allow
e_manifest() {
  gate check "$W/none.yaml"; rc 2 "missing"; has "not found or not readable"
  : > "$W/m.yaml"; gate check "$W/m.yaml"; rc 2 "empty"; has "is empty"
  printf -- '---\n# only a comment\n---\n' > "$W/m.yaml"; gate check "$W/m.yaml"; rc 2 "only comments"; has "is empty"
  printf 'kind: Pod\nspec: [\n' > "$W/m.yaml"; gate check "$W/m.yaml"; rc 2 "not YAML"; has "cannot be read"
  pod uptycs/a:1 > "$W/m.yaml"; gate check "$W/m.yaml" --helm-output; rc 2 "not helm output"; has "not helm --dry-run output"
}
t "[error][fail closed] manifest missing / empty / only comments / not YAML / --helm-output without sections -> exit 2" e_manifest
e_usage() {
  pod uptycs/a:1 > "$W/m.yaml"
  gate; rc 2 "no args"; gate check; rc 2 "no file"; gate allow "$W/m.yaml"; rc 2 "unknown command"; gate check "$W/m.yaml" --what; rc 2 "unknown flag"
  gate check "$W/m.yaml" --running; rc 2 "--running without file"; gate check "$W/m.yaml" --running ""; rc 2 "--running empty"
  gate images "$W/m.yaml" --running "$W/m.yaml"; rc 2 "images takes no --running"; has "Usage: image-gate.sh"
}
t "[error] usage: no args, unknown command / flag, --running without a file, images + --running -> exit 2 with usage" e_usage

echo
echo "Image gate tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
[ "$FAILN" = 0 ] || { printf '  failed: %s\n' "${FAILED[@]}"; exit 1; }
