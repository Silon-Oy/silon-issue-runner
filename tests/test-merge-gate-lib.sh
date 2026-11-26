#!/usr/bin/env bash
# test-merge-gate-lib.sh — the merge gate's pure parts (lib/merge-gate.sh,
# issue #334): result parsing, severity threshold resolution, and the head-SHA /
# attempt bookkeeping read from state.jsonl's tail.
#
# Run: bash tests/test-merge-gate-lib.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$HERE/../lib/merge-gate.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not available"
  exit 0
fi

# shellcheck source=../lib/merge-gate.sh
. "$LIB"

FAIL=0
WORK=$(mktemp -d -t merge-gate-lib.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

check() { # <name> <want> <got>
  if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 — want '$2', got '$3'"; FAIL=1; fi
}

# parse_of <exit-code|-> <content> — merge_gate_parse on a fresh out file.
parse_of() {
  local rc="$1" content="$2"
  printf '%s' "$content" > "$WORK/x.out"
  if [ "$rc" = "-" ]; then
    merge_gate_parse "$WORK/x.out"
  else
    printf '%s\n' "$rc" > "$WORK/x.exit"
    merge_gate_parse "$WORK/x.out" "$WORK/x.exit"
  fi
}

# ----- parse -------------------------------------------------------------
check "clean" clean "$(parse_of 0 $'Looked at the diff.\nMERGE_GATE_RESULT: CLEAN\n')"
check "clean inside a code fence" clean "$(parse_of 0 $'ok\n```\nMERGE_GATE_RESULT: CLEAN\n```\n\n')"
check "findings" findings "$(parse_of 0 $'FINDING: high | medium | a.php:3 | SQL built by concatenation\nMERGE_GATE_RESULT: FINDINGS\n')"
check "empty output -> launch_failed" launch_failed "$(parse_of 0 '')"
check "missing out file -> launch_failed" launch_failed "$(merge_gate_parse "$WORK/nope.out")"
check "no marker -> launch_failed" launch_failed "$(parse_of 0 $'I reviewed it, looks fine.\n')"
check "marker not last -> launch_failed" launch_failed "$(parse_of 0 $'MERGE_GATE_RESULT: CLEAN\nbut then more text\n')"
check "non-zero exit -> launch_failed" launch_failed "$(parse_of 124 $'MERGE_GATE_RESULT: CLEAN\n')"
check "rc 127 -> launch_failed" launch_failed "$(parse_of 127 '')"
check "FINDINGS without a finding -> launch_failed" launch_failed "$(parse_of 0 $'MERGE_GATE_RESULT: FINDINGS\n')"
check "CLEAN with a finding -> launch_failed" launch_failed "$(parse_of 0 $'FINDING: low | low | x | y\nMERGE_GATE_RESULT: CLEAN\n')"
check "unknown severity -> launch_failed" launch_failed "$(parse_of 0 $'FINDING: severe | high | x | y\nMERGE_GATE_RESULT: FINDINGS\n')"
check "too few fields -> launch_failed" launch_failed "$(parse_of 0 $'FINDING: high | high\nMERGE_GATE_RESULT: FINDINGS\n')"
check "parse works without an exit file" clean "$(parse_of - $'MERGE_GATE_RESULT: CLEAN\n')"

printf '%s\n' 'FINDING: HIGH | High | `a.php:3` | uses a | pipe' 'FINDING: low | low |  | nit' 'MERGE_GATE_RESULT: FINDINGS' > "$WORK/f.out"
check "findings normalised" $'high|high|a.php:3|uses a | pipe\nlow|low||nit' "$(merge_gate_findings "$WORK/f.out")"

# Under the caller's pipefail, a clean output (no FINDING line) is still clean.
check "clean under pipefail" clean "$( set -o pipefail; parse_of 0 $'MERGE_GATE_RESULT: CLEAN\n')"

# ----- threshold ---------------------------------------------------------
F=$'critical|high|a|x\nhigh|low|b|y\nmedium|high|c|z\nlow|high|d|w'
check "holding at high" 2 "$(merge_gate_holding high "$F" | grep -c .)"
check "holding at medium" 3 "$(merge_gate_holding medium "$F" | grep -c .)"
check "holding at critical" 1 "$(merge_gate_holding critical "$F" | grep -c .)"
check "holding at low" 4 "$(merge_gate_holding low "$F" | grep -c .)"

check "default threshold is high" high "$(merge_gate_hold_min '' security '')"
check "machine value used without repo value" medium "$(merge_gate_hold_min '{}' security medium)"
check "repo value wins over machine value" low "$(merge_gate_hold_min '{"security":{"hold_min_severity":"low"}}' security critical)"
check "other gate's key ignored" critical "$(merge_gate_hold_min '{"other":{"hold_min_severity":"low"}}' security critical)"
check "repo value case-insensitive" medium "$(merge_gate_hold_min '{"security":{"hold_min_severity":"MEDIUM"}}' security '')"
check "unknown value fails closed to low" low "$(merge_gate_hold_min '{"security":{"hold_min_severity":"none"}}' security high 2>/dev/null)"
check "unknown machine value fails closed to low" low "$(merge_gate_hold_min '' security bogus 2>/dev/null)"
check "invalid config JSON fails closed to low" low "$(merge_gate_hold_min '{not json' security critical 2>/dev/null)"

# ----- state.jsonl bookkeeping -------------------------------------------
J="$WORK/state.jsonl"
{
  echo '{"event":"merge_gate_reviewed","data":{"gate":"security","sha":"aaa","result":"launch_failed","holding":"0"}}'
  echo '{"event":"merge_gate_reviewed","data":{"gate":"security","sha":"aaa","result":"findings","holding":"2"}}'
  echo '{"event":"merge_gate_reviewed","data":{"gate":"other","sha":"bbb","result":"clean","holding":"0"}}'
  echo '{"event":"merge_gate_fix_attempted","data":{"gate":"security","sha":"aaa","attempt":"1"}}'
  echo '{"event":"merge_gate_fix_attempted","data":{"gate":"other","sha":"bbb","attempt":"1"}}'
} > "$J"
check "last result for the head" "findings 2" "$(merge_gate_last_result "$J" security aaa)"
check "no result for another gate's head" "" "$(merge_gate_last_result "$J" security bbb)"
check "result is per gate" "clean 0" "$(merge_gate_last_result "$J" other bbb)"
check "attempts per gate" 1 "$(merge_gate_attempts "$J" security)"

# Base-keyed records (issue #341): with a base, only a review against it counts.
B="$WORK/base.jsonl"
{
  echo '{"event":"merge_gate_reviewed","data":{"gate":"semantic","sha":"aaa","result":"clean","holding":"0","base_sha":"m1"}}'
  echo '{"event":"merge_gate_reviewed","data":{"gate":"semantic","sha":"aaa","result":"findings","holding":"1","base_sha":"m2"}}'
} > "$B"
check "base-keyed result for its base" "clean 0" "$(merge_gate_last_result "$B" semantic aaa m1)"
check "base-keyed result: other base not read" "" "$(merge_gate_last_result "$B" semantic aaa m3)"
check "no base given: latest for the head" "findings 1" "$(merge_gate_last_result "$B" semantic aaa)"
check "record without base_sha does not match a base" "" "$(merge_gate_last_result "$J" security aaa m1)"
check "attempts on a missing file" 0 "$(merge_gate_attempts "$WORK/none.jsonl" security)"

# One torn line (a write cut short) must not zero the count or hide a result:
# a zeroed count would let the fix loop run past its cap.
T="$WORK/torn.jsonl"
{ cat "$J"; echo '{"event":"merge_gate_fix_attempted","data":{"gate":"secu'; } > "$T"
check "attempts survive a torn line" 1 "$(merge_gate_attempts "$T" security)"
check "result survives a torn line" "findings 2" "$(merge_gate_last_result "$T" security aaa)"

# Only the tail is read (CLAUDE.md §5.3): a record outside the window is unseen,
# which fails safe (the head is reviewed again).
for _ in $(seq 1 30); do echo '{"event":"pr_watch_skipped","data":{}}' >> "$J"; done
check "record outside the tail window is not read" "" "$(PR_WATCH_GATE_TAIL_LINES=10 merge_gate_last_result "$J" security aaa)"
check "attempts outside the tail window are not read" 0 "$(PR_WATCH_GATE_TAIL_LINES=10 merge_gate_attempts "$J" security)"

# ----- permanent trigger failures in a row (issue #370) ----------------------
F="$WORK/fails.jsonl"
perm() { echo '{"event":"pr_watch_skipped","data":{"reason":"gate_trigger_failed","kind":"permanent","gate":"'"$1"'"}}'; }
{
  perm semantic
  echo '{"event":"merge_gate_reviewed","data":{"gate":"semantic","sha":"a","result":"clean"}}'
  perm semantic
  echo '{"event":"pr_watch_skipped","data":{"reason":"gate_trigger_failed","kind":"transient","gate":"semantic"}}'
  echo '{"event":"pr_watch_skipped","data":{"pr":"5","reason":"WAIT_CI"}}'
  perm semantic
  perm security
} > "$F"
check "trigger failures: counted since the gate's last merge_gate_* event" 2 "$(merge_gate_trigger_failures "$F" semantic)"
check "trigger failures: per gate" 1 "$(merge_gate_trigger_failures "$F" security)"
echo '{"event":"merge_gate_held","data":{"gate":"semantic","reason":"x"}}' >> "$F"
check "trigger failures: a hold resets the count" 0 "$(merge_gate_trigger_failures "$F" semantic)"
{ perm semantic; echo '{"event":"pr_watch_skipped","data":{"gate":"sem'; } >> "$F"
check "trigger failures survive a torn line" 1 "$(merge_gate_trigger_failures "$F" semantic)"
check "trigger failures on a missing file" 0 "$(merge_gate_trigger_failures "$WORK/none.jsonl" semantic)"

# ----- comment formatting ------------------------------------------------
GOT=$(merge_gate_format_findings $'low|high|d|w\ncritical|high|a.php:1|x')
check "most severe first" '- **critical** (varmuus: high) `a.php:1` — x' "$(printf '%s\n' "$GOT" | head -n 1)"

# ----- finding verification (issue #474) ---------------------------------
vv() { printf '%b' "$1" > "$WORK/v.out"; merge_gate_verify_verdict "$WORK/v.out" "${2:-CONFIRMED,REFUTED,PRE_EXISTING,UNSURE}"; }
check "verdict: allowed" REFUTED "$(vv 'x\nVERIFY_RESULT: REFUTED\n')"
check "verdict: pre-existing" PRE_EXISTING "$(vv 'VERIFY_REASON: y\nVERIFY_RESULT: PRE_EXISTING\n')"
check "verdict: not in the allowed set" "" "$(vv 'VERIFY_RESULT: PRE_EXISTING\n' CONFIRMED,REFUTED,UNSURE)"
check "verdict: unknown word" "" "$(vv 'VERIFY_RESULT: MAYBE\n')"
check "verdict: CRLF" CONFIRMED "$(vv 'a\r\nVERIFY_RESULT: CONFIRMED\r\n')"
check "verdict: in a code fence, trailing blanks" REFUTED "$(vv '```\nVERIFY_RESULT: REFUTED\n```\n\n')"
check "verdict: not on the last line" "" "$(vv 'VERIFY_RESULT: REFUTED\nmore text\n')"
check "verdict: empty answer" "" "$(vv '')"
check "verdict: missing file" "" "$(merge_gate_verify_verdict "$WORK/none.out" CONFIRMED)"
check "verdict: no partial-word match" "" "$(vv 'VERIFY_RESULT: CONFIRMED,\n' CONFIRMED)"

sa() { merge_gate_verify_sets_aside "$1" && echo aside || echo kept; }
check "sets aside: REFUTED, PRE_EXISTING; keeps the rest and nothing" "aside aside kept kept kept" \
  "$(sa REFUTED) $(sa PRE_EXISTING) $(sa CONFIRMED) $(sa UNSURE) $(sa '')"

render_prompt() { shift 2; printf '%s\n' "$@" > "$WORK/rp.args"; printf 'x' > "$WORK/rp.out"; }
merge_gate_verify_render tpl "$WORK/rp.out" 'high|medium|a.sh:3|desc | with pipe' PR_NUMBER=7 >/dev/null
check "verify render: row split into the FINDING_* keys, caller's keys kept" \
  "PR_NUMBER=7 FINDING_SEVERITY=high FINDING_CONFIDENCE=medium FINDING_LOCATION=a.sh:3 FINDING_DESCRIPTION=desc | with pipe" \
  "$(tr '\n' ' ' < "$WORK/rp.args" | sed 's/ $//')"
unset -f render_prompt

vr() { printf '%b' "$1" > "$WORK/r.out"; merge_gate_verify_reason "$WORK/r.out"; }
check "reason: last line wins, pipes and CR replaced" 'b / c' "$(vr 'VERIFY_REASON: a\nVERIFY_REASON: b | c\r\nVERIFY_RESULT: REFUTED\n')"
check "reason: none" "" "$(vr 'VERIFY_RESULT: REFUTED\n')"
LONG=$(printf 'x%.0s' $(seq 1 400))
GOT=$(MERGE_GATE_VERIFY_REASON_MAX=300 vr "VERIFY_REASON: $LONG\n")
check "reason: cut to the cap" 303 "${#GOT}"

ROWS=$'REFUTED|guarded at a.sh:3|high|high|a.sh:1|x | y\nPRE_EXISTING||medium|low||z'
check "verified list: refuted with reason" $'- **high** (varmuus: high) `a.sh:1` — x | y\n  - Peruste: guarded at a.sh:3' \
  "$(merge_gate_format_verified "$ROWS" REFUTED)"
check "verified list: missing reason and location" $'- **medium** (varmuus: low) — z\n  - Peruste: tarkastaja ei antanut perustetta' \
  "$(merge_gate_format_verified "$ROWS" PRE_EXISTING)"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "merge-gate-lib: all passed" || echo "merge-gate-lib: FAILURES"
[ "$FAIL" -eq 0 ]
