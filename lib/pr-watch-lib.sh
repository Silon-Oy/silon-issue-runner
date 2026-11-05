#!/usr/bin/env bash
# lib/pr-watch-lib.sh — PR classification + merge-decision logic.
#
# Split out from pr-watch.sh so the decision rules can be unit-tested with a
# mocked `gh pr view` JSON payload, with no GitHub access and no side effects.
#
# This file is sourced; it defines functions only and does no top-level work.

# pr_decide <pr-view-json> [enable_conflict_resolution] [merge_label] [enable_ci_repair]
#
# Reads a `gh pr view --json state,mergeable,mergeStateStatus,labels,statusCheckRollup,isDraft`
# payload on stdin (as the single argument) and prints exactly one decision
# token on stdout:
#
#   MERGE          — all gates pass: merge label present AND not a draft AND CI
#                    green AND mergeable == "MERGEABLE" / mergeStateStatus CLEAN.
#   SKIP_NO_LABEL  — the merge label is absent (nothing to do).
#   SKIP_DRAFT     — label present but the PR is a draft. GitHub refuses to merge
#                    a draft ("Pull Request is still a draft"), and nothing else
#                    in the payload says so: GitHub retired the DRAFT merge
#                    state, so a draft reports CLEAN + MERGEABLE like a ready PR.
#                    Only isDraft tells them apart (measured: one draft PR was
#                    merge-attempted 233 times in three days on CLEAN). Decided
#                    before every action — no rebase, no CI repair, no gate, no
#                    merge: a draft is a human's "not ready". Marking it ready
#                    flips isDraft, and the next tick decides it normally.
#   SKIP_CLOSED    — PR is not OPEN (merged/closed).
#   SKIP_UNKNOWN   — the payload is empty or incomplete (missing/blank .state, or
#                    absent .labels / .statusCheckRollup / .isDraft): the FETCH
#                    itself failed (rate limit, network, permissions) rather than
#                    the PR being closed (issue #131). Kept DISTINCT from
#                    SKIP_CLOSED so the caller logs every occurrence and never
#                    conflates "couldn't ask" with "PR is closed" — otherwise an
#                    open auto-merge PR silently stalls for a whole rate-limit
#                    episode (SKIP_CLOSED is the very decision #65 suppresses on
#                    repeat, so the stall leaves no log line at all). Fail-closed:
#                    never merges, closes, cleans up or labels; the caller skips
#                    this tick and always logs it.
#   WAIT_CI        — label present but checks are pending (or failing while CI
#                    repair is OFF — see FIX_CI). A no-op; retry next poll.
#   FIX_CI         — label present, CI is RED (a required/blocking check failed),
#                    and CI repair is ON. The caller runs an AI agent in the
#                    feature worktree to fix the failure, revalidates CI, and
#                    only then merges. Never returned for a merge that is already
#                    allowed (see UNSTABLE below).
#   WAIT_DIRTY     — label present, mergeStateStatus DIRTY/BEHIND, but conflict
#                    resolution is OFF (no rebase performed).
#   REBASE         — label present, mergeStateStatus BEHIND/DIRTY, and conflict
#                    resolution is ON (caller should attempt a rebase).
#   SKIP_BLOCKED   — mergeStateStatus BLOCKED with GREEN CI (e.g. a required
#                    review is missing); not actionable by the watcher.
#
# ORDERING — two deliberate points the edge cases in issue #25 pin down:
#   1. DIRTY/BEHIND is decided BEFORE the CI state. A PR that is both out of date
#      and red must be rebased FIRST (the rebase re-runs CI, so the current red
#      may be moot). This precedes FIX_CI so the rebase and CI-repair paths are
#      mutually exclusive per invocation and never nest: a PR still red after a
#      rebase is re-derived as CLEAN+red on the next poll and can then FIX_CI.
#   2. UNSTABLE never enters FIX_CI, AND its non-required rollup does not gate
#      the merge. mergeStateStatus == UNSTABLE is GitHub's own verdict that the
#      REQUIRED checks are green and the PR is mergeable; a red/pending rollup
#      entry there is a NON-required check. Repairing it would be wrong (no
#      FIX_CI), and blocking the merge on it would be wrong too: in a repo with
#      NO required checks (branch protection off), ANY red check yields UNSTABLE,
#      so gating UNSTABLE on ci==GREEN left such a repo un-mergeable forever —
#      WAIT_CI every tick (issue #276, symptom C; README §7.5 already promises
#      UNSTABLE "ei estä mergeä"). So UNSTABLE falls through to the merge switch
#      and MERGEs on mergeable, regardless of the non-required rollup. A red
#      REQUIRED check yields BLOCKED (not UNSTABLE), which never merges here — so
#      this never merges on a red required check.
#
# INVARIANT (enforced here, asserted by the unit test): the function NEVER
# returns MERGE unless label AND not-a-draft AND mergeable AND the REQUIRED
# checks are green are all true together. "Required checks green" means
# ci==GREEN for a normal state, or mergeStateStatus==UNSTABLE (GitHub's verdict
# that the required checks passed while a non-required check is red/pending).
# The FIX_CI path does not weaken
# this — FIX_CI is a request to repair, not a merge; the merge only happens after
# a fresh CI-green revalidation.
#
# Arguments:
#   $1  the gh-pr-view JSON document (string)
#   $2  enable_conflict_resolution: "1" to allow REBASE, anything else = off
#   $3  merge label name (default "auto-merge")
#   $4  enable_ci_repair: "1" to allow FIX_CI on RED, anything else = off
#       (off => a red CI keeps producing WAIT_CI, bit-for-bit as before).
pr_decide() {
  local json="$1"
  local enable_res="${2:-0}"
  local merge_label="${3:-auto-merge}"
  local enable_ci_repair="${4:-0}"

  local state mergeable merge_state has_label is_draft ci

  # Fail-closed on an empty or half payload (issue #131). A successful
  # `gh pr view --json state,mergeable,mergeStateStatus,labels,statusCheckRollup,isDraft`
  # returns ALL requested keys (empty arrays/strings when there is nothing to
  # report); a blank .state or an absent .labels / .statusCheckRollup / .isDraft
  # means the fetch failed, was truncated, or the caller did not ask for the key.
  # We must not derive ANY decision from such a payload: a missing .state would
  # read as "closed", an absent .labels as "no merge label", an absent rollup as
  # "green CI", an absent isDraft as "ready" — four false certainties. Any of
  # them => SKIP_UNKNOWN, which the caller treats as "skip this tick, but always
  # log it" and never records as history. Checks .state's VALUE (non-empty
  # string) but the others' KEY PRESENCE: an OPEN PR legitimately has labels:[] /
  # statusCheckRollup:[] (present but empty), which is a complete payload.
  # ONE jq for the whole payload, not one per field. Five reads of the same
  # document cost five process spawns, and this function runs once per open PR
  # per tick in pr-watch.sh and once per open PR per render in status.sh — on
  # Git Bash, where a spawn is ~25 ms instead of ~1 ms, that is the difference
  # the suite feels. Every field here is a pure read, so reading them eagerly
  # cannot change a decision; the ORDER of the gates below is what carries the
  # semantics, and that is unchanged.
  local complete fields
  fields=$(jq -r --arg L "$merge_label" '
    def bad: ["0", "", "", "", "0", "1"];
    if type != "object" then bad
    elif ((.state | type) != "string") or ((.state | length) == 0) then bad
    elif (has("mergeable") | not) or (has("mergeStateStatus") | not) then bad
    elif (has("labels") | not) or (has("statusCheckRollup") | not) then bad
    elif (has("isDraft") | not) then bad
    else ["1", (.state // ""), (.mergeable // ""), (.mergeStateStatus // ""),
          ([.labels[]?.name] | index($L) | if . == null then "0" else "1" end),
          (if .isDraft == false then "0" else "1" end)]
    end | @tsv' <<<"$json" 2>/dev/null) || fields=""
  IFS=$'\t' read -r complete state mergeable merge_state has_label is_draft <<<"$fields"
  if [ "${complete:-0}" != "1" ]; then
    echo "SKIP_UNKNOWN"
    return 0
  fi

  # PR must be open to be actionable. (A blank state was already caught above as
  # SKIP_UNKNOWN, so a non-OPEN state here is a genuine merged/closed PR.)
  if [ "$state" != "OPEN" ]; then
    echo "SKIP_CLOSED"
    return 0
  fi

  if [ "$has_label" != "1" ]; then
    echo "SKIP_NO_LABEL"
    return 0
  fi

  # A draft is decided before anything the watcher could DO to the PR (rebase,
  # CI repair, merge). `is_draft` is "0" only for an explicit `isDraft: false`;
  # any other value (true, null, a string) reads as a draft — fail-closed.
  if [ "$is_draft" != "0" ]; then
    echo "SKIP_DRAFT"
    return 0
  fi

  # Out-of-date branch: rebase FIRST (ordering point 1 above), before the CI
  # state is even consulted, so REBASE and FIX_CI never contend for the same
  # invocation.
  case "$merge_state" in
    BEHIND|DIRTY)
      if [ "$enable_res" = "1" ]; then
        echo "REBASE"
      else
        echo "WAIT_DIRTY"
      fi
      return 0
      ;;
  esac

  # CI rollup: green only if there are no FAILURE/ERROR/CANCELLED/TIMED_OUT
  # conclusions AND no still-pending checks. An empty rollup (no checks
  # configured) is treated as green — there is nothing to wait for.
  ci=$(pr_ci_state "$json")

  # RED + repair ON => FIX_CI, but only when the red check actually blocks the
  # merge. UNSTABLE is excluded (ordering point 2): its red is non-required, so
  # there is nothing to repair and it must not be blocked in FIX_CI.
  if [ "$ci" = "RED" ] && [ "$merge_state" != "UNSTABLE" ]; then
    if [ "$enable_ci_repair" = "1" ]; then
      echo "FIX_CI"
    else
      echo "WAIT_CI"
    fi
    return 0
  fi

  # PENDING => wait; nothing to do yet. UNSTABLE is EXEMPT (issue #276, symptom
  # C, ordering point 2): its red/pending rollup is non-required by definition,
  # GitHub already deems the PR mergeable, so it must fall through to the merge
  # switch instead of waiting on a check that never gates the merge.
  if [ "$ci" != "GREEN" ] && [ "$merge_state" != "UNSTABLE" ]; then
    echo "WAIT_CI"
    return 0
  fi

  case "$merge_state" in
    CLEAN|HAS_HOOKS|UNSTABLE)
      # UNSTABLE = mergeable but some non-required check is red/pending; GitHub's
      # own verdict is that the REQUIRED checks passed, so it is still mergeable
      # (the CI gate above is skipped for UNSTABLE precisely so a non-required red
      # cannot block the merge — issue #276, symptom C).
      if [ "$mergeable" = "MERGEABLE" ]; then
        echo "MERGE"
      else
        echo "WAIT_CI"
      fi
      ;;
    BLOCKED)
      echo "SKIP_BLOCKED"
      ;;
    *)
      # UNKNOWN or anything GitHub has not finished computing — wait.
      echo "WAIT_CI"
      ;;
  esac
}

# pr_has_label <pr-view-json> <label> — rc 0 if the label is present on the PR,
# 1 otherwise. Pure + side-effect-free; reads the same `labels[].name` shape
# pr_decide gates the merge label on. Used by the watcher to treat `needs-human`
# as the CI-repair hold flag (issue #45): while it is present the watcher stays
# hands-off; removing it re-arms the run.
pr_has_label() {
  local json="$1" label="$2"
  local present
  present=$(jq -r --arg L "$label" \
    '[.labels[]?.name] | index($L) | if . == null then "0" else "1" end' <<<"$json")
  [ "$present" = "1" ]
}

# pr_failed_checks <pr-view-json> — prints one "name: conclusion" line per
# failed check in the statusCheckRollup, newline-separated (empty if none).
# Pure + side-effect-free (mirrors pr_ci_state); used to name the red checks in
# the CI-repair prompt and human-handover comment. Both rollup shapes are
# handled: CheckRun (conclusion) and legacy StatusContext (state).
pr_failed_checks() {
  local json="$1"
  jq -r '
    (.statusCheckRollup // [])
    | map(
        if has("conclusion") then
          select((.status // "") == "COMPLETED"
                 and ((.conclusion // "") as $c
                      | ($c != "SUCCESS" and $c != "NEUTRAL" and $c != "SKIPPED")))
          | "\(.name // .context // "check"): \(.conclusion)"
        else
          select((.state // "") as $s | ($s != "SUCCESS" and $s != "PENDING"))
          | "\(.context // .name // "status"): \(.state)"
        end
      )
    | .[]
  ' <<<"$json" 2>/dev/null || printf ''
}

# should_close_linked_issue <issue_state>
#
# Decides whether the PR-watcher must EXPLICITLY close the PR's linked issue
# after a successful merge. The watcher closes ALWAYS, best-effort, regardless
# of base branch: GitHub's native `Closes #N` closing keyword only fires when a
# PR merges into the DEFAULT branch AND the body carries the keyword — and an
# agent-authored PR (or a non-default base) can drop either condition, leaving
# the merged work open as an issue. The one thing to avoid is closing an issue
# that is already closed (GitHub usually closes it natively seconds earlier),
# which would post a redundant comment. So the sole gate is the issue's state.
#
# Pure + side-effect-free (mirrors pr_decide / detect_answer / parse_marker);
# the caller fetches the state (a network op) and passes it in:
#   rc 0  — close explicitly: issue is OPEN.
#   rc 1  — do NOT close: issue is not OPEN (already CLOSED — GitHub handled it),
#           or the state is empty (FAIL-SAFE — a failed/unknown state fetch must
#           never trigger a close).
should_close_linked_issue() {
  local issue_state="${1:-}"
  [ "$issue_state" = "OPEN" ]
}

# pr_ci_state <pr-view-json> — prints GREEN / RED / PENDING.
#
# statusCheckRollup entries come in two shapes:
#   CheckRun:    {status, conclusion}             (GitHub Actions / checks API)
#   StatusContext: {state}                        (legacy commit statuses)
# We normalise both. An empty rollup => GREEN (nothing to gate on).
pr_ci_state() {
  local json="$1"
  jq -r '
    (.statusCheckRollup // []) as $r
    | if ($r | length) == 0 then "GREEN"
      else
        ([ $r[]
            | if has("conclusion") then
                # CheckRun: pending while status != COMPLETED.
                if (.status // "") != "COMPLETED" then "PENDING"
                elif (.conclusion // "") as $c
                     | ($c == "SUCCESS" or $c == "NEUTRAL" or $c == "SKIPPED")
                then "OK" else "BAD" end
              else
                # StatusContext: state in SUCCESS/PENDING/FAILURE/ERROR.
                (.state // "") as $s
                | if $s == "SUCCESS" then "OK"
                  elif $s == "PENDING" then "PENDING"
                  else "BAD" end
              end
         ]) as $states
        | if ($states | index("BAD")) != null then "RED"
          elif ($states | index("PENDING")) != null then "PENDING"
          else "GREEN" end
      end
  ' <<<"$json"
}

# pr_ci_wait_state <pr-view-json> <expected-sha> <elapsed-secs> <grace-secs>
#   — prints GREEN / RED / PENDING for the POST-PUSH CI wait (issue #354).
#
# pr_ci_state answers "is this rollup green?" for a steady-state PR, where an
# empty rollup means "no CI configured" (issue #276). Right after a push that
# reading is wrong: GitHub registers the new head's check runs seconds AFTER the
# push (measured 6–10 s), so the rollup is briefly empty — or still describes
# the PREVIOUS head — and a fresh agent commit would merge un-checked. This
# function adds the two push-relative facts the wait knows and pr_decide does
# not:
#   - headRefOid must equal the pushed SHA; anything else (empty, old head) is
#     PENDING, so an old head's green list never vouches for the new head.
#   - an empty rollup is PENDING until it has stayed empty for <grace-secs>,
#     then GREEN — a checkless repo still merges, just not instantly. Unless
#     <had-checks> is 1: the PR had checks before the push, so the repo has CI
#     and an empty rollup only means GitHub has not registered them yet. It
#     stays PENDING for good, and a wait that runs out hands to a human.
# A non-empty rollup on the right SHA delegates to pr_ci_state, so "green" keeps
# a single definition (CLAUDE.md §7). The timing lives HERE, not in pr_decide:
# the merge classifier stays a pure function of the PR snapshot.
pr_ci_wait_state() {
  local json="$1" expected_sha="$2" elapsed="${3:-0}" grace="${4:-0}" had_checks="${5:-0}"
  local head count
  head=$(jq -r '.headRefOid // ""' <<<"$json" 2>/dev/null) || head=""
  if [ -z "$expected_sha" ] || [ "$head" != "$expected_sha" ]; then
    echo "PENDING"; return 0
  fi
  count=$(jq -r '(.statusCheckRollup // []) | length' <<<"$json" 2>/dev/null) || count=""
  case "$count" in
    ''|*[!0-9]*) echo "PENDING"; return 0 ;;
  esac
  if [ "$count" -eq 0 ]; then
    if [ "$had_checks" != "1" ] && [ "$elapsed" -ge "$grace" ]; then echo "GREEN"; else echo "PENDING"; fi
    return 0
  fi
  pr_ci_state "$json"
}

# PR_LAST_DECISION_TAIL — how many lines of state.jsonl's TAIL pr_last_decision
# reads. state.jsonl grows without bound and is dominated by PR-watch noise (up
# to multiple MB, issue #59), so the whole file must never be read; the last
# pr_classified sits at most a handful of events from the end in normal
# operation, so a small tail window always contains it. Matches status.sh's own
# tail-window convention.
PR_LAST_DECISION_TAIL="${PR_LAST_DECISION_TAIL:-40}"

# pr_last_decision <state-jsonl-path> — prints the `decision` of the most recent
# pr_classified event in the given state.jsonl, or nothing when the file is
# missing/empty or holds no such event.
#
# Reads only the tail of the file (never the whole thing — see above). Used by
# the watcher to suppress the pr_watch_started / pr_classified / pr_watch_skipped
# trio when a PR stays closed: the first SKIP_CLOSED is a meaningful transition
# and is logged, but every repeat after it would otherwise re-write the trio on
# every tick forever (the root cause of the 345 MB state.jsonl measured in #65).
# Pure read, no writes; testable by pointing at a temp file.
pr_last_decision() {
  local jsonl="$1"
  [ -f "$jsonl" ] || return 0
  tail -n "$PR_LAST_DECISION_TAIL" "$jsonl" 2>/dev/null \
    | jq -rn '[inputs | select(.event == "pr_classified") | .data.decision] | last // empty' \
        2>/dev/null || true
}

# pr_skip_is_repeat <state-jsonl> <reason> <head-sha> — rc 0 when the LAST line
# of state.jsonl is a pr_watch_skipped event with this reason on this head, i.e.
# this tick would only write down again what the previous tick already wrote.
#
# The watcher calls it for skips that hold a PR still on the same head (a draft,
# a needs-human hold): the first one is a real transition and is logged and
# recorded, every identical repeat is silent (CLAUDE.md §5.7). A new head, any
# event in between (a classification change, a merge, a gate record) or the
# hold ending makes the next skip a transition again. Fail-safe towards
# recording: an empty head, a missing file or an unreadable last line is never a
# repeat. Reads one line (CLAUDE.md §5.3), writes nothing.
pr_skip_is_repeat() {
  local jsonl="$1" reason="$2" head="$3" last
  [ -n "$head" ] && [ -f "$jsonl" ] || return 1
  last=$(tail -n 1 "$jsonl" 2>/dev/null \
    | jq -r 'select(.event == "pr_watch_skipped") | "\(.data.reason // "")|\(.data.head // "")"' \
        2>/dev/null) || return 1
  [ "$last" = "$reason|$head" ]
}

# PR_MERGE_FAIL_TAIL_LINES — the tail window pr_merge_failures reads. A failing
# tick writes a handful of events, so the window holds many more failures than
# any sensible cap; a lost event fails SAFE (one more attempt, never a hold).
PR_MERGE_FAIL_TAIL_LINES="${PR_MERGE_FAIL_TAIL_LINES:-1000}"

# pr_merge_failures <state-jsonl> <head-sha> — how many refused merge attempts
# (pr_watch_skipped reason=merge_failed) are recorded on this head since the
# last merge hold (pr_merge_held), which a human releases by removing
# needs-human. Prints 0 for an empty head: without a head there is no "same
# attempt", so the caller keeps its plain retry. Lines are parsed one by one
# (fromjson?) so one torn line does not zero the count.
pr_merge_failures() {
  local jsonl="$1" head="$2" n
  if [ -z "$head" ] || [ ! -f "$jsonl" ]; then printf '0'; return 0; fi
  n=$(tail -n "$PR_MERGE_FAIL_TAIL_LINES" "$jsonl" 2>/dev/null \
    | jq -Rrn --arg h "$head" '
        reduce (inputs | fromjson?) as $e (0;
          if $e.event == "pr_merge_held" then 0
          elif $e.event == "pr_watch_skipped" and ($e.data.reason // "") == "merge_failed"
               and ($e.data.head // "") == $h then . + 1
          else . end)' 2>/dev/null) || n=0
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  printf '%s' "$n"
}
