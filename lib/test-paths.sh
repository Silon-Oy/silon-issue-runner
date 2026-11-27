#!/usr/bin/env bash
# lib/test-paths.sh — the ONE rule for "is this path a test or a fixture".
#
# Two guards read a diff and must agree on which files are tests: the skip-marker
# scan (lib/test-skips.sh) counts markers only in test paths, and the CI-repair
# revert gate (pr-watch.sh) lets a repair touch test paths freely while it may
# never remove production lines the run itself added. Two copies of the rule
# would drift apart without either noticing, so the rule lives here as awk
# source that both an awk program and the shell predicate below embed.
#
# A path is a test path when its basename is a test file (`*.test.*`,
# `*.spec.*`, `*_test.*`, `test_*.py`, `*Test.php`, `*.bats`) or any directory
# component is test, tests, e2e, __tests__, spec or fixtures.
#
# Function-only: safe to source more than once.

# TEST_PATH_AWK_FN — awk source defining test_path(p) (1 = test path). Prepend
# it to an awk program that needs the rule.
# shellcheck disable=SC2016
TEST_PATH_AWK_FN='
function test_path(p,   b) {
  b = p; sub(/^.*\//, "", b)
  if (b ~ /\.bats$/ || b ~ /\.(test|spec)\./ || b ~ /_test\./ || b ~ /^test_.*\.py$/ || b ~ /Test\.php$/) return 1
  return ("/" p) ~ /\/(test|tests|e2e|__tests__|spec|fixtures)\//
}
'

# is_test_path <path> — rc 0 when <path> (repo-relative) is a test or fixture
# path, rc 1 otherwise.
is_test_path() {
  awk -v p="$1" "$TEST_PATH_AWK_FN"'BEGIN { exit test_path(p) ? 0 : 1 }'
}
