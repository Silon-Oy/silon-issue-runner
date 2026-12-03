#!/usr/bin/env bash
# test-pr-body-fence.sh — an agent's output embedded in the PR body cannot
# swallow the closing keyword (issue #502).
#
# A heavy-run cycle review carried its own ```js block. The PR body wrapped it in
# a fixed ``` fence, the fences paired up wrongly, the last block never closed,
# and `Closes #N` at the end of the body sat inside it: GitHub linked no issue.
#
#   a) markdown_fence            -> a fence longer than the content's longest
#                                   backtick run, at least three long
#   b) review_guide_section      -> uses the same function (single-rule)
#   c) PR body, nested ```js and an odd number of fences in the cycle review
#                                -> `Closes #N` outside every code block, before
#                                   the first embedded output, exactly once; the
#                                   body's fences balance
#
# (c) drives orchestrate.sh in resume mode (PROCEED) exactly like
# test-coding-standard-adoption.sh: it jumps to phase_b/S10 with claude, git and
# gh shimmed, and reads $RD/pr-body.md from disk.
#
# Run: bash tests/test-pr-body-fence.sh   (exit 0 = all pass)

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
export RUN_ISSUES_CLAIM_VERIFY_DELAY=0
ROOT="$(cd "$HERE/.." && pwd)"
ORCH="$ROOT/orchestrate.sh"

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

# shellcheck source=../lib/markdown-fence.sh
. "$ROOT/lib/markdown-fence.sh"

# === (a) markdown_fence ====================================================
check_fence() {
  local label="$1" content="$2" want="$3" got
  got=$(markdown_fence "$content")
  [ "$got" = "$want" ] && pass "(a) $label" || fail "(a) $label: want '$want', got '$got'"
}
check_fence "empty content"           ""                                   '```'
check_fence "no backticks"            "plain text"                         '```'
check_fence "inline code"             'use `x` here'                       '```'
check_fence "a double run"            'a ``b`` c'                          '```'
check_fence "a nested fence"          $'text\n```js\nx()\n```'             '````'
check_fence "longest run wins"        $'```\n`````\n````'                  '``````'
check_fence "run mid-line"            'see ````` here'                     '``````'

# markdown_open_fence: the closer for a block the content leaves open.
check_open() {
  local label="$1" content="$2" want="$3" got
  got=$(markdown_open_fence "$content")
  [ "$got" = "$want" ] && pass "(a) open: $label" || fail "(a) open: $label: want '$want', got '$got'"
}
check_open "balanced"                 $'a\n```js\nx\n```\nb'               ''
check_open "unclosed backtick block"  $'a\n````js\nx\n```'                 '````'
check_open "orphan closer opens"      $'x()\n```\nClosing words'           '```'
check_open "tilde block"              $'~~~\nx'                              '~~~'
check_open "inline run is no fence"   'see ``` inline'                      ''

# === (b) review_guide_section uses the same function =======================
# shellcheck source=../lib/review-guide.sh
. "$ROOT/lib/review-guide.sh"
SECTION=$(review_guide_section $'guide\n`````\nend')
printf '%s\n' "$SECTION" | grep -qx '``````' \
  && pass "(b) review_guide_section fences past a five-backtick run" \
  || fail "(b) review_guide_section did not pick the longer fence"
# One awk loop measures backtick runs, in one file.
RUNS=$(grep -l 'while (match(s, /`+/))' "$ROOT"/lib/*.sh "$ROOT"/*.sh 2>/dev/null)
[ "$RUNS" = "$ROOT/lib/markdown-fence.sh" ] \
  && pass "(b) the fence measurement lives only in lib/markdown-fence.sh" \
  || fail "(b) fence measurement found in: ${RUNS:-<nowhere>}"

# === (c) PR body ===========================================================
WORK=$(mktemp -d -t pr-body-fence.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

REPO="$WORK/repo"
git -C "$WORK" init -q "repo"
WORKTREE="$WORK/worktree"
mkdir -p "$WORKTREE/.claude"

BIN="$WORK/bin"
mkdir -p "$BIN"
cat > "$BIN/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "pr" ] && [ "$2" = "create" ]; then
  echo "https://github.com/acme/widgets/pull/42"
fi
exit 0
EOF
cat > "$BIN/git" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$BIN/claude" <<'EOF'
#!/usr/bin/env bash
echo "IMPLEMENTER_RESULT: SUCCESS"
echo "EVOLUTION_RESULT: OK"
EOF
chmod +x "$BIN/gh" "$BIN/git" "$BIN/claude"

# shellcheck source=../lib/state.sh
. "$ROOT/lib/state.sh"

RID="20261203-1000-issue-502"
RD="$REPO/.claude/run-issues/$RID"
state_init "$RD" "$RID" "$REPO" "502"
state_set "$RD" "branch" "auto-run/issue-502-x"
state_set "$RD" "worktree_path" "$WORKTREE"
state_set "$RD" "cycle_review_decision" "PROCEED"
printf '{"title":"t","body":"b","comments":[],"labels":[]}\n' > "$RD/issue.json"
# Three fence lines: a stray bare opener nobody closes, then a nested ```js
# block. Under a fixed ``` fence the stray line closes the wrapper, ```js opens,
# its own closer ends it, and the wrapper's closer opens a block that runs to
# the end of the body.
cat > "$RD/01-cycle-review.out" <<'EOF'
## Kevyt tarkistus

A stray fence, never closed:

```
const x = 1;

```js
const y = 2;
```
CYCLE_REVIEW_DECISION: PROCEED
EOF

( cd "$REPO" && \
  PATH="$BIN:$PATH" \
  RUN_ISSUES_AUTO=1 RUN_ISSUES_REVIEW_GATE=auto \
  RUN_ISSUES_CLAUDE_CMD="$BIN/claude" \
  RUN_ISSUES_LOCK_ROOT="$WORK/locks" \
  "$ORCH" --resume "$RD" --decision PROCEED ) >/dev/null 2>&1

BODY="$RD/pr-body.md"
if [ ! -f "$BODY" ]; then
  fail "(c) pr-body.md was never written"
else
  grep -qF 'const x = 1;' "$BODY" \
    || fail "(c) the cycle review output did not reach the body"
  # CommonMark fence state, line by line: a block opens on a line of 3+
  # backticks (up to three spaces of indent, an info string allowed) and closes
  # only on a bare line of at least as many backticks. Prints each line number
  # outside any block whose text is `Closes #502`, and the state at the end.
  STATE=$(awk '
    { line = $0; sub(/^ {0,3}/, "", line)
      if (open == 0) {
        if (match(line, /^```+/)) { open = RLENGTH; next }
        if (line == "Closes #502") print "outside " NR
      } else {
        if (match(line, /^```+[ \t]*$/)) {
          run = line; sub(/[ \t]*$/, "", run)
          if (length(run) >= open) open = 0
        }
      }
    }
    END { print "open " open + 0 }' "$BODY")
  printf '%s\n' "$STATE" | grep -q '^outside ' \
    && pass "(c) Closes #502 sits outside every code block" \
    || { fail "(c) Closes #502 is inside a code block"; sed 's/^/      /' "$BODY"; }
  printf '%s\n' "$STATE" | grep -qx 'open 0' \
    && pass "(c) the body ends with no code block left open" \
    || fail "(c) the body ends inside a code block"
  [ "$(grep -cx 'Closes #502' "$BODY")" = 1 ] \
    && pass "(c) the closing keyword appears exactly once" \
    || fail "(c) the closing keyword does not appear exactly once"
  closes=$(grep -nx 'Closes #502' "$BODY" | head -1 | cut -d: -f1)
  cr=$(grep -nF '## Cycle review' "$BODY" | head -1 | cut -d: -f1)
  [ -n "$closes" ] && [ -n "$cr" ] && [ "$closes" -lt "$cr" ] \
    && pass "(c) the closing keyword precedes the embedded outputs" \
    || fail "(c) the closing keyword is not before the cycle review"
fi

exit "$FAIL"
