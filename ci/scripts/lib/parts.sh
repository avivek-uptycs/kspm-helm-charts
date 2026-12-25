#!/usr/bin/env bash
# shellcheck disable=SC2034  # PART / PARTS / PARTS_* are used by the file that sources this
# =============================================================================
# lib/parts.sh – lets a long test / breaks file run in parts at the same time. Sourced, not run.
#   PARTS=4 PART=0..3 <file>   runs every 4th test, a different set per PART; together the 4 parts run every test once.
#   Not set = the whole file.
# In the file: source this at the top · "mine || return 0" at the start of t() / brk(), after the name filter ·
#   parts_line at the end, before the summary. selftest.sh (SPLIT) adds the parts up from that line: a test that no part
#   ran, or a file that ignores PART, is RED there.
# =============================================================================
PART=${PART:-0}; PARTS=${PARTS:-1}; PARTS_ALL=0; PARTS_MINE=0
export -n PART PARTS      # only for this file: the tests a breaks file starts must run completely
[[ "$PARTS" =~ ^[1-9][0-9]{0,2}$ && "$PART" =~ ^(0|[1-9][0-9]{0,2})$ ]] && [ "$PART" -lt "$PARTS" ] \
  || { echo "ERROR: PARTS must be 1-999 and PART 0 to PARTS-1, got PART='$PART' PARTS='$PARTS'" >&2; exit 2; }
mine() { PARTS_ALL=$((PARTS_ALL + 1)); [ $((PARTS_ALL % PARTS)) = "$PART" ] || return 1; PARTS_MINE=$((PARTS_MINE + 1)); }
parts_line() { [ "$PARTS" = 1 ] || echo "PART $PART/$PARTS: $PARTS_MINE of $PARTS_ALL"; }
