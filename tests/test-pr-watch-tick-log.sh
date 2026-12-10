#!/usr/bin/env bash
# test-pr-watch-tick-log.sh — pr-watch.sh writes ONE JSON line per tick (#444).
#
# A watcher that repeats the same useless action looks healthy from the outside:
# it runs on time. The tick line makes the stuck signature countable — merge
# attempts without merges or state changes. This file pins:
#
#   A  a merged PR: exactly one line, every field, the counters right.
#   B  a draft, twice on the same head: one line per tick, ohitettu_luonnos=1
#      and tilamuutokset=0 on BOTH ticks (the first records the skip trio,
#      which is an observation, not a state change).
#   C  a scan with two candidates: still one line, prs=2.
#   D  `gh pr view` fails: virheet=1, taso=error, rc 4 unchanged.
#   E  a scan with no candidates: one line, prs=0, rc 2 unchanged.
#   F  an unwritable path: the tick ends with the same rc, stderr says why.
#   G  a needs-human hold: pidatetty=1.
#   H  a refused merge (both strategies): merge_yritykset=2, mergetty=0,
#      tilamuutokset=0, taso=warn — the stuck signature.
#   J  the gh gate's exit 9 still writes its line.
#   P  pr_watch_tick_log_path: override, empty = default, RUN_ISSUES_LOG_DIR.
#   W  hermeticity guard: every test that drives pr-watch.sh keeps the tick log
#      out of this machine's real log directory (fail-closed derivation).
#
# Plain bash, mocked gh, no network. Foreign host for named-PR runs so P9 local
# cleanup is skipped and the run-dir survives.
#
# Run: bash tests/test-pr-watch-tick-log.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
PRWATCH="$HERE/../pr-watch.sh"
# shellcheck source=../lib/host.sh
. "$HERE/../lib/host.sh"
THIS_HOST="$(runner_host)"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed"
  exit 0
fi

# shellcheck source=../lib/state.sh
. "$HERE/../lib/state.sh"
# shellcheck source=../lib/paths.sh
. "$HERE/../lib/paths.sh"
# shellcheck source=../lib/tick-log.sh
. "$HERE/../lib/tick-log.sh"
set +e

FAIL=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAIL=1; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

ROOT_WORK=$(mktemp -d -t prwatch-ticklog.XXXXXX)
trap 'rm -rf "$ROOT_WORK"' EXIT

# new_case <name> — sets WORK, REPO, BIN, STATE_DIR, TL (the tick log).
new_case() {
  WORK="$ROOT_WORK/$1"; mkdir -p "$WORK"
  REPO="$WORK/repo"
  git init -q "$REPO"
  git -C "$REPO" symbolic-ref HEAD refs/heads/main
  BIN="$WORK/bin"; mkdir -p "$BIN"
  STATE_DIR="$WORK/pr"; mkdir -p "$STATE_DIR"
  TL="$WORK/logs/pr-watch-ticks.jsonl"
  printf 'false' > "$STATE_DIR/draft"
  printf 'aaaa111' > "$STATE_DIR/head"
  printf '[{"name":"auto-merge"}]' > "$STATE_DIR/labels"
  printf 'ok' > "$STATE_DIR/merge"
  printf 'ok' > "$STATE_DIR/view"
  printf 'ok' > "$STATE_DIR/auth"
  cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
S="$STATE_DIR"
case "\$1" in
  api) exit 0 ;;
esac
case "\$1 \$2" in
  "auth token") [ "\$(cat "\$S/auth")" = ok ] && echo tok || exit 1 ;;
  "pr view")
    if [ "\$(cat "\$S/view")" = fail ]; then echo "HTTP 502: Bad Gateway" >&2; exit 1; fi
    jq -nc --argjson d "\$(cat "\$S/draft")" --arg h "\$(cat "\$S/head")" \\
      --argjson l "\$(cat "\$S/labels")" \\
      '{state:"OPEN", isDraft:\$d, mergeable:"MERGEABLE", mergeStateStatus:"CLEAN",
        labels:\$l, statusCheckRollup:[], headRefName:"feature/x", headRefOid:\$h,
        baseRefName:"main"}'
    ;;
  "pr merge")
    if [ "\$(cat "\$S/merge")" = "fail" ]; then
      echo "GraphQL: Repository rule violations found (mergePullRequest)" >&2; exit 1
    fi
    echo "merged (mock)"
    ;;
  "issue view") echo '{"state":"CLOSED"}' ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$BIN/gh"
}

# seed <rid> <issue> <pr> <status> [<blocked-reason>] [<host>]
seed() {
  local rid="$1" issue="$2" pr="$3" status="$4" reason="${5:-}" host="${6:-some-other-host}"
  local rd="$REPO/.claude/run-issues/$rid" tmp
  state_init "$rd" "$rid" "$REPO" "$issue"
  state_set "$rd" "pr_url" "https://github.com/Silon-Oy/x/pull/$pr"
  state_set "$rd" "branch" "feature/x"
  tmp=$(mktemp); jq --arg h "$host" '.host = $h' "$rd/run.json" > "$tmp"; mv "$tmp" "$rd/run.json"
  if [ -n "$reason" ]; then state_finalize "$rd" "$status" "$reason"; else state_finalize "$rd" "$status"; fi
  printf '%s' "$rd"
}

# tick <target> [env...] — one watcher invocation; sets OUT, ERR and RC.
tick() {
  local target="$1"; shift
  OUT=$( env PATH="$BIN:$PATH" RUN_ISSUES_LOCK_ROOT="$WORK/locks" \
           PR_WATCH_TICK_LOG="$TL" "$@" "$PRWATCH" "$REPO" "$target" 2>&1 )
  RC=$?
}

lines() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }
# field <n> <key> — the key of line n of the tick log.
field() { sed -n "${1}p" "$TL" | jq -r ".$2"; }

ALL_FIELDS='has("ts") and has("taso") and has("viesti") and has("repo") and has("prs")
  and has("merge_yritykset") and has("mergetty") and has("tilamuutokset")
  and has("pidatetty") and has("ohitettu_luonnos") and has("virheet")'

# ===========================================================================
echo "=== A: merged PR ==="
new_case A
seed "20261101-0900-issue-1" 1 101 completed >/dev/null
tick 101
check "A rc 0" "$RC" "0"
check "A exactly one line" "$(lines "$TL")" "1"
sed -n 1p "$TL" | jq -e "$ALL_FIELDS" >/dev/null && pass "A every field present" || fail "A missing fields: $(cat "$TL")"
check "A prs" "$(field 1 prs)" "1"
check "A merge_yritykset" "$(field 1 merge_yritykset)" "1"
check "A mergetty" "$(field 1 mergetty)" "1"
[ "$(field 1 tilamuutokset)" -ge 1 ] 2>/dev/null && pass "A tilamuutokset >= 1" || fail "A tilamuutokset $(field 1 tilamuutokset)"
check "A taso" "$(field 1 taso)" "info"
check "A repo" "$(field 1 repo)" "$REPO"
check "A exit" "$(field 1 exit)" "0"
field 1 ts | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' \
  && pass "A ts is ISO 8601 UTC" || fail "A ts '$(field 1 ts)'"

# ===========================================================================
echo "=== B: draft twice on the same head ==="
new_case B
seed "20261101-0900-issue-2" 2 202 completed >/dev/null
printf 'true' > "$STATE_DIR/draft"
tick 202
check "B1 rc 4" "$RC" "4"
tick 202
check "B2 rc 4" "$RC" "4"
check "B one line per tick" "$(lines "$TL")" "2"
for n in 1 2; do
  check "B$n ohitettu_luonnos" "$(field "$n" ohitettu_luonnos)" "1"
  check "B$n tilamuutokset" "$(field "$n" tilamuutokset)" "0"
  check "B$n merge_yritykset" "$(field "$n" merge_yritykset)" "0"
done

# ===========================================================================
echo "=== C: scan, two candidates ==="
new_case C
seed "20261101-0900-issue-3" 3 303 completed "" "$THIS_HOST" >/dev/null
seed "20261101-0901-issue-4" 4 304 completed "" "$THIS_HOST" >/dev/null
printf 'true' > "$STATE_DIR/draft"
tick scan
check "C rc 4" "$RC" "4"
check "C exactly one line" "$(lines "$TL")" "1"
check "C prs" "$(field 1 prs)" "2"
check "C ohitettu_luonnos" "$(field 1 ohitettu_luonnos)" "2"
check "C remote" "$(field 1 remote)" "all"

# ===========================================================================
echo "=== D: gh pr view fails ==="
new_case D
seed "20261101-0900-issue-5" 5 505 completed >/dev/null
printf 'fail' > "$STATE_DIR/view"
tick 505
check "D rc 4 unchanged" "$RC" "4"
check "D one line" "$(lines "$TL")" "1"
check "D virheet" "$(field 1 virheet)" "1"
check "D taso" "$(field 1 taso)" "error"
check "D exit field" "$(field 1 exit)" "4"

# ===========================================================================
echo "=== E: scan, no candidates ==="
new_case E
tick scan
check "E rc 2 unchanged" "$RC" "2"
check "E one line" "$(lines "$TL")" "1"
check "E prs" "$(field 1 prs)" "0"

# ===========================================================================
echo "=== F: unwritable tick log ==="
new_case F
seed "20261101-0900-issue-6" 6 606 completed >/dev/null
printf 'true' > "$STATE_DIR/draft"
OUT=$( env PATH="$BIN:$PATH" RUN_ISSUES_LOCK_ROOT="$WORK/locks" \
         PR_WATCH_TICK_LOG=/dev/null/x/ticks.jsonl "$PRWATCH" "$REPO" 606 2>&1 )
RC=$?
check "F rc 4 unchanged" "$RC" "4"
printf '%s' "$OUT" | grep -q "write failed: /dev/null/x/ticks.jsonl" \
  && pass "F stderr names the failed write" || fail "F no write-failure line"

# ===========================================================================
echo "=== G: needs-human hold ==="
new_case G
seed "20261101-0900-issue-7" 7 707 blocked "ci_repair_failed_pr_707" >/dev/null
printf '[{"name":"auto-merge"},{"name":"needs-human"}]' > "$STATE_DIR/labels"
tick 707
tick 707
check "G rc 4" "$RC" "4"
check "G two lines" "$(lines "$TL")" "2"
check "G1 pidatetty" "$(field 1 pidatetty)" "1"
check "G2 pidatetty (silent repeat)" "$(field 2 pidatetty)" "1"
check "G2 tilamuutokset" "$(field 2 tilamuutokset)" "0"

# ===========================================================================
echo "=== H: refused merge ==="
new_case H
seed "20261101-0900-issue-8" 8 808 completed >/dev/null
printf 'fail' > "$STATE_DIR/merge"
tick 808 PR_WATCH_MERGE_FAIL_MAX=3
check "H rc 5" "$RC" "5"
check "H merge_yritykset" "$(field 1 merge_yritykset)" "2"
check "H mergetty" "$(field 1 mergetty)" "0"
check "H tilamuutokset" "$(field 1 tilamuutokset)" "0"
check "H virheet (a refusal is not a watcher error)" "$(field 1 virheet)" "0"
check "H taso = warn (the stuck signature)" "$(field 1 taso)" "warn"

# ===========================================================================
echo "=== J: gh gate exit 9 ==="
new_case J
printf 'fail' > "$STATE_DIR/auth"
tick scan
check "J rc 9 unchanged" "$RC" "9"
check "J one line" "$(lines "$TL")" "1"
check "J virheet" "$(field 1 virheet)" "1"
check "J exit field" "$(field 1 exit)" "9"

# ===========================================================================
echo "=== I: every line parses ==="
for f in "$ROOT_WORK"/*/logs/pr-watch-ticks.jsonl; do
  while IFS= read -r l; do
    printf '%s' "$l" | jq -e "$ALL_FIELDS" >/dev/null || fail "I unparseable or incomplete line in $f: $l"
  done < "$f"
done
pass "I all lines checked"

# ===========================================================================
echo "=== P: pr_watch_tick_log_path ==="
check "P1 override wins" "$(PR_WATCH_TICK_LOG=/x/y.jsonl pr_watch_tick_log_path)" "/x/y.jsonl"
check "P2 empty = default under RUN_ISSUES_LOG_DIR" \
  "$(PR_WATCH_TICK_LOG='' RUN_ISSUES_LOG_DIR=/l pr_watch_tick_log_path)" "/l/pr-watch-ticks.jsonl"
check "P3 platform default" \
  "$(unset PR_WATCH_TICK_LOG RUN_ISSUES_LOG_DIR; HOME=/h pr_watch_tick_log_path)" \
  "$(HOME=/h default_log_dir)/pr-watch-ticks.jsonl"
J1="$ROOT_WORK/p/a/b.jsonl"
json_line_append "$J1" '{"a":1}'; json_line_append "$J1" '{"a":2}'
check "P4 json_line_append creates the dir and appends" "$(lines "$J1")" "2"
json_line_append /dev/null/nope '{}' 2>/dev/null
check "P5 json_line_append returns 0 on failure" "$?" "0"

# ===========================================================================
echo "=== W: hermeticity guard ==="
# Derived from disk, fail-closed: every test that points a variable at
# pr-watch.sh must route the tick log away from the real log directory.
SET=$(grep -lE '^[[:space:]]*[A-Za-z_]+=.*/pr-watch\.sh"' "$HERE"/*.sh)
COUNT=$(printf '%s\n' "$SET" | grep -c .)
[ "$COUNT" -ge 10 ] && pass "W derived set has $COUNT files" || fail "W derived set too small ($COUNT) — derivation broken"
for f in $SET; do
  grep -qE 'PR_WATCH_TICK_LOG=|RUN_ISSUES_LOG_DIR=|HOME=' "$f" \
    || fail "W $(basename "$f") runs pr-watch.sh without isolating the tick log"
done

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "pr-watch-tick-log: all passed" || echo "pr-watch-tick-log: FAILURES"
[ "$FAIL" -eq 0 ]
