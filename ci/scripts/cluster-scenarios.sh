#!/usr/bin/env bash
# =============================================================================
# cluster-scenarios.sh – plan piece 6: cluster scenarios as DATA, run on temporary kind clusters.
#
# A scenario (format: ci/scripts/lib/scenario.sh) says: these nodes with these labels (and taints), install this chart with these
# values, then expect this in the live cluster. Like a unit test of the validator (piece 5), it must prove the PR:
#   PROVED          passes on the PR's code AND fails on main's (a [baseline-same] scenario passes on both)
#   FAILS ON PR     the PR's code does not do it (a chart bug – or a wrong scenario)
#   PASSES ON MAIN  main does it too – the scenario proves nothing about this PR (mark [baseline-same] if meant)
#   DIFFERS ON MAIN marked [baseline-same] but main behaves differently
#   INVALID         the scenario breaks the format (nothing is run for it)
#   SKIPPED         fork PR (cluster scenarios run only for uptycslabs branches), or an image of the rendered chart
#                   is not in ci/cluster/image-allowlist.yaml – named in the reason
#   INCOMPLETE      the cluster could not be made / a side could not be judged (agent problem, not the chart)
# How: scenarios with the same nodes share one cluster (one cluster at a time). Per scenario: install main's chart,
# check, uninstall (CRDs deleted, namespaces gone, nothing left), then the same with the PR's chart. A side whose
# cleanup leaves something behind gets the next side a NEW cluster. Every cluster is deleted at the end (abort too).
# Never the QA cluster: only clusters this run makes. Fake values as in fresh-install (lib/kind.sh).
#
# Runs on the agent itself (Docker for kind), NOT inside the tool image; helm/kubectl/jq/yq come from the tool image.
# Usage (from the repo root):  SCEN_ORIGIN=upstream|fork ci/scripts/cluster-scenarios.sh <main-dir> <pr-dir> <scenario.yaml>...
#   main-dir / pr-dir: the code before the PR and the PR's code, each with charts/<chart>/ (no charts/<chart> = the
#   chart does not exist there). SCEN_ORIGIN is required: where the PR's branch lives (fork = nothing is run).
# Environment: SCEN_K8S (1.30) Kubernetes minor · SCEN_NS_WAIT (120) s for a namespace to go · SCEN_POLL (10) s ·
#   KIND_KEEP=1 keep clusters · KIND_PRELOAD=1 (lib/kind.sh: images copied from this machine) · TOOL_IMAGE (helm-ci-tools-1.1) · RUN_ID · RESULTS_DIR (ci-results):
#   junit-cluster-scenarios.xml + cluster-scenarios.txt · SCEN_WORK (.cluster-scenarios, deleted at the end)
# Exit codes: 0 every scenario PROVED · 1 a scenario failed, passes on main, differs, or is invalid ·
#             2 usage, or preflight failed (no cluster made) · 3 only SKIPPED / INCOMPLETE besides PROVED
# =============================================================================
set -uo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/junit.sh
. "$DIR/lib/junit.sh"
# shellcheck source=lib/kind.sh
. "$DIR/lib/kind.sh"
usage() { sed -n '/^# Usage/,/^# Environment/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
[ $# -ge 3 ] || usage
MAIN_IN=$1; PR_IN=$2; shift 2
[ -d "$MAIN_IN" ] && [ -d "$PR_IN" ] || { echo "ERROR: main-dir and pr-dir must be folders" >&2; usage; }
case ${SCEN_ORIGIN:-} in upstream|fork) ;; *) echo "ERROR: SCEN_ORIGIN must be upstream or fork (where the PR's branch lives)" >&2; exit 2 ;; esac
for f in "$@"; do [ -f "$f" ] || { echo "ERROR: scenario file $f not found" >&2; exit 2; }; done

ALLOW=$(cd "$DIR/../cluster" 2>/dev/null && pwd)/image-allowlist.yaml
[ -f "$ALLOW" ] || { echo "ERROR: image allow-list $ALLOW not found" >&2; exit 2; }
K8S=${SCEN_K8S:-1.30}; NS_WAIT=${SCEN_NS_WAIT:-120}; POLL=${SCEN_POLL:-10}
TOOL_IMAGE=${TOOL_IMAGE:-bparekhuptycs/kspm:helm-ci-tools-1.1}; DOCKER=${DOCKER:-docker}
RESULTS_DIR=${RESULTS_DIR:-ci-results}
RUN_ID=${RUN_ID:-$([ -n "${BUILD_NUMBER:-}" ] && echo "b$BUILD_NUMBER" || echo "l$$")}
RUN_ID=$(printf '%s' "$RUN_ID" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | cut -c1-20)
PREFIX=helm-sc-$RUN_ID
WORK=${SCEN_WORK:-$PWD/.cluster-scenarios}
REPRO="SCEN_ORIGIN=upstream KIND_KEEP=1 ci/scripts/cluster-scenarios.sh <main-dir> <pr-dir> <scenario.yaml>   (machine with Docker)"
kind_node_image "$K8S" >/dev/null || { echo "ERROR: SCEN_K8S: unknown Kubernetes version '$K8S' (known: 1.29 1.30 1.33)" >&2; exit 2; }

say() { echo "[$(date +%H:%M:%S)] $*"; }
mkdir -p "$RESULTS_DIR"; junit_open "$RESULTS_DIR/junit-cluster-scenarios.xml" "cluster-scenarios"; junit_prop kubernetes "$K8S"
CL=""; CLUSTERS=(); CLEANED=0
cleanup_all() {
  [ "$CLEANED" = 1 ] && return; CLEANED=1
  local c; for c in "${CLUSTERS[@]+"${CLUSTERS[@]}"}"; do [ -n "$c" ] && kind_delete "$c"; done   # never an empty name (= kind's default cluster)
  [ "${KIND_KEEP:-0}" = 1 ] || rm -rf "$WORK"
}
aborted() { trap '' TERM INT HUP; say "ABORTED – deleting this run's clusters"
  junit_fail scenarios.setup "run finished" "the run was aborted – results are incomplete" "Repro: $REPRO"; cleanup_all; junit_close; exit 1; }
trap aborted TERM INT HUP
trap cleanup_all EXIT

# ------------------------------------------------- inputs into the work dir ---
rm -rf "$WORK"; mkdir -p "$WORK/in" "$WORK/main/charts" "$WORK/pr/charts"
[ -d "$MAIN_IN/charts" ] && cp -r "$MAIN_IN/charts/." "$WORK/main/charts/"
[ -d "$PR_IN/charts" ] && cp -r "$PR_IN/charts/." "$WORK/pr/charts/"
INFILES=(); i=0
for f in "$@"; do i=$((i + 1)); cp "$f" "$WORK/in/$i-$(basename "$f")"; INFILES+=("$WORK/in/$i-$(basename "$f")"); done

# --------------------------------------------------------------- results ---
declare -A STATUS=() REASON=() DETAIL=()
N=$#
result() {  # result <n> <status> <reason> [<detail>]
  STATUS[$1]=$2; REASON[$1]=$3; DETAIL[$1]=${4:-}
}
name_of() { printf '%s %s' "$(cat "$WORK/s/$1/id" 2>/dev/null)" "$(cat "$WORK/s/$1/it" 2>/dev/null)"; }

# ------------------------------------------------------------ 1. format ---
# (needs the tool image: one docker run; a broken tool image = preflight failure below)
if [ "$SCEN_ORIGIN" = upstream ]; then kind_preflight; PRE=$KIND_PRE; else PRE=""; "$DOCKER" info >/dev/null 2>&1 || PRE="  - Docker is not reachable"$'\n'; fi
if [ -z "$PRE" ] && ! tool "$DIR/lib/scenario.sh" validate "$WORK" "${INFILES[@]}" > "$WORK/validate.tsv" 2> "$WORK/validate.err"; then
  PRE+="  - scenario validation did not run: $(head -2 "$WORK/validate.err")"$'\n'
fi
if [ -n "$PRE" ]; then
  junit_fail scenarios.setup "preflight: Docker, tool image, kind" "the run cannot start" "$PRE
Repro: docker info; docker run --rm $TOOL_IMAGE helm4 version"
  junit_close; printf 'ERROR: preflight failed – no cluster was made:\n%s' "$PRE" >&2; exit 2
fi
for n in $(seq 1 "$N"); do
  p=$(cat "$WORK/s/$n/problems" 2>/dev/null || echo "not validated")
  [ -z "$p" ] || result "$n" INVALID "$p"
done

# ------------------------------------------------------ 2. fork / images ---
FAKE_OK=0
for n in $(seq 1 "$N"); do
  [ -z "${STATUS[$n]:-}" ] || continue
  if [ "$SCEN_ORIGIN" = fork ]; then result "$n" SKIPPED "fork PR – cluster scenarios run only for uptycslabs branches"; continue; fi
  if [ "$FAKE_OK" = 0 ]; then
    kind_fake_ca "$WORK/fake-ca.pem" && FAKE_OK=1 || { FAKE_OK=2; }
  fi
  [ "$FAKE_OK" = 1 ] || { result "$n" INCOMPLETE "the fake CA could not be made (helm genCA)"; continue; }
  c=$(cat "$WORK/s/$n/chart"); bad=""
  for side in main pr; do
    [ -d "$WORK/$side/charts/$c" ] || continue
    { kind_fake_args "$c"; cat "$WORK/s/$n/args"; } > "$WORK/s/$n/$side.args"
    while IFS= read -r img; do
      case $img in "RENDER ERROR"*) continue ;;   # the install will show it
                   UNREADABLE*) bad+="(images of the $side chart could not be read: ${img#UNREADABLE }) "; continue ;; esac
      ok=0; while IFS= read -r pfx; do [ -n "$pfx" ] && [[ "$img" == "$pfx"* ]] && ok=1; done < <(sed -n 's/^[[:space:]]*-[[:space:]]*\([^[:space:]#]*\).*/\1/p' "$ALLOW")
      [ "$ok" = 1 ] || bad+="$img ($side) "
    done < <(tool "$DIR/lib/scenario.sh" images "$WORK/$side/charts/$c" "$WORK/s/$n/$side.args" || echo "UNREADABLE the image check did not run")
  done
  [ -z "$bad" ] || result "$n" SKIPPED "image not in ci/cluster/image-allowlist.yaml: ${bad% }"
done

# ------------------------------------------------------------- 3. run ---
new_cluster() {  # new_cluster <scenario dir>: delete the current one, make one with its layout; 1 when it fails
  # (also when a node lacks a taint the scenario asks for: a scenario must never be judged on the wrong cluster)
  if [ -n "$CL" ]; then kind_delete "$CL"; local k keep=(); for k in "${CLUSTERS[@]}"; do [ "$k" = "$CL" ] || keep+=("$k"); done; CLUSTERS=("${keep[@]+"${keep[@]}"}"); fi
  CLN=$((CLN + 1)); CL="$PREFIX-$CLN"; CLUSTERS+=("$CL")
  # shellcheck disable=SC2034  # KC is read by lib/kind.sh (kind_create, tool): the kubeconfig of this cluster
  KC="$WORK/kubeconfig-$CL"
  say "== cluster $CL ($(grep -c -- '- role:' "$1/layout") nodes, Kubernetes $K8S)"
  if CLERR=$(kind_create "$CL" "$K8S" "$1/layout" 240); then
    CLERR=$(tool "$DIR/lib/scenario.sh" taints "$1/scenario.json" "$CL" 2>&1) && return 0
    CLERR="the nodes do not carry the scenario's taints: $(tr '\n' ';' <<<"$CLERR" | sed 's/;$//')"
  fi
  say "   cluster failed: $(head -1 <<<"$CLERR")"; return 1
}
# side <n> <main|pr>: SIDE=pass|fail|nochart|error, SIDE_TXT = what was seen; CLEAN=0 when the cleanup left something
side() {
  local n=$1 s=$2 d="$WORK/s/$1" c rel="sc$1" a=() out rc deadline want
  c=$(cat "$d/chart"); SIDE_TXT=""; CLEAN=1
  [ -d "$WORK/$s/charts/$c" ] || { SIDE=nochart; SIDE_TXT="charts/$c does not exist in the $s code"; return; }
  mapfile -t a < "$d/$s.args"
  out=$(tool helm4 install "$rel" "$WORK/$s/charts/$c" -n default --timeout 120s "${a[@]}" 2>&1); rc=$?
  if [ -f "$d/install_fails" ]; then
    want=$(cat "$d/install_fails")
    if [ "$rc" = 0 ]; then SIDE=fail; SIDE_TXT="FAIL install_fails: the install worked (want it to fail with: $want)"
    elif grep -qF -- "$want" <<<"$out"; then SIDE=pass; SIDE_TXT="PASS install_fails: $(tail -1 <<<"$out")"
    else SIDE=fail; SIDE_TXT="FAIL install_fails: failed, but not with '$want': $(tail -2 <<<"$out")"; fi
  elif [ "$rc" != 0 ]; then SIDE=fail; SIDE_TXT="FAIL install: helm4 install failed: $(tail -3 <<<"$out")"
  else
    deadline=$((SECONDS + $(cat "$d/wait"))); SIDE=error
    while :; do
      SIDE_TXT=$(tool "$DIR/lib/scenario.sh" check "$d/scenario.json" "$CL" "$d/$s.check.json" 2>&1); rc=$?
      [ "$rc" = 0 ] && { SIDE=pass; break; }
      [ "$rc" = 1 ] && SIDE=fail
      [ "$SECONDS" -ge "$deadline" ] && break
      sleep "$POLL"
    done
    [ "$SIDE" = error ] && SIDE_TXT="cluster state could not be read: $SIDE_TXT"
  fi
  # always: also a failed install can leave a release or namespaces behind
  out=$(tool "$DIR/lib/scenario.sh" cleanup "$rel" "$WORK/$s/charts/$c" "$NS_WAIT" 2>&1) || { CLEAN=0; SIDE_TXT+=$'\n'"cleanup left: $out"; }
}
# pullfail <n> <side> <other side> shared|own: images <side> could not download that <other side> uses too (shared)
# or does not use (own), ", "-joined; empty when none (or a side has no check output, e.g. its install failed)
pullfail() {
  local d="$WORK/s/$1"
  [ -f "$d/$2.check.json" ] || return 0
  jq -rn --slurpfile a "$d/$2.check.json" --slurpfile b <(cat "$d/$3.check.json" 2>/dev/null || echo '{}') --arg m "$4" '
    ($b[0].images // []) as $other
    | [$a[0].pull_failed // [] | .[] | . as $img | select((($other | index($img)) != null) == ($m == "shared"))] | join(", ")'
}
# weakchecks <n>: checks of a PROVED scenario that pass on main too – they prove nothing about the PR (a note only)
weakchecks() {
  local d="$WORK/s/$1"
  [ -f "$d/pr.check.json" ] && [ -f "$d/main.check.json" ] || return 0
  jq -rn --slurpfile p "$d/pr.check.json" --slurpfile m "$d/main.check.json" '
    [$p[0].checks[] | select(.ok) | . as $c | select(any($m[0].checks[]; .n == $c.n and .ok)) | "expect[\($c.n)] \($c.check)"] | join(", ")'
}
CLN=0
mapfile -t LAYOUTS < <(for n in $(seq 1 "$N"); do [ -z "${STATUS[$n]:-}" ] && md5sum < "$WORK/s/$n/layout" | cut -c1-12; done | awk '!s[$0]++')
for lay in "${LAYOUTS[@]+"${LAYOUTS[@]}"}"; do
  ALIVE=0
  for n in $(seq 1 "$N"); do
    [ -z "${STATUS[$n]:-}" ] || continue
    [ "$(md5sum < "$WORK/s/$n/layout" | cut -c1-12)" = "$lay" ] || continue
    say "-- scenario $(name_of "$n")"
    declare -A R=() T=()
    for s in main pr; do
      if [ "$ALIVE" = 0 ]; then new_cluster "$WORK/s/$n" && ALIVE=1; fi
      if [ "$ALIVE" = 0 ]; then R[$s]=error; T[$s]="the cluster could not be made: $CLERR"; continue; fi
      side "$n" "$s"; R[$s]=$SIDE; T[$s]=$SIDE_TXT
      say "   $s: $SIDE"
      [ "$CLEAN" = 1 ] || { ALIVE=0; say "   cleanup left something – next side gets a new cluster"; }
    done
    det="main: ${R[main]}"$'\n'"${T[main]}"$'\n'"PR: ${R[pr]}"$'\n'"${T[pr]}"
    bs=$(cat "$WORK/s/$n/bs")
    # images that could not be downloaded: one the other side uses too is not this side's fault (registry / network)
    pf_shared=$(pullfail "$n" pr main shared); pf_own=$(pullfail "$n" pr main own); pf_main=$(pullfail "$n" main pr shared)
    if [ "${R[pr]}" = error ] || [ "${R[main]}" = error ]; then result "$n" INCOMPLETE "a side could not be judged (cluster problem, not the chart)" "$det"
    elif [ "${R[pr]}" = fail ] && [ -n "$pf_shared" ]; then result "$n" INCOMPLETE "image could not be downloaded on the PR side: $pf_shared – main uses it too, so not the PR's fault (registry / network): run again" "$det"
    elif [ "${R[main]}" = fail ] && [ -n "$pf_main" ]; then result "$n" INCOMPLETE "main could not be judged: image could not be downloaded: $pf_main – the PR uses it too (registry / network): run again" "$det"
    elif [ "${R[pr]}" = nochart ]; then result "$n" "FAILS ON PR" "the chart does not exist in the PR code" "$det"
    elif [ "${R[pr]}" != pass ] && [ -n "$pf_own" ]; then result "$n" "FAILS ON PR" "the PR's code does not do what the scenario expects – image could not be downloaded: $pf_own, and main does not use it (a wrong image or tag in the PR?)" "$det"
    elif [ "${R[pr]}" != pass ]; then result "$n" "FAILS ON PR" "the PR's code does not do what the scenario expects" "$det"
    elif [ "$bs" = 1 ] && [ "${R[main]}" != pass ]; then result "$n" "DIFFERS ON MAIN" "marked [baseline-same] but main behaves differently" "$det"
    elif [ "$bs" != 1 ] && [ "${R[main]}" = pass ]; then result "$n" "PASSES ON MAIN" "passes on main too – proves nothing about this PR (mark [baseline-same] if meant)" "$det"
    elif [ "$bs" = 1 ]; then result "$n" PROVED "passes on the PR and on main ([baseline-same])" "$det"
    else weak=$(weakchecks "$n"); result "$n" PROVED "passes on the PR, fails on main${weak:+ – note: $weak pass(es) on main too, so it proves nothing about this PR}" "$det"; fi
  done
done

# ---------------------------------------------------------- 4. report ---
RC=0
{
  echo "== Cluster scenarios ($N, Kubernetes $K8S, origin $SCEN_ORIGIN)"
  for n in $(seq 1 "$N"); do
    printf '  %-15s %s\n      %s\n' "${STATUS[$n]}" "$(name_of "$n") ($(basename "${INFILES[$((n - 1))]}" | sed 's/^[0-9]*-//'))" "${REASON[$n]}"
    [ -z "${DETAIL[$n]}" ] || printf '%s\n' "${DETAIL[$n]}" | sed 's/^/        /'
  done
  echo "-- summary"
  for st in PROVED "FAILS ON PR" "PASSES ON MAIN" "DIFFERS ON MAIN" INVALID SKIPPED INCOMPLETE; do
    k=0; for n in $(seq 1 "$N"); do [ "${STATUS[$n]}" = "$st" ] && k=$((k + 1)); done
    [ "$k" = 0 ] || echo "  $st: $k"
  done
} | tee "$RESULTS_DIR/cluster-scenarios.txt"
for n in $(seq 1 "$N"); do
  nm=$(name_of "$n"); [ -n "${nm// /}" ] || nm="scenario $n"
  case ${STATUS[$n]} in
    PROVED) junit_pass scenarios "$nm" ;;
    SKIPPED|INCOMPLETE) junit_skip scenarios "$nm" "${STATUS[$n]}: ${REASON[$n]}"; [ "$RC" = 1 ] || RC=3 ;;
    *) junit_fail scenarios "$nm" "${STATUS[$n]}: ${REASON[$n]}" "${DETAIL[$n]}
Repro: $REPRO"; RC=1 ;;
  esac
done
junit_close
exit "$RC"
