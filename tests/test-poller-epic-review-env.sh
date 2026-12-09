#!/usr/bin/env bash
# test-poller-epic-review-env.sh — the poller's automatic epic review honours
# the poller.env settings (issue #528).
#
# poller.env is sourced into the poller WITHOUT export, and the review runs in a
# tmux session that inherits the tmux server's environment, not the poller's.
# So the settings reach epic-review.sh only on the command line, from the one
# list in lib/epic.sh (EPIC_REVIEW_FORWARD_VARS / epic_review_forward_env).
#
# Cases:
#   a  end to end: poller.env with RUN_ISSUES_EPIC_LOG=1 and
#      RUN_ISSUES_EPIC_REVIEW_ROUNDS=2 (not exported) → the spawned command,
#      run under `env -i` (the tmux server's environment), writes a
#      katselmus_tulos line with round cap 2 (2/2, exit 9) and calls no agent;
#      the poller's own epic_review_max_rounds says 2 as well
#   b  a free-form value (spaces, quotes) survives the command line unchanged
#   c  allowlist: a poller.env name outside the list and an unset listed name
#      do not appear in the command
#   d  the list has ONE definition, and poller.sh names none of its settings
#
# gh is a PATH shim, the agent a stub through RUN_ISSUES_CLAUDE_CMD and the
# machine env file /dev/null — no real agent is ever launched (CLAUDE.md §5.5).
#
# Run: bash tests/test-poller-epic-review-env.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
POLLER="$ROOT/poller.sh"
export RUN_ISSUES_ENV_FILE=/dev/null

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed — epic-review.sh reads issue JSON with jq"
  exit 0
fi

WORK=$(mktemp -d -t poller-epic-review-env.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"

FAIL=0
ok()  { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; FAIL=1; }

# lib/epic.sh carries the forward list and epic_review_max_rounds; it sources
# with `set -e`, which this test does not want.
# shellcheck source=../lib/epic.sh
. "$ROOT/lib/epic.sh"
# shellcheck source=../lib/git-remote.sh
. "$ROOT/lib/git-remote.sh"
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

# --- shims ------------------------------------------------------------------
BIN="$WORK/bin"; mkdir -p "$BIN"
CMD_FILE="$WORK/tmux-cmd"
cat > "$BIN/tmux" <<SH
#!/usr/bin/env bash
case "\$1" in
  ls) exit 1 ;;
  has-session) exit 1 ;;
  new-session) printf '%s' "\$5" > "$CMD_FILE" ;;
esac
SH
STATE="$WORK/state"; mkdir -p "$STATE"
cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$STATE/gh.log"
case "\$1" in
  repo) printf 'silon-oy/demo\n' ;;
  issue)
    case "\$2" in
      view) cat "$STATE/epic.json" ;;
      comment) cat > "$STATE/comment.md" ;;
    esac ;;
  api)
    case "\$*" in
      *"/sub_issues"*) cat "$STATE/subissues.json" ;;
    esac ;;
esac
exit 0
SH
STUB="$WORK/claude-stub"
cat > "$STUB" <<SH
#!/usr/bin/env bash
echo call >> "$WORK/agent.log"
exit 0
SH
chmod +x "$BIN/tmux" "$BIN/gh" "$STUB"
export PATH="$BIN:$PATH"

# Epic #100: two closed children, two findings rounds, no epic-attention (a
# human removed it) — round 3 is due under the default cap, the cap note under 2.
round_comment() {
  jq -cn --arg b "<!-- run-issues:epic-review round=$1 result=findings children= -->
## /run-issues — Epicin katselmus" '{body:$b, author:{login:"bot"}}'
}
jq -n --argjson c "[$(round_comment 1),$(round_comment 2)]" \
  '{title:"Epic", body:"## Hyväksyntäkriteerit\n\n- [ ] criterion one\n", state:"OPEN",
    labels:[{name:"epic"}], comments:$c, author:{login:"tester"}}' > "$STATE/epic.json"
printf '[%s,%s]' \
  '{"number":101,"state":"closed","title":"First","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}' \
  '{"number":102,"state":"closed","title":"Second","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}' \
  > "$STATE/subissues.json"

REPO="$WORK/repo"; git init -q "$REPO"
git -C "$REPO" remote add origin https://github.com/silon-oy/demo.git

# --- poller.env, sourced the way the poller sources it (no export) ----------
unset RUN_ISSUES_EPIC_AUTO_CLOSE RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET RUN_ISSUES_EPIC_LOG RUN_ISSUES_EPIC_REVIEW_ROUNDS RUN_ISSUES_EPIC_REVIEW_MAX \
  RUN_ISSUES_EPIC_REVIEW_TIMEOUT RUN_ISSUES_EPIC_NOTIFY_CMD RUN_ISSUES_EPIC_NOTIFY_TIMEOUT \
  RUN_ISSUES_GITHUB_APP_ID
NOTIFY_VALUE='/opt/notify --to "ops team" it'"'"'s'
cat > "$WORK/poller.env" <<EOF
RUN_ISSUES_EPIC_AUTO_REVIEW=1
RUN_ISSUES_EPIC_LOG=1
RUN_ISSUES_EPIC_REVIEW_ROUNDS=2
RUN_ISSUES_EPIC_AUTO_CLOSE=0
RUN_ISSUES_GITHUB_APP_ID=x-not-forwarded
RUN_ISSUES_EPIC_NOTIFY_CMD=$(printf '%q' "$NOTIFY_VALUE")
EOF
# shellcheck disable=SC1091
. "$WORK/poller.env"

# Loop-scope globals the pass reads.
LOG_DIR="$WORK/logs"; mkdir -p "$LOG_DIR"
LOG="$WORK/poller.log"; RUNS_LOG="$WORK/runs.log"; GLOBAL_MAX=2
RUN_ISSUES_HOME="$ROOT"; ORCH_ENV="RUN_ISSUES_AUTO=1 RUN_ISSUES_LOG_DIR='$LOG_DIR'"
REMOTE=origin; REPO_SLUG=silon-oy-demo; REPO_PATH="$REPO"; EPIC_REVIEW_DUE="100"
EPIC_REVIEWS_STARTED=0

_dispatch_epic_review_pass
CMD="$(cat "$CMD_FILE" 2>/dev/null)"
[ -n "$CMD" ] || { bad "no tmux new-session command recorded"; exit 1; }

# ---- a: run the command in the tmux server's (empty) environment ----------
env -i HOME="$HOME" PATH="$PATH" TMPDIR="${TMPDIR:-/tmp}" \
  RUN_ISSUES_ENV_FILE=/dev/null RUN_ISSUES_CLAUDE_CMD="$STUB" RUN_ISSUES_CLAUDE_PROFILES= \
  bash -c "$CMD; exit \${PIPESTATUS[0]}" > "$WORK/review.out" 2>&1
RC=$?
EVLOG="$LOG_DIR/epic-events/silon-oy__demo__100.jsonl"
got="$(jq -r 'select(.laji == "katselmus_tulos") | "\(.tiedot.tulos) \(.tiedot.kierros)/\(.tiedot.kierroksia_enintaan)"' "$EVLOG" 2>/dev/null)"
[ "$got" = "round_cap 2/2" ] \
  && ok "a review writes katselmus_tulos with the poller.env round cap (2/2)" \
  || bad "a rc=$RC katselmus_tulos='$got' out: $(cat "$WORK/review.out")"
[ "$RC" -eq 9 ] && ok "a review exits 9 (cap note)" || bad "a rc=$RC"
[ ! -f "$WORK/agent.log" ] && ok "a no agent call" || bad "a agent called $(wc -l < "$WORK/agent.log")x"
[ "$(epic_review_max_rounds)" = "2" ] && ok "a the poller's own cap is the same 2" || bad "a poller cap=$(epic_review_max_rounds)"
# The automatic close setting (issue #546) reaches the review: =0 in poller.env
# => no --close-on-met, and the value itself is forwarded (the cap note above is
# the off behaviour; the close at the cap is pinned in test-epic-review-cli.sh).
case "$CMD" in *"--close-on-met"*) bad "a --close-on-met passed despite RUN_ISSUES_EPIC_AUTO_CLOSE=0" ;;
  *) ok "a RUN_ISSUES_EPIC_AUTO_CLOSE=0 => no --close-on-met" ;; esac
case "$CMD" in *"RUN_ISSUES_EPIC_AUTO_CLOSE=0"*) ok "a RUN_ISSUES_EPIC_AUTO_CLOSE is forwarded" ;;
  *) bad "a RUN_ISSUES_EPIC_AUTO_CLOSE not forwarded: $CMD" ;; esac

# ---- b: a free-form value survives unchanged ------------------------------
seen="$(env -i PATH="$PATH" bash -c "${CMD%% \'*} printenv RUN_ISSUES_EPIC_NOTIFY_CMD" 2>/dev/null)"
[ "$seen" = "$NOTIFY_VALUE" ] && ok "b notify command passes through unchanged" \
  || bad "b got '$seen', want '$NOTIFY_VALUE'"

# ---- c: allowlist ----------------------------------------------------------
case "$CMD" in *RUN_ISSUES_GITHUB_APP_ID*) bad "c a name outside the list leaked: $CMD" ;;
  *) ok "c a poller.env name outside the list is not passed" ;; esac
case "$CMD" in *RUN_ISSUES_EPIC_REVIEW_TIMEOUT*|*RUN_ISSUES_EPIC_NOTIFY_TIMEOUT*) bad "c unset name passed: $CMD" ;;
  *) ok "c an unset listed name is not passed (the review keeps its default)" ;; esac

# ---- d: one list ------------------------------------------------------------
defs="$(grep -rn '^EPIC_REVIEW_FORWARD_VARS=' "$ROOT" --include='*.sh' | wc -l | tr -d ' ')"
[ "$defs" = "1" ] && ok "d the forward list has one definition" || bad "d definitions=$defs"
if grep -vE '^[[:space:]]*#' "$POLLER" | grep -qE 'RUN_ISSUES_EPIC_(LOG|REVIEW_ROUNDS)='; then
  bad "d poller.sh carries its own copy of the forwarded names"
else
  ok "d poller.sh names none of the forwarded settings itself"
fi

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "poller-epic-review-env: all passed" || echo "poller-epic-review-env: FAILURES"
exit "$FAIL"
