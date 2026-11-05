#!/usr/bin/env bash
# lib/tick-log.sh — one machine-readable JSON line per watcher tick (issue #444).
#
# WHY. pr-watch.sh only wrote free-form text, so a watcher that repeated the same
# useless action every tick looked healthy from the outside: it ran on time.
# Before #443 a draft PR was merge-attempted ~500 times in three days and nothing
# in the text log could be counted. One JSON line per tick makes the stuck
# signature queryable: merge attempts accumulate while merges and state changes
# stay at zero.
#
# Two pieces, deliberately separate:
#   - pr_watch_tick_log_path: the ONE place the file path is resolved. The
#     watcher (writer) and the PR-watch poller (rotator) both call it, so they
#     cannot disagree about which file is the tick log (single-rule).
#   - json_line_append: the generic "append one JSON line to a file" mechanism.
#     It knows nothing about the watcher; a sibling (e.g. a poller tick line)
#     can reuse it as is. The record's fields stay with the caller.
#
# Requires lib/paths.sh (default_log_dir). Defines functions only; no `set`.

# pr_watch_tick_log_path — print the tick log path.
# PR_WATCH_TICK_LOG wins; unset OR empty means the default under the log dir.
pr_watch_tick_log_path() {
  if [ -n "${PR_WATCH_TICK_LOG:-}" ]; then
    printf '%s' "$PR_WATCH_TICK_LOG"
  else
    printf '%s/pr-watch-ticks.jsonl' "${RUN_ISSUES_LOG_DIR:-$(default_log_dir)}"
  fi
}

# json_line_append <file> <json-line> — append ONE line, always return 0.
#
# A single `printf '%s\n' … >>` is one write(2) on an O_APPEND descriptor, so
# concurrent writers (one watcher per repo and remote) never interleave within a
# line short of PIPE_BUF (atomic-write). A failure is reported on stderr and
# swallowed: a log that cannot be written must never fail the work it records.
json_line_append() {
  local f="$1" line="$2" dir
  dir=$(dirname "$f")
  if ! { mkdir -p "$dir" && printf '%s\n' "$line" >>"$f"; } 2>/dev/null; then
    printf 'json_line_append: write failed: %s\n' "$f" >&2
  fi
  return 0
}
