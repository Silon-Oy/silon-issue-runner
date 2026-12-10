#!/usr/bin/env bash
# test-pr-watch-review-guide-cap.sh — a PR whose file list is at gh's cap is
# decided on its FULL file list (issue #558).
#
# `gh pr view --json files` lists at most 100 files, and the review-guide hold
# read every list at the cap as "changes REVIEW.md" — so every large PR waited
# for a human, under a comment that said it changed the guide. The watcher now
# completes such a list from the paginated REST listing before pr_decide:
#
#   A  132 files, none the guide       -> merged, no hold comment
#   B  132 files, one the guide        -> held, "muuttaa katselmointiohjetta"
#   C  the full listing fails          -> held, the comment says the list could
#                                         not be read; once per head
#   R  the full listing is rate-limited -> skipped: no hold, no comment
#   S  a PR under the cap              -> no listing call at all (CLAUDE.md §5.4)
#
# Plain bash, mocked gh, no network. Foreign host so P9 local cleanup is skipped.
#
# Run: bash tests/test-pr-watch-review-guide-cap.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
export PR_WATCH_TICK_LOG=/dev/null
PRWATCH="$HERE/../pr-watch.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

# shellcheck source=../lib/state.sh
. "$HERE/../lib/state.sh"
set +e

FAIL=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

ROOT_WORK=$(mktemp -d -t prwatch-rgcap.XXXXXX)
trap 'rm -rf "$ROOT_WORK"' EXIT

# new_case <name> <view-files> <api-mode> — api-mode: plain | guide | fail.
# Sets WORK, REPO, CALLS.
new_case() {
  WORK="$ROOT_WORK/$1"; mkdir -p "$WORK/bin" "$WORK/logs"
  REPO="$WORK/repo"
  git init -q "$REPO"
  git -C "$REPO" symbolic-ref HEAD refs/heads/main
  CALLS="$WORK/gh-calls.log"; : > "$CALLS"
  printf '%s' "$2" > "$WORK/view-files"
  printf '%s' "$3" > "$WORK/api-mode"
  : > "$WORK/comments.md"
  cat > "$WORK/bin/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
echo "gh \$*" >> "$CALLS"
W="$WORK"
case "\$*" in
  "api --paginate repos/"*"/pulls/"*"/files"*)
    case "\$(cat "\$W/api-mode")" in
      fail) echo "gh: Server Error (HTTP 502)" >&2; exit 1 ;;
      ratelimit) echo "gh: API rate limit exceeded (HTTP 403)" >&2; exit 1 ;;
      guide) seq 1 131 | sed 's/^/src\/f/'; echo REVIEW.md ;;
      *) seq 1 132 | sed 's/^/src\/f/' ;;
    esac
    exit 0 ;;
esac
case "\$1" in api) exit 0 ;; esac
case "\$1 \$2" in
  "pr view")
    jq -nc --argjson n "\$(cat "\$W/view-files")" \\
      '{state:"OPEN", isDraft:false, mergeable:"MERGEABLE", mergeStateStatus:"CLEAN",
        labels:[{name:"auto-merge"}], statusCheckRollup:[], headRefName:"feature/x",
        headRefOid:"aaaa111", baseRefName:"main",
        files:[range(0;\$n) | {path:"src/f\(.)"}]}'
    ;;
  "pr merge") echo "merged (mock)" ;;
  "pr comment") cat >> "\$W/comments.md" ;;
  "issue view") echo '{"state":"CLOSED"}' ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$WORK/bin/gh"
}

seed() {
  local rid="$1" issue="$2" pr="$3" rd tmp
  rd="$REPO/.claude/run-issues/$rid"
  state_init "$rd" "$rid" "$REPO" "$issue"
  state_set "$rd" "pr_url" "https://github.com/Silon-Oy/x/pull/$pr"
  state_set "$rd" "branch" "feature/x"
  tmp=$(mktemp); jq '.host = "some-other-host"' "$rd/run.json" > "$tmp"; mv "$tmp" "$rd/run.json"
  state_finalize "$rd" completed
  printf '%s' "$rd"
}

tick() {
  OUT=$( env PATH="$WORK/bin:$PATH" RUN_ISSUES_LOCK_ROOT="$WORK/locks" \
           RUN_ISSUES_LOG_DIR="$WORK/logs" \
           "$PRWATCH" "$REPO" "$1" 2>&1 )
  RC=$?
}
count() { grep -c "$1" "$2" 2>/dev/null || true; }

echo "=== A: 132 files, none the guide -> merged ==="
new_case A 100 plain
RD=$(seed "20261201-0900-issue-71" 71 711)
tick 711
check "A rc 0 (merged)" "$RC" "0"
check "A one merge call" "$(count '^gh pr merge' "$CALLS")" "1"
check "A one full-list call" "$(count 'pulls/711/files' "$CALLS")" "1"
check "A no hold comment" "$(count 'review-guide-hold' "$WORK/comments.md")" "0"
check "A run merged" "$(jq -r '.status' "$RD/run.json")" "merged"

echo "=== B: 132 files including the guide -> held as a change ==="
new_case B 100 guide
RD=$(seed "20261201-1000-issue-72" 72 722)
tick 722
check "B rc 4 (held)" "$RC" "4"
check "B no merge call" "$(count '^gh pr merge' "$CALLS")" "0"
grep -q 'muuttaa katselmointiohjetta' "$WORK/comments.md" 2>/dev/null \
  && pass "B comment says the PR changes the guide" || fail "B comment does not say it changes the guide"
grep -q 'ei saatu luettua' "$WORK/comments.md" 2>/dev/null \
  && fail "B comment claims an unreadable list" || pass "B comment does not claim an unreadable list"
grep -q '"reason":"SKIP_REVIEW_GUIDE".*"cause":"changes"' "$RD/state.jsonl" \
  && pass "B hold recorded with cause=changes" || fail "B hold not recorded with its cause"

echo "=== C: the full listing fails -> held as unreadable, once per head ==="
new_case C 100 fail
RD=$(seed "20261201-1100-issue-73" 73 733)
tick 733
check "C rc 4 (held)" "$RC" "4"
check "C no merge call" "$(count '^gh pr merge' "$CALLS")" "0"
grep -q 'ei saatu luettua kokonaan' "$WORK/comments.md" 2>/dev/null \
  && pass "C comment says the list could not be read" || fail "C comment does not name the unreadable list"
grep -q 'Tämä PR muuttaa katselmointiohjetta' "$WORK/comments.md" 2>/dev/null \
  && fail "C comment claims the PR changes the guide" || pass "C comment does not claim a guide change"
check "C one hold comment" "$(count 'review-guide-hold' "$WORK/comments.md")" "1"
grep -q '"reason":"SKIP_REVIEW_GUIDE".*"cause":"unreadable"' "$RD/state.jsonl" \
  && pass "C hold recorded with cause=unreadable" || fail "C hold not recorded with its cause"
tick 733
check "C2 repeat rc 4" "$RC" "4"
check "C2 still one hold comment" "$(count 'review-guide-hold' "$WORK/comments.md")" "1"
check "C2 still no merge call" "$(count '^gh pr merge' "$CALLS")" "0"
# The listing recovers on a later tick: the same head now merges.
printf 'plain' > "$WORK/api-mode"
tick 733
check "C3 recovered listing -> merged" "$RC" "0"

echo "=== R: the full listing is rate-limited -> skipped, not held ==="
new_case R 100 ratelimit
RD=$(seed "20261201-1300-issue-75" 75 755)
tick 755
check "R rc 4 (skipped)" "$RC" "4"
check "R no merge call" "$(count '^gh pr merge' "$CALLS")" "0"
check "R no hold comment" "$(count 'review-guide-hold' "$WORK/comments.md")" "0"
grep -q 'SKIP_REVIEW_GUIDE' "$RD/state.jsonl" \
  && fail "R rate-limited listing recorded as a hold" || pass "R no hold recorded"
[ -s "$WORK/logs/.rate-limit-backoff" ] \
  && pass "R shared backoff tripped" || fail "R shared backoff not tripped"

echo "=== S: a PR under the cap makes no listing call ==="
new_case S 12 plain
seed "20261201-1200-issue-74" 74 744 >/dev/null
tick 744
check "S rc 0 (merged)" "$RC" "0"
check "S no full-list call" "$(count 'pulls/.*/files' "$CALLS")" "0"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "pr-watch-review-guide-cap: all passed" || echo "pr-watch-review-guide-cap: FAILURES"
[ "$FAIL" -eq 0 ]
