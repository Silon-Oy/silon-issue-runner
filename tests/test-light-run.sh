#!/usr/bin/env bash
# test-light-run.sh — the light-run label routes S6 through the light review
# (issue #312).
#
# Drives a full `start` run through S0..S6 with the INTERACTIVE review gate, so
# the run stops (exit 10) right after S6 with run.json and state.jsonl written:
#   - real bare origin + clone with origin/HEAD (so S4 create_worktree succeeds),
#   - gh mocked (issue lookup with a per-case label set, S2b, S2c, claim verify),
#   - claude mocked: it tells the light prompt from the full one by the decision
#     line each prompt asks for, records which one ran plus its --model, and
#     answers the light one with a per-case decision.
# No network, no real agent (CLAUDE.md §5.5).
#
# Cases:
#   (a) no label -> only the full review runs, no light_* events, run_path=standard.
#   (b) light-run + LIGHT -> only the light review runs, under the LIGHT_REVIEW
#       phase model; its output becomes 01-cycle-review.out; decision PROCEED;
#       run_path=light.
#   (c) light-run + ESCALATE -> light then full review in the same run;
#       light_review_escalated reason=escalate; run_path=light_escalated.
#   (d) light-run + no decision line -> escalates (reason=no_decision).
#   (e) the light-run routing is decided only inside S6, from issue_run_path —
#       S9 evolution has no branch on it, so no label can skip evolution, and
#       the orchestrator never reads a run-path label itself (issue #435).
#   (f) heavy-run -> S6 keeps run_path=heavy. current_run_path reads run.json
#       first, so a run_path S6 overwrote with another value made a --restart or
#       --continue forget the heavy path.
#
# Run: bash tests/test-light-run.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
export RUN_ISSUES_CLAIM_VERIFY_DELAY=0
ORCH="$HERE/../orchestrate.sh"

WORK=$(mktemp -d -t light-run.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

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

BIN="$WORK/bin"
mkdir -p "$BIN"
LABELS_FILE="$WORK/labels.json"     # per case: the issue's label array
LIGHT_ANSWER="$WORK/light-answer"   # per case: the light review's last line
CALLS="$WORK/claude-calls.log"      # one line per agent call: <kind> model=<m>

cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in
  *"dependencies/blocked_by"*) echo "0" ;;
  *"issue view"*"--json labels"*) echo "0" ;;
  *"issue view"*"--json assignees"*) echo "testbot" ;;
  *"issue view"*) printf '{"title":"Small fix","body":"b","labels":%s,"author":{"login":"x"},"comments":[]}\n' "\$(cat "$LABELS_FILE")" ;;
  *"api user"*) echo "testbot" ;;
  *"issue comment"*"--body-file -"*) cat >/dev/null 2>&1 || true ;;
  *) : ;;
esac
exit 0
SH
chmod +x "$BIN/gh"

cat > "$BIN/claude" <<SH
#!/usr/bin/env bash
model="" prompt=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    --model) model="\$2"; shift ;;
    -p) prompt="\$2"; shift ;;
  esac
  shift
done
if printf '%s' "\$prompt" | grep -q 'LIGHT_REVIEW_DECISION'; then
  echo "light model=\$model" >> "$CALLS"
  echo "light review reasoning"
  cat "$LIGHT_ANSWER"
else
  echo "full model=\$model" >> "$CALLS"
  echo "full review reasoning"
  echo "CYCLE_REVIEW_DECISION: PROCEED"
fi
SH
chmod +x "$BIN/claude"

# run_case <name> <labels-json> <light-answer> — fresh clone, one start run.
# Sets RC and RD (the run dir).
run_case() {
  local name="$1"
  printf '%s' "$2" > "$LABELS_FILE"
  printf '%s\n' "$3" > "$LIGHT_ANSWER"
  : > "$CALLS"
  local repo="$WORK/repo-$name"
  git clone -q "$ORIGIN" "$repo"
  git -C "$repo" remote set-head origin main
  RC=0
  ( cd "$repo" && \
    PATH="$BIN:$PATH" \
    RUN_ISSUES_AUTO=1 RUN_ISSUES_REVIEW_GATE=interactive \
    RUN_ISSUES_CLAUDE_CMD="$BIN/claude" \
    RUN_ISSUES_CLAUDE_MODEL=opus RUN_ISSUES_CLAUDE_MODEL_LIGHT_REVIEW=haiku \
    RUN_ISSUES_LOCK_ROOT="$WORK/locks-$name" \
    RUN_ISSUES_ENV_FILE="$WORK/no-such-env" \
    "$ORCH" "$repo" 312 ) >"$WORK/out-$name.txt" 2>&1 || RC=$?
  RD=$(ls -d "$repo"/.claude/run-issues/*-issue-312 2>/dev/null | tail -1)
}

events() { jq -r '.event' "$RD/state.jsonl" 2>/dev/null; }
rj()     { jq -r "$1" "$RD/run.json" 2>/dev/null; }

# (a)
run_case a '[]' 'LIGHT_REVIEW_DECISION: LIGHT'
if [ "$RC" = 10 ] && [ "$(cat "$CALLS")" = "full model=opus" ] \
   && ! events | grep -q '^light_review' \
   && [ "$(rj .run_path)" = standard ] && [ "$(rj .cycle_review_decision)" = PROCEED ] \
   && [ ! -e "$RD/01-cycle-review-light.out" ]; then
  ok a "no label -> full review only, run_path=standard"
else
  bad a "rc=$RC calls='$(tr '\n' ' ' < "$CALLS")' run_path='$(rj .run_path)' events='$(events | tr '\n' ' ')'"
fi

# (b)
run_case b '[{"name":"light-run"}]' 'LIGHT_REVIEW_DECISION: LIGHT'
if [ "$RC" = 10 ] && [ "$(cat "$CALLS")" = "light model=haiku" ] \
   && [ "$(rj .run_path)" = light ] && [ "$(rj .cycle_review_decision)" = PROCEED ] \
   && [ "$(rj .light_review_decision)" = LIGHT ] \
   && cmp -s "$RD/01-cycle-review-light.out" "$RD/01-cycle-review.out" \
   && ! events | grep -q '^light_review_escalated'; then
  ok b "light-run + LIGHT -> light review only, LIGHT_REVIEW model, run_path=light"
else
  bad b "rc=$RC calls='$(tr '\n' ' ' < "$CALLS")' run_path='$(rj .run_path)' decision='$(rj .cycle_review_decision)'"
fi

# (c)
run_case c '[{"name":"light-run"}]' 'LIGHT_REVIEW_DECISION: ESCALATE'
CALLS_C=$(tr '\n' ' ' < "$CALLS")
ESC=$(jq -r 'select(.event == "light_review_escalated") | .data.reason' "$RD/state.jsonl" 2>/dev/null)
if [ "$RC" = 10 ] && [ "$CALLS_C" = "light model=haiku full model=opus " ] \
   && [ "$ESC" = escalate ] && [ "$(rj .run_path)" = light_escalated ] \
   && [ "$(rj .cycle_review_decision)" = PROCEED ] \
   && grep -q 'full review reasoning' "$RD/01-cycle-review.out"; then
  ok c "ESCALATE -> full review in the same run, event + run_path=light_escalated"
else
  bad c "rc=$RC calls='$CALLS_C' reason='$ESC' run_path='$(rj .run_path)'"
fi

# (d)
run_case d '[{"name":"light-run"}]' ''
ESC=$(jq -r 'select(.event == "light_review_escalated") | .data.reason' "$RD/state.jsonl" 2>/dev/null)
if [ "$RC" = 10 ] && [ "$(tr '\n' ' ' < "$CALLS")" = "light model=haiku full model=opus " ] \
   && [ "$ESC" = no_decision ] && [ "$(rj .run_path)" = light_escalated ]; then
  ok d "no decision line -> escalates (fail toward the full review)"
else
  bad d "rc=$RC calls='$(tr '\n' ' ' < "$CALLS")' reason='$ESC'"
fi

# (e) The light routing branch and the light label constant appear only inside
# S6, and the orchestrator never reads a run-path label itself: the one reader
# is lib/issue.sh's issue_run_path (single-rule, issue #435).
OUTSIDE=$(awk '
  /^[a-z_]+\(\) *\{/ { fn = $1 }
  (/RUN_PATH_LIGHT_LABEL/ || /= "light"/) && fn != "run_cycle_review()" { print NR": "$0 }
' "$ORCH")
INSIDE=$(awk '
  /^[a-z_]+\(\) *\{/ { fn = $1 }
  fn == "run_cycle_review()" && /issue_run_path/ { n++ }
  fn == "run_cycle_review()" && /= "light"/ { m++ }
  END { print (n > 0 && m > 0) ? "yes" : "no" }
' "$ORCH")
OWN_READ=$(grep -nE 'issue_json_has_label|light-run"|heavy-run"' "$ORCH" | grep -v '^[0-9]*: *#' || true)
if [ -z "$OUTSIDE" ] && [ "$INSIDE" = yes ] && [ -z "$OWN_READ" ]; then
  ok e "light routing decided only in run_cycle_review via issue_run_path (no evolution bypass)"
else
  bad e "outside S6: '$OUTSIDE' inside=$INSIDE own label reads: '$OWN_READ'"
fi

# (f)
run_case f '[{"name":"heavy-run"}]' ''
if [ "$RC" = 10 ] && [ "$(rj .run_path)" = heavy ]; then
  ok f "heavy-run -> run_path stays heavy through S6"
else
  bad f "rc=$RC run_path='$(rj .run_path)'"
fi

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "light-run: all passed" || echo "light-run: FAILURES"
[ "$FAIL" -eq 0 ]
