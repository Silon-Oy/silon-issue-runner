#!/usr/bin/env bash
# test-watch-epic.sh — the session window into a supervised epic (issue #511).
#
# Pins watch-epic.sh:
#   A  events from the stored cursor on; WATCH_EPIC_LAST_SEQ is the top shown seq
#   B  --mark survives a new process and never lowers the cursor
#   C  a broken cursor file reads as 0; the cursor file is never empty or partial
#   D  nothing is written under the log directory (listing before == after)
#   E  --enable posts the label once with plain gh; label present => no write;
#      an exported LABELS_GH_FN does not reroute it; not an epic => exit 2;
#      unreadable issue => exit 3
#   F  two parallel windows do not disturb each other
#   G  a missing log is exit 0 with a notice
#   H  the snapshot prints named fields only (an extra state field never shows)
#   I  usage errors are exit 1
#
# Plain bash, no network. Run: bash tests/test-watch-epic.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

WORK="$(mktemp -d -t watch-epic-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"
export RUN_ISSUES_LOG_DIR="$WORK/logs"
export XDG_STATE_HOME="$WORK/state"
unset RUN_ISSUES_EPIC_LOG LABELS_GH_FN

FAIL=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

# --- gh shim: `api repos/<or>/issues/<n> --jq <prog>` answers from $GH_ISSUE
# (a JSON file; missing => failure); a POST is recorded and succeeds. Every call
# is counted so the write count is asserted, not inferred.
mkdir -p "$WORK/bin"
export GH_CALLS="$WORK/gh-calls"
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
case " $* " in *" --method POST "*) exit 0 ;; esac
if [ "$1" = "api" ]; then
  jqp=""
  while [ "$#" -gt 0 ]; do [ "$1" = "--jq" ] && { jqp="$2"; break; }; shift; done
  [ -f "${GH_ISSUE:-/nonexistent}" ] || { echo "HTTP 404" >&2; exit 1; }
  jq -r "$jqp" "$GH_ISSUE"
  exit $?
fi
exit 1
EOF
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

# A diverted LABELS_GH_FN target: must never be called.
cat > "$WORK/bin/app-gh" <<'EOF'
#!/usr/bin/env bash
echo "APP $*" >> "$GH_CALLS"
exit 0
EOF
chmod +x "$WORK/bin/app-gh"

OR="acme/widgets"
N=7
LOGF="$RUN_ISSUES_LOG_DIR/epic-events/acme__widgets__7.jsonl"
STATEF="$RUN_ISSUES_LOG_DIR/epic-events/acme__widgets__7.state.json"
CUR="$XDG_STATE_HOME/run-issues/watch-epic/acme__widgets__7.seq"
W() { "$ROOT/watch-epic.sh" --owner-repo "$OR" --epic "$@"; }

ev() { printf '{"v":1,"seq":%s,"ts":"2026-12-01T00:00:0%sZ","taso":"info","luokka":"%s","laji":"%s","lapsi":%s,"viesti":"%s"}\n' "$@"; }

mkdir -p "$(dirname "$LOGF")"
{
  ev 1 1 eteneminen lapsi_poimittu 11 "Lapsi #11 poimittu"
  ev 2 2 huomio ajo_jumissa 12 "Lapsen #12 ajo on jumissa"
  ev 3 3 eteneminen pr_avattu 11 "Lapsen #11 PR avattu"
} > "$LOGF"
cat > "$STATEF" <<'EOF'
{"v":1,"owner_repo":"acme/widgets","epic":7,"fetch_failed":false,"absent":false,"done":false,
 "secret_extra":"LEAKME",
 "children":[{"number":11,"repo":"acme/widgets","state":"open","labels":[],"run":{"class":"active","class_reason":null,"pr_url":"https://github.com/acme/widgets/pull/31","pr_state":"OPEN","merged":null,"verdict":"WAIT_CI","extra_run":"LEAKRUN"}},
             {"number":12,"repo":"acme/widgets","state":"closed","labels":[],"run":null}]}
EOF

snap_logs() { (cd "$RUN_ISSUES_LOG_DIR" && find . -print | sort; cat epic-events/* | cksum); }

# ---------------------------------------------------------------- A
BEFORE="$(snap_logs)"
out="$(W 7)"; rc=$?
check "A rc" "$rc" 0
check "A all three events shown" "$(printf '%s\n' "$out" | grep -c '^#[0-9]')" 3
check "A last seq" "$(printf '%s\n' "$out" | sed -n 's/^WATCH_EPIC_LAST_SEQ=//p')" 3
check "A log path" "$(printf '%s\n' "$out" | sed -n 's/^WATCH_EPIC_LOG=//p')" "$LOGF"
case "$out" in *"[huomio] ajo_jumissa #12"*) pass "A text format carries the class" ;; *) fail "A text format" ;; esac
check "A reading does not write the cursor" "$([ -e "$CUR" ] && echo yes || echo no)" no

# ---------------------------------------------------------------- B
W "#7" --mark 2 >/dev/null; rc=$?
check "B mark rc" "$rc" 0
check "B cursor stored" "$(cat "$CUR")" 2
out="$(W 7)"
check "B new process resumes after the cursor" "$(printf '%s\n' "$out" | grep -c '^#[0-9]')" 1
case "$out" in *"#3 "*) pass "B shows #3 only" ;; *) fail "B shows #3" ;; esac
W 7 --mark 1 >/dev/null
check "B a lower mark never lowers the cursor" "$(cat "$CUR")" 2
W 7 --mark 3 >/dev/null
out="$(W 7)"
case "$out" in *"(ei uusia tapahtumia)"*) pass "B nothing new after mark 3" ;; *) fail "B nothing new" ;; esac
check "B last seq stays at cursor" "$(printf '%s\n' "$out" | sed -n 's/^WATCH_EPIC_LAST_SEQ=//p')" 3
W 7 --mark x >/dev/null 2>&1; check "B invalid mark rc" "$?" 1
rm -f "$CUR"
out="$(W 7 --json)"
check "B --json prints the log's JSON lines" "$(printf '%s\n' "$out" | grep '^{' | jq -s 'length')" 3
check "B --json last seq" "$(printf '%s\n' "$out" | sed -n 's/^WATCH_EPIC_LAST_SEQ=//p')" 3
W 7 --mark 3 >/dev/null

# ---------------------------------------------------------------- C
mkdir -p "$(dirname "$CUR")"
printf 'garbage\n' > "$CUR"
out="$(W 7)"
check "C broken cursor reads as 0" "$(printf '%s\n' "$out" | grep -c '^#[0-9]')" 3
W 7 --mark 2 >/dev/null
check "C mark replaces a broken cursor" "$(cat "$CUR")" 2
check "C no temp files left" "$(find "$(dirname "$CUR")" -type f | wc -l | tr -d ' ')" 1

# ---------------------------------------------------------------- D
check "D log directory untouched" "$(snap_logs)" "$BEFORE"

# ---------------------------------------------------------------- E
cat > "$WORK/issue.json" <<'EOF'
{"state":"open","labels":[{"name":"epic"},{"name":"auto-run"}]}
EOF
export GH_ISSUE="$WORK/issue.json"
: > "$GH_CALLS"
out="$(LABELS_GH_FN=app-gh W 7 --enable)"; rc=$?
check "E enable rc" "$rc" 0
check "E one POST" "$(grep -c -- '--method POST' "$GH_CALLS")" 1
grep -q -- "--method POST repos/acme/widgets/issues/7/labels -f labels\[\]=supervised" "$GH_CALLS" \
  && pass "E POST targets the supervised label" || fail "E POST shape: $(cat "$GH_CALLS")"
check "E exported LABELS_GH_FN is not used" "$(grep -c '^APP' "$GH_CALLS")" 0
case "$out" in *"kytketty nyt"*) pass "E reports the switch" ;; *) fail "E reports the switch" ;; esac
cat > "$WORK/issue.json" <<'EOF'
{"state":"open","labels":[{"name":"epic"},{"name":"supervised"}]}
EOF
: > "$GH_CALLS"
out="$(W 7 --enable)"; rc=$?
check "E label present rc" "$rc" 0
check "E label present => no write" "$(grep -c -- '--method POST' "$GH_CALLS")" 0
case "$out" in *"Valvonta (supervised): päällä"*) pass "E snapshot shows supervision on" ;; *) fail "E supervision on" ;; esac
cat > "$WORK/issue.json" <<'EOF'
{"state":"open","labels":[{"name":"bug"}]}
EOF
: > "$GH_CALLS"
W 7 --enable >/dev/null 2>&1; check "E not an epic => 2" "$?" 2
check "E not an epic => no write" "$(grep -c -- '--method POST' "$GH_CALLS")" 0
GH_ISSUE="$WORK/nope.json" W 7 --enable >/dev/null 2>&1; check "E unreadable => 3" "$?" 3
out="$(GH_ISSUE="$WORK/nope.json" W 7)"; rc=$?
check "E unreadable without --enable is not fatal" "$rc" 0
case "$out" in *"tuntematon"*) pass "E unknown supervision reported" ;; *) fail "E unknown supervision" ;; esac

# ---------------------------------------------------------------- F
rm -f "$CUR"
W 7 > "$WORK/p1" 2>&1 & p1=$!
W 7 > "$WORK/p2" 2>&1 & p2=$!
wait "$p1"; r1=$?; wait "$p2"; r2=$?
check "F parallel rc" "$r1$r2" 00
check "F parallel windows see the same events" "$(grep -c '^#[0-9]' "$WORK/p1")$(grep -c '^#[0-9]' "$WORK/p2")" 33
for round in 1 2 3 4 5; do
  rm -f "$CUR"
  W 7 --mark 3 >/dev/null & W 7 --mark 2 >/dev/null & W 7 --mark 1 >/dev/null & wait
  [ "$(cat "$CUR")" = 3 ] || { fail "F parallel marks keep the maximum (round $round: $(cat "$CUR"))"; break; }
  [ "$round" = 5 ] && pass "F parallel marks keep the maximum (5 rounds)"
done
check "F no lock left behind" "$([ -e "$CUR.lock" ] && echo yes || echo no)" no

# ---------------------------------------------------------------- G
out="$(W 8)"; rc=$?
check "G missing log rc" "$rc" 0
case "$out" in *"lokia ei vielä ole"*RUN_ISSUES_EPIC_LOG*) pass "G notice + logging hint" ;; *) fail "G notice: $out" ;; esac
check "G last seq 0" "$(printf '%s\n' "$out" | sed -n 's/^WATCH_EPIC_LAST_SEQ=//p')" 0

# ---------------------------------------------------------------- H
out="$(W 7)"
case "$out" in *LEAK*) fail "H an unnamed state field reached the output" ;; *) pass "H named fields only" ;; esac
case "$out" in *"#11 [open] ajo: active PR: https://github.com/acme/widgets/pull/31 [WAIT_CI]"*) pass "H child line" ;; *) fail "H child line: $out" ;; esac
case "$out" in *"Lapsia: 2, suljettu: 1"*) pass "H counts" ;; *) fail "H counts" ;; esac

# ---------------------------------------------------------------- I
"$ROOT/watch-epic.sh" --owner-repo "$OR" >/dev/null 2>&1; check "I missing epic => 1" "$?" 1
"$ROOT/watch-epic.sh" --owner-repo "$OR" --epic x >/dev/null 2>&1; check "I bad epic => 1" "$?" 1
"$ROOT/watch-epic.sh" --owner-repo "bad" --epic 7 >/dev/null 2>&1; check "I bad owner/repo => 1" "$?" 1
"$ROOT/watch-epic.sh" --bogus >/dev/null 2>&1; check "I unknown flag => 1" "$?" 1

# Cursor write failure => 4 (a file where the directory must be).
rm -rf "$XDG_STATE_HOME/run-issues"; mkdir -p "$XDG_STATE_HOME"; : > "$XDG_STATE_HOME/run-issues"
W 7 --mark 5 >/dev/null 2>&1; check "I cursor write failure => 4" "$?" 4

if [ "$FAIL" -eq 0 ]; then echo "ALL PASS"; else echo "SOME FAILED"; fi
exit "$FAIL"
