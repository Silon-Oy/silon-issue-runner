#!/usr/bin/env bash
# epic-log.sh — read an epic's event log from a given sequence number (issue #504).
#
# Usage:
#   epic-log.sh --owner-repo <owner/repo> --epic <N> [--since <seq>] [--json|--text]
#
# The poller (RUN_ISSUES_EPIC_LOG=1) writes one numbered JSONL log per open epic
# (lib/epic-log.sh). This is the read side every consumer shares: a session, a
# notification job or a report remembers the last seq it handled and asks for
# the lines after it, so a break never loses an event.
#
#   --since <seq>  print only events with seq > <seq> (default: all)
#   --json         one JSON object per line, the log's own records (default)
#   --text         "#<seq> <ts> [<luokka>] <laji> <lapsi|-> <viesti>"
#
# The log lives under ${RUN_ISSUES_LOG_DIR}/epic-events/ (lib/epic-log.sh's
# epic_log_path — the one path rule the writers use too).
#
# Exit codes:
#   0  read OK (also when no event is newer than --since)
#   1  usage error (unknown flag / missing or invalid owner/repo, epic or seq)
#   2  no log for this epic (never written: logging off, or the epic not yet seen)
#
# Env:
#   RUN_ISSUES_LOG_DIR  log directory (default: the pollers' log dir, lib/paths.sh)

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Windows/Git Bash: LF jq output (lib/jq-binary.sh).
# shellcheck source=lib/jq-binary.sh
. "$HERE/lib/jq-binary.sh"
# shellcheck source=lib/epic-log.sh
. "$HERE/lib/epic-log.sh"

usage() {
  sed -n '3,5p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit "${1:-1}"
}

OWNER_REPO=""
EPIC=""
SINCE=0
FORMAT="json"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner-repo) OWNER_REPO="${2:-}"; shift 2 || usage 1 ;;
    --epic)       EPIC="${2:-}"; shift 2 || usage 1 ;;
    --since)      SINCE="${2:-}"; shift 2 || usage 1 ;;
    --json)       FORMAT="json"; shift ;;
    --text)       FORMAT="text"; shift ;;
    -h|--help)    sed -n '3,5p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "epic-log: unknown argument '$1'" >&2; usage 1 ;;
  esac
done

EPIC="${EPIC#\#}"
case "$SINCE" in ''|*[!0-9]*) echo "epic-log: --since must be a non-negative integer" >&2; exit 1 ;; esac
if ! LOG="$(epic_log_path "$OWNER_REPO" "$EPIC")"; then
  echo "epic-log: --owner-repo <owner/repo> and a numeric --epic are required" >&2
  usage 1
fi
if [ ! -f "$LOG" ]; then
  echo "epic-log: no event log for $OWNER_REPO #$EPIC ($LOG)" >&2
  exit 2
fi

# One epic's log is small (one line per change), so a full pass over it is
# bounded by that epic's own history — unlike state.jsonl (CLAUDE.md §5.3).
# A malformed line is skipped, never fatal.
if [ "$FORMAT" = "text" ]; then
  jq -R -r --argjson s "$SINCE" '
    fromjson? // empty
    | select((.seq | type) == "number" and .seq > $s)
    | "#\(.seq) \(.ts) [\(.luokka)] \(.laji) \(if .lapsi == null then "-" else "#\(.lapsi)" end) \(.viesti)"' "$LOG"
else
  jq -R -c --argjson s "$SINCE" '
    fromjson? // empty
    | select((.seq | type) == "number" and .seq > $s)' "$LOG"
fi
exit 0
