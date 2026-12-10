#!/usr/bin/env bash
# test-pr-watch-ci-repair.sh — P5b AI CI-repair path (issue #25).
#
# Mirrors the conflict-resolution tests but for a RED CI: a labelled, mergeable
# PR whose required check failed (mergeStateStatus BLOCKED) => pr_decide returns
# FIX_CI when repair is ON. Three scenarios, each with a mocked `gh` payload and
# a mocked claude agent — no network, SKIP if jq is unavailable:
#
#   A) success   — agent commits a fix, CI revalidates GREEN => merge, exit 0.
#   B) cap       — the run-dir already records one pr_ci_repair_attempted and
#                  PR_WATCH_MAX_CI_REPAIRS=1, so the attempt cap is spent: the PR
#                  is handed to a human WITHOUT invoking the agent, exit 8.
#   C) handover  — agent commits a fix but CI stays RED on revalidation => PR
#                  handed to a human (needs-human label + comment), exit 8.
#   D) no commit — a failed attempt: handover, no push, no revalidation.
#   E) revert    — the fix removes / rewrites a production line the run's own
#                  implementation added: handover BEFORE any push, exit 8, even
#                  though the agent says FIXED; the branch is put back and the
#                  rejected commit parked under a ref (issue #482).
#   F) AC        — the agent reports CI_REPAIR_RESULT: AC_CONFLICT, with and
#                  without a commit: handover, nothing pushed, exit 8 (#482).
#   G) prompt    — the run's issue.json criteria section ("Hyväksymiskriteerit")
#                  reaches the rendered prompt; without one the default text does.
#
# The fixture's implementation commit adds a production file (app.txt) and a
# buggy test (tests/f.test.sh). A test-only fix plus a pure production addition
# (A, C) passes the revert gate unchanged.
#
# Runs use a FOREIGN host so P9 local cleanup is skipped and the run-dir +
# state.jsonl survive for assertions (the merge itself is host-independent).
#
# Run: bash tests/test-pr-watch-ci-repair.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=pr-held-assert.sh
. "$HERE/pr-held-assert.sh"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
# Hermetic: the watcher's tick log never reaches this machine's real log (#444).
export PR_WATCH_TICK_LOG=/dev/null
PRWATCH="$HERE/../pr-watch.sh"
STATE_LIB="$HERE/../lib/state.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not available"
  exit 0
fi

FAIL=0

# build_repo <work> — origin + repo + feature worktree; echoes "REPO WT ORIGIN".
build_repo() {
  local work="$1"
  local origin="$work/origin.git" repo="$work/repo"
  git init -q --bare "$origin"
  # Force `main` regardless of the machine's init.defaultBranch.
  git -C "$origin" symbolic-ref HEAD refs/heads/main
  git init -q "$repo"
  git -C "$repo" symbolic-ref HEAD refs/heads/main
  (
    cd "$repo"
    git config user.email t@t.t; git config user.name t
    git remote add origin "$origin"
    echo "v0" > f.txt
    printf 'base line\n' > app.txt
    git add f.txt app.txt; git commit -qm init
    git push -q origin main
    git checkout -q -b feature/x
    mkdir -p tests
    echo "feature (buggy)" > tests/f.test.sh
    printf 'base line\nfeature behaviour\n' > app.txt
    git add tests/f.test.sh app.txt
    git commit -qm feature
    git push -q origin feature/x
    git checkout -q main   # leave the repo off feature/x so the worktree can claim it
  )
  local wt="$work/wt-feature"
  ( cd "$repo" && git worktree add -q "$wt" feature/x )
  printf '%s %s %s' "$repo" "$wt" "$origin"
}

# seed_run <repo> <wt> <rid> <issue> <pr> — completed run.json, FOREIGN host.
seed_run() {
  local repo="$1" wt="$2" rid="$3" issue="$4" pr="$5"
  local rd="$repo/.claude/run-issues/$rid"
  # shellcheck source=../lib/state.sh
  . "$STATE_LIB"
  state_init "$rd" "$rid" "$repo" "$issue"
  state_set "$rd" "pr_url" "https://github.com/Silon-Oy/x/pull/$pr"
  state_set "$rd" "worktree_path" "$wt"
  state_set "$rd" "branch" "feature/x"
  local tmp; tmp=$(mktemp); jq '.host = "some-other-host"' "$rd/run.json" > "$tmp"; mv "$tmp" "$rd/run.json"
  state_finalize "$rd" "completed"
  printf '%s' "$rd"
}

# A red, BLOCKED, labelled PR payload (=> FIX_CI when repair is ON).
PR_VIEW_RED='{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED",
 "labels":[{"name":"auto-merge"}],
 "statusCheckRollup":[{"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"FAILURE"}],
 "headRefName":"feature/x","baseRefName":"main"}'

# ===========================================================================
# Scenario A — success: agent commits a fix, CI revalidates green, PR merges.
# ===========================================================================
echo "=== scenario A: success ==="
WORK_A=$(mktemp -d -t prwatch-cirepair-A.XXXXXX)
read -r REPO WT ORIGIN <<<"$(build_repo "$WORK_A")"
RD=$(seed_run "$REPO" "$WT" "20260521-1500-issue-77" "77" "777")
# Scenario G rides on A: the run's issue.json carries a criteria section.
jq -n '{number:77, title:"t", labels:[], body:"## Tehtävä\n\nx\n\n## Hyväksymiskriteerit\n\n- Murtoviivatyökalu on valittavissa.\n\n## Rajaukset\n\nRAJAUS-EI-KRITEERI\n"}' > "$RD/issue.json"

BIN="$WORK_A/bin"; mkdir -p "$BIN"
MERGE_FLAG="$WORK_A/merge_called"
cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
case "\$1" in
  api) exit 0 ;;                       # label writes — not expected here
esac
case "\$1 \$2" in
  "pr view")
    # Classification asks for many fields (incl. mergeable); pr_wait_ci_green's
    # revalidation asks for headRefOid + statusCheckRollup. Serve red to the first,
    # GREEN on the pushed head to the second — the fix has landed by revalidation.
    if printf '%s' "\$*" | grep -q mergeable; then
      cat <<'JSON'
$PR_VIEW_RED
JSON
    else
      echo '{"headRefOid":"'"\$(git -C "$WT" rev-parse HEAD)"'","statusCheckRollup":[{"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"SUCCESS"}]}'
    fi
    ;;
  "run list")  echo '[{"databaseId":9001,"conclusion":"failure"}]' ;;
  "run view")  echo "e2e failed: expected visible, got hidden" ;;
  "pr merge")  touch "$MERGE_FLAG"; echo "merged (mock)" ;;
  "pr comment") cat > /dev/null ;;
  "issue view") echo '{"state":"CLOSED"}' ;;
  *) exit 0 ;;
esac
SH
chmod +x "$BIN/gh"

# claude mock: fix the bug and COMMIT (runs with the worktree as CWD).
CLAUDE_A="$WORK_A/bin/claude-mock"
cat > "$CLAUDE_A" <<'SH'
#!/usr/bin/env bash
set -e
echo "fixed (real change)" > tests/f.test.sh
echo "added helper" >> app.txt
git add tests/f.test.sh app.txt
git -c user.email=ci@t.t -c user.name=ci commit -qm "fix: make e2e pass"
echo "CI_REPAIR_RESULT: FIXED"
SH
chmod +x "$CLAUDE_A"

set +e
OUT=$( PATH="$BIN:$PATH" \
  RUN_ISSUES_LOCK_ROOT="$WORK_A/locks" \
  PR_WATCH_ENABLE_CI_REPAIR=1 \
  PR_WATCH_MAX_CI_REPAIRS=1 \
  RUN_ISSUES_CLAUDE_CMD="$CLAUDE_A" \
  PR_WATCH_CI_REPAIR_TIMEOUT=30 \
  "$PRWATCH" "$REPO" 777 2>&1 )
RC=$?
set -e
echo "$OUT" | sed 's/^/A| /'
echo "A| (rc=$RC)"

[ "$RC" = "0" ] || { echo "FAIL A: expected rc 0, got $RC"; FAIL=1; }
[ -f "$MERGE_FLAG" ] || { echo "FAIL A: gh pr merge not called"; FAIL=1; }
PUSHED=$( git --git-dir="$ORIGIN" show feature/x:tests/f.test.sh 2>/dev/null || echo "" )
[ "$PUSHED" = "fixed (real change)" ] || { echo "FAIL A: origin not the fixed content (got '$PUSHED')"; FAIL=1; }
grep -q '"event":"pr_ci_repair_attempted"' "$RD/state.jsonl" || { echo "FAIL A: no pr_ci_repair_attempted"; FAIL=1; }
grep -q '"event":"pr_ci_repair_committed"' "$RD/state.jsonl" || { echo "FAIL A: no pr_ci_repair_committed"; FAIL=1; }
grep -q '"event":"pr_ci_repaired"' "$RD/state.jsonl" || { echo "FAIL A: no pr_ci_repaired"; FAIL=1; }
grep -q '"event":"pr_ci_repair_handover"' "$RD/state.jsonl" && { echo "FAIL A: unexpected handover"; FAIL=1; }
[ "$(jq -r '.status' "$RD/run.json")" = "merged" ] || { echo "FAIL A: status not merged"; FAIL=1; }
grep -q '"event":"pr_ci_repair_reverted_impl"' "$RD/state.jsonl" && { echo "FAIL A: test-only fix + addition flagged as a revert"; FAIL=1; }
# Scenario G: the criteria section, and only it, reached the prompt.
grep -q 'Murtoviivatyökalu on valittavissa' "$RD/05-ci-repair.prompt" || { echo "FAIL G: criteria not in the prompt"; FAIL=1; }
grep -q 'RAJAUS-EI-KRITEERI' "$RD/05-ci-repair.prompt" && { echo "FAIL G: a later section leaked into the criteria"; FAIL=1; }
grep -q '{{ISSUE_ACCEPTANCE}}' "$RD/05-ci-repair.prompt" && { echo "FAIL G: placeholder left unrendered"; FAIL=1; }
[ "$FAIL" = "0" ] && echo "PASS A: success path merged (test fix + pure addition pass the revert gate)"
[ "$FAIL" = "0" ] && echo "PASS G: issue criteria rendered into the prompt"
rm -rf "$WORK_A"

# ===========================================================================
# Scenario B — attempt cap already spent: hand to human, do NOT run the agent.
# ===========================================================================
echo "=== scenario B: attempt cap ==="
FAIL_B=0
WORK_B=$(mktemp -d -t prwatch-cirepair-B.XXXXXX)
read -r REPO WT ORIGIN <<<"$(build_repo "$WORK_B")"
RD=$(seed_run "$REPO" "$WT" "20260521-1600-issue-88" "88" "888")
# Pre-seed one prior attempt so attempts(1) >= max(1).
. "$STATE_LIB"
state_event "$RD" "pr_ci_repair_attempted" "pr=888" "attempt=1"

BIN="$WORK_B/bin"; mkdir -p "$BIN"
LABELS_LOG="$WORK_B/labels.log"; : > "$LABELS_LOG"
COMMENT_FLAG="$WORK_B/comment_called"
cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
case "\$1" in
  api) printf '%s\n' "\$*" >> "$LABELS_LOG"; exit 0 ;;
esac
case "\$1 \$2" in
  "pr view")   cat <<'JSON'
$PR_VIEW_RED
JSON
    ;;
  "pr comment") cat > "$WORK_B/comment.md"; touch "$COMMENT_FLAG" ;;
  *) exit 0 ;;
esac
SH
chmod +x "$BIN/gh"

# The agent must never be called; make it fail loudly if it is.
CLAUDE_B="$WORK_B/bin/claude-mock"
cat > "$CLAUDE_B" <<'SH'
#!/usr/bin/env bash
echo "AGENT-SHOULD-NOT-RUN" > "$(dirname "$0")/../agent_ran"
git -c user.email=x@x.x -c user.name=x commit --allow-empty -qm nope
exit 0
SH
chmod +x "$CLAUDE_B"

HEAD_BEFORE=$( cd "$WT" && git rev-parse HEAD )
set +e
OUT=$( PATH="$BIN:$PATH" \
  RUN_ISSUES_LOCK_ROOT="$WORK_B/locks" \
  PR_WATCH_ENABLE_CI_REPAIR=1 \
  PR_WATCH_MAX_CI_REPAIRS=1 \
  RUN_ISSUES_CLAUDE_CMD="$CLAUDE_B" \
  "$PRWATCH" "$REPO" 888 2>&1 )
RC=$?
set -e
echo "$OUT" | sed 's/^/B| /'
echo "B| (rc=$RC)"

[ "$RC" = "8" ] || { echo "FAIL B: expected rc 8, got $RC"; FAIL_B=1; }
[ ! -f "$WORK_B/agent_ran" ] || { echo "FAIL B: agent ran despite cap"; FAIL_B=1; }
[ "$( cd "$WT" && git rev-parse HEAD )" = "$HEAD_BEFORE" ] || { echo "FAIL B: branch moved despite cap"; FAIL_B=1; }
grep -q 'labels\[\]=needs-human' "$LABELS_LOG" || { echo "FAIL B: needs-human label not attempted"; FAIL_B=1; }
[ -f "$COMMENT_FLAG" ] || { echo "FAIL B: PR not commented"; FAIL_B=1; }
grep -q '"event":"pr_ci_repair_handover"' "$RD/state.jsonl" || { echo "FAIL B: no handover event"; FAIL_B=1; }
# Issue #445: the hold marker and pr_held event, on the worktree's unchanged head.
PROBLEMS=$(pr_held_problems "$WORK_B/comment.md" "$RD/state.jsonl" 888 ci_repair_failed "$HEAD_BEFORE")
[ -z "$PROBLEMS" ] || { echo "FAIL B: hold: $PROBLEMS"; FAIL_B=1; }
[ "$(jq -r '.status' "$RD/run.json")" = "blocked" ] || { echo "FAIL B: status not blocked"; FAIL_B=1; }
# Exactly one attempt event (the pre-seeded one) — the capped call must not add another.
[ "$(grep -c '"event":"pr_ci_repair_attempted"' "$RD/state.jsonl")" = "1" ] || { echo "FAIL B: attempt count changed under cap"; FAIL_B=1; }
[ "$FAIL_B" = "0" ] && echo "PASS B: cap handed to human without an agent run"
[ "$FAIL_B" = "0" ] || FAIL=1
rm -rf "$WORK_B"

# ===========================================================================
# Scenario C — agent commits a fix but CI stays RED => hand to human, exit 8.
# ===========================================================================
echo "=== scenario C: CI red after fix ==="
FAIL_C=0
WORK_C=$(mktemp -d -t prwatch-cirepair-C.XXXXXX)
read -r REPO WT ORIGIN <<<"$(build_repo "$WORK_C")"
RD=$(seed_run "$REPO" "$WT" "20260521-1700-issue-99" "99" "999")

BIN="$WORK_C/bin"; mkdir -p "$BIN"
LABELS_LOG="$WORK_C/labels.log"; : > "$LABELS_LOG"
COMMENT_FLAG="$WORK_C/comment_called"
cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
case "\$1" in
  api) printf '%s\n' "\$*" >> "$LABELS_LOG"; exit 0 ;;
esac
case "\$1 \$2" in
  "pr view")
    # Classification (has mergeable) => red; revalidation (statusCheckRollup only)
    # => STILL red, so the fix is rejected and the run is handed to a human.
    if printf '%s' "\$*" | grep -q mergeable; then
      cat <<'JSON'
$PR_VIEW_RED
JSON
    else
      echo '{"headRefOid":"'"\$(git -C "$WT" rev-parse HEAD)"'","statusCheckRollup":[{"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"FAILURE"}]}'
    fi
    ;;
  "run list")  echo '[{"databaseId":9002,"conclusion":"failure"}]' ;;
  "run view")  echo "e2e still failing" ;;
  "pr comment") cat > /dev/null; touch "$COMMENT_FLAG" ;;
  "pr merge")  touch "$WORK_C/merge_called" ;;
  *) exit 0 ;;
esac
SH
chmod +x "$BIN/gh"

CLAUDE_C="$WORK_C/bin/claude-mock"
cat > "$CLAUDE_C" <<'SH'
#!/usr/bin/env bash
set -e
echo "attempted fix" > tests/f.test.sh
git add tests/f.test.sh
git -c user.email=ci@t.t -c user.name=ci commit -qm "fix attempt"
echo "CI_REPAIR_RESULT: FIXED"
SH
chmod +x "$CLAUDE_C"

set +e
OUT=$( PATH="$BIN:$PATH" \
  RUN_ISSUES_LOCK_ROOT="$WORK_C/locks" \
  PR_WATCH_ENABLE_CI_REPAIR=1 \
  PR_WATCH_MAX_CI_REPAIRS=1 \
  RUN_ISSUES_CLAUDE_CMD="$CLAUDE_C" \
  PR_WATCH_CI_REPAIR_TIMEOUT=30 \
  PR_WATCH_CI_MAX_POLLS=1 PR_WATCH_CI_POLL_SECS=1 \
  "$PRWATCH" "$REPO" 999 2>&1 )
RC=$?
set -e
echo "$OUT" | sed 's/^/C| /'
echo "C| (rc=$RC)"

[ "$RC" = "8" ] || { echo "FAIL C: expected rc 8, got $RC"; FAIL_C=1; }
[ ! -f "$WORK_C/merge_called" ] || { echo "FAIL C: merged despite red CI"; FAIL_C=1; }
grep -q '"event":"pr_ci_repair_committed"' "$RD/state.jsonl" || { echo "FAIL C: no committed event"; FAIL_C=1; }
grep -q '"event":"pr_ci_repaired"' "$RD/state.jsonl" && { echo "FAIL C: unexpected pr_ci_repaired on red CI"; FAIL_C=1; }
grep -q '"event":"pr_ci_repair_handover"' "$RD/state.jsonl" || { echo "FAIL C: no handover event"; FAIL_C=1; }
grep -q 'labels\[\]=needs-human' "$LABELS_LOG" || { echo "FAIL C: needs-human label not attempted"; FAIL_C=1; }
[ -f "$COMMENT_FLAG" ] || { echo "FAIL C: PR not commented"; FAIL_C=1; }
[ "$(jq -r '.status' "$RD/run.json")" = "blocked" ] || { echo "FAIL C: status not blocked"; FAIL_C=1; }
grep -q '"event":"pr_ci_repair_pushed"' "$RD/state.jsonl" || { echo "FAIL C: test-only fix was not pushed"; FAIL_C=1; }
# Scenario G, second half: no issue.json => the default criteria text.
grep -q 'issuessa ei ole tunnistettavaa hyväksymiskriteeriosiota' "$RD/05-ci-repair.prompt" || { echo "FAIL G: default criteria text missing"; FAIL_C=1; }
[ "$FAIL_C" = "0" ] && echo "PASS C: red-after-fix handed to human"
[ "$FAIL_C" = "0" ] || FAIL=1
rm -rf "$WORK_C"

# ===========================================================================
# Scenario D — agent makes NO commit: a failed attempt that consumes the cap
# and hands to a human WITHOUT pushing or looping (edge case "korjaus ei muuta
# mitään"). The next invocation would hit the cap; here we assert one attempt
# was recorded, the branch was not pushed, and CI was never revalidated.
# ===========================================================================
echo "=== scenario D: agent made no commit ==="
FAIL_D=0
WORK_D=$(mktemp -d -t prwatch-cirepair-D.XXXXXX)
read -r REPO WT ORIGIN <<<"$(build_repo "$WORK_D")"
RD=$(seed_run "$REPO" "$WT" "20260521-1800-issue-66" "66" "666")

BIN="$WORK_D/bin"; mkdir -p "$BIN"
LABELS_LOG="$WORK_D/labels.log"; : > "$LABELS_LOG"
COMMENT_FLAG="$WORK_D/comment_called"
CHECKS_FLAG="$WORK_D/checks_called"
cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
case "\$1" in
  api) printf '%s\n' "\$*" >> "$LABELS_LOG"; exit 0 ;;
esac
case "\$1 \$2" in
  "pr view")
    # Classification (has mergeable) => red. The revalidation call (statusCheckRollup
    # only) must NOT be reached: the agent made no commit, so pr_fix_ci short-circuits
    # before revalidating. Flag it so we can assert it never happens.
    # The pre-handover state re-read (issue #464) answers OPEN: it is not a
    # revalidation.
    if printf '%s' "\$*" | grep -q mergeable; then
      cat <<'JSON'
$PR_VIEW_RED
JSON
    elif printf '%s' "\$*" | grep -q -- '--json state '; then
      echo OPEN
    else
      touch "$CHECKS_FLAG"
      echo '{"statusCheckRollup":[]}'
    fi
    ;;
  "run list")  echo '[{"databaseId":9003,"conclusion":"failure"}]' ;;
  "run view")  echo "e2e failing" ;;
  "pr comment") cat > /dev/null; touch "$COMMENT_FLAG" ;;
  "pr merge")  touch "$WORK_D/merge_called" ;;
  *) exit 0 ;;
esac
SH
chmod +x "$BIN/gh"

# claude mock that does nothing: no commit, clean worktree left as-is.
CLAUDE_D="$WORK_D/bin/claude-mock"
cat > "$CLAUDE_D" <<'SH'
#!/usr/bin/env bash
echo "CI_REPAIR_RESULT: UNRESOLVED — mock cannot fix"
exit 0
SH
chmod +x "$CLAUDE_D"

ORIGIN_TIP_BEFORE=$( git --git-dir="$ORIGIN" rev-parse feature/x )
set +e
OUT=$( PATH="$BIN:$PATH" \
  RUN_ISSUES_LOCK_ROOT="$WORK_D/locks" \
  PR_WATCH_ENABLE_CI_REPAIR=1 \
  PR_WATCH_MAX_CI_REPAIRS=1 \
  RUN_ISSUES_CLAUDE_CMD="$CLAUDE_D" \
  PR_WATCH_CI_REPAIR_TIMEOUT=30 \
  "$PRWATCH" "$REPO" 666 2>&1 )
RC=$?
set -e
echo "$OUT" | sed 's/^/D| /'
echo "D| (rc=$RC)"

[ "$RC" = "8" ] || { echo "FAIL D: expected rc 8, got $RC"; FAIL_D=1; }
[ ! -f "$WORK_D/merge_called" ] || { echo "FAIL D: merged despite no fix"; FAIL_D=1; }
[ ! -f "$CHECKS_FLAG" ] || { echo "FAIL D: CI revalidated despite no commit (should short-circuit)"; FAIL_D=1; }
[ "$( git --git-dir="$ORIGIN" rev-parse feature/x )" = "$ORIGIN_TIP_BEFORE" ] || { echo "FAIL D: origin branch moved despite no commit"; FAIL_D=1; }
# Exactly one attempt recorded — the cap is consumed so the next poll won't loop.
[ "$(grep -c '"event":"pr_ci_repair_attempted"' "$RD/state.jsonl")" = "1" ] || { echo "FAIL D: attempt not recorded exactly once"; FAIL_D=1; }
grep -q '"event":"pr_ci_repair_committed"' "$RD/state.jsonl" && { echo "FAIL D: unexpected committed event"; FAIL_D=1; }
grep -q '"event":"pr_ci_repair_handover"' "$RD/state.jsonl" || { echo "FAIL D: no handover event"; FAIL_D=1; }
[ -f "$COMMENT_FLAG" ] || { echo "FAIL D: PR not commented"; FAIL_D=1; }
[ "$FAIL_D" = "0" ] && echo "PASS D: no-commit consumed the cap, no push, no loop"
[ "$FAIL_D" = "0" ] || FAIL=1
rm -rf "$WORK_D"

# ===========================================================================
# Stop scenarios E/F (issue #482): the agent commits (or not) and says what it
# says; the watcher must hand over BEFORE any push. One harness, one mock each.
# ===========================================================================
# run_stop_scenario <tag> <issue> <pr> <claude-mock-body> — runs pr-watch and
# sets globals: S_RC, S_WORK, S_WT, S_RD, S_COMMENT, S_LABELS, S_HEAD_BEFORE,
# S_ORIGIN_MOVED, S_PUSH_EVENT, S_MERGED.
run_stop_scenario() {
  local tag="$1" issue="$2" pr="$3" body="$4"
  S_WORK=$(mktemp -d -t "prwatch-cirepair-$tag.XXXXXX")
  local repo origin
  read -r repo S_WT origin <<<"$(build_repo "$S_WORK")"
  S_RD=$(seed_run "$repo" "$S_WT" "20260521-19${issue}-issue-$issue" "$issue" "$pr")
  local bin="$S_WORK/bin"; mkdir -p "$bin"
  S_LABELS="$S_WORK/labels.log"; : > "$S_LABELS"
  S_COMMENT="$S_WORK/comment.md"
  cat > "$bin/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
case "\$1" in
  api) printf '%s\n' "\$*" >> "$S_LABELS"; exit 0 ;;
esac
case "\$1 \$2" in
  "pr view")
    if printf '%s' "\$*" | grep -q mergeable; then
      cat <<'JSON'
$PR_VIEW_RED
JSON
    elif printf '%s' "\$*" | grep -q -- '--json state '; then
      echo OPEN
    else
      echo '{"headRefOid":"'"\$(git -C "$S_WT" rev-parse HEAD)"'","statusCheckRollup":[{"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"SUCCESS"}]}'
    fi
    ;;
  "run list")  echo '[{"databaseId":9010,"conclusion":"failure"}]' ;;
  "run view")  echo "e2e failed" ;;
  "pr comment") cat > "$S_COMMENT" ;;
  "pr merge")  touch "$S_WORK/merge_called" ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$bin/gh"
  printf '#!/usr/bin/env bash\nset -e\n%s\n' "$body" > "$bin/claude-mock"
  chmod +x "$bin/claude-mock"
  local tip_before; tip_before=$( git --git-dir="$origin" rev-parse feature/x )
  S_HEAD_BEFORE=$( git -C "$S_WT" rev-parse HEAD )
  local out
  set +e
  out=$( PATH="$bin:$PATH" \
    RUN_ISSUES_LOCK_ROOT="$S_WORK/locks" \
    PR_WATCH_ENABLE_CI_REPAIR=1 \
    PR_WATCH_MAX_CI_REPAIRS=1 \
    RUN_ISSUES_CLAUDE_CMD="$bin/claude-mock" \
    PR_WATCH_CI_REPAIR_TIMEOUT=30 \
    PR_WATCH_CI_MAX_POLLS=1 PR_WATCH_CI_POLL_SECS=1 \
    "$PRWATCH" "$repo" "$pr" 2>&1 )
  S_RC=$?
  set -e
  echo "$out" | sed "s/^/$tag| /"
  echo "$tag| (rc=$S_RC)"
  S_ORIGIN_MOVED=0
  [ "$( git --git-dir="$origin" rev-parse feature/x )" = "$tip_before" ] || S_ORIGIN_MOVED=1
  S_PUSH_EVENT=0
  grep -q '"event":"pr_ci_repair_pushed"' "$S_RD/state.jsonl" && S_PUSH_EVENT=1
  S_MERGED=0
  [ -f "$S_WORK/merge_called" ] && S_MERGED=1
  return 0
}

# assert_stopped <tag> <comment-word> — the shared handover assertions. The
# branch is back on the pre-repair head, so no later push of the worktree (a
# rebase, a re-armed run) can publish the rejected commit.
assert_stopped() {
  local tag="$1" word="$2" bad=0
  [ "$S_RC" = "8" ] || { echo "FAIL $tag: expected rc 8, got $S_RC"; bad=1; }
  [ "$S_ORIGIN_MOVED" = "0" ] || { echo "FAIL $tag: origin branch moved (pushed)"; bad=1; }
  [ "$S_PUSH_EVENT" = "0" ] || { echo "FAIL $tag: pr_ci_repair_pushed recorded"; bad=1; }
  [ "$S_MERGED" = "0" ] || { echo "FAIL $tag: merged"; bad=1; }
  [ "$( git -C "$S_WT" rev-parse HEAD )" = "$S_HEAD_BEFORE" ] || { echo "FAIL $tag: worktree branch not back on the pre-repair head"; bad=1; }
  [ -z "$( git -C "$S_WT" status --porcelain )" ] || { echo "FAIL $tag: worktree left dirty"; bad=1; }
  grep -q 'labels\[\]=needs-human' "$S_LABELS" || { echo "FAIL $tag: needs-human label not attempted"; bad=1; }
  grep -q '"event":"pr_ci_repair_handover"' "$S_RD/state.jsonl" || { echo "FAIL $tag: no handover event"; bad=1; }
  grep -q "$word" "$S_COMMENT" 2>/dev/null || { echo "FAIL $tag: comment does not say '$word'"; bad=1; }
  [ "$(jq -r '.status' "$S_RD/run.json")" = "blocked" ] || { echo "FAIL $tag: status not blocked"; bad=1; }
  return "$bad"
}

# assert_parked <tag> — the rejected commit is kept under the comment's ref.
assert_parked() {
  local tag="$1" ref
  ref=$(grep -o 'refs/run-issues/ci-repair-rejected/[^`]*' "$S_COMMENT" | head -n1)
  [ -n "$ref" ] || { echo "FAIL $tag: comment names no parked ref"; return 1; }
  git -C "$S_WT" rev-parse -q --verify "$ref" >/dev/null || { echo "FAIL $tag: parked ref $ref missing"; return 1; }
  [ "$( git -C "$S_WT" rev-parse "$ref^" )" = "$S_HEAD_BEFORE" ] || { echo "FAIL $tag: parked ref is not the repair commit"; return 1; }
  return 0
}

echo "=== scenario E: fix reverts the implementation's production line ==="
FAIL_E=0
run_stop_scenario E 55 555 '
printf "base line\nfeature behaviour removed\n" > app.txt
echo "fixed test" > tests/f.test.sh
git add app.txt tests/f.test.sh
git -c user.email=ci@t.t -c user.name=ci commit -qm "fix: drop the feature"
echo "CI_REPAIR_RESULT: FIXED"'
assert_stopped E 'kumosi' || FAIL_E=1
assert_parked E || FAIL_E=1
grep -q '"event":"pr_ci_repair_reverted_impl"' "$S_RD/state.jsonl" || { echo "FAIL E: no pr_ci_repair_reverted_impl"; FAIL_E=1; }
jq -e -s 'any(.[]; .event == "pr_ci_repair_reverted_impl" and .data.files == "app.txt")' "$S_RD/state.jsonl" >/dev/null \
  || { echo "FAIL E: reverted_impl does not name app.txt (only)"; FAIL_E=1; }
grep -q 'app.txt: feature behaviour' "$S_COMMENT" || { echo "FAIL E: comment does not list the removed line"; FAIL_E=1; }
[ "$FAIL_E" = "0" ] && echo "PASS E: implementation revert held before push despite FIXED"
[ "$FAIL_E" = "0" ] || FAIL=1
rm -rf "$S_WORK"

echo "=== scenario F1: AC_CONFLICT with a commit ==="
FAIL_F=0
run_stop_scenario F1 44 444 '
echo "fixed test" > tests/f.test.sh
git add tests/f.test.sh
git -c user.email=ci@t.t -c user.name=ci commit -qm "fix: test"
echo "CI_REPAIR_RESULT: AC_CONFLICT — AC1 vaatii valinnan, testi olettaa ettei sitä ole"'
assert_stopped F1 'hyväksymiskriteeri' || FAIL_F=1
assert_parked F1 || FAIL_F=1
grep -q 'AC1 vaatii valinnan' "$S_COMMENT" || { echo "FAIL F1: comment lacks the agent's explanation"; FAIL_F=1; }
grep -q '"event":"pr_ci_repair_ac_conflict"' "$S_RD/state.jsonl" || { echo "FAIL F1: no pr_ci_repair_ac_conflict"; FAIL_F=1; }
rm -rf "$S_WORK"

echo "=== scenario F2: AC_CONFLICT without a commit ==="
run_stop_scenario F2 33 333 '
echo "CI_REPAIR_RESULT: AC_CONFLICT — kriteeri ja testi ristiriidassa"'
assert_stopped F2 'hyväksymiskriteeri' || FAIL_F=1
grep -q 'ei tuottanut korjaavaa committia' "$S_COMMENT" && { echo "FAIL F2: reported as no-commit instead of AC conflict"; FAIL_F=1; }
grep -q 'refs/run-issues/ci-repair-rejected' "$S_COMMENT" && { echo "FAIL F2: a parked ref named with no commit to park"; FAIL_F=1; }
rm -rf "$S_WORK"
[ "$FAIL_F" = "0" ] && echo "PASS F: AC_CONFLICT held with and without a commit"
[ "$FAIL_F" = "0" ] || FAIL=1

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "pr-watch-ci-repair: all passed" || echo "pr-watch-ci-repair: FAILURES"
[ "$FAIL" -eq 0 ]
