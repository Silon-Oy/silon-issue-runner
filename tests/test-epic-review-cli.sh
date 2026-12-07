#!/usr/bin/env bash
# test-epic-review-cli.sh — epic-review.sh, the operator surface of the epic
# review (issue #274).
#
# WHAT IS PINNED HERE:
#   (a) --dry-run + findings => report printed, exit 6, ZERO GitHub writes;
#   (b) findings => exactly one epic-attention label add and one comment that
#       carries the marker and names the criteria;
#   (c) the marker already on the epic => no writes AND no agent call (exit 0);
#   (d) criteria met => one comment, no epic-attention label (exit 0);
#   (e) an epic without sub-issues => exit 3, no writes, no agent call;
#   (f) not open / no `epic` label / not found => exit 2, no writes;
#   (g) launch failure (agent rc 127) => exit 5, no writes;
#   (h) unreadable child set => exit 4, no writes;
#   (i) a failed label write => exit 7;
#   (j) no `issue close` without --close-on-met, no merge, no write to a child
#       in any case;
#   (k) --close-on-met (issue #446): criteria met => exactly one
#       `issue close --reason completed` after the comment, naming the automatic
#       review and the reopen; findings / launch failure / dry-run / marker
#       present => no close; a failed close => exit 8, epic left open.
#   (r) re-review rounds (issue #507): after a findings round, removing
#       epic-attention or a changed child set runs round N+1 (its own comment,
#       numbered marker); --close-on-met closes on a re-review too; a launch
#       failure spends no round; an open child holds the re-review; the round
#       cap writes one note (exit 9, no agent) and a rerun after it is silent;
#       the legacy un-numbered marker counts as round 1.
#
# gh is a PATH shim that logs every call; the agent is stubbed through
# RUN_ISSUES_CLAUDE_CMD and the machine env file is /dev/null, so no real agent
# is ever launched (CLAUDE.md §5.5).
#
# Run: bash tests/test-epic-review-cli.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
ROOT="$HERE/.."
CLI="$ROOT/epic-review.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed — epic-review.sh reads issue JSON with jq"
  exit 0
fi

WORK=$(mktemp -d -t epicreviewcli.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"

FAIL=0
fail() { echo "FAIL: $*"; FAIL=1; }
pass() { echo "PASS: $*"; }

# --- fixture store ---------------------------------------------------------
# epic.json            the epic's `gh issue view --json` payload (absent = not found)
# subissues.json       sub_issues API payload for the epic
# fail/<kind>          presence => that call fails (sub_issues|labels|comment)
# gh.log               one line per gh call (all args)
STATE="$WORK/state"; mkdir -p "$STATE/fail"
BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
set -u
STATE="$STATE"
printf '%s\n' "\$*" >> "\$STATE/gh.log"
expr=""; prev=""
for a in "\$@"; do case "\$prev" in --jq) expr="\$a";; esac; prev="\$a"; done
case "\$1" in
  repo) printf 'silon-oy/demo\n' ;;
  issue)
    case "\$2" in
      view)
        [ -f "\$STATE/epic.json" ] || { echo "not found" >&2; exit 1; }
        if [ -e "\$STATE/fail/view-after-comment" ] && [ "\$3" = 100 ] && [ -e "\$STATE/comment-100.md" ]; then
          echo "view boom" >&2; exit 1
        fi
        cat "\$STATE/epic.json" ;;
      close)
        [ -e "\$STATE/fail/close" ] && { echo "close boom (HTTP 500)" >&2; exit 1; }
        prev=""; for a in "\$@"; do case "\$prev" in --comment) printf '%s' "\$a" > "\$STATE/close-comment.txt";; esac; prev="\$a"; done ;;
      comment)
        [ -e "\$STATE/fail/comment" ] && { cat >/dev/null; echo "comment boom" >&2; exit 1; }
        cat > "\$STATE/comment-\$3.md"
        # The comment lands on the epic: a re-read sees it (the close gate, #527).
        if [ "\$3" = 100 ] && [ -f "\$STATE/epic.json" ]; then
          jq --rawfile b "\$STATE/comment-\$3.md" '.comments += [{body: \$b, author: {login: "bot"}}]' \
            "\$STATE/epic.json" > "\$STATE/epic.json.tmp" && mv "\$STATE/epic.json.tmp" "\$STATE/epic.json"
        fi ;;
      *) : ;;
    esac ;;
  api)
    path=""; graphql=0
    for a in "\$@"; do
      case "\$a" in
        graphql) graphql=1 ;;
        repos/*) [ -z "\$path" ] && path="\$a" ;;
      esac
    done
    if [ "\$graphql" = 1 ]; then
      jq -n '{data:{repository:{issue:{closedByPullRequestsReferences:{nodes:[{number:11}]}}}}}' | jq -r "\${expr:-.}"
      exit 0
    fi
    case "\$path" in
      *"/issues?labels=epic-followup"*) echo '[]' ;;
      *"/issues")
        # The follow-up issue (issue #546): recorded, answered with a number.
        cat > "\$STATE/created.json"; printf '{"number":555,"id":9555}\n' ;;
      *"/sub_issues")
        [ -e "\$STATE/fail/sub_issues" ] && { echo "sub_issues boom" >&2; exit 1; }
        if [ -f "\$STATE/subissues.json" ]; then cat "\$STATE/subissues.json"; else echo '[]'; fi ;;
      *"/pulls/"*"/files")
        printf '[{"filename":"lib/a.sh"}]' | jq -r "\${expr:-.}" ;;
      *"/labels")
        [ -e "\$STATE/fail/labels" ] && { echo "labels boom (HTTP 500)" >&2; exit 1; }
        : ;;
      *) : ;;
    esac ;;
esac
exit 0
SH
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"

# The stub agent: prints $WORK/reply, exits with $WORK/rc; every call counted.
STUB="$WORK/claude-stub"
cat > "$STUB" <<SH
#!/usr/bin/env bash
echo call >> "$WORK/agent.log"
[ -f "$WORK/reply" ] && cat "$WORK/reply"
[ -f "$WORK/rc" ] && exit "\$(cat "$WORK/rc")"
exit 0
SH
chmod +x "$STUB"

REPO="$WORK/repo"; git init -q "$REPO"

REPLY_FINDINGS='Gaps found.

EPIC_FINDING: criterion one | #101 ja #102 eivät yhdessä täytä tätä
EPIC_REVIEW_RESULT: FINDINGS'
REPLY_MET='All good.

EPIC_REVIEW_RESULT: CRITERIA_MET'

# seed [state] [labels-json] [comments-json] — a fresh epic #100 with two children.
seed() {
  rm -rf "$STATE"; mkdir -p "$STATE/fail"
  rm -f "$WORK/agent.log" "$WORK/reply" "$WORK/rc"
  local labels='[{"name":"epic"}]' comments='[]'
  [ -z "${2:-}" ] || labels="$2"
  [ -z "${3:-}" ] || comments="$3"
  jq -n --arg s "${1:-OPEN}" --argjson l "$labels" --argjson c "$comments" \
    '{title:"Epic title", body:"## Hyväksyntäkriteerit\n\n- [ ] criterion one\n", state:$s,
      labels:$l, comments:$c, author:{login:"tester"}}' > "$STATE/epic.json"
  printf '[%s,%s]' \
    '{"number":101,"state":"closed","title":"First","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}' \
    '{"number":102,"state":"closed","title":"Second","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}' \
    > "$STATE/subissues.json"
}

run_cli() { # run_cli [args...] — sets OUT, RC
  OUT=$(env RUN_ISSUES_CLAUDE_CMD="$STUB" RUN_ISSUES_CLAUDE_PROFILES= RUN_ISSUES_ENV_FILE=/dev/null \
    bash "$CLI" 100 --repo "$REPO" "$@" 2>"$WORK/stderr")
  RC=$?
}
writes()       { grep -cE '^issue comment|^api --method POST .*/labels' "$STATE/gh.log" 2>/dev/null || true; }
label_adds()   { grep -cE '^api --method POST .*/issues/100/labels .*epic-attention' "$STATE/gh.log" 2>/dev/null || true; }
comments()     { grep -cE '^issue comment 100' "$STATE/gh.log" 2>/dev/null || true; }
agent_calls()  { [ -f "$WORK/agent.log" ] && wc -l < "$WORK/agent.log" | tr -d ' ' || echo 0; }
forbidden()    { grep -cE '^issue (close|edit)|^pr merge|/issues/10[12]/labels|^issue comment 10[12]' "$STATE/gh.log" 2>/dev/null || true; }
check_forbidden() { [ "$(forbidden)" = "0" ] && pass "$1: no close/merge/child write" || fail "$1: forbidden call: $(grep -E 'close|merge|10[12]' "$STATE/gh.log")"; }

# --- (a) --dry-run + findings -------------------------------------------------
seed; printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli --dry-run
[ "$RC" -eq 6 ] && pass "a: exit 6 (findings)" || fail "a: rc=$RC ($(cat "$WORK/stderr"))"
[ "$(writes)" = "0" ] && pass "a: dry-run wrote nothing" || fail "a: writes=$(writes)"
printf '%s\n' "$OUT" | grep -qF 'criterion one — #101 ja #102' && pass "a: report lists the finding" || fail "a: report: $OUT"
printf '%s\n' "$OUT" | grep -qF 'dry-run complete' && pass "a: dry-run said so" || fail "a: no dry-run line"
[ "$(agent_calls)" = "1" ] && pass "a: agent ran once" || fail "a: agent calls=$(agent_calls)"
check_forbidden a

# --- (b) findings => label + comment, once ----------------------------------
seed; printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli
[ "$RC" -eq 6 ] && pass "b: exit 6" || fail "b: rc=$RC ($(cat "$WORK/stderr"))"
[ "$(label_adds)" = "1" ] && pass "b: epic-attention added once" || fail "b: label adds=$(label_adds)"
[ "$(comments)" = "1" ] && pass "b: one comment" || fail "b: comments=$(comments)"
c="$STATE/comment-100.md"
head -n 1 "$c" 2>/dev/null | grep -qE '^<!-- run-issues:epic-review round=1 result=findings children=[0-9a-f]{12} -->$' \
  && pass "b: numbered marker (round 1, findings, child fp) on the first line" || fail "b: marker missing: $(head -n 1 "$c" 2>/dev/null)"
grep -qF '(kierros 1/3)' "$c" 2>/dev/null && pass "b: heading names the round" || fail "b: no round in heading"
grep -qF -- '- **criterion one** — #101 ja #102' "$c" 2>/dev/null && pass "b: comment names the criterion" || fail "b: comment body: $(cat "$c" 2>/dev/null)"
grep -n 'epic-attention' "$STATE/gh.log" | grep -n 'POST' | head -1 | grep -q . \
  && [ "$(grep -nE '/labels|issue comment' "$STATE/gh.log" | tail -1 | grep -c 'issue comment')" = "1" ] \
  && pass "b: label written before the comment" || fail "b: write order wrong"
check_forbidden b

# The fingerprint of the two seeded children (#101, #102): a met marker that
# names it covers the current set (#540 — a legacy marker names no set and
# re-reviews, see r9).
FP0="$(printf 'silon-oy/demo#101\nsilon-oy/demo#102\n' \
  | env RUN_ISSUES_ENV_FILE=/dev/null bash -c '. "$1/lib/epic.sh"; epic_review_fp_from_refs' _ "$ROOT")"
MET_FP0="$(jq -cn --arg b "<!-- run-issues:epic-review round=1 result=criteria_met children=$FP0 -->
## old review" '{body:$b, author:{login:"bot"}}')"

# --- (c) toisto vaikenee: marker present => no agent, no writes ---------------
seed OPEN '[{"name":"epic"},{"name":"epic-attention"}]' "[$MET_FP0]"
printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli
[ "$RC" -eq 0 ] && pass "c: exit 0 (already recorded)" || fail "c: rc=$RC"
[ "$(writes)" = "0" ] && pass "c: no writes" || fail "c: writes=$(writes)"
[ "$(agent_calls)" = "0" ] && pass "c: agent not called" || fail "c: agent calls=$(agent_calls)"
printf '%s\n' "$OUT" | grep -qF 'already recorded' && pass "c: one line says so" || fail "c: out: $OUT"

# --- (d) criteria met => comment, no label ----------------------------------
seed; printf '%s\n' "$REPLY_MET" > "$WORK/reply"
run_cli
[ "$RC" -eq 0 ] && pass "d: exit 0" || fail "d: rc=$RC ($(cat "$WORK/stderr"))"
[ "$(comments)" = "1" ] && pass "d: one comment" || fail "d: comments=$(comments)"
[ "$(label_adds)" = "0" ] && pass "d: no epic-attention" || fail "d: label adds=$(label_adds)"
grep -qF 'kriteerit täyttyvät' "$STATE/comment-100.md" 2>/dev/null && pass "d: comment reports criteria met" || fail "d: body"
check_forbidden d

# --- (e) no sub-issues => exit 3 ----------------------------------------------
seed; echo '[]' > "$STATE/subissues.json"; printf '%s\n' "$REPLY_MET" > "$WORK/reply"
run_cli
[ "$RC" -eq 3 ] && pass "e: exit 3" || fail "e: rc=$RC"
[ "$(writes)" = "0" ] && [ "$(agent_calls)" = "0" ] && pass "e: no writes, no agent" || fail "e: writes=$(writes) agent=$(agent_calls)"

# --- (f) not open / no epic label / not found => exit 2 ----------------------
seed CLOSED; run_cli
[ "$RC" -eq 2 ] && [ "$(writes)" = "0" ] && pass "f: closed epic => exit 2, no writes" || fail "f: closed rc=$RC"
seed OPEN '[{"name":"auto-run"}]'; run_cli
[ "$RC" -eq 2 ] && [ "$(writes)" = "0" ] && pass "f: no epic label => exit 2, no writes" || fail "f: label rc=$RC"
seed; rm -f "$STATE/epic.json"; run_cli
[ "$RC" -eq 2 ] && pass "f: not found => exit 2" || fail "f: not found rc=$RC"

# --- (g) launch failure => exit 5, no writes ---------------------------------
seed; printf '%s\n' "$REPLY_MET" > "$WORK/reply"; echo 127 > "$WORK/rc"
run_cli
[ "$RC" -eq 5 ] && pass "g: exit 5" || fail "g: rc=$RC"
[ "$(writes)" = "0" ] && pass "g: launch failure wrote nothing" || fail "g: writes=$(writes)"
seed; printf 'no marker at all\n' > "$WORK/reply"; run_cli --dry-run
[ "$RC" -eq 5 ] && pass "g: unparseable output => exit 5" || fail "g: unparseable rc=$RC"

# --- (h) unreadable child set => exit 4 ---------------------------------------
seed; : > "$STATE/fail/sub_issues"; run_cli
[ "$RC" -eq 4 ] && [ "$(writes)" = "0" ] && [ "$(agent_calls)" = "0" ] \
  && pass "h: unreadable graph => exit 4, no writes, no agent" || fail "h: rc=$RC writes=$(writes)"

# --- (i) a failed label write => exit 7 ---------------------------------------
seed; printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"; : > "$STATE/fail/labels"
run_cli
[ "$RC" -eq 7 ] && pass "i: failed write => exit 7" || fail "i: rc=$RC"

# --- (k) --close-on-met (issue #446) -------------------------------------------
closes() { grep -cE '^issue close 100 .*--reason completed' "$STATE/gh.log" 2>/dev/null || true; }
any_close() { grep -cE '^issue close' "$STATE/gh.log" 2>/dev/null || true; }

# k1: criteria met => recorded, then closed once as completed with the comment.
seed; printf '%s\n' "$REPLY_MET" > "$WORK/reply"
run_cli --close-on-met
[ "$RC" -eq 0 ] && pass "k1: exit 0" || fail "k1: rc=$RC ($(cat "$WORK/stderr"))"
[ "$(closes)" = "1" ] && [ "$(any_close)" = "1" ] && pass "k1: exactly one close --reason completed" \
  || fail "k1: closes=$(closes) any=$(any_close)"
grep -qF '(ehto a)' "$STATE/close-comment.txt" 2>/dev/null \
  && grep -qF 'loppukatselmus' "$STATE/close-comment.txt" 2>/dev/null \
  && grep -qF 'avaa epic uudelleen' "$STATE/close-comment.txt" 2>/dev/null \
  && pass "k1: close comment names condition a, the review and the reopen" \
  || fail "k1: close comment: $(cat "$STATE/close-comment.txt" 2>/dev/null)"
[ "$(grep -nE '^issue (comment|close)' "$STATE/gh.log" | head -1 | grep -c 'issue comment')" = "1" ] \
  && pass "k1: review comment written before the close" || fail "k1: write order: $(grep -E '^issue' "$STATE/gh.log")"
grep -qF 'Runner sulkee epicin' "$STATE/comment-100.md" 2>/dev/null \
  && ! grep -qF 'ei sulje epiciä' "$STATE/comment-100.md" \
  && pass "k1: review comment says the runner closes" || fail "k1: review body: $(cat "$STATE/comment-100.md" 2>/dev/null)"

# k2: findings => recorded, never closed.
seed; printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli --close-on-met
[ "$RC" -eq 6 ] && [ "$(any_close)" = "0" ] && pass "k2: findings => exit 6, epic not closed" \
  || fail "k2: rc=$RC closes=$(any_close)"

# k3: launch failure => no writes, no close, exit 5 (the next tick retries).
seed; printf '%s\n' "$REPLY_MET" > "$WORK/reply"; echo 127 > "$WORK/rc"
run_cli --close-on-met
[ "$RC" -eq 5 ] && [ "$(writes)" = "0" ] && [ "$(any_close)" = "0" ] \
  && pass "k3: launch failure => exit 5, no writes, no close" || fail "k3: rc=$RC writes=$(writes) closes=$(any_close)"

# k4: criteria met WITHOUT the flag => the pre-#446 comment, no close.
seed; printf '%s\n' "$REPLY_MET" > "$WORK/reply"
run_cli
[ "$RC" -eq 0 ] && [ "$(any_close)" = "0" ] && grep -qF 'Runner **ei sulje epiciä**' "$STATE/comment-100.md" \
  && pass "k4: no flag => no close, comment unchanged" || fail "k4: rc=$RC closes=$(any_close)"

# k5: a failed close => exit 8 (comment landed, epic stays open).
seed; printf '%s\n' "$REPLY_MET" > "$WORK/reply"; : > "$STATE/fail/close"
run_cli --close-on-met
[ "$RC" -eq 8 ] && [ "$(comments)" = "1" ] && pass "k5: failed close => exit 8, comment recorded" \
  || fail "k5: rc=$RC comments=$(comments)"
grep -qF 'close it by hand' "$WORK/stderr" && pass "k5: the failure is reported" || fail "k5: stderr: $(cat "$WORK/stderr")"

# k6: --dry-run => would close, nothing written.
seed; printf '%s\n' "$REPLY_MET" > "$WORK/reply"
run_cli --dry-run --close-on-met
[ "$RC" -eq 0 ] && [ "$(writes)" = "0" ] && [ "$(any_close)" = "0" ] \
  && printf '%s\n' "$OUT" | grep -qF 'would close epic #100' \
  && pass "k6: dry-run => would close, no writes" || fail "k6: rc=$RC writes=$(writes) out=$OUT"

# k7: marker already present => no agent, no close (once-only).
seed OPEN '[{"name":"epic"},{"name":"epic-complete"}]' "[$MET_FP0]"
printf '%s\n' "$REPLY_MET" > "$WORK/reply"
run_cli --close-on-met
[ "$RC" -eq 0 ] && [ "$(agent_calls)" = "0" ] && [ "$(any_close)" = "0" ] \
  && pass "k7: reviewed epic => no agent, no close" || fail "k7: rc=$RC agent=$(agent_calls) closes=$(any_close)"

# --- (r) re-review rounds (issue #507) -----------------------------------------
# The child-set fingerprint the CLI records for the two seeded children.
seed; printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"; run_cli
FP="$(head -n 1 "$STATE/comment-100.md" | sed -E 's/.*children=([0-9a-f]*).*/\1/')"
round_comment() { # <round> <result> <fp> — a JSON comment carrying a numbered marker
  jq -cn --arg b "<!-- run-issues:epic-review round=$1 result=$2 children=$3 -->
## /run-issues — Epicin katselmus" '{body:$b, author:{login:"bot"}}'
}
LEGACY_FINDINGS='{"body":"<!-- run-issues:epic-review -->\n## /run-issues — Epicin katselmus: löydöksiä\n","author":{"login":"bot"}}'

# r1: round 1 findings, epic-attention removed by a human => round 2 runs.
seed OPEN '[{"name":"epic"},{"name":"epic-complete"}]' "[$(round_comment 1 findings "$FP")]"
printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli
[ "$RC" -eq 6 ] && [ "$(agent_calls)" = "1" ] && [ "$(comments)" = "1" ] \
  && head -n 1 "$STATE/comment-100.md" | grep -qF "round=2 result=findings children=$FP" \
  && pass "r1: label removed => round 2 reviewed, own comment, round=2 marker" \
  || fail "r1: rc=$RC agent=$(agent_calls) comments=$(comments) head=$(head -n 1 "$STATE/comment-100.md" 2>/dev/null)"

# r2: round 1 findings, label still on, same child set => silent, no agent.
seed OPEN '[{"name":"epic"},{"name":"epic-attention"}]' "[$(round_comment 1 findings "$FP")]"
printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli
[ "$RC" -eq 0 ] && [ "$(agent_calls)" = "0" ] && [ "$(writes)" = "0" ] \
  && pass "r2: no trigger => exit 0, no agent, no writes" || fail "r2: rc=$RC agent=$(agent_calls) writes=$(writes)"

# r3: label on, but the child set changed (a third, closed child) => round 2.
seed OPEN '[{"name":"epic"},{"name":"epic-attention"}]' "[$(round_comment 1 findings "$FP")]"
jq '. + [{"number":103,"state":"closed","title":"Fix","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}]' \
  "$STATE/subissues.json" > "$STATE/s.tmp" && mv "$STATE/s.tmp" "$STATE/subissues.json"
printf '%s\n' "$REPLY_MET" > "$WORK/reply"
run_cli --close-on-met
# The close gate (#527): criteria met, but epic-attention is still on the epic,
# so the epic is not closed (exit 8, the reason named) and the comment says so.
[ "$RC" -eq 8 ] && [ "$(agent_calls)" = "1" ] && [ "$(any_close)" = "0" ] \
  && head -n 1 "$STATE/comment-100.md" | grep -qF 'round=2 result=criteria_met' \
  && pass "r3: changed child set => round 2; criteria met + epic-attention => not closed (exit 8)" \
  || fail "r3: rc=$RC agent=$(agent_calls) closes=$(any_close) head=$(head -n 1 "$STATE/comment-100.md" 2>/dev/null)"
grep -qF 'epic-attention is on the epic' "$WORK/stderr" \
  && pass "r3: the refusal names epic-attention" || fail "r3: stderr: $(cat "$WORK/stderr")"
grep -qF 'runner **ei sulje epiciä**' "$STATE/comment-100.md" \
  && pass "r3: the review comment does not promise a close" || fail "r3: body: $(cat "$STATE/comment-100.md")"

# r3b: the same round 2 with epic-attention removed by a human => closed.
seed OPEN '[{"name":"epic"}]' "[$(round_comment 1 findings "$FP")]"
jq '. + [{"number":103,"state":"closed","title":"Fix","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}]' \
  "$STATE/subissues.json" > "$STATE/s.tmp" && mv "$STATE/s.tmp" "$STATE/subissues.json"
printf '%s\n' "$REPLY_MET" > "$WORK/reply"
run_cli --close-on-met
[ "$RC" -eq 0 ] && [ "$(closes)" = "1" ] \
  && pass "r3b: round 2 criteria met, no epic-attention => closed" \
  || fail "r3b: rc=$RC closes=$(closes) err=$(cat "$WORK/stderr")"

# r3c: the re-read after the comment fails => not closed (fail-closed, exit 8).
# Reading the epic fails only once the review comment is on it.
seed; printf '%s\n' "$REPLY_MET" > "$WORK/reply"
: > "$STATE/fail/view-after-comment"
run_cli --close-on-met
rm -f "$STATE/fail/view-after-comment"
[ "$RC" -eq 8 ] && [ "$(any_close)" = "0" ] && grep -qF 'could not be re-read' "$WORK/stderr" \
  && pass "r3c: unreadable re-read => no close, exit 8" || fail "r3c: rc=$RC closes=$(any_close) err=$(cat "$WORK/stderr")"

# r4: changed child set but a child is open again => no agent, no writes.
seed OPEN '[{"name":"epic"},{"name":"epic-attention"}]' "[$(round_comment 1 findings "$FP")]"
jq '. + [{"number":103,"state":"open","title":"Fix","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}]' \
  "$STATE/subissues.json" > "$STATE/s.tmp" && mv "$STATE/s.tmp" "$STATE/subissues.json"
printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli
[ "$RC" -eq 0 ] && [ "$(agent_calls)" = "0" ] && [ "$(writes)" = "0" ] \
  && pass "r4: open child => re-review held, no agent, no writes" || fail "r4: rc=$RC agent=$(agent_calls) writes=$(writes)"

# r5: re-review launch failure => exit 5, nothing written, round 2 still due.
seed OPEN '[{"name":"epic"}]' "[$(round_comment 1 findings "$FP")]"
printf '%s\n' "$REPLY_MET" > "$WORK/reply"; echo 127 > "$WORK/rc"
run_cli --close-on-met
[ "$RC" -eq 5 ] && [ "$(writes)" = "0" ] && [ "$(any_close)" = "0" ] \
  && pass "r5: re-review launch failure => exit 5, no writes" || fail "r5: rc=$RC writes=$(writes)"
st="$(env RUN_ISSUES_ENV_FILE=/dev/null bash -c '. "$1/lib/epic.sh"; epic_review_round_state "$2" "$3"' _ "$ROOT" "$STATE/epic.json" "$FP")"
[ "$st" = "due 2" ] && pass "r5: launch failure spent no round (still 'due 2')" || fail "r5: state='$st'"

# r6: round 3 (default cap) findings + trigger => one cap note, exit 9, no agent.
seed OPEN '[{"name":"epic"}]' "[$(round_comment 1 findings "$FP"),$(round_comment 2 findings "$FP"),$(round_comment 3 findings "$FP")]"
printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli --dry-run
[ "$RC" -eq 9 ] && [ "$(writes)" = "0" ] && [ "$(agent_calls)" = "0" ] \
  && pass "r6: dry-run at the cap => exit 9, no writes, no agent" || fail "r6 dry: rc=$RC writes=$(writes)"
run_cli
[ "$RC" -eq 9 ] && [ "$(agent_calls)" = "0" ] && [ "$(comments)" = "1" ] && [ "$(label_adds)" = "1" ] && [ "$(any_close)" = "0" ] \
  && pass "r6: cap without --close-on-met => one note + epic-attention, no agent, no close" \
  || fail "r6: rc=$RC agent=$(agent_calls) comments=$(comments) labels=$(label_adds) closes=$(any_close)"
head -n 1 "$STATE/comment-100.md" | grep -qF '<!-- run-issues:epic-review-cap round=3 -->' \
  && grep -qF 'enimmäismäärä (3)' "$STATE/comment-100.md" \
  && pass "r6: cap note carries its marker and names the cap" || fail "r6: body: $(cat "$STATE/comment-100.md")"

# r6c (issue #546): the same cap WITH --close-on-met => the findings go to one
# follow-up issue without run labels, then the epic is closed (condition b);
# no cap note, no epic-attention, no agent.
seed OPEN '[{"name":"epic"}]' "[$(round_comment 1 findings "$FP"),$(round_comment 2 findings "$FP"),$(round_comment 3 findings "$FP")]"
run_cli --close-on-met
[ "$RC" -eq 9 ] && [ "$(agent_calls)" = "0" ] && [ "$(comments)" = "0" ] && [ "$(label_adds)" = "0" ] && [ "$(closes)" = "1" ] \
  && pass "r6c: cap + --close-on-met => follow-up + close, no note, no agent" \
  || fail "r6c: rc=$RC agent=$(agent_calls) comments=$(comments) labels=$(label_adds) closes=$(closes)"
[ "$(jq -c '.labels' "$STATE/created.json" 2>/dev/null)" = '["epic-followup"]' ] \
  && pass "r6c: the follow-up carries epic-followup only (no run label)" || fail "r6c: created: $(cat "$STATE/created.json" 2>/dev/null)"
grep -qF '(ehto b)' "$STATE/close-comment.txt" && grep -qF '#555' "$STATE/close-comment.txt" \
  && pass "r6c: the close comment names condition b and the follow-up" || fail "r6c: close: $(cat "$STATE/close-comment.txt" 2>/dev/null)"
[ "$(grep -nE '^api .*--method POST .*/issues --input|^issue close' "$STATE/gh.log" | head -1 | grep -c 'POST')" = 1 ] \
  && pass "r6c: the follow-up is written before the close" || fail "r6c: order: $(grep -E 'issues --input|issue close' "$STATE/gh.log")"
seed OPEN '[{"name":"epic"},{"name":"epic-keep-open"}]' "[$(round_comment 1 findings "$FP"),$(round_comment 2 findings "$FP"),$(round_comment 3 findings "$FP")]"
run_cli --close-on-met
[ "$RC" -eq 9 ] && [ "$(any_close)" = "0" ] && [ "$(comments)" = "1" ] \
  && pass "r6c: epic-keep-open => the cap note as before, no close" || fail "r6c keep-open: rc=$RC closes=$(any_close) comments=$(comments)"

# r6b: with the epic event log on, the cap note leaves its own line (round 3/3).
export RUN_ISSUES_LOG_DIR="$WORK/logs-cap"
CAPLOG="$RUN_ISSUES_LOG_DIR/epic-events/silon-oy__demo__100.jsonl"
seed OPEN '[{"name":"epic"}]' "[$(round_comment 1 findings "$FP"),$(round_comment 2 findings "$FP"),$(round_comment 3 findings "$FP")]"
RUN_ISSUES_EPIC_LOG=1 run_cli
[ "$RC" -eq 9 ] && [ "$(jq -r 'select(.laji == "katselmus_tulos") | "\(.luokka) \(.tiedot.tulos) \(.tiedot.kierros)/\(.tiedot.kierroksia_enintaan)"' "$CAPLOG" 2>/dev/null)" = "huomio round_cap 3/3" ] \
  && pass "r6b: cap note => katselmus_tulos round_cap, round 3/3" || fail "r6b: rc=$RC log: $(cat "$CAPLOG" 2>/dev/null)"
unset RUN_ISSUES_LOG_DIR

# r7: rerun after the cap note => silent (idempotent).
cap_json="$(jq -cn --rawfile b "$STATE/comment-100.md" '{body:$b, author:{login:"bot"}}')"
seed OPEN '[{"name":"epic"}]' "[$(round_comment 1 findings "$FP"),$(round_comment 2 findings "$FP"),$(round_comment 3 findings "$FP"),$cap_json]"
run_cli
[ "$RC" -eq 0 ] && [ "$(writes)" = "0" ] && [ "$(agent_calls)" = "0" ] \
  && pass "r7: cap already noted => exit 0, no writes, no agent" || fail "r7: rc=$RC writes=$(writes) agent=$(agent_calls)"

# r8: a raised cap (RUN_ISSUES_EPIC_REVIEW_ROUNDS=5) => round 4 runs instead.
seed OPEN '[{"name":"epic"}]' "[$(round_comment 1 findings "$FP"),$(round_comment 2 findings "$FP"),$(round_comment 3 findings "$FP")]"
printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
OUT=$(env RUN_ISSUES_CLAUDE_CMD="$STUB" RUN_ISSUES_CLAUDE_PROFILES= RUN_ISSUES_ENV_FILE=/dev/null RUN_ISSUES_EPIC_REVIEW_ROUNDS=5 \
  bash "$CLI" 100 --repo "$REPO" 2>"$WORK/stderr"); RC=$?
[ "$RC" -eq 6 ] && head -n 1 "$STATE/comment-100.md" | grep -qF 'round=4 ' && grep -qF '(kierros 4/5)' "$STATE/comment-100.md" \
  && pass "r8: raised cap => round 4/5 reviewed" || fail "r8: rc=$RC head=$(head -n 1 "$STATE/comment-100.md" 2>/dev/null)"

# r9: legacy un-numbered findings marker = round 1: label on => silent;
# label removed => round 2.
seed OPEN '[{"name":"epic"},{"name":"epic-attention"}]' "[$LEGACY_FINDINGS]"
printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli
[ "$RC" -eq 0 ] && [ "$(agent_calls)" = "0" ] && pass "r9: legacy findings marker + label => silent" || fail "r9: rc=$RC agent=$(agent_calls)"
seed OPEN '[{"name":"epic"}]' "[$LEGACY_FINDINGS]"
printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli
[ "$RC" -eq 6 ] && head -n 1 "$STATE/comment-100.md" | grep -qF 'round=2 result=findings' \
  && pass "r9: legacy marker counts as round 1 => label removal runs round 2" || fail "r9: rc=$RC head=$(head -n 1 "$STATE/comment-100.md" 2>/dev/null)"

# r10 (#540): round 1 met the criteria for set A (#101, #102); a child was added
# and closed since => the hand-run review runs round 2 (not "nothing to do"),
# and its marker carries the new set's fingerprint; with --close-on-met a met
# round 2 closes the epic.
seed OPEN '[{"name":"epic"},{"name":"epic-complete"}]' "[$MET_FP0]"
jq '. + [{"number":103,"state":"closed","title":"Added","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}]' \
  "$STATE/subissues.json" > "$STATE/s.tmp" && mv "$STATE/s.tmp" "$STATE/subissues.json"
FPB="$(printf 'silon-oy/demo#101\nsilon-oy/demo#102\nsilon-oy/demo#103\n' \
  | env RUN_ISSUES_ENV_FILE=/dev/null bash -c '. "$1/lib/epic.sh"; epic_review_fp_from_refs' _ "$ROOT")"
printf '%s\n' "$REPLY_MET" > "$WORK/reply"
run_cli --close-on-met
{ [ "$RC" -eq 0 ] && [ "$(agent_calls)" = "1" ] && [ "$(closes)" = "1" ] \
  && ! printf '%s\n' "$OUT" | grep -qF 'nothing to do' \
  && head -n 1 "$STATE/comment-100.md" | grep -qF "round=2 result=criteria_met children=$FPB" \
  && [ "$FPB" != "$FP0" ]; } \
  && pass "r10 #540: met for set A, child added => round 2 for the new set, closed" \
  || fail "r10 #540: rc=$RC agent=$(agent_calls) closes=$(closes) head=$(head -n 1 "$STATE/comment-100.md" 2>/dev/null) out=$OUT"

# r11 (#540): the same at the round cap (ROUNDS=1) => the cap note names the
# changed child set, and the epic log carries round_cap as huomio.
export RUN_ISSUES_LOG_DIR="$WORK/logs-cap540"
CAPLOG="$RUN_ISSUES_LOG_DIR/epic-events/silon-oy__demo__100.jsonl"
seed OPEN '[{"name":"epic"},{"name":"epic-complete"}]' "[$MET_FP0]"
jq '. + [{"number":103,"state":"closed","title":"Added","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}]' \
  "$STATE/subissues.json" > "$STATE/s.tmp" && mv "$STATE/s.tmp" "$STATE/subissues.json"
OUT=$(env RUN_ISSUES_CLAUDE_CMD="$STUB" RUN_ISSUES_CLAUDE_PROFILES= RUN_ISSUES_ENV_FILE=/dev/null \
  RUN_ISSUES_EPIC_REVIEW_ROUNDS=1 RUN_ISSUES_EPIC_LOG=1 \
  bash "$CLI" 100 --repo "$REPO" --close-on-met 2>"$WORK/stderr"); RC=$?
{ [ "$RC" -eq 9 ] && [ "$(agent_calls)" = "0" ] && [ "$(any_close)" = "0" ] \
  && grep -qF 'Alaissuejoukko muuttui' "$STATE/comment-100.md" \
  && [ "$(jq -r 'select(.laji == "katselmus_tulos") | "\(.luokka) \(.tiedot.tulos)"' "$CAPLOG" 2>/dev/null)" = "huomio round_cap" ]; } \
  && pass "r11 #540: met, set changed, cap full => cap note names the set change, huomio logged" \
  || fail "r11 #540: rc=$RC agent=$(agent_calls) closes=$(any_close) body=$(cat "$STATE/comment-100.md" 2>/dev/null) log=$(cat "$CAPLOG" 2>/dev/null)"
unset RUN_ISSUES_LOG_DIR

# --- usage ----------------------------------------------------------------------
bash "$CLI" >/dev/null 2>&1; [ "$?" -eq 1 ] && pass "usage: no epic => exit 1" || fail "usage: no epic"
bash "$CLI" 100 --bogus >/dev/null 2>&1; [ "$?" -eq 1 ] && pass "usage: unknown flag => exit 1" || fail "usage: flag"

# --- (j) source-level: no direct close / merge / git writes ---------------------
# The only close goes through close_issue_completed (lib/issue.sh), behind
# --close-on-met (k).
if grep -nE 'issue close|pr merge|git (push|commit)' "$CLI" | grep -v '^[0-9]*:#' | grep -q .; then
  fail "j: epic-review.sh contains a close/merge/git write"
else
  pass "j: no close/merge/git write in epic-review.sh"
fi

# --- (l) epic event log (issue #504) ------------------------------------------
# With RUN_ISSUES_EPIC_LOG=1 the result lands in the epic's log through the
# shared writer; off, or on --dry-run, nothing is written.
export RUN_ISSUES_LOG_DIR="$WORK/logs"
ELOG="$RUN_ISSUES_LOG_DIR/epic-events/silon-oy__demo__100.jsonl"
seed; printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
run_cli
[ ! -e "$ELOG" ] && pass "l1: log off => no epic log" || fail "l1: log written while off"
seed; printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
RUN_ISSUES_EPIC_LOG=1 run_cli --dry-run
[ ! -e "$ELOG" ] && pass "l2: --dry-run => no epic log" || fail "l2: dry-run wrote the log"
seed; printf '%s\n' "$REPLY_FINDINGS" > "$WORK/reply"
RUN_ISSUES_EPIC_LOG=1 run_cli
[ "$(jq -r 'select(.laji == "katselmus_tulos") | "\(.luokka) \(.tiedot.tulos) \(.seq) \(.tiedot.kierros)/\(.tiedot.kierroksia_enintaan)"' "$ELOG" 2>/dev/null)" = "huomio findings 1 1/3" ] \
  && pass "l3: findings => katselmus_tulos huomio, round 1/3" || fail "l3: log: $(cat "$ELOG" 2>/dev/null)"
seed; printf '%s\n' "$REPLY_MET" > "$WORK/reply"
RUN_ISSUES_EPIC_LOG=1 run_cli
[ "$(tail -n 1 "$ELOG" 2>/dev/null | jq -r '"\(.luokka) \(.tiedot.tulos) \(.seq)"')" = "eteneminen criteria_met 2" ] \
  && pass "l4: criteria met => eteneminen, seq continues" || fail "l4: log: $(cat "$ELOG" 2>/dev/null)"
seed; printf '%s\n' "$REPLY_MET" > "$WORK/reply"; echo 127 > "$WORK/rc"
RUN_ISSUES_EPIC_LOG=1 run_cli
[ "$(tail -n 1 "$ELOG" 2>/dev/null | jq -r '.tiedot.tulos')" = "no_verdict" ] \
  && pass "l5: launch failure => no_verdict" || fail "l5: log: $(cat "$ELOG" 2>/dev/null)"

echo "----------------------------------------"
if [ "$FAIL" -eq 0 ]; then echo "epic-review-cli: all passed"; else echo "epic-review-cli: FAILURES"; fi
exit "$FAIL"
