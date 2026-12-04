#!/usr/bin/env bash
# lib/prompt-fence.sh — fence untrusted text inside an agent prompt so the text
# cannot close the fence (issue #526).
#
# WHY. Several prompts embed text a PR controls — a command's output run in
# the PR's head, a sibling PR's diff. A FIXED fence (```` or ```) is an
# injection hole: the embedded text prints the same fence on its own line,
# and everything after it reads as prompt text — e.g. an instruction to answer
# CLEAN — to the reviewer and to the verifier.
#
# The rule (CommonMark): a closing code fence must be at least as long as the
# opening one. A fence one backtick longer than the longest backtick run
# anywhere in the text therefore cannot be closed from inside the text. The
# position of the run within a line does not matter — counting every run is
# simpler and only ever errs on the long side. Minimum length 4, so text
# without backticks keeps the shape prompts used before.
#
# This is the single implementation of that rule (single-rule): every place
# that embeds PR-controlled text in a prompt uses prompt_fenced_block.
#
# Pure functions, no state. Defines functions only.

# prompt_fence <text> — prints the fence (backticks only, no newline) for
# <text>: max(4, longest backtick run in <text> + 1) backticks.
prompt_fence() {
  local n
  # One linear awk pass: a pure-bash strip-and-measure loop is quadratic and
  # took minutes on a sibling diff of a few hundred kilobytes. LC_ALL=C: a
  # backtick is one byte, and invalid UTF-8 in the text must not trip awk.
  n=$(printf '%s' "${1-}" | LC_ALL=C awk '
    { line = $0
      while (match(line, /`+/)) {
        if (RLENGTH > m) m = RLENGTH
        line = substr(line, RSTART + RLENGTH)
      } }
    END { print m + 1 }')
  case "$n" in ''|*[!0-9]*) n=4 ;; esac
  [ "$n" -lt 4 ] && n=4
  printf '%*s' "$n" '' | tr ' ' '`'
}

# prompt_fenced_block <info> <text> — prints <text> inside a fence it cannot
# close: the opening fence with <info> as its info string, the text, and the
# closing fence, each on its own line (trailing newline included).
prompt_fenced_block() {
  local info="${1-}" text="${2-}" fence
  fence=$(prompt_fence "$text")
  printf '%s%s\n%s\n%s\n' "$fence" "$info" "$text" "$fence"
}
