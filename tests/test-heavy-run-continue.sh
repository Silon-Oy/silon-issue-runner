#!/usr/bin/env bash
# test-heavy-run-continue.sh — a heavy-run keeps its run path across a
# clarification stop and a --continue in a new process (issue #435).
#
# The first S6 pass used to record run_path=default for every issue without
# light-run, heavy ones included. The process that wrote it still held heavy in
# its RUN_PATH cache, but a --continue starts a new process that reads run.json
# — so the PR lost its heavy-run handling (the review merge gate note and the
# review guide in the body) and the diagnosis gate was skipped.
#
# Round 1 drives a real `start` run through S0..S6 (bare origin + clone, like
# test-light-run.sh) whose full review asks for clarification -> exit 11.
# Round 2 answers the marker and runs `--continue` as a new process through
# Phase B with git shimmed (like test-heavy-run.sh).
#
# Cases:
#   (a) heavy-run: round 1 records run_path=heavy; after --continue run_path is
#       still heavy and the PR body carries the heavy-run sections. The PR gets
#       the issue's auto-merge like any other: a heavy-run PR is held by the PR
#       watcher's review merge gate, not by manual-merge.
#   (b) heavy-run + light-run: S6 runs no light review (heavy wins, the one
#       classifier is issue_run_path) and records run_path=heavy.
#
# No network, no real agent (CLAUDE.md §5.5).
#
# Run: bash tests/test-heavy-run-continue.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
export RUN_ISSUES_CLAIM_VERIFY_DELAY=0
ORCH="$HERE/../orchestrate.sh"
ISSUE_LIB="$HERE/../lib/issue.sh"

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

WORK=$(mktemp -d -t heavy-run-continue.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
mkdir -p "$HOME"

FAIL=0
ok()  { echo "PASS ($1) $2"; }
bad() { echo "FAIL ($1) $2"; FAIL=1; }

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

BIN="$WORK/bin"          # round 1: gh + claude shims, real git
BIN2="$WORK/bin2"        # round 2: adds a git shim in front
mkdir -p "$BIN" "$BIN2"
LABELS_FILE="$WORK/labels.json"     # per case: the issue's label array
COMMENTS_FILE="$WORK/comments.json" # per round: the issue's comment array
MODE_FILE="$WORK/claude-mode"       # clarify | proceed
CALLS="$WORK/claude-calls.log"
GH_LOG="$WORK/gh-calls.log"

cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
echo "\$*" >> "$GH_LOG"
case "\$*" in
  *"dependencies/blocked_by"*) echo "0" ;;
  *"collaborators/"*"/permission"*) echo write ;;
  *"issue view"*"--json labels"*) echo "0" ;;
  *"issue view"*"--json assignees"*) echo "testbot" ;;
  *"issue view"*) printf '{"title":"Heavy fix","body":"b","labels":%s,"author":{"login":"maintainer"},"comments":%s}\n' \
                    "\$(cat "$LABELS_FILE")" "\$(cat "$COMMENTS_FILE")" ;;
  *"api user"*) echo "testbot" ;;
  *"pr create"*) echo "https://github.com/acme/widgets/pull/42" ;;
  *"--body-file -"*) cat >/dev/null 2>&1 || true ;;
  *) : ;;
esac
exit 0
SH
chmod +x "$BIN/gh"

cat > "$BIN/claude" <<SH
#!/usr/bin/env bash
prompt=""
while [ \$# -gt 0 ]; do
  case "\$1" in -p) prompt="\$2"; shift ;; esac
  shift
done
if printf '%s' "\$prompt" | grep -q 'LIGHT_REVIEW_DECISION'; then
  echo "light" >> "$CALLS"
  echo "LIGHT_REVIEW_DECISION: LIGHT"
  exit 0
fi
echo "agent" >> "$CALLS"
if [ "\$(cat "$MODE_FILE")" = clarify ]; then
  echo "Which store?"
  echo "CYCLE_REVIEW_DECISION: NEEDS_CLARIFICATION"
else
  echo "HEAVY_RUN_KIND: NOT_BUG"
  echo "CYCLE_REVIEW_DECISION: PROCEED"
  echo "IMPLEMENTER_RESULT: SUCCESS"
  echo "EVOLUTION_RESULT: CLEAN"
fi
SH
chmod +x "$BIN/claude"

printf '#!/usr/bin/env bash\nexit 0\n' > "$BIN2/git"
chmod +x "$BIN2/git"

# round1 <name> <labels-json> — fresh clone, one start run that stops for
# clarification. Sets RC, REPO and RD.
round1() {
  local name="$1"
  printf '%s' "$2" > "$LABELS_FILE"
  echo '[]' > "$COMMENTS_FILE"
  echo clarify > "$MODE_FILE"
  : > "$CALLS"; : > "$GH_LOG"
  REPO="$WORK/repo-$name"
  git clone -q "$ORIGIN" "$REPO"
  git -C "$REPO" remote set-head origin main
  RC=0
  ( cd "$REPO" && \
    PATH="$BIN:$PATH" \
    RUN_ISSUES_AUTO=1 RUN_ISSUES_REVIEW_GATE=auto \
    RUN_ISSUES_CLAUDE_CMD="$BIN/claude" \
    RUN_ISSUES_LOCK_ROOT="$WORK/locks-$name" \
    "$ORCH" "$REPO" 435 ) >"$WORK/out1-$name.txt" 2>&1 || RC=$?
  RD=$(ls -d "$REPO"/.claude/run-issues/*-issue-435 2>/dev/null | tail -1)
}

# round2 <name> — answer the newest marker, then --continue in a new process.
round2() {
  local name="$1" rid marker
  rid=$(basename "$RD")
  marker=$(bash -c '. "$1"; build_marker "$2" 435 "2026-10-30T10:00:00Z" 0' _ "$ISSUE_LIB" "$rid")
  jq -n --arg m "$marker" '[
    { author:{login:"testbot"},    createdAt:"2026-10-30T10:00:00Z", body:($m+"\n## tarkennus") },
    { author:{login:"maintainer"}, createdAt:"2026-10-30T10:05:00Z", body:"Use Postgres." }
  ]' > "$COMMENTS_FILE"
  echo proceed > "$MODE_FILE"
  : > "$GH_LOG"
  RC=0
  ( cd "$REPO" && \
    PATH="$BIN2:$BIN:$PATH" \
    RUN_ISSUES_AUTO=1 RUN_ISSUES_REVIEW_GATE=auto \
    RUN_ISSUES_CLAUDE_CMD="$BIN/claude" \
    RUN_ISSUES_LOCK_ROOT="$WORK/locks-$name" \
    RUN_ISSUES_MAX_CLARIFICATIONS=3 \
    "$ORCH" --continue "$RD" ) >"$WORK/out2-$name.txt" 2>&1 || RC=$?
}

rj() { jq -r "$1" "$RD/run.json" 2>/dev/null; }

# === (a) heavy-run across --continue =======================================
round1 a '[{"name":"auto-run"},{"name":"auto-merge"},{"name":"heavy-run"}]'
if [ "$RC" = 11 ] && [ "$(rj .status)" = awaiting_clarification ] \
   && [ "$(rj .run_path)" = heavy ]; then
  ok a1 "clarification stop records run_path=heavy"
else
  bad a1 "rc=$RC status='$(rj .status)' run_path='$(rj .run_path)'"
  tail -5 "$WORK/out1-a.txt"
fi

round2 a
if [ "$RC" = 0 ] && [ "$(rj .run_path)" = heavy ] \
   && grep -qF '**heavy-run:**' "$RD/pr-body.md" \
   && grep -qF 'Katselmointiohje' "$RD/pr-body.md" \
   && grep -qF 'labels[]=auto-merge' "$GH_LOG" \
   && ! grep -qF 'labels[]=manual-merge' "$GH_LOG" \
   && grep -q 'pr create' "$GH_LOG"; then
  ok a2 "--continue in a new process -> heavy-run PR body, auto-merge, run_path=heavy"
else
  bad a2 "rc=$RC run_path='$(rj .run_path)' merge labels: $(grep -oE 'labels\[\]=(manual|auto)-merge' "$GH_LOG" | tr '\n' ' ')"
  tail -8 "$WORK/out2-a.txt"
fi

# === (b) heavy-run + light-run: heavy wins in S6 ===========================
round1 b '[{"name":"auto-run"},{"name":"heavy-run"},{"name":"light-run"}]'
if [ "$RC" = 11 ] && [ "$(rj .run_path)" = heavy ] \
   && ! grep -q '^light' "$CALLS" && [ ! -e "$RD/01-cycle-review-light.out" ]; then
  ok b "heavy + light labels -> no light review, run_path=heavy"
else
  bad b "rc=$RC run_path='$(rj .run_path)' calls='$(tr '\n' ' ' < "$CALLS")'"
fi

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "heavy-run-continue: all passed" || echo "heavy-run-continue: FAILURES"
[ "$FAIL" -eq 0 ]
