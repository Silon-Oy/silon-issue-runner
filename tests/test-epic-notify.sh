#!/usr/bin/env bash
# test-epic-notify.sh — notifications from the epic event log (issue #509).
#
# Pins lib/epic-notify.sh with the log written through epic_log_append and the
# notification command replaced by a stub that records each stdin it gets:
#
#   A  not configured: the stub is never run, the status file and
#      status.sh --json say configured:false
#   B  backlog logged before the first configured tick is never sent
#   C  one huomio event = one notification over two ticks; a restart (the
#      in-process state gone, only files left) repeats nothing
#   D  eteneminen / runnerin_poikkeama events are not sent
#   E  a failing command (rc 1) leaves the event pending and it is sent exactly
#      once on the next good tick; the cursor never passes an unsent event
#   F  a command that outlives RUN_ISSUES_EPIC_NOTIFY_TIMEOUT is cut and the
#      event stays pending
#   G  payload: epic, tapahtuma, tarvitaan, linkki, ilmoitus_id; a log field
#      outside the allowlist never reaches stdin
#   H  epic_valmis + a later absent state = ONE final notification (tyyppi loppu)
#   I  an epic first seen already absent gets no closure notification;
#      absent without epic_valmis gets one
#   J  no timeout binary on PATH: nothing is sent, the event stays pending
#   K  status.sh --json reports runner.epic_notify from the status file
#   L  supervised epic (issue #544): epic_valmis sends nothing and leaves
#      final_sent false; review findings go as one huomio; valvonta_sulje_epic
#      + a later absent = ONE final from the closure; a human close of a
#      supervised epic (no valvonta_sulje_epic) = ONE final from absent
#   M  supervised, the #540 path (a child added after a done round, a new
#      round, then the close): ONE final, from valvonta_sulje_epic
#   N  log and notifications enabled on the same tick (issue #545): an epic
#      whose children are all closed yields no epic_valmis and no send, and a
#      line stamped in the tick's own second is not sent either (the baseline
#      is a seq cursor, not a timestamp); a later completion sends ONE loppu;
#      an epic first logged after the baseline is sent from its first event;
#      re-enabling starts a new baseline
#   O  automatic close on (the default, #546): an unsupervised epic's
#      epic_valmis sends nothing; findings converted to children and a new
#      round send nothing final; ONE final from epic_automaattisulku (+ absent);
#      H and N2 pin RUN_ISSUES_EPIC_AUTO_CLOSE=0 (a human closes the epic)
#
# Plain bash, no network. Run: bash tests/test-epic-notify.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

WORK="$(mktemp -d -t epic-notify-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"
export RUN_ISSUES_LOG_DIR="$WORK/logs"
unset RUN_ISSUES_EPIC_NOTIFY_CMD RUN_ISSUES_EPIC_NOTIFY_TIMEOUT

# shellcheck source=../lib/epic-notify.sh
. "$ROOT/lib/epic-notify.sh"
set +e

if [ -z "$(_epic_log_timeout_bin)" ]; then
  echo "SKIP: no GNU timeout binary (timeout/gtimeout)"
  exit 0
fi

FAIL=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

# The stub: each run appends its stdin (one JSON line) to $SENT; STUB_RC sets
# the exit code, STUB_SLEEP a delay before reading.
export SENT="$WORK/sent.jsonl" STUB_RC=0 STUB_SLEEP=0
STUB="$WORK/notify-stub.sh"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
[ "${STUB_SLEEP:-0}" -gt 0 ] && sleep "$STUB_SLEEP"
cat >> "$SENT"
exit "${STUB_RC:-0}"
EOF
chmod +x "$STUB"
CMD="$STUB"

sent_count() { if [ -f "$SENT" ]; then grep -c . "$SENT"; else echo 0; fi; }
status_field() { jq -r ".$1" "$(epic_notify_status_path)"; }
reset() { rm -rf "$RUN_ISSUES_LOG_DIR" "$SENT"; STUB_RC=0; STUB_SLEEP=0; }
# tick [cmd] — one notifier tick in a subshell (a fresh process, like the poller).
tick() { ( RUN_ISSUES_EPIC_NOTIFY_CMD="${1-$CMD}"; export RUN_ISSUES_EPIC_NOTIFY_CMD; epic_notify_tick >/dev/null ); }
# Make the first tick's baseline strictly earlier than events logged after it.
baseline() { tick; sleep 1; }
ev() {
  epic_log_append o/r 100 "$(jq -nc --arg l "$1" --arg c "$2" --argjson n "${3:-null}" \
    '{laji: $l, luokka: $c, lapsi: $n, viesti: "v \($l)",
      tiedot: {lapsi_repo: "o/r2", pr_url: "https://github.com/o/r2/pull/7", syy: "blocked"}}')"
}
mark_absent() {
  local sf; sf="$(epic_log_state_path o/r 100)"
  _epic_log_write_state "$sf" '{"v":1,"owner_repo":"o/r","epic":100,"absent":true}'
}
mark_present() {
  local sf; sf="$(epic_log_state_path o/r 100)"
  _epic_log_write_state "$sf" '{"v":1,"owner_repo":"o/r","epic":100,"absent":false}'
}

# --- A: not configured -------------------------------------------------------
reset
ev ajo_kysyy huomio 5
tick ""
check "A unconfigured: stub not run" "$(sent_count)" "0"
check "A status configured:false" "$(status_field configured)" "false"
check "A no cursor written" "$(find "$(epic_log_dir)" -name '*.notify.json' | grep -c .)" "0"

# --- B: backlog before enabling is not sent ----------------------------------
reset
ev ajo_kysyy huomio 5
sleep 1
tick
check "B backlog not sent" "$(sent_count)" "0"
check "B status configured:true" "$(status_field configured)" "true"
check "B enabled_since recorded" "$( [ -n "$(status_field enabled_since)" ] && [ "$(status_field enabled_since)" != null ] && echo y)" "y"
# Re-enabling after a disable starts a new baseline.
tick ""
check "B disable clears enabled_since" "$(status_field enabled_since)" "null"

# --- C: one per event, idempotent over ticks and restarts --------------------
reset
mark_present
baseline
ev ajo_kysyy huomio 5
tick
tick
check "C two ticks -> one send" "$(sent_count)" "1"
# "Restart": a new process with only the files left (tick already runs in a
# fresh subshell; run it once more through a separate bash too).
RUN_ISSUES_EPIC_NOTIFY_CMD="$CMD" bash -c ". '$ROOT/lib/epic-notify.sh'; epic_notify_tick" >/dev/null
check "C restart -> no repeat" "$(sent_count)" "1"

# --- D: other classes are not sent -------------------------------------------
ev lapsi_poimittu eteneminen 6
ev mergetty_issue_auki runnerin_poikkeama 6
tick
check "D eteneminen/runnerin_poikkeama not sent" "$(sent_count)" "1"
check "D cursor moved past them" "$(jq -r .seq "$(_epic_notify_cursor_path "$(epic_log_path o/r 100)")")" "3"

# --- E: failure is retried exactly once --------------------------------------
reset
mark_present
baseline
ev ajo_jumissa huomio 5
ev merge_odottaa huomio 6
STUB_RC=1 tick
check "E failed send attempted once" "$(sent_count)" "1"
check "E pending counts both events" "$(status_field pending)" "2"
check "E last_error set" "$(status_field last_error | grep -c 'rc 1')" "1"
check "E cursor did not move" "$(jq -r .seq "$(_epic_notify_cursor_path "$(epic_log_path o/r 100)")")" "0"
rm -f "$SENT"
tick
tick
check "E retried: each event once" "$(jq -r '.tapahtuma.laji' "$SENT" | tr '\n' ' ')" "ajo_jumissa merge_odottaa "
check "E pending back to 0" "$(status_field pending)" "0"

# --- F: timeout --------------------------------------------------------------
reset
mark_present
baseline
ev ajo_kysyy huomio 5
start=$(date +%s)
( RUN_ISSUES_EPIC_NOTIFY_TIMEOUT=1 STUB_SLEEP=20 tick )
dur=$(( $(date +%s) - start ))
check "F slow command cut within the bound" "$( [ "$dur" -lt 15 ] && echo y)" "y"
check "F event stays pending" "$(status_field pending)" "1"
check "F last_error names the timeout" "$(status_field last_error | grep -c 'timed out')" "1"
check "F nothing recorded by the cut command" "$(sent_count)" "0"
tick
check "F sent on the next good tick" "$(sent_count)" "1"

# --- G: payload -------------------------------------------------------------
P="$(head -n 1 "$SENT")"
check "G payload fields" "$(jq -e '.epic.numero == 100 and .epic.repo == "o/r" and .tapahtuma.laji == "ajo_kysyy"
  and (.tarvitaan | length > 0) and (.linkki | startswith("https://github.com/"))
  and .tyyppi == "huomio" and .ilmoitus_id == "o/r#100:1"' <<<"$P" >/dev/null && echo y)" "y"
check "G child link uses the child's repo" "$(jq -r .linkki <<<"$P")" "https://github.com/o/r2/issues/5"
check "G top-level keys are the named set" "$(jq -r 'keys | join(",")' <<<"$P")" \
  "epic,ilmoitus_id,linkki,tapahtuma,tarvitaan,tyyppi,v"
check "G tapahtuma keys are the named set (no tiedot)" "$(jq -r '.tapahtuma | keys | join(",")' <<<"$P")" \
  "laji,lapsi,luokka,seq,ts,viesti"
# A merge_odottaa notification links the PR.
reset; mark_present; baseline; ev merge_odottaa huomio 6; tick
check "G merge_odottaa links the PR" "$(jq -r .linkki "$SENT")" "https://github.com/o/r2/pull/7"

# --- H: valmis then closure = one final ---------------------------------------
# A human closes the epic: the automatic close (#546) is off.
export RUN_ISSUES_EPIC_AUTO_CLOSE=0
reset
mark_present
baseline
ev epic_valmis eteneminen
tick
check "H human close: epic_valmis is the final" "$(jq -r '.tyyppi + " " + .tapahtuma.laji' "$SENT")" "loppu epic_valmis"
mark_absent
tick
tick
check "H one final notification" "$(sent_count)" "1"
check "H final is tyyppi loppu" "$(jq -r '.tyyppi + " " + .ilmoitus_id' "$SENT")" "loppu o/r#100:loppu"
unset RUN_ISSUES_EPIC_AUTO_CLOSE

# --- I: closure without valmis; first sight absent ----------------------------
reset
mark_present
baseline
mark_absent
tick
check "I absent without valmis: one closure" "$(jq -r '.tyyppi + " " + .tapahtuma.laji' "$SENT")" "loppu epic_suljettu"
tick
check "I closure not repeated" "$(sent_count)" "1"
reset
mark_absent
tick
check "I first seen absent: no closure" "$(sent_count)" "0"

# --- J: no timeout binary -----------------------------------------------------
reset
mark_present
baseline
ev ajo_kysyy huomio 5
NOTB="$WORK/notb"; mkdir -p "$NOTB"
for b in jq bash date mktemp mv rm mkdir cat dirname head grep printf sleep; do
  p="$(command -v "$b" 2>/dev/null)"; case "$p" in /*) ln -sf "$p" "$NOTB/$b" ;; esac
done
( PATH="$NOTB"; RUN_ISSUES_EPIC_NOTIFY_CMD="$CMD" epic_notify_tick >/dev/null )
check "J no timeout binary: nothing sent" "$(sent_count)" "0"
check "J last_error names the missing binary" "$(status_field last_error | grep -c 'timeout')" "1"
tick
check "J sent once a binary is back" "$(sent_count)" "1"

# --- K: status.sh reports the notifier ---------------------------------------
reset
REPO="$WORK/repo"; mkdir -p "$REPO/.claude/run-issues"
WL="$WORK/watchlist.json"
jq -n --arg p "$REPO" '{repos: [{path: $p, labels: ["auto-run"], remotes: ["origin"]}]}' > "$WL"
st() { RUN_ISSUES_WATCHLIST="$WL" bash "$ROOT/status.sh" --json 2>/dev/null; }
check "K no status file: epic_notify null" "$(st | jq -r '.runner.epic_notify')" "null"
tick ""
check "K unconfigured visible in status" "$(st | jq -r '.runner.epic_notify.configured')" "false"
mark_present; baseline; ev ajo_kysyy huomio 5; STUB_RC=1 tick
check "K pending visible in status" "$(st | jq -c '.runner.epic_notify | {configured, pending}')" \
  '{"configured":true,"pending":1}'

# --- L: supervised epic ends on its closure (issue #544) ----------------------
# Supervised = the supervision state file exists (epic_ends_on_close); written
# directly so lib/epic-supervise.sh need not be loaded.
supervise() { mkdir -p "$(epic_log_dir)"; printf '{"v":1}' > "$(epic_supervise_state_path o/r 100)"; }
cursor_final() { jq -r '.final_sent' "$(_epic_notify_cursor_path "$(epic_log_path o/r 100)")"; }
loppu_count() { if [ -f "$SENT" ]; then jq -s '[.[] | select(.tyyppi == "loppu")] | length' "$SENT"; else echo 0; fi; }
reset
mark_present
supervise
baseline
ev epic_valmis eteneminen
tick
check "L supervised epic_valmis: nothing sent" "$(sent_count)" "0"
check "L supervised epic_valmis: final_sent stays false" "$(cursor_final)" "false"
ev valvonta_katselmus_loydoksia huomio
tick
check "L review findings: one huomio" "$(jq -r '.tyyppi + " " + .tapahtuma.laji' "$SENT")" "huomio valvonta_katselmus_loydoksia"
check "L no final before the close" "$(loppu_count)" "0"
ev valvonta_sulje_epic eteneminen
tick
mark_absent
tick
tick
check "L close + absent: one final" "$(loppu_count)" "1"
check "L the final is the supervision close" \
  "$(jq -s -r '[.[] | select(.tyyppi == "loppu")][0] | .tapahtuma.laji + " " + .ilmoitus_id' "$SENT")" \
  "valvonta_sulje_epic o/r#100:loppu"
check "L two notifications in all" "$(sent_count)" "2"
# A human closes a supervised epic: the closure (absent) is its one final.
reset
mark_present
supervise
baseline
ev epic_valmis eteneminen
tick
mark_absent
tick
tick
check "L human close of supervised: one final from absent" \
  "$(jq -r '.tyyppi + " " + .tapahtuma.laji' "$SENT")" "loppu epic_suljettu"
check "L human close of supervised: not repeated" "$(sent_count)" "1"

# --- M: #540 path — child added after a done round, then the close ------------
reset
mark_present
supervise
baseline
ev epic_valmis eteneminen
tick
ev lapsi_poimittu eteneminen 7
tick
ev lapsi_suljettu eteneminen 7
ev epic_valmis eteneminen
tick
check "M no final before the close" "$(sent_count)" "0"
ev valvonta_sulje_epic eteneminen
tick
mark_absent
tick
check "M one final" "$(sent_count)" "1"
check "M the final is the supervision close" "$(jq -r '.tyyppi + " " + .tapahtuma.laji' "$SENT")" \
  "loppu valvonta_sulje_epic"

# --- N: log + notifications enabled on the same tick (#545) ------------------
reset
# epic_log_tick reads status.sh through this stub; a baseline has no
# transitions, so gh is never needed, and a failing gh shim keeps it that way.
export STATUS_DOC="$WORK/status-doc.json"
printf '#!/usr/bin/env bash\ncat "$STATUS_DOC"\n' > "$WORK/status-stub.sh"
chmod +x "$WORK/status-stub.sh"
mkdir -p "$WORK/nogh"; printf '#!/usr/bin/env bash\nexit 1\n' > "$WORK/nogh/gh"; chmod +x "$WORK/nogh/gh"
# status_doc <epic> <child-state>... — one epic of o/r, children numbered 1..n.
status_doc() {
  local epic="$1"; shift
  jq -nc --argjson e "$epic" '
    {schema_version: 1, enrichment: {repos_failed: []}, runs: [],
     epics: [{repo_slug: "r", epic_number: $e, epic_title: "E",
              epic_url: "https://github.com/o/r/issues/\($e)", source: "sub_issues",
              sub_issues: [$ARGS.positional | to_entries[]
                | {number: (.key + 1), state: .value, repo: "o/r", repo_slug: "r", labels: []}]}]}' \
    --args "$@" > "$STATUS_DOC"
}
log_tick() { ( PATH="$WORK/nogh:$PATH" RUN_ISSUES_EPIC_LOG_STATUS_CMD="$WORK/status-stub.sh" epic_log_tick >/dev/null 2>&1 ); }
# raw_line <epic> <laji> <luokka> <ts> — a log line stamped with a chosen time.
raw_line() {
  local lf last; lf="$(epic_log_path o/r "$1")"
  last="$(jq -s 'map(.seq) | max // 0' "$lf" 2>/dev/null)"; [ -n "$last" ] || last=0
  jq -nc --argjson e "$1" --arg l "$2" --arg c "$3" --arg ts "$4" --argjson s "$((last + 1))" \
    '{seq: $s, ts: $ts, laji: $l, luokka: $c, epic: $e, repo: "o/r", lapsi: null,
      viesti: "v \($l)", tiedot: {}}' >> "$lf"
}
valmis_lines() { jq -c 'select(.laji == "epic_valmis")' "$(epic_log_path o/r 100)" 2>/dev/null | grep -c .; }

status_doc 100 closed closed
log_tick
check "N1 state file written by the log tick" "$(jq -r .done "$(epic_log_state_path o/r 100)")" "true"
check "N1 complete at the first log tick: no epic_valmis" "$(valmis_lines)" "0"
# Another writer (epic-review.sh) logged in the same second as the notifier's
# first tick. A time not earlier than any `enabled_since` stands for "the same
# second": the old `ts >= since` rule sent these, the seq baseline cannot.
raw_line 100 katselmus_tulos huomio "2099-01-01T00:00:00Z"
raw_line 100 epic_valmis eteneminen "2099-01-01T00:00:00Z"
tick
check "N1 first notify tick sends nothing" "$(sent_count)" "0"
check "N1 cursor at the log's last seq" \
  "$(jq -r .seq "$(_epic_notify_cursor_path "$(epic_log_path o/r 100)")")" "2"
tick
check "N1 a second tick sends nothing either" "$(sent_count)" "0"
check "N1 enabled_since stored" "$( [ "$(status_field enabled_since)" != null ] && echo y)" "y"

# A child closes after the first tick: one epic_valmis, one loppu (a human
# closes the epic: the automatic close is off).
export RUN_ISSUES_EPIC_AUTO_CLOSE=0
reset
status_doc 100 open closed
log_tick
tick
status_doc 100 closed closed
log_tick
tick
tick
check "N2 completion after the baseline: one epic_valmis" "$(valmis_lines)" "1"
check "N2 one loppu notification" \
  "$(jq -r 'select(.tyyppi == "loppu") | .tapahtuma.laji' "$SENT" 2>/dev/null)" "epic_valmis"
unset RUN_ISSUES_EPIC_AUTO_CLOSE

# An epic first logged after the baseline: its first huomio is sent.
reset
mark_present
tick
epic_log_append o/r 200 '{"laji":"haku_epaonnistui","luokka":"huomio","lapsi":null,"viesti":"v","tiedot":{}}'
tick
check "N3 new epic after the baseline: first huomio sent" \
  "$(jq -r '.tyyppi + " " + .ilmoitus_id' "$SENT" 2>/dev/null)" "huomio o/r#200:1"

# Re-enabling: what was logged while disabled is not sent.
reset
mark_present
tick
tick ""
ev ajo_kysyy huomio 5
tick
check "N4 re-enable: logged while disabled not sent" "$(sent_count)" "0"
ev ajo_kysyy huomio 6
tick
check "N4 after re-enable: the next event is sent" "$(sent_count)" "1"

# --- O: the runner's automatic close ends an unsupervised epic (#546) -------
# Default (RUN_ISSUES_EPIC_AUTO_CLOSE unset = on): epic_valmis is not the end,
# findings become children after it, and the ONE final is epic_automaattisulku.
reset
mark_present
baseline
ev epic_valmis eteneminen
tick
check "O auto-close: epic_valmis sends nothing" "$(sent_count)" "0"
check "O auto-close: final_sent stays false" "$(cursor_final)" "false"
ev epic_loydokset_lapsiksi eteneminen
ev lapsi_suljettu eteneminen 7
ev epic_valmis eteneminen
tick
check "O findings round: still no final" "$(sent_count)" "0"
ev epic_jatkoissue huomio
ev epic_automaattisulku eteneminen
tick
mark_absent
tick
tick
check "O the follow-up issue is one huomio" "$(jq -s -r '[.[] | select(.tyyppi == "huomio")] | length' "$SENT")" "1"
check "O one final" "$(loppu_count)" "1"
check "O the final is the automatic close" \
  "$(jq -s -r '[.[] | select(.tyyppi == "loppu")][0] | .tapahtuma.laji' "$SENT")" "epic_automaattisulku"
# RUN_ISSUES_EPIC_AUTO_CLOSE=0 restores epic_valmis as the end (H, N2).
check "O ends_on_close: default on" "$(epic_ends_on_close o/r 999 && echo close || echo valmis)" "close"
check "O ends_on_close: =0 off" "$(RUN_ISSUES_EPIC_AUTO_CLOSE=0 epic_ends_on_close o/r 999 && echo close || echo valmis)" "valmis"
check "O ends_on_close: alias =0 off" \
  "$(RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET=0 epic_ends_on_close o/r 999 && echo close || echo valmis)" "valmis"

if [ "$FAIL" -ne 0 ]; then
  echo "test-epic-notify: FAILED"
  exit 1
fi
echo "test-epic-notify: all passed"
exit 0
