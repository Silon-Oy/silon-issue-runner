#!/usr/bin/env bash
# test-pr-watch-draft.sh — the watcher never repeats a refused action on an
# unchanged head.
#
# Measured on one machine over three days: draft PRs were merge-attempted ~500
# times ("Pull Request is still a draft"; one PR 233 times), because GitHub
# reports a draft as CLEAN + MERGEABLE and nothing read isDraft. The same shape
# — the same action, the same head, the same refusal, every 300 s — also wrote
# 945 identical needs-human hold lines. This file pins:
#
#   U  pr_skip_is_repeat / pr_merge_failures (lib/pr-watch-lib.sh), pure reads.
#   D  a draft is never merged: logged and recorded once per head, silent on
#      the repeat, logged again on a new head, merged once marked ready.
#   H  a needs-human hold is logged and recorded once per head.
#   R  a re-armed handover run that is a draft is just as quiet on the repeat.
#   M  a merge GitHub keeps refusing on the same head is held for a human after
#      PR_WATCH_MERGE_FAIL_MAX refusals (a new head starts from zero), and the
#      held run is re-emitted by the scan and re-armed when the label goes.
#
# Plain bash, mocked gh, no network. Foreign host for the named-PR runs so P9
# local cleanup is skipped and the run-dir survives for assertions.
#
# Run: bash tests/test-pr-watch-draft.sh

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
# shellcheck source=../lib/host.sh
. "$HERE/../lib/host.sh"
THIS_HOST="$(runner_host)"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

# shellcheck source=../lib/pr-watch-lib.sh
. "$HERE/../lib/pr-watch-lib.sh"
# shellcheck source=../lib/state.sh
. "$STATE_LIB"
# lib/state.sh turns on errexit; this file collects every failure instead
# (CLAUDE.md §12), and the watcher's non-zero exits are the subject under test.
set +e

FAIL=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

ROOT_WORK=$(mktemp -d -t prwatch-draft.XXXXXX)
trap 'rm -rf "$ROOT_WORK"' EXIT

# ===========================================================================
# U — the two pure readers
# ===========================================================================
echo "=== U: pr_skip_is_repeat / pr_merge_failures ==="
J="$ROOT_WORK/u.jsonl"
pr_skip_is_repeat "$J" SKIP_DRAFT aaa && fail "U1 missing file is a repeat" || pass "U1 missing file is not a repeat"
printf '%s\n' '{"event":"pr_watch_skipped","data":{"reason":"SKIP_DRAFT","head":"aaa"}}' > "$J"
pr_skip_is_repeat "$J" SKIP_DRAFT aaa && pass "U2 same reason + head is a repeat" || fail "U2 same reason + head not a repeat"
pr_skip_is_repeat "$J" SKIP_DRAFT bbb && fail "U3 new head is a repeat" || pass "U3 new head is not a repeat"
pr_skip_is_repeat "$J" needs_human_held aaa && fail "U4 other reason is a repeat" || pass "U4 other reason is not a repeat"
pr_skip_is_repeat "$J" SKIP_DRAFT "" && fail "U5 empty head is a repeat" || pass "U5 empty head is never a repeat"
printf '%s\n' '{"event":"pr_classified","data":{"decision":"MERGE","head":"aaa"}}' >> "$J"
pr_skip_is_repeat "$J" SKIP_DRAFT aaa && fail "U6 another event after the skip still a repeat" || pass "U6 any later event ends the repeat"
printf '%s\n' '{"event":"pr_watch_skipped","data":{"reason":"SKIP_DRAFT","head":"aaa"' >> "$J"
pr_skip_is_repeat "$J" SKIP_DRAFT aaa && fail "U7 torn last line is a repeat" || pass "U7 torn last line is not a repeat"

M="$ROOT_WORK/m.jsonl"
check "U8 no file -> 0 failures" "$(pr_merge_failures "$M" aaa)" "0"
{
  printf '%s\n' '{"event":"pr_watch_skipped","data":{"reason":"merge_failed"}}'
  printf '%s\n' '{"event":"pr_watch_skipped","data":{"reason":"merge_failed","head":"aaa"}}'
  printf '%s\n' '{"event":"pr_watch_skipped","data":{"reason":"merge_failed","head":"bbb"}}'
  printf '%s\n' 'not json'
  printf '%s\n' '{"event":"pr_watch_skipped","data":{"reason":"merge_failed","head":"aaa"}}'
} > "$M"
check "U9 counts per head, ignores head-less and torn lines" "$(pr_merge_failures "$M" aaa)" "2"
check "U10 other head counted apart" "$(pr_merge_failures "$M" bbb)" "1"
check "U11 empty head -> 0" "$(pr_merge_failures "$M" "")" "0"
printf '%s\n' '{"event":"pr_merge_held","data":{"head":"aaa"}}' >> "$M"
printf '%s\n' '{"event":"pr_watch_skipped","data":{"reason":"merge_failed","head":"aaa"}}' >> "$M"
check "U12 a hold resets the count" "$(pr_merge_failures "$M" aaa)" "1"

# ===========================================================================
# Shared fixture: a repo, a run-dir and a gh mock driven by state files, so one
# test can move the PR between ticks (draft -> ready, new head, label removed).
# ===========================================================================

# new_case <name> — sets WORK, REPO, BIN, CALLS, STATE_DIR.
new_case() {
  WORK="$ROOT_WORK/$1"; mkdir -p "$WORK"
  REPO="$WORK/repo"
  git init -q "$REPO"
  git -C "$REPO" symbolic-ref HEAD refs/heads/main
  BIN="$WORK/bin"; mkdir -p "$BIN"
  CALLS="$WORK/gh-calls.log"; : > "$CALLS"
  STATE_DIR="$WORK/pr"; mkdir -p "$STATE_DIR"
  printf 'false' > "$STATE_DIR/draft"
  printf 'aaaa111' > "$STATE_DIR/head"
  printf '[{"name":"auto-merge"}]' > "$STATE_DIR/labels"
  printf 'ok' > "$STATE_DIR/merge"
  # gh mock. `pr view` builds the payload from the state files on every call;
  # `pr merge` refuses a draft exactly like GitHub does, or fails/succeeds per
  # the merge file; `api` (label writes) and `pr comment` are recorded.
  cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
echo "gh \$*" >> "$CALLS"
S="$STATE_DIR"
case "\$1" in
  api) exit 0 ;;
esac
case "\$1 \$2" in
  "pr view")
    jq -nc --argjson d "\$(cat "\$S/draft")" --arg h "\$(cat "\$S/head")" \\
      --argjson l "\$(cat "\$S/labels")" \\
      '{state:"OPEN", isDraft:\$d, mergeable:"MERGEABLE", mergeStateStatus:"CLEAN",
        labels:\$l, statusCheckRollup:[], headRefName:"feature/x", headRefOid:\$h,
        baseRefName:"main"}'
    ;;
  "pr merge")
    if [ "\$(cat "\$S/draft")" = "true" ]; then
      echo "GraphQL: Pull Request is still a draft (mergePullRequest)" >&2; exit 1
    fi
    if [ "\$(cat "\$S/merge")" = "fail" ]; then
      echo "GraphQL: Repository rule violations found (mergePullRequest)" >&2; exit 1
    fi
    echo "merged (mock)"
    ;;
  "pr comment") cat > "$WORK/comment.md" ;;
  "issue view") echo '{"state":"CLOSED"}' ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$BIN/gh"
}

# seed <rid> <issue> <pr> <status> [<blocked-reason>] [<host>] — echoes run-dir.
seed() {
  local rid="$1" issue="$2" pr="$3" status="$4" reason="${5:-}" host="${6:-some-other-host}"
  local rd="$REPO/.claude/run-issues/$rid" tmp
  state_init "$rd" "$rid" "$REPO" "$issue"
  state_set "$rd" "pr_url" "https://github.com/Silon-Oy/x/pull/$pr"
  state_set "$rd" "branch" "feature/x"
  tmp=$(mktemp); jq --arg h "$host" '.host = $h' "$rd/run.json" > "$tmp"; mv "$tmp" "$rd/run.json"
  if [ -n "$reason" ]; then state_finalize "$rd" "$status" "$reason"; else state_finalize "$rd" "$status"; fi
  printf '%s' "$rd"
}

# tick <target> [env...] — one watcher invocation; sets OUT and RC.
tick() {
  local target="$1"; shift
  OUT=$( env PATH="$BIN:$PATH" RUN_ISSUES_LOCK_ROOT="$WORK/locks" "$@" \
           "$PRWATCH" "$REPO" "$target" 2>&1 )
  RC=$?
}

lines() { wc -l < "$1" | tr -d ' '; }
merge_calls() { grep -c '^gh pr merge' "$CALLS" || true; }

# ===========================================================================
# D — a draft is skipped before any merge attempt, logged once per head
# ===========================================================================
echo "=== D: draft PR ==="
new_case D
RD=$(seed "20261101-0900-issue-91" 91 913 completed)
printf 'true' > "$STATE_DIR/draft"

tick 913
check "D1 draft -> rc 4" "$RC" "4"
check "D1 draft -> no merge attempt" "$(merge_calls)" "0"
printf '%s' "$OUT" | grep -q "classified: SKIP_DRAFT" && pass "D1 classified line logged" || fail "D1 no classified line"
printf '%s' "$OUT" | grep -q "is a draft (head aaaa111)" && pass "D1 draft skip logged with its head" || fail "D1 no draft skip line"
grep -q '"reason":"SKIP_DRAFT".*"head":"aaaa111"' "$RD/state.jsonl" && pass "D1 skip recorded with head" || fail "D1 skip not recorded with head"
check "D1 last decision SKIP_DRAFT" "$(pr_last_decision "$RD/state.jsonl")" "SKIP_DRAFT"
N1=$(lines "$RD/state.jsonl")

tick 913
check "D2 repeat -> rc 4" "$RC" "4"
check "D2 repeat -> still no merge attempt" "$(merge_calls)" "0"
check "D2 repeat writes nothing to state.jsonl" "$(lines "$RD/state.jsonl")" "$N1"
printf '%s' "$OUT" | grep -q "SKIP_DRAFT\|is a draft" && fail "D2 repeat logged the skip again" || pass "D2 repeat is silent"

printf 'bbbb222' > "$STATE_DIR/head"
tick 913
check "D3 new head -> rc 4" "$RC" "4"
printf '%s' "$OUT" | grep -q "is a draft (head bbbb222)" && pass "D3 new head logged once" || fail "D3 new head not logged"
check "D3 new head recorded (trio)" "$(lines "$RD/state.jsonl")" "$((N1 + 3))"
check "D3 still no merge attempt" "$(merge_calls)" "0"

printf 'false' > "$STATE_DIR/draft"
tick 913
check "D4 marked ready -> merged (rc 0)" "$RC" "0"
check "D4 one merge call" "$(merge_calls)" "1"
check "D4 run finalized merged" "$(jq -r '.status' "$RD/run.json")" "merged"

# ===========================================================================
# H — a needs-human hold is logged and recorded once per head
# ===========================================================================
echo "=== H: needs-human hold ==="
new_case H
RD=$(seed "20261101-1000-issue-92" 92 922 blocked "ci_repair_failed_pr_922")
printf '[{"name":"auto-merge"},{"name":"needs-human"}]' > "$STATE_DIR/labels"

tick 922
check "H1 held -> rc 4" "$RC" "4"
printf '%s' "$OUT" | grep -q "held by needs-human" && pass "H1 hold logged" || fail "H1 hold not logged"
check "H1 one hold event" "$(grep -c '"reason":"needs_human_held"' "$RD/state.jsonl")" "1"

tick 922
check "H2 repeat -> rc 4" "$RC" "4"
printf '%s' "$OUT" | grep -q "held by needs-human" && fail "H2 repeat logged the hold again" || pass "H2 repeat is silent"
check "H2 still one hold event" "$(grep -c '"reason":"needs_human_held"' "$RD/state.jsonl")" "1"

printf 'cccc333' > "$STATE_DIR/head"
tick 922
printf '%s' "$OUT" | grep -q "held by needs-human" && pass "H3 new head logged" || fail "H3 new head not logged"
check "H3 two hold events" "$(grep -c '"reason":"needs_human_held"' "$RD/state.jsonl")" "2"
check "H never merge-attempted while held" "$(merge_calls)" "0"

# A handover run whose label a human removed, while the PR is (still) a draft:
# the re-armed line belongs to the same once-per-head record as the skip.
echo "=== R: re-armed draft ==="
new_case R
RD=$(seed "20261101-1030-issue-95" 95 955 blocked "ci_repair_failed_pr_955")
printf 'true' > "$STATE_DIR/draft"
tick 955
printf '%s' "$OUT" | grep -q "re-armed after handover" && pass "R1 re-armed logged" || fail "R1 re-armed not logged"
printf '%s' "$OUT" | grep -q "classified: SKIP_DRAFT" && pass "R1 draft classified" || fail "R1 not classified SKIP_DRAFT"
tick 955
printf '%s' "$OUT" | grep -q "re-armed\|SKIP_DRAFT" && fail "R2 repeat logged again" || pass "R2 repeat is silent"
check "R never merge-attempted" "$(merge_calls)" "0"

# ===========================================================================
# M — a merge refused on the same head is held after the cap
# ===========================================================================
echo "=== M: repeated merge refusal ==="
new_case M
RD=$(seed "20261101-1100-issue-93" 93 933 completed)
printf 'fail' > "$STATE_DIR/merge"

tick 933 PR_WATCH_MERGE_FAIL_MAX=2
check "M1 refused -> rc 5" "$RC" "5"
printf '%s' "$OUT" | grep -q "merge refused on head aaaa111 (1/2)" && pass "M1 refusal counted 1/2" || fail "M1 refusal not counted"
grep -q 'labels\[\]=needs-human' "$CALLS" && fail "M1 held after one refusal" || pass "M1 not held after one refusal"

printf 'dddd444' > "$STATE_DIR/head"
tick 933 PR_WATCH_MERGE_FAIL_MAX=2
check "M2 new head refused -> rc 5" "$RC" "5"
printf '%s' "$OUT" | grep -q "merge refused on head dddd444 (1/2)" && pass "M2 new head starts from zero" || fail "M2 new head did not restart the count"
check "M2 still completed" "$(jq -r '.status' "$RD/run.json")" "completed"

tick 933 PR_WATCH_MERGE_FAIL_MAX=2
check "M3 cap reached -> rc 5" "$RC" "5"
grep -q 'labels\[\]=needs-human' "$CALLS" && pass "M3 needs-human added" || fail "M3 needs-human not added"
check "M3 run blocked for the hold" "$(jq -r '.blocked_reason' "$RD/run.json")" "merge_failed_pr_933"
grep -q '"event":"pr_merge_held"' "$RD/state.jsonl" && pass "M3 hold recorded" || fail "M3 no pr_merge_held event"
grep -q "Repository rule violations" "$WORK/comment.md" 2>/dev/null && pass "M3 comment quotes GitHub's reason" || fail "M3 comment missing GitHub's reason"
PROBLEMS=$(pr_held_problems "$WORK/comment.md" "$RD/state.jsonl" 933 merge_failed dddd444)
[ -z "$PROBLEMS" ] && pass "M3 hold marker and pr_held event" || fail "M3 hold: $PROBLEMS"
CALLS_HELD=$(merge_calls)

# The label is now on the PR: the run is held, the merge is not attempted again.
printf '[{"name":"auto-merge"},{"name":"needs-human"}]' > "$STATE_DIR/labels"
tick 933 PR_WATCH_MERGE_FAIL_MAX=2
check "M4 held -> rc 4" "$RC" "4"
check "M4 no merge attempt while held" "$(merge_calls)" "$CALLS_HELD"

# A human fixes the cause and removes the label: re-armed, merged.
printf '[{"name":"auto-merge"}]' > "$STATE_DIR/labels"
printf 'ok' > "$STATE_DIR/merge"
tick 933 PR_WATCH_MERGE_FAIL_MAX=2
check "M5 re-armed -> merged (rc 0)" "$RC" "0"
printf '%s' "$OUT" | grep -q "re-armed after handover" && pass "M5 re-armed" || fail "M5 not re-armed"
check "M5 run finalized merged" "$(jq -r '.status' "$RD/run.json")" "merged"

# The scan re-emits a held merge_failed run (it must not be stranded).
echo "=== M6: scan re-emits merge_failed* runs ==="
new_case M6
seed "20261101-1200-issue-94" 94 944 blocked "merge_failed_pr_944" "$THIS_HOST" >/dev/null
printf '[{"name":"auto-merge"},{"name":"needs-human"}]' > "$STATE_DIR/labels"
tick scan
printf '%s' "$OUT" | grep -q "candidates=1" && pass "M6 held run is a scan candidate" || fail "M6 held run not emitted"
printf '%s' "$OUT" | grep -q "PR #944 held by needs-human" && pass "M6 held run processed and held" || fail "M6 held run not held"
check "M6 no merge attempt" "$(merge_calls)" "0"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "pr-watch-draft: all passed" || echo "pr-watch-draft: FAILURES"
[ "$FAIL" -eq 0 ]
