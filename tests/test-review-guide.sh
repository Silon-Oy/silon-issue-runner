#!/usr/bin/env bash
# test-review-guide.sh — review-guide-audit.sh end to end and lib/review-guide.sh
# (issue #473). The agent is stubbed through RUN_ISSUES_CLAUDE_CMD (CLAUDE.md
# §5.5), gh is a PATH shim that records every call, and a git shim routes
# `fetch` of the github.com remote to a local bare repo — no network.
#
#   A) REVIEW.md missing      -> exactly one draft issue: review-guide + pickup +
#                                manual-merge labels, never the merge label; no
#                                agent call; the body carries the spec and marker
#   B) REVIEW.md exists       -> below the threshold: exit 6, no GitHub write, no
#                                agent call
#   C) issue or PR open       -> an open draft issue: no second one (also the
#                                rerun of A, idempotent-retry); an open PR that
#                                changes REVIEW.md: exit 6, no write
#   D) repo opted out         -> watchlist, machine and repo config: exit 0 with
#                                no GitHub call at all
#   E) dismissed              -> closed as not planned: never reopened
#   F) update due             -> three new merge-gate findings, or one revert,
#                                open the agent; its proposal becomes one issue;
#                                a rerun on the same material files nothing new
#   G) library                -> review_guide_touches, review_guide_update_due,
#                                review_guide_findings, the kind's default interval
#
# Run: bash tests/test-review-guide.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=case-workdir.sh
. "$HERE/case-workdir.sh"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
AUDIT="$HERE/../review-guide-audit.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not available"
  exit 0
fi

FAIL=0
bad() { echo "FAIL $1: $2"; FAIL=1; }
ok()  { echo "PASS $1: $2"; }

REAL_GIT=$(command -v git)

# setup <name> — origin (bare) + clone whose origin is a github.com URL, shims.
setup() {
  case_workdir reviewguide-"$1"
  export HOME="$WORK/home"; mkdir -p "$HOME"
  export TMPDIR="$WORK/tmp"; mkdir -p "$TMPDIR"
  ORIGIN="$WORK/origin.git"; REPO="$WORK/repo"; BIN="$WORK/bin"
  mkdir -p "$BIN"
  git init -q --bare "$ORIGIN"
  git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
  git init -q "$REPO"
  (
    cd "$REPO"
    git symbolic-ref HEAD refs/heads/main
    git config user.email t@t.t; git config user.name t
    mkdir -p src tests .github/workflows
    echo 'a' > src/a.php; echo '# app' > README.md; echo '# rules' > CLAUDE.md
    echo 't' > tests/a.sh; echo 'on: push' > .github/workflows/ci.yml
    git add .; git commit -qm init
    git push -q "$ORIGIN" main
    git remote add origin https://github.com/Silon-Oy/app.git
  )

  cat > "$BIN/git" <<SH
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = fetch ]; then
    exec "$REAL_GIT" -c "url.$ORIGIN.insteadOf=https://github.com/Silon-Oy/app.git" "\$@"
  fi
done
exec "$REAL_GIT" "\$@"
SH
  chmod +x "$BIN/git"
  PATH="$BIN:$PATH" git -C "$REPO" fetch -q origin
  git -C "$REPO" remote set-head origin main >/dev/null

  echo '[]' > "$WORK/issues.json"
  echo '[]' > "$WORK/prs.json"
  echo '[]' > "$WORK/fix-pulls.json"
  echo '[]' > "$WORK/fix-commits.json"
  echo '[]' > "$WORK/fix-items.json"
  : > "$WORK/gh.log"; : > "$WORK/calls.log"; echo 100 > "$WORK/next"
  mkdir -p "$WORK/created"
  cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
printf '%s\n' "\$*" >> "$WORK/gh.log"
if [ "\$1" = pr ] && [ "\$2" = list ]; then cat "$WORK/prs.json"; exit 0; fi
[ "\$1" = api ] || exit 0
case "\$*" in
  *--paginate*) cat "$WORK/issues.json"; exit 0 ;;
  *"repos/Silon-Oy/app/pulls?"*) cat "$WORK/fix-pulls.json"; exit 0 ;;
  *"repos/Silon-Oy/app/commits?"*) cat "$WORK/fix-commits.json"; exit 0 ;;
  *"repos/Silon-Oy/app/issues?state=all&since="*) cat "$WORK/fix-items.json"; exit 0 ;;
  *"--method POST repos/Silon-Oy/app/issues -f"*)
    n=\$(cat "$WORK/next"); echo \$((n + 1)) > "$WORK/next"
    for a in "\$@"; do
      case "\$a" in
        body=*)  printf '%s' "\${a#body=}" > "$WORK/created/\$n.body" ;;
        title=*) printf '%s' "\${a#title=}" > "$WORK/created/\$n.title" ;;
        labels\[\]=*) printf '%s\n' "\${a#labels[]=}" >> "$WORK/created/\$n.labels" ;;
        assignees\[\]=*) printf '%s\n' "\${a#assignees[]=}" >> "$WORK/created/\$n.assignees" ;;
      esac
    done
    printf '{"number":%s,"assignees":[]}\n' "\$n"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$BIN/gh"

  cat > "$BIN/claude-mock" <<SH
#!/usr/bin/env bash
echo AGENT >> "$WORK/calls.log"
printf '%s\n' "\$*" > "$WORK/prompt-seen"
cat "$WORK/review.txt"
exit 0
SH
  chmod +x "$BIN/claude-mock"
  printf 'MERGE_GATE_RESULT: CLEAN\n' > "$WORK/review.txt"
}

# run_audit [args...] — sets RC, OUT. Env overrides go through AUDIT_ENV.
run_audit() {
  set +e
  OUT=$( env PATH="$BIN:$PATH" HOME="$HOME" \
    RUN_ISSUES_CLAUDE_CMD="$BIN/claude-mock" \
    RUN_ISSUES_REVIEW_GUIDE_TIMEOUT=60 \
    RUN_ISSUES_WATCHLIST="${WL:-$WORK/no-watchlist.json}" \
    ${AUDIT_ENV:-} "$AUDIT" "$REPO" "$@" 2>&1 )
  RC=$?
}

writes() { grep -c -- '--method' "$WORK/gh.log" 2>/dev/null || true; }
gh_calls() { grep -c . "$WORK/gh.log" 2>/dev/null || true; }
creates() { find "$WORK/created" -name '*.body' | wc -l | tr -d ' '; }
agent_calls() { grep -c AGENT "$WORK/calls.log" 2>/dev/null || true; }
show() { echo "$OUT" | sed "s/^/$1| /"; echo "$1| (rc=$RC)"; }
done_case() { [ -n "${KEEP:-}" ] || rm -rf "$WORK"; }

# commit_file <path> <content> [<committer-date>] — on the default branch.
commit_file() {
  mkdir -p "$(dirname "$REPO/$1")"; printf '%s\n' "$2" > "$REPO/$1"
  git -C "$REPO" add "$1"
  GIT_COMMITTER_DATE="${3:-}" GIT_AUTHOR_DATE="${3:-}" git -C "$REPO" commit -qm "add $1"
  git -C "$REPO" push -q "$ORIGIN" main
}

# as_index_issue <number> <state> <state_reason> — the created issue <number> as
# a REST listing row, appended to issues.json.
as_index_issue() {
  jq --arg b "$(cat "$WORK/created/$1.body")" --arg t "$(cat "$WORK/created/$1.title")" \
     --argjson n "$1" --arg s "$2" --arg r "$3" \
     '. + [{number: $n, title: $t, body: $b, state: $s, state_reason: (if $r == "" then null else $r end)}]' \
     "$WORK/issues.json" > "$WORK/issues.tmp" && mv "$WORK/issues.tmp" "$WORK/issues.json"
}

# gate_findings <n> — n merge-gate findings in a run-dir of the repo.
gate_findings() {
  local d="$REPO/.claude/run-issues/20260101-000000-run" i
  mkdir -p "$d"
  for i in $(seq 1 "$1"); do
    printf 'high|high|src/a.php:%s|retry re-sends the charge (%s)\n' "$i" "$i"
  done > "$d/merge-gate-security-0123456789abcdef0123456789abcdef01234567.findings"
}

PAST="2026-01-01T00:00:00Z"

# ===========================================================================
echo "=== A: REVIEW.md missing -> one draft issue ==="
F0=$FAIL
setup A
gate_findings 2
run_audit
[ "$RC" = 0 ] || { show A; bad A "rc $RC, want 0"; }
[ "$(creates)" = 1 ] || bad A "created $(creates) issues, want 1"
[ "$(agent_calls)" = 0 ] || bad A "the missing-file draft called the agent"
n=$(find "$WORK/created" -name '*.labels' | head -1 | xargs -n1 basename 2>/dev/null | sed 's/\.labels$//')
if [ -n "$n" ]; then
  labels=$(tr '\n' ',' < "$WORK/created/$n.labels")
  [ "$labels" = "review-guide,auto-run,manual-merge," ] || bad A "labels '$labels'"
  grep -qx 'auto-merge' "$WORK/created/$n.labels" && bad A "the draft carries the merge label"
  grep -qF '<!-- run-issues:finding kind=review-guide fp=' "$WORK/created/$n.body" || bad A "body lacks the marker"
  for h in '## Tavoite' '## Sisältö' '## Lähteet' '## Rajaukset' 'Nittien katto' 'Ohitettavat polut' \
           'Tiedosto- ja rivinäyttö' 'Yhteenvedon aloitus' '`CLAUDE.md`' '`README.md`' '`tests/`' \
           '`.github/workflows/ci.yml`' 'retry re-sends the charge' 'PR:ää ei mergetä automaattisesti'; do
    grep -qF -- "$h" "$WORK/created/$n.body" || bad A "body lacks '$h'"
  done
else
  bad A "no labels recorded"
fi
grep -q -- '--paginate.*labels=review-guide' "$WORK/gh.log" || bad A "the index is not read by the review-guide label"
[ "$FAIL" = "$F0" ] && ok A "missing REVIEW.md filed one draft issue, never the merge label"

# --- C (rerun): the draft issue is open -> no second one (idempotent-retry) ---
echo "=== C: issue open -> no second draft ==="
F0=$FAIL
as_index_issue "$n" open ""
before=$(creates)
run_audit
[ "$RC" = 0 ] || { show C; bad C "rc $RC, want 0"; }
[ "$(creates)" = "$before" ] || bad C "a second draft issue was created"
echo "$OUT" | grep -q '^exists #' || bad C "the plan is not 'exists': $(echo "$OUT" | head -3)"
[ "$FAIL" = "$F0" ] && ok C "open draft issue: rerun creates nothing"
done_case

# ===========================================================================
echo "=== C: open PR changes REVIEW.md -> no proposal ==="
F0=$FAIL
setup C2
echo '[{"number":7,"files":[{"path":"src/a.php"}]},{"number":8,"files":[{"path":"REVIEW.md"}]}]' > "$WORK/prs.json"
run_audit
[ "$RC" = 6 ] || { show C2; bad C2 "rc $RC, want 6"; }
[ "$(writes)" = 0 ] || bad C2 "$(writes) GitHub write(s) with an open PR"
echo "$OUT" | grep -q 'open PR #8' || bad C2 "the open PR is not named"
[ "$FAIL" = "$F0" ] && ok C2 "an open PR that changes REVIEW.md suppresses the proposal"
done_case

echo "=== C: PR listing fails -> nothing written ==="
F0=$FAIL
setup C3
echo 'not json' > "$WORK/prs.json"
run_audit
[ "$RC" = 4 ] || { show C3; bad C3 "rc $RC, want 4"; }
[ "$(writes)" = 0 ] || bad C3 "wrote after a failed PR listing"
[ "$FAIL" = "$F0" ] && ok C3 "a failed open-PR listing is not 'no PR'"
done_case

# ===========================================================================
echo "=== B: REVIEW.md exists, nothing due -> no write, no agent ==="
F0=$FAIL
setup B
commit_file REVIEW.md '# review'
gate_findings 2
run_audit
[ "$RC" = 6 ] || { show B; bad B "rc $RC, want 6"; }
[ "$(writes)" = 0 ] || bad B "$(writes) GitHub write(s)"
[ "$(agent_calls)" = 0 ] || bad B "the agent ran below the threshold"
[ "$FAIL" = "$F0" ] && ok B "existing REVIEW.md, two findings: nothing proposed"
done_case

# ===========================================================================
echo "=== D: repo opted out -> no GitHub call ==="
# opt_out_case <name> <how: watchlist|machine|poller-env|repo>
opt_out_case() {
  local F1=$FAIL
  setup "D$1"
  case "$2" in
    watchlist)
      WL="$WORK/watchlist.json"
      jq -n --arg p "$REPO" '{default_labels:["auto-run"], repos:[{path:$p, labels:["auto-run"], remotes:["origin"], review_guide_interval_days:0}]}' > "$WL" ;;
    machine) AUDIT_ENV="RUN_ISSUES_REVIEW_GUIDE_INTERVAL_DAYS=0" ;;
    poller-env)
      mkdir -p "$HOME/.config/run-issues"
      echo 'RUN_ISSUES_REVIEW_GUIDE_INTERVAL_DAYS=0' > "$HOME/.config/run-issues/poller.env" ;;
    repo) commit_file .claude/run-issues.json '{"review-guide":{"audit_interval_days":0}}' ;;
  esac
  run_audit
  WL=""; AUDIT_ENV=""
  [ "$RC" = 0 ] || { show "D$1"; bad "D$1" "rc $RC, want 0"; }
  [ "$(gh_calls)" = 0 ] || bad "D$1" "$(gh_calls) gh call(s) for an opted-out repo"
  echo "$OUT" | grep -q 'opted out' || bad "D$1" "no 'opted out' line"
  [ "$FAIL" = "$F1" ] && ok "D$1" "opted out via $2: no GitHub call"
  done_case
}
opt_out_case 1 watchlist
opt_out_case 2 machine
opt_out_case 3 poller-env
opt_out_case 4 repo

# The repo's own setting wins over a machine opt-out.
F0=$FAIL
setup D5
commit_file .claude/run-issues.json '{"review-guide":{"audit_interval_days":14}}'
AUDIT_ENV="RUN_ISSUES_REVIEW_GUIDE_INTERVAL_DAYS=0"
run_audit
AUDIT_ENV=""
[ "$RC" = 0 ] && [ "$(creates)" = 1 ] || { show D5; bad D5 "repo interval 14 over machine 0: rc $RC, $(creates) issue(s)"; }
[ "$FAIL" = "$F0" ] && ok D5 "the repo's interval wins over the machine's opt-out"
done_case

# ===========================================================================
echo "=== E: dismissed (not planned) -> never reopened ==="
F0=$FAIL
setup E
run_audit
n=$(find "$WORK/created" -name '*.body' | head -1 | xargs -n1 basename 2>/dev/null | sed 's/\.body$//')
if [ -z "$n" ]; then
  bad E "no draft to dismiss"
else
  as_index_issue "$n" closed not_planned
  : > "$WORK/gh.log"
  before=$(creates)
  run_audit
  [ "$RC" = 0 ] || { show E; bad E "rc $RC, want 0"; }
  [ "$(creates)" = "$before" ] || bad E "a new draft after the dismissal"
  [ "$(writes)" = 0 ] || bad E "$(writes) write(s) on a dismissed proposal (reopen?)"
  echo "$OUT" | grep -q '^dismissed #' || bad E "the plan is not 'dismissed'"
fi
[ "$FAIL" = "$F0" ] && ok E "a dismissed draft stays closed"
done_case

# ===========================================================================
echo "=== F: update due -> one update issue ==="
F0=$FAIL
setup F
commit_file REVIEW.md '# review' "$PAST"
gate_findings 3
printf 'FINDING: medium | high | REVIEW.md | name the non-idempotent retry class (3 findings)\nMERGE_GATE_RESULT: FINDINGS\n' > "$WORK/review.txt"
run_audit
[ "$RC" = 0 ] || { show F; bad F "rc $RC, want 0"; }
[ "$(agent_calls)" = 1 ] || bad F "agent ran $(agent_calls) time(s), want 1"
[ "$(creates)" = 1 ] || bad F "created $(creates) issue(s), want 1"
n=$(find "$WORK/created" -name '*.body' | head -1 | xargs -n1 basename 2>/dev/null | sed 's/\.body$//')
if [ -n "$n" ]; then
  grep -qF 'name the non-idempotent retry class' "$WORK/created/$n.body" || bad F "body lacks the proposal"
  grep -qx 'manual-merge' "$WORK/created/$n.labels" || bad F "update lacks manual-merge"
  grep -qx 'auto-merge' "$WORK/created/$n.labels" && bad F "update carries the merge label"
  case "$(cat "$WORK/created/$n.title")" in 'Katselmointiohje: päivitä REVIEW.md'*) ;; *) bad F "title '$(cat "$WORK/created/$n.title")'" ;; esac
  grep -qF 'retry re-sends the charge (3)' "$WORK/prompt-seen" || bad F "the prompt lacks the findings"
  # Rerun on the same material: the update issue is open -> nothing new.
  as_index_issue "$n" open ""
  run_audit
  [ "$(creates)" = 1 ] || bad F "the rerun filed a second update"
fi
[ "$FAIL" = "$F0" ] && ok F "three new findings: one update proposal, idempotent on rerun"
done_case

echo "=== F: agent finds no gap -> nothing filed ==="
F0=$FAIL
setup F2
commit_file REVIEW.md '# review' "$PAST"
gate_findings 3
run_audit
[ "$RC" = 0 ] || { show F2; bad F2 "rc $RC, want 0"; }
[ "$(agent_calls)" = 1 ] && [ "$(creates)" = 0 ] || bad F2 "agent $(agent_calls), created $(creates)"
[ "$FAIL" = "$F0" ] && ok F2 "CLEAN review: nothing filed"
done_case

echo "=== F: one revert opens the review ==="
F0=$FAIL
setup F3
commit_file REVIEW.md '# review' "$PAST"
merged=$(jq -rn 'now - 86400 | floor | todate')
later=$(jq -rn 'now - 3600 | floor | todate')
jq -n --arg m "$merged" '[{number:5, title:"feat: x", merged_at:$m, updated_at:$m, merge_commit_sha:"abc123", head:{ref:"auto-run/x"}}]' > "$WORK/fix-pulls.json"
jq -n --arg d "$later" '[{sha:"def456", commit:{message:"Revert \"feat: x\"\n\nThis reverts commit abc123.", committer:{date:$d}}}]' > "$WORK/fix-commits.json"
printf 'FINDING: high | medium | REVIEW.md | the reverted #5 shows the guide misses migrations\nMERGE_GATE_RESULT: FINDINGS\n' > "$WORK/review.txt"
run_audit
[ "$RC" = 0 ] || { show F3; bad F3 "rc $RC, want 0"; }
[ "$(agent_calls)" = 1 ] || bad F3 "agent ran $(agent_calls) time(s), want 1"
[ "$(creates)" = 1 ] || bad F3 "created $(creates), want 1"
grep -qF '#5' "$WORK/prompt-seen" || bad F3 "the prompt does not name the reverted PR"
[ "$FAIL" = "$F0" ] && ok F3 "one revert: an update proposal"
done_case

echo "=== F: unparseable agent answer -> exit 3, nothing written ==="
F0=$FAIL
setup F4
commit_file REVIEW.md '# review' "$PAST"
gate_findings 3
printf 'I think it is fine\n' > "$WORK/review.txt"
run_audit
[ "$RC" = 3 ] || { show F4; bad F4 "rc $RC, want 3"; }
[ "$(writes)" = 0 ] || bad F4 "wrote after a failed review"
[ "$FAIL" = "$F0" ] && ok F4 "not a result: exit 3"
done_case

# ===========================================================================
echo "=== G: library ==="
F0=$FAIL
(
  # shellcheck source=../lib/review-guide.sh
  . "$HERE/../lib/review-guide.sh"
  # shellcheck source=../lib/audit-schedule.sh
  . "$HERE/../lib/audit-schedule.sh"
  rc=0
  review_guide_touches '{"files":[{"path":"REVIEW.md"}]}' || { echo "FAIL G: REVIEW.md not touching"; rc=1; }
  review_guide_touches '{"files":[{"path":"./REVIEW.md"}]}' || { echo "FAIL G: ./REVIEW.md not touching"; rc=1; }
  review_guide_touches '{"files":[{"path":"docs/REVIEW.md"}]}' && { echo "FAIL G: docs/REVIEW.md touching"; rc=1; }
  review_guide_touches '{"files":[]}' && { echo "FAIL G: empty list touching"; rc=1; }
  review_guide_touches '{"state":"OPEN"}' && { echo "FAIL G: no files key touching"; rc=1; }
  big=$(jq -nc '{files: [range(100) | {path: "f\(.)"}]}')
  review_guide_touches "$big" || { echo "FAIL G: a list at the cap is not fail-closed"; rc=1; }
  # Issue #558: a capped list confirmed complete decides on its paths; the
  # hold names its cause.
  [ "$(review_guide_hold_reason "$big")" = unreadable ] || { echo "FAIL G: unconfirmed cap not 'unreadable'"; rc=1; }
  done_big=$(jq -c '.filesComplete = true' <<<"$big")
  review_guide_touches "$done_big" && { echo "FAIL G: complete list without the guide held"; rc=1; }
  review_guide_hold_reason "$done_big" >/dev/null && { echo "FAIL G: complete list without the guide has a cause"; rc=1; }
  guide132=$(jq -nc '{files: ([range(131) | {path: "f\(.)"}] + [{path: "REVIEW.md"}]), filesComplete: true}')
  review_guide_touches "$guide132" || { echo "FAIL G: complete list with the guide not held"; rc=1; }
  [ "$(review_guide_hold_reason "$guide132")" = changes ] || { echo "FAIL G: guide in list not 'changes'"; rc=1; }
  unread=$(jq -c '.filesUnreadable = true' <<<"$big")
  review_guide_touches "$unread" || { echo "FAIL G: unreadable list not held"; rc=1; }
  [ "$(review_guide_hold_reason "$unread")" = unreadable ] || { echo "FAIL G: unreadable list cause"; rc=1; }
  [ "$(review_guide_hold_reason '{"files":[{"path":"REVIEW.md"}]}')" = changes ] || { echo "FAIL G: small guide PR cause"; rc=1; }
  # review_guide_complete_files with stub runners.
  calls="$(mktemp)"
  ok132() { echo "$*" >>"$calls"; seq 1 132 | sed 's/^/g/'; }
  okguide() { echo "$*" >>"$calls"; seq 1 131 | sed 's/^/g/'; echo REVIEW.md; }
  failing() { echo "$*" >>"$calls"; return 1; }
  rest_cap() { echo "$*" >>"$calls"; seq 1 "$REVIEW_GUIDE_REST_FILES_CAP"; }
  out=$(review_guide_complete_files "$big" ok132 o/r 7)
  [ "$(jq -r '"\(.files|length) \(.filesComplete)"' <<<"$out")" = "132 true" ] || { echo "FAIL G: complete_files success: $out"; rc=1; }
  review_guide_touches "$out" && { echo "FAIL G: completed 132-file PR without the guide held"; rc=1; }
  grep -q '^api --paginate repos/o/r/pulls/7/files' "$calls" || { echo "FAIL G: complete_files call shape: $(cat "$calls")"; rc=1; }
  out=$(review_guide_complete_files "$big" okguide o/r 7)
  [ "$(review_guide_hold_reason "$out")" = changes ] || { echo "FAIL G: completed list with the guide: $out"; rc=1; }
  out=$(review_guide_complete_files "$big" failing o/r 7)
  [ "$(jq -r '"\(.files|length) \(.filesUnreadable)"' <<<"$out")" = "100 true" ] || { echo "FAIL G: failed listing not unreadable: $out"; rc=1; }
  [ "$(review_guide_hold_reason "$out")" = unreadable ] || { echo "FAIL G: failed listing cause"; rc=1; }
  out=$(review_guide_complete_files "$big" rest_cap o/r 7)
  [ "$(jq -r '.filesUnreadable' <<<"$out")" = true ] || { echo "FAIL G: listing at the REST cap trusted"; rc=1; }
  : >"$calls"
  out=$(review_guide_complete_files "$big" ok132 "" 7)
  grep -q 'repos/{owner}/{repo}/pulls/7/files' "$calls" || { echo "FAIL G: empty owner/repo not the placeholder"; rc=1; }
  : >"$calls"
  small='{"files":[{"path":"a"}]}'
  [ "$(review_guide_complete_files "$small" ok132 o/r 7)" = "$small" ] || { echo "FAIL G: small list changed"; rc=1; }
  review_guide_complete_files '{"state":"OPEN"}' ok132 o/r 7 >/dev/null
  review_guide_complete_files "$done_big" ok132 o/r 7 >/dev/null
  [ ! -s "$calls" ] || { echo "FAIL G: complete_files called gh without need: $(cat "$calls")"; rc=1; }
  rm -f "$calls"
  review_guide_update_due 3 0 3 || { echo "FAIL G: 3 findings not due"; rc=1; }
  review_guide_update_due 2 0 3 && { echo "FAIL G: 2 findings due"; rc=1; }
  review_guide_update_due 0 1 3 || { echo "FAIL G: a regression not due"; rc=1; }
  [ "$(audit_interval_days '' review-guide '')" = 7 ] || { echo "FAIL G: default interval not 7"; rc=1; }
  [ -z "$(audit_interval_days '' review-guide 0)" ] || { echo "FAIL G: machine 0 not off"; rc=1; }
  [ -z "$(audit_interval_days '' quality '')" ] || { echo "FAIL G: quality gained a default"; rc=1; }
  [ -z "$(audit_interval_days '{bad' review-guide '')" ] || { echo "FAIL G: unparseable config not off"; rc=1; }
  [ -n "$(audit_interval_problem '{bad' review-guide '')" ] || { echo "FAIL G: unparseable config not reported"; rc=1; }
  # Without lib/version.sh the findings read refuses rather than reporting none.
  review_guide_findings /nonexistent 0 2>/dev/null && { echo "FAIL G: findings without _runner_file_mtime"; rc=1; }
  exit "$rc"
) || bad G "library checks"
[ "$FAIL" = "$F0" ] && ok G "touches / hold_reason / complete_files / update_due / default interval / findings guard"

# The literal name lives in ONE place (single-rule); comments, whole-line or
# trailing after quote-free code, may name it.
lit=$(grep -n 'REVIEW\.md' "$HERE/../lib"/*.sh "$HERE/../pr-watch.sh" "$HERE/../review-guide-audit.sh" \
      | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' | grep -vE '^[^:]*:[0-9]*:[^#"'"'"']*[[:space:]]#.*REVIEW\.md' | grep -v 'lib/review-guide.sh:[0-9]*:REVIEW_GUIDE_FILE="REVIEW.md"')
[ -z "$lit" ] && ok G "REVIEW.md is spelled only in REVIEW_GUIDE_FILE" || bad G "literal REVIEW.md outside the constant: $lit"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "review-guide: all passed" || echo "review-guide: FAILURES"
[ "$FAIL" -eq 0 ]
