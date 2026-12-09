#!/usr/bin/env bash
# test-epic-review.sh — lib/epic-review.sh's epic_review_collect (issue #272).
#
# WHAT IS PINNED HERE:
#   - a successful collection carries every section: criteria, children with
#     state, PR references and the combined change surface;
#   - an epic body without a criteria heading says so out loud (no invention);
#   - FAIL-CLOSED: an unreadable child set, child PR references or PR file list
#     => rc != 0 AND empty stdout (never partial material);
#   - the size cap: output stays within RUN_ISSUES_EPIC_REVIEW_MAX and the cut is
#     visible in the material itself;
#   - the module is self-sufficient (sources alone in a clean shell);
#   - _epic_child_pr_refs's new error code does not leak into epic_process_one's
#     best-effort completion summary.
#
# Run: bash tests/test-epic-review.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REVIEW_LIB="$HERE/../lib/epic-review.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed — epic helpers exercise real jq filters"
  exit 0
fi

WORK=$(mktemp -d -t epicreviewtest.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"; mkdir -p "$HOME"

FAIL=0
fail() { echo "FAIL: $*"; FAIL=1; }
pass() { echo "PASS: $*"; }

# --- fixture store ---------------------------------------------------------
# body/<n>, title/<n>     the issue
# subissues/<n>           JSON array for the sub_issues API
# prs/<n>                 JSON array of PR numbers closing child <n>
# files/<pr>              newline-separated filenames for PR <pr>
# closed_at/<n>           presence => REST issues/<n> serves it closed at that time
# pulls                   JSON array served by the closed-PR listing (issue #503)
# events/<n>              JSON array served by REST issues/<n>/events (issue #555)
# commitpulls/<sha>       JSON array served by REST commits/<sha>/pulls (issue #555)
# apilog                  every REST path the stub was asked, one per line
# fail/<kind>             presence => that read fails
#                         (sub_issues|graphql|files|pulls|events|commitpulls)
STATE="$WORK/state"
mkdir -p "$STATE/body" "$STATE/title" "$STATE/subissues" "$STATE/prs" "$STATE/files" "$STATE/fail" "$STATE/closed_at" \
  "$STATE/events" "$STATE/commitpulls"
echo '[]' > "$STATE/pulls"

BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
set -u
STATE="$STATE"
expr=""; prev=""
for a in "\$@"; do case "\$prev" in --jq) expr="\$a";; esac; prev="\$a"; done
case "\$1" in
  repo) printf 'silon-oy/demo\n' ;;
  issue)
    case "\$2" in
      view)
        n="\$3"
        jq -n --arg t "\$(cat "\$STATE/title/\$n" 2>/dev/null)" --arg b "\$(cat "\$STATE/body/\$n" 2>/dev/null)" \\
          '{title:\$t, body:\$b, labels:[], comments:[], state:"OPEN", author:{login:"tester"}}' ;;
      list) echo '[]' ;;
    esac ;;
  api)
    path=""; graphql=0; child=""
    for a in "\$@"; do
      case "\$a" in
        graphql) graphql=1 ;;
        n=*) child="\${a#n=}" ;;
        repos/*) [ -z "\$path" ] && path="\$a" ;;
      esac
    done
    if [ "\$graphql" = 1 ]; then
      [ -e "\$STATE/fail/graphql" ] && { echo "graphql boom" >&2; exit 1; }
      prs='[]'; [ -f "\$STATE/prs/\$child" ] && prs="\$(cat "\$STATE/prs/\$child")"
      jq -n --argjson p "\$prs" '{data:{repository:{issue:{closedByPullRequestsReferences:{nodes:(\$p|map({number:.}))}}}}}' \\
        | jq -r "\${expr:-.}"
      exit 0
    fi
    [ -n "\$path" ] && printf '%s\n' "\$path" >> "\$STATE/apilog"
    case "\$path" in
      *"/issues/"*"/events"*)
        [ -e "\$STATE/fail/events" ] && { echo "events boom" >&2; exit 1; }
        n="\${path##*/issues/}"; n="\${n%%/*}"
        if [ -f "\$STATE/events/\$n" ]; then cat "\$STATE/events/\$n"; else echo '[]'; fi ;;
      *"/commits/"*"/pulls"*)
        [ -e "\$STATE/fail/commitpulls" ] && { echo "commitpulls boom" >&2; exit 1; }
        sha="\${path##*/commits/}"; sha="\${sha%%/*}"
        if [ -f "\$STATE/commitpulls/\$sha" ]; then cat "\$STATE/commitpulls/\$sha"; else echo '[]'; fi ;;
      *"/sub_issues")
        [ -e "\$STATE/fail/sub_issues" ] && { echo "sub_issues boom" >&2; exit 1; }
        n="\${path##*/issues/}"; n="\${n%%/*}"
        if [ -f "\$STATE/subissues/\$n" ]; then cat "\$STATE/subissues/\$n"; else echo '[]'; fi ;;
      *"/pulls?state=closed"*)
        [ -e "\$STATE/fail/pulls" ] && { echo "pulls boom" >&2; exit 1; }
        cat "\$STATE/pulls" ;;
      */issues/[0-9]*)
        n="\${path##*/issues/}"
        if [ -f "\$STATE/closed_at/\$n" ]; then
          jq -n --arg c "\$(cat "\$STATE/closed_at/\$n")" '{state:"closed", closed_at:\$c}'
        else
          jq -n '{state:"open", closed_at:null}'
        fi | jq -r "\${expr:-.}" ;;
      *"/pulls/"*"/files")
        [ -e "\$STATE/fail/files" ] && { echo "files boom" >&2; exit 1; }
        pr="\${path##*/pulls/}"; pr="\${pr%%/*}"
        [ -f "\$STATE/files/\$pr" ] || exit 0
        jq -R . "\$STATE/files/\$pr" | jq -s 'map({filename:.})' | jq -r "\${expr:-.}" ;;
      *) : ;;
    esac ;;
esac
exit 0
SH
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"

REPO="$WORK/repo"; mkdir -p "$REPO"

child() { # child <n> <state> <title>
  printf '{"number":%s,"state":"%s","title":"%s","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}' "$1" "$2" "$3"
}

seed_epic() {
  printf '%s' "Epic title" > "$STATE/title/100"
  printf '%s' "$1" > "$STATE/body/100"
  printf '[%s,%s]' "$(child 101 closed 'First child')" "$(child 102 open 'Second child')" > "$STATE/subissues/100"
  echo '[11,12]' > "$STATE/prs/101"
  echo '[]'      > "$STATE/prs/102"
  printf 'lib/a.sh\nlib/shared.sh\n'       > "$STATE/files/11"
  printf 'docs/b.md\nlib/shared.sh\n'      > "$STATE/files/12"
}

BODY_WITH='## Tavoite

Do the thing.

## Hyväksyntäkriteerit

- [ ] criterion one
- [ ] criterion two

```
## not a heading inside a fence
```

## Rajaukset

- out of scope line'

BODY_WITHOUT='## Tavoite

Do the thing without a criteria heading.'

collect() { # collect [env...] — run in a fresh shell so set -e cannot leak
  env "$@" bash -c '. "$1" && epic_review_collect "$2" 100 silon-oy/demo' _ "$REVIEW_LIB" "$REPO"
}

# --- (a) successful collection -----------------------------------------------
seed_epic "$BODY_WITH"
out=$(collect); rc=$?
[ "$rc" -eq 0 ] && pass "a: rc 0" || fail "a: rc=$rc"
for want in '## Epic #100: Epic title' '### Hyväksyntäkriteerit' '- [ ] criterion one' \
            '- [ ] criterion two' '## not a heading inside a fence' \
            '- #101 (closed) — First child — PR: #11 #12' \
            '- #102 (open) — Second child — PR: ei PR-viitteitä' \
            '### Muutospinta' '- `lib/a.sh` (#101)' '- `docs/b.md` (#101)' '- `lib/shared.sh` (#101)'; do
  printf '%s\n' "$out" | grep -qF -- "$want" && pass "a: contains '$want'" || fail "a: missing '$want'"
done
printf '%s\n' "$out" | grep -qF 'out of scope line' && fail "a: criteria leaked past next heading" || pass "a: criteria stop at next heading"
[ "$(printf '%s\n' "$out" | grep -c 'lib/shared.sh')" -eq 1 ] && pass "a: surface deduplicated" || fail "a: lib/shared.sh not deduplicated"
printf '%s\n' "$out" | grep -qF 'katkaistu' && fail "a: unexpected truncation notice" || pass "a: no truncation under default cap"

# --- (b) missing criteria section --------------------------------------------
seed_epic "$BODY_WITHOUT"
out=$(collect); rc=$?
[ "$rc" -eq 0 ] && pass "b: rc 0" || fail "b: rc=$rc"
printf '%s\n' "$out" | grep -qF 'Epicin rungossa ei ole hyväksyntäkriteerejä' \
  && pass "b: missing criteria said out loud" || fail "b: no explicit missing-criteria line"
crit=$(printf '%s\n' "$out" | awk '/^### Hyväksyntäkriteerit/{f=1;next} /^### /{f=0} f')
printf '%s\n' "$crit" | grep -q '^- ' && fail "b: criteria section has list lines" || pass "b: no invented criteria"

# --- (c) fail-closed variants ------------------------------------------------
seed_epic "$BODY_WITH"
for kind in sub_issues graphql files; do
  : > "$STATE/fail/$kind"
  out=$(collect 2>/dev/null); rc=$?
  rm -f "$STATE/fail/$kind"
  [ "$rc" -ne 0 ] && pass "c/$kind: rc != 0 ($rc)" || fail "c/$kind: rc 0 on unreadable read"
  [ -z "$out" ] && pass "c/$kind: empty stdout" || fail "c/$kind: partial output: $out"
done

# --- (d) size cap --------------------------------------------------------------
seed_epic "$BODY_WITH"
for i in $(seq 1 200); do printf 'src/generated/file-%03d.ts\n' "$i"; done > "$STATE/files/11"
full=$(collect)
full_bytes=$(printf '%s\n' "$full" | LC_ALL=C wc -c | tr -d ' ')
cap=2000
[ "$full_bytes" -gt "$cap" ] && pass "d: fixture exceeds cap ($full_bytes > $cap)" || fail "d: fixture too small ($full_bytes)"
out=$(collect RUN_ISSUES_EPIC_REVIEW_MAX=$cap); rc=$?
bytes=$(printf '%s\n' "$out" | LC_ALL=C wc -c | tr -d ' ')
[ "$rc" -eq 0 ] && pass "d: rc 0" || fail "d: rc=$rc"
[ "$bytes" -le "$cap" ] && pass "d: output within cap ($bytes <= $cap)" || fail "d: output $bytes > $cap"
printf '%s\n' "$out" | grep -qF 'RUN_ISSUES_EPIC_REVIEW_MAX=2000' && pass "d: truncation visible" || fail "d: no truncation notice"
printf '%s\n' "$out" | grep -qE 'näytetään [0-9]+/202 tiedostoa' && pass "d: notice counts files" || fail "d: notice lacks counts"
printf '%s\n' "$out" | grep -qF -- '- [ ] criterion one' && pass "d: criteria survive the cut" || fail "d: criteria lost"
printf '%s\n' "$out" | grep -qF -- '- #102 (open)' && pass "d: children survive the cut" || fail "d: children lost"

# Cap smaller than criteria + children: head is cut too, still visible.
out=$(collect RUN_ISSUES_EPIC_REVIEW_MAX=300); rc=$?
bytes=$(printf '%s\n' "$out" | LC_ALL=C wc -c | tr -d ' ')
[ "$rc" -eq 0 ] && pass "d2: rc 0" || fail "d2: rc=$rc"
[ "$bytes" -le 300 ] && pass "d2: output within cap ($bytes <= 300)" || fail "d2: output $bytes > 300"
printf '%s\n' "$out" | grep -qF 'RUN_ISSUES_EPIC_REVIEW_MAX=300' && pass "d2: truncation visible" || fail "d2: no truncation notice"

# --- self-sufficient module ----------------------------------------------------
if env -i HOME="$HOME" PATH="$PATH" bash -c '. "$1" && declare -F epic_review_collect list_epic_children _epic_child_pr_refs >/dev/null' _ "$REVIEW_LIB"; then
  pass "module sources alone"
else
  fail "module does not source alone"
fi

# --- _epic_child_pr_refs: distinguishable error, best-effort caller -------------
seed_epic "$BODY_WITH"
bash -c '. "$1" && _epic_child_pr_refs "$2" 102 silon-oy/demo' _ "$REVIEW_LIB" "$REPO" >/dev/null 2>&1 \
  && pass "pr_refs: rc 0 on 'no PRs'" || fail "pr_refs: nonzero on a good empty read"
: > "$STATE/fail/graphql"
bash -c '. "$1" && _epic_child_pr_refs "$2" 102 silon-oy/demo' _ "$REVIEW_LIB" "$REPO" >/dev/null 2>&1 \
  && fail "pr_refs: rc 0 on failed read" || pass "pr_refs: rc != 0 on failed read"
# All children closed => epic_process_one announces completion; the failing PR
# read must degrade to "no PR", not abort.
printf '[%s]' "$(child 101 closed 'First child')" > "$STATE/subissues/100"
bash -c '. "$1" && epic_process_one "$2" 100 auto-run silon-oy/demo' _ "$REVIEW_LIB" "$REPO" >/dev/null 2>&1 \
  && pass "epic_process_one survives a failing PR read" || fail "epic_process_one aborted on a failing PR read"
rm -f "$STATE/fail/graphql"

# --- (e) fallback-closed child: PR read from the runner's own record (#503) ----
# Child 101 was closed by the PR watcher's fallback close: GitHub never linked
# the PR, so closedByPullRequestsReferences is empty. The merged runner PR whose
# head branch names the child must still reach the material.
seed_epic "$BODY_WITH"
echo '[]' > "$STATE/prs/101"
echo '2026-12-01T12:00:00Z' > "$STATE/closed_at/101"
cat > "$STATE/pulls" <<'JSON'
[
 {"number":41,"merged_at":"2026-12-01T11:59:00Z","updated_at":"2026-12-01T12:00:00Z",
  "head":{"ref":"auto-run/silon-oy-claude-issue-runner-issue-101-fix_thing"}},
 {"number":42,"merged_at":"2026-12-01T11:00:00Z","updated_at":"2026-12-01T11:00:00Z",
  "head":{"ref":"auto-run/silon-oy-demo-issue-1010-other"}},
 {"number":43,"merged_at":"2026-12-01T10:00:00Z","updated_at":"2026-12-01T10:00:00Z",
  "head":{"ref":"feature/issue-101-by-hand"}},
 {"number":44,"merged_at":null,"updated_at":"2026-12-01T09:00:00Z",
  "head":{"ref":"auto-run/silon-oy-demo-issue-101-abandoned"}}
]
JSON
printf 'lib/fallback.sh\n' > "$STATE/files/41"
out=$(collect); rc=$?
[ "$rc" -eq 0 ] && pass "e: rc 0" || fail "e: rc=$rc"
printf '%s\n' "$out" | grep -qF -- '- #101 (closed) — First child — PR: #41' \
  && pass "e: fallback-closed child has its PR" || fail "e: fallback PR missing: $(printf '%s\n' "$out" | grep '#101')"
printf '%s\n' "$out" | grep -F -- '- #101 ' | grep -qF 'ei PR-viitteitä' \
  && fail "e: child reported without a PR" || pass "e: no 'ei PR-viitteitä' for the child"
printf '%s\n' "$out" | grep -qF -- '- `lib/fallback.sh` (#101)' \
  && pass "e: fallback PR is in the reviewed PR set" || fail "e: fallback PR's files missing from the surface"
for n in 42 43 44; do
  printf '%s\n' "$out" | grep -F -- '- #101 ' | grep -qF "#$n" \
    && fail "e: PR #$n wrongly attributed to #101" || pass "e: PR #$n not attributed (other issue / human branch / unmerged)"
done
# An open child gets no fallback even if a runner PR names it.
bash -c '. "$1" && _epic_child_pr_refs "$2" 102 silon-oy/demo' _ "$REVIEW_LIB" "$REPO" >"$WORK/o" 2>/dev/null; rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$WORK/o" ] && pass "e: open child -> rc 0, no refs" || fail "e: open child rc=$rc out=$(cat "$WORK/o")"
# A failing listing is a read error (rc 1), never an empty answer — fail-closed.
: > "$STATE/fail/pulls"
bash -c '. "$1" && _epic_child_pr_refs "$2" 101 silon-oy/demo' _ "$REVIEW_LIB" "$REPO" >"$WORK/o" 2>/dev/null; rc=$?
[ "$rc" -eq 1 ] && [ ! -s "$WORK/o" ] && pass "e: failing pulls listing -> rc 1" || fail "e: failing listing rc=$rc out=$(cat "$WORK/o")"
out=$(collect 2>/dev/null); rc=$?
[ "$rc" -ne 0 ] && [ -z "$out" ] && pass "e: review fail-closed on a failing listing" || fail "e: review rc=$rc with failing listing"
rm -f "$STATE/fail/pulls"
# A listing that may be cut short (max pages, all full and inside the window) is
# not a complete "none": rc 1.
jq -n '[range(0;100) | {number:(1000+.), merged_at:"2026-12-02T00:00:00Z", updated_at:"2026-12-02T00:00:00Z", head:{ref:"feature/x"}}]' > "$STATE/pulls"
bash -c '. "$1" && _epic_child_pr_refs "$2" 101 silon-oy/demo' _ "$REVIEW_LIB" "$REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && pass "e: truncated listing -> rc 1" || fail "e: truncated listing rc=$rc"
echo '[]' > "$STATE/pulls"; rm -f "$STATE/closed_at/101"

# --- (f) rebase-merged human PR: closing keyword / closing commit (#555) -------
# GitHub kept no link and the head branch is a human's: the description's
# `Closes #101` or the commit that closed the child must still find the PR.
refs_of() { bash -c '. "$1" && _epic_child_pr_refs "$2" "$3" silon-oy/demo' _ "$REVIEW_LIB" "$REPO" "$1" 2>/dev/null; }
seed_epic "$BODY_WITH"
echo '[]' > "$STATE/prs/101"
echo '2026-12-01T12:00:00Z' > "$STATE/closed_at/101"
cat > "$STATE/pulls" <<'JSON'
[
 {"number":45,"merged_at":"2026-12-01T11:59:00Z","updated_at":"2026-12-01T12:00:00Z",
  "head":{"ref":"feature/rebased"},"body":"Rebased work.\n\nCloses #101"},
 {"number":46,"merged_at":"2026-12-01T11:00:00Z","updated_at":"2026-12-01T11:00:00Z",
  "head":{"ref":"feature/other"},"body":"Closes #1010, mentions #101"},
 {"number":47,"merged_at":null,"updated_at":"2026-12-01T10:00:00Z",
  "head":{"ref":"feature/abandoned"},"body":"Closes #101"}
]
JSON
printf 'lib/rebased.sh\n' > "$STATE/files/45"
: > "$STATE/apilog"
out=$(collect); rc=$?
[ "$rc" -eq 0 ] && pass "f: rc 0" || fail "f: rc=$rc"
printf '%s\n' "$out" | grep -qF -- '- #101 (closed) — First child — PR: #45' \
  && pass "f: closing keyword finds the rebase-merged PR" || fail "f: PR missing: $(printf '%s\n' "$out" | grep '#101')"
printf '%s\n' "$out" | grep -F -- '- #101 ' | grep -qF 'ei PR-viitteitä' \
  && fail "f: child reported without a PR" || pass "f: no 'ei PR-viitteitä' for the child"
printf '%s\n' "$out" | grep -qF -- '- `lib/rebased.sh` (#101)' \
  && pass "f: the PR is in the reviewed PR set" || fail "f: PR's files missing from the surface"
for n in 46 47; do
  printf '%s\n' "$out" | grep -F -- '- #101 ' | grep -qF "#$n" \
    && fail "f: PR #$n wrongly attributed" || pass "f: PR #$n not attributed (mention / #1010 / unmerged)"
done
check_no_commit_calls() {
  [ "$(grep -cE '/events|/commits/' "$STATE/apilog")" -eq 0 ] \
    && pass "f: $1 -> no events/commit calls" || fail "f: $1 asked events/commits: $(cat "$STATE/apilog")"
}
check_no_commit_calls "description match"
# Only the closing commit finds it: no description reference.
cat > "$STATE/pulls" <<'JSON'
[{"number":46,"merged_at":"2026-12-01T11:00:00Z","updated_at":"2026-12-01T11:00:00Z",
  "head":{"ref":"feature/other"},"body":"Mentions #101 without a keyword"}]
JSON
echo '[{"event":"closed","commit_id":"abc123","commit_url":"https://api.github.com/repos/silon-oy/demo/commits/abc123"}]' > "$STATE/events/101"
echo '[{"number":48,"merged_at":"2026-12-01T11:59:00Z"},{"number":49,"merged_at":null}]' > "$STATE/commitpulls/abc123"
got=$(refs_of 101); rc=$?
[ "$rc" -eq 0 ] && [ "$got" = "#48" ] && pass "f: closing commit's merged PR found" || fail "f: commit source rc=$rc got=$got"
grep -q '/commits/abc123/pulls' "$STATE/apilog" \
  && pass "f: call log records the commit read (guards the no-call checks)" || fail "f: apilog misses commit read"
# No source finds anything: a good empty read, rc 0.
echo '[]' > "$STATE/commitpulls/abc123"
got=$(refs_of 101); rc=$?
[ "$rc" -eq 0 ] && [ -z "$got" ] && pass "f: nothing found -> rc 0, empty" || fail "f: empty rc=$rc got=$got"
# A failing events or commit-PR read is a read error, never an empty answer.
for k in events commitpulls; do
  : > "$STATE/fail/$k"
  got=$(refs_of 101); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$got" ] && pass "f: failing $k read -> rc 1" || fail "f: failing $k rc=$rc got=$got"
  out=$(collect 2>/dev/null); rc=$?
  [ "$rc" -ne 0 ] && [ -z "$out" ] && pass "f: review fail-closed on failing $k" || fail "f: review rc=$rc with failing $k"
  rm -f "$STATE/fail/$k"
done
# Earlier sources answer => no new calls.
: > "$STATE/apilog"
echo '[{"number":41,"merged_at":"2026-12-01T11:59:00Z","updated_at":"2026-12-01T12:00:00Z","head":{"ref":"auto-run/silon-oy-demo-issue-101-x"}}]' > "$STATE/pulls"
got=$(refs_of 101)
[ "$got" = "#41" ] && pass "f: runner branch still first" || fail "f: runner branch got=$got"
check_no_commit_calls "runner branch match"
: > "$STATE/apilog"
echo '[12]' > "$STATE/prs/101"
got=$(refs_of 101)
[ "$got" = "#12" ] && pass "f: GitHub link still first" || fail "f: graphql got=$got"
check_no_commit_calls "GitHub link"
echo '[]' > "$STATE/pulls"; rm -f "$STATE/closed_at/101" "$STATE/events/101" "$STATE/commitpulls/abc123"

if [ "$FAIL" -eq 0 ]; then echo "ALL PASS"; else exit 1; fi
