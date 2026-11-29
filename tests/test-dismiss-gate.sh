#!/usr/bin/env bash
# test-dismiss-gate.sh — the auto review gate's DISMISS decision (issue #481).
#
# A cycle review that shows an audit finding to be a false positive returns
# DISMISS; the orchestrator closes the issue as not planned without a human —
# but ONLY when the issue body carries a finding marker (server-state-guard),
# and only after the close holds (atomic-write). Three cases, each a full
# `start` run through S0..S7 with gh and claude mocked:
#
#   A  marker in the body  → exit 16, PATCH state_reason=not_planned, a comment
#                            with no awaiting-answer marker, no needs-human,
#                            run.json cancelled/finding_dismissed
#   B  no marker           → exit 4 + needs-human, no PATCH (BLOCKER path)
#   C  the close fails     → exit 4 + needs-human, run.json not dismissed
#
# Run: bash tests/test-dismiss-gate.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
export RUN_ISSUES_CLAIM_VERIFY_DELAY=0
ORCH="$HERE/../orchestrate.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not available"
  exit 0
fi

WORK=$(mktemp -d -t dismiss-gate.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

FAIL=0
bad() { echo "FAIL: $1 — $2"; FAIL=1; }

# --- real bare origin + clone with origin/HEAD (so S4 worktree resolves) -----
ORIGIN="$WORK/origin.git"
SRC="$WORK/src"
git init -q --bare "$ORIGIN"
git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
git init -q "$SRC"
git -C "$SRC" symbolic-ref HEAD refs/heads/main
(
  cd "$SRC"
  git config user.email t@t.t; git config user.name t
  git remote add origin "$ORIGIN"
  echo "v0" > f.txt; git add f.txt; git commit -qm init
  git push -q origin main
)
REPO="$WORK/repo"
git clone -q "$ORIGIN" "$REPO"
git -C "$REPO" remote set-head origin main

BIN="$WORK/bin"
mkdir -p "$BIN"

# gh mock. The issue body comes from $WORK/body; $WORK/fail-close makes the
# close PATCH fail. Comment bodies posted through the API are kept, numbered.
GH_LOG="$WORK/gh-calls.log"
cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
echo "\$*" >> "$GH_LOG"
case "\$*" in
  *"dependencies/blocked_by"*) echo "0" ;;
  *"issue view"*"--json labels"*) echo "0" ;;
  *"issue view"*"--json assignees"*) echo "testbot" ;;
  *"issue view"*)
    jq -nc --rawfile b "$WORK/body" \
      '{title:"Tietoturva (high): gitleaks",body:\$b,labels:[],author:{login:"x"},comments:[]}' ;;
  *"api user"*) echo "testbot" ;;
  *"--jq .state") echo "open" ;;
  *"--method POST"*"/comments"*)
    for a in "\$@"; do
      case "\$a" in body=*) printf '%s' "\${a#body=}" > "$WORK/api-comment.\$\$.\$RANDOM" ;; esac
    done ;;
  *"--method PATCH"*"state=closed"*)
    [ -f "$WORK/fail-close" ] && { echo "HTTP 403: forbidden" >&2; exit 1; } ;;
  *"issue comment"*"--body-file -"*) cat >/dev/null 2>&1 || true ;;
  *) : ;;
esac
exit 0
SH
chmod +x "$BIN/gh"

cat > "$BIN/claude" <<'SH'
#!/usr/bin/env bash
echo "χ: the value is built at run time from a test fixture; history only."
echo "CYCLE_REVIEW_DECISION: DISMISS"
SH
chmod +x "$BIN/claude"

run_case() { # <issue-num> → sets RC, RD
  : > "$GH_LOG"
  rm -f "$WORK"/api-comment.*
  RC=0
  ( cd "$REPO" && \
    PATH="$BIN:$PATH" \
    RUN_ISSUES_AUTO=1 RUN_ISSUES_REVIEW_GATE=auto \
    RUN_ISSUES_CLAUDE_CMD="$BIN/claude" \
    RUN_ISSUES_LOCK_ROOT="$WORK/locks" \
    "$ORCH" "$REPO" "$1" ) > "$WORK/out.$1" 2>&1 || RC=$?
  RD=$(ls -d "$REPO"/.claude/run-issues/*-issue-"$1" 2>/dev/null | tail -1)
  # A dismissed run is torn down (cleanup-run.sh archives it).
  [ -n "$RD" ] || RD=$(ls -d "$REPO"/.claude/run-issues-archive/*-issue-"$1" 2>/dev/null | tail -1)
}

MARKER='<!-- run-issues:finding kind=security fp=801c13ea614ba619 -->'

# --- A: a finding issue is closed as not planned ------------------------------
printf '## Tavoite\n\nKorjaa löydös.\n\n%s\n' "$MARKER" > "$WORK/body"
rm -f "$WORK/fail-close"
run_case 481
[ "$RC" = 16 ] || { bad A "exit $RC, want 16"; tail -20 "$WORK/out.481"; }
grep -q -- '--method PATCH .*issues/481 -f state=closed -f state_reason=not_planned' "$GH_LOG" \
  || bad A "no PATCH state_reason=not_planned"
COMMENT=$(cat "$WORK"/api-comment.* 2>/dev/null)
[ -n "$COMMENT" ] || bad A "no closing comment"
grep -q 'not planned' <<<"$COMMENT" || bad A "comment does not say why it was closed"
grep -q 'the value is built at run time' <<<"$COMMENT" || bad A "comment lacks the cycle review's reasoning"
grep -q 'awaiting-answer' <<<"$COMMENT" && bad A "comment carries an awaiting-answer marker"
grep -qF 'labels[]=needs-human' "$GH_LOG" && bad A "needs-human label attempted"
if [ -n "$RD" ] && [ -f "$RD/run.json" ]; then
  [ "$(jq -r '.status + "/" + .blocked_reason' "$RD/run.json")" = "cancelled/finding_dismissed" ] \
    || bad A "run.json $(jq -c '{status, blocked_reason}' "$RD/run.json")"
else
  bad A "run.json not found (live or archived)"
fi
[ -d "$REPO/.claude/worktrees" ] && ls "$REPO/.claude/worktrees" | grep -q 'issue-481' \
  && bad A "worktree left behind"
[ "$FAIL" = 0 ] && echo "PASS A: finding issue → closed not planned, exit 16, no needs-human"

# --- B: an issue without the marker is never closed --------------------------
F0=$FAIL
printf '## Tavoite\n\nIhmisen kirjoittama issue.\n' > "$WORK/body"
run_case 482
[ "$RC" = 4 ] || { bad B "exit $RC, want 4"; tail -20 "$WORK/out.482"; }
grep -q 'state=closed' "$GH_LOG" && bad B "a marker-less issue was closed"
grep -qF 'labels[]=needs-human' "$GH_LOG" || bad B "needs-human not attempted"
[ -n "$RD" ] && jq -e '.status == "blocked"' "$RD/run.json" >/dev/null || bad B "run not blocked"
grep -q 'dismiss_rejected' "$RD/state.jsonl" 2>/dev/null || bad B "dismiss_rejected not recorded"
[ "$FAIL" = "$F0" ] && echo "PASS B: no finding marker → BLOCKER, exit 4, nothing closed"

# --- C: a failed close stays on the BLOCKER path ------------------------------
F0=$FAIL
printf '%s\n' "$MARKER" > "$WORK/body"
touch "$WORK/fail-close"
run_case 483
[ "$RC" = 4 ] || { bad C "exit $RC, want 4"; tail -20 "$WORK/out.483"; }
grep -qF 'labels[]=needs-human' "$GH_LOG" || bad C "needs-human not attempted"
if [ -n "$RD" ] && [ -f "$RD/run.json" ]; then
  jq -e '.status == "blocked" and .blocked_reason != "finding_dismissed"' "$RD/run.json" >/dev/null \
    || bad C "run.json $(jq -c '{status, blocked_reason}' "$RD/run.json")"
  grep -q 'dismiss_close_failed' "$RD/state.jsonl" || bad C "dismiss_close_failed not recorded"
else
  bad C "run.json not found"
fi
[ "$FAIL" = "$F0" ] && echo "PASS C: failed close → BLOCKER, exit 4, not finalized as dismissed"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "dismiss-gate: all passed" || echo "dismiss-gate: FAILURES"
[ "$FAIL" -eq 0 ]
