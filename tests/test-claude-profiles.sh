#!/usr/bin/env bash
# test-claude-profiles.sh — falling over between Claude subscription profiles
# on a usage limit (issue #295, lib/claude-profiles.sh + call_claude).
#
# Covers:
#   (a) no profiles: behaviour unchanged, no CLAUDE_CODE_OAUTH_TOKEN reaches
#       the CLI.
#   (b) the first profile's limit message re-runs the same step on the second
#       profile in the same call; the first is marked full, the machine gate is
#       NOT tripped, and each attempt's profile is in state.jsonl.
#   (c) the shared state: the next call skips the full profile, and the
#       preferred profile is used again once its deadline has passed.
#   (d) every profile full -> CLAUDE_USAGE_LIMIT_RC, machine gate tripped at the
#       EARLIEST profile reset; already all full at call start -> no CLI call.
#   (e) the token never leaks: not on the CLI's command line, not in the log,
#       state.jsonl, run.json or any output file, not exported to the caller.
#   (f) fail-closed: an unusable token file skips its profile, never falls back
#       to the default login; malformed entries are ignored.
#   (g) poller health lines (issue #452): a missing token file is reported by
#       name and reason once, not every tick, and "usable again" on recovery.
#   (h) a token swap: a limit recorded under another token fingerprint is
#       ignored by pick and earliest reset, with a fingerprint-only log line.
#   (i) a legacy state line without fp= still holds the profile.
#   (j) the machine status: all full -> closed at the earliest reset; a free or
#       swapped profile opens it although the machine file is still in force;
#       the summary names limited and unusable profiles.
#   (k) the published list carries no token and loads into an unset
#       RUN_ISSUES_CLAUDE_PROFILES; the real poller.sh gate line uses it.
#
# The claude CLI is a PATH-free mock binary. No network.
#
# Run: bash tests/test-claude-profiles.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$HERE/.."

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

WORK=$(mktemp -d -t claude-profiles.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

FAIL=0
ok()  { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; FAIL=1; }
check() { # <name> <got> <want>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — got '$2', want '$3'"; fi
}

export RUN_ISSUES_LOG_DIR="$WORK/logs"
mkdir -p "$RUN_ISSUES_LOG_DIR"
GATE="$RUN_ISSUES_LOG_DIR/.claude-usage-limit"
unset CLAUDE_CODE_OAUTH_TOKEN RUN_ISSUES_CLAUDE_PROFILES RUN_ISSUES_USAGE_LIMIT_DETECTION

# shellcheck source=lib/state.sh
. "$ROOT/lib/state.sh"
# shellcheck source=lib/claude-call.sh
. "$ROOT/lib/claude-call.sh"
set +e  # claude-call.sh sets -e; this harness collects failures instead

# Mock CLI: records which token it saw (or "none") and its argv, then answers
# from $WORK/resp-<token> — a usage-limit message when that file exists.
BIN="$WORK/bin"
mkdir -p "$BIN"
SEEN="$WORK/seen.log"
ARGV="$WORK/argv.log"
cat > "$BIN/claude" <<SH
#!/usr/bin/env bash
tok="\${CLAUDE_CODE_OAUTH_TOKEN-none}"
echo "\$tok" >> "$SEEN"
printf '%s\n' "\$*" >> "$ARGV"
if [ -f "$WORK/resp-\$tok" ]; then
  cat "$WORK/resp-\$tok"
  exit 1
fi
echo "IMPLEMENTER_RESULT: SUCCESS"
SH
chmod +x "$BIN/claude"
export RUN_ISSUES_CLAUDE_CMD="$BIN/claude"

TOK_A="sk-ant-oat01-AAAAsecretAAAA"
TOK_B="sk-ant-oat01-BBBBsecretBBBB"
printf '%s\n' "$TOK_A" > "$WORK/a.token"
printf '%s\n' "$TOK_B" > "$WORK/b.token"
chmod 600 "$WORK/a.token" "$WORK/b.token"
PROFILES="alpha=$WORK/a.token
  beta=$WORK/b.token"

limit_for() { # <token> <seconds-from-now>
  printf 'Claude AI usage limit reached|%s\n' "$(( $(date +%s) + $2 ))" > "$WORK/resp-$1"
}
reset_all() { rm -f "$WORK"/resp-* "$SEEN" "$ARGV" "$GATE" "$GATE".profile-*; }

STDERR="$WORK/stderr.log"
echo "prompt" > "$WORK/prompt"
n=0
run_call() { # <run-dir> — sets RC; appends stderr to $STDERR
  n=$((n + 1))
  RC=0
  ( call_claude "$1" "step-$n" "$WORK/prompt" ) 2>>"$STDERR" || RC=$?
}

RD="$WORK/rd"
state_init "$RD" "rid" "$WORK" "1"

# === (a) no profiles =========================================================
reset_all
run_call "$RD"
check "(a) rc 0 without profiles" "$RC" "0"
check "(a) no token in the CLI environment" "$(cat "$SEEN")" "none"
grep -q '"event":"claude_profile"' "$RD/state.jsonl" \
  && bad "(a) profile event written without profiles" || ok "(a) no profile event"

# === (b) failover in the same call ===========================================
export RUN_ISSUES_CLAUDE_PROFILES="$PROFILES"
reset_all
limit_for "$TOK_A" 7200
run_call "$RD"
check "(b) rc 0 after failover" "$RC" "0"
check "(b) the step ran on alpha, then beta" "$(tr '\n' ' ' < "$SEEN")" "$TOK_A $TOK_B "
check "(b) .out is the final attempt" "$(cat "$RD/step-$n.out")" "IMPLEMENTER_RESULT: SUCCESS"
[ -s "$RD/step-$n.out.limited-alpha" ] && ok "(b) limited attempt kept" || bad "(b) no .out.limited-alpha"
usage_limit_active "$GATE.profile-alpha" && ok "(b) alpha marked full" || bad "(b) alpha not marked full"
usage_limit_active "$GATE.profile-beta" && bad "(b) beta marked full" || ok "(b) beta free"
[ -e "$GATE" ] && bad "(b) machine gate tripped with a free profile" || ok "(b) machine gate untouched"
check "(b) profile per attempt in state.jsonl" \
  "$(jq -r --arg s "step-$n" 'select(.event=="claude_profile" and .data.step==$s) | .data.profile' "$RD/state.jsonl" | tr '\n' ' ')" \
  "alpha beta "
grep -q '"event":"claude_profile_limited"' "$RD/state.jsonl" && ok "(b) limited event" || bad "(b) no claude_profile_limited event"
grep -q "runs on Claude profile 'beta'" "$STDERR" && ok "(b) profile in log" || bad "(b) profile name not logged"

# === (c) shared state, preferred profile returns =============================
rm -f "$SEEN"
run_call "$RD"
check "(c) next call skips the full profile" "$(tr '\n' ' ' < "$SEEN")" "$TOK_B "
# alpha's window has passed (and its limit with it).
printf '%s reset\n' "$(( $(date +%s) - 10 ))" > "$GATE.profile-alpha"
rm -f "$WORK/resp-$TOK_A" "$SEEN"
run_call "$RD"
check "(c) preferred profile used again after its reset" "$(tr '\n' ' ' < "$SEEN")" "$TOK_A "

# === (d) every profile full ==================================================
reset_all
limit_for "$TOK_A" 7200
limit_for "$TOK_B" 3600
EARLY=$(( $(date +%s) + 3600 + 60 ))
run_call "$RD"
check "(d) rc is CLAUDE_USAGE_LIMIT_RC" "$RC" "$CLAUDE_USAGE_LIMIT_RC"
check "(d) both profiles tried" "$(tr '\n' ' ' < "$SEEN")" "$TOK_A $TOK_B "
GOT=$(deadline_file_read "$GATE"); GOT="${GOT%% *}"
[ "$GOT" -ge $((EARLY - 5)) ] && [ "$GOT" -le $((EARLY + 5)) ] \
  && ok "(d) machine gate at the earliest reset" || bad "(d) machine gate $GOT, want ~$EARLY"
check "(d) run.json reset = earliest" "$(jq -r '.usage_limit_reset_at' "$RD/run.json")" "$GOT"
rm -f "$SEEN"
run_call "$RD"
check "(d) all full at call start: rc" "$RC" "$CLAUDE_USAGE_LIMIT_RC"
[ -e "$SEEN" ] && bad "(d) CLI called with every profile full" || ok "(d) no CLI call when all full"
check "(d) .exit written" "$(cat "$RD/step-$n.exit")" "$CLAUDE_USAGE_LIMIT_RC"

# === (e) the token never leaks ===============================================
for t in "$TOK_A" "$TOK_B"; do
  grep -qF "$t" "$ARGV" 2>/dev/null && bad "(e) token on the CLI command line" || ok "(e) token not in argv"
  grep -qF "$t" "$STDERR" && bad "(e) token in the log" || ok "(e) token not in the log"
  grep -rqF "$t" "$RD" && bad "(e) token in the run dir" || ok "(e) token not in the run dir"
  grep -rqF "$t" "$RUN_ISSUES_LOG_DIR" && bad "(e) token in a state file" || ok "(e) token not in state files"
done
check "(e) token not exported to the caller" "${CLAUDE_CODE_OAUTH_TOKEN-unset}" "unset"

# === (f) fail-closed on broken profiles ======================================
reset_all
export RUN_ISSUES_CLAUDE_PROFILES="ghost=$WORK/missing.token bogus beta=$WORK/b.token"
run_call "$RD"
check "(f) missing token file skipped, next profile used" "$(tr '\n' ' ' < "$SEEN")" "$TOK_B "
grep -q "profile 'ghost' not found" "$STDERR" && ok "(f) missing token file logged" || bad "(f) missing token file not logged"
grep -q "malformed RUN_ISSUES_CLAUDE_PROFILES entry" "$STDERR" && ok "(f) malformed entry logged" || bad "(f) malformed entry not logged"
reset_all
export RUN_ISSUES_CLAUDE_PROFILES="ghost=$WORK/missing.token"
run_call "$RD"
check "(f) no usable profile: rc 1" "$RC" "1"
[ -e "$SEEN" ] && bad "(f) fell back to the default login" || ok "(f) no CLI call without a usable profile"
[ -e "$GATE" ] && bad "(f) config error tripped the usage gate" || ok "(f) config error is not a usage limit"

# === (g) poller health lines =================================================
reset_all
HEALTH="$WORK/health"
rm -f "$HEALTH"
export RUN_ISSUES_CLAUDE_PROFILES="alpha=$WORK/a.token spare=$WORK/spare.token"
G1=$(claude_profiles_health_changes "$HEALTH")
check "(g) first tick reports the missing token file" "$G1" "Claude profile 'spare' unusable: missing"
G2=$(claude_profiles_health_changes "$HEALTH")
check "(g) second tick is silent" "$G2" ""
printf '%s\n' "$TOK_B" > "$WORK/spare.token"
chmod 600 "$WORK/spare.token"
G3=$(claude_profiles_health_changes "$HEALTH")
check "(g) recovery reported once" "$G3" "Claude profile 'spare' usable again"
check "(g) then silent again" "$(claude_profiles_health_changes "$HEALTH")" ""
: > "$WORK/spare.token"
check "(g) empty token file reported" "$(claude_profiles_health_changes "$HEALTH")" "Claude profile 'spare' unusable: empty"
rm -f "$WORK/spare.token"
check "(g) reason change reported" "$(claude_profiles_health_changes "$HEALTH")" "Claude profile 'spare' unusable: missing"
grep -qF "$WORK" "$HEALTH" && bad "(g) a path in the health file" || ok "(g) health file holds names and reasons only"

# === (h) a token swap ignores the old limit ==================================
reset_all
export RUN_ISSUES_CLAUDE_PROFILES="$PROFILES"
SWAP="$WORK/swap.token"
printf '%s\n' "$TOK_A" > "$SWAP"; chmod 600 "$SWAP"
export RUN_ISSUES_CLAUDE_PROFILES="alpha=$SWAP beta=$WORK/b.token"
claude_profile_trip alpha "$(( $(date +%s) + 7200 ))" reset "$SWAP"
FP_LINE=$(head -n 1 "$GATE.profile-alpha")
case "$FP_LINE" in
  *" reset fp="????????????) ok "(h) trip records a 12-character fingerprint" ;;
  *) bad "(h) state line '$FP_LINE' lacks fp=<12>" ;;
esac
FP=${FP_LINE##*fp=}
case "$FP" in *[!0-9a-f]*) bad "(h) fingerprint not hex: $FP" ;; *) ok "(h) fingerprint is hex" ;; esac
check "(h) same token: pick skips the full profile" "$(claude_profile_pick 2>/dev/null)" "beta $WORK/b.token"
printf '%s\n' "$TOK_B" > "$SWAP"
SWLOG="$WORK/swap.log"
check "(h) swapped token: pick takes alpha again" "$(claude_profile_pick 2>"$SWLOG")" "alpha $SWAP"
check "(h) swapped token: no earliest reset" "$(claude_profiles_earliest_reset 2>/dev/null)" ""
grep -q "stale usage limit for Claude profile 'alpha' ignored: token fingerprint changed ($FP → [0-9a-f]\{12\})" "$SWLOG" \
  && ok "(h) stale limit logged with fingerprints" || bad "(h) stale line missing: $(cat "$SWLOG")"
grep -qF "$TOK_A" "$SWLOG" || grep -qF "$TOK_B" "$SWLOG" && bad "(h) token in the stale line" || ok "(h) no token in the stale line"
# A trip on the new subscription replaces the old line, even with an earlier deadline.
NEWD=$(( $(date +%s) + 600 ))
claude_profile_trip alpha "$NEWD" backoff "$SWAP"
check "(h) different fingerprint replaces the line" "$(cut -d' ' -f1-2 "$GATE.profile-alpha")" "$NEWD backoff"
# Same fingerprint: the later deadline still wins.
claude_profile_trip alpha "$(( NEWD - 100 ))" reset "$SWAP"
check "(h) same fingerprint keeps the later deadline" "$(cut -d' ' -f1 "$GATE.profile-alpha")" "$NEWD"
grep -q ' fp=' "$GATE.profile-alpha" && ok "(h) fp kept" || bad "(h) fp dropped"

# === (i) legacy line without fp= =============================================
reset_all
export RUN_ISSUES_CLAUDE_PROFILES="$PROFILES"
printf '%s reset\n' "$(( $(date +%s) + 3600 ))" > "$GATE.profile-alpha"
check "(i) legacy line still holds the profile" "$(claude_profile_pick 2>/dev/null)" "beta $WORK/b.token"
[ -n "$(claude_profiles_earliest_reset)" ] && ok "(i) legacy line counts for earliest reset" || bad "(i) legacy line ignored"
# A trip with a path on a legacy line keeps the later legacy deadline and adds fp.
LEG=$(cut -d' ' -f1 "$GATE.profile-alpha")
claude_profile_trip alpha "$(( LEG - 100 ))" backoff "$WORK/a.token"
check "(i) legacy deadline kept on trip" "$(cut -d' ' -f1-2 "$GATE.profile-alpha")" "$LEG reset"
grep -q ' fp=' "$GATE.profile-alpha" && ok "(i) trip adds fp to a legacy line" || bad "(i) no fp after trip"

# === (j) the machine status ==================================================
reset_all
export RUN_ISSUES_CLAUDE_PROFILES="$PROFILES spare=$WORK/spare.token"
NOW=$(date +%s)
printf '%s %s\n' "$(( NOW + 9000 ))" "reset" > "$GATE"
claude_profile_trip alpha "$(( NOW + 7200 ))" reset "$WORK/a.token"
claude_profile_trip beta "$(( NOW + 3600 ))" reset "$WORK/b.token"
claude_profiles_machine_status "$NOW"
check "(j) all full: closed" "$CLAUDE_PROFILES_FREE" "0"
check "(j) deadline is the earliest profile reset" "$CLAUDE_PROFILES_DEADLINE" "$(( NOW + 3600 ))"
case "$CLAUDE_PROFILES_SUMMARY" in
  "limited=alpha(until "*"),beta(until "*") unusable=spare(missing)") ok "(j) summary names limited and unusable" ;;
  *) bad "(j) summary '$CLAUDE_PROFILES_SUMMARY'" ;;
esac
claude_profiles_machine_status "$(( NOW + 3700 ))"
check "(j) beta's reset passed: open although the machine file is in force" "$CLAUDE_PROFILES_FREE" "1"
printf '%s\n' "$TOK_B" > "$WORK/a.token.new"
cp "$WORK/a.token" "$WORK/a.token.orig"
cp "$WORK/b.token" "$WORK/a.token"   # swap alpha onto beta's subscription
printf 'sk-ant-oat01-CCCCfreshCCCC\n' > "$WORK/b.token"
claude_profiles_machine_status "$NOW"
check "(j) swapped tokens: open" "$CLAUDE_PROFILES_FREE" "1"
case "$CLAUDE_PROFILES_SUMMARY" in
  *"stale-ignored=alpha,beta"*) ok "(j) stale limits named in the summary" ;;
  *) bad "(j) summary '$CLAUDE_PROFILES_SUMMARY'" ;;
esac
cp "$WORK/a.token.orig" "$WORK/a.token"; printf '%s\n' "$TOK_B" > "$WORK/b.token"
rm -f "$WORK/a.token.new" "$WORK/a.token.orig"
export RUN_ISSUES_CLAUDE_PROFILES="spare=$WORK/spare.token"
claude_profiles_machine_status "$NOW"
check "(j) nothing usable: closed" "$CLAUDE_PROFILES_FREE" "0"
check "(j) nothing usable: no deadline" "$CLAUDE_PROFILES_DEADLINE" "0"

# === (k) published list and the real poller gate =============================
reset_all
PUB="$GATE.profiles"
rm -f "$PUB"
export RUN_ISSUES_CLAUDE_PROFILES="$PROFILES"
run_call "$RD"
[ -s "$PUB" ] && ok "(k) call_claude publishes the list" || bad "(k) no published list"
check "(k) published list is names and paths" "$(cat "$PUB")" "alpha $WORK/a.token
beta $WORK/b.token"
LOADED=$(unset RUN_ISSUES_CLAUDE_PROFILES; claude_profiles_load_published; printf '%s' "${RUN_ISSUES_CLAUDE_PROFILES:-}")
check "(k) unset list loads from the published file" "$LOADED" "alpha=$WORK/a.token beta=$WORK/b.token"
EXPORTED=$(unset RUN_ISSUES_CLAUDE_PROFILES; claude_profiles_load_published; bash -c 'printf %s "${RUN_ISSUES_CLAUDE_PROFILES-unset}"')
check "(k) loaded list is not exported to children" "$EXPORTED" "unset"
KEPT=$(RUN_ISSUES_CLAUDE_PROFILES="x=$WORK/x.token"; claude_profiles_load_published; printf '%s' "$RUN_ISSUES_CLAUDE_PROFILES")
check "(k) a set list wins over the published one" "$KEPT" "x=$WORK/x.token"
unset RUN_ISSUES_CLAUDE_PROFILES
run_call "$RD"
[ -e "$PUB" ] && bad "(k) published list kept without profiles" || ok "(k) unpublished without profiles"

# The poller's own gate block, extracted from poller.sh and run against the
# published list: a missing spare token and a full main close the machine with
# a line that names both, and the health line is written once.
GATE_SRC=$(awk '/^USAGE_LIMIT_FILE="\$\(usage_limit_state_file\)"$/{p=1} p{print} p&&/^fi$/{exit}' "$ROOT/poller.sh")
[ -n "$GATE_SRC" ] || bad "(k) gate block not found in poller.sh"
reset_all
export RUN_ISSUES_CLAUDE_PROFILES="main=$WORK/a.token spare=$WORK/spare.token"
claude_profiles_publish
unset RUN_ISSUES_CLAUDE_PROFILES
rm -f "$GATE.health"
claude_profile_trip main "$(( $(date +%s) + 3600 ))" reset "$WORK/a.token"
PLOG="$WORK/poller.log"; : > "$PLOG"
run_gate() { ( LOG="$PLOG"; eval "$GATE_SRC"; printf '%s' "$CLAUDE_WORK_ALLOWED" ) ; }
check "(k) poller gate closed" "$(run_gate)" "0"
grep -q "poller: Claude profile 'spare' unusable: missing" "$PLOG" && ok "(k) missing token in the poller log" || bad "(k) no health line: $(cat "$PLOG")"
grep -q "Claude usage limit in force until .* — profiles: limited=main(until .*) unusable=spare(missing) — starting no claude work" "$PLOG" \
  && ok "(k) gate line names limited and unusable profiles" || bad "(k) gate line: $(cat "$PLOG")"
run_gate >/dev/null
check "(k) health line written once over two ticks" "$(grep -c "unusable: missing" "$PLOG")" "1"
printf '%s\n' "$TOK_B" > "$WORK/spare.token"; chmod 600 "$WORK/spare.token"
check "(k) a new token file opens the gate on the next tick" "$(run_gate)" "1"
grep -q "Claude profile 'spare' usable again" "$PLOG" && ok "(k) recovery in the poller log" || bad "(k) no recovery line"
rm -f "$WORK/spare.token"

# The token never reaches any state the new code writes.
for t in "$TOK_A" "$TOK_B"; do
  grep -rqF "$t" "$RUN_ISSUES_LOG_DIR" "$PLOG" "$HEALTH" && bad "(e) token in state/publish/health files" || ok "(e) token not in state/publish/health files"
done

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "claude-profiles: all passed" || echo "claude-profiles: FAILURES"
exit "$FAIL"
