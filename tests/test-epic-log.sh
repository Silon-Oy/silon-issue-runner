#!/usr/bin/env bash
# test-epic-log.sh — the per-epic event log (issue #504).
#
# Pins lib/epic-log.sh (snapshot, diff, noise rules, append) and the read
# command epic-log.sh, driving epic_log_tick end to end with status.sh replaced
# by a stub (RUN_ISSUES_EPIC_LOG_STATUS_CMD) that prints a fixture document:
#
#   A  baseline writes nothing — not even epic_valmis for an epic already
#      complete (#545); the same snapshot twice writes nothing
#   B  one case per event kind (lapsi_poimittu, pr_avattu, pr_mergetty,
#      lapsi_suljettu, ajo_jumissa, ajo_kysyy, merge_odottaa,
#      mergetty_issue_auki, epic_valmis, haku_epaonnistui, haku_palautui)
#   C  runnerin_poikkeama: closed without a PR reference, merged PR + open issue
#   D  derived state only on the second consecutive tick, once
#   E  read failure: one start + one recovery; unreadable never yields valmis;
#      an epic missing from a successful read is absent only when GitHub
#      confirms it closed or unlabelled (repos_failed / open / lookup failure
#      are read failures)
#   F  timeout: a slow status command ends inside the bound, logged as failure
#   G  seq continues after the state file is removed
#   H  record keys are the named set; fixture extras never reach the log
#   I  epic-log.sh: --since, --json / --text, exit codes
#   N  a child closed with no local PR record: its PR comes from the epic's
#      ONE PR source (_epic_child_pr_refs), unread => huomio, never an anomaly
#   M  a PR merged outside this machine's watcher (status stays completed,
#      pr_state NOT_OPEN) still yields pr_mergetty / mergetty_issue_auki; the
#      merge lookup is counted with a gh shim and runs once per PR closure
#
# Plain bash, no network. Run: bash tests/test-epic-log.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

WORK="$(mktemp -d -t epic-log-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"
export RUN_ISSUES_LOG_DIR="$WORK/logs"

# shellcheck source=../lib/epic-log.sh
. "$HERE/../lib/epic-log.sh"
set +e

if [ -z "$(_epic_log_timeout_bin)" ]; then
  echo "SKIP: no GNU timeout binary (timeout/gtimeout)"
  exit 0
fi

FAIL=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

# --- the status.sh stub -------------------------------------------------------
STUB="$WORK/status-stub.sh"
export STUB_FILE="$WORK/status.json" STUB_RC=0 STUB_SLEEP=0
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
[ "${STUB_SLEEP:-0}" -gt 0 ] && sleep "$STUB_SLEEP"
cat "$STUB_FILE" 2>/dev/null
exit "${STUB_RC:-0}"
EOF
chmod +x "$STUB"
export RUN_ISSUES_EPIC_LOG_STATUS_CMD="$STUB"

# --- the gh shim: `gh pr view <n> --json mergedAt` answers from GH_MERGED_<n>
# (an ISO time = merged, empty = closed unmerged, unset = failure); every call is
# counted so the merge lookup's cost is asserted, not inferred (§5.4).
mkdir -p "$WORK/bin"
export GH_CALLS="$WORK/gh-calls"
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
if [ "$1 $2" = "issue view" ]; then
  # `gh issue view <n> --json state,labels --jq …` answers the post-jq
  # "<STATE>\t<has epic label>" from GH_ISSUE_<n>; unset = failure.
  var="GH_ISSUE_$3"
  [ -n "${!var+x}" ] || exit 1
  printf '%b\n' "${!var}"
  exit 0
fi
if [ "$1" = "api" ]; then
  # The child PR source (_epic_child_pr_refs): `api graphql … -F n=<n> --jq …`
  # answers the post-jq refs from GH_LINKED_<n>; `api repos/o/r/issues/<n>`
  # serves the child closed at GH_CLOSEDAT_<n> (unset = open); the closed-PR
  # listing serves GH_PULLS; issue events and commit PRs (#555) are empty.
  # Unset GH_LINKED_<n> = failure.
  expr=""; prev=""; n=""
  for a in "$@"; do
    case "$prev" in --jq) expr="$a" ;; -F) case "$a" in n=*) n="${a#n=}" ;; esac ;; esac
    prev="$a"
  done
  case "$2" in
    graphql)
      var="GH_LINKED_$n"
      [ -n "${!var+x}" ] || exit 1
      printf '%s\n' "${!var}"; exit 0 ;;
    *"/pulls?"*) printf '%s\n' "${GH_PULLS:-[]}"; exit 0 ;;
    # The closing-commit source (#555): no closed-by-commit events, no PRs.
    */issues/*/events*|*/commits/*/pulls*) echo '[]'; exit 0 ;;
    */issues/*)
      n="${2##*/issues/}"; var="GH_CLOSEDAT_$n"
      if [ -n "${!var+x}" ]; then
        jq -n --arg c "${!var}" '{state: "closed", closed_at: $c}'
      else
        jq -n '{state: "open", closed_at: null}'
      fi | jq -r "${expr:-.}"
      exit 0 ;;
  esac
  exit 1
fi
[ "$1 $2" = "pr view" ] || exit 1
var="GH_MERGED_$3"
[ -n "${!var+x}" ] || exit 1
printf '%s\n' "${!var}"
EOF
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"
gh_calls() { if [ -f "$GH_CALLS" ]; then grep -c . "$GH_CALLS"; else echo 0; fi; }
export RUN_ISSUES_EPIC_LOG_MERGE_WAIT=0

LOG="$(epic_log_path o/r 100)"
STATE="$(epic_log_state_path o/r 100)"

reset() { rm -rf "$RUN_ISSUES_LOG_DIR"; STUB_RC=0; STUB_SLEEP=0; }

# child <n> <state> — a sub-issue as status.sh emits it (+ a field that must not leak).
child() {
  jq -nc --argjson n "$1" --arg s "$2" \
    '{number: $n, state: $s, repo: "o/r", repo_slug: "r", labels: ["auto-run"], title_leak: "LEAK"}'
}
# run <n> <class> <reason> <status> <pr_url> <pr_state> <verdict>
run() {
  jq -nc --argjson n "$1" --arg c "$2" --arg r "$3" --arg st "$4" --arg pu "$5" \
    --arg ps "$6" --arg v "$7" '
    {issue_number: $n, owner_repo: "o/r", repo_slug: "r",
     started_at: "2026-12-01T00:00:00Z", class: $c, class_reason: $r, status: $st,
     pr_url: (if $pu == "" then null else $pu end), secret_leak: "LEAK",
     github: (if $ps == "" then null else {pr_state: $ps, pr_decide_verdict: $v, ci: "green"} end)}'
}
# doc <children-json-lines> <runs-json-lines> [<source>] [<repos_failed-json>]
doc() {
  jq -nc --argjson subs "$(printf '%s\n' "$1" | jq -s -c '.')" \
    --argjson runs "$(printf '%s\n' "$2" | jq -s -c '.')" \
    --arg src "${3:-sub_issues}" --argjson rf "${4:-[]}" '
    {schema_version: 1, enrichment: {repos_failed: $rf}, runs: $runs,
     epics: [{repo_slug: "r", epic_number: 100, epic_title: "E",
              epic_url: "https://github.com/o/r/issues/100",
              sub_issues: $subs, source: $src, extra_field: "LEAK"}]}' > "$STUB_FILE"
}
tick() { epic_log_tick >/dev/null 2>&1; }
lines() { if [ -f "$LOG" ]; then grep -c . "$LOG"; else echo 0; fi; }
count_kind() { if [ -f "$LOG" ]; then jq -c --arg k "$1" 'select(.laji == $k)' "$LOG" | grep -c .; else echo 0; fi; }
last_field() { tail -n 1 "$LOG" | jq -r "$1"; }

# ---------------------------------------------------------------------------
echo "== A: baseline and unchanged ticks write nothing"
reset
doc "$(child 1 open)" ""
tick
check "A1 baseline writes no event" "$(lines)" "0"
check "A2 baseline stores the state file" "$([ -s "$STATE" ] && echo yes)" "yes"
tick; tick
check "A3 same snapshot twice => 0 new lines" "$(lines)" "0"
# An epic already complete when first seen (issue #545): the baseline records
# done=true without an epic_valmis line; nothing follows while it holds.
reset
doc "$(child 1 closed; child 2 closed)" ""
tick
check "A4 complete at baseline => no event" "$(lines)" "0"
check "A4 baseline stores done=true" "$(jq -r .done "$STATE")" "true"
tick
check "A4 no epic_valmis on the next tick either" "$(count_kind epic_valmis)" "0"
# Completed after the baseline: exactly one epic_valmis.
reset
doc "$(child 1 open; child 2 closed)" ""
tick
doc "$(child 1 closed; child 2 closed)" ""
tick; tick
check "A5 completion after the baseline => one epic_valmis" "$(count_kind epic_valmis)" "1"
# B starts from the A1 baseline again.
reset
doc "$(child 1 open)" ""
tick

# ---------------------------------------------------------------------------
echo "== B: event kinds"
doc "$(child 1 open)" "$(run 1 running active_session initialized '' '' '')"
tick
check "B1 lapsi_poimittu" "$(count_kind lapsi_poimittu)" "1"
check "B1 luokka eteneminen" "$(last_field .luokka)" "eteneminen"
check "B1 lapsi = 1" "$(last_field .lapsi)" "1"

doc "$(child 1 open)" "$(run 1 pr_in_flight pr_open_waiting completed https://github.com/o/r/pull/7 OPEN WAIT)"
tick
check "B2 pr_avattu" "$(count_kind pr_avattu)" "1"
check "B2 pr_url in tiedot" "$(last_field .tiedot.pr_url)" "https://github.com/o/r/pull/7"
tick
check "B2 unchanged PR => no repeat" "$(lines)" "2"

# merge-ready: derived => first tick pending, second logs, third silent.
doc "$(child 1 open)" "$(run 1 pr_in_flight pr_open_waiting completed https://github.com/o/r/pull/7 OPEN MERGE)"
tick
check "D1 merge_odottaa not on the first tick" "$(count_kind merge_odottaa)" "0"
check "D1 pr_mergevalmis logs the merge-ready start at once (issue #510)" "$(count_kind pr_mergevalmis)" "1"
check "D1 pr_mergevalmis is eteneminen with the PR url" \
  "$(jq -r 'select(.laji == "pr_mergevalmis") | .luokka + " " + .tiedot.pr_url' "$LOG")" \
  "eteneminen https://github.com/o/r/pull/7"
tick
check "D2 merge_odottaa on the second consecutive tick" "$(count_kind merge_odottaa)" "1"
check "D2 luokka huomio, taso warn" "$(last_field '.luokka + "/" + .taso')" "huomio/warn"
tick
check "D3 merge_odottaa once per entry" "$(count_kind merge_odottaa)" "1"
check "D3 pr_mergevalmis once per merge-ready period" "$(count_kind pr_mergevalmis)" "1"

# merged while the issue is still open: pr_mergetty now, anomaly after two ticks.
doc "$(child 1 open)" "$(run 1 cleanup pr_not_open merged https://github.com/o/r/pull/7 NOT_OPEN '')"
tick
check "B3 pr_mergetty" "$(count_kind pr_mergetty)" "1"
check "C1 mergetty_issue_auki not yet (derived)" "$(count_kind mergetty_issue_auki)" "0"
tick
check "C1 mergetty_issue_auki on the second tick" "$(count_kind mergetty_issue_auki)" "1"
check "C1 luokka runnerin_poikkeama, taso error" "$(last_field '.luokka + "/" + .taso')" "runnerin_poikkeama/error"

# closed with its PR: progress; and the epic is complete (the only child).
doc "$(child 1 closed)" "$(run 1 cleanup pr_not_open merged https://github.com/o/r/pull/7 NOT_OPEN '')"
tick
check "B4 lapsi_suljettu" "$(count_kind lapsi_suljettu)" "1"
check "B4 closed with PR => eteneminen" \
  "$(jq -r 'select(.laji == "lapsi_suljettu") | .luokka' "$LOG")" "eteneminen"
check "B5 epic_valmis" "$(count_kind epic_valmis)" "1"
tick; tick
check "B5 epic_valmis once" "$(count_kind epic_valmis)" "1"

# ---------------------------------------------------------------------------
echo "== C/D: anomaly, stuck run, clarification"
reset
export GH_LINKED_2=""
doc "$(child 2 open; child 3 open; child 4 open)" "$(run 3 running active_session initialized '' '' '')"
tick
doc "$(child 2 closed; child 3 open; child 4 open)" \
    "$(run 3 stalled orphaned initialized '' '' ''; run 4 attention awaiting_clarification awaiting_clarification '' '' '')"
tick
check "C2 closed without PR => runnerin_poikkeama" \
  "$(jq -r 'select(.laji == "lapsi_suljettu") | .luokka' "$LOG")" "runnerin_poikkeama"
check "B6 ajo_kysyy at once (not derived)" "$(count_kind ajo_kysyy)" "1"
check "D4 ajo_jumissa not on the first tick" "$(count_kind ajo_jumissa)" "0"
tick
check "D5 ajo_jumissa on the second tick" "$(count_kind ajo_jumissa)" "1"
tick
check "D6 ajo_jumissa once" "$(count_kind ajo_jumissa)" "1"
check "D7 no epic_valmis with open children" "$(count_kind epic_valmis)" "0"
# Leaves the condition, then re-enters: a new entry logs again (after two ticks).
doc "$(child 2 closed; child 3 open; child 4 open)" "$(run 3 running active_session initialized '' '' '')"
tick
doc "$(child 2 closed; child 3 open; child 4 open)" "$(run 3 attention blocked blocked '' '' '')"
tick; tick
check "D8 re-entry logs a second ajo_jumissa" "$(count_kind ajo_jumissa)" "2"

# ---------------------------------------------------------------------------
echo "== N: a closed child's PR comes from the epic's PR source (#503), not the local run"
# No local run record: delivered by another machine or an archived run.
reset; rm -f "$GH_CALLS"
export GH_LINKED_11="#41"
doc "$(child 11 open)" ""
tick
doc "$(child 11 closed)" ""
tick
check "N1 linked PR => eteneminen" \
  "$(jq -r 'select(.laji == "lapsi_suljettu") | .luokka' "$LOG")" "eteneminen"
check "N1 refs recorded" \
  "$(jq -r 'select(.laji == "lapsi_suljettu") | .tiedot.pr_viitteet' "$LOG")" "#41"
n1_calls="$(gh_calls)"
tick
check "N2 asked only on the closing transition" "$(gh_calls)" "$n1_calls"
check "N2 one lapsi_suljettu" "$(count_kind lapsi_suljettu)" "1"

# Fallback-closed: no GitHub link, the merged runner PR of the child is found.
reset
export GH_LINKED_12="" GH_CLOSEDAT_12="2026-12-01T12:00:00Z"
export GH_PULLS='[{"number":42,"merged_at":"2026-12-01T11:59:00Z","updated_at":"2026-12-01T12:00:00Z","head":{"ref":"auto-run/o-r-issue-12-x"}}]'
doc "$(child 12 open)" ""
tick
doc "$(child 12 closed)" ""
tick
check "N3 runner PR fallback => eteneminen" \
  "$(jq -r 'select(.laji == "lapsi_suljettu") | .luokka' "$LOG")" "eteneminen"
check "N3 fallback refs" \
  "$(jq -r 'select(.laji == "lapsi_suljettu") | .tiedot.pr_viitteet' "$LOG")" "#42"
unset GH_PULLS GH_CLOSEDAT_12

# Unreadable PR source: never an anomaly on a guess.
reset
unset GH_LINKED_13
doc "$(child 13 open)" ""
tick
doc "$(child 13 closed)" ""
tick
check "N4 unread PR source => huomio, not runnerin_poikkeama" \
  "$(jq -r 'select(.laji == "lapsi_suljettu") | .luokka' "$LOG")" "huomio"

# ---------------------------------------------------------------------------
echo "== M: a merge by anything but this machine's watcher (state, not deed)"
reset; rm -f "$GH_CALLS"
export GH_MERGED_8="2026-12-01T10:00:00Z"
doc "$(child 5 open)" "$(run 5 pr_in_flight pr_open_waiting completed https://github.com/o/r/pull/8 OPEN WAIT)"
tick
# Merged in the web UI: the run stays status=completed, its PR goes NOT_OPEN.
doc "$(child 5 open)" "$(run 5 cleanup pr_not_open completed https://github.com/o/r/pull/8 NOT_OPEN '')"
tick
check "M1 pr_mergetty from the PR state" "$(count_kind pr_mergetty)" "1"
check "M1 one merge lookup" "$(gh_calls)" "1"
tick
check "M2 mergetty_issue_auki on the second tick" "$(count_kind mergetty_issue_auki)" "1"
check "M2 luokka runnerin_poikkeama" \
  "$(jq -r 'select(.laji == "mergetty_issue_auki") | .luokka' "$LOG")" "runnerin_poikkeama"
tick
check "M3 the answer is carried in the state: no further lookups" "$(gh_calls)" "1"
check "M3 pr_mergetty once" "$(count_kind pr_mergetty)" "1"

# Closed without merging: no merge event, asked once.
reset; rm -f "$GH_CALLS"
export GH_MERGED_9=""
doc "$(child 6 open)" "$(run 6 pr_in_flight pr_open_waiting completed https://github.com/o/r/pull/9 OPEN WAIT)"
tick
doc "$(child 6 open)" "$(run 6 cleanup pr_not_open completed https://github.com/o/r/pull/9 NOT_OPEN '')"
tick; tick; tick
check "M4 closed unmerged => no pr_mergetty" "$(count_kind pr_mergetty)" "0"
check "M4 closed unmerged => no mergetty_issue_auki" "$(count_kind mergetty_issue_auki)" "0"
check "M4 closed unmerged asked once" "$(gh_calls)" "1"

# A failed lookup logs nothing and is retried until it answers.
reset; rm -f "$GH_CALLS"
unset GH_MERGED_10
doc "$(child 7 open)" "$(run 7 pr_in_flight pr_open_waiting completed https://github.com/o/r/pull/10 OPEN WAIT)"
tick
doc "$(child 7 open)" "$(run 7 cleanup pr_not_open completed https://github.com/o/r/pull/10 NOT_OPEN '')"
tick
check "M5 failed lookup => no event" "$(count_kind pr_mergetty)" "0"
export GH_MERGED_10="2026-12-01T10:00:00Z"
tick
check "M5 retried lookup => pr_mergetty" "$(count_kind pr_mergetty)" "1"
check "M5 two lookups in all" "$(gh_calls)" "2"
unset GH_MERGED_8 GH_MERGED_9 GH_MERGED_10

# ---------------------------------------------------------------------------
echo "== E: read failure and recovery"
before="$(lines)"
STUB_RC=1
tick; tick; tick
check "E1 one haku_epaonnistui over three failed ticks" "$(count_kind haku_epaonnistui)" "1"
check "E1 nothing else logged during the failure" "$(( $(lines) - before ))" "1"
STUB_RC=0
tick; tick
check "E2 one haku_palautui" "$(count_kind haku_palautui)" "1"
# Malformed JSON is a read failure too.
printf 'not json' > "$STUB_FILE"
tick
check "E3 malformed JSON => haku_epaonnistui" "$(count_kind haku_epaonnistui)" "2"

# Unreadable child set: a failure, never "complete".
reset
doc "$(child 5 open)" ""
tick
doc "" "" unreadable
tick; tick
check "E4 unreadable => one haku_epaonnistui" "$(count_kind haku_epaonnistui)" "1"
check "E4 unreadable never yields epic_valmis" "$(count_kind epic_valmis)" "0"
# repos_failed for the epic's repo is a failure as well (one already open, so silent).
doc "$(child 5 closed)" "" sub_issues '["o/r"]'
tick
check "E5 repos_failed => no new events, no valmis" "$(count_kind epic_valmis)/$(count_kind haku_epaonnistui)" "0/1"
# Empty but READ child set: not complete either.
reset
doc "" "" task_list
tick; tick
check "E6 zero children => no epic_valmis" "$(count_kind epic_valmis)" "0"

# An epic missing from a SUCCESSFUL read is unknown until proven (PR #515 review):
# status.sh drops the epics of a repo whose fetch failed or that a rate limit
# skipped, so "missing" alone must never mark it absent.
# noepic <repos_failed-json> — a successful document without the epic.
noepic() {
  jq -nc --argjson rf "${1:-[]}" \
    '{schema_version: 1, enrichment: {repos_failed: $rf}, runs: [], epics: []}' > "$STUB_FILE"
}
absent_flag() { jq -r '.absent' "$STATE"; }
reset
doc "$(child 5 open)" ""
tick
noepic '["o/r"]'
tick; tick
check "E7 missing + repo in repos_failed => one haku_epaonnistui, not absent" \
  "$(count_kind haku_epaonnistui)/$(absent_flag)" "1/false"
doc "$(child 5 open)" ""
tick
check "E7 back in the read => haku_palautui" "$(count_kind haku_palautui)" "1"

reset
doc "$(child 5 open)" ""
tick
: > "$GH_CALLS"
export GH_ISSUE_100='OPEN\ttrue'
noepic
tick
check "E8 missing but GitHub says open epic => haku_epaonnistui, not absent" \
  "$(count_kind haku_epaonnistui)/$(absent_flag)" "1/false"
check "E8 one confirmation lookup" "$(grep -c '^issue view 100' "$GH_CALLS")" "1"
unset GH_ISSUE_100
tick
check "E9 lookup failure => still not absent, no repeat event" \
  "$(count_kind haku_epaonnistui)/$(absent_flag)" "1/false"

reset
doc "$(child 5 open)" ""
tick
export GH_ISSUE_100='CLOSED\ttrue'
noepic
tick
check "E10 confirmed closed => absent, nothing logged" "$(absent_flag)/$(lines)" "true/0"
unset GH_ISSUE_100

reset
doc "$(child 5 open)" ""
tick
export GH_ISSUE_100='OPEN\tfalse'
noepic
tick
check "E11 open but no longer labelled epic => absent" "$(absent_flag)/$(lines)" "true/0"
unset GH_ISSUE_100

# ---------------------------------------------------------------------------
echo "== F: timeout"
reset
doc "$(child 6 open)" ""
tick
STUB_SLEEP=30 RUN_ISSUES_EPIC_LOG_TIMEOUT=1
export STUB_SLEEP RUN_ISSUES_EPIC_LOG_TIMEOUT
start=$(date +%s)
tick
elapsed=$(( $(date +%s) - start ))
unset RUN_ISSUES_EPIC_LOG_TIMEOUT; STUB_SLEEP=0
check "F1 slow status read ends inside the bound" "$([ "$elapsed" -lt 15 ] && echo yes || echo "no (${elapsed}s)")" "yes"
check "F2 timeout => haku_epaonnistui" "$(count_kind haku_epaonnistui)" "1"
check "F2 reason names the timeout" "$(last_field '.tiedot.syy' | grep -c aikakatkaisu)" "1"

# ---------------------------------------------------------------------------
echo "== G: seq continuity"
check "G0 seq 1 so far" "$(last_field .seq)" "1"
tick   # recovery => seq 2
rm -f "$STATE"
tick   # new baseline: no events
doc "$(child 6 open)" "$(run 6 running active_session initialized '' '' '')"
tick
check "G1 seq continues after the state file is removed" "$(last_field .seq)" "3"
check "G2 seqs are 1..n without gaps" "$(jq -s -c '[.[].seq]' "$LOG")" "[1,2,3]"

# ---------------------------------------------------------------------------
echo "== H: record shape"
check "H1 every line is a full JSON object" "$(jq -e -s 'all(type == "object")' "$LOG" >/dev/null && echo ok)" "ok"
check "H2 record keys are the named set" \
  "$(tail -n 1 "$LOG" | jq -r 'keys | join(",")')" "epic,laji,lapsi,luokka,repo,seq,taso,tiedot,ts,v,viesti"
check "H3 fixture extras never reach the log or the state" \
  "$(cat "$LOG" "$STATE" | grep -c LEAK)" "0"
check "H4 schema version 1" "$(last_field .v)" "1"
check "H5 ISO 8601 UTC ts" "$(last_field .ts | grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$')" "1"
check "H6 epic-level event carries no lapsi key" \
  "$(jq -r 'select(.laji == "haku_epaonnistui") | has("lapsi")' "$LOG")" "false"
check "H7 child labels kept in the state (whitelisted upstream)" \
  "$(jq -c '.children[0].labels' "$STATE")" '["auto-run"]'
epic_log_append o/r 100 '{"laji":"x","luokka":"bogus"}' 2>/dev/null
check "H8 invalid luokka => rc 1" "$?" "1"
check "H8 invalid luokka writes nothing" "$(lines)" "3"
epic_log_append '../etc' 100 '{"laji":"x","luokka":"huomio"}' 2>/dev/null
check "H9 invalid owner/repo => rc 1" "$?" "1"
epic_log_append o/r 100 '{"laji":"katselmus_tulos","luokka":"eteneminen","viesti":"m","tiedot":{"tulos":"criteria_met"}}'
check "H10 direct append continues the seq" "$(last_field .seq)/$(last_field .tiedot.tulos)" "4/criteria_met"

# ---------------------------------------------------------------------------
echo "== I: epic-log.sh"
EL="$HERE/../epic-log.sh"
out="$("$EL" --owner-repo o/r --epic 100 --since 2 --json)"; rc=$?
check "I1 --since 2 --json rc 0" "$rc" "0"
check "I1 --since 2 => seqs 3,4" "$(printf '%s\n' "$out" | jq -s -c '[.[].seq]')" "[3,4]"
out="$("$EL" --owner-repo o/r --epic 100 --since 3 --text)"
check "I2 --text line" "$out" "$(jq -r 'select(.seq == 4) | "#4 \(.ts) [eteneminen] katselmus_tulos - m"' "$LOG")"
out="$("$EL" --owner-repo o/r --epic 100 --since 99)"; rc=$?
check "I3 nothing newer => empty, rc 0" "$rc:$out" "0:"
check "I4 all lines without --since" "$("$EL" --owner-repo o/r --epic 100 | grep -c .)" "4"
"$EL" --owner-repo o/r --epic 999 >/dev/null 2>&1
check "I5 no log => rc 2" "$?" "2"
"$EL" --epic 100 >/dev/null 2>&1
check "I6 missing --owner-repo => rc 1" "$?" "1"
"$EL" --owner-repo o/r --epic 100 --since x >/dev/null 2>&1
check "I7 bad --since => rc 1" "$?" "1"
"$EL" --bogus >/dev/null 2>&1
check "I8 unknown flag => rc 1" "$?" "1"

echo "----------------------------------------"
if [ "$FAIL" -eq 0 ]; then echo "epic-log: PASS"; else echo "epic-log: FAIL"; fi
exit "$FAIL"
