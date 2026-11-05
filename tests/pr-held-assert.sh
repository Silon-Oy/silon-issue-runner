#!/usr/bin/env bash
# tests/pr-held-assert.sh — the shared check of one PR hold (issue #445). Not a
# test: the suite runner globs `test-*.sh`, so this name keeps it out of the run
# and available to `.`-source.
#
# Every pr-watch hold path goes through _pr_hold, which writes the same three
# things; each path's test asserts them through this one function, so the
# marker's format is spelled once on the test side too.

# pr_held_problems <comment-file> <state-jsonl> <pr> <reason> <head>
# Prints one line per mismatch, nothing when the hold is right:
#   - the comment's FIRST line is exactly
#     <!-- run-issues:pr-held reason=<reason> head=<head> -->
#   - state.jsonl holds a pr_held event with {pr, reason, head} equal to those.
pr_held_problems() {
  local comment="$1" state="$2" pr="$3" reason="$4" head="$5" want got
  want="<!-- run-issues:pr-held reason=$reason head=$head -->"
  got=$(head -n1 "$comment" 2>/dev/null || true)
  [ "$got" = "$want" ] || echo "comment first line is '$got', want '$want'"
  jq -e -s --arg p "$pr" --arg r "$reason" --arg h "$head" '
    any(.[]; .event == "pr_held" and (.data.pr | tostring) == $p
             and .data.reason == $r and .data.head == $h)' "$state" >/dev/null 2>&1 \
    || echo "no pr_held event {pr=$pr, reason=$reason, head=$head} in $state"
}
