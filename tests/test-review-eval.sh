#!/usr/bin/env bash
# test-review-eval.sh — the merge-gate reviewer's regression set (issue #471):
# review-eval.sh add / list / run end to end against a gh shim on PATH, a claude
# stub (RUN_ISSUES_CLAUDE_CMD) and a local source clone (--local-clone), plus
# lib/review-eval.sh's location rule.
#
# Hermetic: HOME and the data set live in a mktemp tree; no network, no real
# agent call (CLAUDE.md §5.5). The read-only contract is asserted, not assumed:
# the gh shim refuses and records every non-GET call, and the source clone's
# status, refs and worktree list are compared before and after `run`.
#
# Run: bash tests/test-review-eval.sh   (exit 0 = all pass)

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Never the machine env file (CLAUDE.md §5.5): a path that does not exist.
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
ROOT="$(cd "$HERE/.." && pwd)"
EVAL="$ROOT/review-eval.sh"

for dep in jq git; do
  if ! command -v "$dep" >/dev/null 2>&1; then echo "SKIP: $dep not installed"; exit 0; fi
done

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1: got=[$2] expected=[$3]"; fi; }
has()  { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: [$3] not in output:
$2" ;; esac; }

FX="$(mktemp -d "${TMPDIR:-/tmp}/review-eval-test.XXXXXX")"
trap 'rm -rf "$FX"' EXIT
export HOME="$FX/home"; mkdir -p "$HOME"
export RUN_ISSUES_REVIEW_EVAL_DIR="$FX/data"
unset RUN_ISSUES_GITHUB_APP_ID RUN_ISSUES_GITHUB_APP_INSTALLATION_ID \
      RUN_ISSUES_GITHUB_APP_PRIVATE_KEY_PATH RUN_ISSUES_CLAUDE_PROFILES \
      RUN_ISSUES_CLAUDE_SETTINGS RUN_ISSUES_REVIEW_EVAL_LINE_SLACK XDG_DATA_HOME

# ---------------------------------------------------------------------------
# 1. lib/review-eval.sh — the location rule, no gh at all.
# ---------------------------------------------------------------------------
(
  # shellcheck source=lib/review-eval.sh
  . "$ROOT/lib/review-eval.sh"
  m() { if review_eval_location_match "$1" "$2" "$3"; then echo y; else echo n; fi; }
  printf '%s\n' \
    "$(m 'lib/a.sh:12' lib/a.sh '')" "$(m 'lib/a.sh:12' lib/a.sh 5)" "$(m 'lib/a.sh:16' lib/a.sh 5)" \
    "$(m '`./lib/a.sh:3-9`' lib/a.sh 7)" "$(m 'src/lib/a.sh:5' lib/a.sh 5)" "$(m 'a.sh:5' lib/a.sh 5)" \
    "$(m 'lib/xa.sh:5' lib/a.sh 5)" "$(m 'lib/a.sh' lib/a.sh 5)" "$(m 'lib/a.sh' lib/a.sh '')" \
    "$(m 'b/lib/a.sh:1' lib/a.sh '')" "$(m '' lib/a.sh '')" | tr -d '\n'
  echo
  RUN_ISSUES_REVIEW_EVAL_LINE_SLACK=0; echo "$(m 'lib/a.sh:6' lib/a.sh 5)$(m 'lib/a.sh:5' lib/a.sh 5)"
  review_eval_id_valid 'o__r__5' && echo idok
  review_eval_id_valid '../x__r__5' || echo idbad1
  review_eval_id_valid 'o/x__r__5' || echo idbad2
) > "$FX/unit.out" 2>&1
check "location rule: path, slack, suffix at / only, line required when known" \
  "$(sed -n 1p "$FX/unit.out")" "yynyyynnyyn"
check "location rule: slack 0 is exact" "$(sed -n 2p "$FX/unit.out")" "ny"
check "case id: valid / traversal / slash refused" "$(sed -n '3,5p' "$FX/unit.out" | tr '\n' ' ')" "idok idbad1 idbad2 "

# ---------------------------------------------------------------------------
# 2. Fixtures: a source clone, a gh shim, a claude stub.
# ---------------------------------------------------------------------------
SRC="$FX/src"
git init -q -b main "$SRC"
git -C "$SRC" config user.email t@example.invalid; git -C "$SRC" config user.name t
mkdir -p "$SRC/lib"
seq 1 20 > "$SRC/lib/a.sh"; seq 1 20 > "$SRC/lib/b.sh"
git -C "$SRC" add -A; git -C "$SRC" commit -qm base
BASE_SHA=$(git -C "$SRC" rev-parse HEAD)
git -C "$SRC" checkout -qb auto-run/acme-app-issue-4-x
sed -i.bak 's/^6$/six/' "$SRC/lib/a.sh"; sed -i.bak 's/^12$/twelve/' "$SRC/lib/b.sh"; rm -f "$SRC"/lib/*.bak
git -C "$SRC" commit -qam "feat: x"
HEAD_SHA=$(git -C "$SRC" rev-parse HEAD)
git -C "$SRC" checkout -q main
git -C "$SRC" remote add origin "https://github.com/acme/app.git"

BIN="$FX/bin"; mkdir -p "$BIN"
GHDATA="$FX/gh"; mkdir -p "$GHDATA"
export GHDATA GH_LOG="$FX/gh.log"
: > "$GH_LOG"
cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
# gh shim: GET `gh api <path>` only. Any method/field flag is refused and logged
# as NONGET. <path> without its query, `/` → `_`, answers from $GHDATA/<key>.json;
# page>1 answers []; a missing file is a 404.
printf '%s\n' "$*" >> "$GH_LOG"
[ "$1" = "api" ] || { echo "NONGET $*" >> "$GH_LOG"; exit 64; }
for a in "$@"; do
  case "$a" in -X|--method|-f|-F|--field|--raw-field|--input) echo "NONGET $*" >> "$GH_LOG"; exit 64 ;; esac
done
path="$2"
page="$(printf '%s' "$path" | sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p')"
[ -n "$page" ] && [ "$page" -gt 1 ] && { printf '[]'; exit 0; }
key="$(printf '%s' "${path%%\?*}" | tr '/' '_')"
f="$GHDATA/$key.json"
if [ -f "$f" ]; then cat "$f"; else echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
SH
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"

export STUB_OUT="$FX/stub.out" STUB_LOG="$FX/stub.log"
cat > "$BIN/claude-stub" <<'SH'
#!/usr/bin/env bash
# claude stub: records where it ran and what it saw, prints $STUB_OUT.
{ printf 'cwd=%s head=%s base=%s\n' "$PWD" "$(git rev-parse HEAD 2>/dev/null)" \
    "$(git rev-parse origin/main 2>/dev/null)"
  git diff --stat origin/main...HEAD 2>/dev/null | tail -n 1; } >> "$STUB_LOG"
# The gate's finding verifier gets $STUB_VERIFY_OUT when it is set (issue #474).
case "$*" in
  *"löydöksen tarkastaja"*) [ -n "${STUB_VERIFY_OUT:-}" ] && { cat "$STUB_VERIFY_OUT"; exit 0; } ;;
esac
cat "$STUB_OUT"
SH
chmod +x "$BIN/claude-stub"
export RUN_ISSUES_CLAUDE_CMD="$BIN/claude-stub"

g() { printf '%s' "$2" > "$GHDATA/$(printf '%s' "$1" | tr '/' '_').json"; }
PR_TPL='{number: $n, title: $t, body: "impl", merged_at: $m, updated_at: $m, merge_commit_sha: $mc,
  base: {ref: "main", sha: $b}, head: {ref: $h, sha: $hs}}'
mkpr() {  # mkpr <n> <title> <merged_at|null> <merge-sha> <head-ref>
  jq -nc --argjson n "$1" --arg t "$2" --arg m "$3" --arg mc "$4" --arg b "$BASE_SHA" --arg h "$5" \
    --arg hs "$HEAD_SHA" "$PR_TPL | if .merged_at == \"null\" then .merged_at = null else . end"
}
P5=$(mkpr 5 "feat: x" 2026-10-05T00:00:00Z m5 auto-run/acme-app-issue-4-x)
P6=$(mkpr 6 "feat: y" 2026-10-05T00:00:00Z m6 auto-run/acme-app-issue-3-y)
P8=$(mkpr 8 "feat: z" 2026-10-05T00:00:00Z m8 auto-run/acme-app-issue-2-z)
P9=$(mkpr 9 "feat: open" null "" auto-run/acme-app-issue-1-o)
g repos/acme/app/pulls/5 "$P5"; g repos/acme/app/pulls/6 "$P6"
g repos/acme/app/pulls/8 "$P8"; g repos/acme/app/pulls/9 "$P9"
g repos/acme/app/pulls "[$P5,$P6,$P8]"
g repos/acme/app/commits '[{"sha":"rv8","commit":{"message":"Revert \"feat: z\"\n\nThis reverts commit m8.","committer":{"date":"2026-10-06T00:00:00Z"}}}]'
g repos/acme/app/issues '[{"number":7,"title":"fix: regression from #5","body":"","created_at":"2026-10-06T00:00:00Z","pull_request":{}}]'
g repos/acme/app/issues/7 '{"number":7,"title":"fix: regression from #5","pull_request":{}}'
g repos/acme/app/issues/4 '{"number":4,"title":"Do x","body":"Acceptance: x works."}'
g repos/acme/app/pulls/5/files '[{"filename":"lib/a.sh"},{"filename":"lib/b.sh"}]'
g repos/acme/app/pulls/7/files '[{"filename":"lib/a.sh"},{"filename":"README.md"}]'
g repos/acme/app/commits/rv8 '{"sha":"rv8000000","commit":{"message":"Revert \"feat: z\""},"files":[{"filename":"lib/a.sh"},{"filename":"lib/b.sh"}]}'

CASES="$RUN_ISSUES_REVIEW_EVAL_DIR/cases"

# ---------------------------------------------------------------------------
# 3. add
# ---------------------------------------------------------------------------
rc=0; out=$(bash "$EVAL" run 2>&1) || rc=$?
check "run without a data set -> exit 2" "$rc" 2

rc=0; out=$(bash "$EVAL" add --repo acme/app --pr 5 2>&1) || rc=$?
check "add: one command from the fix-rate result -> exit 0" "$rc" 0
C5="$CASES/acme__app__5.json"
if ( . "$ROOT/lib/review-eval.sh"; review_eval_case_valid "$C5" ); then ok "add: case file is valid"; else bad "add: case file invalid"; fi
check "add: kind fixed, fix PR #7 from fixed_by" "$(jq -c '[.kind, .fix_refs]' "$C5" 2>/dev/null)" '["fixed",[{"kind":"pr","ref":7}]]'
check "add: known location = file shared with the fix" "$(jq -c '.known_locations' "$C5" 2>/dev/null)" '[{"path":"lib/a.sh","line":null}]'
check "add: SHAs and human confirmation recorded" "$(jq -c '[.base_sha == "'"$BASE_SHA"'", .head_sha == "'"$HEAD_SHA"'", .confirmed_by_human]' "$C5" 2>/dev/null)" '[true,true,true]'
has "add: issue context from the branch's issue" "$(jq -r '.issue_context' "$C5" 2>/dev/null)" "Acceptance: x works."
check "atomic-write: no temp file left in cases/" "$(find "$CASES" -name '.*tmp*' | wc -l | tr -d ' ')" 0

BEFORE=$(cat "$C5")
rc=0; out=$(bash "$EVAL" add --repo acme/app --pr 5 --note other 2>&1) || rc=$?
check "idempotent-retry: repeated add -> exit 4" "$rc" 4
if [ "$(cat "$C5")" = "$BEFORE" ]; then ok "idempotent-retry: case untouched"; else bad "idempotent-retry: case changed"; fi
rc=0; bash "$EVAL" add --repo acme/app --pr 5 --note replaced >/dev/null 2>&1 || rc=$?
check "add without --force after a change: refused, untouched, one file" "$rc:$(jq -r .note "$C5"):$(find "$CASES" -name 'acme__app__5*' | wc -l | tr -d ' ')" "4:null:1"
rc=0; bash "$EVAL" add --repo acme/app --pr 5 --note replaced --force >/dev/null 2>&1 || rc=$?
check "add --force replaces (one file, new content)" "$rc:$(jq -r .note "$C5"):$(find "$CASES" -name '*acme__app__5*' | wc -l | tr -d ' ')" "0:replaced:1"

rc=0; out=$(bash "$EVAL" add --repo acme/app --pr 6 2>&1) || rc=$?
check "add: no revert/after-fix known -> exit 3" "$rc" 3
rc=0; out=$(bash "$EVAL" add --repo acme/app --pr 9 2>&1) || rc=$?
check "add: unmerged PR -> exit 3" "$rc" 3
rc=0; out=$(bash "$EVAL" add --repo acme/app --pr 8 2>&1) || rc=$?
check "add: reverted PR without --location -> exit 3" "$rc" 3
has "add: reverted message names --location" "$out" "--location"
rc=0; out=$(bash "$EVAL" add --repo acme/app --pr 8 --location lib/b.sh:12 --dry-run 2>/dev/null) || rc=$?
check "add --dry-run: prints, writes nothing" "$rc:$([ -f "$CASES/acme__app__8.json" ] && echo y || echo n):$(jq -r .kind <<<"$out" 2>/dev/null)" "0:n:reverted"
rc=0; bash "$EVAL" add --repo acme/app --pr 8 --location lib/b.sh:12 >/dev/null 2>&1 || rc=$?
check "add: reverted PR with --location" "$rc:$(jq -c '[.kind, .fix_refs[0].kind, .known_locations]' "$CASES/acme__app__8.json" 2>/dev/null)" \
  '0:["reverted","commit",[{"path":"lib/b.sh","line":12}]]'
rc=0; bash "$EVAL" add --repo acme/app --pr 6 --fix 7 --location lib/a.sh:6 >/dev/null 2>&1 || rc=$?
check "add --fix names the fix without the lookup" "$rc:$(jq -c '[.kind, .fix_refs]' "$CASES/acme__app__6.json" 2>/dev/null)" '0:["fixed",[{"kind":"pr","ref":7}]]'
rm -f "$CASES/acme__app__6.json"
rc=0; bash "$EVAL" add --repo 'acme/app;x' --pr 5 >/dev/null 2>&1 || rc=$?
check "add: bad --repo -> exit 1" "$rc" 1

rc=0; out=$(bash "$EVAL" list 2>&1) || rc=$?
check "list -> exit 0" "$rc" 0
has "list: a row per case" "$out" "acme__app__8	reverted	lib/b.sh:12"

# ---------------------------------------------------------------------------
# 4. run — found / missed / launch_failed, read-only towards the source.
# ---------------------------------------------------------------------------
snap() { git -C "$SRC" status --porcelain; git -C "$SRC" for-each-ref; ls -a "$SRC/.git/worktrees" 2>/dev/null; git -C "$SRC" config --list --local; }
SNAP_BEFORE=$(snap)

printf 'Katselmus.\nFINDING: high | high | lib/a.sh:6 | six breaks\nMERGE_GATE_RESULT: FINDINGS\n' > "$STUB_OUT"
rc=0; out=$(bash "$EVAL" run --case acme__app__5 --local-clone "$SRC" 2>"$FX/err") || rc=$?
check "run: finding at the known file -> exit 0" "$rc" 0
has "run: found row" "$out" "acme__app__5	review	found	1	1"
has "run: summary" "$out" "found 1/1"
has "run: stub ran at the case head with origin/<base> at its base" "$(cat "$STUB_LOG")" "head=$HEAD_SHA base=$BASE_SHA"
has "run: the reviewer sees the PR's diff" "$(cat "$STUB_LOG")" "2 files changed"
has "run: prompt is the code-review gate's" "$(cat "$FX/err")" "16-code-review"

rc=0; out=$(bash "$EVAL" run --local-clone "$SRC" --json 2>/dev/null) || rc=$?
check "run: one finding hits #5, misses #8 (line 12 vs 6) -> exit 5" "$rc" 5
check "run --json: one row per case" "$(jq '.cases | length' <<<"$out")" 2
check "run --json: results per case" "$(jq -c '[.cases[] | [.case, .result]]' <<<"$out")" '[["acme__app__5","found"],["acme__app__8","missed"]]'
check "run --json: found_rate" "$(jq -c '.summary | [.found, .missed, .launch_failed, .found_rate]' <<<"$out")" "[1,1,0,0.5]"

# The code-review gate verifies each finding before it may hold (issue #474):
# a refuted or pre-existing hit does not hold the merge, so it is not `found`.
export STUB_VERIFY_OUT="$FX/verify.out"
printf 'Ei ole.\nVERIFY_REASON: base has it\nVERIFY_RESULT: PRE_EXISTING\n' > "$STUB_VERIFY_OUT"
rc=0; out=$(bash "$EVAL" run --case acme__app__5 --local-clone "$SRC" --json 2>/dev/null) || rc=$?
check "run: hit set aside by the verifier -> missed, exit 5" "$rc" 5
check "run --json: set-aside finding recorded with its verdict" \
  "$(jq -c '.cases[0] | [.result, .set_aside]' <<<"$out")" '["missed",["PRE_EXISTING|base has it|high|high|lib/a.sh:6|six breaks"]]'
printf 'VERIFY_RESULT: CONFIRMED\n' > "$STUB_VERIFY_OUT"
rc=0; out=$(bash "$EVAL" run --case acme__app__5 --local-clone "$SRC" 2>/dev/null) || rc=$?
check "run: confirmed by the verifier -> found, exit 0" "$rc" 0
has "run: confirmed row, nothing set aside" "$out" "acme__app__5	review	found	1	1	0"
printf 'VERIFY_RESULT: REFUTED\n' > "$STUB_VERIFY_OUT"
rc=0; out=$(bash "$EVAL" run --case acme__app__5 --local-clone "$SRC" --gate security 2>/dev/null) || rc=$?
check "run --gate security: no verify pass, the hit stands -> exit 0" "$rc" 0
unset STUB_VERIFY_OUT

printf 'All good.\nMERGE_GATE_RESULT: CLEAN\n' > "$STUB_OUT"
rc=0; out=$(bash "$EVAL" run --case acme__app__5 --local-clone "$SRC" 2>/dev/null) || rc=$?
check "run: CLEAN -> missed, exit 5" "$rc" 5
has "run: missed row" "$out" "acme__app__5	review	missed	0	0"

printf 'I could not decide.\n' > "$STUB_OUT"
rc=0; out=$(bash "$EVAL" run --case acme__app__5 --local-clone "$SRC" 2>/dev/null) || rc=$?
check "run: unparseable output -> launch_failed, exit 6" "$rc" 6
has "run: launch_failed row" "$out" "acme__app__5	review	launch_failed"

rc=0; bash "$EVAL" run --case ../etc__x__1 >/dev/null 2>&1 || rc=$?
check "run: bad case id -> exit 1" "$rc" 1
rc=0; bash "$EVAL" run --case acme__app__99 >/dev/null 2>&1 || rc=$?
check "run: unknown case -> exit 2" "$rc" 2
rc=0; bash "$EVAL" run --gate semantic >/dev/null 2>&1 || rc=$?
check "run: semantic gate refused -> exit 1" "$rc" 1

if [ "$(snap)" = "$SNAP_BEFORE" ]; then ok "read-only: source clone status, refs, worktrees and config unchanged"; else bad "read-only: source clone changed:
$(diff <(printf "%s\n" "$SNAP_BEFORE") <(snap))"; fi
check "read-only: gh saw no non-GET call" "$(grep -c NONGET "$GH_LOG")" 0
check "read-only: no temp clone left behind" "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'review-eval.*' -newer "$FX/unit.out" 2>/dev/null | wc -l | tr -d ' ')" 0

echo "----------------------------------------"
echo "review-eval: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
