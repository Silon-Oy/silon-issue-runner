#!/usr/bin/env bash
# test-epic-supervise-fix.sh — the supervised fix of a held child PR (issue #541,
# action korjaa_pidatetty_pr in lib/epic-supervise.sh + pr-watch.sh --supervise-fix).
#
#   L  lib/pr-watch-lib.sh: the ONE allowlist (pr_supervise_fixable_reason), the
#      blocked_reason parser and the local pending-hold read
#   S  the supervisor with a stub fix command (RUN_ISSUES_EPIC_SUPERVISE_FIX_CMD):
#      S1 a review-gate hold in a supervised epic => one fix round, logged as
#         valvonta_korjaa_pidatetty_pr (peruttava, kierros 1/3, syy, uusi_head);
#         the same head is never fixed twice
#      S2 security / merge_failed / diverged / an unknown gate reason => no call
#      S3 after three rounds a fresh hold gets no call but ONE
#         valvonta_korjauskatto_taynna; the cap reads RUN_ISSUES_SUPERVISE_FIX_ROUNDS
#      S4 an unsupervised epic's child and an issue outside the epic => no call;
#         another machine's run => no call
#      S5 a spent round (rc 12) is done and logged as huomio; nothing to fix
#         (rc 11) logs nothing and is asked again; a transient failure is logged
#         once and retried
#   P  pr-watch.sh --supervise-fix against a real git origin:
#      P1 review hold => agent on the synced head with findings + criteria,
#         leased push, needs-human removed, one comment, result line, marker
#      P2 security reason / no hold marker / marker on an older head / no
#         needs-human => exit 11, no agent, no push
#      P3 a diverged worktree => exit 13, worktree_diverged hold, nothing pushed
#      P4 no commit from the agent => exit 12, no push, label kept; the same
#         head is not tried again (exit 11, the agent does not run)
#   E  end to end: epic_log_tick with the real pr-watch.sh => pushed, label
#      removed, log line with the new head
#
# Plain bash, no network. Run: bash tests/test-epic-supervise-fix.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
export PR_WATCH_TICK_LOG=/dev/null

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

WORK="$(mktemp -d -t epic-supervise-fix.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"
export RUN_ISSUES_LOG_DIR="$WORK/logs"
export RUN_ISSUES_LOCK_ROOT="$WORK/locks"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.t
unset RUN_ISSUES_GITHUB_APP_ID RUN_ISSUES_GITHUB_APP_INSTALLATION_ID RUN_ISSUES_GITHUB_APP_PRIVATE_KEY_PATH
unset RUN_ISSUES_SUPERVISE_FIX_ROUNDS

# shellcheck source=../lib/epic-log.sh
. "$HERE/../lib/epic-log.sh"
# shellcheck source=../lib/epic-supervise.sh
. "$HERE/../lib/epic-supervise.sh"
set +e

if [ -z "$(_epic_log_timeout_bin)" ]; then
  echo "SKIP: no GNU timeout binary (timeout/gtimeout)"
  exit 0
fi

FAIL=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi; }
count() { if [ -f "$1" ]; then grep -c -- "$2" "$1"; else echo 0; fi; }

# ===========================================================================
echo "== L: the allowlist and the local pending hold"
for r in review_gate_failed semantic_gate_failed ci_repair_failed ci_red_after_resolution; do
  pr_supervise_fixable_reason "$r"; check "L1 $r is fixable" "$?" "0"
done
for r in security_gate_failed merge_failed worktree_diverged rebase_conflict ci_not_reported \
         foo_gate_failed review_gate_failed_pr_1 ""; do
  pr_supervise_fixable_reason "$r"; check "L2 '$r' is not fixable" "$?" "1"
done
check "L3 blocked reason parsed" "$(pr_supervise_reason_from_blocked review_gate_failed_pr_12)" "review_gate_failed"
check "L3 reason without suffix kept" "$(pr_supervise_reason_from_blocked ci_repair_failed)" "ci_repair_failed"
RDL="$WORK/l-run"; mkdir -p "$RDL"
pr_supervise_pending_hold "$RDL" 5 >/dev/null; check "L4 no state.jsonl => none" "$?" "1"
printf '%s\n' '{"event":"pr_held","data":{"pr":"5","reason":"review_gate_failed","head":"aaa1"}}' \
  '{"event":"pr_held","data":{"pr":"6","reason":"security_gate_failed","head":"ccc3"}}' > "$RDL/state.jsonl"
check "L5 newest hold of the PR" "$(pr_supervise_pending_hold "$RDL" 5)" "review_gate_failed aaa1"
pr_supervise_pending_hold "$RDL" 6 >/dev/null; check "L6 security hold => none" "$?" "1"
touch "$(pr_supervise_fix_marker "$RDL" aaa1)"
pr_supervise_pending_hold "$RDL" 5 >/dev/null; check "L7 tried head => none" "$?" "1"
printf '%s\n' '{"event":"pr_held","data":{"pr":"5","reason":"review_gate_failed","head":"unknown"}}' >> "$RDL/state.jsonl"
pr_supervise_pending_hold "$RDL" 5 >/dev/null; check "L8 unknown head => none" "$?" "1"
check "L9 one allowlist definition" \
  "$(grep -l '^PR_SUPERVISE_FIXABLE_REASONS=' "$HERE"/../lib/*.sh "$HERE/../pr-watch.sh" | wc -l | tr -d ' ')" "1"

# ===========================================================================
# Supervisor harness (the test-epic-supervise.sh shape).
STUB="$WORK/status-stub.sh"
export STUB_FILE="$WORK/status.json"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
cat "$STUB_FILE" 2>/dev/null
EOF
chmod +x "$STUB"
export RUN_ISSUES_EPIC_LOG_STATUS_CMD="$STUB"

BIN="$WORK/bin"; mkdir -p "$BIN"
export GH_CALLS="$WORK/gh-calls"
# gh: the supervision switch (events, permission) for the S tests; P/E install
# their own gh in front of this one.
cat > "$BIN/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
if [ "$1" = "api" ]; then
  case "$2" in
    */events*) echo '[{"id":1,"event":"labeled","label":{"name":"supervised"},"actor":{"login":"alice","type":"User"}}]'; exit 0 ;;
    */collaborators/alice/permission) echo write; exit 0 ;;
  esac
fi
exit 1
EOF
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"

export FIX_CALLS="$WORK/fix-calls"
cat > "$BIN/fix-stub" <<'EOF'
#!/usr/bin/env bash
# args: --supervise-fix --run <rid> --head <h> --round <k> --cap <c> <path> <pr>
echo "$*" >> "$FIX_CALLS"
rid="$3" head="$5" path="${10}"
[ "${FIX_MARK:-1}" = 1 ] && touch "$path/.claude/run-issues/$rid/supervise-fix.$head"
echo "noise on stdout"
echo "SUPERVISE_FIX_RESULT: ${FIX_OUT:-{\"tulos\":\"korjattu\",\"uusi_head\":\"bbb2\",\"label_poistettu\":true}}"
exit "${FIX_RC:-0}"
EOF
chmod +x "$BIN/fix-stub"
export RUN_ISSUES_EPIC_SUPERVISE_FIX_CMD="$BIN/fix-stub"

REPO_PATH="$WORK/repo"; mkdir -p "$REPO_PATH"
LOG="$(epic_log_path o/r 100)"
count_kind() { if [ -f "$LOG" ]; then jq -c --arg k "$1" 'select(.laji == $k)' "$LOG" | grep -c .; else echo 0; fi; }
fixes() { count "$FIX_CALLS" " $1\$"; }

reset() {
  rm -rf "$RUN_ISSUES_LOG_DIR" "$RUN_ISSUES_LOCK_ROOT" "$GH_CALLS" "$FIX_CALLS" "$REPO_PATH/.claude"
  FIX_RC=0; FIX_MARK=1; FIX_OUT=""; export FIX_RC FIX_MARK FIX_OUT
  unset RUN_ISSUES_SUPERVISE_FIX_ROUNDS
}
child() { jq -nc --argjson n "$1" '{number: $n, state: "open", repo: "o/r", labels: []}'; }
# run <n> <status> <blocked_reason> <pr> [<is_local>] [<run_id>]
run() {
  jq -nc --argjson n "$1" --arg st "$2" --arg br "$3" --argjson pr "$4" \
    --argjson loc "${5:-true}" --arg id "${6:-run-$1}" --arg rp "$REPO_PATH" '
    {run_id: $id, issue_number: $n, owner_repo: "o/r", repo_slug: "r",
     started_at: "2026-12-01T00:00:00Z", class: "attention", class_reason: "blocked",
     status: $st, blocked_reason: $br, repo_path: $rp, remote: "origin", is_local: $loc,
     pr_url: "https://github.com/o/r/pull/\($pr)", github: {pr_state: "OPEN"}}'
}
# held <run_id> <pr> <reason> <head> — a pr_held event in the run's state.jsonl.
held() {
  mkdir -p "$REPO_PATH/.claude/run-issues/$1"
  jq -nc --arg p "$2" --arg r "$3" --arg h "$4" '{event: "pr_held", data: {pr: $p, reason: $r, head: $h}}' \
    >> "$REPO_PATH/.claude/run-issues/$1/state.jsonl"
}
# doc <children> <runs> [<supervised>]
doc() {
  jq -nc --argjson subs "$(printf '%s\n' "$1" | jq -s -c '.')" \
    --argjson runs "$(printf '%s\n' "$2" | jq -s -c '[.[] | select(. != null)]')" \
    --argjson sup "${3:-true}" '
    {schema_version: 1, enrichment: {repos_failed: []}, runs: $runs,
     epics: [{repo_slug: "r", epic_number: 100, epic_title: "E",
              epic_url: "https://github.com/o/r/issues/100",
              sub_issues: $subs, source: "sub_issues"}
             + (if $sup then {supervised: true} else {} end)]}' > "$STUB_FILE"
}
tick() { epic_log_tick >/dev/null 2>&1; }
ev_field() { jq -r --arg k "$1" "select(.laji == \$k) | $2" "$LOG" 2>/dev/null | tail -n 1; }

# ===========================================================================
echo "== S1: review hold in a supervised epic => one round"
reset
doc "$(child 1)" "$(run 1 blocked review_gate_failed_pr_11 11)"
held run-1 11 review_gate_failed aaa1
tick
check "S1 one fix call" "$(fixes 11)" "1"
check "S1 call names run, head, round 1 of 3" \
  "$(count "$FIX_CALLS" "^--supervise-fix --run run-1 --head aaa1 --round 1 --cap 3 $REPO_PATH 11\$")" "1"
check "S1 logged once" "$(count_kind valvonta_korjaa_pidatetty_pr)" "1"
check "S1 log fields" \
  "$(ev_field valvonta_korjaa_pidatetty_pr '"\(.luokka)/\(.tiedot.peruttavuus)/\(.tiedot.kierros)/\(.tiedot.katto)/\(.tiedot.syy)/\(.tiedot.vanha_head)/\(.tiedot.uusi_head)/\(.lapsi)"')" \
  "eteneminen/peruttava/1/3/review_gate_failed/aaa1/bbb2/1"
tick
check "S1 the same head is not fixed again" "$(fixes 11)" "1"
held run-1 11 review_gate_failed ccc3
tick
check "S1 a new hold on a new head => round 2" "$(count "$FIX_CALLS" "--head ccc3 --round 2 --cap 3")" "1"
check "S1 the report counts the rounds as peruttava actions" \
  "$(bash -c '. "$1/lib/epic-report.sh"; epic_report_metrics "$2" "" | jq -r ".actions.peruttava"' _ "$HERE/.." "$LOG")" "2"

# ===========================================================================
echo "== S2: holds that stay with a human"
reset
doc "$(child 1)
$(child 2)
$(child 3)
$(child 4)
$(child 5)" "$(run 1 blocked security_gate_failed_pr_21 21)
$(run 2 blocked merge_failed_pr_22 22)
$(run 3 blocked worktree_diverged_pr_23 23)
$(run 4 blocked foo_gate_failed_pr_24 24)
$(run 5 blocked review_gate_failed_pr_25 25)"
held run-1 21 security_gate_failed a1
held run-2 22 merge_failed a2
held run-3 23 worktree_diverged a3
held run-4 24 foo_gate_failed a4
# run-5: the run is review-held but its newest hold is the security gate's.
held run-5 25 review_gate_failed a5
held run-5 25 security_gate_failed a6
tick; tick
check "S2 security / merge_failed / diverged / unknown gate => no call" \
  "$(if [ -f "$FIX_CALLS" ]; then wc -l < "$FIX_CALLS" | tr -d ' '; else echo 0; fi)" "0"

# ===========================================================================
echo "== S3: the round cap"
reset
doc "$(child 1)" "$(run 1 blocked review_gate_failed_pr_11 11)"
for h in a1 a2 a3; do held run-1 11 review_gate_failed "$h"; tick; done
check "S3 three rounds" "$(fixes 11)" "3"
check "S3 no cap note while rounds remain" "$(count_kind valvonta_korjauskatto_taynna)" "0"
held run-1 11 review_gate_failed a4
tick; tick
check "S3 fourth hold => no call" "$(fixes 11)" "3"
check "S3 cap noted exactly once" "$(count_kind valvonta_korjauskatto_taynna)" "1"
check "S3 cap note fields" \
  "$(ev_field valvonta_korjauskatto_taynna '"\(.luokka)/\(.tiedot.kierroksia)/\(.tiedot.katto)/\(.tiedot.syy)/\(.tiedot.peruttavuus // "-")"')" \
  "huomio/3/3/review_gate_failed/-"
reset
export RUN_ISSUES_SUPERVISE_FIX_ROUNDS=1
doc "$(child 1)" "$(run 1 blocked ci_repair_failed_pr_11 11)"
held run-1 11 ci_repair_failed b1; tick
held run-1 11 ci_repair_failed b2; tick
check "S3 RUN_ISSUES_SUPERVISE_FIX_ROUNDS=1 => one round" "$(fixes 11)" "1"
check "S3 ... then the cap note" "$(count_kind valvonta_korjauskatto_taynna)" "1"
unset RUN_ISSUES_SUPERVISE_FIX_ROUNDS

# ===========================================================================
echo "== S4: outside a supervised epic, another machine"
reset
doc "$(child 1)" "$(run 1 blocked review_gate_failed_pr_11 11)" false
held run-1 11 review_gate_failed aaa1
tick; tick
check "S4 unsupervised epic's child => no call" "$(fixes 11)" "0"
reset
doc "$(child 1)" "$(run 1 blocked review_gate_failed_pr_11 11)
$(run 9 blocked review_gate_failed_pr_19 19)"
held run-9 19 review_gate_failed aaa9
tick; tick
check "S4 an issue outside the epic => no call" "$(fixes 19)" "0"
reset
doc "$(child 1)" "$(run 1 blocked review_gate_failed_pr_11 11 false)"
held run-1 11 review_gate_failed aaa1
tick; tick
check "S4 another machine's run => no call" "$(fixes 11)" "0"

# ===========================================================================
echo "== S5: outcomes of a round"
reset
FIX_RC=12; FIX_OUT='{"tulos":"ei_korjattu","selitys":"korjausagentti ei tuottanut korjaavaa committia"}'
export FIX_RC FIX_OUT
doc "$(child 1)" "$(run 1 blocked review_gate_failed_pr_11 11)"
held run-1 11 review_gate_failed aaa1
tick; tick
check "S5 spent round: one call" "$(fixes 11)" "1"
check "S5 spent round logged as huomio" \
  "$(ev_field valvonta_korjaa_pidatetty_pr '"\(.luokka)/\(.tiedot.tulos)/\(.tiedot.kierros)"')" "huomio/ei_korjattu/1"
reset
FIX_RC=11; FIX_MARK=0; FIX_OUT='{"tulos":"ei_kelpaa","selitys":"PR:llä ei ole needs-human-labelia"}'
export FIX_RC FIX_MARK FIX_OUT
doc "$(child 1)" "$(run 1 blocked review_gate_failed_pr_11 11)"
held run-1 11 review_gate_failed aaa1
tick; tick
check "S5 nothing to fix: asked again next tick" "$(fixes 11)" "2"
check "S5 nothing to fix: nothing logged" \
  "$(( $(count_kind valvonta_korjaa_pidatetty_pr) + $(count_kind valvonta_toimi_epaonnistui) ))" "0"
reset
FIX_RC=4; FIX_MARK=0; FIX_OUT='{"tulos":"ohimenava","selitys":"PR:n luku epäonnistui"}'
export FIX_RC FIX_MARK FIX_OUT
doc "$(child 1)" "$(run 1 blocked review_gate_failed_pr_11 11)"
held run-1 11 review_gate_failed aaa1
tick; tick
check "S5 transient: retried" "$(fixes 11)" "2"
check "S5 transient: failure logged once" "$(count_kind valvonta_toimi_epaonnistui)" "1"
FIX_RC=0; FIX_MARK=1; FIX_OUT=""; export FIX_RC FIX_MARK FIX_OUT
tick
check "S5 succeeds on retry, still round 1" \
  "$(ev_field valvonta_korjaa_pidatetty_pr '.tiedot.kierros')" "1"

# ===========================================================================
echo "== S6: one fix round per poller tick"
reset
doc "$(child 1)
$(child 2)
$(child 3)" "$(run 1 blocked review_gate_failed_pr_11 11)
$(run 2 blocked review_gate_failed_pr_12 12)
$(run 3 blocked ci_repair_failed_pr_13 13)"
held run-1 11 review_gate_failed aaa1
held run-2 12 review_gate_failed aaa2
held run-3 13 ci_repair_failed aaa3
tick
check "S6 three held PRs => one round in the first tick" "$(wc -l < "$FIX_CALLS" | tr -d ' ')" "1"
check "S6 the deferred PRs are not logged as failed" "$(count_kind valvonta_toimi_epaonnistui)" "0"
tick
check "S6 the second tick => the second round" "$(wc -l < "$FIX_CALLS" | tr -d ' ')" "2"
tick
check "S6 every held PR gets its round" "$(( $(fixes 11) + $(fixes 12) + $(fixes 13) ))" "3"
check "S6 each round logged once" "$(count_kind valvonta_korjaa_pidatetty_pr)" "3"
reset
# A round that finds nothing to fix (rc 11, a PR a human already handled) does
# not spend the budget: it must not starve the other held PRs.
cat > "$BIN/fix-stub-11" <<'EOS'
#!/usr/bin/env bash
pr="${11}"
if [ "$pr" = 11 ]; then
  echo "$*" >> "$FIX_CALLS"
  echo 'SUPERVISE_FIX_RESULT: {"tulos":"ei_kelpaa","selitys":"ei labelia"}'; exit 11
fi
FIX_RC=0 exec "$(dirname "$0")/fix-stub" "$@"
EOS
chmod +x "$BIN/fix-stub-11"
RUN_ISSUES_EPIC_SUPERVISE_FIX_CMD="$BIN/fix-stub-11"
doc "$(child 1)
$(child 2)" "$(run 1 blocked review_gate_failed_pr_11 11)
$(run 2 blocked review_gate_failed_pr_12 12)"
held run-1 11 review_gate_failed aaa1
held run-2 12 review_gate_failed aaa2
tick
check "S6 nothing-to-fix does not spend the tick's round" "$(fixes 12)" "1"
RUN_ISSUES_EPIC_SUPERVISE_FIX_CMD="$BIN/fix-stub"

# ===========================================================================
# pr-watch.sh --supervise-fix against a real origin.
PRWATCH="$HERE/../pr-watch.sh"
PBIN="$WORK/pbin"; mkdir -p "$PBIN"
# gh for P/E: the supervision switch as above, plus the PR. The PR's head is
# origin's feature/x; GH_REASON / GH_HOLD_HEAD / GH_NO_LABEL / GH_NO_MARKER shape
# the hold. Every call goes to $P/gh.log, comment bodies to $P/comments.
cat > "$PBIN/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$P/gh.log"
head=$(git --git-dir="$ORIGIN" rev-parse feature/x)
case "$*" in
  *"--jq .state"*) echo OPEN; exit 0 ;;
esac
case "$1 $2" in
  "pr view")
    jq -nc --arg h "$head" --arg hh "${GH_HOLD_HEAD:-$head}" --arg r "${GH_REASON:-review_gate_failed}" \
      --arg nl "${GH_NO_LABEL:-0}" --arg nm "${GH_NO_MARKER:-0}" '
      {state: "OPEN", headRefOid: $h, baseRefName: "main", statusCheckRollup: [],
       labels: ([{name: "auto-merge"}] + (if $nl == "1" then [] else [{name: "needs-human"}] end)),
       comments: ([{createdAt: "2026-12-01T00:00:00Z", body: "hello"}]
         + (if $nm == "1" then [] else
              [{createdAt: "2026-12-02T00:00:00Z",
                body: "<!-- run-issues:pr-held reason=\($r) head=\($hh) -->\n\nLöydöksiä."}] end))}'
    exit 0 ;;
  "pr comment") { cat; echo; echo "-----"; } >> "$P/comments"; exit 0 ;;
  "run list") echo '[]'; exit 0 ;;
esac
if [ "$1" = api ]; then
  case "$*" in
    *"--method DELETE"*labels/needs-human*) echo "{}"; exit 0 ;;
    *"--method POST"*labels*) echo "[]"; exit 0 ;;
    *events*) echo '[{"id":1,"event":"labeled","label":{"name":"supervised"},"actor":{"login":"alice","type":"User"}}]'; exit 0 ;;
    */collaborators/alice/permission*) echo write; exit 0 ;;
    *) echo "{}"; exit 0 ;;
  esac
fi
exit 0
EOF
chmod +x "$PBIN/gh"
# claude mock: CLAUDE_MODE commit (default) | none. Records that it ran and on
# which head, and keeps its arguments (the prompt travels in -p).
cat > "$PBIN/claude-mock" <<'EOF'
#!/usr/bin/env bash
touch "$P/agent_ran"
git rev-parse HEAD > "$P/agent_head"
printf '%s\n' "$@" > "$P/agent_args"
case "${CLAUDE_MODE:-commit}" in
  commit) echo fix > fix.txt; git add fix.txt; git commit -qm "fix: review finding" ;;
esac
echo "MERGE_GATE_FIX_RESULT: FIXED"
EOF
chmod +x "$PBIN/claude-mock"

# psetup <name> — origin (main + feature/x), repo, the run's worktree in sync,
# a run-dir held by the review gate on PR 7. Sets P ORIGIN PREPO WT RD H.
psetup() {
  P="$WORK/p-$1"; mkdir -p "$P"; export P
  ORIGIN="$P/origin.git"; PREPO="$P/repo"; WT="$P/wt"
  export ORIGIN
  git init -q --bare "$ORIGIN"; git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
  git init -q "$PREPO"; git -C "$PREPO" symbolic-ref HEAD refs/heads/main
  (
    cd "$PREPO"
    git remote add origin "$ORIGIN"
    echo base > base.txt; git add base.txt; git commit -qm base; git push -q origin main
    git checkout -q -b feature/x
    echo feature > feature.txt; git add feature.txt; git commit -qm f1; git push -q origin feature/x
    git checkout -q main
  )
  git -C "$PREPO" worktree add -q "$WT" feature/x
  H=$(git -C "$WT" rev-parse HEAD)
  RD="$PREPO/.claude/run-issues/run-1"
  (
    . "$HERE/../lib/state.sh"
    set +e
    state_init "$RD" run-1 "$PREPO" 5 >/dev/null
    state_set "$RD" pr_url "https://github.com/o/r/pull/7"
    state_set "$RD" worktree_path "$WT"
    state_set "$RD" branch feature/x
    state_finalize "$RD" blocked review_gate_failed_pr_7
    state_event "$RD" pr_held pr=7 reason=review_gate_failed head="$H"
  )
  jq -nc '{number: 5, title: "T", body: "Tausta.\n\n## Hyväksyntäkriteerit\n\n- [ ] Kriteeri-XYZ täyttyy\n"}' > "$RD/issue.json"
  printf '%s\n' 'high|varma|lib/x.sh:3|Löydös-ABC: virheellinen ehto' > "$RD/merge-gate-review-$H.findings"
  unset GH_REASON GH_HOLD_HEAD GH_NO_LABEL GH_NO_MARKER CLAUDE_MODE
}
# pfix [<round>] — one supervised fix round on PR 7. Sets RC OUT.
pfix() {
  OUT=$( PATH="$PBIN:$PATH" RUN_ISSUES_CLAUDE_CMD="$PBIN/claude-mock" \
    PR_WATCH_REVIEW_FIX_TIMEOUT=60 PR_WATCH_CI_REPAIR_TIMEOUT=60 \
    "$PRWATCH" --supervise-fix --run run-1 --head "$H" --round "${1:-1}" --cap 3 "$PREPO" 7 2>"$P/stderr" )
  RC=$?
}
origin_tip() { git --git-dir="$ORIGIN" rev-parse feature/x; }
result() { printf '%s\n' "$OUT" | sed -n 's/^SUPERVISE_FIX_RESULT: //p' | tail -n 1 | jq -r "$1"; }

# ===========================================================================
echo "== P1: review hold => fixed, pushed, label removed"
psetup p1
pfix
check "P1 exit 0" "$RC" "0"
NEW=$(origin_tip)
check "P1 origin moved to a child of the held head" "$(git --git-dir="$ORIGIN" rev-parse "$NEW^")" "$H"
check "P1 agent ran on the held head" "$(cat "$P/agent_head" 2>/dev/null)" "$H"
check "P1 prompt carries the finding" "$(grep -c 'Löydös-ABC' "$P/agent_args" 2>/dev/null)" "1"
check "P1 prompt carries the issue's criteria" "$(grep -c 'Kriteeri-XYZ' "$P/agent_args" 2>/dev/null)" "1"
check "P1 needs-human removed" "$(count "$P/gh.log" 'method DELETE .*labels/needs-human')" "1"
check "P1 one comment naming the round" "$(count "$P/comments" 'kierros 1/3')" "1"
check "P1 result line" "$(result '"\(.tulos)/\(.syy)/\(.vanha_head)/\(.uusi_head)"')" \
  "korjattu/review_gate_failed/$H/$NEW"
check "P1 head marker written" "$([ -e "$RD/supervise-fix.$H" ] && echo yes)" "yes"
check "P1 attempt and push recorded" \
  "$(jq -r 'select(.event == "supervise_fix_attempted" or .event == "supervise_fix_pushed") | .event' "$RD/state.jsonl" | tr '\n' ' ')" \
  "supervise_fix_attempted supervise_fix_pushed "

# ===========================================================================
echo "== P2: nothing to fix"
for c in security no_marker old_head no_label; do
  psetup "p2-$c"
  case "$c" in
    security) export GH_REASON=security_gate_failed ;;
    no_marker) export GH_NO_MARKER=1 ;;
    old_head) export GH_HOLD_HEAD=0123456789abcdef0123456789abcdef01234567 ;;
    no_label) export GH_NO_LABEL=1 ;;
  esac
  pfix
  check "P2 $c => exit 11" "$RC" "11"
  check "P2 $c => no agent" "$([ -e "$P/agent_ran" ] && echo ran || echo no)" "no"
  check "P2 $c => nothing pushed" "$(origin_tip)" "$H"
  check "P2 $c => no label write" "$(count "$P/gh.log" '^api .*labels')" "0"
done

# ===========================================================================
echo "== P3: diverged worktree => held, nothing pushed"
psetup p3
( cd "$WT" && echo local > local.txt && git add local.txt && git commit -qm local )
LOCAL=$(git -C "$WT" rev-parse HEAD)
git clone -q "$ORIGIN" "$P/other"
( cd "$P/other" && git checkout -q feature/x && echo human > human.txt && git add human.txt \
  && git commit -qm human && git push -q origin feature/x )
H=$(origin_tip)
state_dummy=$(jq -nc --arg h "$H" '{event: "pr_held", data: {pr: "7", reason: "review_gate_failed", head: $h}}')
printf '%s\n' "$state_dummy" >> "$RD/state.jsonl"
pfix
check "P3 exit 13" "$RC" "13"
check "P3 nothing pushed" "$(origin_tip)" "$H"
check "P3 no agent" "$([ -e "$P/agent_ran" ] && echo ran || echo no)" "no"
check "P3 held as worktree_diverged" "$(jq -r .blocked_reason "$RD/run.json")" "worktree_diverged_pr_7"
check "P3 hold marker comment" "$(count "$P/comments" "run-issues:pr-held reason=worktree_diverged head=$H")" "1"
check "P3 the local commit is kept" "$(git -C "$WT" rev-parse HEAD)" "$LOCAL"
check "P3 result line" "$(result .tulos)" "pidatetty_erkaantunut"

# ===========================================================================
echo "== P4: no commit => spent round, not retried on the same head"
psetup p4
export CLAUDE_MODE=none
pfix
check "P4 exit 12" "$RC" "12"
check "P4 nothing pushed" "$(origin_tip)" "$H"
check "P4 label kept" "$(count "$P/gh.log" 'method DELETE')" "0"
check "P4 comment says no fix" "$(count "$P/comments" 'ei tuottanut pushattavaa korjausta')" "1"
check "P4 result line" "$(result .tulos)" "ei_korjattu"
rm -f "$P/agent_ran"
pfix 2
check "P4 same head again => exit 11" "$RC" "11"
check "P4 ... and the agent does not run" "$([ -e "$P/agent_ran" ] && echo ran || echo no)" "no"
unset CLAUDE_MODE

# ===========================================================================
echo "== E: end to end through epic_log_tick and the real pr-watch.sh"
psetup e
reset
unset RUN_ISSUES_EPIC_SUPERVISE_FIX_CMD
rm -f "$GH_CALLS"
jq -nc --arg rp "$PREPO" '
  {schema_version: 1, enrichment: {repos_failed: []},
   runs: [{run_id: "run-1", issue_number: 5, owner_repo: "o/r", repo_slug: "r",
           started_at: "2026-12-01T00:00:00Z", class: "attention", class_reason: "blocked",
           status: "blocked", blocked_reason: "review_gate_failed_pr_7", repo_path: $rp,
           remote: "origin", is_local: true, pr_url: "https://github.com/o/r/pull/7"}],
   epics: [{repo_slug: "r", epic_number: 100, epic_title: "E",
            epic_url: "https://github.com/o/r/issues/100", supervised: true, source: "sub_issues",
            sub_issues: [{number: 5, state: "open", repo: "o/r", labels: []}]}]}' > "$STUB_FILE"
PATH="$PBIN:$PATH" RUN_ISSUES_CLAUDE_CMD="$PBIN/claude-mock" \
  PR_WATCH_REVIEW_FIX_TIMEOUT=60 PR_WATCH_SEMANTIC_FIX_TIMEOUT=60 PR_WATCH_CI_REPAIR_TIMEOUT=60 \
  epic_log_tick >/dev/null 2>&1
NEW=$(origin_tip)
check "E pushed a fix on the held head" "$(git --git-dir="$ORIGIN" rev-parse "$NEW^")" "$H"
check "E needs-human removed" "$(count "$P/gh.log" 'method DELETE .*labels/needs-human')" "1"
check "E log line with the new head" \
  "$(ev_field valvonta_korjaa_pidatetty_pr '"\(.tiedot.peruttavuus)/\(.tiedot.kierros)/\(.tiedot.katto)/\(.tiedot.syy)/\(.tiedot.uusi_head)"')" \
  "peruttava/1/3/review_gate_failed/$NEW"

echo "----------------------------------------"
if [ "$FAIL" -eq 0 ]; then
  echo "epic-supervise-fix: ALL PASS"
  exit 0
fi
echo "epic-supervise-fix: FAILED"
exit 1
