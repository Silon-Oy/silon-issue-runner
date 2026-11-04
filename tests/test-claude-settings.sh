#!/usr/bin/env bash
# test-claude-settings.sh — how call_claude turns RUN_ISSUES_CLAUDE_SETTINGS into
# the --settings flag, and that it fails closed.
#
# An orchestrated call loads only the target repo's settings, so this file is the
# operator's one channel for machine-wide permission rules (secret files the
# agent must not read). A rule that silently does not apply looks exactly like
# one that does, so every unusable configuration must stop the call instead of
# running it without the flag.
#
# Assertions are on the ARGV a stubbed RUN_ISSUES_CLAUDE_CMD records; no real
# agent is ever launched (CLAUDE.md §5.5).
#
# Cases:
#   (a) unset -> no --settings flag, call runs.
#   (b) readable JSON, native CLI -> --settings <path> as ONE argv element
#       (path with a space).
#   (c) missing file -> call not run, rc != 0, .exit = 1, .out names the cause.
#   (d) invalid JSON -> call not run.
#   (e) overridden driver -> call not run.
#
# Run: bash tests/test-claude-settings.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
LIB="$ROOT/lib/claude-call.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

WORK=$(mktemp -d -t claude-settings.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

FAIL=0
ok()  { echo "PASS ($1) $2"; }
bad() { echo "FAIL ($1) $2"; FAIL=1; }

ARGV="$WORK/argv.txt"
BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/claude-stub" <<SH
#!/usr/bin/env bash
: > "$ARGV"
for a in "\$@"; do printf '%s\n' "\$a" >> "$ARGV"; done
exit 0
SH
chmod +x "$BIN/claude-stub"
# The native CLI by absolute path: claude_cmd_is_native keys on the basename.
NATIVE_DIR="$WORK/native"; mkdir -p "$NATIVE_DIR"
ln -sf "$BIN/claude-stub" "$NATIVE_DIR/claude"
NATIVE="$NATIVE_DIR/claude"
OVERRIDE="$BIN/claude-stub"

RUNDIR="$WORK/run"; mkdir -p "$RUNDIR"
PROMPT="$WORK/prompt.txt"; printf 'do the thing\n' > "$PROMPT"

SETTINGS_DIR="$WORK/with space"; mkdir -p "$SETTINGS_DIR"
GOOD="$SETTINGS_DIR/settings.json"
printf '{"permissions":{"deny":["Read(//**/.env)"]}}\n' > "$GOOD"
BROKEN="$WORK/broken.json"; printf '{"permissions":\n' > "$BROKEN"

# invoke <cmd> <settings> — call_claude in a fresh subshell. Prints rc; argv
# lands in $ARGV only if the stub ran.
invoke() {
  local rc=0
  rm -f "$ARGV" "$RUNDIR/step.out" "$RUNDIR/step.exit"
  (
    set -euo pipefail
    export RUN_ISSUES_CLAUDE_CMD="$1"
    export RUN_ISSUES_CLAUDE_SETTINGS="$2"
    unset RUN_ISSUES_CLAUDE_PROFILES
    # shellcheck disable=SC1090
    . "$LIB"
    call_claude "$RUNDIR" "step" "$PROMPT"
  ) 2> "$WORK/stderr.txt" || rc=$?
  printf '%s' "$rc"
}

flag_value() { awk -v f="$1" '$0 == f { getline; print; exit }' "$ARGV"; }
has_flag()   { grep -qxF -- "$1" "$ARGV"; }
not_run()    { [ ! -e "$ARGV" ] && [ "$(cat "$RUNDIR/step.exit" 2>/dev/null)" = 1 ]; }

# (a)
RC=$(invoke "$NATIVE" "")
if [ "$RC" = 0 ] && [ -e "$ARGV" ] && ! has_flag --settings; then
  ok a "unset -> no --settings, call runs"
else
  bad a "rc=$RC ran=$([ -e "$ARGV" ] && echo yes || echo no)"
fi

# (b)
RC=$(invoke "$NATIVE" "$GOOD")
if [ "$RC" = 0 ] && [ "$(flag_value --settings)" = "$GOOD" ]; then
  ok b "readable JSON -> --settings <path>, path with a space kept whole"
else
  bad b "rc=$RC settings='$(flag_value --settings 2>/dev/null)'"
fi

# (c)
RC=$(invoke "$NATIVE" "$WORK/missing.json")
if [ "$RC" != 0 ] && not_run && grep -q 'not readable' "$RUNDIR/step.out"; then
  ok c "missing file -> call not run, cause in .out"
else
  bad c "rc=$RC ran=$([ -e "$ARGV" ] && echo yes || echo no) out='$(cat "$RUNDIR/step.out" 2>/dev/null)'"
fi

# (d)
RC=$(invoke "$NATIVE" "$BROKEN")
if [ "$RC" != 0 ] && not_run && grep -q 'not valid JSON' "$RUNDIR/step.out"; then
  ok d "invalid JSON -> call not run"
else
  bad d "rc=$RC ran=$([ -e "$ARGV" ] && echo yes || echo no) out='$(cat "$RUNDIR/step.out" 2>/dev/null)'"
fi

# (e)
RC=$(invoke "$OVERRIDE" "$GOOD")
if [ "$RC" != 0 ] && not_run && grep -q 'overridden driver' "$RUNDIR/step.out"; then
  ok e "overridden driver -> call not run"
else
  bad e "rc=$RC ran=$([ -e "$ARGV" ] && echo yes || echo no) out='$(cat "$RUNDIR/step.out" 2>/dev/null)'"
fi

[ "$FAIL" -eq 0 ] && echo "claude-settings: all passed" || echo "claude-settings: FAILURES"
exit "$FAIL"
