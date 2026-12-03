#!/usr/bin/env bash
# epic-add-child.sh — add one child issue to a RUNNING epic (issue #508).
#
# Usage:
#   epic-add-child.sh <epic-N> --title <title> --body-file <file>
#                     [--blocked-by <n,n>] [--run-path light-run|heavy-run]
#                     [--repo <path>] [--remote <name>] [--auto] [--dry-run]
#
# Replaces four hand-made steps (issue, sub-issue link, dependency, tracking)
# with one command. The writes go through lib/epic-write.sh in its order:
# issue → sub-issue link → blocked_by. The child is created with `wip` and
# released only after every dependency landed, so a failed write never leaves a
# runnable child: the poller's propagation skips `wip` (lib/epic.sh). This
# command never writes a pickup label itself — a running epic's poller brings
# it on the next tick, and the child set refreshes from the native link.
#
# It does NOT decide WHAT to add: the need comes from a review or a human.
#
# Who adds: the automation when --auto is given or RUN_ISSUES_AUTO=1, a human
# otherwise. An automation add carries a marker in the child's body and is
# capped per epic (RUN_ISSUES_EPIC_ADD_CHILD_MAX); the count is read from
# GitHub (the epic's sub-issues carrying the marker), never from local state.
# A human add carries no marker and is not capped.
#
# Plan-then-apply: every validation (epic open and labelled `epic`, body
# readable, cap, duplicate title, blockers readable) runs before the first
# write. --dry-run prints the plan and the cap reading and writes nothing.
#
# Exit codes (own space):
#   0  child added (every write landed), or --dry-run plan printed
#   1  usage error (bad flag / missing or non-numeric epic / missing title or
#      body file / unreadable body file / bad --run-path / bad --repo or --remote)
#   2  epic issue not found, not open, or not labelled `epic` — nothing written
#   3  refused: the automation cap is full, or an open child with the same
#      title already exists — nothing written
#   4  read failure (epic, sub-issues or a blocker) — fail-closed, nothing written
#   5  creating the child issue failed — nothing written
#   6  partial: the child exists but a sub-issue link, a dependency or the wip
#      removal failed; the child keeps `wip` (never picked up) and the epic
#      comment names the failed write
#
# Env:
#   RUN_ISSUES_EPIC_ADD_CHILD_MAX  automation cap per epic (default 2)
#   RUN_ISSUES_AUTO                1 = the adder is the automation (like --auto)
#   RUN_ISSUES_EPIC_LOG            1 = also append the add to the epic event log
#                                  (lib/epic-log.sh, when shipped)

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Windows/Git Bash: LF jq output. Sourced first (lib/jq-binary.sh).
# shellcheck source=lib/jq-binary.sh
. "$HERE/lib/jq-binary.sh"
# shellcheck source=lib/git-repo.sh
. "$HERE/lib/git-repo.sh"

usage() {
  sed -n '3,7p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-1}"
}
die_usage() { echo "epic-add-child: $*" >&2; usage 1; }

EPIC=""; TITLE=""; BODY_FILE=""; BLOCKERS=""; RUN_PATH=""
REPO_ROOT=""; REMOTE=""; AUTO=0; DRY_RUN=0
[ "${RUN_ISSUES_AUTO:-0}" = "1" ] && AUTO=1

while [ "$#" -gt 0 ]; do
  case "$1" in
    --title)      [ "$#" -ge 2 ] || die_usage "--title needs a value"; TITLE="$2"; shift 2 ;;
    --body-file)  [ "$#" -ge 2 ] || die_usage "--body-file needs a value"; BODY_FILE="$2"; shift 2 ;;
    --blocked-by) [ "$#" -ge 2 ] || die_usage "--blocked-by needs a value"; BLOCKERS="$2"; shift 2 ;;
    --run-path)   [ "$#" -ge 2 ] || die_usage "--run-path needs a value"; RUN_PATH="$2"; shift 2 ;;
    --repo)       [ "$#" -ge 2 ] || die_usage "--repo needs a value"; REPO_ROOT="$2"; shift 2 ;;
    --remote)     [ "$#" -ge 2 ] || die_usage "--remote needs a value"; REMOTE="$2"; shift 2 ;;
    --auto)       AUTO=1; shift ;;
    --dry-run)    DRY_RUN=1; shift ;;
    -h|--help)    usage 0 ;;
    --*)          die_usage "unknown flag '$1'" ;;
    *)
      [ -z "$EPIC" ] || die_usage "unexpected argument '$1' (epic already given as '$EPIC')"
      EPIC="$1"; shift ;;
  esac
done

EPIC="${EPIC#\#}"
case "$EPIC" in ''|*[!0-9]*) die_usage "epic issue number is required (e.g. epic-add-child.sh 101 …)" ;; esac
[ -n "$TITLE" ] || die_usage "--title is required"
[ -n "$BODY_FILE" ] || die_usage "--body-file is required"
[ -f "$BODY_FILE" ] && [ -r "$BODY_FILE" ] || die_usage "body file '$BODY_FILE' is not readable"
case "$RUN_PATH" in ''|light-run|heavy-run) ;; *) die_usage "--run-path must be light-run or heavy-run (got '$RUN_PATH')" ;; esac
BLOCKERS="$(printf '%s' "$BLOCKERS" | tr -d ' #')"
case "$BLOCKERS" in *[!0-9,]*) die_usage "--blocked-by takes issue numbers, comma-separated (got '$BLOCKERS')" ;; esac

MAX="${RUN_ISSUES_EPIC_ADD_CHILD_MAX:-2}"
case "$MAX" in ''|*[!0-9]*) die_usage "RUN_ISSUES_EPIC_ADD_CHILD_MAX must be a non-negative integer (got '$MAX')" ;; esac

[ -n "$REPO_ROOT" ] || REPO_ROOT="$(pwd)"
is_git_repo_root "$REPO_ROOT" || die_usage "'$REPO_ROOT' is not a git repository (pass --repo <path>)"
REPO_ROOT="${REPO_ROOT%/}"

# shellcheck source=lib/git-remote.sh
. "$HERE/lib/git-remote.sh"
OWNER_REPO="$(resolve_remote_to_owner_repo "$REPO_ROOT" "${REMOTE:-origin}")" \
  || die_usage "remote '${REMOTE:-origin}' missing or its URL is un-parseable in $REPO_ROOT"

# shellcheck source=lib/epic-write.sh
. "$HERE/lib/epic-write.sh"
# shellcheck source=lib/issue.sh
. "$HERE/lib/issue.sh"
set +e   # libraries may set -e; failures are handled below, never aborted on

ADDER="ihminen"; [ "$AUTO" -eq 1 ] && ADDER="automaatio"

# ======================================================================
# VALIDATION (plan phase) — reads only, writes nothing.
# ======================================================================
if ! EPIC_RAW=$(labels_gh api "repos/$OWNER_REPO/issues/$EPIC" 2>&1); then
  if printf '%s' "$EPIC_RAW" | grep -qE 'HTTP 404|404:|Not Found'; then
    echo "epic-add-child: epic #$EPIC not found in $OWNER_REPO" >&2; exit 2
  fi
  echo "epic-add-child: could not read epic #$EPIC in $OWNER_REPO — refusing (fail-closed)" >&2; exit 4
fi
EPIC_STATE="$(printf '%s' "$EPIC_RAW" | jq -r '.state // "" | ascii_downcase' 2>/dev/null)"
[ -n "$EPIC_STATE" ] || { echo "epic-add-child: epic #$EPIC answer is unreadable — refusing (fail-closed)" >&2; exit 4; }
if [ "$EPIC_STATE" != "open" ]; then
  echo "epic-add-child: epic #$EPIC is not open (state=$EPIC_STATE) — nothing added" >&2; exit 2
fi
if ! printf '%s' "$EPIC_RAW" | jq -e '([.labels[]?.name] | index("epic")) != null and (has("pull_request") | not)' >/dev/null 2>&1; then
  echo "epic-add-child: #$EPIC is not an epic (no 'epic' label) — nothing added" >&2; exit 2
fi

if ! SUBS="$(epic_write_read_sub_issues "$OWNER_REPO" "$EPIC")"; then
  echo "epic-add-child: could not read the sub-issues of epic #$EPIC — refusing (fail-closed)" >&2; exit 4
fi

DUP="$(epic_write_open_child_titled "$SUBS" "$TITLE")"
if [ -n "$DUP" ]; then
  echo "epic-add-child: epic #$EPIC already has an open child #$DUP titled '$TITLE' — nothing added" >&2; exit 3
fi

COUNT=""
if [ "$AUTO" -eq 1 ]; then
  if ! COUNT="$(epic_write_added_child_count "$SUBS" "$EPIC")"; then
    echo "epic-add-child: could not count the automation's additions to epic #$EPIC — refusing (fail-closed)" >&2; exit 4
  fi
  if [ "$COUNT" -ge "$MAX" ]; then
    echo "epic-add-child: automation cap reached for epic #$EPIC ($COUNT/$MAX) — nothing added; a human may still add" >&2; exit 3
  fi
fi

LABELS="$RUN_PATH"

echo "epic-add-child: epic #$EPIC ($OWNER_REPO), lisääjä: $ADDER"
echo "  child:      $TITLE"
echo "  labels:     ${LABELS:-(none)} + wip until the dependencies land"
echo "  blocked_by: ${BLOCKERS:-(none)}"
[ "$AUTO" -eq 1 ] && echo "  cap:        $COUNT/$MAX automation additions so far"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "epic-add-child: --dry-run — nothing written"
  exit 0
fi

# ======================================================================
# APPLY
# ======================================================================
WORK="$(mktemp -d "${TMPDIR:-/tmp}/epic-add-child.XXXXXX")" || exit 4
trap 'rm -rf "$WORK"' EXIT

cp "$BODY_FILE" "$WORK/body"
if [ "$AUTO" -eq 1 ]; then
  printf '\n\n%s\n' "$(epic_added_child_marker "$EPIC")" >> "$WORK/body"
fi

epic_write_add_child "$OWNER_REPO" "$EPIC" "$TITLE" "$WORK/body" "$LABELS" "$BLOCKERS"
RC=$?

# Nothing was written (blocker unreadable / create failed): no comment to make.
if [ "$RC" -eq 4 ] || [ "$RC" -eq 5 ]; then
  echo "epic-add-child: ${EPIC_WRITE_FAILED_STEP:-write failed} — nothing written" >&2
  exit "$RC"
fi

CHILD="$EPIC_WRITE_ADDED_NUMBER"
if [ "$RC" -eq 0 ]; then TILA="lisatty"; else TILA="osittainen"; fi

# ---------- record: epic comment ----------
{
  if [ "$RC" -eq 0 ]; then
    printf 'Epiciin lisättiin alaissue #%s.\n\n' "$CHILD"
  else
    printf 'Epiciin lisättiin alaissue #%s, mutta kirjoitus jäi kesken: **%s** epäonnistui. Lapsella on `wip`-label, joten sitä ei poimita ajoon ennen kuin puuttuva kirjoitus on tehty ja `wip` poistettu käsin.\n\n' \
      "$CHILD" "$EPIC_WRITE_FAILED_STEP"
  fi
  printf -- '- Lisääjä: %s\n' "$ADDER"
  if [ -n "$BLOCKERS" ]; then
    printf -- '- Estäjät: %s\n' "$(printf '%s' "$BLOCKERS" | sed 's/\([0-9][0-9]*\)/#\1/g; s/,/, /g')"
  else
    printf -- '- Estäjät: ei\n'
  fi
  [ -n "$RUN_PATH" ] && printf -- '- Ajopolku: `%s`\n' "$RUN_PATH"
  [ "$AUTO" -eq 1 ] && printf -- '- Automaation lisäyksiä tähän epiciin: %s/%s\n' "$((COUNT + 1))" "$MAX"
} > "$WORK/comment"
if ! comment_issue "$REPO_ROOT" "$EPIC" "$(cat "$WORK/comment")" "$OWNER_REPO" "${REMOTE:-origin}" >/dev/null 2>&1; then
  echo "epic-add-child: WARNING: the comment on epic #$EPIC could not be posted" >&2
fi

# ---------- record: epic event log (opt-in, best-effort) ----------
if [ "${RUN_ISSUES_EPIC_LOG:-0}" = "1" ]; then
  if ! declare -F epic_log_append >/dev/null 2>&1 && [ -f "$HERE/lib/epic-log.sh" ]; then
    # shellcheck source=/dev/null
    . "$HERE/lib/epic-log.sh"
    set +e
  fi
  if declare -F epic_log_append >/dev/null 2>&1; then
    if [ "$RC" -eq 0 ]; then LUOKKA="eteneminen"; else LUOKKA="huomio"; fi
    EVENT="$(jq -n -c --arg luokka "$LUOKKA" --argjson lapsi "$CHILD" --arg lisaaja "$ADDER" \
      --arg estajat "$BLOCKERS" --arg tila "$TILA" --arg epaonnistui "$EPIC_WRITE_FAILED_STEP" \
      '{laji: "lapsi_lisatty", luokka: $luokka, lapsi: $lapsi,
        viesti: ("alaissue #\($lapsi) lisätty epiciin" + (if $epaonnistui != "" then " osittain: \($epaonnistui) epäonnistui" else "" end)),
        tiedot: {lisaaja: $lisaaja,
                 estajat: [$estajat | split(",")[] | select(length > 0) | tonumber],
                 tila: $tila}}')"
    epic_log_append "$OWNER_REPO" "$EPIC" "$EVENT" || true
  else
    echo "epic-add-child: RUN_ISSUES_EPIC_LOG=1 but the epic event log (lib/epic-log.sh) is not installed — comment only" >&2
  fi
fi

if [ "$RC" -eq 0 ]; then
  echo "epic-add-child: added #$CHILD to epic #$EPIC"
else
  echo "epic-add-child: PARTIAL — #$CHILD keeps wip: $EPIC_WRITE_FAILED_STEP failed" >&2
fi
exit "$RC"
