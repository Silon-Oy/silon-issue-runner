#!/usr/bin/env bash
# test-epic-supervise.sh — epic supervision (issue #505).
#
# Drives epic_log_tick end to end (status.sh replaced by a stub, gh by a shim
# that counts every call) and pins lib/epic-supervise.sh:
#
#   T  the switch: the label's newest adder must be a human with write access;
#      a Bot, a read-only user or an unreadable event list means no supervision
#      (fail-closed), logged once; the verdict is cached per label event
#   L  the lock: a second take fails, a dead holder on this host is taken over,
#      a foreign host's holder is not, the lock is released after the pass, and
#      a held lock means no action
#   E  the irreversible epic close needs two consecutive successful complete
#      reads: one complete => no close, two => exactly one close, complete ->
#      read failure -> complete => no close; a `-` row of the table (the
#      critical deploy, #530) is never run by the driver
#   V  ... and the epic's final review (#527): the close gate
#      (epic_review_close_ready) must say criteria_met for the current child set
#      with no epic-attention; a missing / findings / stale review never closes
#      and logs one line per gate state; an unreadable epic never closes
#   W  the close rule is lib/epic-close.sh's epic_auto_close_decision (#546):
#      held findings with rounds left wait for their conversion (no close);
#      legacy findings and findings at the round cap close with ONE follow-up
#      issue (a huomio event); epic-keep-open never closes
#   C  a child is closed only from the log's two-tick mergetty_issue_auki, once
#   R  a stalled_in_* run of this machine is restarted through cleanup-run.sh
#      once per run id; other blocked reasons are not
#   F  a failed action is logged once and retried
#   U  an unsupervised epic: zero action calls, no supervision file, and the log
#      and its state are byte-identical to a run without the module
#   K  label removed => the close streak restarts from zero
#
# Plain bash, no network. Run: bash tests/test-epic-supervise.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

WORK="$(mktemp -d -t epic-supervise-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"
export RUN_ISSUES_LOG_DIR="$WORK/logs"
export RUN_ISSUES_LOCK_ROOT="$WORK/locks"
unset RUN_ISSUES_GITHUB_APP_ID RUN_ISSUES_GITHUB_APP_INSTALLATION_ID RUN_ISSUES_GITHUB_APP_PRIVATE_KEY_PATH

# shellcheck source=../lib/epic-log.sh
. "$HERE/../lib/epic-log.sh"
# shellcheck source=../lib/epic-supervise.sh
. "$HERE/../lib/epic-supervise.sh"
set +e

if [ -z "$(_epic_log_timeout_bin)" ]; then
  echo "SKIP: no GNU timeout binary (timeout/gtimeout)"
  exit 0
fi
TB="$(_epic_log_timeout_bin)"

FAIL=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

# --- status.sh stub -----------------------------------------------------------
STUB="$WORK/status-stub.sh"
export STUB_FILE="$WORK/status.json" STUB_RC=0
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
cat "$STUB_FILE" 2>/dev/null
exit "${STUB_RC:-0}"
EOF
chmod +x "$STUB"
export RUN_ISSUES_EPIC_LOG_STATUS_CMD="$STUB"

# --- gh shim ------------------------------------------------------------------
#   api repos/o/r/issues/<n>/events…           GH_EVENTS (array); GH_EVENTS_FAIL=1 fails
#   api repos/o/r/collaborators/<l>/permission GH_PERM_<l> (unset = failure)
#   issue close <n> …                          exit GH_CLOSE_RC (default 0)
#   api …issues?labels=epic-followup…           GH_FOLLOWUPS (default [])
#   api --method POST repos/o/r/issues          a new issue #555; GH_CREATE_FAIL=1 fails
#   api repos/o/r/labels …                     ok (labels_ensure)
#   issue view <n> …                           GH_EPIC_VIEW_JSON; GH_EPIC_VIEW_FAIL=1 fails
mkdir -p "$WORK/bin"
export GH_CALLS="$WORK/gh-calls"
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
if [ "$1 $2" = "issue close" ]; then exit "${GH_CLOSE_RC:-0}"; fi
if [ "$1 $2" = "issue view" ]; then
  [ "${GH_EPIC_VIEW_FAIL:-0}" = 1 ] && exit 1
  printf '%s\n' "${GH_EPIC_VIEW_JSON:-}"; exit 0
fi
if [ "$1" = "api" ]; then
  case "$*" in
    *"issues?labels=epic-followup"*) printf '%s\n' "${GH_FOLLOWUPS:-[]}"; exit 0 ;;
    *"--method POST repos/o/r/issues --input"*)
      [ "${GH_CREATE_FAIL:-0}" = 1 ] && exit 1
      cat > "$GH_CALLS.create"; printf '{"number":555,"id":9555}\n'; exit 0 ;;
    *"repos/o/r/labels"*) exit 0 ;;
  esac
  case "$2" in
    */events*)
      [ "${GH_EVENTS_FAIL:-0}" = 1 ] && exit 1
      printf '%s\n' "${GH_EVENTS:-[]}"; exit 0 ;;
    */collaborators/*/permission)
      l="${2#*/collaborators/}"; l="${l%%/*}"; var="GH_PERM_$l"
      [ -n "${!var+x}" ] || exit 1
      printf '%s\n' "${!var}"; exit 0 ;;
  esac
fi
exit 1
EOF
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"
# The runner's own gh identity: its review comments carry findings blocks.
export GH_PERM_runner=write

export CLEANUP_CALLS="$WORK/cleanup-calls"
cat > "$WORK/bin/cleanup-stub" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$CLEANUP_CALLS"
exit "${CLEANUP_RC:-0}"
EOF
chmod +x "$WORK/bin/cleanup-stub"
export RUN_ISSUES_EPIC_SUPERVISE_CLEANUP_CMD="$WORK/bin/cleanup-stub"
# The supervision closes on the epic's final review (#527): the automatic review
# is on. The automatic close (#546) is on by default.
export RUN_ISSUES_EPIC_AUTO_REVIEW=1
unset RUN_ISSUES_EPIC_AUTO_CLOSE RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET

REPO_PATH="$WORK/repo"; mkdir -p "$REPO_PATH"

count() { if [ -f "$1" ]; then grep -c -- "$2" "$1"; else echo 0; fi; }
closes() { count "$GH_CALLS" "^issue close $1 "; }
perm_calls() { count "$GH_CALLS" "/permission"; }
cleanups() { count "$CLEANUP_CALLS" "--issue $1 "; }

LOG="$(epic_log_path o/r 100)"
SUP="$(epic_supervise_state_path o/r 100)"
count_kind() { if [ -f "$LOG" ]; then jq -c --arg k "$1" 'select(.laji == $k)' "$LOG" | grep -c .; else echo 0; fi; }

reset() {
  rm -rf "$RUN_ISSUES_LOG_DIR" "$RUN_ISSUES_LOCK_ROOT" "$GH_CALLS" "$GH_CALLS.create" "$CLEANUP_CALLS"
  STUB_RC=0; GH_CLOSE_RC=0; GH_EVENTS_FAIL=0; CLEANUP_RC=0; GH_EPIC_VIEW_FAIL=0; GH_CREATE_FAIL=0
  GH_FOLLOWUPS='[]'
  export STUB_RC GH_CLOSE_RC GH_EVENTS_FAIL CLEANUP_RC GH_EPIC_VIEW_FAIL GH_CREATE_FAIL GH_FOLLOWUPS
  human_label
  review ""
}
# fp_of <ref>... — the child-set fingerprint through the review's own core.
fp_of() {
  printf '%s\n' "$@" | bash -c '. "$1/lib/epic.sh"; epic_review_fp_from_refs' _ "$HERE/.."
}
# review <labels-csv> [<round> <result> <ref>...] — the epic as `gh issue view`
# returns it: labels plus, when a round is given, its review marker for the
# child set <ref>... . No round = no review marker. The review comment is the
# runner's own (author `runner`, write access), so epic_fetch_json keeps its
# findings block (#343 comment trust).
review() {
  local labels="epic${1:+,$1}" c='[]'
  if [ "$#" -ge 3 ]; then
    local r="$2" res="$3"; shift 3
    c="$(jq -nc --arg b "<!-- run-issues:epic-review round=$r result=$res children=$(fp_of "$@") -->" '[{body: $b, author: {login: "runner"}}]')"
  fi
  GH_EPIC_VIEW_JSON="$(jq -nc --arg l "$labels" --argjson c "$c" \
    '{title: "E", body: "", state: "OPEN", author: {login: "alice"},
      labels: ($l | split(",") | map({name: .})), comments: $c}')"
  export GH_EPIC_VIEW_JSON
}
# with_block <round> — append round R's machine-readable findings block (#546)
# to the newest review comment: a findings round of the current format.
with_block() {
  local d; d="$(printf '[{"i":1,"crit":"K1","desc":"puuttuu"}]' | jq -r '@base64')"
  GH_EPIC_VIEW_JSON="$(jq -c --arg b "<!-- run-issues:epic-findings round=$1 data=$d -->" \
    '.comments[-1].body += "\n" + $b' <<<"$GH_EPIC_VIEW_JSON")"
  export GH_EPIC_VIEW_JSON
}
# label_events <login> <type> [<login> <type> …] — `labeled` events, oldest first.
label_events() {
  local out='[]' i=1
  while [ "$#" -ge 2 ]; do
    out="$(jq -c --arg l "$1" --arg t "$2" --argjson i "$i" \
      '. + [{id: $i, event: "labeled", label: {name: "supervised"}, actor: {login: $l, type: $t}}]' <<<"$out")"
    shift 2; i=$((i + 1))
  done
  GH_EVENTS="$(jq -c '[{id: 99, event: "labeled", label: {name: "epic"}, actor: {login: "x", type: "User"}}] + .' <<<"$out")"
  export GH_EVENTS
}
human_label() { label_events alice User; export GH_PERM_alice=write; }

child() { jq -nc --argjson n "$1" --arg s "$2" '{number: $n, state: $s, repo: "o/r", labels: []}'; }
# run <n> <status> <class_reason> <blocked_reason> <pr_url> <pr_state> [<run_id>] [<is_local>]
run() {
  jq -nc --argjson n "$1" --arg st "$2" --arg cr "$3" --arg br "$4" --arg pu "$5" \
    --arg ps "$6" --arg id "${7:-run-$1}" --argjson loc "${8:-true}" --arg rp "$REPO_PATH" '
    {run_id: $id, issue_number: $n, owner_repo: "o/r", repo_slug: "r",
     started_at: "2026-12-01T00:00:00Z", class: "attention", class_reason: $cr,
     status: $st, blocked_reason: (if $br == "" then null else $br end),
     repo_path: $rp, remote: "origin", is_local: $loc,
     pr_url: (if $pu == "" then null else $pu end),
     github: (if $ps == "" then null else {pr_state: $ps} end)}'
}
# doc <children> <runs> [<supervised: true|false>]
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

# ---------------------------------------------------------------------------
echo "== T: who added the label"
reset
SS="$(epic_supervise_label_trusted o/r 100 "$TB" '{"v":1}')"; rc=$?
check "T1 human with write => trusted" "$rc" "0"
check "T1 verdict cached by event id" "$(jq -r '.trust.event_id + "/" + .trust.verdict' <<<"$SS")" "1/allow"
P0="$(perm_calls)"
epic_supervise_label_trusted o/r 100 "$TB" "$SS" >/dev/null; rc=$?
check "T2 cached verdict => trusted again" "$rc" "0"
check "T2 cached verdict => no new permission read" "$(perm_calls)" "$P0"

label_events "runner-app[bot]" Bot
P0="$(perm_calls)"
SS="$(epic_supervise_label_trusted o/r 100 "$TB" '{"v":1}')"; rc=$?
check "T3 Bot adder => not trusted" "$rc" "1"
check "T3 Bot adder => no permission read" "$(perm_calls)" "$P0"
check "T3 one valvonta_ei_kaytossa" "$(count_kind valvonta_ei_kaytossa)" "1"
epic_supervise_label_trusted o/r 100 "$TB" "$SS" >/dev/null
check "T3 repeated cause is not logged again" "$(count_kind valvonta_ei_kaytossa)" "1"

label_events bob User; export GH_PERM_bob=read
epic_supervise_label_trusted o/r 100 "$TB" '{"v":1}' >/dev/null; rc=$?
check "T4 read-only adder => not trusted" "$rc" "1"

label_events alice User mallory User; export GH_PERM_mallory=read
epic_supervise_label_trusted o/r 100 "$TB" '{"v":1}' >/dev/null; rc=$?
check "T5 the NEWEST labeled event decides" "$rc" "1"

label_events carol User; unset GH_PERM_carol
SS="$(epic_supervise_label_trusted o/r 100 "$TB" '{"v":1}')"; rc=$?
check "T6 unreadable permission => not trusted" "$rc" "1"
check "T6 unreadable permission is not cached" "$(jq -r '.trust // "none"' <<<"$SS")" "none"

human_label; export GH_EVENTS_FAIL=1
epic_supervise_label_trusted o/r 100 "$TB" '{"v":1}' >/dev/null; rc=$?
check "T7 events read failure => not trusted (fail-closed)" "$rc" "1"
export GH_EVENTS_FAIL=0
GH_EVENTS='[]'; export GH_EVENTS
epic_supervise_label_trusted o/r 100 "$TB" '{"v":1}' >/dev/null; rc=$?
check "T8 no labeled event => not trusted" "$rc" "1"

# A cut event list (max pages full) fails closed.
GH_EVENTS="$(jq -nc '[range(100) | {id: ., event: "labeled", label: {name: "supervised"}, actor: {login: "alice", type: "User"}}]')"
export GH_EVENTS
_EPIC_SUPERVISE_EVENT_PAGES=1
epic_supervise_label_trusted o/r 100 "$TB" '{"v":1}' >/dev/null; rc=$?
check "T9 cut event list => not trusted" "$rc" "1"
_EPIC_SUPERVISE_EVENT_PAGES=10

# Untrusted adder: a supervised epic gets no action at all.
reset
label_events mallory User; export GH_PERM_mallory=read
doc "$(child 1 closed)" ""
tick; tick; tick
check "T10 untrusted adder => no epic close" "$(closes 100)" "0"

# ---------------------------------------------------------------------------
echo "== L: lock"
reset
epic_supervise_lock o/r 100; check "L1 first take" "$?" "0"
LD="$(_epic_supervise_lock_dir o/r 100)"
check "L1 lock records pid and host" "$(cat "$LD/pid")/$(cat "$LD/host")" "$$/$(runner_host)"
epic_supervise_lock o/r 100; check "L2 second take while held => refused" "$?" "1"
doc "$(child 1 closed)" ""
tick; tick
check "L3 held lock => no action" "$(closes 100)" "0"
epic_supervise_unlock o/r 100
check "L4 unlock removes it" "$([ -d "$LD" ] && echo held || echo free)" "free"

sleep 0 & DEAD=$!; wait "$DEAD"
mkdir -p "$LD"; printf '%s' "$DEAD" > "$LD/pid"; runner_host > "$LD/host"
epic_supervise_lock o/r 100; check "L5 dead holder on this host => taken over" "$?" "0"
check "L5 new holder is us" "$(cat "$LD/pid")" "$$"
epic_supervise_unlock o/r 100

mkdir -p "$LD"; printf '%s' "$DEAD" > "$LD/pid"; printf 'other-host\n' > "$LD/host"
epic_supervise_lock o/r 100; check "L6 foreign host's holder => refused" "$?" "1"
rm -rf "$LD"
mkdir -p "$LD"
epic_supervise_lock o/r 100; check "L7 unreadable pid => refused" "$?" "1"
rm -rf "$LD"

reset
doc "$(child 1 closed)" ""
tick
check "L8 lock released after the pass" "$([ -d "$LD" ] && echo held || echo free)" "free"

# ---------------------------------------------------------------------------
echo "== E: two-round confirmation for the epic close"
reset
review "" 1 criteria_met o/r#1 o/r#2
doc "$(child 1 closed)
$(child 2 closed)" ""
tick
check "E1 one complete read => no epic close" "$(closes 100)" "0"
# #545: a first-sight snapshot is the log's baseline — done=true is stored, no
# epic_valmis line; the close below rests on the state, not on that event.
check "E1 no epic_valmis from the first-sight baseline" "$(count_kind epic_valmis)" "0"
tick
check "E2 two consecutive complete reads => epic closed once" "$(closes 100)" "1"
check "E2 logged valvonta_sulje_epic" "$(count_kind valvonta_sulje_epic)" "1"
check "E2 logged as peruuttamaton" \
  "$(jq -r 'select(.laji == "valvonta_sulje_epic") | .tiedot.peruttavuus' "$LOG")" "peruuttamaton"
tick; tick
check "E3 idempotent: still one close after more ticks" "$(closes 100)" "1"
# #530: the table's vie_tuotantoon row (condition `-`) is pr-watch's; the
# driver skips it, so a supervised pass never logs it nor fails on it.
check "E3b a '-' row is never run by the driver" \
  "$(count_kind valvonta_vie_tuotantoon)/$(jq -r 'select(.tiedot.toimi == "vie_tuotantoon") | .laji' "$LOG" | grep -c .)" "0/0"

reset
review "" 1 criteria_met o/r#1
doc "$(child 1 closed)" ""
tick
STUB_RC=1; export STUB_RC; tick
STUB_RC=0; export STUB_RC; tick
check "E4 complete -> read failure -> complete => no close" "$(closes 100)" "0"
tick
check "E5 two clean reads after recovery => close" "$(closes 100)" "1"

reset
doc "$(child 1 closed)
$(child 2 open)" ""
tick; tick; tick
check "E6 an open child => no epic close" "$(closes 100)" "0"

# ---------------------------------------------------------------------------
echo "== V: the close waits for the final review (#527)"
epic_views() { count "$GH_CALLS" '^issue view 100 '; }
reset
doc "$(child 1 closed)
$(child 2 closed)" ""
tick
check "V1 one complete read => no epic read yet (streak < 2)" "$(epic_views)" "0"
tick; tick; tick
check "V1 no review marker => no epic close" "$(closes 100)" "0"
check "V1 waiting for the review logged once" "$(count_kind valvonta_odottaa_katselmusta)" "1"
check "V1 the waiting line is eteneminen" \
  "$(jq -r 'select(.laji == "valvonta_odottaa_katselmusta") | .luokka' "$LOG")" "eteneminen"
check "V1 the epic is read once per waiting tick" "$(epic_views)" "3"
review "" 1 criteria_met o/r#1 o/r#2
tick
check "V1 the review lands met => closed" "$(closes 100)" "1"
check "V1 the close names the review round" \
  "$(jq -r 'select(.laji == "valvonta_sulje_epic") | .tiedot.katselmuskierros' "$LOG")" "1"
tick
check "V1 no epic read after the close" "$(epic_views)" "4"

reset
review "epic-attention" 1 findings o/r#1 o/r#2; with_block 1
doc "$(child 1 closed)
$(child 2 closed)" ""
tick; tick; tick; tick
check "V2 findings + epic-attention, rounds left => no epic close" "$(closes 100)" "0"
check "V2 the conversion wait logged once" "$(count_kind valvonta_odottaa_katselmusta)" "1"
check "V2 the wait names the conversion" \
  "$(jq -r 'select(.laji == "valvonta_odottaa_katselmusta") | .tiedot.katselmus' "$LOG")" "converting"
check "V2 no follow-up issue while rounds are left" "$(count "$GH_CALLS" 'POST repos/o/r/issues')" "0"
review "" 1 findings o/r#1 o/r#2; with_block 1
tick
check "V2 findings logged once the label is gone" "$(count_kind valvonta_katselmus_loydoksia)" "1"
check "V2 the findings line is huomio" \
  "$(jq -r 'select(.laji == "valvonta_katselmus_loydoksia") | .luokka' "$LOG")" "huomio"
check "V2 label removed, no new round yet => no close" "$(closes 100)" "0"
REVIEW_JSON_R1="$GH_EPIC_VIEW_JSON"
review "" 2 criteria_met o/r#1 o/r#2
GH_EPIC_VIEW_JSON="$(jq -c --argjson r1 "$REVIEW_JSON_R1" '.comments = $r1.comments + .comments' <<<"$GH_EPIC_VIEW_JSON")"
export GH_EPIC_VIEW_JSON
tick
check "V2 round 2 criteria_met, label gone => closed" "$(closes 100)" "1"

reset
review "epic-attention" 2 criteria_met o/r#1 o/r#2
doc "$(child 1 closed)
$(child 2 closed)" ""
tick; tick; tick
check "V3 criteria_met but epic-attention on the epic => no close" "$(closes 100)" "0"
check "V3 held logged once as huomio" "$(count_kind valvonta_katselmus_loydoksia)" "1"

reset
review "" 1 criteria_met o/r#1 o/r#2
doc "$(child 1 closed)
$(child 2 closed)
$(child 3 closed)" ""
tick; tick; tick
check "V4 criteria_met for the old child set (child added) => no close" "$(closes 100)" "0"
check "V4 stale review logged once as waiting" "$(count_kind valvonta_odottaa_katselmusta)" "1"
check "V4 the waiting line names the stale round" \
  "$(jq -r 'select(.laji == "valvonta_odottaa_katselmusta") | .tiedot.katselmus' "$LOG")" "stale"

echo "== W: the automatic close rule (#546)"
reset
review "epic-attention" 1 findings o/r#1 o/r#2
doc "$(child 1 closed)
$(child 2 closed)" ""
tick; tick; tick
check "W1 legacy findings (no block) => epic closed once" "$(closes 100)" "1"
check "W1 one follow-up issue created" "$(count "$GH_CALLS" 'POST repos/o/r/issues')" "1"
check "W1 the follow-up carries epic-followup, no run label" \
  "$(jq -c '.labels' "$GH_CALLS.create")" '["epic-followup"]'
check "W1 the close event is huomio with the follow-up" \
  "$(jq -r 'select(.laji == "valvonta_sulje_epic") | "\(.luokka) \(.tiedot.ehto) \(.tiedot.jatkoissue)"' "$LOG")" "huomio b 555"
check "W1 the close comment names condition b and the follow-up" \
  "$(grep -c '^issue close 100 .*ehto b.*#555' "$GH_CALLS")" "1"

reset
review "epic-attention" 1 findings o/r#1 o/r#2
doc "$(child 1 closed)
$(child 2 closed)" ""
GH_CREATE_FAIL=1; export GH_CREATE_FAIL
tick; tick; tick
check "W2 follow-up write fails => epic not closed" "$(closes 100)" "0"
GH_CREATE_FAIL=0; GH_FOLLOWUPS='[{"number":556,"id":1,"body":"<!-- run-issues:epic-followup epic=100 round=1 -->"}]'
export GH_CREATE_FAIL GH_FOLLOWUPS
tick
check "W2 an existing follow-up is reused, not made again" "$(count "$GH_CALLS" 'POST repos/o/r/issues')" "2"
check "W2 retried close names the existing follow-up" "$(grep -c '^issue close 100 .*#556' "$GH_CALLS")" "1"

reset
review "epic-attention" 3 findings o/r#1 o/r#2; with_block 3
doc "$(child 1 closed)
$(child 2 closed)" ""
tick; tick; tick
check "W3 findings at the round cap => closed with a follow-up" "$(closes 100) $(count "$GH_CALLS" 'POST repos/o/r/issues')" "1 1"

reset
review "epic-keep-open" 1 criteria_met o/r#1 o/r#2
doc "$(child 1 closed)
$(child 2 closed)" ""
tick; tick; tick
check "W4 epic-keep-open => no close even on met criteria" "$(closes 100)" "0"
check "W4 the off state logged once" "$(count_kind valvonta_sulku_pois)" "1"

# #540: the round state the poller and epic-review.sh act on, for the epic JSON
# the supervision reads, and the current child set.
round_state_of() { # <ref>...
  local f; f="$(mktemp "$TMPDIR/rs.XXXXXX")"; printf '%s' "$GH_EPIC_VIEW_JSON" > "$f"
  bash -c '. "$1/lib/epic.sh"; set +e; epic_review_round_state "$2" "$3"' _ "$HERE/.." "$f" "$(fp_of "$@")"
  rm -f "$f"
}

# V7 (#540): round 1 met for {#1,#2}; #3 was added and closed => the gate waits
# (stale) AND the round state names round 2 due — a review is coming, not a dead
# end. Round 2 met for the new set => the supervision closes the epic.
reset
review "" 1 criteria_met o/r#1 o/r#2
REVIEW_JSON_R1="$GH_EPIC_VIEW_JSON"
doc "$(child 1 closed)
$(child 2 closed)
$(child 3 closed)" ""
tick; tick
check "V7 met for the old set => no close" "$(closes 100)" "0"
check "V7 the round state names round 2 due" "$(round_state_of o/r#1 o/r#2 o/r#3)" "due 2"
check "V7 no capped line while a round is due" "$(count_kind valvonta_katselmus_kierrokset_taynna)" "0"
review "" 2 criteria_met o/r#1 o/r#2 o/r#3
GH_EPIC_VIEW_JSON="$(jq -c --argjson r1 "$REVIEW_JSON_R1" '.comments = $r1.comments + .comments' <<<"$GH_EPIC_VIEW_JSON")"
export GH_EPIC_VIEW_JSON
tick
check "V7 round 2 met for the new set => closed" "$(closes 100)" "1"

# V8 (#540): the same at the round cap (ROUNDS=1) => no round can run, so the
# wait is a huomio (the notifier sends it), logged once over two ticks.
reset
review "" 1 criteria_met o/r#1 o/r#2
doc "$(child 1 closed)
$(child 2 closed)
$(child 3 closed)" ""
export RUN_ISSUES_EPIC_REVIEW_ROUNDS=1
tick; tick; tick
check "V8 cap full, set changed => no close" "$(closes 100)" "0"
check "V8 capped logged exactly once" "$(count_kind valvonta_katselmus_kierrokset_taynna)" "1"
check "V8 the capped line is huomio" \
  "$(jq -r 'select(.laji == "valvonta_katselmus_kierrokset_taynna") | .luokka' "$LOG")" "huomio"
check "V8 no eteneminen waiting line instead" "$(count_kind valvonta_odottaa_katselmusta)" "0"
unset RUN_ISSUES_EPIC_REVIEW_ROUNDS

reset
review "" 1 criteria_met o/r#1
GH_EPIC_VIEW_FAIL=1; export GH_EPIC_VIEW_FAIL
doc "$(child 1 closed)" ""
tick; tick; tick
check "V5 unreadable epic => no close" "$(closes 100)" "0"
check "V5 unreadable epic => no waiting line" "$(count_kind valvonta_odottaa_katselmusta)" "0"
check "V5 unreadable epic => no findings line" "$(count_kind valvonta_katselmus_loydoksia)" "0"
GH_EPIC_VIEW_FAIL=0; export GH_EPIC_VIEW_FAIL
tick
check "V5 readable again => closed" "$(closes 100)" "1"

reset
doc "$(child 1 closed)" ""
tick; tick
check "V6 waiting logged" "$(count_kind valvonta_odottaa_katselmusta)" "1"
STUB_RC=1; export STUB_RC; tick
check "V6 a read failure clears the remembered wait" "$(jq -r '.close_wait // "none"' "$SUP")" "none"
STUB_RC=0; export STUB_RC
tick; tick
check "V6 a new wait after the streak broke is logged again" "$(count_kind valvonta_odottaa_katselmusta)" "2"

# ---------------------------------------------------------------------------
echo "== C: child close from the two-tick observation"
reset
PR=https://github.com/o/r/pull/7
doc "$(child 1 open)
$(child 2 open)" "$(run 1 merged pr_not_open '' "$PR" NOT_OPEN)"
tick
check "C1 one tick of mergetty_issue_auki => no child close" "$(closes 1)" "0"
tick
check "C2 two consecutive ticks => child closed" "$(closes 1)" "1"
check "C2 close targets the child's repo" "$(count "$GH_CALLS" '^issue close 1 --repo o/r --reason completed')" "1"
check "C2 logged as peruttava" \
  "$(jq -r 'select(.laji == "valvonta_sulje_lapsi") | "\(.lapsi)/\(.tiedot.peruttavuus)/\(.tiedot.pr_url)"' "$LOG")" \
  "1/peruttava/$PR"
tick
check "C3 idempotent: no second close" "$(closes 1)" "1"
check "C3 child 2 untouched" "$(closes 2)" "0"

# ---------------------------------------------------------------------------
echo "== R: restart of a stalled run"
reset
doc "$(child 1 open)
$(child 2 open)
$(child 3 open)" "$(run 1 blocked blocked stalled_in_S8_Implementer '' '')
$(run 2 blocked blocked dependency_missing '' '')
$(run 3 blocked blocked stalled_in_S9_Evolution '' '' run-3 false)"
tick
check "R1 one tick of ajo_jumissa => no restart" "$(cleanups 1)" "0"
tick
check "R2 stalled_in_* on two ticks => cleanup-run.sh once" "$(cleanups 1)" "1"
check "R2 cleanup gets repo, remote and --yes" \
  "$(count "$CLEANUP_CALLS" "^--repo $REPO_PATH --issue 1 --remote origin --yes")" "1"
check "R2 logged as peruttava with the run id" \
  "$(jq -r 'select(.laji == "valvonta_kaynnista_uudelleen") | "\(.tiedot.peruttavuus)/\(.tiedot.run_id)"' "$LOG")" \
  "peruttava/run-1"
tick
check "R3 once per run id" "$(cleanups 1)" "1"
check "R4 other blocked reason => not restarted" "$(cleanups 2)" "0"
check "R5 another machine's run => not restarted" "$(cleanups 3)" "0"
# A new run of the same child stalls again: a fresh run id restarts once more.
doc "$(child 1 open)" "$(run 1 blocked blocked stalled_in_S8_Implementer '' '' run-1b)"
tick
check "R6 a new run id restarts again" "$(cleanups 1)" "2"
doc "$(child 1 open)" "$(run 1 blocked blocked stalled_in_S8_Implementer '' '' run-1c)"
tick
check "R7 restart cap per child" "$(cleanups 1)" "2"

# ---------------------------------------------------------------------------
echo "== F: failed action logged once, retried"
reset
review "" 1 criteria_met o/r#1
GH_CLOSE_RC=1; export GH_CLOSE_RC
doc "$(child 1 closed)" ""
tick; tick; tick
check "F1 failing close retried each tick" "$(closes 100)" "2"
check "F1 failure logged once" "$(count_kind valvonta_toimi_epaonnistui)" "1"
check "F1 failure carries peruttavuus" \
  "$(jq -r 'select(.laji == "valvonta_toimi_epaonnistui") | .tiedot.peruttavuus' "$LOG")" "peruuttamaton"
GH_CLOSE_RC=0; export GH_CLOSE_RC
tick
check "F2 succeeds on retry" "$(count_kind valvonta_sulje_epic)" "1"

# ---------------------------------------------------------------------------
echo "== K: label removed resets the streak"
reset
review "" 1 criteria_met o/r#1
doc "$(child 1 closed)" ""
tick
doc "$(child 1 closed)" "" false
tick
check "K1 label gone => streak 0" "$(jq -r '.done_streak' "$SUP")" "0"
doc "$(child 1 closed)" ""
tick
check "K2 label back: one read is not enough" "$(closes 100)" "0"
tick
check "K3 two reads with the label => close" "$(closes 100)" "1"

# ---------------------------------------------------------------------------
echo "== U: unsupervised epic is untouched"
U_DOCS=("$(child 1 open)|$(run 1 merged pr_not_open '' "$PR" NOT_OPEN)"
        "$(child 1 open)|$(run 1 merged pr_not_open '' "$PR" NOT_OPEN)"
        "$(child 1 closed)|$(run 1 merged pr_not_open '' "$PR" NOT_OPEN)"
        "$(child 1 closed)|"
        "$(child 1 closed)|")
u_ticks() {
  local d
  for d in "${U_DOCS[@]}"; do
    doc "${d%%|*}" "${d#*|}" false
    tick
  done
}
reset
u_ticks
check "U1 zero close calls" "$(count "$GH_CALLS" '^issue close')" "0"
check "U1 zero event reads" "$(count "$GH_CALLS" '/events')" "0"
check "U1 zero cleanup calls" "$(count "$CLEANUP_CALLS" .)" "0"
check "U1 no supervision file" "$([ -e "$SUP" ] && echo yes || echo no)" "no"
check "U1 no lock left or made" "$(ls "$RUN_ISSUES_LOCK_ROOT" 2>/dev/null | grep -c .)" "0"
WITH_LOG="$(jq -c 'del(.ts)' "$LOG")"; WITH_STATE="$(cat "$(epic_log_state_path o/r 100)")"
reset
( _epic_log_supervise() { :; }; u_ticks )
WITHOUT_LOG="$(jq -c 'del(.ts)' "$LOG")"; WITHOUT_STATE="$(cat "$(epic_log_state_path o/r 100)")"
check "U2 log identical to a run without the module" "$([ "$WITH_LOG" = "$WITHOUT_LOG" ] && echo same || echo differs)" "same"
check "U2 state identical byte for byte" "$([ "$WITH_STATE" = "$WITHOUT_STATE" ] && echo same || echo differs)" "same"

# ---------------------------------------------------------------------------
echo "== S: the runner never writes the label"
if grep -rnE '(labels_add|add-label|issue_add_label)[^#]*(supervised|SUPERVISED_LABEL)' \
     "$HERE/.." --include='*.sh' 2>/dev/null | grep -v '/tests/' | grep -q .; then
  fail "S1 a label write names the supervised label"
else
  pass "S1 no label write names the supervised label"
fi

echo "----------------------------------------"
if [ "$FAIL" -eq 0 ]; then echo "epic-supervise: PASS"; else echo "epic-supervise: FAILURES"; fi
[ "$FAIL" -eq 0 ]
