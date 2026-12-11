#!/usr/bin/env bash
# test-pr-watch-base-sync.sh — the watcher never merges a PR whose head lacks
# the base branch's current tip (issue #560).
#
# GitHub reports a behind but conflict-free PR as CLEAN unless branch protection
# requires up-to-date branches, so pr_decide's MERGE alone let a green CI that
# ran against an older base reach the default branch. This file pins:
#
#   U    pr_base_sync_verdict (lib/pr-watch-lib.sh), the one definition.
#   i    up to date: merged, bound to the compared head (--match-head-commit).
#   ii   behind, conflict resolution OFF: update-branch once with
#        expected_head_sha, no merge, rc 4, pr_base_updated recorded; the next
#        tick (head still pending CI) waits, and once green + up to date merges
#        without a second update.
#   iii  same with conflict resolution ON.
#   iv   conflict (DIRTY), resolution OFF: no compare, no update, no merge.
#   v    compare fails: fail-closed, no update, no merge, base_compare_failed.
#   vi   update-branch refused (422): no merge, base_update_failed.
#   vii  compare hangs past PR_WATCH_BASE_SYNC_TIMEOUT: fail-closed, bounded.
#
# Plain bash, mocked gh, no network. Foreign host so P9 local cleanup is
# skipped and the run-dir survives for assertions.
#
# Run: bash tests/test-pr-watch-base-sync.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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

# shellcheck source=../lib/pr-watch-lib.sh
. "$HERE/../lib/pr-watch-lib.sh"
# shellcheck source=../lib/preflight.sh
. "$HERE/../lib/preflight.sh"
# shellcheck source=../lib/state.sh
. "$STATE_LIB"
# lib/state.sh turns on errexit; this file collects every failure instead
# (CLAUDE.md §12), and the watcher's non-zero exits are the subject under test.
set +e

FAIL=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

# ===========================================================================
# U — pr_base_sync_verdict
# ===========================================================================
echo "=== U: pr_base_sync_verdict ==="
check "U 0 is up to date"        "$(pr_base_sync_verdict 0)"    UP_TO_DATE
check "U 00 is up to date"       "$(pr_base_sync_verdict 00)"   UP_TO_DATE
check "U 1 needs an update"      "$(pr_base_sync_verdict 1)"    UPDATE
check "U 37 needs an update"     "$(pr_base_sync_verdict 37)"   UPDATE
check "U 08 is a number, not octal" "$(pr_base_sync_verdict 08)" UPDATE
check "U empty is unknown"       "$(pr_base_sync_verdict '')"   UNKNOWN
check "U missing arg is unknown" "$(pr_base_sync_verdict)"      UNKNOWN
check "U null is unknown"        "$(pr_base_sync_verdict null)" UNKNOWN
check "U negative is unknown"    "$(pr_base_sync_verdict -1)"   UNKNOWN
check "U junk is unknown"        "$(pr_base_sync_verdict '2 x')" UNKNOWN

ROOT_WORK=$(mktemp -d -t prwatch-basesync.XXXXXX)
trap 'rm -rf "$ROOT_WORK"' EXIT

HEAD_SHA="aaaa1111bbbb2222cccc3333dddd4444eeee5555"
NEW_SHA="ffff6666aaaa7777bbbb8888cccc9999dddd0000"

# new_case <name> — fresh repo, gh mock and state files. The mock's behaviour
# is read from files on every call so a case can change it between ticks:
#   head      the PR's headRefOid
#   merge     mergeStateStatus (CLEAN / DIRTY)
#   ci        statusCheckRollup conclusion (SUCCESS / PENDING)
#   compare   behind_by to answer, or "fail" / "junk" / "hang"
#   update    "ok" (moves head to NEW_SHA, CI pending) or "fail" (422)
new_case() {
  WORK="$ROOT_WORK/$1"; mkdir -p "$WORK"
  REPO="$WORK/repo"
  git init -q "$REPO"
  git -C "$REPO" symbolic-ref HEAD refs/heads/main
  BIN="$WORK/bin"; mkdir -p "$BIN"
  CALLS="$WORK/gh-calls.log"; : > "$CALLS"
  S="$WORK/pr"; mkdir -p "$S"
  printf '%s' "$HEAD_SHA" > "$S/head"
  printf 'CLEAN' > "$S/merge"
  printf 'SUCCESS' > "$S/ci"
  printf '0' > "$S/compare"
  printf 'ok' > "$S/update"
  cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
echo "gh \$*" >> "$CALLS"
S="$S"
case "\$*" in
  "api repos/"*"/compare/"*)
    c=\$(cat "\$S/compare")
    case "\$c" in
      fail) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
      junk) echo '{"status":"diverged"}' ;;
      hang) exec sleep 30 ;;
      *) printf '{"status":"behind","ahead_by":1,"behind_by":%s}\n' "\$c" ;;
    esac
    exit 0
    ;;
  "api -X PUT repos/"*"/update-branch"*)
    if [ "\$(cat "\$S/update")" = "fail" ]; then
      echo "gh: expected head sha didn't match current head ref. (HTTP 422)" >&2; exit 1
    fi
    printf '%s' "$NEW_SHA" > "\$S/head"
    printf 'PENDING' > "\$S/ci"
    printf '0' > "\$S/compare"
    echo '{"message":"Updating pull request branch.","url":"https://github.com/o/r/pull/1"}'
    exit 0
    ;;
esac
case "\$1" in
  api) exit 0 ;;
esac
case "\$1 \$2" in
  "pr view")
    ci=\$(cat "\$S/ci")
    if [ "\$ci" = PENDING ]; then
      roll='[{"__typename":"CheckRun","name":"t","status":"IN_PROGRESS","conclusion":""}]'
    else
      roll='[{"__typename":"CheckRun","name":"t","status":"COMPLETED","conclusion":"SUCCESS"}]'
    fi
    jq -nc --arg h "\$(cat "\$S/head")" --arg m "\$(cat "\$S/merge")" --argjson r "\$roll" \\
      '{state:"OPEN", isDraft:false, mergeable:(if \$m == "DIRTY" then "CONFLICTING" else "MERGEABLE" end),
        mergeStateStatus:\$m, labels:[{name:"auto-merge"}], statusCheckRollup:\$r,
        headRefName:"feature/x", headRefOid:\$h, baseRefName:"main", files:[]}'
    ;;
  "pr merge") echo "merged (mock)" ;;
  "issue view") echo '{"state":"CLOSED"}' ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$BIN/gh"
  RD="$REPO/.claude/run-issues/20261210-1500-issue-71"
  state_init "$RD" "20261210-1500-issue-71" "$REPO" 71
  state_set "$RD" "pr_url" "https://github.com/Silon-Oy/x/pull/711"
  state_set "$RD" "branch" "feature/x"
  local tmp; tmp=$(mktemp); jq '.host = "some-other-host"' "$RD/run.json" > "$tmp"; mv "$tmp" "$RD/run.json"
  state_finalize "$RD" completed
}

# tick [env...] — one watcher invocation on PR 711; sets OUT and RC.
tick() {
  OUT=$( env PATH="$BIN:$PATH" RUN_ISSUES_LOCK_ROOT="$WORK/locks" "$@" \
           "$PRWATCH" "$REPO" 711 2>&1 )
  RC=$?
}

count() { grep -c -- "$1" "$CALLS" 2>/dev/null || true; }
events() { grep -c -- "$1" "$RD/state.jsonl" 2>/dev/null || true; }

# ===========================================================================
# i — up to date: merge, bound to the compared head
# ===========================================================================
echo "=== i: up to date ==="
new_case i
tick
check "i rc" "$RC" 0
check "i one compare" "$(count '/compare/main\.\.\.'"$HEAD_SHA")" 1
check "i no update-branch" "$(count 'update-branch')" 0
check "i merged once" "$(count '^gh pr merge')" 1
check "i merge bound to the compared head" "$(count "^gh pr merge 711 --rebase --match-head-commit $HEAD_SHA")" 1
echo "$OUT" | grep -q "contains the current tip of main" && pass "i decision logged" || fail "i decision not logged"

# ===========================================================================
# ii / iii — behind and conflict-free: update, wait for fresh green CI, merge
# ===========================================================================
for res in 0 1; do
  c=ii; [ "$res" = 1 ] && c=iii
  echo "=== $c: behind, conflict resolution $res ==="
  new_case "$c"
  printf '2' > "$S/compare"
  tick PR_WATCH_ENABLE_CONFLICT_RESOLUTION="$res"
  check "$c rc (not merged)" "$RC" 4
  check "$c one compare" "$(count '/compare/')" 1
  check "$c update-branch once" "$(count 'update-branch')" 1
  check "$c update bound to the head" "$(count "update-branch -f expected_head_sha=$HEAD_SHA")" 1
  check "$c no merge" "$(count '^gh pr merge')" 0
  check "$c pr_base_updated recorded" "$(events '"event":"pr_base_updated"')" 1
  echo "$OUT" | grep -q "is behind main by 2 commit(s)" && pass "$c decision logged" || fail "$c decision not logged"

  # Next tick: the updated head's CI is pending — wait, no compare, no update.
  : > "$CALLS"
  tick PR_WATCH_ENABLE_CONFLICT_RESOLUTION="$res"
  check "$c pending tick rc" "$RC" 4
  check "$c pending tick: no update" "$(count 'update-branch')" 0
  check "$c pending tick: no merge" "$(count '^gh pr merge')" 0

  # CI green on the updated head, which now contains the base: merge, no second update.
  printf 'SUCCESS' > "$S/ci"
  : > "$CALLS"
  tick PR_WATCH_ENABLE_CONFLICT_RESOLUTION="$res"
  check "$c green tick rc" "$RC" 0
  check "$c green tick: no second update (idempotent)" "$(count 'update-branch')" 0
  check "$c merged on the updated head" "$(count "^gh pr merge 711 --rebase --match-head-commit $NEW_SHA")" 1
done

# ===========================================================================
# iv — conflict, resolution OFF: today's hold, no compare, no update
# ===========================================================================
echo "=== iv: conflict ==="
new_case iv
printf 'DIRTY' > "$S/merge"
printf '3' > "$S/compare"
tick PR_WATCH_ENABLE_CONFLICT_RESOLUTION=0
check "iv rc" "$RC" 4
echo "$OUT" | grep -q "classified: WAIT_DIRTY" && pass "iv WAIT_DIRTY" || fail "iv not WAIT_DIRTY"
check "iv no compare" "$(count '/compare/')" 0
check "iv no update" "$(count 'update-branch')" 0
check "iv no merge" "$(count '^gh pr merge')" 0

# ===========================================================================
# v — compare fails / junk: fail-closed
# ===========================================================================
for mode in fail junk; do
  echo "=== v: compare $mode ==="
  new_case "v-$mode"
  printf '%s' "$mode" > "$S/compare"
  tick
  check "v $mode rc" "$RC" 4
  check "v $mode no update" "$(count 'update-branch')" 0
  check "v $mode no merge" "$(count '^gh pr merge')" 0
  check "v $mode base_compare_failed recorded" "$(events 'base_compare_failed')" 1
  echo "$OUT" | grep -q "base compare failed — not merging" && pass "v $mode logged" || fail "v $mode not logged"
done

# ===========================================================================
# vi — update-branch refused: no merge
# ===========================================================================
echo "=== vi: update refused ==="
new_case vi
printf '1' > "$S/compare"
printf 'fail' > "$S/update"
tick
check "vi rc" "$RC" 4
check "vi update attempted once" "$(count 'update-branch')" 1
check "vi no merge" "$(count '^gh pr merge')" 0
check "vi base_update_failed recorded" "$(events 'base_update_failed')" 1
check "vi no pr_base_updated" "$(events '"event":"pr_base_updated"')" 0
echo "$OUT" | grep -q "branch update refused — not merging" && pass "vi logged with gh's reason" || fail "vi not logged"
echo "$OUT" | grep -q "HTTP 422" && pass "vi gh's error text kept" || fail "vi gh's error text dropped"

# ===========================================================================
# vii — the compare hangs: bounded and fail-closed
# ===========================================================================
echo "=== vii: compare timeout ==="
if [ -z "$(preflight_timeout_bin)" ]; then
  echo "SKIP: vii — no timeout binary (timeout/gtimeout) on this machine"
else
  new_case vii
  printf 'hang' > "$S/compare"
  start=$(date +%s)
  tick PR_WATCH_BASE_SYNC_TIMEOUT=1
  took=$(( $(date +%s) - start ))
  check "vii rc" "$RC" 4
  check "vii no merge" "$(count '^gh pr merge')" 0
  check "vii no update" "$(count 'update-branch')" 0
  check "vii base_compare_failed recorded" "$(events 'base_compare_failed')" 1
  if [ "$took" -lt 20 ]; then pass "vii bounded (${took}s)"; else fail "vii not bounded (${took}s)"; fi
fi

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "pr-watch-base-sync: all passed" || echo "pr-watch-base-sync: FAILURES"
[ "$FAIL" -eq 0 ]
