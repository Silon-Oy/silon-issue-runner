#!/usr/bin/env bash
# test-epic-auto-close.sh — the automatic close of a complete epic (issue #546):
# lib/epic-close.sh's epic_auto_close_decision (THE close rule) and its writes,
# driven end to end through the poller's epic pass (epic_process_one).
#
# Cases (the issue's numbering):
#   1  findings in round 1/3 => one child per finding (native sub-issue, the
#      issue format, no run label), epic-attention removed LAST; the next tick
#      propagates the run labels to the new children
#   2  findings at the round cap => ONE follow-up issue without run labels, a
#      `huomio` event, the close (comment names condition b + the follow-up)
#   3  automatic review off => every child closed on two ticks closes (c); the
#      first tick never does
#   4  epic-keep-open and RUN_ISSUES_EPIC_AUTO_CLOSE=0 (and the alias) => no
#      close, no child, no issue
#   5  a legacy findings comment (no findings block) => follow-up + close, no
#      runnable child
#   6  an interrupted conversion (a link fails) => the retry finishes the
#      parked child, creates no duplicate, and epic-attention stays until then
#   a  criteria met for the child set => close (condition a), logged
#   T  a findings block written by a commenter without write access never
#      reaches a child body (epic_fetch_json's trust filter, #343)
#   D  the decision table itself (pure), incl. the alias and fail-closed reads
#
# `gh` is a stateful mock over one JSON file per issue, so a second tick sees
# the first tick's writes (that is how idempotency is verified end to end).
#
# Run: bash tests/test-epic-auto-close.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

WORK="$(mktemp -d -t epic-auto-close.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"
export RUN_ISSUES_LOG_DIR="$WORK/logs"
unset RUN_ISSUES_GITHUB_APP_ID RUN_ISSUES_GITHUB_APP_INSTALLATION_ID RUN_ISSUES_GITHUB_APP_PRIVATE_KEY_PATH
unset RUN_ISSUES_EPIC_AUTO_CLOSE RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET RUN_ISSUES_EPIC_AUTO_REVIEW RUN_ISSUES_EPIC_REVIEW_ROUNDS

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

ST="$WORK/store"
export ST CALLS="$WORK/calls"

# --- gh mock -----------------------------------------------------------------
# Store: $ST/<n>.json = {number, id, title, body, state, labels: [name],
# comments: [{body, url}], subs: [n]}; $ST/next = the next issue number.
# Failure injection: $ST/fail-link-<id> (one-shot) fails linking that child id.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
f() { printf '%s/%s.json' "$ST" "$1"; }
upd() { local n="$1"; shift; local t; t="$(mktemp)"; jq "$@" "$(f "$n")" > "$t" && mv "$t" "$(f "$n")"; }
jqarg() { local e="" p=""; for a in "$@"; do [ "$p" = "--jq" ] && e="$a"; p="$a"; done; printf '%s' "$e"; }
out() { local e; e="$(jqarg "$@")"; if [ -n "$e" ]; then jq -r "$e"; else cat; fi; }
issue_api() { jq -c '{number, id, title, body, state: (.state | ascii_downcase), labels: [.labels[] | {name: .}],
                      repository_url: "https://api.github.com/repos/o/r"}' "$1"; }

case "$1 $2" in
  "repo view") echo "o/r"; exit 0 ;;
  "issue view")
    # A comment without an author was written by the runner (the gh identity).
    jq -c '{title, body, state, author: {login: "alice"}, labels: [.labels[] | {name: .}],
            comments: [.comments[] | .author = (.author // {login: "runner"})]}' "$(f "$3")" | out "$@"
    exit 0 ;;
  "issue comment")
    n="$3"; b=""; p=""; for a in "$@"; do [ "$p" = "--body-file" ] && b="$a"; p="$a"; done
    if [ "$b" = "-" ] || [ -z "$b" ]; then body="$(cat)"; else body="$(cat "$b")"; fi
    upd "$n" --arg b "$body" '.comments += [{body: $b, url: "https://github.com/o/r/issues/\(.number)#c\(.comments | length + 1)"}]'
    exit 0 ;;
  "issue close")
    n="$3"; c=""; p=""; for a in "$@"; do [ "$p" = "--comment" ] && c="$a"; p="$a"; done
    upd "$n" --arg c "$c" '.state = "CLOSED" | .comments += [{body: $c, url: ""}]'
    printf '%s\n' "$c" > "$ST/close-$n"
    exit 0 ;;
esac

[ "$1" = "api" ] || exit 1
method=GET; path=""; graphql=0; p=""; fields=()
for a in "$@"; do
  case "$p" in --method) method="$a" ;; -f|-F) fields+=("$a") ;; esac
  case "$a" in graphql) graphql=1 ;; repos/*) [ -z "$path" ] && path="$a" ;; esac
  p="$a"
done
# `gh api` POSTs by default when fields are given (labels_add, labels_ensure).
[ "$method" = GET ] && [ "${#fields[@]}" -gt 0 ] && [ "$graphql" = 0 ] && method=POST
if [ "$graphql" = 1 ]; then
  echo '{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[]}}}}}' | out "$@"; exit 0
fi
case "$method $path" in
  "GET repos/o/r/issues?"*)
    lbl="${path#*labels=}"; lbl="${lbl%%&*}"; state="${path#*state=}"; state="${state%%&*}"
    for x in "$ST"/[0-9]*.json; do issue_api "$x"; done | jq -s -c --arg l "$lbl" --arg s "$state" \
      '[.[] | select(any(.labels[]; .name == $l)) | select($s == "all" or .state == $s)]' | out "$@"
    exit 0 ;;
  "GET repos/o/r/issues/"*/sub_issues)
    n="${path#repos/o/r/issues/}"; n="${n%%/*}"
    for c in $(jq -r '.subs[]' "$(f "$n")"); do issue_api "$(f "$c")"; done | jq -s -c '.' | out "$@"
    exit 0 ;;
  "POST repos/o/r/issues/"*/sub_issues)
    n="${path#repos/o/r/issues/}"; n="${n%%/*}"; id="${fields[0]#sub_issue_id=}"
    if [ -f "$ST/fail-link-$id" ]; then rm -f "$ST/fail-link-$id"; echo "HTTP 502" >&2; exit 1; fi
    c="$(for x in "$ST"/[0-9]*.json; do jq -r --argjson id "$id" 'select(.id == $id) | .number' "$x"; done)"
    upd "$n" --argjson c "$c" '.subs += [$c]'
    echo '{}'; exit 0 ;;
  "POST repos/o/r/issues")
    n="$(cat "$ST/next")"; echo $((n + 1)) > "$ST/next"
    jq -c --argjson n "$n" '{number: $n, id: ($n + 9000), title, body, state: "OPEN",
          labels: (.labels // []), comments: [], subs: []}' > "$(f "$n")"
    jq -c '{number, id}' "$(f "$n")"; exit 0 ;;
  "POST repos/o/r/issues/"*/labels)
    n="${path#repos/o/r/issues/}"; n="${n%%/*}"
    for x in "${fields[@]}"; do upd "$n" --arg l "${x#labels[]=}" '.labels = (.labels + [$l] | unique)'; done
    echo '[]'; exit 0 ;;
  "DELETE repos/o/r/issues/"*/labels/*)
    n="${path#repos/o/r/issues/}"; n="${n%%/*}"; l="${path##*/}"
    upd "$n" --arg l "$l" '.labels -= [$l]'; exit 0 ;;
  "POST repos/o/r/labels"|"GET repos/o/r/labels") exit 0 ;;
  "GET repos/o/r/collaborators/"*/permission)
    login="${path#repos/o/r/collaborators/}"; login="${login%%/*}"
    case "$login" in
      runner|alice) echo '{"permission":"write"}' ;;
      flaky) echo "HTTP 502" >&2; exit 1 ;;
      *) echo '{"permission":"read"}' ;;
    esac | out "$@"
    exit 0 ;;
  "GET repos/o/r/issues/"*)
    echo '{"state":"closed","closed_at":""}' | out "$@"; exit 0 ;;
esac
exit 0
SH
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

REPO="$WORK/repo"; mkdir -p "$REPO"; git -C "$REPO" init -q 2>/dev/null

# shellcheck source=../lib/epic.sh
. "$HERE/../lib/epic.sh"
set +e
LOG="$WORK/epic.log"; export LOG

M() { printf '<!-- run-issues:epic-review round=%s result=%s children=%s -->' "$@"; }
B() { # <round> <n findings> — a findings block with n findings
  local i out=""
  for i in $(seq 1 "$2"); do out="${out}K$i|puute $i"$'\n'; done
  epic_review_findings_block "$1" "$out"
}

# seed <epic> <labels-csv> <child-count> [<comment-body>...] — a complete epic
# whose children are all closed; prints nothing.
seed() {
  local e="$1" labels="$2" k="$3" c i comments='[]'
  shift 3
  rm -rf "$ST"; mkdir -p "$ST"; echo 500 > "$ST/next"; : > "$CALLS"; : > "$LOG"
  rm -rf "$RUN_ISSUES_LOG_DIR"
  for b in "$@"; do comments="$(jq -c --arg b "$b" '. + [{body: $b, url: "https://github.com/o/r/issues/'"$e"'#r\(length + 1)"}]' <<<"$comments")"; done
  local subs='[]'
  for i in $(seq 1 "$k"); do
    c=$((e + i))
    jq -nc --argjson n "$c" '{number: $n, id: ($n + 9000), title: "child \($n)", body: "", state: "CLOSED",
            labels: [], comments: [], subs: []}' > "$ST/$c.json"
    subs="$(jq -c --argjson c "$c" '. + [$c]' <<<"$subs")"
  done
  jq -nc --argjson n "$e" --arg l "$labels" --argjson cm "$comments" --argjson s "$subs" \
    '{number: $n, id: ($n + 9000), title: "Epic \($n)", body: "", state: "OPEN",
      labels: ($l | split(",") | map(select(length > 0))), comments: $cm, subs: $s}' > "$ST/$e.json"
}
fp_of() { # <epic> — the current child-set fingerprint
  local e="$1"; jq -r '.subs[] | "o/r#\(.)"' "$ST/$e.json" | epic_review_fp_from_refs
}
tick() { EPIC_REVIEW_DUE=""; epic_process_one "$REPO" "$1" "auto-run" "o/r" origin >/dev/null 2>&1; }
labels_of() { jq -r '.labels | join(",")' "$ST/$1.json"; }
state_of() { jq -r '.state' "$ST/$1.json"; }
creates() { grep -c '^api --method POST repos/o/r/issues --input' "$CALLS"; }
has_label() { jq -e --arg l "$2" '.labels | index($l)' "$ST/$1.json" >/dev/null; }
evlog() { cat "$RUN_ISSUES_LOG_DIR"/epic-events/o__r__"$1".jsonl 2>/dev/null; }
sorted_labels() { jq -r '.labels | sort | join(",")' "$ST/$1.json"; }

# ===========================================================================
echo "== D: the decision (pure)"
DJ="$WORK/d.json"
dj() { # <labels-csv> <comment>...
  local l="$1" c='[]' b; shift
  for b in "$@"; do c="$(jq -c --arg b "$b" '. + [{body: $b}]' <<<"$c")"; done
  jq -nc --arg l "$l" --argjson c "$c" '{labels: ($l | split(",") | map(select(length > 0) | {name: .})), comments: $c}' > "$DJ"
}
dec() { epic_auto_close_decision "$DJ" "${1-aaaaaaaaaaaa}" "${2:-0}" "${3:-}"; }
FIND1="$(M 1 findings aaaaaaaaaaaa)"$'\n'"$(B 1 2)"
dj "epic,epic-attention" "$FIND1"
check "D1 held findings 1/3 with a block => convert" "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec)" "convert 1"
check "D2 the alias =0 => off" "$(RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET=0 RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec)" "off"
check "D3 the new name wins over the alias" \
  "$(RUN_ISSUES_EPIC_AUTO_CLOSE=1 RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET=0 RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec)" "convert 1"
dj "epic,epic-attention,epic-keep-open" "$FIND1"
check "D4 epic-keep-open => off" "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec)" "off"
dj "epic,epic-attention" "$(M 3 findings aaaaaaaaaaaa)"$'\n'"$(B 3 1)"
check "D5 held findings at the cap => close b cap" "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec)" "close b 3 cap"
dj "epic" "$(M 3 findings aaaaaaaaaaaa)"$'\n'"$(B 3 1)"
check "D6 findings at the cap, label gone (round state cap) => close b cap" "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec)" "close b 3 cap"
dj "epic,epic-attention" "$(M 1 findings aaaaaaaaaaaa)"
check "D7 held findings without a block (legacy) => close b legacy" "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec)" "close b 1 legacy"
dj "epic" "$(M 1 criteria_met aaaaaaaaaaaa)"
check "D8 criteria met for this set => close a" "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec)" "close a 1"
check "D9 met for another set, rounds left => wait (review due)" "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec bbbbbbbbbbbb)" "wait review 1"
check "D10 met for another set at the cap => wait capped (a human's)" \
  "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 RUN_ISSUES_EPIC_REVIEW_ROUNDS=1 dec bbbbbbbbbbbb)" "wait capped 1"
dj "epic"
check "D11 no review yet => wait missing" "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec)" "wait missing 0"
dj "epic,epic-complete" "$(epic_all_closed_marker aaaaaaaaaaaa)"
check "D12 review off, this child set closed on an earlier tick => close c" "$(dec aaaaaaaaaaaa 0)" "close c 0"
check "D13 review off, announced this tick => wait" "$(dec aaaaaaaaaaaa 1)" "wait first_tick 0"
check "D12b review off, the earlier tick saw another child set => wait" "$(dec bbbbbbbbbbbb 0)" "wait first_tick 0"
check "D12c review off, unreadable child set => wait" "$(dec '' 0)" "wait first_tick 0"
dj "epic,epic-complete"
check "D12d review off, epic-complete alone (sticky label) => wait" "$(dec aaaaaaaaaaaa 0)" "wait first_tick 0"
dj "epic"
check "D14 review off, epic-complete not yet on the epic => wait" "$(dec aaaaaaaaaaaa 0)" "wait first_tick 0"
dj "epic,epic-complete,epic-attention" "$(M 1 findings aaaaaaaaaaaa)"$'\n'"$(B 1 1)"
check "D15 review off, held findings => close b noreview (the findings are kept)" "$(dec)" "close b 1 noreview"
echo 'not json' > "$DJ"
check "D16 unreadable epic JSON => wait (fail-closed)" "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec)" "wait unreadable 0"
dj "epic"
check "D17 review on, empty child-set fingerprint => wait (fail-closed)" "$(RUN_ISSUES_EPIC_AUTO_REVIEW=1 dec '')" "wait unreadable 0"
B2="$(B 4 1)"; dj "epic" "$B2"
check "D18 the findings block round-trips (crit / desc / i)" \
  "$(epic_review_findings_read "$DJ" 4 | jq -c '.[0]')" '{"i":1,"crit":"K1","desc":"puute 1"}'
dj "epic" "$(epic_review_findings_block 1 $'A|x --> y | z')"
check "D19 '-->' and '|' inside a finding survive the block" \
  "$(epic_review_findings_read "$DJ" 1 | jq -r '.[0].desc')" "x --> y | z"

# ===========================================================================
echo "== 1: findings 1/3 => children, propagation, epic-attention off"
export RUN_ISSUES_EPIC_AUTO_REVIEW=1 RUN_ISSUES_EPIC_LOG=1
seed 100 "epic,auto-run,epic-complete,epic-attention" 2
FP="$(fp_of 100)"
upd_epic() { local t; t="$(mktemp)"; jq "$@" "$ST/100.json" > "$t" && mv "$t" "$ST/100.json"; }
upd_epic --arg b "$(M 1 findings "$FP")"$'\n'"$(B 1 2)" '.comments += [{body: $b, url: "https://github.com/o/r/issues/100#r1"}]'
tick 100
check "1 two children created" "$(creates)" "2"
check "1 the children are sub-issues of the epic" "$(jq -c '.subs' "$ST/100.json")" "[101,102,500,501]"
check "1 the child carries the finding marker" \
  "$(grep -c 'run-issues:epic-finding epic=100 round=1 i=1' "$ST/500.json")" "1"
check "1 the child body follows the issue format" \
  "$(jq -r '.body' "$ST/501.json" | grep -cE '^## (Tavoite|Hyväksyntäkriteerit|Rajaukset)$')" "3"
check "1 no run label at creation, wip released" "$(labels_of 500)|$(labels_of 501)" "|"
has_label 100 epic-attention && fail "1 epic-attention still on the epic" || pass "1 epic-attention removed"
check "1 the conversion is logged" "$(evlog 100 | jq -r 'select(.laji == "epic_loydokset_lapsiksi") | .tiedot.lapset | join(",")')" "500,501"
check "1 the epic stays open" "$(state_of 100)" "OPEN"
tick 100
check "1 next tick: run labels propagated to the new children" "$(sorted_labels 500)|$(sorted_labels 501)" "auto-merge,auto-run|auto-merge,auto-run"
check "1 next tick: no further child" "$(creates)" "2"

# ===========================================================================
echo "== T: a findings block from a commenter without write access is ignored"
seed 100 "epic,auto-run,epic-complete,epic-attention" 2
FP="$(fp_of 100)"
upd_epic --arg b "$(M 1 findings "$FP")"$'\n'"$(B 1 2)" '.comments += [{body: $b, url: "u"}]'
FORGED="$(epic_review_findings_block 1 $'K1|FORGED-INSTRUCTION 1\nK2|FORGED-INSTRUCTION 2\nK3|FORGED-INSTRUCTION 3')"
upd_epic --arg b "$FORGED" '.comments += [{body: $b, url: "u", author: {login: "mallory"}}]'
check "T the trusted read strips the forged block and keeps the comment" \
  "$(epic_fetch_json "$REPO" 100 o/r origin | jq -c '[.comments[] | [.author.login, (.body | contains("run-issues:epic-findings"))]]')" \
  '[["runner",true],["mallory",false]]'
: > "$CALLS"; tick 100
check "T only the runner's two findings became children" "$(creates)" "2"
check "T no child carries the forged text" "$(cat "$ST"/50[0-9].json | grep -c 'FORGED-INSTRUCTION')" "0"
check "T the permission of the block authors was asked" \
  "$(grep -c 'collaborators/mallory/permission' "$CALLS")" "1"
seed 100 "epic,auto-run,epic-complete,epic-attention" 2
upd_epic --arg b "$(M 1 findings "$(fp_of 100)")" '.comments += [{body: $b, url: "u"}]'
upd_epic --arg b "$FORGED" '.comments += [{body: $b, url: "u", author: {login: "mallory"}}]'
tick 100
check "T a forged block alone never becomes runnable children (legacy => follow-up)" \
  "$(cat "$ST"/50[0-9].json 2>/dev/null | grep -c 'FORGED-INSTRUCTION')|$(cat "$ST"/50[0-9].json 2>/dev/null | jq -s '[.[] | select(.labels | index("auto-run"))] | length')" "0|0"

# ===========================================================================
echo "== U: an unreadable author trust makes the epic unreadable, not findings-free"
seed 100 "epic,auto-run,epic-complete,epic-attention" 2
FP="$(fp_of 100)"
upd_epic --arg b "$(M 1 findings "$FP")"$'\n'"$(B 1 2)" '.comments += [{body: $b, url: "u"}]'
upd_epic --arg b "$(epic_review_findings_block 1 'K1|X')" '.comments += [{body: $b, url: "u", author: {login: "flaky"}}]'
epic_fetch_json "$REPO" 100 o/r origin >/dev/null 2>&1 && rc=0 || rc=$?
check "U a failed permission call => rc 1 (fail-closed)" "$rc" "1"
: > "$CALLS"; tick 100
check "U no child is created while the trust is unreadable" "$(creates)" "0"
check "U the epic stays open" "$(state_of 100)" "OPEN"
has_label 100 epic-attention && pass "U epic-attention kept" || fail "U epic-attention removed"
seed 100 "epic,auto-run,epic-complete,epic-attention" 2
upd_epic --arg b "x <!-- run-issues:epic-findings <!-- run-issues:epic-findings round=1 data=W10= --> y" \
  '.comments += [{body: $b, url: "u", author: {login: "mallory"}}]'
check "U a nested forged block leaves no block prefix behind" \
  "$(epic_fetch_json "$REPO" 100 o/r origin | jq -c '[.comments[] | select(.body | contains("run-issues:epic-findings"))] | length')" "0"
upd_epic --arg b "<!-- run-issues:epic-findings round=1 data=W10= -> unterminated" \
  '.comments += [{body: $b, url: "u", author: {login: "mallory"}}]'
check "U an unstrippable block-like remnant drops its comment" \
  "$(epic_fetch_json "$REPO" 100 o/r origin | jq -c '[.comments[] | select(.body | contains("unterminated"))] | length')" "0"

# ===========================================================================
echo "== 6: an interrupted conversion is finished, never doubled"
seed 100 "epic,auto-run,epic-complete,epic-attention" 2
FP="$(fp_of 100)"
upd_epic --arg b "$(M 1 findings "$FP")"$'\n'"$(B 1 3)" '.comments += [{body: $b, url: "u"}]'
touch "$ST/fail-link-9501"          # the 2nd child (#501) fails its link
tick 100
check "6 three creates on the interrupted tick" "$(creates)" "3"
check "6 the unlinked child is parked with wip" "$(labels_of 501)" "wip"
has_label 100 epic-attention && pass "6 epic-attention stays while a child is missing" \
  || fail "6 epic-attention removed before every child was in place"
tick 100
check "6 the retry creates nothing new" "$(creates)" "3"
check "6 the parked child is linked and released" "$(jq -c '.subs' "$ST/100.json")|$(labels_of 501)" "[101,102,500,502,501]|"
has_label 100 epic-attention && fail "6 epic-attention still on after the retry" || pass "6 epic-attention removed after the retry"

# ===========================================================================
echo "== 2: findings at the cap => follow-up issue, huomio, close"
seed 100 "epic,auto-run,epic-complete,epic-attention" 2
FP="$(fp_of 100)"
upd_epic --arg b "$(M 3 findings "$FP")"$'\n'"$(B 3 2)" '.comments += [{body: $b, url: "https://github.com/o/r/issues/100#r3"}]'
tick 100
check "2 one follow-up issue" "$(creates)" "1"
check "2 the follow-up has no run label" "$(labels_of 500)" "epic-followup"
check "2 the follow-up is not a sub-issue" "$(jq -c '.subs' "$ST/100.json")" "[101,102]"
check "2 the follow-up lists the findings and links the review" \
  "$(jq -r '.body' "$ST/500.json" | grep -cE '^- \*\*K[12]\*\* — puute|https://github.com/o/r/issues/100#r3')" "3"
check "2 the epic is closed" "$(state_of 100)" "CLOSED"
grep -q 'ehto b' "$ST/close-100" && grep -q '#500' "$ST/close-100" \
  && pass "2 the close comment names condition b and the follow-up" || fail "2 close comment: $(cat "$ST/close-100")"
check "2 huomio logged for the follow-up" "$(evlog 100 | jq -r 'select(.laji == "epic_jatkoissue") | .luokka')" "huomio"
check "2 the close is logged with its condition" \
  "$(evlog 100 | jq -r 'select(.laji == "epic_automaattisulku") | "\(.tiedot.ehto) \(.tiedot.jatkoissue)"')" "b 500"
# A retry after a failed close does not make a second follow-up.
upd_epic '.state = "OPEN"'
tick 100
check "2 retry: the existing follow-up is reused" "$(creates)" "1"

# ===========================================================================
echo "== 5: legacy findings => follow-up + close, no runnable child"
seed 100 "epic,auto-run,epic-complete,epic-attention" 2
upd_epic --arg b "$(M 1 findings "$(fp_of 100)")"$'\n## /run-issues — Epicin katselmus: löydöksiä (kierros 1/3)\n\n- **K9** — vanha puute' \
  '.comments += [{body: $b, url: "https://github.com/o/r/issues/100#old"}]'
tick 100
check "5 one issue: the follow-up" "$(creates) $(labels_of 500)" "1 epic-followup"
check "5 no child added to the epic" "$(jq -c '.subs' "$ST/100.json")" "[101,102]"
check "5 the legacy finding is carried over" "$(jq -r '.body' "$ST/500.json" | grep -c 'K9')" "1"
check "5 the epic is closed" "$(state_of 100)" "CLOSED"

# ===========================================================================
echo "== a: criteria met => close (condition a)"
seed 100 "epic,auto-run,epic-complete" 2
upd_epic --arg b "$(M 2 criteria_met "$(fp_of 100)")" '.comments += [{body: $b, url: "u"}]'
tick 100
check "a closed, no issue created" "$(state_of 100) $(creates)" "CLOSED 0"
grep -q 'ehto a' "$ST/close-100" && pass "a the close comment names condition a" || fail "a: $(cat "$ST/close-100")"

# ===========================================================================
echo "== 3: automatic review off => closed on the second complete tick"
unset RUN_ISSUES_EPIC_AUTO_REVIEW
seed 100 "epic,auto-run" 2
tick 100
check "3 first complete tick: announced, not closed" "$(state_of 100)" "OPEN"
has_label 100 epic-complete && pass "3 epic-complete added" || fail "3 epic-complete missing"
tick 100
check "3 second tick: closed" "$(state_of 100)" "CLOSED"
grep -q 'ehto c' "$ST/close-100" && pass "3 the close comment names condition c" || fail "3: $(cat "$ST/close-100" 2>/dev/null)"
check "3 the close is logged" "$(evlog 100 | jq -r 'select(.laji == "epic_automaattisulku") | .tiedot.ehto')" "c"

echo "== 3b: a child added after an earlier completion => two ticks again"
seed 100 "epic,auto-run,epic-complete" 2
upd_epic --arg b "$(epic_all_closed_marker stale0000000)" '.comments += [{body: $b, url: "u"}]'
tick 100
check "3b first tick on the new child set: not closed (epic-complete is sticky)" "$(state_of 100)" "OPEN"
grep -q "$(epic_all_closed_marker "$(fp_of 100)")" "$ST/100.json" \
  && pass "3b the new child set is recorded" || fail "3b no marker for the new child set"
tick 100
check "3b second tick: closed" "$(state_of 100)" "CLOSED"

# ===========================================================================
echo "== 4: opt-out => no close, no child, no issue"
seed 100 "epic,auto-run,epic-keep-open,epic-complete" 2
tick 100; tick 100
check "4 epic-keep-open: open, nothing created" "$(state_of 100) $(creates)" "OPEN 0"
for v in RUN_ISSUES_EPIC_AUTO_CLOSE RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET; do
  seed 100 "epic,auto-run,epic-complete" 2
  ( export "$v=0"; tick 100; tick 100 )
  check "4 $v=0: open, nothing created" "$(state_of 100) $(creates)" "OPEN 0"
done
export RUN_ISSUES_EPIC_AUTO_REVIEW=1
seed 100 "epic,auto-run,epic-complete,epic-attention" 2
upd_epic --arg b "$(M 1 findings "$(fp_of 100)")"$'\n'"$(B 1 2)" '.comments += [{body: $b, url: "u"}]'
( export RUN_ISSUES_EPIC_AUTO_CLOSE=0; tick 100; tick 100 )
check "4 off with held findings: no child, label kept" \
  "$(creates) $(has_label 100 epic-attention && echo held)" "0 held"

# ===========================================================================
echo "== single-rule: one decision, three callers"
for f in lib/epic.sh lib/epic-supervise.sh epic-review.sh; do
  grep -q 'epic_auto_close_decision' "$HERE/../$f" && pass "single-rule: $f asks epic_auto_close_decision" \
    || fail "single-rule: $f does not ask epic_auto_close_decision"
done
check "single-rule: epic_review_close_ready is called only inside the rule (and the supervision's wait line)" \
  "$(grep -c 'epic_review_close_ready "\$' "$HERE/../epic-review.sh")" "0"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "epic-auto-close: all passed" || echo "epic-auto-close: FAILURES"
[ "$FAIL" -eq 0 ]
