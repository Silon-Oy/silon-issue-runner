#!/usr/bin/env bash
# lib/pr-watch-lib.sh — PR classification + merge-decision logic.
#
# Split out from pr-watch.sh so the decision rules can be unit-tested with a
# mocked `gh pr view` JSON payload, with no GitHub access and no side effects.
#
# This file is sourced; it defines functions only and does no top-level work.

# The review guide's name and "this PR changes it" (issue #473). The module sources
# nothing, so this cannot change the caller's shell options.
if ! declare -F review_guide_touches >/dev/null 2>&1; then
  # shellcheck source=lib/review-guide.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/review-guide.sh"
fi

# pr_decide <pr-view-json> [enable_conflict_resolution] [merge_label] [enable_ci_repair]
#
# Reads a `gh pr view --json state,mergeable,mergeStateStatus,labels,statusCheckRollup,isDraft`
# payload on stdin (as the single argument) and prints exactly one decision
# token on stdout:
#
#   MERGE          — all gates pass: merge label present AND not a draft AND CI
#                    green AND mergeable == "MERGEABLE" / mergeStateStatus CLEAN.
#                    CLEAN does NOT mean the branch contains its base's current
#                    tip: without a branch-protection "up to date" rule GitHub
#                    reports a behind, conflict-free PR as CLEAN. That check
#                    needs the network, so it lives in the caller
#                    (pr-watch.sh pr_base_sync + pr_base_sync_verdict, #560).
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
#   SKIP_REVIEW_GUIDE — label present, not a draft, but the PR changes the
#                    target repo's review guide (review_guide_touches: a
#                    `.files[].path` is REVIEW.md, or the list is at gh's cap
#                    and the caller did not confirm it complete with
#                    review_guide_complete_files — issue #558).
#                    The guide steers every later review, so a human merges it
#                    (issue #473) — whatever label reached the PR. Decided before
#                    every action, like a draft. Only a payload that carries
#                    `files` can be held: pr-watch.sh asks for it, status.sh's
#                    list does not.
#   WAIT_CI        — label present but checks are pending (or failing while CI
#                    repair is OFF — see FIX_CI). A no-op; retry next poll.
#   FIX_CI         — label present, CI is RED (a required/blocking check failed),
#                    and CI repair is ON. The caller runs an AI agent in the
#                    feature worktree to fix the failure, revalidates CI, and
#                    only then merges.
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
#   2. UNSTABLE gets NO exemption from the CI gate (issue #456). GitHub reports
#      UNSTABLE for "mergeable, but the commit status is not passing" — and on a
#      base branch WITHOUT required checks (branch protection off) a still-QUEUED
#      or IN_PROGRESS check is "not passing" too. The earlier exemption (issue
#      #276, symptom C) read UNSTABLE as "required checks green, only a
#      non-required check red" and fell through to MERGE; in an unprotected repo
#      that merged a PR whose CI had not finished (Silon-Oy/tyoalusta#131 merged
#      while a job was still in_progress). So UNSTABLE is gated on pr_ci_state
#      exactly like CLEAN: RED => FIX_CI (repair ON) / WAIT_CI, PENDING =>
#      WAIT_CI. A red non-required check therefore no longer merges silently; it
#      goes through CI repair and, if that gives up, to a human (issue #45).
#
# INVARIANT (enforced here, asserted by the unit test): the function NEVER
# returns MERGE unless label AND not-a-draft AND not-the-review-guide AND
# mergeable AND pr_ci_state == GREEN are all true together — every check on the head has COMPLETED with a
# passing conclusion. No mergeStateStatus bypasses the CI gate: pr_ci_state is
# the single definition of "green" (pr_ci_wait_state delegates to it too).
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

  # A PR that changes the review guide is a human's merge (issue #473). After the
  # draft gate, before anything the watcher could do to the PR.
  if review_guide_touches "$json"; then
    echo "SKIP_REVIEW_GUIDE"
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

  # RED + repair ON => FIX_CI. Applies to every mergeStateStatus, UNSTABLE
  # included (ordering point 2, issue #456).
  if [ "$ci" = "RED" ]; then
    if [ "$enable_ci_repair" = "1" ]; then
      echo "FIX_CI"
    else
      echo "WAIT_CI"
    fi
    return 0
  fi

  # PENDING => wait; a queued or running check keeps the PR waiting whatever
  # GitHub's mergeStateStatus says (issue #456).
  if [ "$ci" != "GREEN" ]; then
    echo "WAIT_CI"
    return 0
  fi

  case "$merge_state" in
    CLEAN|HAS_HOOKS|UNSTABLE)
      # UNSTABLE reaches here only with ci == GREEN (the gate above), i.e. a
      # status GitHub has not recomputed yet; the rollup is the authority.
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

# pr_base_sync_verdict <behind_by> — prints UP_TO_DATE / UPDATE / UNKNOWN.
#
# The one definition of "the PR's head contains its base branch's current tip"
# (issue #560). <behind_by> is GitHub's compare (base...head) count of base
# commits the head lacks. A MERGE from pr_decide does not answer this: GitHub
# reports a behind-but-conflict-free PR as CLEAN unless branch protection
# requires up-to-date branches, so its green CI may have run against an older
# base. The caller (pr-watch.sh pr_base_sync) does the network read; this stays
# pure.
#   0                  => UP_TO_DATE (merge may proceed)
#   positive integer   => UPDATE (bring the branch up to date, wait for new CI)
#   anything else      => UNKNOWN (unreadable — fail-closed, do not merge)
pr_base_sync_verdict() {
  case "${1:-}" in
    ''|*[!0-9]*) echo "UNKNOWN" ;;
    *)
      if [ "$((10#$1))" -eq 0 ]; then
        echo "UP_TO_DATE"
      else
        echo "UPDATE"
      fi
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

# linked_issue_close_reason <closing-issue-numbers|-> <issue-N>
#
# The reason sentence for the PR watcher's fallback close comment (issue #503):
# WHY GitHub's closing keyword did not close the issue, read from the PR's
# closingIssuesReferences instead of guessed.
#   <closing-issue-numbers>  whitespace/comma-separated issue numbers the PR links
#                            as closing ("" = it links none); "-" = the read failed
# Prints one Finnish sentence:
#   - issue not among them  -> the PR did not link to the issue
#   - issue among them      -> linked, but GitHub did not close it (e.g. non-default base)
#   - "-" (unreadable)      -> neutral, names no cause
# Pure + side-effect-free.
linked_issue_close_reason() {
  local nums="${1-}" issue="${2:-}" n
  if [ "$nums" = "-" ]; then
    printf '%s\n' "GitHubin sulkeva avainsana ei sulkenut issueta (syytä ei voitu lukea PR:n linkityksistä)."
    return 0
  fi
  for n in ${nums//,/ }; do
    if [ "$n" = "$issue" ]; then
      printf '%s\n' "PR linkittyi issueen, mutta GitHub ei sulkenut sitä (esim. base ei ollut oletushaara)."
      return 0
    fi
  done
  printf '%s\n' "PR ei linkittynyt issueen (sulkeva avainsana puuttui PR-kuvauksesta tai ei tunnistunut)."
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
#   - <prior-head> (optional 6th argument) is the PR's head BEFORE the push. A
#     non-empty head that is neither the pushed SHA nor <prior-head> means
#     someone else pushed on top meanwhile: HEAD_CHANGED, so the caller stops
#     waiting for a head that will never report (issue #525). <prior-head>
#     itself is still PENDING — GitHub shows the old head for a few seconds
#     after the push (#354). Without <prior-head> every other head is PENDING,
#     as before. A false HEAD_CHANGED only costs one tick, never a hold or a
#     merge.
# A non-empty rollup on the right SHA delegates to pr_ci_state, so "green" keeps
# a single definition (CLAUDE.md §7). The timing lives HERE, not in pr_decide:
# the merge classifier stays a pure function of the PR snapshot.
pr_ci_wait_state() {
  local json="$1" expected_sha="$2" elapsed="${3:-0}" grace="${4:-0}" had_checks="${5:-0}" prior_head="${6:-}"
  local head count
  head=$(jq -r '.headRefOid // ""' <<<"$json" 2>/dev/null) || head=""
  if [ -n "$expected_sha" ] && [ -n "$prior_head" ] && [ -n "$head" ] \
     && [ "$head" != "$expected_sha" ] && [ "$head" != "$prior_head" ]; then
    echo "HEAD_CHANGED"; return 0
  fi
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

# pr_watch_handover <status> <blocked-reason> — rc 0 for a run the watcher
# handed to a human with the needs-human hold: a CI-repair handover
# (blocked/ci_repair_failed*), a merge-gate hold (blocked/*_gate_failed*), a
# repeated merge refusal (blocked/merge_failed*), CI that never reported on the
# watcher's pushed head (blocked/ci_not_reported*), a worktree that could not be
# synced to the PR's remote head before a rebase or a CI repair
# (blocked/worktree_diverged*, issue #524) or a conflict handover
# (pr_conflicted/ci_red_after_resolution* | rebase_conflict*). The ONE list:
# the watcher's scan re-emits exactly these finalised runs, its hold gate holds
# them while needs-human is on an open PR, and the poller's critical-deploy
# teardown hold (critical_deploy_pending) waits only for runs the watcher will
# revisit. Pure, no reads.
pr_watch_handover() {
  case "${1-}" in
    blocked)
      case "${2-}" in ci_repair_failed*|*_gate_failed*|merge_failed*|ci_not_reported*|worktree_diverged*) return 0 ;; esac ;;
    pr_conflicted)
      case "${2-}" in ci_red_after_resolution*|rebase_conflict*) return 0 ;; esac ;;
  esac
  return 1
}

# pr_watch_revisits <status> <blocked-reason> — rc 0 when the watcher's scan
# reads this finalised run's PR again on a later tick: a completed run or a
# handover (pr_watch_handover). Any other finalised run (stalled, bootstrap
# failure, …) is never re-read, so nothing waits for its classification.
pr_watch_revisits() {
  [ "${1-}" = completed ] && return 0
  pr_watch_handover "${1-}" "${2-}"
}

# PR_SUPERVISE_FIXABLE_REASONS — THE allowlist of hold reasons (_pr_hold's
# closed set) a supervised epic's supervisor may fix in the PR's branch
# (issue #541, action korjaa_pidatetty_pr): findings a fix agent can address
# in code. Everything else — the security gate, the data-migration hold (which
# is not a _pr_hold at all), a refused merge, a diverged worktree, a rebase
# conflict, CI that never reported, and a needs-human label a human added
# without a hold marker — stays with a human. Read only through
# pr_supervise_fixable_reason (single-rule); lib/epic-supervise.sh and
# pr-watch.sh --supervise-fix both ask it.
PR_SUPERVISE_FIXABLE_REASONS="review_gate_failed semantic_gate_failed ci_repair_failed ci_red_after_resolution"

# pr_supervise_fixable_reason <hold-reason> — rc 0 when the reason is on the
# allowlist; rc 1 for anything else, the empty string included (fail-closed).
pr_supervise_fixable_reason() {
  local r="${1-}" a
  [ -n "$r" ] || return 1
  for a in $PR_SUPERVISE_FIXABLE_REASONS; do
    [ "$r" = "$a" ] && return 0
  done
  return 1
}

# pr_supervise_reason_from_blocked <blocked-reason> — the hold reason inside a
# run's finalised blocked_reason: `review_gate_failed_pr_12` →
# `review_gate_failed`. A reason without the `_pr_<n>` suffix is printed as is.
pr_supervise_reason_from_blocked() {
  printf '%s' "${1-}" | sed -E 's/_pr_[0-9]+$//'
}

# pr_supervise_fix_marker <run-dir> <head> — the per-head marker the supervised
# fix writes BEFORE its agent call (idempotent-retry): a head that has one was
# already tried, also by a fix that crashed or was killed half-way.
pr_supervise_fix_marker() {
  printf '%s/supervise-fix.%s' "$1" "$2"
}

# pr_supervise_pending_hold <run-dir> <pr-number> [<tail-lines>] — the newest
# pr_held event of <pr> in the tail of the run's state.jsonl (CLAUDE.md §5.3),
# printed as "<reason> <head>", rc 0, when its reason is fixable, its head is a
# real sha and that head carries no supervised-fix marker. rc 1 otherwise. A
# LOCAL read only: whether the hold is still in force on GitHub is decided by
# pr-watch.sh --supervise-fix, which reads the PR itself.
pr_supervise_pending_hold() {
  local rd="$1" pr="$2" n="${3:-1000}" line reason head
  [ -f "$rd/state.jsonl" ] || return 1
  case "$n" in ''|*[!0-9]*|0) n=1000 ;; esac
  line=$(tail -n "$n" "$rd/state.jsonl" 2>/dev/null \
    | jq -r --arg p "$pr" 'select(.event == "pr_held" and ((.data.pr // "") | tostring) == $p)
                           | "\(.data.reason // "") \(.data.head // "")"' 2>/dev/null \
    | tail -n 1) || return 1
  read -r reason head <<<"$line"
  pr_supervise_fixable_reason "$reason" || return 1
  case "$head" in ''|*[!0-9a-f]*) return 1 ;; esac
  [ -e "$(pr_supervise_fix_marker "$rd" "$head")" ] && return 1
  printf '%s %s' "$reason" "$head"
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

# PR_CI_NO_REPORT_TAIL_LINES — the tail window pr_ci_no_report_rounds reads
# (CLAUDE.md §5.3). A lost event fails SAFE: one more round before the hold.
PR_CI_NO_REPORT_TAIL_LINES="${PR_CI_NO_REPORT_TAIL_LINES:-1000}"

# pr_ci_no_report_rounds <state-jsonl> <head-sha> — how many rounds the CI of
# this head has gone without a verdict after the watcher pushed it: the
# pr_ci_wait_timeout events on this head since its last ci_not_reported hold
# (pr_held reason=ci_not_reported on the same head), which a human releases by
# removing needs-human. The first such event is the watcher's own post-push wait
# running out; later ones are WAIT_CI ticks that still saw it pending. Prints 0
# for an empty head or a missing file. Lines are parsed one by one (fromjson?)
# so one torn line does not zero the count. Modelled on pr_merge_failures.
pr_ci_no_report_rounds() {
  local jsonl="$1" head="$2" n
  if [ -z "$head" ] || [ ! -f "$jsonl" ]; then printf '0'; return 0; fi
  n=$(tail -n "$PR_CI_NO_REPORT_TAIL_LINES" "$jsonl" 2>/dev/null \
    | jq -Rrn --arg h "$head" '
        reduce (inputs | fromjson?) as $e (0;
          if ($e.data.head // "") != $h then .
          elif $e.event == "pr_held" and ($e.data.reason // "") == "ci_not_reported" then 0
          elif $e.event == "pr_ci_wait_timeout" then . + 1
          else . end)' 2>/dev/null) || n=0
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  printf '%s' "$n"
}

# ----- Read-only review guard ------------------------------------------------
# A merge gate's reviewer only reads, but it may run the target repo's tests,
# and a test tool can leave a new untracked file behind (e.g. `uv` writing
# uv.lock). That is not a change to the code under review, so it must not void
# the review (issue #453). Anything else still does, fail-closed: a moved head,
# any change to a tracked file (worktree or index), or a new path that cannot be
# removed as a plain file. One rule for every gate (`single-rule`): the snapshot
# is taken before the call, the check after it.

# _pr_wt_untracked <worktree> <out-file> — the worktree's untracked, not ignored
# paths, one per line, byte-sorted. rc 1 if git fails or a path holds a newline
# (it could not be listed unambiguously, so the caller refuses).
_pr_wt_untracked() {
  local wt="$1" out="$2" raw p rc=0
  raw=$(mktemp "${TMPDIR:-/tmp}/pr-wt-untracked.XXXXXX") || return 1
  if ! git -C "$wt" ls-files -z --others --exclude-standard > "$raw" 2>/dev/null; then
    rm -f "$raw"
    return 1
  fi
  : > "$out" || { rm -f "$raw"; return 1; }
  while IFS= read -r -d '' p; do
    case "$p" in *$'\n'*) rc=1; break ;; esac
    printf '%s\n' "$p" >> "$out"
  done < "$raw"
  rm -f "$raw"
  [ "$rc" -eq 0 ] || return 1
  LC_ALL=C sort -o "$out" "$out"
}

# _pr_wt_tracked_status <wt> — the tracked changes (index and worktree, no
# untracked paths) as `git status --porcelain=v1` lines, for naming paths in a
# PR comment. rc 1 if git cannot read the worktree.
_pr_wt_tracked_status() {
  git -C "$1" -c core.quotepath=false status --porcelain=v1 --untracked-files=no 2>/dev/null
}

# _pr_wt_tracked_fp <wt> — one line: a hash of the tracked state of <wt>, i.e.
# the status codes of every changed tracked path plus the full content of the
# worktree and index changes against HEAD. Equal output means the tracked files
# are exactly as they were, including a path that was already modified before
# and only had its content changed again (the status line alone would not show
# that). The single rule the snapshot and both checks compare with (#468), so
# a change that predates the review is never blamed on it. rc 1 if any part
# cannot be read.
_pr_wt_tracked_fp() {
  local wt="$1" raw fp
  raw=$(mktemp "${TMPDIR:-/tmp}/pr-wt-fp.XXXXXX") || return 1
  if ! {
    git -C "$wt" status --porcelain=v1 -z --untracked-files=no \
      && printf '\0--worktree--\0' \
      && git -C "$wt" diff --binary --no-ext-diff --no-textconv --no-color HEAD \
      && printf '\0--index--\0' \
      && git -C "$wt" diff --cached --binary --no-ext-diff --no-textconv --no-color
  } > "$raw" 2>/dev/null; then
    rm -f "$raw"
    return 1
  fi
  fp=$(git -C "$wt" hash-object --no-filters "$raw" 2>/dev/null) || { rm -f "$raw"; return 1; }
  rm -f "$raw"
  [ -n "$fp" ] || return 1
  printf '%s\n' "$fp"
}

# pr_worktree_snapshot <worktree> <snap-file> — record, before a read-only call,
# the head (line 1), the tracked-state fingerprint (line 2, _pr_wt_tracked_fp)
# and the untracked paths (the rest). The tracked status lines go to
# <snap-file>.tracked so a later rejection can name only the paths the call
# changed. A tracked change that already exists is recorded, not refused: the
# check compares against it (#468). rc 1 if anything cannot be read; the caller
# must then not trust any later check against this snapshot.
pr_worktree_snapshot() {
  local wt="$1" snap="$2" head fp status list
  head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || return 1
  [ -n "$head" ] || return 1
  fp=$(_pr_wt_tracked_fp "$wt") || return 1
  status=$(_pr_wt_tracked_status "$wt") || return 1
  printf '%s\n' "$status" | grep . | LC_ALL=C sort > "$snap.tracked"
  [ -f "$snap.tracked" ] || return 1
  list=$(mktemp "${TMPDIR:-/tmp}/pr-wt-snap.XXXXXX") || return 1
  if ! _pr_wt_untracked "$wt" "$list"; then rm -f "$list"; return 1; fi
  { printf '%s\n%s\n' "$head" "$fp"; cat "$list"; } > "$snap" || { rm -f "$list"; return 1; }
  rm -f "$list"
}

# pr_worktree_readonly_check <worktree> <snap-file> <expected-head>
# rc 0: the call left the code under review as it was — the tracked state
# compares equal to the snapshot's fingerprint, so a tracked change that was
# already there before the call (e.g. a lockfile the env bootstrap rewrote,
# #468) passes, and only a change made during the call is rejected. Untracked paths that did
# not exist at snapshot time are removed (exactly those, nothing else) and listed
# in PR_WT_CLEANED, one per line. rc 1: the call changed the worktree; PR_WT_WHY
# says how, in Finnish, for the PR comment. Paths that existed before are never
# touched, and the result is re-checked after the removal, so an interrupted or
# partial removal can only end in rc 1.
pr_worktree_readonly_check() {
  local wt="$1" snap="$2" expected="$3"
  PR_WT_CLEANED=""
  PR_WT_WHY=""
  local head_after tracked fp_before fp_after
  head_after=$(git -C "$wt" rev-parse HEAD 2>/dev/null || true)
  if [ -z "$head_after" ] || [ "$head_after" != "$expected" ] \
     || [ "$(head -n 1 "$snap" 2>/dev/null)" != "$expected" ]; then
    PR_WT_WHY="katselmointiagentti siirsi headia (\`${head_after:-?}\`), vaikka sen piti vain lukea, joten katselmusta ei hyväksytty"
    return 1
  fi
  fp_before=$(sed -n 2p "$snap" 2>/dev/null)
  if [ -z "$fp_before" ] || ! fp_after=$(_pr_wt_tracked_fp "$wt") \
     || ! tracked=$(_pr_wt_tracked_status "$wt"); then
    PR_WT_WHY="worktreen tilaa ei voitu lukea katselmuksen jälkeen, joten katselmusta ei hyväksytty"
    return 1
  fi
  if [ "$fp_after" != "$fp_before" ]; then
    # Name the paths whose status line is new; when the call only changed the
    # content of an already-changed path, the status lines are the same and the
    # whole current list is named instead.
    local changed
    changed=$(printf '%s\n' "$tracked" | grep . | LC_ALL=C sort \
      | LC_ALL=C comm -23 - "$snap.tracked" 2>/dev/null)
    [ -n "$changed" ] || changed="$tracked"
    [ -n "$changed" ] || changed="?"
    PR_WT_WHY="katselmointiagentti muutti seurattuja tiedostoja, vaikka sen piti vain lukea ($(printf '%s\n' "$changed" | head -n 5 | sed 's/^ *//' | _pr_join_comma)), joten katselmusta ei hyväksytty"
    return 1
  fi

  local tmp before after new p
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/pr-wt-check.XXXXXX") || {
    PR_WT_WHY="worktreen tilaa ei voitu verrata katselmusta edeltäneeseen, joten katselmusta ei hyväksytty"
    return 1
  }
  before="$tmp/before"; after="$tmp/after"; new="$tmp/new"
  tail -n +3 "$snap" > "$before"
  if ! _pr_wt_untracked "$wt" "$after"; then
    rm -rf "$tmp"
    PR_WT_WHY="katselmuksen jälkeisiä seuraamattomia tiedostoja ei voitu listata yksiselitteisesti, joten katselmusta ei hyväksytty"
    return 1
  fi
  LC_ALL=C comm -13 "$before" "$after" > "$new"
  # Refuse before removing anything: a new nested repository (git lists it with
  # a trailing slash) or anything that is not a plain file or a symlink.
  while IFS= read -r p; do
    case "$p" in
      */|'') PR_WT_WHY="katselmointiagentti loi worktreehen polun \`$p\`, jota ei voi poistaa tavallisena tiedostona, joten katselmusta ei hyväksytty"
             rm -rf "$tmp"; return 1 ;;
    esac
    if [ ! -L "$wt/$p" ] && [ ! -f "$wt/$p" ]; then
      PR_WT_WHY="katselmointiagentti loi worktreehen polun \`$p\`, jota ei voi poistaa tavallisena tiedostona, joten katselmusta ei hyväksytty"
      rm -rf "$tmp"; return 1
    fi
  done < "$new"
  while IFS= read -r p; do
    rm -f -- "$wt/$p"
  done < "$new"

  # Re-check: the worktree must now be exactly as it was before the call.
  if ! _pr_wt_untracked "$wt" "$after" || ! cmp -s "$before" "$after"; then
    rm -rf "$tmp"
    PR_WT_WHY="katselmuksen aikana syntyneitä seuraamattomia tiedostoja ei saatu poistettua, joten katselmusta ei hyväksytty"
    return 1
  fi
  fp_after=$(_pr_wt_tracked_fp "$wt") || fp_after="?"
  if [ "$fp_after" != "$fp_before" ] || [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" != "$expected" ]; then
    rm -rf "$tmp"
    PR_WT_WHY="worktree muuttui siivouksen aikana, joten katselmusta ei hyväksytty"
    return 1
  fi
  PR_WT_CLEANED=$(cat "$new")
  rm -rf "$tmp"
  return 0
}

# _pr_join_comma — join stdin lines with ", " (a path may itself hold a comma).
_pr_join_comma() {
  awk 'NR > 1 { printf ", " } { printf "%s", $0 }'
}

# pr_worktree_cleaned_note <paths> — one Finnish sentence for a PR comment's
# technical part naming the removed paths (newline-separated), at most 20 of
# them. Empty input prints nothing.
pr_worktree_cleaned_note() {
  local paths="$1" n shown
  [ -n "$paths" ] || return 0
  n=$(printf '%s\n' "$paths" | grep -c .)
  shown=$(printf '%s\n' "$paths" | head -n 20 | tr '`' "'" | sed 's/.*/`&`/' | _pr_join_comma)
  [ "$n" -gt 20 ] && shown="$shown ja $((n - 20)) muuta"
  printf 'Katselmuksen aikana syntyneet seuraamattomat tiedostot poistettiin worktreestä: %s.' "$shown"
}
