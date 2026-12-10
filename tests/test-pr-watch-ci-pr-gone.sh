#!/usr/bin/env bash
# test-pr-watch-ci-pr-gone.sh — the CI-repair path whose PR is merged or closed
# by a human while the repair agent runs or CI revalidation waits (issue #464).
# The PR's state is read again before every late write of pr_fix_ci
# (_pr_ci_repair_pr_gone, the CI path's wrapper of the shared _pr_is_gone rule):
# the human handover (label, comment, blocked finalize) and the fix push. A
# MERGED/CLOSED PR aborts the repair with pr_ci_repair_aborted and rc 4 — the run
# is not finalized, the next tick classifies the PR SKIP_CLOSED.
#
#   A) no fix commit, PR MERGED during the agent -> no label, comment, finalize;
#                                                   rc 4, tick: virheet 0, pidatetty 0
#   B) fix commits, PR MERGED before the push    -> no push (origin head as before)
#   C) PR CLOSED during the agent                -> reason=pr_closed, no hold
#   D) state read fails                          -> fail-closed: handed over as before
#   E) PR MERGED while CI revalidation waits     -> red CI, but no hold
#
# Same fixture idiom as tests/test-pr-watch-gate-pr-gone.sh: the gh shim answers
# `pr view --json state` from $WORK/pr-state, which the stub agent rewrites.
#
# Run: bash tests/test-pr-watch-ci-pr-gone.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
PRWATCH="$HERE/../pr-watch.sh"
STATE_LIB="$HERE/../lib/state.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not available"
  exit 0
fi

FAIL=0
bad() { echo "FAIL $1: $2"; FAIL=1; }
ok()  { echo "PASS $1: $2"; }

# setup <name> — origin + repo + feature worktree + completed run (FOREIGN host),
# a gh shim serving a red BLOCKED PR (=> FIX_CI) and the stub agent running
# $WORK/agent.sh. Sets WORK REPO WT ORIGIN RD BIN.
setup() {
  WORK=$(mktemp -d -t prwatch-cigone-"$1".XXXXXX)
  ORIGIN="$WORK/origin.git"; REPO="$WORK/repo"; WT="$WORK/wt-feature"
  git init -q --bare "$ORIGIN"
  git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
  git init -q "$REPO"
  git -C "$REPO" symbolic-ref HEAD refs/heads/main
  (
    cd "$REPO"
    git config user.email t@t.t; git config user.name t
    git remote add origin "$ORIGIN"
    echo "v0" > f.txt
    git add f.txt; git commit -qm init
    git push -q origin main
    git checkout -q -b feature/x
    echo "feature (buggy)" > f.txt
    git commit -qam feature
    git push -q origin feature/x
    git checkout -q main
  )
  ( cd "$REPO" && git worktree add -q "$WT" feature/x )

  RD="$REPO/.claude/run-issues/20261113-1200-issue-6"
  # shellcheck source=../lib/state.sh
  . "$STATE_LIB"
  state_init "$RD" "20261113-1200-issue-6" "$REPO" "6"
  state_set "$RD" "pr_url" "https://github.com/Silon-Oy/x/pull/66"
  state_set "$RD" "worktree_path" "$WT"
  state_set "$RD" "branch" "feature/x"
  local tmp; tmp=$(mktemp); jq '.host = "some-other-host"' "$RD/run.json" > "$tmp"; mv "$tmp" "$RD/run.json"
  state_finalize "$RD" "completed"

  BIN="$WORK/bin"; mkdir -p "$BIN"
  : > "$WORK/labels.log"; : > "$WORK/comments.log"
  echo OPEN > "$WORK/pr-state"
  cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
case "\$1" in
  api) printf '%s\n' "\$*" >> "$WORK/labels.log"; exit 0 ;;
  auth) exit 0 ;;
esac
case "\$1 \$2" in
  "pr view")
    if printf '%s' "\$*" | grep -q -- '--json state '; then
      st=\$(cat "$WORK/pr-state")
      [ "\$st" = FAIL ] && exit 1
      printf '%s\n' "\$st"
    elif printf '%s' "\$*" | grep -q mergeable; then
      jq -n '{state:"OPEN",isDraft:false,mergeable:"MERGEABLE",mergeStateStatus:"BLOCKED",labels:[{name:"auto-merge"}],
        statusCheckRollup:[{__typename:"CheckRun",name:"e2e",status:"COMPLETED",conclusion:"FAILURE"}],
        headRefName:"feature/x",baseRefName:"main"}'
    else
      # CI revalidation: still red; ci-wait.sh (if any) simulates the human merge.
      [ -f "$WORK/ci-wait.sh" ] && bash "$WORK/ci-wait.sh"
      echo '{"headRefOid":"'"\$(git -C "$WT" rev-parse HEAD)"'","statusCheckRollup":[{"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"FAILURE"}]}'
    fi
    ;;
  "run list")   echo '[]' ;;
  "pr merge")   printf '%s\n' "\$*" >> "$WORK/merge.log"; echo "merged (mock)" ;;
  "pr comment") { cat; echo; echo "-----"; } >> "$WORK/comments.log" ;;
  "issue view") echo '{"state":"CLOSED"}' ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$BIN/gh"

  cat > "$BIN/claude-mock" <<SH
#!/usr/bin/env bash
[ -f "$WORK/agent.sh" ] && bash "$WORK/agent.sh"
echo "CI_REPAIR_RESULT: FIXED"
exit 0
SH
  chmod +x "$BIN/claude-mock"
}

# commit_fix <work> — agent.sh body that commits a fix in the worktree (CWD).
# The fix lands in a test path: rewriting f.txt would remove the line the
# feature commit added, and the revert gate (#482) would stop it before push.
commit_fix() {
  cat <<'SH'
mkdir -p tests
echo "fixed" > tests/f.test.sh
git add tests/f.test.sh
git -c user.email=ci@t.t -c user.name=ci commit -qm "fix: make e2e pass"
SH
}

run_watch() {
  set +e
  OUT=$( env PATH="$BIN:$PATH" \
    RUN_ISSUES_LOCK_ROOT="$WORK/locks" \
    RUN_ISSUES_CLAUDE_CMD="$BIN/claude-mock" \
    PR_WATCH_ENABLE_CI_REPAIR=1 PR_WATCH_MAX_CI_REPAIRS=1 \
    PR_WATCH_ENABLE_SECURITY_GATE=0 PR_WATCH_ENABLE_SEMANTIC_CHECK=0 \
    PR_WATCH_CI_REPAIR_TIMEOUT=30 \
    PR_WATCH_TICK_LOG="$WORK/tick.log" \
    PR_WATCH_CI_MAX_POLLS=1 PR_WATCH_CI_POLL_SECS=1 \
    "$PRWATCH" "$REPO" 66 2>&1 )
  RC=$?
}

show() { echo "$OUT" | sed "s/^/$1| /"; echo "$1| (rc=$RC)"; }
done_case() { [ -n "${KEEP:-}" ] || rm -rf "$WORK"; }

# assert_aborted <case> <reason> <stage> — nothing of the handover was written.
assert_aborted() {
  local c="$1" reason="$2" stage="$3"
  [ "$RC" = 4 ] || bad "$c" "rc $RC, want 4"
  [ -s "$WORK/merge.log" ] && bad "$c" "merged"
  grep -q 'needs-human' "$WORK/labels.log" && bad "$c" "needs-human label added"
  grep -q 'ei mergetty' "$WORK/comments.log" && bad "$c" "hold comment posted"
  [ "$(jq -r '.status' "$RD/run.json")" = completed ] || bad "$c" "run status '$(jq -r .status "$RD/run.json")'"
  grep -q 'ci_repair_failed' "$RD/run.json" && bad "$c" "run.json carries ci_repair_failed"
  [ "$(grep -c "\"event\":\"pr_ci_repair_aborted\".*\"reason\":\"$reason\".*\"stage\":\"$stage\"" "$RD/state.jsonl")" = 1 ] \
    || bad "$c" "pr_ci_repair_aborted reason=$reason stage=$stage not recorded once"
  grep -q '"event":"merge_gate_aborted"' "$RD/state.jsonl" && bad "$c" "recorded as a merge-gate abort"
  grep -q '"event":"pr_ci_repair_handover"' "$RD/state.jsonl" && bad "$c" "pr_ci_repair_handover recorded"
  grep -q '"event":"pr_held"' "$RD/state.jsonl" && bad "$c" "pr_held recorded"
  [ "$(tail -n 1 "$WORK/tick.log" | jq -r '"\(.virheet) \(.pidatetty)"')" = "0 0" ] \
    || bad "$c" "tick log '$(tail -n 1 "$WORK/tick.log")'"
}

# ===========================================================================
echo "=== A: no commit, PR merged during the agent -> no handover ==="
P=$FAIL
setup A
printf 'echo MERGED > "%s/pr-state"\n' "$WORK" > "$WORK/agent.sh"
ORIG=$(git -C "$ORIGIN" rev-parse feature/x)
run_watch; show A
assert_aborted A pr_merged handover
[ "$(git -C "$ORIGIN" rev-parse feature/x)" = "$ORIG" ] || bad A "origin branch moved"
[ "$FAIL" = "$P" ] && ok A "PR merged mid-repair: aborted, nothing held"
done_case

# ===========================================================================
echo "=== B: agent commits, PR merged before the push -> no push ==="
P=$FAIL
setup B
{ printf 'echo MERGED > "%s/pr-state"\n' "$WORK"; commit_fix; } > "$WORK/agent.sh"
ORIG=$(git -C "$ORIGIN" rev-parse feature/x)
run_watch; show B
assert_aborted B pr_merged push
[ "$(git -C "$ORIGIN" rev-parse feature/x)" = "$ORIG" ] || bad B "fix pushed onto a merged PR's branch"
[ "$(git -C "$WT" rev-parse HEAD)" != "$ORIG" ] || bad B "fixture: fix commit not made"
grep -q '"event":"pr_ci_repair_pushed"' "$RD/state.jsonl" && bad B "pr_ci_repair_pushed recorded"
[ "$FAIL" = "$P" ] && ok B "PR merged before the push: nothing pushed"
done_case

# ===========================================================================
echo "=== C: PR closed during the agent -> pr_closed ==="
P=$FAIL
setup C
printf 'echo CLOSED > "%s/pr-state"\n' "$WORK" > "$WORK/agent.sh"
run_watch; show C
assert_aborted C pr_closed handover
[ "$FAIL" = "$P" ] && ok C "PR closed mid-repair: aborted"
done_case

# ===========================================================================
echo "=== D: state read fails -> fail-closed handover ==="
P=$FAIL
setup D
printf 'echo FAIL > "%s/pr-state"\n' "$WORK" > "$WORK/agent.sh"
run_watch; show D
[ "$RC" = 8 ] || bad D "rc $RC, want 8"
grep -q 'needs-human' "$WORK/labels.log" || bad D "needs-human not added"
grep -q 'ei mergetty' "$WORK/comments.log" || bad D "handover comment not posted"
[ "$(jq -r .blocked_reason "$RD/run.json")" = ci_repair_failed_pr_66 ] \
  || bad D "blocked_reason '$(jq -r .blocked_reason "$RD/run.json")'"
grep -q '"event":"pr_ci_repair_aborted"' "$RD/state.jsonl" && bad D "aborted without a readable state"
[ "$FAIL" = "$P" ] && ok D "unreadable PR state hands over as before"
done_case

# ===========================================================================
echo "=== E: PR merged while CI revalidation waits -> no handover ==="
P=$FAIL
setup E
commit_fix > "$WORK/agent.sh"
printf 'echo MERGED > "%s/pr-state"\n' "$WORK" > "$WORK/ci-wait.sh"
run_watch; show E
assert_aborted E pr_merged handover
grep -q '"event":"pr_ci_repair_pushed"' "$RD/state.jsonl" || bad E "fixture: fix not pushed"
[ "$FAIL" = "$P" ] && ok E "PR merged during CI wait: no hold"
done_case

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "pr-watch-ci-pr-gone: all passed" || echo "pr-watch-ci-pr-gone: FAILURES"
[ "$FAIL" -eq 0 ]
