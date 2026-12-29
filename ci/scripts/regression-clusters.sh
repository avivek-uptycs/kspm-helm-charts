#!/usr/bin/env bash
# =============================================================================
# regression-clusters.sh – Helm-regression's tests on REAL temporary clusters: is tonight's main still fine when it is
# installed, not only when it is rendered? One step per call:
#   fresh-install   ci/scripts/fresh-install.sh      both charts on a brand-new cluster
#   features        ci/scripts/cluster-features.sh   the customers' options
#   pr-cases        ci/scripts/cluster-scenarios.sh  the cluster cases of every MERGED PR (ci/cluster-cases/pr-<N>/): does
#                   main still do what the PR promised?
# Never the QA cluster: only kind clusters these scripts make on this machine and delete again.
#
# How: those scripts test charts/ of the folder they run in. So each step gets its own folder (.regression-cl/<step>, deleted
# at the end) with OUR ci/ and the charts/ of MAIN_REF. The workspace itself is never changed.
# pr-cases differs from a PR build, where a case must fail before the PR and pass after it. After the merge there is no
# "before": the "main" side is an empty folder and [baseline-same] (= "before must pass too") is taken out of the copy, so
# a case passes exactly when main does what it says. Cases of a PR that is NOT in main yet are left out (they cannot pass).
#
# Images: downloaded once by this machine and copied into every cluster (KIND_PRELOAD, lib/kind.sh). Docker Hub refuses
# (download limit, "429 Too Many Requests") -> INCOMPLETE (not tested), never a failure of the chart.
#
# The three scripts report in different ways; here every result becomes one line of OUT/clusters/<step>.txt:
#   PASS · FAIL (the chart) · INCOMPLETE (not tested: no cluster, image not downloaded or not allowed, broken case file)
#   (each: "<result>  <group> | <check>  >>  <reason>") · NOTE (known bug / open question) · SKIP (not checkable on this machine, or after an earlier FAIL)
# last line: "-- P passed, F failed, I could not be checked, N noted, S skipped" (read by regression-message.sh)
#
# Usage (repo root, on the agent itself – Docker for kind, NOT in the tool image):
#   ci/scripts/regression-clusters.sh fresh-install|features|pr-cases
# Env: MAIN_REF (refs/regression/main) · OUT (ci-results/regression) · RUN_ID (cluster names helm-e2-/helm-cf-/helm-sc-<RUN_ID>…)
#   · KIND_PRELOAD (1; 0 = every cluster downloads the images itself) · everything the three scripts read (FRESH_*, CF_*, SCEN_*, TOOL_IMAGE, DOCKER_RUN_ARGS)
# Exit codes: 0 passed · 1 a check failed · 3 nothing failed, but something could not be checked · 2 usage, or the step
#   could not run / its report does not fit its exit code (never green)
# =============================================================================
set -uo pipefail
STEP=${1:-}
case "$#:$STEP" in 1:fresh-install|1:features|1:pr-cases) ;; *) sed -n '/^# Usage/,/^# Env/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2 ;; esac
ROOT=$PWD; REF=${MAIN_REF:-refs/regression/main}; OUT=${OUT:-ci-results/regression}
die() { echo "ERROR: $STEP: $*" >&2; exit 2; }
[ -f ci/scripts/regression-clusters.sh ] || die "run from the repo root"
case $OUT in /*) ;; *) OUT=$ROOT/$OUT ;; esac
RES=$OUT/clusters; REPORT=$RES/$STEP.txt; RAW=$RES/$STEP
W=$ROOT/.regression-cl/$STEP
g() { git -c safe.directory='*' "$@"; }
# not_tested <check> <reason>: the step was not run – yellow, never green or red
not_tested() {
  { echo "== $STEP on main ${SHA:0:7}"; printf '%s' "$LEFT"; echo "  INCOMPLETE  $STEP | $1  >>  $2"
    echo "-- 0 passed, 0 failed, 1 could not be checked, 0 noted, 0 skipped"; } | tee "$REPORT"; exit 3; }
rm -rf "$RAW" "$REPORT" "$W"; mkdir -p "$RAW" "$W/empty" || die "cannot write in $RES or $W"
trap 'rm -rf "$W"; rmdir "$ROOT/.regression-cl" 2>/dev/null' EXIT

SHA=$(g rev-parse -q --verify "$REF^{commit}") || die "$REF not found (main was not fetched)"
g archive "$SHA" charts | tar -x -C "$W" || die "the charts of $REF could not be unpacked"
cp -r ci "$W/ci" || die "ci/ could not be copied"

# ---- run the step in its folder
export RESULTS_DIR=$RAW KIND_CACHE_DIR=${KIND_CACHE_DIR:-$ROOT/.cache/kind}
unset CF_WORK FRESH_WORK SCEN_WORK          # their work folders must be inside the step's folder (Docker mounts only that)
LEFT=""; rc=0
export KIND_PRELOAD=${KIND_PRELOAD:-1}
if [ "$STEP:$KIND_PRELOAD" = fresh-install:1 ]; then   # it makes its clusters itself: its images must be here before it starts
  export FRESH_PRELOAD_IMAGES=1; DOCKER=${DOCKER:-docker}
  # shellcheck source=lib/kind.sh
  . "$W/ci/scripts/lib/kind.sh"
  why=$(kind_images_get "${FRESH_OSQUERY_IMAGE:-$KIND_OSQ_IMAGE}" "${FRESH_KUBEQUERY_IMAGE:-$KIND_KQ_IMAGE}" registry.k8s.io/pause:3.10) || {
    # shellcheck source=lib/junit.sh
    . "$W/ci/scripts/lib/junit.sh"   # for the report page
    junit_open "$RAW/junit-fresh-install.xml" fresh-install; junit_skip fresh.setup "images downloaded" "INCOMPLETE: $why"; junit_close
    not_tested "images downloaded" "$why"; }
fi
case $STEP in
  fresh-install) XML=junit-fresh-install.xml; (cd "$W" && exec ci/scripts/fresh-install.sh) || rc=$? ;;
  features)      XML=junit-cluster-features.xml; (cd "$W" && exec ci/scripts/cluster-features.sh) || rc=$? ;;
  pr-cases)      XML=junit-cluster-scenarios.xml; files=(); subjects=$(g log --first-parent --format=%s "$SHA")
    for f in "$W"/ci/cluster-cases/pr-*/*.yaml; do
      [ -f "$f" ] || continue
      n=$(basename "$(dirname "$f")"); n=${n#pr-}
      if grep -qE "^Merge pull request #$n |\(#$n\)\$" <<<"$subjects"; then sed -i 's/ *\[baseline-same\]//g' "$f"; files+=("${f#"$W"/}")
      else LEFT+="  PR #$n is not in main yet: $(basename "$f") left out"$'\n'; fi
    done
    printf '%s' "$LEFT"
    if [ "${#files[@]}" = 0 ]; then
      not_tested "cases found" "no cluster case of a merged PR in ci/cluster-cases"; fi
    (cd "$W" && SCEN_ORIGIN=upstream exec ci/scripts/cluster-scenarios.sh empty . "${files[@]}") || rc=$? ;;
esac

# ---- one report for all: from the step's JUnit file (one line per test case, see lib/junit.sh)
[ -s "$RAW/$XML" ] || die "it wrote no report (exit $rc)"
[ "$rc" != 2 ] || die "it could not run (exit 2), see the log above"
grep -q 'name="run finished"><failure' "$RAW/$XML" && die "it was stopped before its end"
awk -v step="$STEP" '
  function attr(s, key,   i) { i = index(s, " " key "=\""); if (!i) return ""; s = substr(s, i + length(key) + 3); i = index(s, "\""); return i ? substr(s, 1, i - 1) : s }
  function un(s) { gsub(/&lt;/, "<", s); gsub(/&gt;/, ">", s); gsub(/&quot;/, "\"", s); gsub(/&apos;/, "\047", s); gsub(/&amp;/, "\\&", s); return s }
  /^ *<testcase classname="/ {
    cls = un(attr($0, "classname")); name = un(attr($0, "name")); why = un(attr($0, "message")); st = "PASS"
    if (index($0, "><failure message=")) {
      st = "FAIL"
      # not the chart: the machine, the network, or our own case file
      if (step == "fresh-install" && (name == "cluster created" || name ~ /^cluster health/ || name ~ /^images (pulled|pre-loaded)/)) st = "INCOMPLETE"
      if (step == "pr-cases" && (why ~ /^INVALID/ || index(why, "image could not be downloaded"))) st = "INCOMPLETE"
    } else if (index($0, "><skipped message=")) st = why ~ /^(INCOMPLETE|SKIPPED|REFUSED)/ ? "INCOMPLETE" : why ~ /^(KNOWN BUG|OPEN)/ ? "NOTE" : "SKIP"
    n[st]++; printf "  %-10s  %s | %s%s\n", st, cls, name, (st == "PASS" ? "" : "  >>  " why)
  }
  END { printf "-- %d passed, %d failed, %d could not be checked, %d noted, %d skipped\n", n["PASS"], n["FAIL"], n["INCOMPLETE"], n["NOTE"], n["SKIP"] }
' "$RAW/$XML" > "$W/report" || die "its report could not be read"
{ echo "== $STEP on main ${SHA:0:7}"; printf '%s' "$LEFT"; cat "$W/report"; } > "$REPORT" || die "cannot write $REPORT"
echo; cat "$REPORT"
[[ "$(tail -1 "$REPORT")" =~ ^--\ ([0-9]+)\ passed,\ ([0-9]+)\ failed,\ ([0-9]+)\ could ]] || die "its report has no totals"
p=${BASH_REMATCH[1]} f=${BASH_REMATCH[2]} i=${BASH_REMATCH[3]}
# the report must fit the exit code: a red run without a red line, or a green one with, is never believed
case $rc in
  0) [ "$f" = 0 ] && [ "$i" = 0 ] && [ "$p" -gt 0 ] && exit 0 ;;
  1) [ "$f" -gt 0 ] && exit 1; [ "$i" -gt 0 ] && exit 3 ;;
  3) [ "$f" = 0 ] && [ "$i" -gt 0 ] && exit 3 ;;
esac
die "exit $rc does not fit its report ($p passed, $f failed, $i could not be checked)"
