#!/usr/bin/env bash
# test-pr-watch-conflict-ci-timeout.sh — P5 rebase path when CI does NOT give a
# verdict after the push (issue #525).
#
# pr_wait_ci_green used to return the same 1 for red CI, a wait that ran out and
# a head that moved on, and all three became the ci_red_after_resolution hold
# whose comment claims CI did not go green. Two cases here, the third (red) is
# tests/test-pr-watch-conflict-ci-red.sh, unchanged:
#   (a) timeout: the revalidation rollup stays PENDING on the pushed head ⇒
#       rc 4, no hold, the run stays completed, pr_ci_wait_timeout on the pushed
#       head. A second invocation (WAIT_CI on the same still-pending head) with
#       PR_WATCH_CI_NO_REPORT_MAX=2 holds as ci_not_reported, and its comment
#       says CI did not report — not that it was red.
#   (b) head changed: the revalidation reads a third head (someone pushed on
#       top of the watcher's push) ⇒ rc 4 at once, no hold, the run stays
#       completed, a pr_watch_skipped reason=ci_head_changed event.
# Before #525 both ended in rc 6 with the ci_red_after_resolution hold.
#
# Repo layout as in test-pr-watch-conflict-ci-red.sh: a conflict-free rebase.
#
# Run: bash tests/test-pr-watch-conflict-ci-timeout.sh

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
  echo "SKIP: jq not installed"
  exit 0
fi

WORK=$(mktemp -d -t prwatch-ci-timeout.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

OTHER=cccccccccccccccccccccccccccccccccccccccc
FAIL=0
fail() { echo "FAIL $*"; FAIL=1; }

# setup <dir> — a clone whose feature branch rebases cleanly onto a moved main,
# a gh mock driven by <dir>/mode, and a completed run. Sets REPO WT RD BIN.
setup() {
  local d="$1"
  local origin="$d/origin.git"
  REPO="$d/repo"
  git init -q --bare "$origin"
  git -C "$origin" symbolic-ref HEAD refs/heads/main
  git init -q "$REPO"
  git -C "$REPO" symbolic-ref HEAD refs/heads/main
  (
    cd "$REPO" || exit 1
    git config user.email t@t.t; git config user.name t
    git remote add origin "$origin"
    echo "base" > f.txt
    git add f.txt; git commit -qm init
    git push -q origin main
    git checkout -q -b feature/x
    echo "feature work" > g.txt
    git add g.txt; git commit -qm feature
    git push -q origin feature/x
    git checkout -q main
    echo "main moved" > f.txt
    git commit -qam mainmove
    git push -q origin main
  )
  WT="$d/wt-feature"
  ( cd "$REPO" && git worktree add -q "$WT" feature/x )
  PRE=$(git -C "$WT" rev-parse HEAD)

  BIN="$d/bin"; mkdir -p "$BIN"
  : > "$d/labels.log"
  echo behind > "$d/mode"
  # Modes:
  #   behind  — classification BEHIND with the pre-rebase head (⇒ REBASE);
  #             revalidation per $d/reval (pending | other).
  #   waitci  — classification CLEAN, PENDING rollup on the worktree head (⇒ WAIT_CI).
  cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
case "\$1" in
  api) printf '%s\n' "\$*" >> "$d/labels.log"; exit 0 ;;
esac
PENDING='[{"__typename":"CheckRun","name":"e2e","status":"IN_PROGRESS","conclusion":null}]'
case "\$1 \$2" in
  "pr view")
    if printf '%s' "\$*" | grep -q mergeable; then
      if [ "\$(cat "$d/mode")" = behind ]; then
        echo '{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"BEHIND","labels":[{"name":"auto-merge"}],"statusCheckRollup":[{"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"SUCCESS"}],"headRefName":"feature/x","headRefOid":"$PRE","baseRefName":"main"}'
      else
        echo '{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","labels":[{"name":"auto-merge"}],"statusCheckRollup":'"\$PENDING"',"headRefName":"feature/x","headRefOid":"'"\$(git -C "$WT" rev-parse HEAD)"'","baseRefName":"main"}'
      fi
    elif [ "\$(cat "$d/reval")" = other ]; then
      echo '{"headRefOid":"$OTHER","statusCheckRollup":[{"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"SUCCESS"}]}'
    else
      echo '{"headRefOid":"'"\$(git -C "$WT" rev-parse HEAD)"'","statusCheckRollup":'"\$PENDING"'}'
    fi
    ;;
  "pr comment") cat > "$d/comment.md" ;;
  "pr merge")   touch "$d/merge_called" ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$BIN/gh"

  local rid="20261204-1200-issue-77"
  RD="$REPO/.claude/run-issues/$rid"
  # shellcheck source=../lib/state.sh
  . "$STATE_LIB"
  state_init "$RD" "$rid" "$REPO" "77"
  state_set "$RD" "pr_url" "https://github.com/Silon-Oy/dotfiles/pull/777"
  state_set "$RD" "worktree_path" "$WT"
  state_set "$RD" "branch" "feature/x"
  state_finalize "$RD" "completed"
}

# watch <dir> — one pr-watch invocation; sets RC and OUT.
# RC is captured with `||`, so a nonzero exit never trips an inherited `set -e`.
watch() {
  RC=0
  OUT=$( PATH="$BIN:$PATH" RUN_ISSUES_LOCK_ROOT="$1/locks" \
         PR_WATCH_ENABLE_CONFLICT_RESOLUTION=1 PR_WATCH_CI_MAX_POLLS=1 PR_WATCH_CI_POLL_SECS=0 \
         "$PRWATCH" "$REPO" 777 2>&1 ) || RC=$?
}

# no_hold <case> <dir> — the run was neither held nor merged.
no_hold() {
  [ ! -f "$2/merge_called" ] || fail "$1: merged without a CI verdict"
  [ ! -f "$2/comment.md" ] || fail "$1: PR commented: $(cat "$2/comment.md")"
  ! grep -q 'needs-human' "$2/labels.log" || fail "$1: needs-human label attached"
  [ "$(jq -r '.status' "$RD/run.json")" = completed ] || fail "$1: run status $(jq -r '.status' "$RD/run.json"), want completed"
  ! jq -e -s 'any(.[]; .event == "pr_held")' "$RD/state.jsonl" >/dev/null 2>&1 || fail "$1: pr_held recorded"
}

echo "--- (a) CI gives no verdict after the rebase push ---"
A="$WORK/a"; mkdir -p "$A"; setup "$A"; echo pending > "$A/reval"
PR_WATCH_CI_NO_REPORT_MAX=2 watch "$A"
echo "$OUT" | tail -n 5
PUSHED=$(git -C "$WT" rev-parse HEAD)
[ "$PUSHED" != "$PRE" ] || fail "(a): the rebase did not move the head"
[ "$RC" = 4 ] || fail "(a): rc $RC, want 4 (re-check next tick, not a hold)"
no_hold "(a)" "$A"
jq -e -s --arg h "$PUSHED" 'any(.[]; .event == "pr_ci_wait_timeout" and .data.head == $h and .data.source == "wait")' \
  "$RD/state.jsonl" >/dev/null 2>&1 || fail "(a): no pr_ci_wait_timeout on the pushed head"

# Next tick: the same pushed head, CI still pending ⇒ WAIT_CI counts round 2/2.
echo waitci > "$A/mode"
export PR_WATCH_CI_NO_REPORT_MAX=2
watch "$A"
unset PR_WATCH_CI_NO_REPORT_MAX
echo "$OUT" | tail -n 5
[ "$RC" = 8 ] || fail "(a) round 2: rc $RC, want 8 (ci_not_reported hold)"
[ ! -f "$A/merge_called" ] || fail "(a) round 2: merged"
grep -q 'labels\[\]=needs-human' "$A/labels.log" || fail "(a) round 2: needs-human not attached"
[ "$(jq -r '.status' "$RD/run.json")" = blocked ] || fail "(a) round 2: status not blocked"
[ "$(jq -r '.blocked_reason' "$RD/run.json")" = ci_not_reported_pr_777 ] || fail "(a) round 2: blocked_reason $(jq -r '.blocked_reason' "$RD/run.json")"
PROBLEMS=$(pr_held_problems "$A/comment.md" "$RD/state.jsonl" 777 ci_not_reported "$PUSHED")
[ -z "$PROBLEMS" ] || fail "(a) round 2 hold: $PROBLEMS"
grep -q 'ei raportoinut' "$A/comment.md" || fail "(a) round 2: comment does not say CI did not report"
! grep -q 'ei vihreytynyt\|CI on punainen' "$A/comment.md" || fail "(a) round 2: comment claims red CI"
grep -q 'PR_WATCH_CI_NO_REPORT_MAX' "$A/comment.md" || fail "(a) round 2: comment does not name the limit"

# A WAIT_CI tick on a head the watcher never waited on does not count.
echo "--- (a') WAIT_CI without a timed-out wait is unchanged ---"
A2="$WORK/a2"; mkdir -p "$A2"; setup "$A2"; echo pending > "$A2/reval"; echo waitci > "$A2/mode"
PR_WATCH_CI_NO_REPORT_MAX=1 watch "$A2"
[ "$RC" = 4 ] || fail "(a'): rc $RC, want 4"
no_hold "(a')" "$A2"
! jq -e -s 'any(.[]; .event == "pr_ci_wait_timeout")' "$RD/state.jsonl" >/dev/null 2>&1 \
  || fail "(a'): pr_ci_wait_timeout recorded for a head the watcher never pushed"

echo "--- (b) the head moved on during the wait ---"
B="$WORK/b"; mkdir -p "$B"; setup "$B"; echo other > "$B/reval"
watch "$B"
echo "$OUT" | tail -n 5
[ "$RC" = 4 ] || fail "(b): rc $RC, want 4 (re-decide on the new head next tick)"
no_hold "(b)" "$B"
jq -e -s 'any(.[]; .event == "pr_watch_skipped" and .data.reason == "ci_head_changed" and .data.path == "rebase")' \
  "$RD/state.jsonl" >/dev/null 2>&1 || fail "(b): no pr_watch_skipped reason=ci_head_changed"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "pr-watch-conflict-ci-timeout: all passed" || echo "pr-watch-conflict-ci-timeout: FAILURES"
[ "$FAIL" -eq 0 ]
