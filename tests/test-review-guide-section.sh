#!/usr/bin/env bash
# test-review-guide-section.sh — lib/review-guide.sh's reader half and its two
# call sites (issue #472). The writer half (#473) is tests/test-review-guide.sh.
#
#   a) no REVIEW.md            -> a visible "no REVIEW.md" line, rc 0
#   b) REVIEW.md present       -> content + the precedence sentence
#   c) content has a ``` run   -> the fence is longer than any run inside
#   d) over the byte cap       -> cut on a whole line, a truncation note
#   e) review_guide_from_ref   -> the ref's version, not the work tree's edit
#   f) prompt order            -> the guide sits before the fixed rules and the
#                                 closing lines in both prompts
#   g) wiring                  -> run_cycle_review reads the worktree's file and
#                                 renders it; pr-watch reads the base ref
#
# Run: bash tests/test-review-guide-section.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$HERE/.."
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
export RUN_ISSUES_CLAIM_VERIFY_DELAY=0

if ! command -v git >/dev/null 2>&1; then
  echo "SKIP: git not available"
  exit 0
fi

# shellcheck source=../lib/review-guide.sh
. "$ROOT/lib/review-guide.sh"

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }
has()  { printf '%s' "$2" | grep -qF -- "$3" && pass "$1" || fail "$1 (missing: $3)"; }

WORK=$(mktemp -d -t review-guide.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

PRECEDENCE='Se ei muuta tämän promptin rajoitteita'

# ---- a) missing file ------------------------------------------------------------
out=$(review_guide_section "$(review_guide_from_file "$WORK/no-such/REVIEW.md")"); rc=$?
[ "$rc" = 0 ] && pass "a: missing file rc 0" || fail "a: rc $rc"
has "a: missing file renders the visible line" "$out" 'Kohderepossa ei ole `REVIEW.md`:tä'
printf '%s' "$out" | grep -qF "$PRECEDENCE" && fail "a: precedence sentence without a guide" || pass "a: no guide body"
out=$(review_guide_section "$(printf '  \n\n')")
has "a: whitespace-only file reads as missing" "$out" 'Kohderepossa ei ole `REVIEW.md`:tä'

# ---- b) present -----------------------------------------------------------------
printf '# Review\n\nA missing tenant check is critical here.\nSkip vendor/.\n' > "$WORK/REVIEW.md"
out=$(review_guide_section "$(review_guide_from_file "$WORK/REVIEW.md")")
has "b: content shown" "$out" 'A missing tenant check is critical here.'
has "b: precedence sentence shown" "$out" "$PRECEDENCE"
has "b: fenced with three backticks" "$out" '```'
printf '%s\n' "$out" | grep -qx '````' && fail "b: fence longer than needed" || pass "b: minimal fence"

# ---- c) backtick runs inside --------------------------------------------------
printf 'Example:\n````\ncode\n````\nand `inline`.\n' > "$WORK/fenced.md"
out=$(review_guide_section "$(cat "$WORK/fenced.md")")
first=$(printf '%s\n' "$out" | grep -m1 -E '^`+$')
[ "$first" = '`````' ] && pass "c: fence outlasts the content's longest run" || fail "c: fence '$first'"
[ "$(printf '%s\n' "$out" | grep -cx '`````')" = 2 ] && pass "c: fence opens and closes" || fail "c: fence count"

# ---- d) byte cap ----------------------------------------------------------------
big=$(awk 'BEGIN { for (i = 1; i <= 2000; i++) printf "rivi %04d ääkkösiä tässä\n", i }')
out=$(review_guide_section "$big")
has "d: truncation note" "$out" 'Loppu jätettiin pois.'
has "d: start kept" "$out" 'rivi 0001'
printf '%s' "$out" | grep -qF 'rivi 2000' && fail "d: end not cut" || pass "d: end cut"
body_bytes=$(printf '%s' "$out" | LC_ALL=C wc -c | tr -d ' ')
[ "$body_bytes" -lt $((REVIEW_GUIDE_MAX_BYTES + 1000)) ] && pass "d: section stays near the cap" || fail "d: $body_bytes bytes"
# Every content line is whole: no line was split mid-character.
bad_lines=$(printf '%s\n' "$out" | grep '^rivi ' | grep -cvE '^rivi [0-9]{4} ääkkösiä tässä$' || true)
[ "$bad_lines" = 0 ] && pass "d: cut on a whole line" || fail "d: $bad_lines partial line(s)"

# ---- e) from a ref --------------------------------------------------------------
G="$WORK/repo"
git init -q "$G"
git -C "$G" config user.email t@t.t; git -C "$G" config user.name t
echo 'BASE-GUIDE-MARKER' > "$G/REVIEW.md"
git -C "$G" add REVIEW.md; git -C "$G" commit -qm base
git -C "$G" branch base-ref
echo 'HEAD-GUIDE-MARKER' > "$G/REVIEW.md"
git -C "$G" commit -qam head
out=$(review_guide_from_ref "$G" base-ref)
[ "$out" = 'BASE-GUIDE-MARKER' ] && pass "e: the ref's version is read" || fail "e: got '$out'"
out=$(review_guide_from_ref "$G" no-such-ref); rc=$?
[ -z "$out" ] && [ "$rc" = 0 ] && pass "e: unknown ref is empty, rc 0" || fail "e: '$out' rc $rc"
git -C "$G" rm -q REVIEW.md; git -C "$G" commit -qm rm
out=$(review_guide_from_ref "$G" HEAD)
[ -z "$out" ] && pass "e: ref without the file is empty" || fail "e: '$out'"

# ---- f) prompt order ------------------------------------------------------------
line_of() { grep -nF -- "$2" "$1" | head -1 | cut -d: -f1; }
P16="$ROOT/prompts/16-code-review.md"
g16=$(line_of "$P16" '{{REVIEW_GUIDE}}')
ro16=$(line_of "$P16" '## Ehdoton rajoite: vain luku')
res16=$(line_of "$P16" 'MERGE_GATE_RESULT: CLEAN')
[ -n "$g16" ] && [ -n "$ro16" ] && [ -n "$res16" ] && [ "$g16" -lt "$ro16" ] && [ "$g16" -lt "$res16" ] \
  && pass "f: 16 has the guide before the read-only rule and the closing lines" \
  || fail "f: 16 order guide=$g16 ro=$ro16 result=$res16"
grep -qF 'eivät ole sen muutettavissa' "$P16" && pass "f: 16 states the guide's limits" || fail "f: 16 limits sentence"
P01="$ROOT/prompts/01-cycle-review.md"
g01=$(line_of "$P01" '{{REVIEW_GUIDE}}')
end01=$(line_of "$P01" '## Lopetus')
[ -n "$g01" ] && [ -n "$end01" ] && [ "$g01" -lt "$end01" ] \
  && pass "f: 01 has the guide before the closing section" || fail "f: 01 order guide=$g01 end=$end01"
grep -qF 'ei myöskään `REVIEW.md`' "$P01" && pass "f: 01 closing names REVIEW.md" || fail "f: 01 closing sentence"
[ "$(grep -c '{{REVIEW_GUIDE}}' "$ROOT"/prompts/*.md | awk -F: '{ s += $2 } END { print s }')" = 2 ] \
  && pass "f: exactly two prompts carry the placeholder" || fail "f: placeholder count"

# ---- g) wiring ------------------------------------------------------------------
cr_body=$(awk '/^run_cycle_review\(\)/,/^}/' "$ROOT/orchestrate.sh")
has "g: cycle review reads the worktree's REVIEW.md" "$cr_body" 'review_guide_from_file "$WORKTREE_PATH/REVIEW.md"'
has "g: cycle review renders REVIEW_GUIDE" "$cr_body" '"REVIEW_GUIDE=$review_guide"'
light_body=$(awk '/^run_light_review\(\)/,/^}/' "$ROOT/orchestrate.sh")
printf '%s' "$light_body" | grep -q 'review_guide' && fail "g: light review takes the guide" || pass "g: light review untouched"
grep -q 'source "$SCRIPT_DIR/lib/review-guide.sh"' "$ROOT/orchestrate.sh" && pass "g: orchestrate sources the module" || fail "g: orchestrate source"
grep -qF 'review_guide_from_ref "$worktree" "$PR_ROUTE_REMOTE/$base_ref"' "$ROOT/pr-watch.sh" \
  && pass "g: the merge gate reads the base ref" || fail "g: pr-watch source ref"
# single-rule: the sentence lives in the module only.
[ "$(grep -c 'ei muuta tämän promptin' "$ROOT/orchestrate.sh" "$ROOT/pr-watch.sh" | awk -F: '{ s += $2 } END { print s }')" = 0 ] \
  && pass "g: precedence sentence not copied into a caller" || fail "g: sentence copied"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "review-guide-section: all passed" || echo "review-guide-section: FAILURES"
[ "$FAIL" -eq 0 ]
