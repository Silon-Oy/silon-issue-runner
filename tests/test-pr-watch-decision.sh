#!/usr/bin/env bash
# test-pr-watch-decision.sh — unit tests for lib/pr-watch-lib.sh:pr_decide.
#
# Pure decision logic, no GitHub access. Feeds mocked `gh pr view` JSON and
# asserts the decision token. Enforces the core invariant: MERGE is only ever
# returned when (merge label AND not a draft AND mergeable AND
# ci==GREEN) all hold together. No mergeStateStatus bypasses the CI gate:
# UNSTABLE is gated like CLEAN (issue #456 — on an unprotected base branch
# GitHub reports UNSTABLE while a check is still queued or running).
#
# Run: bash tests/test-pr-watch-decision.sh   (exit 0 = all pass)

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
# Hermetic: the watcher's tick log never reaches this machine's real log (#444).
export PR_WATCH_TICK_LOG=/dev/null
# shellcheck source=../lib/pr-watch-lib.sh
. "$HERE/../lib/pr-watch-lib.sh"

PASS=0
FAIL=0

# mk <state> <mergeable> <mergeState> <label> <ci-conclusion> [<is-draft>]
# Empty <label> => no labels; empty <ci> => empty rollup (= green, no checks).
# <is-draft> is the JSON value of isDraft (default false).
mk() {
  jq -nc --arg s "$1" --arg m "$2" --arg ms "$3" --arg lbl "$4" --arg ci "$5" \
    --argjson d "${6:-false}" '
    {state:$s, isDraft:$d, mergeable:$m, mergeStateStatus:$ms,
     labels: (if $lbl=="" then [] else [{name:$lbl}] end),
     statusCheckRollup: (if $ci=="" then [] else [{status:"COMPLETED", conclusion:$ci}] end)}'
}

# assert <name> <expected> <json> <enable-res> <label> [enable-ci-repair]
assert() {
  local name="$1" expected="$2" json="$3" res="$4" lbl="$5" repair="${6:-0}"
  local got
  got=$(pr_decide "$json" "$res" "$lbl" "$repair")
  if [ "$got" = "$expected" ]; then
    PASS=$((PASS + 1))
    printf 'PASS  %-40s -> %s\n' "$name" "$got"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL  %-40s -> got=%s expected=%s\n' "$name" "$got" "$expected"
  fi
}

L=auto-merge

# --- conflict resolution OFF (default) ---
assert "label+green+clean=MERGE"   MERGE         "$(mk OPEN MERGEABLE CLEAN $L SUCCESS)"        0 "$L"
assert "no-label=SKIP_NO_LABEL"    SKIP_NO_LABEL "$(mk OPEN MERGEABLE CLEAN '' SUCCESS)"        0 "$L"
assert "label+red=WAIT_CI"         WAIT_CI       "$(mk OPEN MERGEABLE CLEAN $L FAILURE)"        0 "$L"
assert "label+dirty+resOFF=WAIT"   WAIT_DIRTY    "$(mk OPEN CONFLICTING DIRTY $L SUCCESS)"      0 "$L"
assert "label+behind+resOFF=WAIT"  WAIT_DIRTY    "$(mk OPEN MERGEABLE BEHIND $L SUCCESS)"       0 "$L"
assert "closed=SKIP_CLOSED"        SKIP_CLOSED   "$(mk MERGED MERGEABLE CLEAN $L SUCCESS)"      0 "$L"
assert "blocked=SKIP_BLOCKED"      SKIP_BLOCKED  "$(mk OPEN MERGEABLE BLOCKED $L SUCCESS)"      0 "$L"

# --- issue #131: a failed/empty fetch is SKIP_UNKNOWN, NOT SKIP_CLOSED ---------
# A blank .state or an absent .labels / .statusCheckRollup means `gh pr view`
# failed (rate limit / network / permissions), not that the PR is closed.
# Conflating the two silently stalls an open auto-merge PR for a whole rate-limit
# episode: SKIP_CLOSED is the very decision #65 suppresses on repeat, so the stall
# would leave no log line at all. These must classify DISTINCTLY as SKIP_UNKNOWN.
assert "empty-payload=SKIP_UNKNOWN"   SKIP_UNKNOWN ""              0 "$L"
assert "empty-object=SKIP_UNKNOWN"    SKIP_UNKNOWN "{}"            0 "$L"
assert "broken-json=SKIP_UNKNOWN"     SKIP_UNKNOWN "{not valid"   0 "$L"
# Partial payload: .state present but a required key missing (truncated response).
# No merge/skip decision is drawn from half a payload — SKIP_UNKNOWN.
assert "partial-no-labels=SKIP_UNKNOWN" SKIP_UNKNOWN \
  '{"state":"OPEN","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","statusCheckRollup":[]}' 0 "$L"
assert "partial-no-rollup=SKIP_UNKNOWN" SKIP_UNKNOWN \
  '{"state":"OPEN","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","labels":[]}'            0 "$L"
# A payload without isDraft cannot say the PR is ready: a caller that did not
# ask for the key must not read as "ready to merge".
assert "partial-no-isDraft=SKIP_UNKNOWN" SKIP_UNKNOWN \
  '{"state":"OPEN","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","labels":[{"name":"auto-merge"}],"statusCheckRollup":[]}' 0 "$L"
# Regression: genuine CLOSED/MERGED stay SKIP_CLOSED (blank state is the ONLY
# unknown), and an OPEN PR with a COMPLETE payload but an empty labels array is
# SKIP_NO_LABEL, NOT SKIP_UNKNOWN — an empty array is present, not missing.
assert "genuine-closed=SKIP_CLOSED"    SKIP_CLOSED   "$(mk CLOSED MERGEABLE CLEAN $L SUCCESS)"  0 "$L"
assert "open+empty-labels=SKIP_NO_LABEL" SKIP_NO_LABEL "$(mk OPEN MERGEABLE CLEAN '' SUCCESS)"  0 "$L"

# --- drafts: GitHub reports a draft as CLEAN + MERGEABLE (its DRAFT merge state
#     was retired), so isDraft alone holds it. A draft is never MERGE, never
#     REBASE (no push onto a branch a human is still working on), never FIX_CI. ---
assert "draft+clean+green=SKIP_DRAFT"     SKIP_DRAFT "$(mk OPEN MERGEABLE CLEAN  $L SUCCESS true)" 0 "$L"
assert "draft+behind+resON=SKIP_DRAFT"    SKIP_DRAFT "$(mk OPEN MERGEABLE BEHIND $L SUCCESS true)" 1 "$L"
assert "draft+red+repairON=SKIP_DRAFT"    SKIP_DRAFT "$(mk OPEN MERGEABLE CLEAN  $L FAILURE true)" 0 "$L" 1
assert "draft+unstable=SKIP_DRAFT"        SKIP_DRAFT "$(mk OPEN MERGEABLE UNSTABLE $L FAILURE true)" 0 "$L" 1
# Fail-closed: anything but an explicit false is a draft.
assert "isDraft-null=SKIP_DRAFT"          SKIP_DRAFT "$(mk OPEN MERGEABLE CLEAN  $L SUCCESS null)" 0 "$L"
# Ordering: closed and unlabelled keep their own verdicts on a draft.
assert "draft+closed=SKIP_CLOSED"         SKIP_CLOSED   "$(mk CLOSED MERGEABLE CLEAN $L SUCCESS true)" 0 "$L"
assert "draft+no-label=SKIP_NO_LABEL"     SKIP_NO_LABEL "$(mk OPEN MERGEABLE CLEAN '' SUCCESS true)" 0 "$L"
# Marked ready: the same PR decides normally.
assert "ready(was draft)=MERGE"           MERGE      "$(mk OPEN MERGEABLE CLEAN  $L SUCCESS false)" 0 "$L"

# --- the review guide (issue #473): a PR that changes REVIEW.md is a human's
# merge whatever label it carries. Decided after the draft gate, before any
# action (rebase, CI repair); a payload without `files` (status.sh's list) is
# not held on it.
with_files() { jq -c --argjson f "$2" '. + {files: $f}' <<<"$1"; }
G='[{"path":"src/a.php"},{"path":"REVIEW.md"}]'
assert "guide+green+clean=SKIP_REVIEW_GUIDE" SKIP_REVIEW_GUIDE "$(with_files "$(mk OPEN MERGEABLE CLEAN $L SUCCESS)" "$G")" 0 "$L"
assert "guide+behind+resON=SKIP_REVIEW_GUIDE" SKIP_REVIEW_GUIDE "$(with_files "$(mk OPEN MERGEABLE BEHIND $L SUCCESS)" "$G")" 1 "$L"
assert "guide+red+repairON=SKIP_REVIEW_GUIDE" SKIP_REVIEW_GUIDE "$(with_files "$(mk OPEN MERGEABLE CLEAN $L FAILURE)" "$G")" 0 "$L" 1
assert "guide+draft=SKIP_DRAFT"              SKIP_DRAFT    "$(with_files "$(mk OPEN MERGEABLE CLEAN $L SUCCESS true)" "$G")" 0 "$L"
assert "guide+no-label=SKIP_NO_LABEL"        SKIP_NO_LABEL "$(with_files "$(mk OPEN MERGEABLE CLEAN '' SUCCESS)" "$G")" 0 "$L"
assert "other-files+green=MERGE"             MERGE         "$(with_files "$(mk OPEN MERGEABLE CLEAN $L SUCCESS)" '[{"path":"docs/REVIEW.md"}]')" 0 "$L"
assert "files-at-cap=SKIP_REVIEW_GUIDE"      SKIP_REVIEW_GUIDE "$(with_files "$(mk OPEN MERGEABLE CLEAN $L SUCCESS)" "$(jq -nc '[range(100) | {path: "f\(.)"}]')")" 0 "$L"
# Issue #558: a list over the cap that the watcher completed decides on its
# paths; one it could not read in full is still held.
F132=$(jq -nc '[range(132) | {path: "f\(.)"}]')
assert "132-complete-no-guide=MERGE"   MERGE "$(with_files "$(mk OPEN MERGEABLE CLEAN $L SUCCESS)" "$F132" | jq -c '.filesComplete = true')" 0 "$L"
assert "132-complete-guide=SKIP_REVIEW_GUIDE" SKIP_REVIEW_GUIDE "$(with_files "$(mk OPEN MERGEABLE CLEAN $L SUCCESS)" "$(jq -c '. + [{path: "REVIEW.md"}]' <<<"$F132")" | jq -c '.filesComplete = true')" 0 "$L"
assert "cap-unreadable=SKIP_REVIEW_GUIDE" SKIP_REVIEW_GUIDE "$(with_files "$(mk OPEN MERGEABLE CLEAN $L SUCCESS)" "$(jq -nc '[range(100) | {path: "f\(.)"}]')" | jq -c '.filesUnreadable = true')" 0 "$L"

# --- conflict resolution ON ---
assert "label+behind+resON=REBASE" REBASE        "$(mk OPEN MERGEABLE BEHIND $L SUCCESS)"       1 "$L"
assert "label+dirty+resON=REBASE"  REBASE        "$(mk OPEN CONFLICTING DIRTY $L SUCCESS)"      1 "$L"

# --- pending CI check (real pending, not empty rollup) ---
PENDING=$(jq -nc '{state:"OPEN",isDraft:false,mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",
  labels:[{name:"auto-merge"}],statusCheckRollup:[{status:"IN_PROGRESS",conclusion:null}]}')
assert "label+pending=WAIT_CI"     WAIT_CI       "$PENDING" 0 "$L"

# --- CI repair (issue #25): the new FIX_CI token, 4th arg = enable_ci_repair ---
# The motivating case is a REQUIRED check red => mergeStateStatus BLOCKED. RED +
# repair ON => FIX_CI; RED + repair OFF => WAIT_CI (bit-for-bit prior behaviour);
# PENDING => WAIT_CI regardless.
assert "red+blocked+repairON=FIX_CI"  FIX_CI   "$(mk OPEN MERGEABLE BLOCKED $L FAILURE)"  0 "$L" 1
assert "red+clean+repairON=FIX_CI"    FIX_CI   "$(mk OPEN MERGEABLE CLEAN   $L FAILURE)"  0 "$L" 1
assert "red+blocked+repairOFF=WAIT"   WAIT_CI  "$(mk OPEN MERGEABLE BLOCKED $L FAILURE)"  0 "$L" 0
assert "red+clean+repairOFF=WAIT"     WAIT_CI  "$(mk OPEN MERGEABLE CLEAN   $L FAILURE)"  0 "$L" 0
assert "pending+repairON=WAIT_CI"     WAIT_CI  "$PENDING"                                 0 "$L" 1

# Edge (issue #456, reverses #276 symptom C): UNSTABLE gets no CI exemption.
# On a base branch without required checks GitHub reports UNSTABLE for ANY
# non-passing status — a queued or running check included — so the exemption
# merged a PR whose CI had not finished. UNSTABLE + red is gated like CLEAN +
# red: FIX_CI with repair ON, WAIT_CI without.
assert "unstable+red+repairON=FIX_CI"  FIX_CI   "$(mk OPEN MERGEABLE UNSTABLE $L FAILURE)" 0 "$L" 1
assert "unstable+red+repairOFF=WAIT"   WAIT_CI  "$(mk OPEN MERGEABLE UNSTABLE $L FAILURE)" 0 "$L" 0
assert "unstable+green=MERGE"          MERGE    "$(mk OPEN MERGEABLE UNSTABLE $L SUCCESS)" 0 "$L" 1
# UNSTABLE but NOT mergeable (e.g. GitHub still computing) must not merge.
assert "unstable+green+notmergeable=WAIT" WAIT_CI "$(mk OPEN CONFLICTING UNSTABLE $L SUCCESS)" 0 "$L" 1

# --- issue #456 reproduction: one finished green job + one queued/running job.
#     Silon-Oy/tyoalusta#131 was merged with `pytest` COMPLETED/SUCCESS while
#     `kayttoliittyma` was still in_progress. Every variant must WAIT_CI, on
#     UNSTABLE (what an unprotected branch reports) and CLEAN alike, with CI
#     repair on or off — an unfinished check is not a red one.
# mk_partial <mergeState> <second-rollup-entry-json>
mk_partial() {
  jq -nc --arg ms "$1" --argjson e "$2" '
    {state:"OPEN", isDraft:false, mergeable:"MERGEABLE", mergeStateStatus:$ms,
     labels:[{name:"auto-merge"}],
     statusCheckRollup:[{__typename:"CheckRun", name:"pytest", status:"COMPLETED", conclusion:"SUCCESS"}, $e]}'
}
for entry in \
  '{"__typename":"CheckRun","name":"kayttoliittyma","status":"IN_PROGRESS","conclusion":""}' \
  '{"__typename":"CheckRun","name":"kayttoliittyma","status":"QUEUED","conclusion":""}' \
  '{"__typename":"CheckRun","name":"kayttoliittyma","status":"IN_PROGRESS","conclusion":null}' \
  '{"__typename":"StatusContext","context":"ci/legacy","state":"PENDING"}'; do
  kind=$(jq -r '.status // .state' <<<"$entry")
  for ms in UNSTABLE CLEAN; do
    for repair in 0 1; do
      assert "456:green+$kind+$ms+repair$repair=WAIT" WAIT_CI "$(mk_partial "$ms" "$entry")" 0 "$L" "$repair"
    done
  done
done

# server-state-guard: no mergeStateStatus GitHub can report turns a rollup with
# an unfinished check into MERGE. The watcher, not GitHub's verdict on an
# unprotected branch, is the gate.
running='{"__typename":"CheckRun","name":"kayttoliittyma","status":"IN_PROGRESS","conclusion":""}'
for ms in CLEAN HAS_HOOKS UNSTABLE BLOCKED UNKNOWN BEHIND DIRTY; do
  for res in 0 1; do
    for repair in 0 1; do
      d=$(pr_decide "$(mk_partial "$ms" "$running")" "$res" "$L" "$repair")
      if [ "$d" != "MERGE" ]; then
        PASS=$((PASS + 1))
      else
        FAIL=$((FAIL + 1))
        printf 'FAIL  456 sweep ms=%s res=%s repair=%s -> MERGE with a running check\n' "$ms" "$res" "$repair"
      fi
    done
  done
done

# Edge: a PR that is both DIRTY and red rebases FIRST — REBASE (res ON) takes
# precedence over FIX_CI, so the two paths never nest in one invocation.
assert "dirty+red+resON+repairON=REBASE" REBASE "$(mk OPEN CONFLICTING DIRTY $L FAILURE)" 1 "$L" 1
assert "behind+red+resON+repairON=REBASE" REBASE "$(mk OPEN MERGEABLE BEHIND $L FAILURE)" 1 "$L" 1

# INVARIANT still holds with repair ON: FIX_CI is never MERGE.
assert "red+repairON!=MERGE(is FIX)" FIX_CI "$(mk OPEN MERGEABLE CLEAN $L FAILURE)" 0 "$L" 1

# --- INVARIANT: MERGE requires all four. Brute-force every combination of
#     the four gate inputs and assert MERGE only with the all-true row. ---
echo "--- invariant sweep: MERGE iff (label AND not draft AND green AND mergeable) ---"
for has_label in 0 1; do
  for draft in true false; do
    for ci in SUCCESS FAILURE; do
      for ms in CLEAN UNSTABLE DIRTY; do
        lbl=""; [ "$has_label" = "1" ] && lbl="$L"
        mrg="MERGEABLE"; [ "$ms" = "DIRTY" ] && mrg="CONFLICTING"
        j=$(mk OPEN "$mrg" "$ms" "$lbl" "$ci" "$draft")
        d=$(pr_decide "$j" 0 "$L")
        should_merge=0
        if [ "$has_label" = "1" ] && [ "$draft" = "false" ] && [ "$ci" = "SUCCESS" ] && [ "$ms" != "DIRTY" ]; then
          should_merge=1
        fi
        if [ "$should_merge" = "1" ] && [ "$d" = "MERGE" ]; then
          PASS=$((PASS + 1))
        elif [ "$should_merge" = "0" ] && [ "$d" != "MERGE" ]; then
          PASS=$((PASS + 1))
        else
          FAIL=$((FAIL + 1))
          printf 'FAIL  invariant label=%s draft=%s ci=%s ms=%s -> %s (should_merge=%s)\n' \
            "$has_label" "$draft" "$ci" "$ms" "$d" "$should_merge"
        fi
      done
    done
  done
done

# ---------------------------------------------------------------------------
# Layer 2 (issue #131): SKIP_UNKNOWN must NEVER be written to state.jsonl as a
# pr_classified decision — otherwise the pr_last_decision tail-read learns a
# transient rate-limit failure as history (and, should #130 ever filter the scan
# on that history, permanently drops the PR). Runs pr-watch.sh with a mocked gh
# whose `pr view` serves an empty payload (an exit-0 soft failure that slips past
# the hard `if ! gh pr view` guard), and asserts: no pr_classified event, no
# merge, and a log line. A genuine CLOSED PR is the contrast — it DOES record the
# first SKIP_CLOSED — proving the non-recording is specific to the unknown case.
# ---------------------------------------------------------------------------
echo "--- pr-watch.sh integration: SKIP_UNKNOWN is not recorded ---"

PRWATCH="$HERE/../pr-watch.sh"
STATE_LIB="$HERE/../lib/state.sh"

# run_unknown_case <name> <pr-view-payload> <expect-classified:0|1> [<expect-merged:0|1|any>]
run_unknown_case() {
  local name="$1" payload="$2" expect_classified="$3" expect_merged="${4:-any}"

  local WORK; WORK=$(mktemp -d -t prwatch-unknown.XXXXXX)
  local REPO="$WORK/repo"
  git -C "$WORK" init -q "repo"

  local BIN="$WORK/bin"; mkdir -p "$BIN"
  local CALL_LOG="$WORK/gh-calls.log"; : > "$CALL_LOG"

  # gh mock: `pr view` prints the given payload (empty string => soft failure);
  # `pr merge` is recorded so we can assert it never fires. Everything else 0.
  cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
case "\$*" in "api repos/"*"/parent") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac  # no epic parent (#512)
case "\$*" in "api repos/"*"/compare/"*) echo '{"behind_by":0}'; exit 0 ;; esac  # base up to date (#560)
echo "gh \$*" >> "$CALL_LOG"
case "\$1 \$2" in
  "pr view")  printf '%s' '$payload' ;;
  "pr merge") echo "merged (mock)" ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$BIN/gh"

  local RID="20260829-1200-issue-77"
  local RD="$REPO/.claude/run-issues/$RID"
  # shellcheck source=../lib/state.sh
  . "$STATE_LIB"
  state_init "$RD" "$RID" "$REPO" "77"
  state_set "$RD" "pr_url" "https://github.com/Silon-Oy/dotfiles/pull/900"
  state_finalize "$RD" "completed"

  local out; out="$WORK/out.log"
  local rc=0
  (
    export PATH="$BIN:$PATH"
    export RUN_ISSUES_LOCK_ROOT="$WORK/locks"
    export PR_WATCH_ENABLE_CONFLICT_RESOLUTION=0
    set +e
    "$PRWATCH" "$REPO" 900 >"$out" 2>&1
    set -e
  ) || rc=$?

  local classified=0
  grep -q '"event":"pr_classified"' "$RD/state.jsonl" 2>/dev/null && classified=1
  local merged=0
  grep -q '^gh pr merge' "$CALL_LOG" && merged=1

  local ok=1
  [ "$classified" = "$expect_classified" ] || ok=0
  # Fail-closed: an unknown payload must NEVER merge.
  [ "$expect_classified" = "0" ] && [ "$merged" = "1" ] && ok=0
  [ "$expect_merged" != "any" ] && [ "$merged" != "$expect_merged" ] && ok=0

  if [ "$ok" = "1" ]; then
    PASS=$((PASS + 1)); printf 'PASS  %-44s -> classified=%s merged=%s\n' "$name" "$classified" "$merged"
  else
    FAIL=$((FAIL + 1)); printf 'FAIL  %-44s -> classified=%s (want %s) merged=%s\n' \
      "$name" "$classified" "$expect_classified" "$merged"
    echo "    watcher output:"; sed 's/^/      /' "$out"
    echo "    state.jsonl:";    sed 's/^/      /' "$RD/state.jsonl"
  fi
  rm -rf "$WORK"
}

# Empty payload (soft fetch failure) => SKIP_UNKNOWN, not recorded.
run_unknown_case "empty payload -> not recorded"   ""                                        0
# Genuine closed PR => SKIP_CLOSED, IS recorded (first transition) — the contrast.
run_unknown_case "closed PR -> recorded (contrast)" '{"state":"CLOSED","isDraft":false,"mergeable":"UNKNOWN","mergeStateStatus":"UNKNOWN","labels":[],"statusCheckRollup":[]}' 1

# Issue #456 end to end: an auto-merge PR on an unprotected branch (UNSTABLE)
# whose rollup holds one finished green job and one still running. The watcher
# classifies it (WAIT_CI is recorded) but `gh pr merge` never fires.
run_unknown_case "456: running check -> no merge" '{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"UNSTABLE","headRefOid":"67b108d17bed7fa93173c0ad2bf00514b3c8c523","labels":[{"name":"auto-merge"}],"statusCheckRollup":[{"__typename":"CheckRun","name":"pytest","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"kayttoliittyma","status":"IN_PROGRESS","conclusion":""}]}' 1 0

echo "----------------------------------------"
printf 'pr-watch-decision: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
