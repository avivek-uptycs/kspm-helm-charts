#!/usr/bin/env bash
# =============================================================================
# Tests of ci/scripts/regression-clusters.sh with stand-ins for the three cluster scripts (no Docker, no cluster): right charts
# (tonight's main), right cases (only merged PRs), every result in the report, and never green when something is wrong.
#
# Run (repo root, seconds): docker run --rm -u $(id -u):$(id -g) -v $PWD:/workspace -w /workspace <tool image 1.1> \
#   ci/scripts/tests/regression-clusters_test.sh [part of a test name]
# =============================================================================
set -uo pipefail
SCRIPT=$(realpath "${RUN_SCRIPT:-ci/scripts/regression-clusters.sh}"); LIB=$(realpath ci/scripts/lib/junit.sh); KINDLIB=$(realpath ci/scripts/lib/kind.sh); FILTER=${1:-}
TMPROOT=$(mktemp -d /tmp/rcl.XXXXXX) && [ -d "$TMPROOT" ] || { echo "ERROR: no temp folder" >&2; exit 2; }
trap 'rm -rf "$TMPROOT"' EXIT
PASS=0; FAILN=0; FAILED=()
fail_if() { ERR+="  - $1"$'\n'; }
has() { grep -qF -- "$1" <<<"$REP" || fail_if "report should contain: $1"; }
hasnt() { ! grep -qF -- "$1" <<<"$REP" || fail_if "report must NOT contain: $1"; }
rc() { [ "$RC" = "$1" ] || fail_if "exit $1 expected, got $RC"; }
G() { git -C "$D" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@" >/dev/null 2>&1 || fail_if "test setup: git $1"; }
commit() { G add -A; G commit --allow-empty -m "$1"; }
# setup: a small repo. main = PRs 61 (merge commit) and 60 (squash); our branch has other charts, PR 66 is not merged
setup() {
  mkdir -p "$D/ci/scripts/lib" "$D/ci/cluster-cases" "$D/charts/a"; cp "$SCRIPT" "$D/ci/scripts/regression-clusters.sh"; cp "$LIB" "$KINDLIB" "$D/ci/scripts/lib/"
  # docker: has every image, except the ones in no-image; those cannot be downloaded either
  printf '%s\n' '#!/usr/bin/env bash' 'echo "$*" >> "$DLOG"' 'grep -qxF -- "${@: -1}" "$DNO" 2>/dev/null || exit 0' '[ "$1" = pull ] && echo "toomanyrequests: You have reached your pull rate limit" >&2' 'exit 1' > "$D/docker"; chmod +x "$D/docker"
  git init -q "$D" || { fail_if "test setup: git init"; return 1; }
  echo main > "$D/charts/a/v"; commit "Merge pull request #61 from x/y"; commit "fix: z (#60)"; commit "mentions #66 and (#66) only"; G update-ref refs/regression/main HEAD
  echo ours > "$D/charts/a/v"
  # the stand-in: writes what the test asks for (./x: calls of junit_*), remembers what it saw
  cat > "$D/stub" <<'E'
#!/usr/bin/env bash
. "$(dirname "$0")/lib/junit.sh"
{ echo "script=$(basename "$0") args=$* charts=$(cat charts/a/v) run_id=${RUN_ID:-} origin=${SCEN_ORIGIN:-} preload=${KIND_PRELOAD:-}/${FRESH_PRELOAD_IMAGES:-} pwd=$PWD kind=$KIND_CACHE_DIR work=${CF_WORK:-}"; for f in "$@"; do [ ! -f "$f" ] || cat "$f"; done; [ ! -d empty ] || ls empty; } > "$SEEN"
case $(basename "$0") in fresh*) x=fresh-install ;; *features*) x=cluster-features ;; *) x=cluster-scenarios ;; esac
if [ -f "$CALLS" ]; then junit_open "$RESULTS_DIR/junit-$x.xml" "$x"; . "$CALLS"; junit_close; fi
exit "$STUB_RC"
E
  for s in fresh-install cluster-features cluster-scenarios; do cp "$D/stub" "$D/ci/scripts/$s.sh"; chmod +x "$D/ci/scripts/$s.sh"; done
}
case_() { mkdir -p "$D/ci/cluster-cases/pr-$1"; printf 'id: pr%s-x\nit: "does x [spec positive 1]%s"\n' "$1" "${2:-}" > "$D/ci/cluster-cases/pr-$1/c.yaml"; }
run() {   # run <step> <exit code of the stand-in> [its junit calls]
  rm -f "$D.calls" "$D.seen" "$D.docker"; [ $# -lt 3 ] || printf '%s\n' "$3" > "$D.calls"
  OUT=$(cd "$D" && env -u OUT -u MAIN_REF -u FRESH_PRELOAD_IMAGES KIND_PRELOAD="${KP-1}" DOCKER="$D/docker" DLOG="$D.docker" DNO="$D/no-image" KIND_PULL_WAIT=0 RUN_ID=t9 CF_WORK=/elsewhere CALLS="$D.calls" SEEN="$D.seen" STUB_RC="$2" timeout 60 ci/scripts/regression-clusters.sh $1 2>&1); RC=$?
  REP=$(cat "$D/ci-results/regression/clusters/$1.txt" 2>/dev/null); SEEN=$(cat "$D.seen" 2>/dev/null)
}
t() {
  local name=$1 fn=$2; [ -z "$FILTER" ] || [[ "$name" == *"$FILTER"* ]] || return 0
  ERR=""; OUT=""; REP=""; SEEN=""; RC=""; D=$(mktemp -d "$TMPROOT/XXXXXX"); setup && "$fn"
  if [ -z "$ERR" ]; then PASS=$((PASS + 1)); echo "PASS  $name"
  else FAILN=$((FAILN + 1)); FAILED+=("$name"); echo "FAIL  $name"; printf '%s' "$ERR"; echo "  Repro: ci/scripts/tests/regression-clusters_test.sh '$name'"; tail -8 <<<"$OUT" | sed 's/^/    | /'; fi
}
seen() { grep -qF -- "$1" <<<"$SEEN" || fail_if "the cluster script should have seen: $1 (saw: $SEEN)"; }

a_main() { local s x; for s in fresh-install:fresh-install features:cluster-features; do x=${s#*:}; s=${s%%:*}
    run "$s" 0 'junit_pass "f.k" "installs"'; rc 0; seen "script=$x.sh"; seen "charts=main"; seen "run_id=t9"; seen "pwd=$D/.regression-cl/$s"; seen "kind=$D/.cache/kind"; seen "work="; grep -q "/elsewhere" <<<"$SEEN" && fail_if "the work folder must be inside the step's folder"
    has "PASS        f.k | installs"; has "-- 1 passed, 0 failed, 0 could not be checked, 0 noted, 0 skipped"; done
  [ "$(cat "$D/charts/a/v")" = ours ] || fail_if "the workspace charts must stay"; [ ! -e "$D/.regression-cl" ] || fail_if "the work folder must be gone"; }
t "[run] the charts of tonight's main are tested; our own charts stay untouched, nothing left behind" a_main
a_cases() { case_ 61 " [baseline-same]"; case_ 60; case_ 66; case_ 6; run pr-cases 0 'junit_pass scenarios "pr61-x does x"'; rc 0
  seen "args=empty . ci/cluster-cases/pr-60/c.yaml ci/cluster-cases/pr-61/c.yaml "; seen "origin=upstream"; seen "charts=main"; grep -qF "[baseline-same]" <<<"$SEEN" && fail_if "[baseline-same] must be taken out"
  seen 'it: "does x [spec positive 1]"'; grep -qF "[baseline-same]" "$D/ci/cluster-cases/pr-61/c.yaml" || fail_if "the real case file must stay as it is"
  has "PR #66 is not in main yet"; has "PR #6 is not in main yet"; hasnt "PR #61 is not"; has "pr61-x does x"; }
t "[cases] only merged PRs (merge and squash), PR 66 and 6 left out, no 'before' to compare with" a_cases
a_nocase() { case_ 66; run pr-cases 0; rc 3; has "INCOMPLETE  pr-cases | cases found"; has "PR #66 is not in main yet"; [ -z "$SEEN" ] || fail_if "nothing may be run"; rm -r "$D/ci/cluster-cases/pr-66"; run pr-cases 0; rc 3; }
t "[cases] no case of a merged PR: yellow, never green" a_nocase

a_words() { run features 1 'junit_pass a "one"; junit_fail a "two <b> & \"c\"" "why <1>" "line
    second"; junit_skip a "three" "OPEN: is it intended?"; junit_skip a "four" "SKIP: cgroup v1"; junit_skip a "five" "INCOMPLETE: no cluster"; junit_skip a "six" "KNOWN BUG #7: x"'; rc 1
  has 'FAIL        a | two <b> & "c"  >>  why <1>'; has "NOTE        a | three  >>  OPEN"; has "SKIP        a | four"; has "INCOMPLETE  a | five"; has "NOTE        a | six"; has "-- 1 passed, 1 failed, 1 could not be checked, 2 noted, 1 skipped"; }
t "[report] every kind of result gets the right word, special characters readable" a_words
a_agent() { run fresh-install 1 'junit_pass a x; junit_fail a "cluster created" "kind failed"; junit_fail a "cluster health" "inotify"'; rc 3; has "INCOMPLETE  a | cluster created"; has "INCOMPLETE  a | cluster health"; has "0 failed, 2 could"
  case_ 61; run pr-cases 1 'junit_fail s "pr61-x a" "INVALID: unknown field"; junit_fail s "pr61-y b" "FAILS ON PR: no – image could not be downloaded: q"'; rc 3; has "0 failed, 2 could"
  run pr-cases 1 'junit_fail s "pr61-x a" "FAILS ON PR: the code does not do it"'; rc 1
  run features 1 'junit_fail a "cluster created" "x"'; rc 1; }
t "[report] machine, network or our own case file: not tested (yellow), not blamed on the chart" a_agent
a_yellow() { run fresh-install 3 'junit_skip a "images allowed" "REFUSED – no cluster made"'; rc 3; case_ 61; run pr-cases 3 'junit_skip s "pr61-x a" "SKIPPED: image not in the list"'; rc 3; has "INCOMPLETE  s | pr61-x a"; }
t "[report] refused image: yellow" a_yellow

a_images() { run fresh-install 0 'junit_pass a b'; rc 0; seen "preload=1/1"; [ "$(grep -c '^image inspect ' "$D.docker")" = 3 ] || fail_if "the 3 images must be looked up on this machine before the test"
  run features 0 'junit_pass a b'; seen "preload=1/ "; case_ 61; run pr-cases 0 'junit_pass a b'; seen "preload=1/ "
  KP="" run features 0 'junit_pass a b'; seen "preload=1/ "; KP=0 run fresh-install 0 'junit_pass a b'; rc 0; seen "preload=0/ "; [ ! -e "$D.docker" ] || fail_if "KIND_PRELOAD=0: docker must not be asked"; }
t "[images] downloaded once by this machine for every step (on by default), KIND_PRELOAD=0 turns it off" a_images
a_limit() { local i; for i in uptycs/uptycs-kubequery:5.2.6 registry.k8s.io/pause:3.10; do echo "$i" > "$D/no-image"; run fresh-install 0 'junit_pass a b'; rc 3; [ -z "$SEEN" ] || fail_if "the install test must not start without its images"
    has "INCOMPLETE  fresh-install | images downloaded  >>  ERROR: image $i could not be downloaded (not the chart)"; has "429 Too Many Requests"; has "-- 0 passed, 0 failed, 1 could not be checked, 0 noted, 0 skipped"
    grep -q 'classname="fresh.setup" name="images downloaded"><skipped message="INCOMPLETE: ERROR: image' "$D/ci-results/regression/clusters/fresh-install/junit-fresh-install.xml" || fail_if "the report page needs the reason too"; done; }
t "[images] Docker Hub's download limit: install test not started, yellow with the reason, never red" a_limit
a_copy() { run fresh-install 1 'junit_pass a x; junit_fail a "images pre-loaded into the cluster (FRESH_PRELOAD_IMAGES=1)" "disk"; junit_fail a "images pulled on this machine (FRESH_PRELOAD_IMAGES=1)" "x"'; rc 3; has "0 failed, 2 could"
  run features 1 'junit_fail a "images pre-loaded x" "y"'; rc 1; }
t "[images] images not copied into the cluster: not blamed on the chart" a_copy

a_never() { run features 0 'junit_pass a a; junit_fail a b c'; rc 2; run features 0 'junit_pass a a; junit_skip a b "INCOMPLETE: x"'; rc 2; run features 0 'junit_skip a b "SKIP: x"'; rc 2; run features 0 ':'; rc 2
  run features 1 'junit_pass a b'; rc 2; run features 3 'junit_pass a b'; rc 2; run features 3 'junit_fail a b c'; rc 2; run features 2 'junit_pass a b'; rc 2; run features 137 'junit_pass a b'; rc 2; }
t "[never] exit code and report contradict each other: error, never green" a_never
a_noreport() { run fresh-install 0 'junit_pass a b'; rc 0; run fresh-install 0; rc 2; [ -z "$REP" ] || fail_if "last night's report must be gone"
  run fresh-install 1 'junit_fail fresh.setup "run finished" "aborted"'; rc 2; }
t "[never] no report, or stopped before its end: error, last night's report is not used" a_noreport
a_usage() { local a; for a in "" nope "features x"; do run "$a" 0 'junit_pass a b'; rc 2; [ -z "$SEEN" ] || fail_if "'$a': nothing may be run"; done
  G update-ref -d refs/regression/main; run features 0 'junit_pass a b'; rc 2; grep -q "main was not fetched" <<<"$OUT" || fail_if "must say main is missing"; [ -z "$SEEN" ] || fail_if "main missing: nothing may be run"; }
t "[never] wrong step name or main not fetched: exit 2, nothing run" a_usage

echo; echo "regression-clusters tests: $PASS passed, $FAILN failed, $((PASS + FAILN)) total"
if [ "$FAILN" -gt 0 ]; then printf '  failed: %s\n' "${FAILED[@]}"; exit 1; fi
