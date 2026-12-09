#!/usr/bin/env bash
# test-poller-epic-review-dispatch.sh — the poller's automatic epic review
# start (issue #446): _dispatch_epic_review_pass, extracted from poller.sh
# (sourcing poller.sh would run a whole tick) and driven with a tmux stub.
#
# Cases:
#   a  defaults (RUN_ISSUES_EPIC_AUTO_REVIEW unset)  → no spawn
#   b  AUTO_REVIEW=1, two repos with due epics       → exactly ONE spawn per
#      tick, for the first due epic, epic-review.sh with --repo/--remote and
#      --close-on-met (the automatic close is on by default, issue #546)
#   c  RUN_ISSUES_EPIC_AUTO_CLOSE=0, or the alias
#      RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET=0             → no --close-on-met
#   d  GLOBAL_MAX full                                → no spawn, budget kept
#   e  the epic's review session already running      → no second spawn
#   f  nothing due                                    → no spawn
#   g  poller.sh wiring: budget reset once per tick before the repo loop, the
#      due list reset per repo × remote, the pass behind _claude_work_allowed
#
# Run: bash tests/test-poller-epic-review-dispatch.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLLER="$HERE/../poller.sh"

WORK=$(mktemp -d -t poller-epic-review.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

FAIL=0
ok()  { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; FAIL=1; }

# session_suffix lives in lib/git-remote.sh (function-only).
# shellcheck source=../lib/git-remote.sh
. "$HERE/../lib/git-remote.sh"
# epic_review_forward_env (the settings passed on to the review, issue #528)
# lives in lib/epic.sh, which sources with `set -e`.
# shellcheck source=../lib/epic.sh
RUN_ISSUES_ENV_FILE=/dev/null . "$HERE/../lib/epic.sh"
set +e

extract_fn() {
  awk -v fname="$1" '
    $0 ~ "^"fname"\\(\\) \\{" { p=1 }
    p { print }
    p && /^\}/ { exit }
  ' "$POLLER"
}
eval "$(extract_fn _running_session_name)"
eval "$(extract_fn _dispatch_epic_review_pass)"
declare -F _dispatch_epic_review_pass >/dev/null || { bad "could not extract _dispatch_epic_review_pass"; exit 1; }

# tmux stub: `ls` prints $WORK/active sessions; has-session matches
# $WORK/running; new-session is logged.
TMUX_LOG="$WORK/tmux.log"
BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/tmux" <<SH
#!/usr/bin/env bash
case "\$1" in
  ls) n=\$(cat "$WORK/active" 2>/dev/null || echo 0); [ "\$n" -gt 0 ] || exit 1
      i=0; while [ "\$i" -lt "\$n" ]; do echo "run-issues-busy-\$i: 1 windows"; i=\$((i+1)); done ;;
  has-session) t="\${3#=}"; grep -qxF "\$t" "$WORK/running" 2>/dev/null ;;
  new-session) echo "\$*" >> "$TMUX_LOG" ;;
esac
SH
chmod +x "$BIN/tmux"
export PATH="$BIN:$PATH"

# Loop-scope globals the pass reads.
LOG="$WORK/poller.log"; RUNS_LOG="$WORK/runs.log"; GLOBAL_MAX=2
RUN_ISSUES_HOME="/pkg"; ORCH_ENV="RUN_ISSUES_AUTO=1"
REMOTE=origin

reset() { : > "$TMUX_LOG"; : > "$LOG"; echo 0 > "$WORK/active"; : > "$WORK/running"; EPIC_REVIEWS_STARTED=0; }
spawns() { grep -c 'run-issues-epic-review-' "$TMUX_LOG" 2>/dev/null || true; }

# tick <repo-slug:due ...> — one poller tick over the given repos.
tick() {
  local entry
  for entry in "$@"; do
    REPO_SLUG="${entry%%:*}"; REPO_PATH="/repos/$REPO_SLUG"; EPIC_REVIEW_DUE="${entry#*:}"
    _dispatch_epic_review_pass
  done
}

# ---- a ----
reset; unset RUN_ISSUES_EPIC_AUTO_REVIEW RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET RUN_ISSUES_EPIC_AUTO_CLOSE
tick "org-a:7 9" "org-b:4"
[ "$(spawns)" = 0 ] && ok "a defaults: no review spawn" || bad "a defaults spawned $(spawns)"

# ---- b ----
reset; RUN_ISSUES_EPIC_AUTO_REVIEW=1
tick "org-a:7 9" "org-b:4"
[ "$(spawns)" = 1 ] && ok "b one review per tick over every repo" || bad "b spawns=$(spawns)"
line=$(cat "$TMUX_LOG")
case "$line" in
  *"-s run-issues-epic-review-org-a-7 "*"'/pkg/epic-review.sh' '7' --repo '/repos/org-a' --remote 'origin' --close-on-met 2>&1"*)
    ok "b spawns epic-review.sh for the first due epic, --close-on-met by default" ;;
  *) bad "b command: $line" ;;
esac
case "$line" in *"RUN_ISSUES_AUTO=1"*) ok "b ORCH_ENV is passed" ;; *) bad "b ORCH_ENV missing: $line" ;; esac
grep -qF 'reviewing epic' "$LOG" && ok "b the start is logged" || bad "b no log line"

# ---- c ----
reset; RUN_ISSUES_EPIC_AUTO_CLOSE=0
tick "org-a:7"
{ grep -qF -- "--remote 'origin' 2>&1" "$TMUX_LOG" && ! grep -qF -- "--close-on-met" "$TMUX_LOG"; } \
  && ok "c RUN_ISSUES_EPIC_AUTO_CLOSE=0: no --close-on-met" || bad "c: $(cat "$TMUX_LOG")"
grep -qF "RUN_ISSUES_EPIC_AUTO_CLOSE=0" "$TMUX_LOG" && ok "c the setting is forwarded to the review" || bad "c not forwarded: $(cat "$TMUX_LOG")"
unset RUN_ISSUES_EPIC_AUTO_CLOSE
reset; RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET=0
tick "org-a:7"
! grep -qF -- "--close-on-met" "$TMUX_LOG" && ok "c alias RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET=0: no --close-on-met" || bad "c alias: $(cat "$TMUX_LOG")"
unset RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET

# ---- d ----
reset; echo 2 > "$WORK/active"
tick "org-a:7"
[ "$(spawns)" = 0 ] && [ "$EPIC_REVIEWS_STARTED" = 0 ] && grep -qF 'deferring review of epic 7' "$LOG" \
  && ok "d cap full: no spawn, budget kept, deferral logged" || bad "d spawns=$(spawns) started=$EPIC_REVIEWS_STARTED"

# ---- e ----
reset; echo "run-issues-epic-review-org-a-7" > "$WORK/running"
tick "org-a:7"
[ "$(spawns)" = 0 ] && ok "e running review session: no second spawn" || bad "e spawns=$(spawns)"

# ---- f ----
reset
tick "org-a:" "org-b:"
[ "$(spawns)" = 0 ] && ok "f nothing due: no spawn" || bad "f spawns=$(spawns)"

# ---- g: wiring in poller.sh ----
reset_line=$(grep -n '^EPIC_REVIEWS_STARTED=0$' "$POLLER" | cut -d: -f1)
loop_line=$(grep -n '^while IFS= read -r repo_json; do' "$POLLER" | cut -d: -f1)
{ [ -n "$reset_line" ] && [ -n "$loop_line" ] && [ "$reset_line" -lt "$loop_line" ]; } \
  && ok "g budget reset once per tick, before the repo loop" || bad "g reset=$reset_line loop=$loop_line"
due_line=$(grep -n '^    EPIC_REVIEW_DUE=""$' "$POLLER" | cut -d: -f1)
scan_line=$(grep -n 'epic_process_one "\$REPO_PATH"' "$POLLER" | cut -d: -f1)
gate_line=$(grep -n '^    _claude_work_allowed || continue$' "$POLLER" | cut -d: -f1)
call_line=$(grep -n '^    _dispatch_epic_review_pass$' "$POLLER" | cut -d: -f1)
{ [ -n "$due_line" ] && [ -n "$scan_line" ] && [ -n "$gate_line" ] && [ -n "$call_line" ] \
  && [ "$due_line" -lt "$scan_line" ] && [ "$scan_line" -lt "$gate_line" ] && [ "$gate_line" -lt "$call_line" ]; } \
  && ok "g due list reset per repo, pass behind the usage-limit gate" \
  || bad "g due=$due_line scan=$scan_line gate=$gate_line call=$call_line"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "poller-epic-review-dispatch: all passed" || echo "poller-epic-review-dispatch: FAILURES"
exit "$FAIL"
