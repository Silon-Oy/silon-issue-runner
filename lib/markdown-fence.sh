#!/usr/bin/env bash
# lib/markdown-fence.sh — the code fence around embedded text (issue #502).
#
# Text the runner embeds in markdown — an agent's output in a PR body, a target
# repo's REVIEW.md in a prompt — may carry its own fenced blocks. A fixed ```
# fence pairs with the first inner fence instead, the rest of the document
# shifts in and out of code, and a closing keyword at the end (`Closes #N`) can
# land inside a block GitHub never links. CommonMark closes a fence only with a
# run of at least the opening length, so a fence one longer than the content's
# longest backtick run can never be closed early.
#
# The ONE place the fence is chosen (single-rule): lib/review-guide.sh and the
# PR body in orchestrate.sh both call markdown_fence.
#
# Sourced; defines functions only, no top-level work, no `set`, and it sources
# nothing — lib/review-guide.sh loads it into the PR watcher and status.sh, whose
# shell options must not change.

# markdown_fence <content> — prints a backtick fence longer than any backtick
# run in <content>, at least three long. Always rc 0.
markdown_fence() {
  local longest
  longest=$(printf '%s\n' "${1-}" | awk '
    { s = $0
      while (match(s, /`+/)) { if (RLENGTH > m) m = RLENGTH; s = substr(s, RSTART + RLENGTH) } }
    END { print m + 0 }')
  [ "$longest" -lt 3 ] && longest=2
  printf '%*s\n' "$((longest + 1))" '' | tr ' ' '`'
}

# markdown_open_fence <content> — when <content> ends inside a fenced code
# block, prints the fence that closes it; prints nothing otherwise. Always rc 0.
# For agent markdown embedded unfenced (the heavy-run review guide): truncation
# keeps the tail, so a cut can drop an opening fence and turn its orphaned
# closing fence into an opener that swallows everything after it. CommonMark:
# an opener is up to three spaces, then three or more backticks (info string
# without backticks) or tildes; the closer is the same character, at least as
# long, with nothing but spaces after it.
markdown_open_fence() {
  printf '%s\n' "${1-}" | awk '
    function run(s, c,   n) { n = 0; while (substr(s, n + 1, 1) == c) n++; return n }
    { line = $0; sub(/^ {0,3}/, "", line)
      c = substr(line, 1, 1)
      if (c != "`" && c != "~") next
      n = run(line, c); if (n < 3) next
      rest = substr(line, n + 1)
      if (open == "") {
        if (c == "`" && index(rest, "`")) next
        open = c; len = n
      } else if (c == open && n >= len && rest ~ /^[ \t]*$/) {
        open = ""
      } }
    END { if (open != "") { s = ""; for (i = 0; i < len; i++) s = s open; print s } }'
}
