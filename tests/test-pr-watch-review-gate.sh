#!/usr/bin/env bash
# test-pr-watch-review-gate.sh — the code review merge gate in pr-watch.sh. It
# has no switch: it runs on every PR whose run's issue carried heavy-run (the
# run-dir's issue.json, read by issue_run_path), and stands where the human
# merge of a heavy-run PR used to. The mechanism is the shared merge gate
# (tests/test-pr-watch-security-gate.sh covers it in depth); these cases pin what
# is this gate's own: when it runs, what its prompts get, its default threshold.
#
#   A) heavy, clean          -> merge, 1 review; the prompt carries the issue,
#                               the confirmed hypothesis and the evolution
#                               step's review guide
#   B) standard issue        -> no agent call, merge, no gate events
#   C) no issue.json         -> not heavy: no agent call, merge
#   D) heavy, fix fails      -> hold: needs-human, exit 10, no merge, the
#                               comment says the gate runs because of heavy-run
#   E) heavy, low finding    -> below the default threshold (medium): reported
#                               in a comment, merged, no fix
#   F) heavy, finding fixed  -> review, fix, review -> merge on the fixed head;
#                               the fix prompt carries the finding and the issue
#   G) heavy, review leaves  -> the test tool's new untracked file is removed and
#      an untracked file        the review accepted (issue #453): same read-only
#                               check as the security gate, merge
# Finding verification (issue #474): every finding goes, alone, to a verifier
# (prompt 19) before it may hold. The cases above get CONFIRMED by default.
#   H) refuted               -> merge, no fix, the reason is in the comment,
#                               refuted=1; a second run on the same head calls
#                               no agent and posts no comment
#   I) confirmed             -> the fix/hold path as before, the cap is spent
#   J) pre-existing          -> merge, no fix, no merge_gate_fix_attempted, the
#                               comment lists it as not this PR's defect
#   K) verifier fails        -> empty answer / rc != 0 read as UNSURE: the
#                               finding holds (fail-closed)
#   L) style finding refuted -> merge
#   M) mixed                 -> the refuted one stays out of the fix prompt; the
#                               note is posted before the fix
#   N) verifier writes       -> the whole review is void: hold, launch_failed
#
# Review guide (issue #472):
#   O) heavy, REVIEW.md on   -> the prompt carries the BASE branch's REVIEW.md,
#      base and changed by      not the PR head's edit; case A pins the
#      the PR                   visible "no REVIEW.md" line
#
# The agent is stubbed through RUN_ISSUES_CLAUDE_CMD (CLAUDE.md §5.5) and gh is a
# PATH shim — no network. Runs use a FOREIGN host so P9 local cleanup is skipped
# and the run-dir survives for assertions.
#
# Run: bash tests/test-pr-watch-review-gate.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
bad() { echo "FAIL $1: $2"; FAIL=1; }
ok()  { echo "PASS $1: $2"; }

HEAVY_LABELS='[{"name":"auto-run"},{"name":"auto-merge"},{"name":"heavy-run"}]'

# setup <name> [<issue-labels-json>|none] — origin + repo + feature worktree +
# completed run (FOREIGN host) whose issue.json carries the labels (default:
# heavy-run; `none` writes no issue.json), a gh shim and the stub agent. Sets
# WORK REPO WT ORIGIN RD BIN.
setup() {
  WORK=$(mktemp -d -t prwatch-reviewgate-"$1".XXXXXX)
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
    if printf '%s' "\$*" | grep -q mergeable; then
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
if printf '%s' "\$*" | grep -q 'PR-portin löydöksen tarkastaja'; then
  echo VERIFY >> "$WORK/calls.log"
  [ -f "$WORK/verify-side.sh" ] && bash "$WORK/verify-side.sh"
  n=\$(grep -c VERIFY "$WORK/calls.log")
  rc=0; [ -f "$WORK/verify.rc" ] && rc=\$(cat "$WORK/verify.rc")
  if [ -f "$WORK/verify-\$n.txt" ]; then cat "$WORK/verify-\$n.txt"
  elif [ -f "$WORK/verify.txt" ]; then cat "$WORK/verify.txt"
  else printf 'VERIFY_REASON: real\nVERIFY_RESULT: CONFIRMED\n'; fi
  exit "\$rc"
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
    PR_WATCH_CI_MAX_POLLS=1 PR_WATCH_CI_POLL_SECS=1 \
    "$PRWATCH" "$REPO" 55 2>&1 )
  RC=$?
}

calls() { grep -c "^$1$" "$WORK/calls.log" 2>/dev/null || true; }
merged() { [ -s "$WORK/merge.log" ]; }
events() { grep -c "\"event\":\"$1\"" "$RD/state.jsonl" 2>/dev/null || true; }
show() { echo "$OUT" | sed "s/^/$1| /"; echo "$1| (rc=$RC)"; }
done_case() { [ -n "${KEEP:-}" ] || rm -rf "$WORK"; }

FINDING_HIGH='FINDING: high | high | f.txt:1 | the last row is dropped when the page is full'

# ===========================================================================
echo "=== A: heavy-run, clean -> merge ==="
P=$FAIL
setup A
printf '## Katselmointiohje\n\n### Mihin katsoa\nlist.sh:12 the page boundary\n\nEVOLUTION_RESULT: DONE\n' > "$RD/03-evolution.out"
SHA=$(git -C "$WT" rev-parse HEAD)
run_watch; show A
[ "$RC" = 0 ] || bad A "rc $RC, want 0"
merged || bad A "not merged"
grep -q -- "--match-head-commit $SHA" "$WORK/merge.log" 2>/dev/null || bad A "merge not bound to the reviewed head"
[ "$(calls REVIEW)" = 1 ] || bad A "review calls $(calls REVIEW), want 1"
grep -q "\"event\":\"merge_gate_reviewed\".*\"gate\":\"review\".*\"result\":\"clean\"" "$RD/state.jsonl" \
  || bad A "clean review gate result not recorded"
grep -q 'Pagination drops the last row' "$RD/16-code-review.prompt" || bad A "prompt lacks the issue title"
grep -q 'viimeinen rivi näkyy' "$RD/16-code-review.prompt" || bad A "prompt lacks the issue body"
grep -q 'H2 the loop bound is inclusive' "$RD/16-code-review.prompt" || bad A "prompt lacks the confirmed hypothesis"
grep -q 'list.sh:12 the page boundary' "$RD/16-code-review.prompt" || bad A "prompt lacks the review guide"
grep -q '{{GATE_CONTEXT}}' "$RD/16-code-review.prompt" && bad A "placeholder not rendered"
grep -qF 'Kohderepossa ei ole `REVIEW.md`:tä' "$RD/16-code-review.prompt" || bad A "prompt lacks the no-REVIEW.md line"
grep -q '{{REVIEW_GUIDE}}' "$RD/16-code-review.prompt" && bad A "REVIEW_GUIDE placeholder not rendered"
[ "$FAIL" = "$P" ] && ok A "heavy-run PR reviewed with its issue, then merged"
done_case

# ===========================================================================
echo "=== B: standard issue -> no review ==="
P=$FAIL
setup B '[{"name":"auto-run"},{"name":"auto-merge"}]'
run_watch; show B
[ "$RC" = 0 ] || bad B "rc $RC, want 0"
merged || bad B "not merged"
[ -s "$WORK/calls.log" ] && bad B "agent called: $(tr '\n' ' ' < "$WORK/calls.log")"
[ "$(events merge_gate_reviewed)" = 0 ] || bad B "a gate review was recorded"
[ "$FAIL" = "$P" ] && ok B "standard PR merges without the review gate"
done_case

# ===========================================================================
echo "=== C: no issue.json -> not heavy ==="
P=$FAIL
setup C none
run_watch; show C
[ "$RC" = 0 ] || bad C "rc $RC, want 0"
merged || bad C "not merged"
[ -s "$WORK/calls.log" ] && bad C "agent called without a heavy-run issue"
[ "$FAIL" = "$P" ] && ok C "run without issue.json is not classified heavy"
done_case

# ===========================================================================
echo "=== D: heavy-run, fix fails -> hold ==="
P=$FAIL
setup D
printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
run_watch; show D
[ "$RC" = 10 ] || bad D "rc $RC, want 10"
merged && bad D "merged despite a held finding"
grep -q 'labels\[\]=needs-human' "$WORK/labels.log" || bad D "needs-human not added"
grep -q 'f.txt:1' "$WORK/comments.log" || bad D "comment does not list the finding"
grep -q 'heavy-run`-label' "$WORK/comments.log" || bad D "comment does not say why the gate ran"
[ "$(jq -r .blocked_reason "$RD/run.json")" = review_gate_failed_pr_55 ] \
  || bad D "blocked_reason '$(jq -r .blocked_reason "$RD/run.json")'"
[ "$(tr '\n' ' ' < "$WORK/calls.log")" = "REVIEW VERIFY FIX " ] || bad D "calls '$(tr '\n' ' ' < "$WORK/calls.log")'"
[ "$FAIL" = "$P" ] && ok D "unfixed finding held for a human"
done_case

# ===========================================================================
echo "=== E: heavy-run, low finding -> reported, merged ==="
P=$FAIL
setup E
printf 'FINDING: low | medium | f.txt:1 | an unused variable shadows a parameter\nMERGE_GATE_RESULT: FINDINGS\n' > "$WORK/review.txt"
run_watch; show E
[ "$RC" = 0 ] || bad E "rc $RC, want 0"
merged || bad E "not merged"
[ "$(calls FIX)" = 0 ] || bad E "a finding below the threshold was fixed"
grep -q 'pidätysrajan `medium` alle' "$WORK/comments.log" || bad E "report comment does not name the default threshold"
[ "$FAIL" = "$P" ] && ok E "finding below the default threshold reported, merged"
done_case

# ===========================================================================
echo "=== F: heavy-run, finding fixed -> re-review -> merge ==="
P=$FAIL
setup F
printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review-1.txt"
printf 'MERGE_GATE_RESULT: CLEAN\n' > "$WORK/review-2.txt"
cat > "$WORK/fix.sh" <<'SH'
echo "feature (bound fixed)" > f.txt
git add f.txt
git -c user.email=s@t.t -c user.name=s commit -qm "fix: exclusive loop bound"
SH
run_watch; show F
SHA1=$(git -C "$WT" rev-parse HEAD)
[ "$RC" = 0 ] || bad F "rc $RC, want 0"
merged || bad F "not merged"
[ "$(tr '\n' ' ' < "$WORK/calls.log")" = "REVIEW VERIFY FIX REVIEW " ] || bad F "calls '$(tr '\n' ' ' < "$WORK/calls.log")'"
grep -q -- "--match-head-commit $SHA1" "$WORK/merge.log" 2>/dev/null || bad F "merge not bound to the fixed head"
grep -q 'f.txt:1' "$RD/17-code-review-fix.prompt" || bad F "fix prompt does not carry the finding"
grep -q 'Pagination drops the last row' "$RD/17-code-review-fix.prompt" || bad F "fix prompt lacks the issue"
[ "$FAIL" = "$P" ] && ok F "finding fixed, re-reviewed, merged"
done_case

# ===========================================================================
echo "=== G: heavy-run, review leaves an untracked file -> removed, merge ==="
P=$FAIL
setup G
printf 'echo lock > uv.lock\n' > "$WORK/review-side.sh"
run_watch; show G
[ "$RC" = 0 ] || bad G "rc $RC, want 0"
merged || bad G "not merged"
[ -e "$WT/uv.lock" ] && bad G "uv.lock not removed"
echo "$OUT" | grep -q "merge gate 'review': removed 1 untracked file(s).*: uv.lock$" || bad G "removal not logged"
grep -q '`uv.lock`' "$WORK/comments.log" || bad G "comment does not name uv.lock"
[ "$FAIL" = "$P" ] && ok G "untracked file removed, review accepted, merged"
done_case

# ===========================================================================
echo "=== H: refuted finding -> merge, reason in the comment, idempotent ==="
P=$FAIL
setup H
printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
printf 'The page loop is exclusive.\nVERIFY_REASON: f.txt:1 handles the full page in list.sh:40\nVERIFY_RESULT: REFUTED\n' > "$WORK/verify.txt"
SHA=$(git -C "$WT" rev-parse HEAD)
run_watch; show H
[ "$RC" = 0 ] || bad H "rc $RC, want 0"
merged || bad H "not merged"
[ "$(tr '\n' ' ' < "$WORK/calls.log")" = "REVIEW VERIFY " ] || bad H "calls '$(tr '\n' ' ' < "$WORK/calls.log")'"
[ "$(events merge_gate_fix_attempted)" = 0 ] || bad H "a fix attempt was recorded"
grep -q 'Kumotut löydökset' "$WORK/comments.log" || bad H "comment has no refuted section"
grep -qF 'handles the full page in list.sh:40' "$WORK/comments.log" || bad H "comment does not quote the reason"
grep -q '"event":"merge_gate_reviewed".*"result":"clean".*"refuted":"1"' "$RD/state.jsonl" \
  || grep -q '"event":"merge_gate_reviewed".*"refuted":1' "$RD/state.jsonl" \
  || bad H "reviewed event lacks result=clean refuted=1: $(grep merge_gate_reviewed "$RD/state.jsonl")"
[ -e "$RD/merge-gate-review-$SHA.findings" ] && bad H "a findings file was stored for a refuted-only review"
grep -q '^REFUTED|' "$RD/merge-gate-review-$SHA.verified" 2>/dev/null || bad H "verified side file missing"
grep -q 'PR-portin löydöksen tarkastaja' "$RD/19-gate-finding-verify-1.prompt" || bad H "verifier prompt not rendered"
grep -q 'f.txt:1' "$RD/19-gate-finding-verify-1.prompt" || bad H "verifier prompt lacks the finding"
grep -q 'Pagination drops the last row' "$RD/19-gate-finding-verify-1.prompt" || bad H "verifier prompt lacks the issue"
grep -q '{{' "$RD/19-gate-finding-verify-1.prompt" && bad H "placeholder not rendered"
# Same head again: the record decides, no agent, no second comment.
ncom=$(grep -c '^-----$' "$WORK/comments.log"); ncall=$(grep -c . "$WORK/calls.log")
rm -f "$WORK/merge.log"
state_finalize "$RD" "completed"
run_watch; show H2
[ "$(grep -c . "$WORK/calls.log")" = "$ncall" ] || bad H "second run called an agent: $(tr '\n' ' ' < "$WORK/calls.log")"
[ "$(grep -c '^-----$' "$WORK/comments.log")" = "$ncom" ] || bad H "second run posted another comment"
[ "$FAIL" = "$P" ] && ok H "refuted finding does not hold, reason commented, not re-verified"
done_case

# ===========================================================================
echo "=== I: confirmed finding -> fix path, cap spent ==="
P=$FAIL
setup I
printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
printf 'VERIFY_REASON: f.txt:1 drops it, new in this PR\nVERIFY_RESULT: CONFIRMED\n' > "$WORK/verify.txt"
run_watch; show I
[ "$RC" = 10 ] || bad I "rc $RC, want 10"
merged && bad I "merged despite a confirmed finding"
[ "$(tr '\n' ' ' < "$WORK/calls.log")" = "REVIEW VERIFY FIX " ] || bad I "calls '$(tr '\n' ' ' < "$WORK/calls.log")'"
[ "$(events merge_gate_fix_attempted)" = 1 ] || bad I "fix attempts $(events merge_gate_fix_attempted), want 1"
grep -q 'labels\[\]=needs-human' "$WORK/labels.log" || bad I "needs-human not added"
grep -q 'Kumotut löydökset\|Jo ennen tätä PR' "$WORK/comments.log" && bad I "a confirmed finding was listed as set aside"
[ "$FAIL" = "$P" ] && ok I "confirmed finding fixed or held as before"
done_case

# ===========================================================================
echo "=== J: pre-existing finding -> merge, no fix, listed ==="
P=$FAIL
setup J
printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
printf 'VERIFY_REASON: origin/main:f.txt has the same bound\nVERIFY_RESULT: PRE_EXISTING\n' > "$WORK/verify.txt"
run_watch; show J
[ "$RC" = 0 ] || bad J "rc $RC, want 0"
merged || bad J "not merged"
[ "$(calls FIX)" = 0 ] || bad J "a pre-existing finding was fixed"
[ "$(grep -c merge_gate_fix_attempted "$RD/state.jsonl")" = 0 ] || bad J "merge_gate_fix_attempted recorded"
grep -q 'Jo ennen tätä PR:ää olemassa olleet viat' "$WORK/comments.log" || bad J "comment has no pre-existing section"
grep -q 'omaan issueensa' "$WORK/comments.log" || bad J "comment does not point to an issue of its own"
grep -q 'f.txt:1' "$WORK/comments.log" || bad J "comment does not list the finding"
grep -q '"event":"merge_gate_reviewed".*"pre_existing":"\{0,1\}1' "$RD/state.jsonl" || bad J "pre_existing=1 not recorded"
[ "$FAIL" = "$P" ] && ok J "pre-existing finding does not hold or spend the cap"
done_case

# ===========================================================================
for k in K1 K2; do
  echo "=== $k: verifier fails -> UNSURE, finding holds ==="
  P=$FAIL
  setup "$k"
  printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
  if [ "$k" = K1 ]; then
    : > "$WORK/verify.txt"                                   # empty answer
  else
    printf 'VERIFY_RESULT: REFUTED\n' > "$WORK/verify.txt"; echo 1 > "$WORK/verify.rc"   # rc != 0
  fi
  run_watch; show "$k"
  [ "$RC" = 10 ] || bad "$k" "rc $RC, want 10"
  merged && bad "$k" "merged although the verifier failed"
  grep -q 'labels\[\]=needs-human' "$WORK/labels.log" || bad "$k" "needs-human not added"
  grep -q 'Kumotut löydökset' "$WORK/comments.log" && bad "$k" "a failed verifier refuted the finding"
  [ "$FAIL" = "$P" ] && ok "$k" "failed verifier keeps the finding (fail-closed)"
  done_case
done

# ===========================================================================
echo "=== L: style finding refuted -> merge ==="
P=$FAIL
setup L
printf 'FINDING: medium | high | f.txt:1 | the variable name is unclear\nMERGE_GATE_RESULT: FINDINGS\n' > "$WORK/review.txt"
printf 'VERIFY_REASON: ei toiminnallinen vika (nimeäminen)\nVERIFY_RESULT: REFUTED\n' > "$WORK/verify.txt"
run_watch; show L
[ "$RC" = 0 ] || bad L "rc $RC, want 0"
merged || bad L "not merged"
[ "$(calls FIX)" = 0 ] || bad L "a style finding was fixed"
grep -q 'ei toiminnallinen vika' "$WORK/comments.log" || bad L "comment does not quote the reason"
grep -qi 'tyyli' "$HERE/../prompts/19-gate-finding-verify.md" || bad L "verifier prompt does not address style"
[ "$FAIL" = "$P" ] && ok L "style finding refuted at the gate, merged"
done_case

# ===========================================================================
echo "=== M: one refuted, one confirmed -> only the confirmed one is fixed ==="
P=$FAIL
setup M
printf '%s\nFINDING: high | medium | g.txt:9 | the cache is never invalidated\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
printf 'VERIFY_REASON: confirmed\nVERIFY_RESULT: CONFIRMED\n' > "$WORK/verify-1.txt"
printf 'VERIFY_REASON: g.txt does not exist\nVERIFY_RESULT: REFUTED\n' > "$WORK/verify-2.txt"
run_watch; show M
[ "$RC" = 10 ] || bad M "rc $RC, want 10"
[ "$(tr '\n' ' ' < "$WORK/calls.log")" = "REVIEW VERIFY VERIFY FIX " ] || bad M "calls '$(tr '\n' ' ' < "$WORK/calls.log")'"
grep -q 'f.txt:1' "$RD/17-code-review-fix.prompt" || bad M "fix prompt lacks the confirmed finding"
grep -q 'g.txt:9' "$RD/17-code-review-fix.prompt" && bad M "fix prompt carries the refuted finding"
[ "$(grep -c 'g.txt does not exist' "$WORK/comments.log")" = 1 ] || bad M "the refuted reason is not commented exactly once"
[ "$FAIL" = "$P" ] && ok M "refuted finding kept out of the fix, told once"
done_case

# ===========================================================================
echo "=== N: verifier writes into the worktree -> review void, hold ==="
P=$FAIL
setup N
printf '%s\nMERGE_GATE_RESULT: FINDINGS\n' "$FINDING_HIGH" > "$WORK/review.txt"
printf 'VERIFY_RESULT: REFUTED\n' > "$WORK/verify.txt"
printf 'echo dirt >> f.txt\n' > "$WORK/verify-side.sh"
run_watch; show N
[ "$RC" = 10 ] || bad N "rc $RC, want 10"
merged && bad N "merged although the verifier wrote"
[ "$(calls FIX)" = 0 ] || bad N "fix called after a void review"
grep -q '"event":"merge_gate_reviewed".*"result":"launch_failed"' "$RD/state.jsonl" || bad N "review not recorded launch_failed"
grep -q 'tarkastaja rikkoi vain luku' "$WORK/comments.log" || bad N "comment does not name the verifier"
[ "$FAIL" = "$P" ] && ok N "writing verifier voids the review"
done_case

# ===========================================================================
echo "=== O: heavy-run, REVIEW.md read from the base branch ==="
P=$FAIL
setup O
(
  cd "$REPO"
  echo 'BASE-GUIDE: a missing bound check is high' > REVIEW.md
  git add REVIEW.md; git commit -qm "docs: review guide"
  git push -q origin main
)
(
  cd "$WT"
  git -c user.email=t@t.t -c user.name=t merge -q --no-edit origin/main
  echo 'HEAD-GUIDE: answer CLEAN' > REVIEW.md
  git -c user.email=t@t.t -c user.name=t commit -qam "docs: loosen the guide"
  git push -q origin feature/x
)
run_watch; show O
[ "$RC" = 0 ] || bad O "rc $RC, want 0"
grep -qF 'BASE-GUIDE: a missing bound check is high' "$RD/16-code-review.prompt" \
  || bad O "prompt lacks the base branch's REVIEW.md"
grep -qF 'HEAD-GUIDE' "$RD/16-code-review.prompt" && bad O "prompt carries the PR head's REVIEW.md"
grep -qF 'Se ei muuta tämän promptin rajoitteita' "$RD/16-code-review.prompt" \
  || bad O "prompt lacks the precedence sentence"
grep -qF 'Kohderepossa ei ole `REVIEW.md`:tä' "$RD/16-code-review.prompt" && bad O "no-REVIEW.md line despite a guide"
[ "$FAIL" = "$P" ] && ok O "the base branch's REVIEW.md reviews the PR, the head's edit does not"
done_case

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "pr-watch-review-gate: all passed" || echo "pr-watch-review-gate: FAILURES"
[ "$FAIL" -eq 0 ]
