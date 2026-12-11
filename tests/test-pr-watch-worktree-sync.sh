#!/usr/bin/env bash
# test-pr-watch-worktree-sync.sh — the rebase (pr_resolve) and CI-repair
# (pr_fix_ci) paths work on the PR's REMOTE head, not on whatever the run's
# worktree last saw (issue #524).
#
# Every scenario starts from the same shape: someone else (a human, a
# supervising session) pushed a commit `human` to the PR branch after the
# worktree last moved, and the base branch gained a commit `base2`. Before the
# fix the watcher rebased / repaired the stale head and pushed it with a bare
# --force-with-lease: rejected on a stale tracking ref (stuck every tick), and
# with a fresh tracking ref the `human` commit was overwritten.
#
#   a)  rebase, stale tracking ref   — fast-forward first, rebase the newest
#                                      head: `human` and `base2` both on origin.
#   a2) rebase, fresh tracking ref   — same, after `git fetch origin feature/x`
#                                      in the worktree (the data-loss state).
#   b)  CI repair, stale tracking    — the agent runs on the remote head, and
#                                      `human` is an ancestor of the pushed head.
#   c)  diverged worktree, both paths — held (needs-human, worktree_diverged
#                                      marker naming both heads), nothing pushed,
#                                      no agent, no CI-repair attempt spent.
#   d)  dirty worktree               — held the same way.
#   e)  a push lands mid-rebase      — the explicit lease refuses it; origin
#                                      keeps the other push.
#
# Runs use a FOREIGN host so local cleanup is skipped and the run-dir survives.
#
# Run: bash tests/test-pr-watch-worktree-sync.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=pr-held-assert.sh
. "$HERE/pr-held-assert.sh"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
export PR_WATCH_TICK_LOG=/dev/null
PRWATCH="$HERE/../pr-watch.sh"
STATE_LIB="$HERE/../lib/state.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not available"
  exit 0
fi

FAIL=0
fail() { echo "FAIL $*"; FAIL=1; }

ROOT=$(mktemp -d -t prwatch-wtsync.XXXXXX)
trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"; mkdir -p "$HOME"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.t

# setup <work> — origin (main + feature/x), repo, the run's worktree on
# feature/x, and a second clone that pushes `human` to feature/x and `base2` to
# main. The worktree's tracking ref is left stale. Sets REPO WT ORIGIN OTHER.
setup() {
  local work="$1"
  ORIGIN="$work/origin.git"; REPO="$work/repo"; WT="$work/wt-feature"; OTHER="$work/other"
  git init -q --bare "$ORIGIN"
  git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
  git init -q "$REPO"
  git -C "$REPO" symbolic-ref HEAD refs/heads/main
  (
    cd "$REPO"
    git remote add origin "$ORIGIN"
    echo base > base.txt; git add base.txt; git commit -qm base
    git push -q origin main
    git checkout -q -b feature/x
    echo feature > feature.txt; git add feature.txt; git commit -qm f1
    git push -q origin feature/x
    git checkout -q main
  )
  ( cd "$REPO" && git worktree add -q "$WT" feature/x )
  git clone -q "$ORIGIN" "$OTHER"
  (
    cd "$OTHER"
    git checkout -q feature/x
    echo human > human.txt; git add human.txt; git commit -qm human
    git push -q origin feature/x
    git checkout -q main
    echo base2 > base2.txt; git add base2.txt; git commit -qm base2
    git push -q origin main
  )
}

# seed_run <rid> <issue> <pr> — completed run.json, FOREIGN host. Sets RD.
seed_run() {
  local rid="$1" issue="$2" pr="$3"
  RD="$REPO/.claude/run-issues/$rid"
  # shellcheck source=../lib/state.sh
  . "$STATE_LIB"
  set +e   # lib/state.sh turns -e on; this test collects every failure
  state_init "$RD" "$rid" "$REPO" "$issue" >/dev/null
  state_set "$RD" "pr_url" "https://github.com/Silon-Oy/x/pull/$pr"
  state_set "$RD" "worktree_path" "$WT"
  state_set "$RD" "branch" "feature/x"
  local tmp; tmp=$(mktemp); jq '.host = "some-other-host"' "$RD/run.json" > "$tmp"; mv "$tmp" "$RD/run.json"
  state_finalize "$RD" "completed"
}

# make_gh <work> <merge-state> — gh mock. Classification (asks for mergeable)
# sees <merge-state> (BEHIND => REBASE, BLOCKED + red check => FIX_CI); the CI
# revalidation sees green on the worktree's head; `--json state` sees OPEN.
# Every call is logged to <work>/gh.log, comment bodies to <work>/comment.
make_gh() {
  local work="$1" mstate="$2"
  BIN="$work/bin"; mkdir -p "$BIN"
  cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$work/gh.log"
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
case "\$1" in api) exit 0 ;; esac
case "\$1 \$2" in
  "pr view")
    if printf '%s' "\$*" | grep -q mergeable; then
      echo '{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"$mstate","labels":[{"name":"auto-merge"}],"statusCheckRollup":[{"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"FAILURE"}],"headRefName":"feature/x","baseRefName":"main"}'
    elif printf '%s' "\$*" | grep -q -- '--json state'; then
      echo OPEN
    else
      echo '{"headRefOid":"'"\$(git -C "$WT" rev-parse HEAD)"'","statusCheckRollup":[{"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"SUCCESS"}]}'
    fi ;;
  "run list") echo '[]' ;;
  "pr merge") git --git-dir="$ORIGIN" rev-parse feature/x > "$work/merged"; echo "merged (mock)" ;;
  "pr comment") cat > "$work/comment" ;;
  "issue view") echo '{"state":"CLOSED"}' ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$BIN/gh"
}

# make_claude <work> — CI-repair agent mock: records the head it ran on, adds a
# fix commit, and leaves a marker that it ran.
make_claude() {
  local work="$1"
  CLAUDE="$work/claude-mock"
  cat > "$CLAUDE" <<SH
#!/usr/bin/env bash
set -e
touch "$work/agent_ran"
git rev-parse HEAD > "$work/agent_head"
echo fix > fix.txt; git add fix.txt; git commit -qm "fix: ci"
echo "CI_REPAIR_RESULT: FIXED"
SH
  chmod +x "$CLAUDE"
}

# run_watch <work> <pr> — run pr-watch on <pr> with both repair paths on. Sets RC, OUT.
run_watch() {
  local work="$1" pr="$2"
  OUT=$( PATH="$BIN:$PATH" \
    RUN_ISSUES_LOCK_ROOT="$work/locks" \
    PR_WATCH_ENABLE_CONFLICT_RESOLUTION=1 \
    PR_WATCH_ENABLE_CI_REPAIR=1 \
    PR_WATCH_MAX_CI_REPAIRS=2 \
    RUN_ISSUES_CLAUDE_CMD="${CLAUDE:-/nonexistent-claude}" \
    PR_WATCH_CI_REPAIR_TIMEOUT=30 PR_WATCH_CONFLICT_TIMEOUT=30 \
    "$PRWATCH" "$REPO" "$pr" 2>&1 )
  RC=$?
}

# origin_tip — the PR branch's remote head; after a merge (which deletes the
# remote branch) the head it had when the mock merged it.
origin_tip() {
  if [ -s "$WORK/merged" ]; then cat "$WORK/merged"
  else git --git-dir="$ORIGIN" rev-parse feature/x 2>/dev/null; fi
}
# Not `grep -q`: under pipefail its early exit SIGPIPEs git log into a failure.
origin_has() { git --git-dir="$ORIGIN" log --format=%s "$(origin_tip)" 2>/dev/null | grep -x "$1" >/dev/null; }

# assert_rebased_with_human <tag>
assert_rebased_with_human() {
  local tag="$1"
  [ "$RC" = 0 ] || fail "$tag: expected rc 0, got $RC"
  origin_has human || fail "$tag: the other push's 'human' commit is gone from origin/feature/x"
  origin_has base2 || fail "$tag: origin/feature/x is not rebased onto the moved base"
  origin_has f1 || fail "$tag: the run's own commit is gone"
  [ -f "$WORK/merged" ] || fail "$tag: not merged"
}

# assert_diverged_hold <tag> <want-rc> <remote-head> <worktree-head>
assert_diverged_hold() {
  local tag="$1" want="$2" remote="$3" local_head="$4" p
  [ "$RC" = "$want" ] || fail "$tag: expected rc $want, got $RC"
  [ "$(git --git-dir="$ORIGIN" rev-parse feature/x)" = "$remote" ] || fail "$tag: origin/feature/x moved (something was pushed)"
  [ ! -f "$WORK/agent_ran" ] || fail "$tag: the agent ran"
  [ ! -f "$WORK/merged" ] || fail "$tag: merged"
  grep -q 'needs-human' "$WORK/gh.log" || fail "$tag: no needs-human label write"
  p=$(pr_held_problems "$WORK/comment" "$RD/state.jsonl" "$PR" worktree_diverged "$remote")
  [ -z "$p" ] || fail "$tag: $p"
  grep -q "$remote" "$WORK/comment" 2>/dev/null || fail "$tag: comment does not name the remote head"
  grep -q "$local_head" "$WORK/comment" 2>/dev/null || fail "$tag: comment does not name the worktree head"
  [ "$(jq -r .blocked_reason "$RD/run.json")" = "worktree_diverged_pr_$PR" ] \
    || fail "$tag: blocked_reason is '$(jq -r .blocked_reason "$RD/run.json")'"
  grep -q '"event":"pr_ci_repair_attempted"' "$RD/state.jsonl" && fail "$tag: a CI-repair attempt was spent"
  return 0
}

# --- a) rebase, stale tracking ref -----------------------------------------
echo "=== a: rebase, stale tracking ref ==="
WORK="$ROOT/a"; mkdir -p "$WORK"; setup "$WORK"; PR=501; seed_run "20261204-1000-issue-51" 51 $PR
make_gh "$WORK" BEHIND; CLAUDE=""
run_watch "$WORK" $PR; echo "$OUT" | sed 's/^/a| /' | tail -n 15
assert_rebased_with_human a

# --- a2) rebase, fresh tracking ref (the data-loss state) ------------------
echo "=== a2: rebase, fresh tracking ref ==="
WORK="$ROOT/a2"; mkdir -p "$WORK"; setup "$WORK"; PR=502; seed_run "20261204-1000-issue-52" 52 $PR
git -C "$WT" fetch -q origin feature/x
make_gh "$WORK" BEHIND; CLAUDE=""
run_watch "$WORK" $PR; echo "$OUT" | sed 's/^/a2| /' | tail -n 15
assert_rebased_with_human a2

# --- b) CI repair runs on the remote head ----------------------------------
echo "=== b: CI repair, stale tracking ref ==="
WORK="$ROOT/b"; mkdir -p "$WORK"; setup "$WORK"; PR=503; seed_run "20261204-1000-issue-53" 53 $PR
REMOTE_B=$(git --git-dir="$ORIGIN" rev-parse feature/x)
make_gh "$WORK" BLOCKED; make_claude "$WORK"
run_watch "$WORK" $PR; echo "$OUT" | sed 's/^/b| /' | tail -n 15
[ "$RC" = 0 ] || fail "b: expected rc 0, got $RC"
[ "$(cat "$WORK/agent_head" 2>/dev/null)" = "$REMOTE_B" ] \
  || fail "b: the agent ran on '$(cat "$WORK/agent_head" 2>/dev/null)', not the remote head $REMOTE_B"
git --git-dir="$ORIGIN" merge-base --is-ancestor "$REMOTE_B" "$(origin_tip)" 2>/dev/null \
  || fail "b: the other push's head is not an ancestor of the pushed head"
origin_has "fix: ci" || fail "b: the fix was not pushed"

# --- c) diverged worktree: both paths hold, nothing pushed -----------------
for path in rebase ci; do
  echo "=== c: diverged worktree ($path) ==="
  WORK="$ROOT/c-$path"; mkdir -p "$WORK"; setup "$WORK"
  if [ "$path" = rebase ]; then PR=504; want=6; make_gh "$WORK" BEHIND
  else PR=505; want=8; make_gh "$WORK" BLOCKED; fi
  seed_run "20261204-1000-issue-$PR" "$PR" $PR
  make_claude "$WORK"
  ( cd "$WT" && echo local > local.txt && git add local.txt && git commit -qm local )
  LOCAL_C=$(git -C "$WT" rev-parse HEAD)
  REMOTE_C=$(git --git-dir="$ORIGIN" rev-parse feature/x)
  run_watch "$WORK" $PR; echo "$OUT" | sed "s/^/c-$path| /" | tail -n 8
  assert_diverged_hold "c-$path" "$want" "$REMOTE_C" "$LOCAL_C"
  [ "$(git -C "$WT" rev-parse HEAD)" = "$LOCAL_C" ] || fail "c-$path: the worktree's local commit was moved"
done

# --- d) dirty worktree (behind, but not clean): held -----------------------
echo "=== d: dirty worktree ==="
WORK="$ROOT/d"; mkdir -p "$WORK"; setup "$WORK"; PR=506; seed_run "20261204-1000-issue-56" 56 $PR
make_gh "$WORK" BEHIND; CLAUDE=""
echo dirty >> "$WT/feature.txt"
LOCAL_D=$(git -C "$WT" rev-parse HEAD)
REMOTE_D=$(git --git-dir="$ORIGIN" rev-parse feature/x)
run_watch "$WORK" $PR; echo "$OUT" | sed 's/^/d| /' | tail -n 8
assert_diverged_hold d 6 "$REMOTE_D" "$LOCAL_D"

# --- e) a push lands during the rebase: the explicit lease refuses ----------
echo "=== e: push lands mid-rebase ==="
WORK="$ROOT/e"; mkdir -p "$WORK"; setup "$WORK"; PR=507; seed_run "20261204-1000-issue-57" 57 $PR
make_gh "$WORK" BEHIND; CLAUDE=""
# post-rewrite runs after the rebase, before the watcher's push: another push
# lands on the branch in between (and the worktree's tracking ref is refreshed,
# so a bare lease would have matched it).
cat > "$REPO/.git/hooks/post-rewrite" <<SH
#!/usr/bin/env bash
# A hook inherits GIT_DIR & co. of the worktree; the other clone needs its own.
unset \$(git rev-parse --local-env-vars)
( cd "$OTHER" && git checkout -q feature/x && git pull -q --ff-only origin feature/x \
  && echo late > late.txt && git add late.txt && git commit -qm late && git push -q origin feature/x ) >/dev/null 2>&1
git fetch -q origin feature/x >/dev/null 2>&1
exit 0
SH
chmod +x "$REPO/.git/hooks/post-rewrite"
run_watch "$WORK" $PR; echo "$OUT" | sed 's/^/e| /' | tail -n 8
[ "$RC" = 6 ] || fail "e: expected rc 6 (push refused), got $RC"
origin_has late || fail "e: the push that landed in between was overwritten"
origin_has human || fail "e: 'human' is gone from origin"
grep -q '"reason":"push_failed"' "$RD/state.jsonl" || fail "e: no push_failed event"
[ ! -f "$WORK/merged" ] || fail "e: merged"
# The failed push left nothing unpublished in the worktree: it is back on the
# remote head it was synced to (the `human` commit), not on the rebased commits.
[ "$(git -C "$WT" rev-parse HEAD)" = "$(git -C "$OTHER" rev-parse HEAD~1)" ] \
  || fail "e: the worktree was not reset to the synced remote head after the failed push"

# --- e2) the next tick recovers by itself (no hold) --------------------------
echo "=== e2: next tick after a failed push ==="
rm -f "$REPO/.git/hooks/post-rewrite"
: > "$WORK/gh.log"
run_watch "$WORK" $PR; echo "$OUT" | sed 's/^/e2| /' | tail -n 8
[ "$RC" = 0 ] || fail "e2: expected rc 0 (self-recovery), got $RC"
grep -q 'needs-human' "$WORK/gh.log" && fail "e2: a transient push failure was held for a human"
grep -q '"reason":"worktree_diverged"' "$RD/state.jsonl" && fail "e2: held as worktree_diverged"
origin_has late || fail "e2: the push that landed in between is gone"
origin_has base2 || fail "e2: not rebased onto the moved base"
[ -f "$WORK/merged" ] || fail "e2: not merged"

# --- the hold re-arms when the label is removed -----------------------------
# shellcheck source=../lib/pr-watch-lib.sh
. "$HERE/../lib/pr-watch-lib.sh"
pr_watch_handover blocked worktree_diverged_pr_504 || fail "pr_watch_handover does not re-arm worktree_diverged"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "pr-watch-worktree-sync: all passed" || echo "pr-watch-worktree-sync: FAILURES"
[ "$FAIL" -eq 0 ]
