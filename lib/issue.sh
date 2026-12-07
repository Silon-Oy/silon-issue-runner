#!/usr/bin/env bash
# lib/issue.sh — GitHub issue interactions wrapped around the `gh` CLI.
#
# All commands operate against the repo passed as first argument; we cd
# into it for the duration of each call. Output is plain JSON / number / text
# on stdout; errors escape via gh's non-zero exit.
#
# Multi-remote: every wrapper that talks to GitHub accepts an OPTIONAL trailing
# <owner/repo> argument. When set, the gh call is targeted explicitly via
# `--repo owner/repo` so it goes to that org regardless of which remote `gh`
# would otherwise infer from cwd. This is the mechanism that lets one clone
# poll issues from multiple orgs (issue #53). When the argument is empty, gh
# falls back to its cwd-based resolution — fully backward compatible with
# single-remote callers and existing tests.
#
# GitHub App identity: when the caller has loaded lib/github-app-auth.sh and
# gha_enabled is true, the helpers below route their GitHub operations through
# gha_with_token so they run as <app>[bot] instead of the personal gh-CLI
# identity. This covers BOTH the write paths (comment / label — attributed to
# the App) AND the heavy LIST reads (pick_oldest_candidate, issue_assignees,
# epic_list_open — issue #127). Identity does not change what a read RETURNS, but
# it decides WHOSE rate limit pays for it. The whole automation used to share
# the maintainer's personal quota, so a busy pickup loop could exhaust it and
# stall human work (and vice versa); routing the pickup / scan volume through
# the App gives the runner its own 15k/h budget. That is why the reads follow
# the writes onto the App path even though attribution is irrelevant for a
# read (issue #127).
#
# claim_issue / verify_claim / unclaim_issue DELIBERATELY stay on the personal
# identity: GitHub Apps cannot be issue assignees, so the race-arbitration logic
# ("am I the sole assignee?") must continue to use a real user account —
# verify_claim's `gh api user` in particular MUST resolve to the personal login,
# not the App. count_open_blockers / list_blocked_by / is_epic likewise stay on
# the personal identity: they are low-volume PER-ISSUE reads (one per candidate /
# run), not the per_page=100 LIST reads whose volume issue #127 moved.
#
# Per-org App scope: the App identity is per-org (token is minted for one
# installation). When the active remote is NOT origin, the App-mode wrapper
# would route the call with a token minted for the WRONG org. Per-org App
# support is explicitly scope-out for issue #53, so we fall back to the
# personal gh-CLI identity for non-origin remotes. _issue_gh accepts an
# optional <remote> hint for this purpose.

set -euo pipefail

# This file's own directory, for a child shell that needs a sibling library.
_ISSUE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# AUTO_CLAIMED_LABEL — the automation-owned reservation label (issue #99). It is
# a FIXED name, not configurable — the same call as the epic labels
# (docs/epic-orchestration.md §6): only automation ever writes it. It replaces the
# reservation role `no:assignee` used to play in pickup. claim_issue adds it after
# a verified claim, unclaim_issue removes it, and cleanup-run.sh removes it beside
# its raw un-assign — so the label tracks the assignment structurally, never
# per-call. A human never adds it; assignment is left as pure bookkeeping.
AUTO_CLAIMED_LABEL="auto-claimed"

# PRIORITY_HIGH_LABEL — a human-written ordering hint (issue #316). An issue
# carrying it is picked before every other candidate of the same repo; within
# each group the order stays oldest-first. FIXED name like AUTO_CLAIMED_LABEL. It
# neither qualifies nor disqualifies an issue — it only reorders the candidate
# list, so it lives in the local jq filter and never in the REST `labels=`
# parameter (which ANDs, and would narrow pickup to prioritised issues only).
PRIORITY_HIGH_LABEL="priority-high"

# _issue_gh [--remote <name>] -- <gh-args>...
# Runs `gh` either through gha_with_token (App identity) or as a pass-through.
# When the optional <remote> argument is "origin" or empty (the legacy
# single-remote case) and App mode is on, the call goes through gha_with_token
# so the comment / view / label is authored as <app>[bot]. When <remote> names
# a non-origin remote (multi-org mode), App mode is bypassed — the App
# installation token is minted for one org and would be the wrong credential
# for another. Per-org App support is intentionally scope-out for issue #53;
# non-origin remotes use the personal gh-CLI identity instead.
_issue_gh() {
  local remote=""
  if [ "${1:-}" = "--remote" ]; then
    remote="${2:-}"
    shift 2
  fi
  # Drop the optional `--` argument separator if present.
  if [ "${1:-}" = "--" ]; then
    shift
  fi

  if declare -F gha_with_token >/dev/null 2>&1; then
    case "$remote" in
      ""|origin) gha_with_token gh "$@" ;;
      *)         gh "$@" ;;  # App identity is per-org; bypass for non-origin.
    esac
  else
    gh "$@"
  fi
}

# _repo_args <owner/repo> — prints `--repo owner/repo` when the argument is
# non-empty, or nothing otherwise. Centralising this keeps every wrapper a
# one-liner that opts in to explicit repo targeting without sprinkling case
# statements across the file. The result is intended for an unquoted expansion
# in the gh call so an empty result disappears cleanly.
_repo_args() {
  local owner_repo="${1:-}"
  [ -n "$owner_repo" ] && printf -- '--repo %s' "$owner_repo"
}

# _rest_issues_path <owner/repo> <query-string>
# Builds the `gh api` path for the repo's issues endpoint. An empty owner/repo
# uses gh's {owner}/{repo} placeholders, which it substitutes from the cwd's
# remote — the same idiom count_open_blockers already relies on, so the legacy
# single-remote callers keep working without resolving anything themselves.
_rest_issues_path() {
  local owner_repo="${1:-}" qs="${2:-}"
  if [ -n "$owner_repo" ]; then
    printf 'repos/%s/issues?%s' "$owner_repo" "$qs"
  else
    printf 'repos/{owner}/{repo}/issues?%s' "$qs"
  fi
}

# _rest_issue_path <owner/repo> <issue-number>
# The single-issue REST path, same {owner}/{repo} placeholder rule as
# _rest_issues_path.
_rest_issue_path() {
  local owner_repo="${1:-}" n="${2:-}"
  if [ -n "$owner_repo" ]; then
    printf 'repos/%s/issues/%s' "$owner_repo" "$n"
  else
    printf 'repos/{owner}/{repo}/issues/%s' "$n"
  fi
}

# _rest_pulls_path <owner/repo> <query-string>
# The pull-request LIST REST path, same {owner}/{repo} placeholder rule as
# _rest_issues_path. Separate from the issues path because `repos/…/issues`
# returns PRs too but without `head.ref`/`state` in the shape a PR gate needs,
# and filtering them out of an issue list would cost the same call anyway.
_rest_pulls_path() {
  local owner_repo="${1:-}" qs="${2:-}"
  if [ -n "$owner_repo" ]; then
    printf 'repos/%s/pulls?%s' "$owner_repo" "$qs"
  else
    printf 'repos/{owner}/{repo}/pulls?%s' "$qs"
  fi
}

# _rest_pull_path <owner/repo> <pr-number>
# The single-PR REST path, same {owner}/{repo} placeholder rule as
# _rest_pulls_path. Used as the targeted rescue when a paginated PR list was
# truncated and absence from it therefore proves nothing.
_rest_pull_path() {
  local owner_repo="${1:-}" n="${2:-}"
  if [ -n "$owner_repo" ]; then
    printf 'repos/%s/pulls/%s' "$owner_repo" "$n"
  else
    printf 'repos/{owner}/{repo}/pulls/%s' "$n"
  fi
}

# _labels_query_csv <labels-csv> [<extra-label>...]
# Comma-joins the configured run labels with any extra required labels for the
# REST `labels=` parameter. REST ANDs them, exactly like the separate
# `label:"x"` terms the old search query used (measured 2026-08-29:
# labels=auto-run,epic returned 0 while labels=auto-run returned 5).
_labels_query_csv() {
  local csv="${1:-}"; shift
  local out="" label
  for label in "$@"; do
    [ -n "$label" ] || continue
    out="${out:+$out,}$label"
  done
  if [ -n "$csv" ]; then
    local IFS=','
    for label in $csv; do
      [ -n "$label" ] || continue
      out="${out:+$out,}$label"
    done
  fi
  printf '%s' "$out"
}

# pick_oldest_candidate <repo-root> <labels-csv> [<owner/repo>] [<remote>]
#                       [<assignees-csv>]
# Prints the issue number of the oldest runnable candidate, or nothing.
#
# The list read routes through _issue_gh (issue #127): with App mode on and an
# origin (or empty) <remote> it spends the App's rate limit, not the
# maintainer's personal one — the pickup search is the package's single hottest
# read, so its volume is exactly what must move off the shared personal quota.
# Without App wiring, or on a non-origin remote, _issue_gh is a pass-through to
# bare gh (unchanged). The per-candidate count_open_blockers probe stays on the
# personal identity (a low-volume per-issue read, not the per_page=100 list).
#
# WHY THIS IS REST AND NOT `gh issue list` (issue #133). `gh issue list` routes
# any FILTERED query through GitHub's GraphQL `search` connection, which carries
# its own limit and its own block. Measured 2026-08-29 with an interleaved
# control on one repo, four seconds apart:
#
#   gh issue list --limit 1 --json number          OK  (x3, unfiltered)
#   gh issue list --label X --state all            REJECTED
#   gh issue list --search "…"                     REJECTED
#   gh pr list --state open                        OK
#   gh api repos/…/issues?labels=…                 OK
#
# The account had been locked out of the search connection for 27 hours while
# REST and plain listing answered normally, so pickup could not run at all. The
# unfiltered control is what separates "the account is throttled" from "this
# query shape is blocked" — without it both arms fail and prove nothing.
#
# The standing exclusions move from query qualifiers to LOCAL filtering, which
# REST cannot express. That is a straight win for the negative label terms: the
# old `-label:x` qualifiers failed OPEN (an unknown negative qualifier silently
# matches everything, so a typo leaked excluded issues into pickup), whereas a
# jq membership test on the label array cannot silently pass.
#
# `-is:blocked` has no REST equivalent, so its replacement is a real change and
# not a translation. Dropping it outright would spin: S2b rejects a blocked issue
# BEFORE the claim, so the same issue would be re-picked every tick forever. So
# the candidates are walked oldest-first and each is probed with
# count_open_blockers — the SAME authoritative dependency read S2b uses, over
# REST, fail-closed — stopping at the first unblocked one. The usual cost is one
# probe: in a dependency chain the oldest child is the runnable one. The probe
# budget is capped so a repo whose backlog is entirely blocked cannot spend a
# tick walking it; the cap yields "no candidate" and the next tick retries.
# _pick_filter_jq — the local exclusion filter. These were query qualifiers
# (`-label:waiting` …) until issue #133 moved pickup to REST. As a jq membership
# test the set is strictly safer than it was: an unknown NEGATIVE qualifier does
# not error on GitHub, it silently matches everything, so a typo used to leak
# excluded issues into pickup. A typo here yields no match instead.
#
# The assignee term is the one filter here that NARROWS rather than excludes,
# and it is opt-in per repo (watchlist key `assignees`, issue #238). An empty
# RUN_ISSUES_PICK_ASSIGNEES filters nothing at all — the fail-safe direction,
# because the alternative reading ("an empty allow-list allows no one") would
# make a repo stop picking up silently and forever.
#
# A list entry is either a login (`octocat`) or a negation (`not:octocat`,
# issue #246). The list is split HERE, not in the resolver, so the resolver
# stays the one place that never has to know the syntax:
#
#   ALLOW = entries with no prefix. An empty ALLOW means "any login qualifies",
#           NOT "no match" — same fail-safe reading as an empty list.
#   DENY  = `not:`-prefixed entries, read without the prefix. `not:` needs the
#           colon: `notoctocat` is an ordinary login in ALLOW.
#
# An issue qualifies when BOTH hold against its TARGET logins:
#   1. ALLOW is empty OR the target matches some ALLOW login, and
#   2. the target matches NO DENY login.
# DENY beats ALLOW when the same login is in both — negation is the fail-closed
# direction — and one DENY hit among several assignees is enough to reject.
#
# The TARGET is the issue's assignee logins, or — when it has NO assignee — its
# author (the #238 fallback). The fallback is what keeps a hand-written issue
# runnable without anyone assigning it first, and it applies to BOTH directions:
# an unassigned issue opened by a DENY login stays out of pickup, and assigning
# an issue to someone outside the ALLOW list keeps it out even when a listed
# login opened it. Those are the two human opt-outs, and they exist only in
# repos that set the key. The negation opt-out needs no repo access on the
# denied login — moving work to another machine is just "not assigned here".
#
# `.assignees` and `.user.login` are already in the REST payload, so none of
# this costs an extra call.
#
# ORDER (issue #316). The REST listing arrives oldest-first. The survivors are
# then ordered by (not prioritised, position in that listing): issues carrying
# $ENV.RUN_ISSUES_PICK_PRIORITY come first, and the position key keeps
# oldest-first inside both groups without relying on sort_by's stability. With
# no prioritised issue every first key is equal, so the order is exactly the
# listing order. Blocked-probing walks this list unchanged, so a blocked
# prioritised issue is skipped like any other blocked candidate.
#
# _pick_assignee_sets_jq — the ALLOW/DENY split above as a jq `def`, prepended
# to every program that reads the `assignees` syntax (issue #374). The pickup
# filter and pick_assignee_route both use it, so "which login this machine
# picks up" exists in one place.
_pick_assignee_sets_jq() {
  printf '%s' 'def assignee_sets:
     split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))
     | { allow: map(select(startswith("not:") | not)),
         deny:  map(select(startswith("not:")) | .[4:]) };
   '
}

_pick_filter_jq() {
  _pick_assignee_sets_jq
  printf '%s' '[ .[]
     | select(.pull_request == null)
     | select([.labels[].name] as $l
              | ($l | index("auto-claimed")) == null
              and ($l | index("waiting")) == null
              and ($l | index("wip")) == null
              and ($l | index("epic")) == null
              and ($l | index($ENV.RUN_ISSUES_PICK_CLEAN)) == null
              and ($l | index($ENV.RUN_ISSUES_PICK_RESET)) == null)
     | select(
         (($ENV.RUN_ISSUES_PICK_ASSIGNEES // "") | assignee_sets) as $sets
         | $sets.allow as $allow
         | $sets.deny as $deny
         | [ (.assignees // [])[] | .login // empty ] as $has
         | (.user.login // "") as $author
         | (if ($has | length) == 0 then [$author] else $has end) as $target
         | (($allow | length) == 0
            or ($target | any(. as $login | ($allow | index($login)) != null)))
           and ($target | all(. as $login | ($deny | index($login)) == null))) ]
   | ($ENV.RUN_ISSUES_PICK_PRIORITY // "") as $prio
   | to_entries
   | sort_by([ ($prio == "" or ([.value.labels[].name] | index($prio)) == null), .key ])
   | .[].value.number'
}

# pick_assignee_route <assignees-csv> — the login an issue must be assigned to
# so that THIS machine's pickup matches it, or nothing. Always returns 0.
#
# An issue written by the runner itself (an audit finding, #374) has the
# runner's identity — possibly a GitHub App — as its author, and in a repo
# with an ALLOW list that author is normally not listed: without an assignee
# the issue would carry the pickup labels and never be picked up. The first
# ALLOW login fixes that. A login that is also in DENY is skipped, because DENY
# wins in the filter and the assignee would not match. With no ALLOW login
# (empty list, or only `not:` entries) nothing is printed: an unassigned issue
# then matches through its author unless the author itself is denied.
pick_assignee_route() {
  jq -rn --arg csv "${1-}" "$(_pick_assignee_sets_jq)"'
    $csv | assignee_sets | .deny as $deny
    | [ .allow[] | select(. as $l | ($deny | index($l)) == null) ] | .[0] // empty' 2>/dev/null
  return 0
}

pick_oldest_candidate() {
  local repo="$1"
  local labels_csv="${2:-}"
  local owner_repo="${3:-}"
  local remote="${4:-}"
  # The optional per-repo assignee allow-list (watchlist key `assignees`).
  # It is an ARGUMENT, like the labels, because it is per-repo configuration
  # the caller resolves; only the jq boundary below needs it in the
  # environment. Empty (the default) means no assignee filtering at all.
  local assignees_csv="${5:-}"
  # auto-clean and auto-reset issues are teardown signals handled by the poller's
  # teardown scans, never development candidates. For auto-reset the exclusion is
  # a CORRECTNESS condition rather than an optimisation: the whole point of a
  # reset is that pickup resumes only once the teardown has run and the label is
  # gone. Without the filter the poller could claim the issue first, and the
  # teardown would then hit the per-issue lock (exit 3) on every tick.
  local clean_label="${RUN_ISSUES_CLEAN_LABEL:-auto-clean}"
  local reset_label="${RUN_ISSUES_RESET_LABEL:-auto-reset}"
  local probe_cap="${RUN_ISSUES_PICK_BLOCKED_PROBES:-20}"

  local qs candidates
  qs="state=open&sort=created&direction=asc&per_page=100"
  local want
  want="$(_labels_query_csv "$labels_csv")"
  [ -n "$want" ] && qs="labels=${want}&${qs}"

  # REST /issues returns pull requests too (they are issues in GitHub's data
  # model), so .pull_request must be excluded or a PR number would be handed to
  # the orchestrator as an issue.
  if ! candidates=$(
    cd "$repo" || exit 1
    # `gh api --jq` runs jq WITHOUT exposing jq's own --arg, so the configurable
    # teardown labels are passed through the environment and read with jq's $ENV.
    export RUN_ISSUES_PICK_CLEAN="$clean_label"
    export RUN_ISSUES_PICK_RESET="$reset_label"
    export RUN_ISSUES_PICK_ASSIGNEES="$assignees_csv"
    export RUN_ISSUES_PICK_PRIORITY="$PRIORITY_HIGH_LABEL"
    _issue_gh --remote "$remote" -- api "$(_rest_issues_path "$owner_repo" "$qs")" \
      --jq "$(_pick_filter_jq)" 2>>"${RUN_ISSUES_GH_ERR:-/dev/null}"
  ); then
    return 0   # unreachable / rejected => no candidate, same as an empty result
  fi

  local n probes=0 blockers
  for n in $candidates; do
    [ -n "$n" ] || continue
    if [ "$probes" -ge "$probe_cap" ]; then
      return 0
    fi
    probes=$((probes + 1))
    if blockers=$(count_open_blockers "$repo" "$n" "$owner_repo"); then
      if [ "$blockers" = "0" ]; then
        printf '%s' "$n"
        return 0
      fi
    fi
    # Non-zero blockers, or an unreadable graph (fail-closed): not this one.
  done
  return 0
}

# issue_assignees <repo-root> <N> [<owner/repo>] [<remote>]
# Prints the issue's current assignee logins as a comma-joined string (empty when
# none). The S3 caller snapshots this JUST BEFORE claim_issue so verify_claim can
# compare against the expected post-claim set (before ∪ {@me}); verify_claim reads
# it again after the claim.
#
# Routes through _issue_gh (issue #127): App identity does not change the assignee
# list it reads (assignees are the same data under either credential), but it puts
# this read on the App's rate limit. verify_claim runs this on every claim, so its
# volume belongs to the App, not a personal quota. The `me` login verify_claim
# compares against still comes from bare `gh api user`, so the personal identity
# remains the anchor of the sole-assignee check. Pass-through to bare gh without
# App wiring or on a non-origin remote.
issue_assignees() {
  local repo="$1"
  local n="$2"
  local owner_repo="${3:-}"
  local remote="${4:-}"
  (
    cd "$repo"
    # shellcheck disable=SC2046
    _issue_gh --remote "$remote" -- issue view "$n" $(_repo_args "$owner_repo") --json assignees --jq '[.assignees[].login] | join(",")'
  )
}

# _normalize_login_set <csv> — pure. Sorts a comma-separated login list, drops
# empties and duplicates, and re-joins with commas so two sets are comparable by
# string equality regardless of order or repetition.
_normalize_login_set() {
  printf '%s' "${1:-}" | tr ',' '\n' | sed '/^$/d' | sort -u | paste -sd, -
}

# _reserve_label_add <repo-root> <N> [<owner/repo>]
# Adds the automation-owned auto-claimed reservation label (issue #99). Best-effort:
# a transient GitHub error must not abort a claim — same-host tmux dedup and the S2
# lock still prevent a double run (issue #99 edge case 2), so a fail-closed here
# would let one GitHub hiccup stall every run. Guarded on labels.sh being loaded so
# the pure-function contract of this file survives if a caller has not sourced it.
_reserve_label_add() {
  local repo="$1" n="$2" owner_repo="${3:-}"
  declare -F labels_add >/dev/null 2>&1 || return 0
  (
    cd "$repo"
    labels_ensure "$owner_repo" "$AUTO_CLAIMED_LABEL" || true
    labels_add "$owner_repo" "$n" "$AUTO_CLAIMED_LABEL" || true
  ) || true
  return 0
}

# _reserve_label_remove <repo-root> <N> [<owner/repo>]
# Removes the auto-claimed label. Idempotent (labels_remove treats an absent label
# as success). Best-effort, same posture as _reserve_label_add.
_reserve_label_remove() {
  local repo="$1" n="$2" owner_repo="${3:-}"
  declare -F labels_remove >/dev/null 2>&1 || return 0
  (
    cd "$repo"
    labels_remove "$owner_repo" "$n" "$AUTO_CLAIMED_LABEL" || true
  ) || true
  return 0
}

# claim_issue <repo-root> <N> [<owner/repo>]
# Assigns the issue to @me AND adds the auto-claimed reservation label (issue #99).
# Returns 0 when the assignment succeeded (the label is best-effort and never
# changes the exit code). Binding the label add here — not at the call site — makes
# it track the assignment structurally: every unclaim path removes it too.
#
# Stays on the personal gh-CLI identity even when App mode is on: GitHub Apps
# CANNOT be issue assignees, so race-arbitration must remain a real-user
# operation. (App-mode automation is still attributable: comments / labels /
# PR are App-identified; only the "who is working on this" assignment retains
# the personal identity, which is acceptable since it is an internal signal.)
claim_issue() {
  local repo="$1"
  local n="$2"
  local owner_repo="${3:-}"
  (
    cd "$repo"
    # shellcheck disable=SC2046
    gh issue edit "$n" $(_repo_args "$owner_repo") --add-assignee "@me" >/dev/null
  ) || return 1
  # Reservation label follows the assignment. Best-effort — a transient label
  # error must not undo a good claim.
  _reserve_label_add "$repo" "$n" "$owner_repo"
  return 0
}

# verify_claim <repo-root> <N> [<owner/repo>] [<before-assignees-csv>] [<remote>]
# Returns 0 only if the assignee set after the claim equals the set BEFORE the
# claim plus @me (issue #99). The before-set is snapshotted by the caller just
# before claim_issue (issue_assignees) and passed as the 4th argument; empty (or
# omitted) means "nobody was assigned before", which reduces to the old
# sole-assignee rule.
#
# Why the set comparison replaces "am I the SOLE assignee": claim_issue assigns
# @me, which is the SAME account a human uses to hand-assign an issue, so a human
# who pre-assigned themselves must NOT fail verification (that was the whole point
# of issue #99). A racing runner on ANOTHER account still adds its own login, so
# the post-claim set gains an entry the (before ∪ {@me}) set lacks → mismatch →
# the caller backs off with exit 3, exactly as before. If a human assigns someone
# during the ~5 s verify window the run backs off needlessly — benign, since the
# issue is immediately pickable again (its reservation label was removed on unclaim).
#
# The `me` lookup stays on the personal identity for the same reason as
# claim_issue: @me only resolves to a user account, and `gh api user` under an
# App token would return the App, breaking the comparison. The assignee read is
# delegated to issue_assignees, which routes through the App for its rate limit
# (issue #127) — safe because both credentials see the same assignee logins.
verify_claim() {
  local repo="$1"
  local n="$2"
  local owner_repo="${3:-}"
  local before_csv="${4:-}"
  local remote="${5:-}"
  local me current expected_set current_set
  me=$(gh api user --jq .login)
  current=$(issue_assignees "$repo" "$n" "$owner_repo" "$remote")
  expected_set=$(_normalize_login_set "$before_csv,$me")
  current_set=$(_normalize_login_set "$current")
  [ "$current_set" = "$expected_set" ]
}

# _login_in_set <login> <csv> — pure. Returns 0 when <login> is a member of the
# comma-separated login list <csv>, non-zero otherwise (an empty login is never a
# member).
_login_in_set() {
  local login="$1" csv="${2:-}"
  [ -n "$login" ] || return 1
  printf '%s' "$csv" | tr ',' '\n' | grep -qxF -- "$login"
}

# claim_self_preassigned <before-assignees-csv> <snapshot-rc>
# Prints whether @me was ALREADY an assignee before claim_issue ran (issue #357):
#   1        — @me was in the pre-claim snapshot (a human assigned the runner's
#              account, e.g. to route the issue via the watchlist `assignees`, #238)
#   0        — @me was not assigned; claim_issue's assignment is the run's own
#   unknown  — the snapshot read failed (<snapshot-rc> != 0) or `me` could not be
#              resolved, so the pre-claim state cannot be known
# The `me` lookup uses the personal identity for the same reason verify_claim does.
claim_self_preassigned() {
  local before_csv="${1:-}" rc="${2:-0}" me
  if [ "$rc" != "0" ]; then
    printf 'unknown'
    return 0
  fi
  if ! me=$(gh api user --jq .login 2>/dev/null) || [ -z "$me" ]; then
    printf 'unknown'
    return 0
  fi
  if _login_in_set "$me" "$before_csv"; then printf '1'; else printf '0'; fi
}

# unclaim_keeps_assignee <self-preassigned> — pure. Returns 0 when the @me
# assignee must be KEPT on unclaim: `1` (a human pre-assigned it) or `unknown`
# (the pre-claim state is lost — a stray assignee is harmless because pickup
# filters on the auto-claimed label, while removing a routing assignee drops the
# issue out of pickup for good). Empty (a run.json predating the field) or `0`
# keeps the old behaviour: the run's own assignment is removed.
unclaim_keeps_assignee() {
  case "${1:-}" in
    1|unknown) return 0 ;;
    *) return 1 ;;
  esac
}

# unclaim_issue <repo-root> <N> [<owner/repo>] [<self-preassigned>]
# Removes the @me assignee AND the auto-claimed reservation label (issue #99).
# Idempotent (best-effort). The label removal is bound here for the same reason
# the add is bound to claim_issue: it tracks the assignment structurally.
#
# The assignee is removed only when claim_issue added it in this run (issue #357):
# <self-preassigned> is the run.json `self_preassigned` value from
# claim_self_preassigned, and unclaim_keeps_assignee decides. The label is always
# removed — it is the reservation; a pre-existing assignee is not.
unclaim_issue() {
  local repo="$1"
  local n="$2"
  local owner_repo="${3:-}"
  local preassigned="${4:-}"
  if ! unclaim_keeps_assignee "$preassigned"; then
    (
      cd "$repo"
      # shellcheck disable=SC2046
      gh issue edit "$n" $(_repo_args "$owner_repo") --remove-assignee "@me" >/dev/null 2>&1 || true
    )
  fi
  _reserve_label_remove "$repo" "$n" "$owner_repo"
}

# count_open_blockers <repo-root> <N> [<owner/repo>]
# Prints the number of OPEN issues blocking issue N and returns 0 when the
# dependency graph was read successfully. Returns non-zero (printing nothing)
# when the graph could NOT be read — the caller MUST treat that as "assume
# blocked" (fail-closed, issue #28).
#
# WHY A SECOND, AUTHORITATIVE READ (issue #28):
# The pickup search excludes blocked issues with `-is:blocked`, which reads
# GitHub's SEARCH index — eventually consistent. A lagging index once leaked 25
# blocked issues into pickup, each launched one tick apart in creation order
# (exactly the pattern an unfiltered search produces). This helper reads the
# dependency GRAPH directly (GET .../issues/{n}/dependencies/blocked_by) — the
# same graph `is:blocked` is derived from, but strongly consistent — so a blocked
# issue is caught even while the index lags. `-is:blocked` stays as the cheap
# pre-filter; this is the second line of defence, not a replacement.
#
# FAIL-CLOSED: a false positive costs one skipped tick; a false negative costs a
# whole out-of-order run. So any read error (network, auth, endpoint absent, or a
# non-numeric body) returns non-zero rather than a count — the opposite of the
# `gh api ... || echo 0` idiom, which would fail OPEN. Stays on the personal
# gh-CLI identity: this is a low-volume PER-ISSUE probe (one per candidate), not
# the per_page=100 LIST read pick_oldest_candidate moved onto the App for its
# rate limit (issue #127) — the reduction of these singleton reads is scoped out.
count_open_blockers() {
  local repo="$1"
  local n="$2"
  local owner_repo="${3:-}"
  # gh substitutes {owner}/{repo} from the cwd's remote; for a non-origin remote
  # (multi-org) we target the resolved owner/repo explicitly instead.
  local path
  if [ -n "$owner_repo" ]; then
    path="repos/$owner_repo/issues/$n/dependencies/blocked_by"
  else
    path="repos/{owner}/{repo}/issues/$n/dependencies/blocked_by"
  fi
  local out
  if ! out=$(
    cd "$repo" || exit 1
    gh api "$path" --jq '[.[] | select(.state == "open")] | length' 2>/dev/null
  ); then
    return 2
  fi
  case "$out" in
    ''|*[!0-9]*) return 2 ;;  # empty or non-numeric body → fail-closed
  esac
  printf '%s' "$out"
}

# list_blocked_by <repo-root> <N> [<owner/repo>]
# Prints one blocker per line as "<number>\t<state>" (state "open"/"closed") for
# issue N's blocked_by dependency graph, and returns 0 on a good read (including
# the empty case — an issue with no blockers prints nothing). Returns 2 (printing
# nothing) when the graph could NOT be read — the caller MUST treat that as
# "assume blocked" (fail-closed, same contract as count_open_blockers).
#
# count_open_blockers answers "how many open blockers?"; this answers "WHICH
# issues block N and in what state?", which /run-epic (issue #82) needs to build
# the child-set dependency graph (cycle check + run order) and to name the
# blocker in its report. Reading the same GET .../dependencies/blocked_by graph
# keeps the two helpers consistent. Stays on the personal gh-CLI identity — a
# low-volume per-issue read like count_open_blockers, outside issue #127's
# list-read routing.
list_blocked_by() {
  local repo="$1"
  local n="$2"
  local owner_repo="${3:-}"
  local path
  if [ -n "$owner_repo" ]; then
    path="repos/$owner_repo/issues/$n/dependencies/blocked_by"
  else
    path="repos/{owner}/{repo}/issues/$n/dependencies/blocked_by"
  fi
  local out
  if ! out=$(
    cd "$repo" || exit 1
    gh api --paginate "$path" --jq '.[] | "\(.number)\t\(.state)"' 2>/dev/null
  ); then
    return 2
  fi
  [ -n "$out" ] && printf '%s\n' "$out"
  return 0
}

# add_blocked_by <repo-root> <N> <blocker-N> [<owner/repo>] [<remote>]
# The writing pair of list_blocked_by (issue #338): adds the dependency edge
# "issue N is blocked by issue <blocker-N>". The REST body takes the blocker's
# database id, not its number, so the issue is read first. Returns 0 only when a
# re-read of N's blocked_by graph lists <blocker-N>, and 2 otherwise — whatever
# the POST itself returned. The re-read makes an already-existing edge (422) a
# success and a write whose response was lost in transit a verified one; the
# caller never has to guess from a status code. Writes through _issue_gh so the
# edge is attributed like the run's comments (App identity on origin).
# rc 3 (nothing written) when <blocker-N> is closed: such an edge is no wait. An
# unverified POST is taken back with a DELETE before rc 2, because the caller
# carries on as if there were no edge. (An identical edge a human drew mid-run
# would go with it — S2b already refuses a run with an open blocker, so that
# needs a human drawing the same edge between S2b and S7.)
add_blocked_by() {
  local repo="$1" n="$2" blocker="$3" owner_repo="${4:-}" remote="${5:-}"
  local id="" state="" meta path edges posted=0
  meta=$(cd "$repo" && _issue_gh --remote "$remote" -- api \
    "$(_rest_issue_path "$owner_repo" "$blocker")" --jq '"\(.id) \(.state)"' 2>/dev/null) || meta=""
  read -r id state <<<"$meta"
  # A closed blocker is no wait: rc 3, nothing written.
  [ "$state" = "closed" ] && return 3
  path="$(_rest_issue_path "$owner_repo" "$n")/dependencies/blocked_by"
  case "$id" in
    ''|*[!0-9]*) ;;
    *)
      ( cd "$repo" && _issue_gh --remote "$remote" -- api -X POST "$path" \
          -F "issue_id=$id" >/dev/null 2>&1 ) || true
      posted=1
      ;;
  esac
  if edges=$(list_blocked_by "$repo" "$n" "$owner_repo") \
     && printf '%s\n' "$edges" | cut -f1 | grep -qx "$blocker"; then
    return 0
  fi
  # Not verified. The POST may still have landed (the re-read can fail on its
  # own), and the caller carries on as if no edge existed — so take it back.
  if [ "$posted" = 1 ]; then
    ( cd "$repo" && _issue_gh --remote "$remote" -- api -X DELETE "$path/$id" \
        >/dev/null 2>&1 ) || true
  fi
  return 2
}

# issue_label_names <repo-root> <N> [<owner/repo>] [<remote>]
# Prints issue N's current label names, one per line, read live from REST (not
# the cached issue.json). rc 2 (printing nothing) when the read fails, so a
# caller can tell "label absent" from "could not tell".
issue_label_names() {
  local repo="$1" n="$2" owner_repo="${3:-}" remote="${4:-}" out
  out=$(cd "$repo" && _issue_gh --remote "$remote" -- api \
    "$(_rest_issue_path "$owner_repo" "$n")" --jq '.labels[].name' 2>/dev/null) || return 2
  [ -n "$out" ] && printf '%s\n' "$out"
  return 0
}

# is_epic <repo-root> <N> [<owner/repo>]
# Prints "1" when issue N carries the `epic` label, "0" when it demonstrably
# does not, and returns 0 in both cases. Returns 2 (printing nothing) when the
# label list could NOT be read — the caller MUST treat that as "assume epic"
# (fail-closed, issue #81), mirroring count_open_blockers' contract exactly.
#
# This is the authoritative backstop behind the pickup search's `-label:epic`,
# which reads GitHub's eventually-consistent SEARCH index. orchestrate.sh calls
# it AFTER the lock and BEFORE the claim: an epic that leaked into pickup during
# an index lag is caught here before it is ever assigned to us and launched
# against its aggregating body (docs/epic-orchestration.md §2.3, avoin päätös B).
# FAIL-CLOSED for the same asymmetry as S2b: refusing a leaf issue costs one
# skipped tick; running an epic burns the whole implementer timeout on a body
# that is not a task. Stays on the personal gh-CLI identity — a low-volume
# per-issue read like count_open_blockers, outside issue #127's list-read routing.
is_epic() {
  local repo="$1"
  local n="$2"
  local owner_repo="${3:-}"
  local out
  if ! out=$(
    cd "$repo" || exit 1
    # shellcheck disable=SC2046
    gh issue view "$n" $(_repo_args "$owner_repo") --json labels \
      --jq 'if ([.labels[].name] | any(. == "epic")) then "1" else "0" end' 2>/dev/null
  ); then
    return 2
  fi
  case "$out" in
    0|1) printf '%s' "$out" ;;
    *)   return 2 ;;  # unexpected body → fail-closed
  esac
}

# issue_parent_epic <repo-dir> <owner/repo> <issue> [<timeout-bin>] [<json-out>]
# The epic an issue is a native sub-issue of (issue #512) — the ONE parent read
# (single-rule); a caller never queries `issues/<n>/parent` itself.
# A caller that asks "is this issue an epic's child" uses issue_epic_of (below),
# which adds the task-list children list_epic_children also counts.
#   rc 0  stdout "<owner/repo> <N>": the parent carries the `epic` label (the
#         parent's own owner/repo, from repository_url, so a cross-repo epic is
#         addressed in its home repo)
#   rc 1  no parent (HTTP 404), or a parent that is not an epic
#   rc 2  the parent could not be read (fail-closed: an unreadable parent must
#         not read as "not an epic child")
# <owner/repo> empty = gh's cwd inference in <repo-dir> (origin). The call runs
# under the App identity when lib/github-app-auth.sh is loaded, and is bounded
# by <timeout-bin> (external-timeout); without one it is a plain call. With
# <json-out>, an epic parent's whole issue object (labels, title, body) is
# written there through a temp file + rename, so a caller needs no second read.
issue_parent_epic() {
  local repo="$1" or="${2:-}" n="$3" tb="${4:-}" json_out="${5:-}" out err rc=0
  case "$n" in ''|*[!0-9]*) return 2 ;; esac
  [ -n "$or" ] || or='{owner}/{repo}'
  err=$(mktemp "${TMPDIR:-/tmp}/issue-parent-err.XXXXXX") || return 2
  local -a cmd=(bash -c '
      cd "$1" || exit 1
      if [ -n "$3" ]; then . "$3"; gha_gh api "$2"; else gh api "$2"; fi' _
    "$repo" "repos/$or/issues/$n/parent" "")
  # The App identity follows the caller's choice: only a caller that loaded
  # github-app-auth.sh gets it in the child shell too.
  if declare -F gha_with_token >/dev/null 2>&1; then
    cmd[${#cmd[@]}-1]="$_ISSUE_LIB_DIR/github-app-auth.sh"
  fi
  [ -n "$tb" ] && cmd=("$tb" --kill-after=5 30 "${cmd[@]}")
  out=$("${cmd[@]}" 2>"$err" </dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    if grep -q 'HTTP 404' "$err" 2>/dev/null; then rm -f "$err"; return 1; fi
    rm -f "$err"
    return 2
  fi
  rm -f "$err"
  local res
  res=$(printf '%s' "$out" | jq -r '
      if type == "object" and (.number | type) == "number" then
        if ([.labels[]?.name] | any(. == "epic"))
        then "\((.repository_url // "") | sub(".*/repos/"; "")) \(.number)"
        else "@not-epic" end
      else empty end' 2>/dev/null) || return 2
  case "$res" in
    "@not-epic") return 1 ;;
    */*" "[0-9]*) ;;
    *) return 2 ;;
  esac
  if [ -n "$json_out" ]; then
    local tmp
    tmp=$(mktemp "$json_out.XXXXXX" 2>/dev/null) || return 2
    if ! { printf '%s\n' "$out" > "$tmp" && mv -f "$tmp" "$json_out"; }; then
      rm -f "$tmp"
      return 2
    fi
  fi
  printf '%s' "$res"
  return 0
}

# issue_epic_of <repo-dir> <owner/repo> <issue> [<timeout-bin>] [<json-out>] [<label>]
# The epic an issue is a child of, by the ONE child-set rule (list_epic_children,
# docs/epic-orchestration.md §1.2): a native sub-issue parent first
# (issue_parent_epic), then — only when there is no epic parent — the open epics
# of the issue's own repo whose child set, resolved by list_epic_children,
# contains the issue (a legacy task-list epic). A caller never decides epic
# membership with a rule of its own (single-rule).
#   <label>  an extra label the candidate epics must carry (e.g. `supervised`),
#            so a caller that only cares about such epics pays one list call,
#            not one per epic. Empty = every open `epic`. The list is a REST
#            read (issues?labels=…), never a label-filtered `gh issue list`,
#            whose GraphQL search connection can be blocked while REST works.
# Return codes and <json-out> as issue_parent_epic: rc 0 "<owner/repo> <N>"
# (and the epic's issue object written to <json-out>), rc 1 not a child of any
# such epic, rc 2 unreadable (fail-closed). Known limit: a task-list epic in
# ANOTHER repo that lists this issue as `owner/repo#N` is not searched; a native
# cross-repo parent is found by the first step.
issue_epic_of() {
  local repo="$1" or="${2:-}" n="$3" tb="${4:-}" json_out="${5:-}" label="${6:-}" ref rc=0
  ref=$(issue_parent_epic "$repo" "$or" "$n" "$tb" "$json_out") || rc=$?
  case "$rc" in
    0) printf '%s' "$ref"; return 0 ;;
    1) ;;
    *) return 2 ;;
  esac
  local auth="" out
  declare -F gha_with_token >/dev/null 2>&1 && auth="$_ISSUE_LIB_DIR/github-app-auth.sh"
  # One bounded child shell (external-timeout) holds every call of the search.
  # Child exit: 0 found (stdout = the epic object), 1 none, anything else unreadable.
  local -a cmd=(bash -c '
      cd "$2" || exit 2
      . "$1/issue.sh"
      set +e
      runner=""
      if [ -n "$6" ]; then . "$6"; runner=gha_with_token; fi
      ghc=(gh); [ -n "$runner" ] && ghc=("$runner" gh)
      or="$3"; n="$4"
      # REST, not `gh issue list --label`: a label-filtered issue list goes
      # through the GraphQL search connection, which GitHub has blocked for
      # hours while REST worked (see pick_oldest_candidate). This read runs for
      # nearly every merging PR, so a blocked search would stop every merge.
      # Empty <owner/repo> = gh fills {owner}/{repo} from the cwd (origin).
      labels="epic"; [ -n "$5" ] && labels="epic,$5"
      rp="$or"; [ -n "$rp" ] || rp="{owner}/{repo}"
      epics=$("${ghc[@]}" api --paginate \
        "repos/$rp/issues?state=open&labels=$labels&per_page=100") || exit 2
      epics=$(printf "%s" "$epics" | jq -sc "[.[][]? | select(.pull_request == null)]") || exit 2
      # Cheap pre-filter: a task-list child is written as #N, so an epic whose
      # body never mentions #N cannot list it. list_epic_children decides.
      cands=$(printf "%s" "$epics" | jq -c --arg n "$n" "
          if type == \"array\" then .[] else error(\"not a list\") end
          | select((.body // \"\") | test(\"#\" + \$n + \"([^0-9]|\$)\"))") || exit 2
      while IFS= read -r e; do
        [ -n "$e" ] || continue
        en=$(printf "%s" "$e" | jq -r .number) || exit 2
        body=$(printf "%s" "$e" | jq -r ".body // \"\"") || exit 2
        if [ -n "$runner" ]; then
          rows=$(list_epic_children . "$en" ${or:+"$or"} --gh-runner "$runner" --body "$body") || exit 2
        else
          rows=$(list_epic_children . "$en" ${or:+"$or"} --body "$body") || exit 2
        fi
        # The epic home repo, from its own repository_url (no extra call in
        # origin mode).
        eor=$(printf "%s" "$e" | jq -r "(.repository_url // \"\") | sub(\".*/repos/\"; \"\")") || exit 2
        case "$eor" in */*) ;; *) exit 2 ;; esac
        # Membership in jq, not awk: a failed check must read as unreadable
        # (exit 2), never as "not a child", and jq is portable where awk
        # dialects differ (gawk reserves names such as `or`).
        hit=$(printf "%s\n" "$rows" | jq -R -s -r --arg n "$n" --arg r "$eor" "
            [split(\"\\n\")[] | select(length > 0) | split(\"\\t\")
             | select(.[0] == \$n and ((.[3] // \"\") == \$r or (.[3] // \"\") == \"\"))]
            | length > 0") || exit 2
        case "$hit" in
          true) printf "%s\n" "$e"; exit 0 ;;
          false) ;;
          *) exit 2 ;;
        esac
      done <<EOF
$cands
EOF
      exit 1' _ "$_ISSUE_LIB_DIR" "$repo" "$or" "$n" "$label" "$auth")
  [ -n "$tb" ] && cmd=("$tb" --kill-after=5 60 "${cmd[@]}")
  rc=0
  out=$("${cmd[@]}" 2>/dev/null </dev/null) || rc=$?
  case "$rc" in
    0) ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
  local res
  res=$(printf '%s' "$out" | jq -r '
      if type == "object" and (.number | type) == "number"
      then "\(.repository_url | sub(".*/repos/"; "")) \(.number)" else empty end' 2>/dev/null) \
    || return 2
  case "$res" in */*" "[0-9]*) ;; *) return 2 ;; esac
  if [ -n "$json_out" ]; then
    local tmp
    tmp=$(mktemp "$json_out.XXXXXX" 2>/dev/null) || return 2
    if ! { printf '%s\n' "$out" > "$tmp" && mv -f "$tmp" "$json_out"; }; then
      rm -f "$tmp"
      return 2
    fi
  fi
  printf '%s' "$res"
  return 0
}

# issue_json_has_label <issue-json-file> <label>
# Returns 0 when the cached issue.json (fetch_issue_json) carries <label>, 1
# otherwise — including a missing or unreadable file. Reads the run's own cached
# copy rather than GitHub: every S6 entry (start, --continue, --restart) has a
# fresh-enough issue.json in hand, so the routing decision costs no API call.
# Callers must make "1" the conservative branch: an unreadable label list falls
# back to the default behaviour, never to a cheaper one.
issue_json_has_label() {
  local file="$1" label="$2"
  [ -f "$file" ] || return 1
  jq -e --arg l "$label" 'any(.labels[]?; .name == $l)' "$file" >/dev/null 2>&1
}

# list_epic_children <repo-root> <N> [<owner/repo>] [OPTIONS]
# Resolves the child issues of epic N and prints one TAB-separated line per
# child on stdout:
#
#   <number>\t<state>\t<labels-csv>\t<owner/repo>\t<title>
#
# where <state> is "open"/"closed" and <owner/repo> is the child's HOME repo (the
# repo the child lives in, NOT necessarily the epic's repo — see cross-repo
# below). This is the SINGLE shared resolver every consumer uses — the running
# poller (lib/epic.sh), /run-epic (run-epic.sh, its --stop path), AND Ohjaamo's V4
# epic view (lib/status-github.sh) — so no two can disagree about which issues
# belong to an epic (AC5, docs/epic-orchestration.md §1.3; issue #91 wired the
# view onto it). Returns 0 on a successful read (including the empty case — an epic
# with no children prints nothing), 2 when the read failed (fail-closed: the
# caller must not treat "unreadable" as "done").
#
# Resolution order (docs/epic-orchestration.md §1.2): native GitHub sub-issues
# are CANONICAL. The body task-list is read ONLY as a fallback, and ONLY when
# there are zero native sub-issues — merging the two sources would produce ghost
# or duplicate children, so native wins whenever it has ANY child.
#
#   labels-csv is populated in native mode (the sub_issues API returns each
#   child's full label set for free) and EMPTY in fallback mode (the task-list
#   carries no label data). Callers that need child labels (propagation skip,
#   needs-human escalation) therefore have them without a per-child read on the
#   canonical path.
#
# FALLBACK STATE IS AUTHORITATIVE (issue #91). A task-list child's state is
# NEVER inferred from the checkbox alone — the box can lie (a `[ ]` on an issue
# that is actually closed, or a `[x]` on one still open). It is resolved against
# the set of OPEN issues in the child's HOME repo: number IN the open set =>
# "open"; NOT in the set + `[x]` => "closed" (done; absent from the open list);
# NOT in the set + `[ ]` => SKIPPED (the reference does not resolve to a real open
# issue). The epic-repo open set is INJECTED by the view (--open-map, which
# already has it, so no extra call) or, when absent, fetched once by this
# function; a cross-repo child's open set is fetched once PER repo. A failed fetch
# is fail-closed (rc 2), so a legacy epic can never announce false completion off
# an unreadable open list.
#
# CROSS-REPO CHILDREN ARE SUPPORTED (issue #92). GitHub's sub-issue relation
# permits a child in another repo; the epic layer handles it in the child's OWN
# repo (propagation, escalation, completion all target owner/repo per child — the
# repo travels in the TSV so every consumer targets the right repo). A native
# child in another repo is kept with its own owner/repo (from repository_url); a
# fallback `owner/repo#N` reference is kept with that owner/repo. What stays out of
# scope is a cross-repo WORKTREE / single PR — each child still runs in its own
# repo as its own run (docs/epic-orchestration.md Scope-out). The view resolves
# IDENTICALLY because it goes through this same function (issue #91 AC5).
#
# The function binds NO identity — the caller chooses (issue #91 edge case): the
# run side uses the plain gh-CLI (a pick-time read, like is_epic); the view passes
# `--gh-runner gha_with_token` so the App identity is honoured. NOTE (issue #92
# edge): the App token is per-org, so a cross-repo child in ANOTHER org is read
# with a token minted for the wrong org and its open-set fetch may fail — that is
# fail-closed (rc 2), never a silent wrong answer. OPTIONS (after the optional
# <owner/repo> positional):
#   --gh-runner <fn>    command prefix to invoke gh (default: none → plain `gh`)
#   --body <text>       pre-fetched epic body → skip the fallback `gh issue view`
#   --open-map <json>   {"<num>":…,…} open-issue set of the EPIC's repo for
#                       authoritative fallback state; when absent this function
#                       fetches it once itself (cross-repo children always fetched)
#   --source-file <p>   path to write the resolution source ("sub_issues" /
#                       "task_list") so a caller running via $(…) can read it back
list_epic_children() {
  local repo="$1" n="$2"
  shift 2 || true
  # <owner/repo> is optional and precedes the flags; a leading `--` means it was
  # omitted (2-arg call, origin mode).
  local owner_repo=""
  if [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; then
    owner_repo="$1"; shift
  fi
  local gh_runner="" inj_body="" have_body=0 inj_openmap="" have_openmap=0 source_file=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --gh-runner)   gh_runner="${2:-}"; shift 2 ;;
      --body)        inj_body="${2:-}"; have_body=1; shift 2 ;;
      --open-map)    inj_openmap="${2:-}"; have_openmap=1; shift 2 ;;
      --source-file) source_file="${2:-}"; shift 2 ;;
      *)             shift ;;
    esac
  done

  # gh invocation prefix: the caller's identity choice, never this function's.
  local -a ghc
  if [ -n "$gh_runner" ]; then ghc=("$gh_runner" gh); else ghc=(gh); fi

  local api_path
  if [ -n "$owner_repo" ]; then
    api_path="repos/$owner_repo/issues/$n/sub_issues"
  else
    api_path="repos/{owner}/{repo}/issues/$n/sub_issues"
  fi

  # 1. Native sub-issues (canonical). --paginate handles an epic with many
  # children; each page is a JSON array, so `jq -s 'add // []'` concatenates them.
  local native
  if ! native=$(cd "$repo" && "${ghc[@]}" api --paginate "$api_path" 2>/dev/null); then
    return 2  # unreadable native graph → fail-closed
  fi

  local native_count
  native_count=$(printf '%s' "$native" | jq -s '[.[][]?] | length' 2>/dev/null || echo 0)
  case "$native_count" in ''|*[!0-9]*) native_count=0 ;; esac

  if [ "$native_count" -gt 0 ]; then
    [ -n "$source_file" ] && printf 'sub_issues' > "$source_file" 2>/dev/null
    # Each child keeps its OWN owner/repo (from repository_url), so a cross-repo
    # child is carried through with its home repo rather than dropped (issue #92).
    printf '%s' "$native" | jq -s -r '
      ([.[][]?] | map(select(.number != null)))
      | .[]
      | [ (.number|tostring), .state, ([.labels[]?.name] | join(",")),
          (.repository_url // "" | sub(".*/repos/"; "")), (.title // "") ]
      | @tsv
    ' 2>/dev/null
    return 0
  fi

  # 2. Fallback: parse the epic body's task-list (legacy epics, pre native
  # sub-issues). Only reached when there are zero native children.
  local body
  if [ "$have_body" -eq 1 ]; then
    body="$inj_body"
  elif ! body=$(cd "$repo" && "${ghc[@]}" issue view "$n" $(_repo_args "$owner_repo") --json body --jq '.body // ""' 2>/dev/null); then
    return 2
  fi

  [ -n "$source_file" ] && printf 'task_list' > "$source_file" 2>/dev/null

  # The epic's own owner/repo. Same-repo `#N` refs are labelled with it; it is
  # resolved once here (origin mode has no explicit owner/repo).
  local expected="$owner_repo"
  if [ -z "$expected" ]; then
    expected=$(cd "$repo" && "${ghc[@]}" repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || echo "")
  fi

  # Per-repo open-issue set cache for authoritative fallback state. The epic
  # repo's set is injected by the view (--open-map) or fetched lazily; a cross-repo
  # child's set is fetched once per repo and cached in this dir. A failed fetch is
  # fail-closed (rc 2). The dir is cleaned on return (covers every return path).
  local mapdir=""
  mapdir=$(mktemp -d "${TMPDIR:-/tmp}/lec-maps.XXXXXX" 2>/dev/null) || mapdir=""
  # shellcheck disable=SC2064
  [ -n "$mapdir" ] && trap "rm -rf '$mapdir'" RETURN

  local openmap="$inj_openmap" openmap_ready="$have_openmap"
  local line cbox num state title seen=" " child_repo cur_map cr_key cr_file cr_raw open_raw
  while IFS= read -r line; do
    # Require a GitHub task-list checkbox: `- [ ]` / `- [x]` (also * and +).
    [[ "$line" =~ ^[[:space:]]*[-*+][[:space:]]+\[([ xX])\][[:space:]] ]] || continue
    cbox="${BASH_REMATCH[1]}"
    # Cross-repo `owner/repo#N` reference → keep it, homed in that repo (#92).
    if [[ "$line" =~ ([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)#([0-9]+) ]]; then
      child_repo="${BASH_REMATCH[1]}"
      num="${BASH_REMATCH[2]}"
    elif [[ "$line" =~ \#([0-9]+) ]]; then
      # Same-repo `#N` reference → the epic's own repo.
      child_repo="$expected"
      num="${BASH_REMATCH[1]}"
    else
      continue
    fi
    # First reference to a repo#number wins (dedup by owner/repo#N, issue #92:
    # a bare number no longer uniquely identifies a child across repos).
    case "$seen" in *" $child_repo#$num "*) continue ;; esac
    # Resolve the open set for THIS child's repo.
    if [ -n "$child_repo" ] && [ "$child_repo" != "$expected" ]; then
      # Cross-repo: fetch (and cache) this repo's open set once. The cache file is
      # only used when mapdir was created (mktemp -d succeeded); otherwise fall
      # back to fetching each time rather than writing to a bogus path.
      cr_key=$(printf '%s' "$child_repo" | tr '/' '_')
      cr_file=""
      [ -n "$mapdir" ] && cr_file="$mapdir/$cr_key"
      if [ -n "$cr_file" ] && [ -f "$cr_file" ]; then
        cur_map=$(cat "$cr_file")
      else
        if ! cr_raw=$(cd "$repo" && "${ghc[@]}" issue list --repo "$child_repo" --state open --limit 1000 --json number 2>/dev/null); then
          return 2
        fi
        cur_map=$(printf '%s' "$cr_raw" | jq -c 'if type == "array" then (reduce .[] as $i ({}; .[($i.number|tostring)] = 1)) else empty end' 2>/dev/null || printf '')
        [ -n "$cur_map" ] || return 2
        [ -n "$cr_file" ] && printf '%s' "$cur_map" > "$cr_file"
      fi
    else
      # Same-repo: the epic-repo open set (injected or lazily fetched once).
      if [ "$openmap_ready" -ne 1 ]; then
        if ! open_raw=$(cd "$repo" && "${ghc[@]}" issue list $(_repo_args "$owner_repo") --state open --limit 1000 --json number 2>/dev/null); then
          return 2
        fi
        openmap=$(printf '%s' "$open_raw" | jq -c 'if type == "array" then (reduce .[] as $i ({}; .[($i.number|tostring)] = 1)) else empty end' 2>/dev/null || printf '')
        [ -n "$openmap" ] || return 2
        openmap_ready=1
      fi
      cur_map="$openmap"
    fi
    # Authoritative state (issue #91): the open set, not the checkbox.
    #   in open set          → open
    #   not in set, [x]/[X]  → closed (done; absent from the open list)
    #   not in set, [ ]      → skip (does not resolve to a real open issue)
    if printf '%s' "$cur_map" | jq -e --arg k "$num" 'has($k)' >/dev/null 2>&1; then
      state="open"
    elif [ "$cbox" != " " ]; then
      state="closed"
    else
      continue
    fi
    seen="$seen$child_repo#$num "
    # Title: the line minus the leading checkbox and the trailing `[owner/repo]#N …`.
    title=$(printf '%s' "$line" \
      | sed -E 's/^[[:space:]]*[-*+][[:space:]]+\[[ xX]\][[:space:]]*//; s/[[:space:]]*([A-Za-z0-9._-]+\/[A-Za-z0-9._-]+)?#[0-9]+.*$//; s/[[:space:]]*$//')
    printf '%s\t%s\t\t%s\t%s\n' "$num" "$state" "$child_repo" "$title"
  done <<EOF
$body
EOF
  return 0
}

# comment_issue <repo-root> <N> <text> [<owner/repo>] [<remote>]
# Posts a comment to the issue. Text is passed via stdin to avoid
# argument-length and quoting issues on long bodies.
#
# Routed via _issue_gh so the comment is authored as <app>[bot] when App mode
# is active AND the remote is origin (per-org App scope: non-origin remotes
# bypass App mode). The clarification loop's detect_answer compares COMMENT
# TIMESTAMPS against an awaiting-answer marker, and the comment trust filter
# (issue_trusted_json) recognises the App's own comments by its slug, so the
# identity switch is safe — see tests/test-answer-detection.sh and
# tests/test-comment-trust.sh for the invariants.
comment_issue() {
  local repo="$1"
  local n="$2"
  local text="$3"
  local owner_repo="${4:-}"
  local remote="${5:-origin}"
  (
    cd "$repo"
    # shellcheck disable=SC2046
    printf '%s' "$text" | _issue_gh --remote "$remote" -- \
      issue comment "$n" $(_repo_args "$owner_repo") --body-file -
  )
}

# close_issue_completed <repo> <issue-num> <comment-text> [<owner/repo>] [<remote>]
# Close an issue as `completed` with a closing comment. The caller decides
# WHETHER to close; this is only the write (issue #446: epic-review.sh
# --close-on-met). Non-zero when gh refused.
close_issue_completed() {
  local repo="$1"
  local n="$2"
  local text="$3"
  local owner_repo="${4:-}"
  local remote="${5:-origin}"
  (
    cd "$repo"
    # shellcheck disable=SC2046
    _issue_gh --remote "$remote" -- \
      issue close "$n" $(_repo_args "$owner_repo") --reason completed --comment "$text"
  )
}

# build_marker <run-id> <issue-num> <iso-ts> [<round>]
# Emits an HTML comment marker on stdout that uniquely identifies an
# awaiting-answer situation comment. Invisible in rendered GitHub markdown.
# Used by α2 (answer-and-continue) to find the run a human reply belongs to;
# in α1 it is emitted in answerable situations as a harmless forward-marker.
build_marker() {
  local run_id="$1"
  local issue_num="$2"
  local ts="$3"
  local round="${4:-0}"
  printf '<!-- run-issues:awaiting-answer run=%s issue=%s ts=%s round=%s -->' \
    "$run_id" "$issue_num" "$ts" "$round"
}

# truncate_for_github <max-bytes>
# Reads stdin, writes stdout. If the input fits within max-bytes it is passed
# through unchanged. Otherwise the TAIL is kept (the decision line lives at the
# end: CYCLE_REVIEW_DECISION: / IMPLEMENTER_RESULT:) and the head is dropped,
# with a visible truncation notice prepended. The notice is included in the
# byte budget so the result (notice + tail) stays at or under max-bytes.
truncate_for_github() {
  local max_bytes="$1"
  local input
  input=$(cat)
  local in_bytes
  in_bytes=$(printf '%s' "$input" | wc -c | tr -d ' ')

  if [ "$in_bytes" -le "$max_bytes" ]; then
    printf '%s' "$input"
    return 0
  fi

  local notice='_(Tuloste typistetty — täysi loki run-kansiossa.)_'$'\n'
  local notice_bytes
  notice_bytes=$(printf '%s' "$notice" | wc -c | tr -d ' ')
  local tail_bytes=$(( max_bytes - notice_bytes ))
  [ "$tail_bytes" -lt 0 ] && tail_bytes=0

  printf '%s' "$notice"
  printf '%s' "$input" | tail -c "$tail_bytes"
}

# fetch_issue_json <repo-root> <N> [<owner/repo>] [<remote>]
# Prints the issue body + comments as a JSON object on stdout.
# Routed via _issue_gh so reads count against the App's rate limit (15k/h) when
# active and the remote is origin. Non-origin remotes bypass App mode (per-org
# App scope-out).
#
# `state` ("OPEN"/"CLOSED") is included so the poller's scan_blocked_answered
# (issue #57) can gate on an open issue from the SAME fetch it uses for the
# marker/answer detection — no extra network round-trip. Every other caller
# reads named fields (title/body/comments/…) and ignores the extra field.
fetch_issue_json() {
  local repo="$1"
  local n="$2"
  local owner_repo="${3:-}"
  local remote="${4:-origin}"
  (
    cd "$repo"
    # shellcheck disable=SC2046
    _issue_gh --remote "$remote" -- \
      issue view "$n" $(_repo_args "$owner_repo") --json title,body,labels,author,comments,state
  )
}

# ---------------------------------------------------------------------------
# Comment trust (issue #343)
# ---------------------------------------------------------------------------
# The agent runs without permission prompts, so every comment that reaches a
# prompt — or counts as a clarification reply — is an instruction channel. On a
# public repo anyone can comment. These helpers narrow that channel to authors
# with write access to the repo. The issue BODY is not filtered: adding the
# auto-run label already requires write access, so the labeller owns the body.
#
# Layering mirrors parse_marker/detect_answer vs fetch_issue_json: the network
# layer (issue_trusted_json) rewrites the issue JSON so .comments holds only
# trusted comments, and every pure consumer (issue_comments_block, parse_marker,
# detect_answer, extract_image_urls) reads that filtered file unchanged.
#
# Trust rule, fail-closed:
#   - GET repos/{owner}/{repo}/collaborators/<login>/permission → .permission
#     in {admin, maintain, write} = trusted; read/triage/none, 404, an error or
#     empty output = untrusted.
#   - App mode: the runner's own comments are authored by the App, which the
#     permission API reports as "none" — and `gh issue view` prints its login as
#     the bare app slug, WITHOUT the "[bot]" suffix (measured 2026-10-23). So the
#     App's comments are recognised by an exact login == app_slug match, the slug
#     read from the App's installation record. GitHub forbids an account login
#     that equals another owner's App name, so an outsider cannot take it.
#   - Personal-account mode needs no special case: the runner comments as the
#     maintainer, who has write access.
#
# Cache: one TSV per run (<login>\t<allow|deny>, plus "@app\t<slug>"), so each
# author costs at most one API call per run — also across poller ticks, which
# share the run-dir file (CLAUDE.md §5.4: cost is O(new authors), not
# O(comments)). Only DEFINITIVE answers are cached: an unreadable permission is
# untrusted for this call but retried on the next, so a transient error cannot
# silence a maintainer for the rest of the run.

_issue_trust_log() {
  if declare -F log >/dev/null 2>&1; then
    log "comment-trust: $*"
  else
    printf '[comment-trust %s] %s\n' "$(date -u +%FT%TZ)" "$*" >&2
  fi
}

# _issue_trust_cache_get <cache> <key> — print the cached value, or nothing.
_issue_trust_cache_get() {
  local cache="$1" key="$2"
  [ -n "$cache" ] && [ -f "$cache" ] || return 0
  awk -F '\t' -v k="$key" '$1 == k { v = $2 } END { if (v != "") print v }' "$cache" 2>/dev/null
}

_issue_trust_cache_put() {
  local cache="$1" key="$2" val="$3"
  [ -n "$cache" ] || return 0
  printf '%s\t%s\n' "$key" "$val" >> "$cache" 2>/dev/null || true
}

# _issue_app_login <repo-root> <remote> <cache> [<owner/repo>] — print the App's
# comment login (its slug) when App mode is active for <remote>, else nothing.
# Same routing rule as _issue_gh: non-origin remotes never use the App identity.
_issue_app_login() {
  local repo="$1" remote="$2" cache="$3" owner_repo="${4:-}"
  case "$remote" in ""|origin) ;; *) return 0 ;; esac
  declare -F gha_enabled >/dev/null 2>&1 || return 0
  gha_enabled 2>/dev/null || return 0
  local slug
  slug=$(_issue_trust_cache_get "$cache" "@app")
  if [ -n "$slug" ]; then
    printf '%s' "$slug"
    return 0
  fi
  if [ -z "$owner_repo" ] && declare -F resolve_remote_to_owner_repo >/dev/null 2>&1; then
    owner_repo=$(resolve_remote_to_owner_repo "$repo" origin 2>/dev/null || true)
  fi
  if [ -n "$owner_repo" ]; then
    slug=$(gha_repo_installation "$owner_repo" 2>/dev/null | jq -r '.app_slug // empty' 2>/dev/null || true)
  fi
  if [ -z "$slug" ]; then
    _issue_trust_log "WARNING: App mode is on but the App's login could not be resolved for ${owner_repo:-$repo} — the runner's own App comments are treated as untrusted"
    return 0
  fi
  _issue_trust_cache_put "$cache" "@app" "$slug"
  printf '%s' "$slug"
}

# issue_author_can_write <login> <repo-root> <remote> <cache> [<owner/repo>]
# rc 0 = trusted (write access), rc 1 = untrusted, rc 2 = unreadable (the
# permission call failed). Callers that only ask "trusted?" treat any non-zero
# as untrusted (fail-closed); a caller that must not mistake a transient failure
# for a definite "no" (epic_fetch_json) tells 1 and 2 apart.
issue_author_can_write() {
  local login="$1" repo="$2" remote="${3:-origin}" cache="${4:-}" owner_repo="${5:-}"
  # A GitHub login is alphanumerics and single hyphens. Anything else (a missing
  # author, "?") is untrusted and never reaches the URL path.
  case "$login" in
    ""|-*|*[!A-Za-z0-9-]*) return 1 ;;
  esac
  local cached
  cached=$(_issue_trust_cache_get "$cache" "$login")
  case "$cached" in
    allow) return 0 ;;
    deny)  return 1 ;;
  esac
  local path perm rc=0
  if [ -n "$owner_repo" ]; then
    path="repos/$owner_repo/collaborators/$login/permission"
  else
    path="repos/{owner}/{repo}/collaborators/$login/permission"
  fi
  perm=$(cd "$repo" 2>/dev/null && _issue_gh --remote "$remote" -- api "$path" --jq '.permission' 2>/dev/null) || rc=$?
  perm=$(printf '%s' "$perm" | tr -d '[:space:]')
  if [ "$rc" -ne 0 ] || [ -z "$perm" ]; then
    _issue_trust_log "WARNING: write access of @$login unreadable (rc=$rc) — their comments are left out (fail-closed). If every human comment is dropped, check that the gh identity can read collaborator permissions."
    return 2
  fi
  case "$perm" in
    admin|maintain|write)
      _issue_trust_cache_put "$cache" "$login" allow
      return 0 ;;
    *)
      _issue_trust_cache_put "$cache" "$login" deny
      return 1 ;;
  esac
}

# issue_trusted_json <in> <out> <repo-root> <remote> <cache> [<owner/repo>]
# Writes <in> to <out> with .comments narrowed to trusted authors and
# .omitted_untrusted_comments set to how many were dropped. <in> may equal
# <out>; re-filtering an already filtered file is idempotent (the count is
# carried forward). Title, body, labels and state are untouched. rc 1 when
# <in> is not readable JSON (then <out> is not written).
issue_trusted_json() {
  local in="$1" out="$2" repo="$3" remote="${4:-origin}" cache="${5:-}" owner_repo="${6:-}"
  jq -e 'type == "object"' "$in" >/dev/null 2>&1 || return 1
  local app_login logins login trusted=""
  app_login=$(_issue_app_login "$repo" "$remote" "$cache" "$owner_repo")
  # Unique authors, each resolved once per call (cache or one API request).
  logins=$(jq -r '[.comments[]? | .author.login // ""] | unique | .[]' "$in" 2>/dev/null)
  while IFS= read -r login; do
    [ -n "$login" ] || continue
    if [ -n "$app_login" ] && [ "$login" = "$app_login" ]; then
      trusted="$trusted$login"$'\n'
    elif issue_author_can_write "$login" "$repo" "$remote" "$cache" "$owner_repo"; then
      trusted="$trusted$login"$'\n'
    fi
  done <<EOF
$logins
EOF
  local tmp
  tmp=$(mktemp "${out}.XXXXXX") || return 1
  if ! jq --arg t "$trusted" '
      ($t | split("\n") | map(select(. != ""))) as $ok
      | ([.comments[]?] | length) as $before
      | .comments = [ .comments[]? | select((.author.login // "") as $l | $ok | index($l) != null) ]
      | .omitted_untrusted_comments = ((.omitted_untrusted_comments // 0) + ($before - (.comments | length)))
    ' "$in" > "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$out"
}

# issue_comments_block <issue-json-file> — the ONE formatter for the comment
# section of a prompt (formerly four copies of the same jq in orchestrate.sh).
# Reads a file filtered by issue_trusted_json and appends a single line saying
# how many comments were left out and why — never their text or authors.
issue_comments_block() {
  local f="$1"
  jq -r '
    ([.comments[]? | "--- @\(.author.login // "?") @ \(.createdAt // "?")\n\(.body)"] | join("\n\n")) as $c
    | (.omitted_untrusted_comments // 0) as $n
    | if $n > 0 then
        ([$c, "_(\($n) kommenttia jätettiin pois: kirjoittajalla ei ole kirjoitusoikeutta repoon.)_"]
         | map(select(. != "")) | join("\n\n"))
      else $c end
  ' "$f"
}

# Run-path labels: the issue author's classification of how much ceremony a run
# gets (skills/claude-issue-runner "Ajopolku"). Neither is a pickup condition.
# shellcheck disable=SC2034  # read by orchestrate.sh, not by this file
RUN_PATH_LIGHT_LABEL="light-run"
# shellcheck disable=SC2034
RUN_PATH_HEAVY_LABEL="heavy-run"

# issue_json_has_label <issue-json-file> <label> — exit 0 when the cached issue
# payload carries <label>, 1 otherwise (also for a missing/unreadable file). The
# ONE label reader for run-path decisions, so light-run and heavy-run cannot be
# read two different ways.
issue_json_has_label() {
  local f="$1" want="$2"
  [ -f "$f" ] || return 1
  jq -e --arg w "$want" '[.labels[]?.name] | index($w) != null' "$f" >/dev/null 2>&1
}

# issue_run_path <issue-json-file> — echo "heavy", "light" or "standard".
# heavy-run wins when both labels are present: the stricter path is the safe
# reading of a contradictory classification.
issue_run_path() {
  local f="$1"
  if issue_json_has_label "$f" "$RUN_PATH_HEAVY_LABEL"; then
    echo heavy
  elif issue_json_has_label "$f" "$RUN_PATH_LIGHT_LABEL"; then
    echo light
  else
    echo standard
  fi
}

# parse_marker <issue-json-file>
# Scans the issue comments for the NEWEST `run-issues:awaiting-answer` marker
# and prints "ts=<ISO> round=<n> run=<id>" on stdout, or nothing if absent.
# "Newest" is decided by the marker's own ts= field, which the orchestrator
# sets from _state_now (%FT%TZ) — so a string sort is a chronological sort
# (see tests/test-answer-detection.sh for why string comparison is valid).
# A comment may carry the marker anywhere in its body; we match the HTML
# comment with a regex and capture its ts/round/run attributes.
parse_marker() {
  local fixture="$1"
  jq -r '
    [ .comments[]?
      | .body
      | capture("<!-- run-issues:awaiting-answer run=(?<run>[^ ]+) issue=[^ ]+ ts=(?<ts>[^ ]+) round=(?<round>[^ ]+) -->"; "g")
    ]
    | sort_by(.ts)
    | last
    | if . == null then empty else "ts=\(.ts) round=\(.round) run=\(.run)" end
  ' "$fixture"
}

# detect_answer <issue-json-file> <marker-ts>
# Prints the body of the NEWEST comment created strictly after <marker-ts>
# that is NOT itself a run-issues bot comment (body does not contain the
# "run-issues:" token). Empty output means "no human reply yet".
#
# The marker timestamp is the boundary; the author's write access is an extra
# condition enforced upstream: callers pass a file filtered by
# issue_trusted_json, so an untrusted reply never appears here and a forged
# marker never moves the boundary (parse_marker reads the same file). The
# "run-issues:" body check stays because in personal-account mode the runner
# and the human share one account. The reply body is capped to keep the
# downstream cycle-review prompt bounded.
detect_answer() {
  local fixture="$1"
  local marker_ts="$2"
  local max_chars="${3:-8000}"
  jq -r --arg ts "$marker_ts" --argjson max "$max_chars" '
    [ .comments[]?
      | select(.createdAt > $ts)
      | select((.body | contains("run-issues:")) | not)
    ]
    | sort_by(.createdAt)
    | last
    | if . == null then empty else (.body[0:$max]) end
  ' "$fixture"
}

# issue_acceptance_criteria <body> — the ONE acceptance-criteria parser: the
# epic review (lib/epic-review.sh) and the CI-repair prompt (pr-watch.sh) both
# read criteria through it. Prints the lines under the first markdown heading
# naming "Hyväksyntäkriteerit", "Hyväksymiskriteerit" or "Acceptance criteria"
# (case-insensitive), up to the next heading of the same or a higher level.
# Headings inside code fences do not end the section. Leading/trailing blank
# lines are trimmed. Empty output = no criteria.
issue_acceptance_criteria() {
  printf '%s\n' "$1" | tr -d '\r' | awk '
    function hlevel(s,   n) { n = match(s, /^#+[ \t]/); return n ? RLENGTH - 1 : 0 }
    /^[ \t]*(```|~~~)/ { fence = !fence }
    {
      lvl = fence ? 0 : hlevel($0)
      if (!found) {
        if (lvl > 0) {
          l = tolower($0)
          if (index(l, "hyväksyntäkriteerit") || index(l, "hyväksymiskriteerit") || index(l, "acceptance criteria")) {
            found = 1; want = lvl
          }
        }
        next
      }
      if (lvl > 0 && lvl <= want) exit
      buf[++n] = $0
    }
    END {
      first = 1; last = n
      while (first <= last && buf[first] ~ /^[ \t]*$/) first++
      while (last >= first && buf[last] ~ /^[ \t]*$/) last--
      for (i = first; i <= last; i++) print buf[i]
    }'
}
