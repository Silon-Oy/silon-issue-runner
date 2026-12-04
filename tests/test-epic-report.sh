#!/usr/bin/env bash
# test-epic-report.sh — the supervision report of a closed supervised epic and
# the runner-anomaly issues (issue #510).
#
#   M  the metrics from an example log: total duration, the per-PR wait from
#      merge-ready to merge (and "not measured" without a start), automatic
#      actions per reversibility class, the anomaly list
#   C  the class set: the report knows exactly the action table's classes
#      (#530) — every one at 0 without actions, an invented one never counted,
#      the critical deploy's lines counted by their class
#   I  human interventions from GitHub events and comments: answers to an
#      awaiting-answer marker, hand closes, label changes — Bots, the claim
#      label, a commit close and the supervisor's own close are not counted
#   P  the comment: one marker, the five metrics, named fields only (a secret
#      tiedot field never reaches it)
#   O  once: a second tick posts nothing; an existing marker => no post
#   F  fail-closed: a failed read, an unreadable log, an unidentified actor =>
#      nothing written, the state stays pending
#   G  trigger: only a confirmed CLOSED supervised epic; a removed label or an
#      unsupervised epic gets no report
#   A  anomaly issues: only the runner-anomaly label (never a pickup label or an
#      assignee), one per fingerprint, none without RUN_ISSUES_RUNNER_DEFECT_REPO,
#      none after a failed index
#
# Plain bash, no network. Run: bash tests/test-epic-report.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

WORK="$(mktemp -d -t epic-report-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"
export RUN_ISSUES_LOG_DIR="$WORK/logs"
export RUN_ISSUES_LOCK_ROOT="$WORK/locks"
export TMPDIR="$WORK/tmp"; mkdir -p "$TMPDIR"
unset RUN_ISSUES_GITHUB_APP_ID RUN_ISSUES_GITHUB_APP_INSTALLATION_ID RUN_ISSUES_GITHUB_APP_PRIVATE_KEY_PATH
unset RUN_ISSUES_RUNNER_DEFECT_REPO

# shellcheck source=../lib/epic-log.sh
. "$HERE/../lib/epic-log.sh"
# shellcheck source=../lib/epic-report.sh
. "$HERE/../lib/epic-report.sh"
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
export STUB_FILE="$WORK/status.json"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
cat "$STUB_FILE" 2>/dev/null
EOF
chmod +x "$STUB"
export RUN_ISSUES_EPIC_LOG_STATUS_CMD="$STUB"

# --- gh shim ------------------------------------------------------------------
# Data lives in $GHD:
#   ev-<n>.json / co-<n>.json   events / comments of issue <n> ([] when missing);
#                               fail-ev-<n> / fail-co-<n> make the read fail
#   perm-<login>                the collaborator permission (missing = failure)
#   issue-<n>                   `issue view` answer (post-jq TSV, %b escapes)
#   defect-index.json           the runner repo's runner-anomaly issues;
#                               fail-index makes the listing fail
# Writes: every call is appended to $GH_CALLS; a posted comment's --input file is
# copied to $GHD/post-<k>.json; an issue create appends its args to $GHD/creates.
mkdir -p "$WORK/bin"
export GHD="$WORK/gh" GH_CALLS="$WORK/gh-calls"
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
all="$*"
if [ "$1 $2" = "issue view" ]; then
  f="$GHD/issue-$3"; [ -f "$f" ] || exit 1
  printf '%b\n' "$(cat "$f")"; exit 0
fi
[ "$1" = "api" ] || exit 1
shift
method=GET; path=""; input=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --method) method="$2"; shift 2 ;;
    --input) input="$2"; shift 2 ;;
    -f|-F|--jq) shift 2 ;;
    --paginate) shift ;;
    *) [ -z "$path" ] && path="$1"; shift ;;
  esac
done
case "$method $path" in
  "POST "*/issues/*/comments)
    k=$(( $(ls "$GHD"/post-*.json 2>/dev/null | grep -c .) + 1 ))
    cp "$input" "$GHD/post-$k.json"; echo '{}'; exit 0 ;;
  "POST "*/labels) echo '{}'; exit 0 ;;
  "POST "*/issues)
    { printf '%s' "$all" | tr '\n' ' '; echo; } >> "$GHD/creates"
    n=$(( 900 + $(grep -c . "$GHD/creates") ))
    echo "{\"number\": $n, \"assignees\": []}"; exit 0 ;;
  "GET "*"/issues?labels="*)
    [ -f "$GHD/fail-index" ] && exit 1
    cat "$GHD/defect-index.json" 2>/dev/null || echo '[]'; exit 0 ;;
  "GET "*/issues/*/events*)
    n="${path#*/issues/}"; n="${n%%/*}"
    [ -f "$GHD/fail-ev-$n" ] && exit 1
    cat "$GHD/ev-$n.json" 2>/dev/null || echo '[]'; exit 0 ;;
  "GET "*/issues/*/comments*)
    n="${path#*/issues/}"; n="${n%%/*}"
    [ -f "$GHD/fail-co-$n" ] && exit 1
    cat "$GHD/co-$n.json" 2>/dev/null || echo '[]'; exit 0 ;;
  "GET "*/collaborators/*/permission)
    l="${path#*/collaborators/}"; l="${l%%/*}"
    [ -f "$GHD/perm-$l" ] || exit 1
    cat "$GHD/perm-$l"; exit 0 ;;
esac
exit 1
EOF
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

LOG="$(epic_log_path o/r 100)"
STATE="$(epic_log_state_path o/r 100)"
SUP="$(epic_supervise_state_path o/r 100)"
CLOSED_AT="2026-12-02T03:04:00Z"

# on_close [<partial>] — the report entry as epic-log.sh calls it, with the
# defect repo from the environment the test sets.
on_close() { epic_report_on_close o/r 100 "$TB" "${1:-0}" "${RUN_ISSUES_RUNNER_DEFECT_REPO:-}"; }
posts() { ls "$GHD"/post-*.json 2>/dev/null | grep -c .; }
post_body() { jq -r '.body' "$GHD/post-${1:-1}.json"; }
creates() { if [ -f "$GHD/creates" ]; then grep -c . "$GHD/creates"; else echo 0; fi; }
calls_matching() { if [ -f "$GH_CALLS" ]; then grep -c -- "$1" "$GH_CALLS"; else echo 0; fi; }

# line <seq> <ts> <laji> <luokka> <lapsi|null> <viesti> <tiedot-json>
line() {
  jq -nc --argjson seq "$1" --arg ts "$2" --arg laji "$3" --arg luokka "$4" \
    --argjson lapsi "$5" --arg viesti "$6" --argjson tiedot "$7" '
    {seq: $seq, ts: $ts, v: 1, taso: "info", viesti: $viesti, laji: $laji, luokka: $luokka,
     epic: 100, repo: "o/r"} + (if $lapsi == null then {} else {lapsi: $lapsi} end)
    + {tiedot: $tiedot}'
}
PR7="https://github.com/o/r/pull/7"; PR8="https://github.com/o/r/pull/8"
write_fixture_log() {
  mkdir -p "$(dirname "$LOG")"
  {
    line 1 2026-12-01T00:00:00Z lapsi_poimittu eteneminen 1 "Lapsi #1 poimittu ajoon" '{"lapsi_repo":"o/r"}'
    line 2 2026-12-01T01:00:00Z pr_avattu eteneminen 1 "PR avattu" "{\"lapsi_repo\":\"o/r\",\"pr_url\":\"$PR7\"}"
    line 3 2026-12-01T02:00:00Z pr_mergevalmis eteneminen 1 "Lapsen #1 PR on mergevalmis" "{\"lapsi_repo\":\"o/r\",\"pr_url\":\"$PR7\"}"
    line 4 2026-12-01T02:30:00Z pr_mergetty eteneminen 1 "Lapsen #1 PR mergetty" "{\"lapsi_repo\":\"o/r\",\"pr_url\":\"$PR7\"}"
    line 5 2026-12-01T03:00:00Z pr_mergetty eteneminen 2 "Lapsen #2 PR mergetty" "{\"lapsi_repo\":\"o/r\",\"pr_url\":\"$PR8\"}"
    line 6 2026-12-01T03:10:00Z mergetty_issue_auki runnerin_poikkeama 2 "Lapsen #2 PR on mergetty, mutta issue on yhä auki" \
      "{\"lapsi_repo\":\"o/r\",\"pr_url\":\"$PR8\",\"salainen\":\"SALAINEN-ARVO\"}"
    line 7 2026-12-01T03:15:00Z valvonta_sulje_lapsi eteneminen 2 "Valvonta sulki lapsen #2" \
      '{"lapsi_repo":"o/r","toimi":"sulje_lapsi","peruttavuus":"peruttava"}'
    line 8 2026-12-01T04:00:00Z valvonta_kaynnista_uudelleen eteneminen 1 "Valvonta käynnisti uudelleen" \
      '{"lapsi_repo":"o/r","toimi":"kaynnista_uudelleen","peruttavuus":"peruttava"}'
    line 9 2026-12-01T04:10:00Z valvonta_toimi_epaonnistui huomio 1 "Valvonnan toimi epäonnistui" \
      '{"toimi":"kaynnista_uudelleen","peruttavuus":"peruttava","syy":"x"}'
    line 10 2026-12-01T05:00:00Z lapsi_suljettu runnerin_poikkeama 3 "Lapsi #3 suljettu ilman PR-viitettä" '{"lapsi_repo":"o/r","pr_url":null}'
    line 11 2026-12-02T03:00:00Z valvonta_sulje_epic eteneminen null "Valvonta sulki epicin" \
      '{"toimi":"sulje_epic","peruttavuus":"peruuttamaton"}'
  } > "$LOG"
}
write_pending_state() {
  mkdir -p "$(dirname "$STATE")"
  jq -nc --arg ca "$CLOSED_AT" '{v: 1, owner_repo: "o/r", epic: 100, fetch_failed: false,
    absent: true, closed: true, closed_at: $ca, report: "pending",
    children: [{number: 1, repo: "o/r", state: "closed"}, {number: 2, repo: "o/r", state: "closed"},
               {number: 3, repo: "o/r", state: "closed"}]}' > "$STATE"
  echo '{"v":1}' > "$SUP"
}
# ev <event> <login> <type> <created_at> [<label>] [<commit_id>]
ev() {
  jq -nc --arg e "$1" --arg l "$2" --arg t "$3" --arg c "$4" --arg lb "${5:-}" --arg cm "${6:-}" '
    {event: $e, actor: {login: $l, type: $t}, created_at: $c,
     commit_id: (if $cm == "" then null else $cm end)}
    + (if $lb == "" then {} else {label: {name: $lb}} end)'
}
# co <login> <type> <created_at> <body>
co() { jq -nc --arg l "$1" --arg t "$2" --arg c "$3" --arg b "$4" '{user: {login: $l, type: $t}, created_at: $c, body: $b}'; }
arr() { jq -s -c '.'; }
marker() { printf '<!-- run-issues:awaiting-answer run=r1 issue=1 ts=%s round=%s -->' "$1" "$2"; }

write_github() {
  rm -rf "$GHD"; mkdir -p "$GHD"
  echo write > "$GHD/perm-alice"
  echo read > "$GHD/perm-mallory"
  {
    ev labeled alice User 2026-11-30T00:00:00Z supervised       # before the start: not counted
    ev closed alice User 2026-12-02T03:01:00Z                    # the supervisor's own close (log line 11)
  } | arr > "$GHD/ev-100.json"
  {
    ev labeled alice User 2026-12-01T00:01:00Z auto-claimed      # the claim label: runner's
    ev labeled alice User 2026-12-01T00:30:00Z needs-human       # added needs-human: runner's
    ev unlabeled alice User 2026-12-01T00:40:00Z needs-human     # COUNTED: label change
    ev labeled runner-app Bot 2026-12-01T00:50:00Z auto-merge    # a Bot: never a human
    ev labeled mallory User 2026-12-01T00:55:00Z wip             # read-only: not a human act
    ev closed bob User 2026-12-01T02:31:00Z "" abc123            # closed by a commit/PR
  } | arr > "$GHD/ev-1.json"
  ev closed alice User 2026-12-01T03:16:00Z | arr > "$GHD/ev-2.json"   # supervisor's close of #2
  ev closed alice User 2026-12-01T05:00:00Z | arr > "$GHD/ev-3.json"   # COUNTED: hand close
  {
    co runner-app Bot 2026-12-01T01:10:01Z "Kysymys $(marker 2026-12-01T01:10:00Z 1)"
    co alice User 2026-12-01T01:20:00Z "Vastaus"                       # COUNTED: answer
    co alice User 2026-12-01T01:25:00Z "Lisätarkennus"                 # same marker: not twice
    co runner-app Bot 2026-12-01T01:40:01Z "Kysymys 2 $(marker 2026-12-01T01:40:00Z 2)"
    co mallory User 2026-12-01T01:50:00Z "Vastaus ulkopuolelta"       # untrusted: not an answer
  } | arr > "$GHD/co-1.json"
}

reset() {
  rm -rf "$RUN_ISSUES_LOG_DIR" "$GH_CALLS" "$GHD"
  unset RUN_ISSUES_RUNNER_DEFECT_REPO
  write_github
}

# ---------------------------------------------------------------------------
echo "== M: metrics from the example log"
reset
write_fixture_log
M="$(epic_report_metrics "$LOG" "$CLOSED_AT")"; rc=$?
check "M1 metrics read" "$rc" "0"
check "M2 duration from the first pickup to the close" "$(jq -r '.duration_s' <<<"$M")" "97440"
check "M2 start is the pickup" "$(jq -r '.start_kind + " " + .start' <<<"$M")" "poiminta 2026-12-01T00:00:00Z"
check "M3 merge-ready -> merged wait of PR 7" \
  "$(jq -r --arg u "$PR7" '.prs[] | select(.pr_url == $u) | .wait_s' <<<"$M")" "1800"
check "M3 PR 8 without a merge-ready start is not measured" \
  "$(jq -r --arg u "$PR8" '.prs[] | select(.pr_url == $u) | .wait_s' <<<"$M")" "null"
check "M4 automatic actions per class" "$(jq -c '.actions' <<<"$M")" '{"peruttava":2,"peruuttamaton":1}'
check "M4 failed actions apart" "$(jq -c '.failed' <<<"$M")" '{"peruttava":1}'
check "M5 anomalies" "$(jq -c '[.anomalies[].seq]' <<<"$M")" "[6,10]"
check "M5 no extra tiedot field in the anomaly" "$(jq -c '.anomalies[0] | has("tiedot")' <<<"$M")" "false"
check "M6 supervisor closes" "$(jq -c '.supervisor_closes' <<<"$M")" '["o/r#2","o/r#100"]'
# Without a pickup the first log line is the start, and the report says so.
jq -c 'select(.laji != "lapsi_poimittu")' "$LOG" > "$WORK/nopick.jsonl"
check "M7 no pickup => the first log line" \
  "$(epic_report_metrics "$WORK/nopick.jsonl" "$CLOSED_AT" | jq -r '.start_kind + " " + .start')" "loki 2026-12-01T01:00:00Z"
printf 'not json\n' >> "$WORK/nopick.jsonl"
epic_report_metrics "$WORK/nopick.jsonl" "$CLOSED_AT" >/dev/null; rc=$?
check "M8 an unparseable line fails the whole read" "$([ "$rc" -ne 0 ] && echo fail)" "fail"

# ---------------------------------------------------------------------------
echo "== C: the report's class set is the action table's (#530)"
# Derived from the table on disk, fail-closed: an empty or anchorless set fails
# instead of passing vacuously.
TABLE_CLASSES="$(printf '%s\n' "$_EPIC_SUPERVISE_ACTIONS" | cut -f2 | sort -u | jq -R -s -c 'split("\n") | map(select(. != ""))')"
check "C0 derived class set non-empty and holds peruuttamaton" \
  "$(jq -r 'length > 0 and index("peruuttamaton") != null' <<<"$TABLE_CLASSES")" "true"
printf '%s\n' "$(line 1 2026-12-01T00:00:00Z lapsi_poimittu eteneminen 1 "Poimittu" '{}')" > "$WORK/noact.jsonl"
MC="$(epic_report_metrics "$WORK/noact.jsonl" "$CLOSED_AT")"
check "C1 no actions => every table class at 0, no other key" \
  "$(jq -c '.actions | keys' <<<"$MC")" "$TABLE_CLASSES"
check "C1 no actions => zeros only" "$(jq -c '[.actions[]] | unique' <<<"$MC")" "[0]"
{
  cat "$WORK/noact.jsonl"
  line 2 2026-12-01T01:00:00Z valvonta_keksitty eteneminen 1 "Keksitty" '{"toimi":"keksitty","peruttavuus":"keksitty"}'
  line 3 2026-12-01T01:10:00Z valvonta_toimi_epaonnistui huomio 1 "Keksitty epäonnistui" '{"toimi":"keksitty","peruttavuus":"keksitty"}'
  line 4 2026-12-01T01:20:00Z vienti_onnistui eteneminen 1 "Vietiin" '{"toimi":"vie_tuotantoon","peruttavuus":"peruuttamaton"}'
  line 5 2026-12-01T01:30:00Z vienti_epaonnistui runnerin_poikkeama 1 "Ei viety" '{"toimi":"vie_tuotantoon","peruttavuus":"peruuttamaton"}'
  line 6 2026-12-01T01:40:00Z vienti_ohitettu huomio 1 "Ohitettu" '{"ehto":"label"}'
} > "$WORK/invented.jsonl"
MI="$(epic_report_metrics "$WORK/invented.jsonl" "$CLOSED_AT")"
check "C2 a class outside the table never reaches actions" "$(jq -c '.actions | keys' <<<"$MI")" "$TABLE_CLASSES"
check "C2 nor failed" "$(jq -c '.failed | keys' <<<"$MI")" '["peruuttamaton"]'
check "C3 a deploy line counts by its class, a skipped one not at all" \
  "$(jq -c '[.actions.peruuttamaton, .failed.peruuttamaton]' <<<"$MI")" "[1,1]"

# ---------------------------------------------------------------------------
echo "== I/P: interventions and the posted comment"
reset
write_fixture_log; write_pending_state
OUT="$(on_close 0)"; rc=$?
check "P1 report written (rc 0)" "$rc" "0"
check "P1 exactly one comment posted" "$(posts)" "1"
BODY="$(post_body 1)"
has() { if printf '%s' "$BODY" | grep -qF -- "$1"; then echo yes; else echo no; fi; }
check "P2 carries the marker once" "$(printf '%s' "$BODY" | grep -cF "$EPIC_REPORT_MARKER")" "1"
check "P3 total duration" "$(has '**Kokonaiskesto:** 1 d 3 h 4 min (ensimmäisestä poiminnasta')" "yes"
check "P3 PR wait" "$(has "| #1 | $PR7 | 30 min |")" "yes"
check "P3 PR without start not measured" "$(has "| #2 | $PR8 | ei mitattu")" "yes"
check "I1 answers: one per marker, trusted only" "$(has 'Vastaukset tarkennuskysymyksiin: 1')" "yes"
check "I2 hand closes: commit and supervisor closes excluded" "$(has 'Käsin tehdyt sulut: 1')" "yes"
check "I3 label changes: claim, added needs-human, Bot and read-only excluded" "$(has 'Labelimuutokset: 1')" "yes"
check "I4 total" "$(has '### Ihmisen väliintulot: 3')" "yes"
check "P4 actions per reversibility class" "$(has '- peruttava: 2')/$(has '- peruuttamaton: 1')/$(has 'epäonnistuneet (peruttava): 1')" "yes/yes/yes"
check "P5 anomalies listed" "$(has '### Runnerin poikkeamat: 2')" "yes"
check "P5 no defect repo => said so, no issue call" \
  "$(has 'RUN_ISSUES_RUNNER_DEFECT_REPO')/$(calls_matching '/issues?labels=')/$(creates)" "yes/0/0"
check "P6 allowlist: a secret tiedot field never reaches the comment" "$(printf '%s' "$BODY" | grep -c salainen)/$(has SALAINEN)" "0/no"
check "P7 the report closes nothing and labels nothing" \
  "$(calls_matching '^issue close')/$(calls_matching 'issue edit')/$(calls_matching 'POST repos/o/r/labels')" "0/0/0"

# ---------------------------------------------------------------------------
echo "== O: once"
reset
write_fixture_log; write_pending_state
echo '{"schema_version":1,"enrichment":{"repos_failed":[]},"runs":[],"epics":[]}' > "$STUB_FILE"
printf 'CLOSED\\ttrue\\t%s' "$CLOSED_AT" > "$GHD/issue-100"
epic_log_tick >/dev/null 2>&1
check "O1 pending report written by the tick" "$(posts)/$(jq -r '.report' "$STATE")" "1/done"
epic_log_tick >/dev/null 2>&1; epic_log_tick >/dev/null 2>&1
check "O2 later ticks post nothing" "$(posts)" "1"

reset
write_fixture_log; write_pending_state
co runner-app Bot 2026-12-02T04:00:00Z "Vanha raportti $EPIC_REPORT_MARKER" | arr > "$GHD/co-100.json"
on_close 0 >/dev/null; rc=$?
check "O3 marker already on the epic => rc 0, no post" "$rc/$(posts)" "0/0"
check "O3 no child read once the marker is found" "$(calls_matching 'issues/1/events')" "0"

# ---------------------------------------------------------------------------
echo "== F: fail-closed"
reset
write_fixture_log; write_pending_state
touch "$GHD/fail-co-100"
on_close 0 >/dev/null; rc=$?
check "F1 epic comments unreadable => rc 1, nothing written" "$rc/$(posts)" "1/0"

reset
write_fixture_log; write_pending_state
touch "$GHD/fail-ev-2"
export RUN_ISSUES_RUNNER_DEFECT_REPO=d/runner
on_close 0 >/dev/null; rc=$?
check "F2 a child's events unreadable => rc 1, no comment, no issue" "$rc/$(posts)/$(creates)" "1/0/0"
unset RUN_ISSUES_RUNNER_DEFECT_REPO

reset
write_fixture_log; write_pending_state
printf 'not json\n' >> "$LOG"
echo '{"schema_version":1,"enrichment":{"repos_failed":[]},"runs":[],"epics":[]}' > "$STUB_FILE"
epic_log_tick >/dev/null 2>&1
check "F3 unreadable log => no comment, still pending, defer counted" \
  "$(posts)/$(jq -r '.report + " " + (.report_defers | tostring)' "$STATE")" "0/pending 1"

reset
write_fixture_log; write_pending_state
ev labeled carol User 2026-12-01T06:00:00Z wip | arr > "$GHD/ev-3.json"   # carol: permission unreadable
on_close 0 >/dev/null; rc=$?
check "F4 unidentified actor => the report waits (rc 1, no post)" "$rc/$(posts)" "1/0"
on_close 1 >/dev/null; rc=$?
BODY="$(post_body 1)"
check "F5 after the defer cap => published, the actor counted apart" \
  "$rc/$(posts)/$(has 'ei voitu tunnistaa ihmiseksi tai automaatioksi: 1')" "0/1/yes"

# ---------------------------------------------------------------------------
echo "== G: trigger"
gtick_setup() {
  reset
  mkdir -p "$(dirname "$STATE")"
  jq -nc '{schema_version: 1, enrichment: {repos_failed: []}, runs: [],
    epics: [{repo_slug: "r", epic_number: 100, epic_title: "E",
             epic_url: "https://github.com/o/r/issues/100", source: "sub_issues",
             sub_issues: [{number: 1, state: "open", repo: "o/r", labels: []}]}]}' > "$STUB_FILE"
  epic_log_tick >/dev/null 2>&1          # baseline
  write_fixture_log
  echo '{"schema_version":1,"enrichment":{"repos_failed":[]},"runs":[],"epics":[]}' > "$STUB_FILE"
}
gtick_setup
echo '{"v":1}' > "$SUP"
printf 'OPEN\\tfalse\\t' > "$GHD/issue-100"
epic_log_tick >/dev/null 2>&1
check "G1 label removed, epic open => absent, no closed, no report" \
  "$(jq -r '"\(.absent) \(.closed // "none") \(.report // "none")"' "$STATE")/$(posts)" "true none none/0"

gtick_setup
printf 'CLOSED\\ttrue\\t%s' "$CLOSED_AT" > "$GHD/issue-100"
epic_log_tick >/dev/null 2>&1
check "G2 unsupervised closed epic => closed, no report, no read" \
  "$(jq -r '"\(.closed) \(.report // "none")"' "$STATE")/$(posts)/$(calls_matching '/events')" "true none/0/0"

gtick_setup
echo '{"v":1}' > "$SUP"
printf 'CLOSED\\ttrue\\t%s' "$CLOSED_AT" > "$GHD/issue-100"
epic_log_tick >/dev/null 2>&1
check "G3 supervised closed epic => report with GitHub's closedAt" \
  "$(jq -r '"\(.report) \(.closed_at)"' "$STATE")/$(posts)" "done $CLOSED_AT/1"

gtick_setup
echo '{"v":1}' > "$SUP"
printf 'CLOSED\\ttrue\\t%s' "$CLOSED_AT" > "$GHD/issue-100"
RUN_ISSUES_RUNNER_DEFECT_REPO=d/runner epic_log_tick >/dev/null 2>&1
check "G4 the tick hands RUN_ISSUES_RUNNER_DEFECT_REPO to the report" "$(posts)/$(creates)" "1/2"

# ---------------------------------------------------------------------------
echo "== A: anomaly issues"
check "A1 the same anomaly in another child is one key" \
  "$([ "$(epic_report_anomaly_key 'Lapsen #3 PR on mergetty')" = "$(epic_report_anomaly_key 'Lapsen #17 PR on mergetty')" ] && echo same)" "same"

reset
write_fixture_log; write_pending_state
export RUN_ISSUES_RUNNER_DEFECT_REPO=d/runner
on_close 0 >/dev/null; rc=$?
check "A2 two distinct anomalies => two issues" "$rc/$(creates)" "0/2"
check "A3 each create carries only the runner-anomaly label" \
  "$(grep -o 'labels\[\]=[^ ]*' "$GHD/creates" | sort -u | tr '\n' ' ')" "labels[]=runner-anomaly "
check "A3 no pickup label, no assignee" \
  "$(grep -cE 'auto-run|auto-merge|assignees' "$GHD/creates")" "0"
check "A4 the issue body has no secret tiedot field" "$(grep -c SALAINEN "$GHD/creates")" "0"
BODY="$(post_body 1)"
check "A5 the report links the issues" "$(has 'd/runner#901')/$(has 'd/runner#902')" "yes/yes"

# An index already holding one fingerprint => exists, one create.
FP="$(finding_fingerprint "$RUNNER_ANOMALY_KIND" mergetty_issue_auki \
       "$(epic_report_anomaly_key 'Lapsen #9 PR on mergetty, mutta issue on yhä auki')")"
reset
write_fixture_log; write_pending_state
export RUN_ISSUES_RUNNER_DEFECT_REPO=d/runner
jq -nc --arg b "$(finding_marker "$RUNNER_ANOMALY_KIND" "$FP")" \
  '[{number: 55, state: "open", title: "x", body: $b}]' > "$GHD/defect-index.json"
on_close 0 >/dev/null
check "A6 a known fingerprint (other child, other number) => no duplicate" "$(creates)" "1"
BODY="$(post_body 1)"
check "A6 the report links the existing issue" "$(has 'd/runner#55')" "yes"

reset
write_fixture_log; write_pending_state
export RUN_ISSUES_RUNNER_DEFECT_REPO=d/runner
touch "$GHD/fail-index"
on_close 0 >/dev/null; rc=$?
check "A7 failed index => no issue, the report is still written" "$rc/$(creates)/$(posts)" "0/0/1"
unset RUN_ISSUES_RUNNER_DEFECT_REPO

echo "----------------------------------------"
if [ "$FAIL" -eq 0 ]; then echo "epic-report: ALL PASS"; else echo "epic-report: FAILURES"; fi
exit "$FAIL"
