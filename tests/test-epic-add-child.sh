#!/usr/bin/env bash
# test-epic-add-child.sh — epic-add-child.sh + lib/epic-write.sh's one-child add
# (issue #508).
#
# WHAT IS PINNED HERE:
#   (a) write order: create issue → sub-issue link → blocked_by → wip removal
#   (b) the create call carries `wip` and the run-path label
#   (c) automation cap read from GitHub markers: 2 markers → exit 3, zero
#       writes; 1 marker → added, and the body carries the marker
#   (d) a human add is not capped and carries no marker
#   (e) a failed dependency → exit 6, wip is NOT removed, the epic comment
#       names the failed write
#   (f) an unreadable sub-issue list → exit 4, zero writes (fail-closed)
#   (g) the epic comment is posted
#   (h) RUN_ISSUES_EPIC_LOG=1 → one event `laji=lapsi_lisatty` with the
#       allowlisted keys
#   (i) the cap costs ONE sub_issues read regardless of the child count
#   (j) an open child with the same title → exit 3, zero writes (retry-safe)
#   (k) validation: closed epic / not an epic → exit 2; unreadable blocker → 4
#
# `gh` is a shim on PATH that records every call (one line per call) and serves
# fixtures from $STATE.
#
# Run: bash tests/test-epic-add-child.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/epicaddchild.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

FAIL=0
fail() { echo "FAIL: $*"; FAIL=1; }
pass() { echo "PASS: $*"; }

export HOME="$WORK/home"; mkdir -p "$HOME"
unset RUN_ISSUES_AUTO RUN_ISSUES_EPIC_LOG RUN_ISSUES_EPIC_ADD_CHILD_MAX LABELS_GH_FN GH_TOKEN 2>/dev/null || true

REPO="$WORK/repo"
git init -q "$REPO"
git -C "$REPO" remote add origin https://github.com/o/r.git

STATE="$WORK/state"; mkdir -p "$STATE"
CALLS="$WORK/calls"

# ---- gh shim ---------------------------------------------------------------
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'SHIM'
#!/usr/bin/env bash
S="$GH_SHIM_STATE"
printf '%s\n' "$*" >> "$GH_SHIM_CALLS"
case "$*" in
  "issue comment "*)
    cat > "$S/comment"; exit 0 ;;
  "api --method POST repos/o/r/labels "*)
    exit 0 ;;
  "api --method POST repos/o/r/issues --input -")
    cat > "$S/create.json"
    [ -f "$S/fail_create" ] && { echo "HTTP 500" >&2; exit 1; }
    echo '{"number":900,"id":9000}'; exit 0 ;;
  "api --method POST repos/o/r/issues/"*"/sub_issues "*)
    [ -f "$S/fail_link" ] && { echo "HTTP 422" >&2; exit 1; }
    exit 0 ;;
  "api --method POST repos/o/r/issues/"*"/dependencies/blocked_by "*)
    [ -f "$S/fail_block" ] && { echo "HTTP 422" >&2; exit 1; }
    exit 0 ;;
  "api --method DELETE repos/o/r/issues/"*"/labels/"*)
    exit 0 ;;
  "api --paginate repos/o/r/issues/"*"/sub_issues")
    [ -f "$S/fail_subs" ] && { echo "HTTP 502" >&2; exit 1; }
    cat "$S/subs.json"; exit 0 ;;
  "api repos/o/r/issues/"*" --jq .id")
    n="${2#repos/o/r/issues/}"
    [ -f "$S/blocker_$n" ] || { echo "HTTP 404" >&2; exit 1; }
    cat "$S/blocker_$n"; exit 0 ;;
  "api repos/o/r/issues/"*)
    cat "$S/epic.json"; exit 0 ;;
esac
echo "gh shim: unhandled: $*" >&2
exit 1
SHIM
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" GH_SHIM_STATE="$STATE" GH_SHIM_CALLS="$CALLS"

printf 'Child body with `code`.\n' > "$WORK/body.md"

# reset [<n-markers>] [<extra-children-json-objects>] — fresh fixtures.
reset() {
  rm -rf "$STATE"; mkdir -p "$STATE"; : > "$CALLS"
  echo '{"number":100,"state":"open","title":"Epic","labels":[{"name":"epic"},{"name":"auto-run"}]}' > "$STATE/epic.json"
  echo '4242' > "$STATE/blocker_101"
  local n="${1:-0}" i=0 items='{"number":101,"state":"open","title":"Existing","body":"plain"}'
  while [ "$i" -lt "$n" ]; do
    items="$items,{\"number\":$((200 + i)),\"state\":\"closed\",\"title\":\"Added $i\",\"body\":\"x\\n<!-- run-issues:epic-added-child epic=100 -->\"}"
    i=$((i + 1))
  done
  echo "[$items${2:+,$2}]" > "$STATE/subs.json"
}

writes() { grep -cE -- '--method (POST|DELETE)|^issue comment' "$CALLS" 2>/dev/null || true; }
run() { (cd "$REPO" && "$ROOT/epic-add-child.sh" "$@") > "$WORK/out" 2>&1; echo $?; }

# ---- (a)(b)(g) happy path, human ---------------------------------------------
reset 0
rc=$(run 100 --title "New child" --body-file "$WORK/body.md" --blocked-by 101 --run-path light-run)
[ "$rc" = 0 ] && pass "(a) human add exits 0" || { fail "(a) expected 0, got $rc"; cat "$WORK/out"; }
order="$(grep -E -- '--method (POST|DELETE) repos/o/r/issues' "$CALLS" \
  | sed -E 's#.*--method POST repos/o/r/issues --input -#create#;
            s#.*POST repos/o/r/issues/100/sub_issues.*#link#;
            s#.*POST repos/o/r/issues/900/dependencies/blocked_by -F issue_id=4242#block#;
            s#.*DELETE repos/o/r/issues/900/labels/wip#unwip#' | tr '\n' ' ')"
[ "$order" = "create link block unwip " ] && pass "(a) write order create → link → blocked_by → wip removal" \
  || fail "(a) write order was '$order'"
if jq -e '.labels | index("wip") and index("light-run")' "$STATE/create.json" >/dev/null 2>&1; then
  pass "(b) create call carries wip and the run-path label"
else fail "(b) create labels: $(jq -c .labels "$STATE/create.json" 2>/dev/null)"; fi
if jq -e '.labels | index("auto-run") | not' "$STATE/create.json" >/dev/null 2>&1; then
  pass "(b) no pickup label written by the command"
else fail "(b) a pickup label went into the create call"; fi
if jq -e '.body | contains("epic-added-child") | not' "$STATE/create.json" >/dev/null 2>&1; then
  pass "(d) a human add carries no marker"
else fail "(d) human add body carries the marker"; fi
if [ -f "$STATE/comment" ] && grep -q '#900' "$STATE/comment" && grep -q 'ihminen' "$STATE/comment"; then
  pass "(g) epic comment posted naming the child and the adder"
else fail "(g) no/incomplete epic comment: $(cat "$STATE/comment" 2>/dev/null)"; fi
grep -q '^issue comment 100 ' "$CALLS" && pass "(g) comment goes to the epic" || fail "(g) comment not on epic #100"

# ---- (c) automation cap --------------------------------------------------------
reset 2
rc=$(RUN_ISSUES_AUTO=1 run 100 --title "New child" --body-file "$WORK/body.md")
[ "$rc" = 3 ] && pass "(c) cap full (2/2) → exit 3" || { fail "(c) expected 3, got $rc"; cat "$WORK/out"; }
[ "$(writes)" = 0 ] && pass "(c) cap full → zero writes" || fail "(c) cap full wrote: $(writes)"

reset 1
rc=$(run 100 --auto --title "New child" --body-file "$WORK/body.md")
[ "$rc" = 0 ] && pass "(c) cap 1/2 → added" || { fail "(c) expected 0, got $rc"; cat "$WORK/out"; }
if jq -e '.body | contains("<!-- run-issues:epic-added-child epic=100 -->")' "$STATE/create.json" >/dev/null 2>&1; then
  pass "(c) automation body carries the marker"
else fail "(c) automation body lacks the marker"; fi
grep -q 'automaatio' "$STATE/comment" && grep -q '2/2' "$STATE/comment" \
  && pass "(c) comment names the automation and the cap reading" || fail "(c) comment: $(cat "$STATE/comment")"

reset 2
rc=$(RUN_ISSUES_EPIC_ADD_CHILD_MAX=3 run 100 --auto --title "New child" --body-file "$WORK/body.md")
[ "$rc" = 0 ] && pass "(c) RUN_ISSUES_EPIC_ADD_CHILD_MAX raises the cap" || fail "(c) max=3 expected 0, got $rc"

# ---- (d) human is not capped -----------------------------------------------------
reset 2
rc=$(run 100 --title "New child" --body-file "$WORK/body.md")
[ "$rc" = 0 ] && pass "(d) human add with 2 markers succeeds" || fail "(d) expected 0, got $rc"

# ---- (e) dependency failure ------------------------------------------------------
reset 0; touch "$STATE/fail_block"
rc=$(run 100 --title "New child" --body-file "$WORK/body.md" --blocked-by 101)
[ "$rc" = 6 ] && pass "(e) failed dependency → exit 6" || { fail "(e) expected 6, got $rc"; cat "$WORK/out"; }
grep -q -- '--method DELETE' "$CALLS" && fail "(e) wip was removed after a failed dependency" \
  || pass "(e) wip stays (no label DELETE)"
grep -q 'blocked_by #900 waits for #101' "$STATE/comment" 2>/dev/null && grep -q 'wip' "$STATE/comment" \
  && pass "(e) epic comment names the failed write and wip" || fail "(e) comment: $(cat "$STATE/comment" 2>/dev/null)"

reset 0; touch "$STATE/fail_link"
rc=$(run 100 --title "New child" --body-file "$WORK/body.md" --blocked-by 101)
[ "$rc" = 6 ] && pass "(e) failed sub-issue link → exit 6" || fail "(e) link: expected 6, got $rc"
grep -q 'dependencies/blocked_by' "$CALLS" && fail "(e) a dependency was written after a failed link" \
  || pass "(e) chain stops at the failed link"

reset 0; touch "$STATE/fail_create"
rc=$(run 100 --title "New child" --body-file "$WORK/body.md")
[ "$rc" = 5 ] && pass "(e) failed create → exit 5" || fail "(e) create: expected 5, got $rc"
[ -f "$STATE/comment" ] && fail "(e) a comment was posted though nothing was written" || pass "(e) no comment when nothing was written"

# ---- (f) unreadable sub-issues ---------------------------------------------------
reset 0; touch "$STATE/fail_subs"
rc=$(run 100 --auto --title "New child" --body-file "$WORK/body.md")
[ "$rc" = 4 ] && pass "(f) unreadable sub-issues → exit 4" || fail "(f) expected 4, got $rc"
[ "$(writes)" = 0 ] && pass "(f) zero writes" || fail "(f) wrote: $(writes)"
reset 0; echo 'not json' > "$STATE/subs.json"
rc=$(run 100 --auto --title "New child" --body-file "$WORK/body.md")
[ "$rc" = 4 ] && pass "(f) non-JSON sub-issues → exit 4" || fail "(f) non-JSON expected 4, got $rc"
reset 0; echo '{"message":"Not Found"}' > "$STATE/subs.json"
rc=$(run 100 --auto --title "New child" --body-file "$WORK/body.md")
[ "$rc" = 4 ] && pass "(f) non-array sub-issues answer → exit 4" || fail "(f) object answer expected 4, got $rc"

# ---- (i) cost: one sub_issues read ------------------------------------------------
reset 1 '{"number":301,"state":"open","title":"a","body":""},{"number":302,"state":"open","title":"b","body":""},{"number":303,"state":"closed","title":"c","body":""}'
rc=$(run 100 --auto --title "New child" --body-file "$WORK/body.md")
n=$(grep -c 'sub_issues$' "$CALLS")
[ "$rc" = 0 ] && [ "$n" = 1 ] && pass "(i) one sub_issues read for 5 children" || fail "(i) rc=$rc reads=$n"

# ---- (j) duplicate open title ------------------------------------------------------
reset 0
rc=$(RUN_ISSUES_AUTO=1 run 100 --title "Existing" --body-file "$WORK/body.md")
[ "$rc" = 3 ] && [ "$(writes)" = 0 ] && pass "(j) same-title open child → exit 3, zero writes" \
  || fail "(j) rc=$rc writes=$(writes)"

# ---- (k) validation ------------------------------------------------------------------
reset 0; echo '{"number":100,"state":"closed","labels":[{"name":"epic"}]}' > "$STATE/epic.json"
rc=$(run 100 --title "x" --body-file "$WORK/body.md"); [ "$rc" = 2 ] && pass "(k) closed epic → 2" || fail "(k) closed: $rc"
reset 0; echo '{"number":100,"state":"open","labels":[{"name":"bug"}]}' > "$STATE/epic.json"
rc=$(run 100 --title "x" --body-file "$WORK/body.md"); [ "$rc" = 2 ] && pass "(k) not an epic → 2" || fail "(k) not epic: $rc"
reset 0
rc=$(run 100 --title "x" --body-file "$WORK/body.md" --blocked-by 555)
[ "$rc" = 4 ] && [ "$(writes)" = 0 ] && pass "(k) unreadable blocker → 4, zero writes" || fail "(k) blocker: rc=$rc writes=$(writes)"
rc=$(run 100 --title "x" --body-file "$WORK/body.md" --run-path medium); [ "$rc" = 1 ] && pass "(k) bad --run-path → 1" || fail "(k) run-path: $rc"
rc=$(run 100 --title "x" --body-file "$WORK/nope"); [ "$rc" = 1 ] && pass "(k) missing body file → 1" || fail "(k) body: $rc"
reset 0
rc=$(run 100 --auto --title "x" --body-file "$WORK/body.md" --dry-run)
[ "$rc" = 0 ] && [ "$(writes)" = 0 ] && grep -q '0/2' "$WORK/out" && pass "(k) --dry-run: plan + cap, zero writes" \
  || { fail "(k) dry-run rc=$rc writes=$(writes)"; cat "$WORK/out"; }

# ---- (h) event log ----------------------------------------------------------------
# A package copy whose lib/epic-log.sh is a stub, so the test does not depend on
# whether the real event log (#504) is shipped yet.
PKG="$WORK/pkg"; mkdir -p "$PKG/lib"
cp "$ROOT/epic-add-child.sh" "$PKG/"
for f in "$ROOT"/lib/*; do
  [ "$(basename "$f")" = "epic-log.sh" ] || ln -s "$f" "$PKG/lib/$(basename "$f")"
done
cat > "$PKG/lib/epic-log.sh" <<'STUB'
epic_log_append() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$EPIC_LOG_STUB_OUT"; }
STUB
export EPIC_LOG_STUB_OUT="$WORK/eventlog"
reset 0; : > "$EPIC_LOG_STUB_OUT"
rc=$( (cd "$REPO" && RUN_ISSUES_EPIC_LOG=1 "$PKG/epic-add-child.sh" 100 --auto --title "Logged" \
        --body-file "$WORK/body.md" --blocked-by 101) > "$WORK/out" 2>&1; echo $?)
ev="$(cut -f3 "$EPIC_LOG_STUB_OUT")"
if [ "$rc" = 0 ] && [ "$(cut -f1,2 "$EPIC_LOG_STUB_OUT")" = "o/r	100" ] \
   && printf '%s' "$ev" | jq -e '.laji == "lapsi_lisatty" and .luokka == "eteneminen" and .lapsi == 900
        and (keys == ["laji","lapsi","luokka","tiedot","viesti"])
        and (.tiedot | keys == ["estajat","lisaaja","tila"])
        and .tiedot.estajat == [101] and .tiedot.lisaaja == "automaatio"' >/dev/null 2>&1; then
  pass "(h) event log line laji=lapsi_lisatty with allowlisted keys"
else fail "(h) rc=$rc event: $ev"; cat "$WORK/out"; fi
reset 0; : > "$EPIC_LOG_STUB_OUT"
rc=$( (cd "$REPO" && "$PKG/epic-add-child.sh" 100 --title "Logged" --body-file "$WORK/body.md") >/dev/null 2>&1; echo $?)
[ ! -s "$EPIC_LOG_STUB_OUT" ] && pass "(h) no event without RUN_ISSUES_EPIC_LOG=1" || fail "(h) event written without opt-in"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "epic-add-child: all passed" || echo "epic-add-child: FAILURES"
[ "$FAIL" -eq 0 ]
