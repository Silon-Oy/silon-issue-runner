#!/usr/bin/env bash
# lib/behavior-notice.sh — surface `Behavior-Change:` commit trailers on the
# operator's own machine (issue #496).
#
# WHY THIS EXISTS. self-update.sh moves the installed code unattended. When a
# merged commit turns on, by default, new behaviour that is visible in the
# watched repos (issues, comments, labels, PRs, runs), the operator used to learn
# about it only from the target repos — an Actions run and a new file nobody on
# this machine had asked for. The rule (CLAUDE.md §9) is that such a commit
# carries a `Behavior-Change: <sentence>` trailer; this module is the reader.
#
# THE OBSERVATION IS BOUND TO STATE, NOT TO THE PULL. Each scan compares the
# installed HEAD with the last HEAD it saw. That covers both install models: a
# dev clone (the pull moves HEAD) and a maintainer submodule (the pin bump moves
# it, self-update never pulls there).
#
# ONE MODULE, BOTH SIDES (single-rule). The writer (self-update.sh) and the
# reader (status.sh) take the file paths and the window rule from here, so they
# cannot disagree about where notices live or which of them are recent.
#
# Files, both in the log directory (the convention of lib/rate-limit.sh):
#   .behavior-notice-head      one line: the last HEAD a scan saw
#   .behavior-notices.jsonl    one object per noticed commit:
#                              {sha, short_sha, text, seen_at, seen_at_iso}
#
# Ordering (idempotent-retry): the notice file is replaced first, the HEAD state
# second. A tick cut between the two re-reads the same range next time, and the
# full-SHA dedup keeps the commit from being recorded twice. Both writes are
# temp file in the same directory + rename (atomic-write).
#
# Defines functions only; no top-level work. Sourcing is side-effect-free.

_BEHAVIOR_NOTICE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=paths.sh
. "$_BEHAVIOR_NOTICE_DIR/paths.sh"

BEHAVIOR_NOTICE_DAYS_DEFAULT=30

_behavior_notice_dir() {
  printf '%s' "${RUN_ISSUES_LOG_DIR:-$(default_log_dir)}"
}

# behavior_notice_state_file — path of the last-seen-HEAD state file.
behavior_notice_state_file() {
  printf '%s/.behavior-notice-head' "$(_behavior_notice_dir)"
}

# behavior_notice_file — path of the JSONL notice file.
behavior_notice_file() {
  printf '%s/.behavior-notices.jsonl' "$(_behavior_notice_dir)"
}

# _behavior_notice_log <text> — the caller's `log` when it has one, else stderr.
_behavior_notice_log() {
  if declare -F log >/dev/null 2>&1; then
    log "$@"
  else
    printf '%s\n' "$*" >&2
  fi
}

# _behavior_notice_write_atomic <path> — stdin to <path> via a temp file in the
# same directory and a rename. Returns non-zero (target untouched) on failure.
_behavior_notice_write_atomic() {
  local path="$1" dir tmp
  dir=$(dirname "$path")
  mkdir -p "$dir" 2>/dev/null || return 1
  tmp=$(mktemp "$dir/.behavior-notice.XXXXXX") || return 1
  if cat > "$tmp" && mv -f "$tmp" "$path"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# behavior_notice_scan <home> [<now-epoch>] — read Behavior-Change trailers from
# the commits between the last seen HEAD and the current HEAD of <home>, record
# new ones in the notice file and log `NOTICE behavior change: <short> <text>`
# for each. Always returns 0: nothing here may fail a self-update tick.
behavior_notice_scan() {
  local home="$1" now="${2:-$(date -u +%s)}"
  local state notices head last raw sha text short existing new_lines="" iso
  command -v git >/dev/null 2>&1 || return 0
  command -v jq >/dev/null 2>&1 || return 0
  state=$(behavior_notice_state_file)
  notices=$(behavior_notice_file)

  head=$(git -C "$home" rev-parse --verify -q HEAD 2>/dev/null) || return 0
  [ -n "$head" ] || return 0

  last=""
  [ -f "$state" ] && last=$(head -n 1 "$state" 2>/dev/null | tr -d '[:space:]')

  # First scan on this machine: remember HEAD, announce no history.
  if [ -z "$last" ]; then
    printf '%s\n' "$head" | _behavior_notice_write_atomic "$state" || true
    return 0
  fi
  [ "$last" = "$head" ] && return 0

  if ! git -C "$home" merge-base --is-ancestor "$last" "$head" 2>/dev/null; then
    _behavior_notice_log "NOTE behavior-change scan: last seen ${last:0:12} is not an ancestor of HEAD ${head:0:12} — resetting"
    printf '%s\n' "$head" | _behavior_notice_write_atomic "$state" || true
    return 0
  fi

  # %x1f separates the sha from the trailer text, %x1e ends a record: trailer
  # values can span lines, so newline is not a usable record separator.
  raw=$(git -C "$home" log --reverse \
    --format='%H%x1f%(trailers:key=Behavior-Change,valueonly,separator=%x20)%x1e' \
    "$last..$head" 2>/dev/null) || return 0   # state untouched -> retry next tick

  existing=""
  if [ -s "$notices" ]; then
    existing=$(jq -Rr 'fromjson? // empty | .sha // empty' "$notices" 2>/dev/null) || existing=""
  fi
  iso=$(date -u -r "$now" +%FT%TZ 2>/dev/null || date -u -d "@$now" +%FT%TZ 2>/dev/null || date -u +%FT%TZ)

  while IFS=$'\x1f' read -r -d $'\x1e' sha text; do
    sha=$(printf '%s' "$sha" | tr -d '[:space:]')
    [ -n "$sha" ] || continue
    text=$(printf '%s' "$text" | tr '\n\r\t' '   ' | sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//')
    [ -n "$text" ] || continue
    if [ -n "$existing" ] && printf '%s\n' "$existing" | grep -qxF "$sha"; then
      continue
    fi
    short="${sha:0:7}"
    new_lines+="$(jq -nc --arg sha "$sha" --arg short "$short" --arg text "$text" \
      --argjson now "$now" --arg iso "$iso" \
      '{sha: $sha, short_sha: $short, text: $text, seen_at: $now, seen_at_iso: $iso}')"$'\n'
    existing+=$'\n'"$sha"
    _behavior_notice_log "NOTICE behavior change: $short $text"
  done <<< "$raw"

  if [ -n "$new_lines" ]; then
    if ! { [ -f "$notices" ] && cat "$notices"; printf '%s' "$new_lines"; } \
         | _behavior_notice_write_atomic "$notices"; then
      _behavior_notice_log "NOTE behavior-change scan: could not write $notices — will retry next tick"
      return 0   # state untouched: the next tick re-reads the same range
    fi
  fi
  printf '%s\n' "$head" | _behavior_notice_write_atomic "$state" || true
  return 0
}

# behavior_notice_recent_json <now-epoch> [<days>] — JSON array of the notices
# seen within the last <days> days (default 30; anything not a non-negative
# integer falls back to it), oldest first. Each element is built from named
# fields only (allowlist-output). Missing/unreadable file or broken lines => [].
behavior_notice_recent_json() {
  local now="$1" days="${2:-$BEHAVIOR_NOTICE_DAYS_DEFAULT}" f out
  case "$days" in ''|*[!0-9]*) days=$BEHAVIOR_NOTICE_DAYS_DEFAULT ;; esac
  case "$now" in ''|*[!0-9]*) now=$(date -u +%s) ;; esac
  f=$(behavior_notice_file)
  if [ ! -s "$f" ] || ! command -v jq >/dev/null 2>&1; then
    printf '[]'
    return 0
  fi
  out=$(jq -Rnc --argjson now "$now" --argjson days "$days" '
    [inputs | fromjson? // empty
     | select(type == "object" and (.seen_at | type) == "number"
              and (.sha | type) == "string")
     | select(.seen_at >= ($now - $days * 86400))
     | {sha: .sha, short_sha: (.short_sha // .sha[0:7]),
        text: (.text // ""), seen_at: .seen_at}]
    | sort_by(.seen_at)' "$f" 2>/dev/null) || out=""
  [ -n "$out" ] || out='[]'
  printf '%s' "$out"
}
