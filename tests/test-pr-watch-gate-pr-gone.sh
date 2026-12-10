#!/usr/bin/env bash
# test-pr-watch-gate-pr-gone.sh — a merge gate whose PR is merged or closed by a
# human while the gate's review or fix call runs (issue #460). The PR's state is
# read again before every late write of the gate (_pr_gate_pr_gone): a hold
# (label, comment, blocked finalize) or a fix push. A MERGED/CLOSED PR aborts the
# gate with merge_gate_aborted and rc 4 — the run is not finalized, the next tick
# classifies the PR SKIP_CLOSED like any PR merged elsewhere.
#
#   A) fix makes no commit, PR MERGED during it  -> no label, comment, push;
#                                                   run.json untouched, rc 4,
#                                                   tick: virheet 0, pidatetty 0
#   B) fix commits, PR MERGED before the push    -> no push (origin head as before)
#   C) PR CLOSED during the fix                  -> reason=pr_closed, no hold
#   D) state read fails                          -> fail-closed: held as before
#
# Same fixture as tests/test-pr-watch-review-gate.sh (the review gate, run by
# heavy-run): the gh shim answers `pr view --json state` from $WORK/pr-state,
# which the stub fix agent rewrites to simulate the human merge mid-call.
#
# Run: bash tests/test-pr-watch-gate-pr-gone.sh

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

HEAVY_LABELS='[{"name":"auto-run"},{"name":"auto-merge"},{"name":"heavy-run"}]'

# setup <name> [<issue-labels-json>|none] — origin + repo + feature worktree +
# completed run (FOREIGN host) whose issue.json carries the labels (default:
# heavy-run; `none` writes no issue.json), a gh shim and the stub agent. Sets
# WORK REPO WT ORIGIN RD BIN.
setup() {
  WORK=$(mktemp -d -t prwatch-gategone-"$1".XXXXXX)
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
    echo "feature (off by one)" > f.txt
    git commit -qam feature
    git push -q origin feature/x
    git checkout -q main
  )
  ( cd "$REPO" && git worktree add -q "$WT" feature/x )

  RD="$REPO/.claude/run-issues/20261030-1200-issue-5"
  # shellcheck source=../lib/state.sh
  . "$STATE_LIB"
  state_init "$RD" "20261030-1200-issue-5" "$REPO" "5"
  state_set "$RD" "pr_url" "https://github.com/Silon-Oy/x/pull/55"
  state_set "$RD" "worktree_path" "$WT"
  state_set "$RD" "branch" "feature/x"
  state_set "$RD" "confirmed_hypothesis" "H2 the loop bound is inclusive"
  local tmp; tmp=$(mktemp); jq '.host = "some-other-host"' "$RD/run.json" > "$tmp"; mv "$tmp" "$RD/run.json"
  state_finalize "$RD" "completed"
  local labels="${2:-$HEAVY_LABELS}"
  if [ "$labels" != none ]; then
    jq -n --argjson l "$labels" \
      '{title:"Pagination drops the last row",body:"Hyväksymiskriteeri: viimeinen rivi näkyy.",comments:[],labels:$l}' \
      > "$RD/issue.json"
  fi

  BIN="$WORK/bin"; mkdir -p "$BIN"
  : > "$WORK/labels.log"; : > "$WORK/comments.log"; : > "$WORK/calls.log"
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
      jq -n '{state:"OPEN",isDraft:false,mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",labels:[{name:"auto-merge"}],
        statusCheckRollup:[{__typename:"CheckRun",name:"ci",status:"COMPLETED",conclusion:"SUCCESS"}],
        headRefName:"feature/x",baseRefName:"main"}'
    else
      echo '{"headRefOid":"'"\$(git -C "$WT" rev-parse HEAD)"'","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}'
    fi
    ;;
  "pr merge")   printf '%s\n' "\$*" >> "$WORK/merge.log"; echo "merged (mock)" ;;
  "pr comment") { cat; echo; echo "-----"; } >> "$WORK/comments.log" ;;
  "issue view") echo '{"state":"CLOSED"}' ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$BIN/gh"

  # Stub agent: REVIEW or FIX by the rendered prompt; the review answer comes
  # from review-<n>.txt (falling back to review.txt), fix.sh (if any) is the fix.
  cat > "$BIN/claude-mock" <<SH
#!/usr/bin/env bash
# The finding verifier (#474) confirms every finding and is not logged: these
# cases are about the PR going away, not about verification.
if printf '%s' "\$*" | grep -q 'PR-portin löydöksen tarkastaja'; then
  printf 'VERIFY_REASON: real\nVERIFY_RESULT: CONFIRMED\n'
  exit 0
fi
if printf '%s' "\$*" | grep -q 'koodikatselmuksen korjaaja'; then
  echo FIX >> "$WORK/calls.log"
  [ -f "$WORK/fix.sh" ] && bash "$WORK/fix.sh"
  echo "MERGE_GATE_FIX_RESULT: FIXED"
  exit 0
fi
echo REVIEW >> "$WORK/calls.log"
[ -f "$WORK/review-side.sh" ] && bash "$WORK/review-side.sh"
n=\$(grep -c REVIEW "$WORK/calls.log")
if [ -f "$WORK/review-\$n.txt" ]; then cat "$WORK/review-\$n.txt"; else cat "$WORK/review.txt"; fi
exit 0
SH
  chmod +x "$BIN/claude-mock"
  printf 'MERGE_GATE_RESULT: CLEAN\n' > "$WORK/review.txt"
}

# run_watch — pr-watch on PR 55, the other two gates OFF; sets RC, OUT.
run_watch() {
  set +e
  OUT=$( env PATH="$BIN:$PATH" \
    RUN_ISSUES_LOCK_ROOT="$WORK/locks" \
    RUN_ISSUES_CLAUDE_CMD="$BIN/claude-mock" \
    PR_WATCH_ENABLE_SECURITY_GATE=0 PR_WATCH_ENABLE_SEMANTIC_CHECK=0 \
    PR_WATCH_REVIEW_TIMEOUT=30 PR_WATCH_REVIEW_FIX_TIMEOUT=30 \
    PR_WATCH_TICK_LOG="$WORK/tick.log" \
    PR_WATCH_CI_MAX_POLLS=1 PR_WATCH_CI_POLL_SECS=1 \
    "$PRWATCH" "$REPO" 55 2>&1 )
  RC=$?
}

calls() { grep -c "^$1$" "$WORK/calls.log" 2>/dev/null || true; }
merged() { [ -s "$WORK/merge.log" ]; }
show() { echo "$OUT" | sed "s/^/$1| /"; echo "$1| (rc=$RC)"; }
done_case() { [ -n "${KEEP:-}" ] || rm -rf "$WORK"; }

FINDING_HIGH='FINDING: high | high | f.txt:1 | the last row is dropped when the page is full'

# assert_aborted <case> <reason> — nothing of the hold was written.
assert_aborted() {
  local c="$1" reason="$2"
  [ "$RC" = 4 ] || bad "$c" "rc $RC, want 4"
  merged && bad "$c" "merged"
  grep -q 'needs-human' "$WORK/labels.log" && bad "$c" "needs-human label added"
  grep -q 'ei mergetty' "$WORK/comments.log" && bad "$c" "hold comment posted"
  [ "$(jq -r '.status' "$RD/run.json")" = completed ] || bad "$c" "run status '$(jq -r .status "$RD/run.json")'"
  grep -q '_gate_failed' "$RD/run.json" && bad "$c" "run.json carries a gate_failed reason"
  [ "$(grep -c "\"event\":\"merge_gate_aborted\".*\"reason\":\"$reason\"" "$RD/state.jsonl")" = 1 ] \
    || bad "$c" "merge_gate_aborted reason=$reason not recorded once"
  grep -q '"event":"merge_gate_held"' "$RD/state.jsonl" && bad "$c" "merge_gate_held recorded"
  [ "$(tail -n 1 "$WORK/tick.log" | jq -r '"\(.virheet) \(.pidatetty)"')" = "0 0" ] \
    || bad "$c" "tick log '$(tail -n 1 "$WORK/tick.log")'"
}

# ===========================================================================
echo "=== A: no fix commit, PR merged during the fix -> no hold ==="
P=$FAIL
setup A
printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
printf 'echo MERGED > "%s/pr-state"\n' "$WORK" > "$WORK/fix.sh"
ORIG=$(git -C "$ORIGIN" rev-parse feature/x)
run_watch; show A
assert_aborted A pr_merged
[ "$(git -C "$ORIGIN" rev-parse feature/x)" = "$ORIG" ] || bad A "origin branch moved"
[ "$(tr '\n' ' ' < "$WORK/calls.log")" = "REVIEW FIX " ] || bad A "calls '$(tr '\n' ' ' < "$WORK/calls.log")'"
[ "$FAIL" = "$P" ] && ok A "PR merged mid-fix: gate aborted, nothing held"
done_case

# ===========================================================================
echo "=== B: fix commits, PR merged before the push -> no push ==="
P=$FAIL
setup B
printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
cat > "$WORK/fix.sh" <<SH
echo MERGED > "$WORK/pr-state"
echo "feature (bound fixed)" > f.txt
git add f.txt
git -c user.email=s@t.t -c user.name=s commit -qm "fix: exclusive loop bound"
SH
ORIG=$(git -C "$ORIGIN" rev-parse feature/x)
run_watch; show B
assert_aborted B pr_merged
[ "$(git -C "$ORIGIN" rev-parse feature/x)" = "$ORIG" ] || bad B "fix pushed onto a merged PR's branch"
[ "$(git -C "$WT" rev-parse HEAD)" != "$ORIG" ] || bad B "fixture: fix commit not made"
[ "$(calls REVIEW)" = 1 ] || bad B "review calls $(calls REVIEW), want 1"
[ "$FAIL" = "$P" ] && ok B "PR merged before the fix push: nothing pushed"
done_case

# ===========================================================================
echo "=== C: PR closed during the fix -> pr_closed ==="
P=$FAIL
setup C
printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
printf 'echo CLOSED > "%s/pr-state"\n' "$WORK" > "$WORK/fix.sh"
run_watch; show C
assert_aborted C pr_closed
[ "$FAIL" = "$P" ] && ok C "PR closed mid-fix: gate aborted"
done_case

# ===========================================================================
echo "=== D: state read fails -> fail-closed hold ==="
P=$FAIL
setup D
printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
printf 'echo FAIL > "%s/pr-state"\n' "$WORK" > "$WORK/fix.sh"
run_watch; show D
[ "$RC" = 10 ] || bad D "rc $RC, want 10"
grep -q 'labels\[\]=needs-human' "$WORK/labels.log" || bad D "needs-human not added"
grep -q 'ei mergetty' "$WORK/comments.log" || bad D "hold comment not posted"
[ "$(jq -r .blocked_reason "$RD/run.json")" = review_gate_failed_pr_55 ] \
  || bad D "blocked_reason '$(jq -r .blocked_reason "$RD/run.json")'"
grep -q '"event":"merge_gate_aborted"' "$RD/state.jsonl" && bad D "aborted without a readable state"
[ "$FAIL" = "$P" ] && ok D "unreadable PR state holds as before"
done_case

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "pr-watch-gate-pr-gone: all passed" || echo "pr-watch-gate-pr-gone: FAILURES"
[ "$FAIL" -eq 0 ]
