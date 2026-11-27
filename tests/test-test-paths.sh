#!/usr/bin/env bash
# test-test-paths.sh — the shared test-path rule and acceptance-criteria parser
# (issue #482).
#
# Two guards read the same two facts: which files are tests (the skip-marker
# scan and the CI-repair revert gate) and where an issue's acceptance criteria
# are (the epic review and the CI-repair prompt). Each lives in one function;
# this pins both.
#
#   (a) is_test_path: test file names, test/fixture directories -> 0;
#       production paths and look-alikes -> 1
#   (b) issue_acceptance_criteria: "Hyväksymiskriteerit", "Hyväksyntäkriteerit"
#       and "Acceptance criteria" headings; section ends at the next heading of
#       the same level; no section -> empty
#
# Run: bash tests/test-test-paths.sh   (exit 0 = all pass)

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"

# shellcheck source=lib/test-paths.sh
. "$ROOT/lib/test-paths.sh"
# shellcheck source=lib/issue.sh
. "$ROOT/lib/issue.sh"

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

# (a)
for p in tests/f.test.sh src/a.spec.ts pkg/x_test.go test_x.py app/FooTest.php t/a.bats \
         e2e/login.ts src/__tests__/a.js spec/a.rb tests/data.json test/x \
         src/fixtures/user.json fixtures/a.sql; do
  is_test_path "$p" && pass "(a) test path: $p" || fail "(a) $p should be a test path"
done
for p in app.txt src/app.js src/testing/a.js lib/contest.js src/latest/x.ts \
         fixtures.json src/specification.md attest_x.py; do
  is_test_path "$p" && fail "(a) $p should not be a test path" || pass "(a) production path: $p"
done

# (b)
body='## Tehtävä

x

## Hyväksymiskriteerit

- [ ] kriteeri yksi
### alaotsikko pysyy osiossa
- [ ] kriteeri kaksi

## Rajaukset

ei kriteeri'
got=$(issue_acceptance_criteria "$body")
want='- [ ] kriteeri yksi
### alaotsikko pysyy osiossa
- [ ] kriteeri kaksi'
[ "$got" = "$want" ] && pass "(b) Hyväksymiskriteerit section" || fail "(b) Hyväksymiskriteerit: got '$got'"

got=$(issue_acceptance_criteria $'## Hyväksyntäkriteerit\n\n- a\n')
[ "$got" = "- a" ] && pass "(b) Hyväksyntäkriteerit section" || fail "(b) Hyväksyntäkriteerit: got '$got'"

got=$(issue_acceptance_criteria $'# Title\n\n### Acceptance Criteria\r\n- b\r\n# Next\n- c')
[ "$got" = "- b" ] && pass "(b) Acceptance criteria section, CRLF" || fail "(b) Acceptance criteria: got '$got'"

got=$(issue_acceptance_criteria $'## Tehtävä\n\nei kriteerejä\n')
[ -z "$got" ] && pass "(b) no section -> empty" || fail "(b) no section: got '$got'"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "ALL PASS" || echo "FAILURES"
[ "$FAIL" -eq 0 ]
