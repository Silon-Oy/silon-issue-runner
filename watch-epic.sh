#!/usr/bin/env bash
# watch-epic.sh — a human's window into a supervised epic (issue #511).
#
# Usage:
#   watch-epic.sh --epic <N> [--owner-repo <owner/repo>] [--enable] [--mark <seq>] [--text|--json]
#
# The poller supervises an epic without any session (lib/epic-supervise.sh);
# this is the read side a Claude session (/issue-runner:watch-epic) uses to show
# a human what is going on and to catch up on what happened while it was away.
#
#   default        print a short snapshot of the epic (from the log's state file)
#                  and the events after this window's cursor, then the lines
#                  WATCH_EPIC_LOG=<path>  and  WATCH_EPIC_LAST_SEQ=<n>
#   --enable       first add the `supervised` label if the epic lacks it — with
#                  the caller's OWN gh identity, never the runner's App: the
#                  poller only trusts the label when a human added it
#   --mark <seq>   only move the cursor to max(cursor, seq) and exit; a session
#                  calls this once the events up to <seq> were shown to a human
#   --text|--json  event format, passed to epic-log.sh (default: --text)
#
# Read-only towards the log directory: the cursor lives in the XDG state dir
# ($XDG_STATE_HOME/run-issues/watch-epic/<owner>__<repo>__<N>.seq), one file per
# epic, so a new or compacted session resumes from it. Several windows on one
# epic are fine: each only reads, and every supervision action runs in the
# poller under its own lock. This script never acts on the epic otherwise.
#
# Exit codes:
#   0  OK (also: no log yet — logging off or no change seen; that is reported)
#   1  usage error (unknown flag / missing or invalid epic, owner/repo or seq)
#   2  --enable: the issue is not an open epic (missing, closed or no `epic` label)
#   3  --enable: reading or writing the epic's labels on GitHub failed
#   4  writing the cursor file failed
#
# Env:
#   RUN_ISSUES_LOG_DIR  log directory the epic log is read from (lib/paths.sh default)
#   XDG_STATE_HOME      base of the cursor directory (default: ~/.local/state)
#   RUN_ISSUES_EPIC_LOG read only to warn when the log is missing and logging looks off

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Windows/Git Bash: LF jq output (lib/jq-binary.sh).
# shellcheck source=lib/jq-binary.sh
. "$HERE/lib/jq-binary.sh"
# shellcheck source=lib/epic-log.sh
. "$HERE/lib/epic-log.sh"
# shellcheck source=lib/labels.sh
. "$HERE/lib/labels.sh"
# SUPERVISED_LABEL — the one literal (side-effect-free to source).
[ -n "${SUPERVISED_LABEL:-}" ] || . "$HERE/lib/status-github.sh"

# The label write MUST go out under the human's gh identity: unset the App
# routing indirection even if an outer process exported it.
unset LABELS_GH_FN

usage() {
  sed -n '3,5p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit "${1:-1}"
}

# watch_cursor_path <owner/repo> <epic> — this epic's cursor file. The file name
# follows the log's own naming rule (_epic_log_base), only the directory differs.
watch_cursor_path() {
  local b
  b="$(_epic_log_base "$1" "$2")" || return 1
  printf '%s/run-issues/watch-epic/%s.seq' "$(_paths_xdg_state_home)" "$(basename "$b")"
}

# watch_cursor_read <owner/repo> <epic> — the stored seq; 0 when the file is
# missing or holds anything but a non-negative integer.
watch_cursor_read() {
  local f v=""
  f="$(watch_cursor_path "$1" "$2")" || { printf '0'; return 0; }
  [ -f "$f" ] && IFS= read -r v <"$f" 2>/dev/null
  case "$v" in ''|*[!0-9]*) v=0 ;; esac
  printf '%s' "$((10#$v))"
}

# watch_cursor_write <owner/repo> <epic> <seq> — store max(current, seq) with
# mktemp + mv -f in the same directory (atomic-write): the cursor only grows, so
# a repeated or out-of-order mark never shows an event twice (idempotent-retry).
# The read-compare-write runs under a short mkdir lock next to the cursor, so two
# windows marking at once cannot let the lower value land last. A holder keeps it
# for one read and one rename; ~5 s of waiting means it died, and it is taken over.
watch_cursor_write() {
  local or="$1" n="$2" seq="$3" f cur tmp lock i=0 rc=1
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  f="$(watch_cursor_path "$or" "$n")" || return 1
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 1
  lock="$f.lock"
  until mkdir "$lock" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 50 ]; then
      rm -rf "$lock" 2>/dev/null
      mkdir "$lock" 2>/dev/null || return 1
      break
    fi
    sleep 0.1
  done
  cur="$(watch_cursor_read "$or" "$n")"
  if [ "$((10#$seq))" -le "$cur" ]; then
    rc=0
  elif tmp="$(mktemp "$f.XXXXXX" 2>/dev/null)"; then
    if printf '%s\n' "$((10#$seq))" >"$tmp" && mv -f "$tmp" "$f"; then
      rc=0
    else
      rm -f "$tmp" 2>/dev/null
    fi
  fi
  rmdir "$lock" 2>/dev/null
  return "$rc"
}

# _watch_gh <args…> — gh bounded by a timeout when one is available
# (external-timeout); plain gh otherwise.
_watch_gh() {
  local tb
  tb="$(_epic_log_timeout_bin 2>/dev/null)"
  if [ -n "$tb" ]; then
    "$tb" 30 gh "$@"
  else
    gh "$@"
  fi
}

# _watch_label_gh — labels_gh's target for the write: the same bounded gh.
_watch_label_gh() { _watch_gh "$@"; }

OWNER_REPO=""
EPIC=""
ENABLE=0
MARK=""
FORMAT="text"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner-repo) OWNER_REPO="${2:-}"; shift 2 || usage 1 ;;
    --epic)       EPIC="${2:-}"; shift 2 || usage 1 ;;
    --enable)     ENABLE=1; shift ;;
    --mark)       MARK="${2:-}"; shift 2 || usage 1 ;;
    --json)       FORMAT="json"; shift ;;
    --text)       FORMAT="text"; shift ;;
    -h|--help)    sed -n '3,5p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "watch-epic: unknown argument '$1'" >&2; usage 1 ;;
  esac
done

EPIC="${EPIC#\#}"
case "$EPIC" in ''|*[!0-9]*) echo "watch-epic: --epic <N> (a number) is required" >&2; usage 1 ;; esac
if [ -z "$OWNER_REPO" ]; then
  OWNER_REPO="$(_watch_gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)"
fi
if ! LOG="$(epic_log_path "$OWNER_REPO" "$EPIC")"; then
  echo "watch-epic: could not resolve owner/repo (give --owner-repo <owner/repo>)" >&2
  exit 1
fi
STATE="$(epic_log_state_path "$OWNER_REPO" "$EPIC")"

# --- --mark: move the cursor and stop -----------------------------------------
if [ -n "$MARK" ]; then
  case "$MARK" in *[!0-9]*) echo "watch-epic: --mark must be a non-negative integer" >&2; exit 1 ;; esac
  if ! watch_cursor_write "$OWNER_REPO" "$EPIC" "$MARK"; then
    echo "watch-epic: could not write the cursor $(watch_cursor_path "$OWNER_REPO" "$EPIC")" >&2
    exit 4
  fi
  echo "WATCH_EPIC_CURSOR=$(watch_cursor_read "$OWNER_REPO" "$EPIC")"
  exit 0
fi

# --- supervision switch ---------------------------------------------------------
# One read of the epic's state and labels: "<state>\t<has epic>\t<has supervised>".
SUPERVISED="tuntematon"
info="$(_watch_gh api "repos/$OWNER_REPO/issues/$EPIC" \
  --jq "[.state, ([.labels[].name] | index(\"epic\") != null), ([.labels[].name] | index(\"$SUPERVISED_LABEL\") != null)] | @tsv" \
  2>/dev/null)"
rc=$?
if [ "$rc" -eq 0 ] && [ -n "$info" ]; then
  IFS=$'\t' read -r gh_state gh_is_epic gh_sup <<<"$info"
  case "$gh_sup" in true) SUPERVISED="päällä" ;; false) SUPERVISED="pois" ;; esac
else
  gh_state=""; gh_is_epic=""
fi

if [ "$ENABLE" -eq 1 ]; then
  if [ "$rc" -ne 0 ] || [ -z "$info" ]; then
    echo "watch-epic: could not read $OWNER_REPO #$EPIC from GitHub" >&2
    exit 3
  fi
  if [ "$gh_state" != "open" ] || [ "$gh_is_epic" != "true" ]; then
    echo "watch-epic: $OWNER_REPO #$EPIC is not an open epic (state=$gh_state, epic label=$gh_is_epic)" >&2
    exit 2
  fi
  if [ "$SUPERVISED" = "pois" ]; then
    if ! LABELS_GH_FN=_watch_label_gh labels_add "$OWNER_REPO" "$EPIC" "$SUPERVISED_LABEL"; then
      echo "watch-epic: adding the '$SUPERVISED_LABEL' label failed" >&2
      exit 3
    fi
    SUPERVISED="päällä (kytketty nyt)"
  fi
fi

# --- snapshot (named fields only: allowlist-output) -------------------------
echo "== Epic $OWNER_REPO #$EPIC =="
echo "Valvonta ($SUPERVISED_LABEL): $SUPERVISED"
if [ -f "$STATE" ]; then
  jq -r '
    "Lukutila: " + (if .fetch_failed == true then "haku epäonnistui (näkymä voi olla vanha)"
                    elif .absent == true then "epic ei enää auki tai ei epic"
                    else "ok" end)
      + (if .done == true then " — kaikki lapset suljettu" else "" end),
    ( (.children // []) | "Lapsia: \(length), suljettu: \([.[] | select(.state == "closed")] | length)" ),
    ( (.children // [])[]
      | "  #\(.number) [\(.state)]"
        + (if .run == null then " ei ajoa"
           else " ajo: \(.run.class // "-")"
                + (if (.run.class_reason // "") != "" then " (\(.run.class_reason))" else "" end)
                + (if (.run.pr_url // "") != "" then " PR: \(.run.pr_url)"
                     + (if .run.merged == true then " (mergetty)"
                        elif (.run.verdict // "") != "" then " [\(.run.verdict)]" else "" end)
                   else "" end)
           end)
        + (if (.repo // "") != "" and .repo != $or then " (\(.repo))" else "" end) )' \
    --arg or "$OWNER_REPO" "$STATE" 2>/dev/null \
    || echo "Tilannekuva: tilatiedosto ei ole luettavissa ($STATE)"
else
  echo "Tilannekuva: ei vielä tilaa — poller ei ole nähnyt epiciä."
fi

# --- events after the cursor --------------------------------------------------
CURSOR="$(watch_cursor_read "$OWNER_REPO" "$EPIC")"
LAST="$CURSOR"
echo "== Tapahtumat kohdasta #$CURSOR eteenpäin =="
if [ -f "$LOG" ]; then
  events="$("$HERE/epic-log.sh" --owner-repo "$OWNER_REPO" --epic "$EPIC" --since "$CURSOR" "--$FORMAT")"
  if [ -n "$events" ]; then
    printf '%s\n' "$events"
    # The highest seq comes from the SAME output that was printed, so an event
    # appended in between is never counted as seen.
    if [ "$FORMAT" = "json" ]; then
      top="$(printf '%s\n' "$events" | jq -s '[.[].seq | numbers] | max // 0' 2>/dev/null)"
    else
      top="$(printf '%s\n' "$events" | sed -n 's/^#\([0-9][0-9]*\) .*/\1/p' | sort -n | tail -n 1)"
    fi
    case "$top" in ''|*[!0-9]*) top="$CURSOR" ;; esac
    [ "$top" -gt "$LAST" ] && LAST="$top"
  else
    echo "(ei uusia tapahtumia)"
  fi
else
  echo "(lokia ei vielä ole: loki syntyy pollerin ensimmäisestä havaitsemasta muutoksesta)"
  if [ "${RUN_ISSUES_EPIC_LOG:-}" != "1" ]; then
    echo "Huom: RUN_ISSUES_EPIC_LOG ei ole tässä ympäristössä 1. Jos se ei ole päällä pollerin poller.env-tiedostossa, lokia ei kirjoiteta eikä valvonta toimi."
  fi
fi

echo "WATCH_EPIC_LOG=$LOG"
echo "WATCH_EPIC_LAST_SEQ=$LAST"
exit 0
