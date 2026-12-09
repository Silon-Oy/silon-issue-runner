#!/usr/bin/env bash
# lib/epic.sh — epic-level auto-run automation for /run-issues (issue #81).
#
# An epic is a GitHub issue carrying the `epic` label that COLLECTS runnable
# sub-issues; it is never itself runnable (orchestrate.sh's S2c gate and the
# pickup search's `-label:epic` keep it out of execution). This module is the
# thin layer ON TOP of the existing dependency-run (pickup, locks, S2b, PR
# watcher): it does not run children itself, it PREPARES them so the normal
# poller picks them up (docs/epic-orchestration.md §6).
#
# Three responsibilities, all idempotent because the poller repeats them every
# tick:
#
#   1. PROPAGATE the run labels (auto-run + whatever the watchlist requires) to
#      the epic's OPEN children that lack them. "auto-run on an epic" means
#      "run this epic" = "label the children and let the poller run the chain
#      under S2b's ordering" (§3). Monotonic add: a child is never de-labelled,
#      and a human opts a child out with `wip` (§3.3, avoin päätös D).
#
#   2. ESCALATE to the epic when a child stalls: a child that has earned the
#      needs-human label gets a ONE-TIME situation comment on the EPIC naming it,
#      so the epic's reader sees the chain is partly stuck without opening every
#      child (§4.2). Once-per-child via a hidden marker in the epic's comments —
#      the same suppression idiom as #65's SKIP_CLOSED (read the recorded state,
#      do not repeat).
#
#   3. ANNOUNCE completion: when every child is closed, the epic gets a summary
#      comment listing the children (and their PRs, best-effort) plus an
#      `epic-complete` label — ONCE.
#
#   4. CLOSE a complete epic, or turn its review findings into children, by the
#      ONE close rule of lib/epic-close.sh (issue #546, default on; off with
#      RUN_ISSUES_EPIC_AUTO_CLOSE=0 or the epic's epic-keep-open label). This
#      replaced decision F (§4.1), where the close was always a human's.
#
#   5. NAME a complete, not-yet-reviewed epic in EPIC_REVIEW_DUE when
#      RUN_ISSUES_EPIC_AUTO_REVIEW=1 (issue #446). The poller starts epic-review.sh
#      for it.
#
# Only functions are defined here — no work at source time — so it is safe to
# source from the poller (which already has issue.sh / labels.sh loaded) and
# from tests in isolation. It pulls in its own deps so a lone caller needs this
# file alone.

set -euo pipefail

_EPIC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# list_epic_children / is_epic / fetch_issue_json / comment_issue live here.
# shellcheck source=issue.sh
. "$_EPIC_DIR/issue.sh"
# labels_add / labels_ensure — REST label writes (no read:project scope needed).
# shellcheck source=labels.sh
. "$_EPIC_DIR/labels.sh"
# poller_merge_label / EPIC_MANUAL_MERGE_LABEL (issue #284) — the merge label name
# (resolved from PR_WATCH_MERGE_LABEL in ONE shared place) and its epic opt-out.
# Pure function-only file: sourcing it here is idempotent with the pollers /
# run-epic that already source it.
# shellcheck source=poller-config.sh
. "$_EPIC_DIR/poller-config.sh"
# runner_closed_prs_window / runner_prs_for_issue_in / prs_closing_issue_in /
# merged_prs_of_closing_commit — the fallback PR sources of _epic_child_pr_refs
# (issues #503, #555). Function-only, no dependencies.
# shellcheck source=runner-pr.sh
. "$_EPIC_DIR/runner-pr.sh"

# shellcheck source=sha256.sh
. "$_EPIC_DIR/sha256.sh"
# epic_auto_close_decision / epic_auto_close_apply (issue #546) — the close rule
# of a complete epic and its writes. Function-only.
# shellcheck source=epic-close.sh
. "$_EPIC_DIR/epic-close.sh"

# The epic review markers (epic-review.sh). ONE definition: the review writes
# them and the round decision (epic_review_round_state) reads them for both the
# poller's eligibility predicate (_epic_review_due) and the script's own gate,
# so the two cannot disagree about whether a review round is due (#446, #507).
#
# EPIC_REVIEW_MARKER is the legacy un-numbered marker (before #507). It is still
# READ: a comment carrying it counts as round 1, its result taken from the
# comment heading and its child set unknown. New rounds are written with
# epic_review_marker:
#   <!-- run-issues:epic-review round=<N> result=<findings|criteria_met> children=<fp> -->
# EPIC_REVIEW_CAP_PREFIX opens the once-per-round "round cap reached" note:
#   <!-- run-issues:epic-review-cap round=<N> -->
EPIC_REVIEW_MARKER="<!-- run-issues:epic-review -->"
EPIC_REVIEW_CAP_PREFIX="<!-- run-issues:epic-review-cap"
# The heading a findings review comment carries; the legacy marker's result is
# read from it.
EPIC_REVIEW_FINDINGS_HEADING="Epicin katselmus: löydöksiä"
# The numbered marker's opening, for readers that look up ONE round's comment
# (lib/epic-close.sh): `<prefix><N> result=…`.
EPIC_REVIEW_ROUND_PREFIX="<!-- run-issues:epic-review round="

# _epic_log <message> — best-effort logger, same spirit as run-terminate.sh's
# _run_terminate_log. orchestrate.sh/poller callers with a log() function get it;
# pollers set $LOG; a bare caller (test / terminal) falls back to stderr so a
# line is never silently dropped.
_epic_log() {
  if declare -F log >/dev/null 2>&1; then
    log "epic: $*"
  elif [ -n "${LOG:-}" ]; then
    printf '%s epic: %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG"
  else
    printf '%s epic: %s\n' "$(date -u +%FT%TZ)" "$*" >&2
  fi
}

# epic_list_open <repo-root> <labels-csv> [<owner/repo>] [<remote>]
# Prints the issue number of every OPEN epic that carries the run labels, one per
# line. The epic must carry the run labels (typically auto-run) for us to touch
# it: that is the "run this epic" propagation signal (§3.1). No reservation filter
# (neither the old `no:assignee` nor `-label:auto-claimed`) — an epic is never
# assigned or auto-claimed by the automation, and a human assignee must not stop
# propagation.
#
# REST rather than `gh issue list --search` (issue #133): a filtered `gh issue
# list` routes through GitHub's GraphQL search connection, which was blocked for
# 27 hours while REST answered normally. REST ANDs the `labels=` list exactly
# like the separate `label:"x"` search terms did (measured: labels=auto-run,epic
# returned 0 while labels=auto-run returned 5), so `epic` plus the run labels is
# a faithful translation. Pull requests are excluded because REST's /issues
# endpoint returns them too.
#
# The read routes through _issue_gh (issue #127): this is a per-tick LIST scan
# run by the poller for every watched repo, so — like pick_oldest_candidate — its
# volume belongs on the App's rate limit, not the maintainer's personal one.
# App identity does not change which epics it returns; it decides whose quota
# pays. Without App wiring, or on a non-origin remote, _issue_gh is a
# pass-through to bare gh.
epic_list_open() {
  local repo="$1"
  local labels_csv="${2:-}"
  local owner_repo="${3:-}"
  local remote="${4:-}"
  local want
  # `epic` is a FIXED name, not configurable (docs/epic-orchestration.md §6),
  # so it is a literal here — only the run labels come from the watchlist.
  want="$(_labels_query_csv "$labels_csv" "epic")"
  (
    cd "$repo" || exit 1
    _issue_gh --remote "$remote" -- api "$(_rest_issues_path "$owner_repo" "labels=${want}&state=open&sort=created&direction=asc&per_page=100")" \
      --jq '.[] | select(.pull_request == null) | .number' \
      2>>"${RUN_ISSUES_GH_ERR:-/dev/null}"
  ) || true
}

# _epic_parse_child_line <tsv-line> — split one list_epic_children line
#   <number>\t<state>\t<labels-csv>\t<owner/repo>\t<title>
# into the globals REPLY_NUM / REPLY_STATE / REPLY_LABELS / REPLY_REPO /
# REPLY_TITLE, PRESERVING an empty labels column. `IFS=$'\t' read -r a b c d e`
# cannot be used here: tab is an IFS-whitespace character, so a run of two tabs
# (the empty labels column of an unlabelled child) collapses to one, shifting
# every later column left and blanking the title. Splitting by hand keeps every
# column. REPLY_REPO (issue #92) is the child's home owner/repo so propagation,
# escalation and completion target the right repo for a cross-repo child.
_epic_parse_child_line() {
  local line="$1" rest
  REPLY_NUM="${line%%$'\t'*}";    rest="${line#*$'\t'}"
  REPLY_STATE="${rest%%$'\t'*}";  rest="${rest#*$'\t'}"
  REPLY_LABELS="${rest%%$'\t'*}"; rest="${rest#*$'\t'}"
  REPLY_REPO="${rest%%$'\t'*}"
  REPLY_TITLE="${rest#*$'\t'}"
}

# _epic_csv_has <csv> <needle> — 0 if the comma-separated list contains the exact
# element, 1 otherwise. Empty csv never matches.
_epic_csv_has() {
  local csv="$1" needle="$2" item
  [ -n "$csv" ] || return 1
  local IFS=','
  for item in $csv; do
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}

# _epic_missing_labels <have-csv> <want-csv> — prints the comma-separated subset
# of want-csv that is NOT present in have-csv. An empty have-csv (fallback child
# whose labels are unknown) yields the full want-csv.
_epic_missing_labels() {
  local have="$1" want="$2" item first=1 out=""
  local IFS=','
  for item in $want; do
    [ -n "$item" ] || continue
    if ! _epic_csv_has "$have" "$item"; then
      if [ "$first" = 1 ]; then out="$item"; first=0; else out="$out,$item"; fi
    fi
  done
  printf '%s' "$out"
}

# _epic_effective_merge_label <epic-labels-csv> — the merge label to ride along
# with the run labels for THIS epic's children (issue #284), or the empty string
# when the epic opts out with manual-merge. The name is resolved from the ONE
# shared resolver (poller_merge_label), so "auto-merge" is never hardcoded here;
# per-CHILD opt-out (a child carrying manual-merge) is applied later, inside
# _epic_propagate_child, because only there is the child's own label set in scope.
_epic_effective_merge_label() {
  if _epic_csv_has "$1" "$EPIC_MANUAL_MERGE_LABEL"; then
    printf ''
  else
    poller_merge_label
  fi
}

# _epic_child_ref <child-repo> <epic-repo> <child-N> — the human-facing reference
# for a child (issue #92): `owner/repo#N` when the child lives in a DIFFERENT repo
# than the epic, plain `#N` when same-repo (or when either repo is unknown, so the
# origin-mode path keeps its historic `#N` form). Comments and reports use this so
# a cross-repo child is unambiguous.
_epic_child_ref() {
  local child_repo="$1" epic_repo="$2" num="$3"
  if [ -n "$child_repo" ] && [ -n "$epic_repo" ] && [ "$child_repo" != "$epic_repo" ]; then
    printf '%s#%s' "$child_repo" "$num"
  else
    printf '#%s' "$num"
  fi
}

# _epic_attn_marker <child-repo> <epic-repo> <child-N> — the hidden once-per-child
# escalation marker. A same-repo child keeps the historic `child=<N>` form so
# markers written before issue #92 are still recognised (no re-escalation on
# upgrade); a cross-repo child gets a repo-qualified `child=<owner/repo>#<N>` key
# so two repos sharing an issue number do not cancel each other's escalations.
_epic_attn_marker() {
  local child_repo="$1" epic_repo="$2" num="$3"
  if [ -n "$child_repo" ] && [ -n "$epic_repo" ] && [ "$child_repo" != "$epic_repo" ]; then
    printf '<!-- run-issues:epic-attention child=%s#%s -->' "$child_repo" "$num"
  else
    printf '<!-- run-issues:epic-attention child=%s -->' "$num"
  fi
}

# _epic_propagate_child <epic-N> <child-owner/repo> <child-N> <child-labels-csv> <run-labels-csv> [<merge-label>]
# The SINGLE run-label propagation decision for one child, shared by the poller's
# epic_process_one and run-epic.sh (#82, AC4: `grep` must not find two label-
# propagation implementations). Best-effort, always returns 0.
#
# The labels are written to the CHILD's OWN repo (issue #92), not the epic's — for
# a same-repo child that is the epic's repo, for a cross-repo child its home repo.
# The repo travels in list_epic_children's TSV, so every caller passes REPLY_REPO
# here. NOTE (issue #92 edge): a cross-repo child in another ORG is written with a
# GitHub App token minted for the epic's org, which lacks scope there — the write
# then fails VISIBLY (logged), never silently, and personal-identity callers write
# with the personal token instead. Cross-org App auth is scope-out.
#
# It assumes the child is OPEN (closed children are dropped by the callers before
# they get here — closed is not "skip propagation", it is "already done" and the
# poller must still count it). It skips a `wip` child (§3.3 human opt-out) and
# adds only the run labels the child is MISSING (idempotent via _epic_missing_labels;
# labels_add is itself additive). Diagnostics go to the epic log, never stdout, so
# a poller that redirects epic_process_one's stdout to its logfile stays clean.
#
# The optional <merge-label> (issue #284) rides along with the run labels so the
# child carries it at pickup time and orchestrate.sh's propagate_pr_labels moves it
# onto the PR at open time. The caller passes it EMPTY when the epic opts out
# (manual-merge on the epic); this function additionally drops it for THIS child
# when the child carries manual-merge. Either opt-out suppresses only the merge
# label — the child still gets the run labels, so it still runs, just without
# auto-merge (unlike wip, which parks the child entirely).
_epic_propagate_child() {
  local epic="$1" child_repo="$2" num="$3" child_labels="$4" labels_csv="$5" merge_label="${6:-}"
  if _epic_csv_has "$child_labels" "wip"; then
    _epic_log "epic #$epic: child #$num is wip — skipping propagation"
    return 0
  fi
  local want="$labels_csv"
  if [ -n "$merge_label" ] && ! _epic_csv_has "$child_labels" "$EPIC_MANUAL_MERGE_LABEL"; then
    want="${want:+$want,}$merge_label"
  fi
  local missing
  missing=$(_epic_missing_labels "$child_labels" "$want")
  if [ -n "$missing" ]; then
    if labels_add "$child_repo" "$num" "$missing" 2>&1 | while IFS= read -r _l; do _epic_log "$_l"; done; then :; fi
    _epic_log "epic #$epic: propagated [$missing] to child ${child_repo}#$num"
  fi
  return 0
}

# propagate_run_labels <repo-root> <epic-N> <run-labels-csv> [<owner/repo>] [<merge-label>]
# Resolve the epic's children (the canonical native → task-list resolver) and
# propagate the run labels to every OPEN child through _epic_propagate_child. This
# is the shared apply path M4 (docs/epic-orchestration.md §6.2) that /run-epic
# calls at its write step: the poller's per-tick epic_process_one and the one-shot
# command therefore share ONE propagation implementation (AC4). Best-effort and
# idempotent — always returns 0; an unreadable child graph logs and does nothing
# (fail-closed: a false "propagated" would be worse than waiting a tick).
#
# <merge-label> (issue #284) is passed through to every child; the caller resolves
# it (poller_merge_label, or empty when the epic opts out with manual-merge — the
# epic-level decision, which the caller has the epic labels to make).
propagate_run_labels() {
  local repo="$1" epic="$2" labels_csv="${3:-}" owner_repo="${4:-}" merge_label="${5:-}"
  local children rc=0
  children=$(list_epic_children "$repo" "$epic" "$owner_repo") || rc=$?
  if [ "$rc" -ne 0 ]; then
    _epic_log "epic #$epic: children unreadable (rc=$rc) — cannot propagate"
    return 0
  fi
  local line num state child_labels child_repo
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    _epic_parse_child_line "$line"
    num="$REPLY_NUM"; state="$REPLY_STATE"; child_labels="$REPLY_LABELS"; child_repo="$REPLY_REPO"
    [ -n "$num" ] || continue
    [ "$state" = "closed" ] && continue
    # Target the CHILD's own repo (issue #92): a same-repo child resolves to the
    # epic's repo, a cross-repo child to its home repo. Fall back to the epic's
    # owner/repo when the resolver could not name it (origin-mode cwd inference).
    [ -n "$child_repo" ] || child_repo="$owner_repo"
    _epic_propagate_child "$epic" "$child_repo" "$num" "$child_labels" "$labels_csv" "$merge_label"
  done <<EOF
$children
EOF
  return 0
}

# _epic_issue_has_comment_marker <issue-json-file> <marker> — 0 if any comment
# body contains the literal marker string. Used for the per-child attention and
# the completion once-guards (the marker lives in GitHub itself, so idempotency
# survives across ticks and hosts without a local state file).
_epic_issue_has_comment_marker() {
  local file="$1" marker="$2"
  jq -e --arg m "$marker" 'any(.comments[]?; (.body // "") | contains($m))' "$file" >/dev/null 2>&1
}

# _epic_labels_have <issue-json-file> <label> — 0 if the issue carries the label.
_epic_labels_have() {
  local file="$1" label="$2"
  jq -e --arg l "$label" 'any(.labels[]?; (.name // "") == $l)' "$file" >/dev/null 2>&1
}

# _epic_child_pr_refs <repo-root> <child-N> [<owner/repo>] — print the PR
# references (`#<n>`) that delivered the child, space-separated, or nothing.
# The ONE choice of source (issue #503), used by the completion summary and the
# epic review alike:
#
#   1. GitHub's link: GraphQL closedByPullRequestsReferences (first 5 PRs).
#   2. When that is empty and the child is closed: ONE closed-PR listing
#      (runner_closed_prs_window), back to 24 h before the child's closed_at,
#      filtered first by the runner's own record — merged runner PRs whose head
#      branch belongs to the child (runner_prs_for_issue_in, #503). This covers
#      a child the PR watcher's fallback close shut (maybe_close_linked_issue).
#   3. When that is empty: the SAME listing filtered by a closing keyword for
#      the child in a merged PR's description (prs_closing_issue_in, #555) —
#      a rebase-merged human PR GitHub never linked. No extra call.
#   4. When that is empty: the merged PRs of the commit that closed the child
#      (closed event's commit_id -> commits/{sha}/pulls,
#      merged_prs_of_closing_commit, #555). Two calls, so last.
#
#   Each later source is asked only when the earlier ones were empty. The
#   sources are GitHub, not a run dir's state.jsonl, so they hold on another
#   machine and after archiving. An open child gets no fallback — it is not
#   expected to have a delivering PR yet.
#
# Returns 0 on a good read — including "no PRs" (empty output) — and 1 when any
# read failed or a fallback listing may be cut short, so "no PR" and
# "unreadable" stay distinguishable. Best-effort is the CALLER's choice: the
# completion summary swallows the failure (`|| prs=""`), the epic review
# (lib/epic-review.sh, issue #272) is fail-closed on it.
_epic_child_pr_refs() {
  local repo="$1" child="$2" owner_repo="${3:-}"
  local o r
  if [ -n "$owner_repo" ]; then
    o="${owner_repo%%/*}"; r="${owner_repo##*/}"
  else
    local nwo
    nwo=$(cd "$repo" && gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null) || return 1
    [ -n "$nwo" ] || return 1
    o="${nwo%%/*}"; r="${nwo##*/}"
  fi
  local q='query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){issue(number:$n){closedByPullRequestsReferences(first:5,includeClosedPrs:true){nodes{number}}}}}'
  local linked
  linked=$( cd "$repo" && gh api graphql -f query="$q" -F o="$o" -F r="$r" -F n="$child" \
      --jq '[.data.repository.issue.closedByPullRequestsReferences.nodes[]?.number | "#\(.)"] | join(" ")' 2>/dev/null ) || return 1
  if [ -n "$linked" ]; then printf '%s\n' "$linked"; return 0; fi

  # Fallback: only a closed child, windowed from its closed_at (a PR's
  # updated_at is never older than its merge, and the merge precedes the close).
  local since
  since=$( cd "$repo" && gh api "repos/$o/$r/issues/$child" \
      --jq 'if .state == "closed" and (.closed_at // "") != ""
            then (.closed_at | fromdateiso8601 - 86400 | todateiso8601) else "" end' 2>/dev/null ) || return 1
  [ -n "$since" ] || return 0
  local errf listing rc=0 refs=""
  errf=$(mktemp "${TMPDIR:-/tmp}/epic-pr-refs.XXXXXX") || return 1
  listing=$(mktemp "${TMPDIR:-/tmp}/epic-pr-listing.XXXXXX") || { rm -f "$errf"; return 1; }
  ( cd "$repo" && runner_closed_prs_window gh "$o/$r" "$since" 5 "$listing" "$errf" ) || rc=$?
  if [ "$rc" -eq 0 ]; then
    refs=$(runner_prs_for_issue_in "$listing" "$child") || rc=1
  fi
  if [ "$rc" -eq 0 ] && [ -z "$refs" ]; then
    refs=$(prs_closing_issue_in "$listing" "$o/$r" "$child") || rc=1
  fi
  if [ "$rc" -eq 0 ] && [ -z "$refs" ]; then
    refs=$( cd "$repo" && merged_prs_of_closing_commit gh "$o/$r" "$child" "$errf" ) || rc=1
  fi
  rm -f "$errf" "$listing"
  [ "$rc" -eq 0 ] || return 1
  [ -n "$refs" ] && printf '%s\n' "$refs"
  return 0
}

# epic_process_one <repo-root> <epic-N> <labels-csv> [<owner/repo>] [<remote>]
# Runs all three responsibilities for one epic. Always returns 0 — a single
# epic's GitHub hiccup must never abort the poller's tick; every write is
# best-effort and every read failure degrades to skipping just that step.
epic_process_one() {
  local repo="$1"
  local epic="$2"
  local labels_csv="${3:-}"
  local owner_repo="${4:-}"
  local remote="${5:-origin}"

  # Resolve the child set once (the canonical native → fallback resolver, shared
  # with Ohjaamo's view). rc 2 = unreadable: skip this epic this tick rather than
  # act on a half-read graph (a false "complete" would be worse than waiting).
  local children rc=0
  children=$(list_epic_children "$repo" "$epic" "$owner_repo") || rc=$?
  if [ "$rc" -ne 0 ]; then
    _epic_log "epic #$epic: children unreadable (rc=$rc) — skipping this tick"
    return 0
  fi
  if [ -z "$children" ]; then
    _epic_log "epic #$epic: no children resolved — nothing to do"
    return 0
  fi

  # Fetch the epic once for the label + comment guards and the summary title.
  local epic_json
  epic_json=$(mktemp -t epic-json.XXXXXX)
  # shellcheck disable=SC2064
  trap "rm -f '$epic_json'" RETURN
  if ! epic_fetch_json "$repo" "$epic" "$owner_repo" "$remote" > "$epic_json" 2>/dev/null; then
    _epic_log "epic #$epic: could not fetch epic issue — skipping this tick"
    return 0
  fi
  local epic_title
  epic_title=$(jq -r '.title // ""' "$epic_json" 2>/dev/null || echo "")

  # The merge label to propagate to this epic's children (issue #284): resolved
  # from the ONE shared resolver, or empty when the epic carries manual-merge. The
  # decision is made once per epic here (where the epic's labels are in scope) and
  # passed to every _epic_propagate_child; per-child manual-merge is applied there.
  local epic_labels_csv merge_label
  epic_labels_csv=$(jq -r '[.labels[]?.name] | join(",")' "$epic_json" 2>/dev/null || echo "")
  merge_label="$(_epic_effective_merge_label "$epic_labels_csv")"

  local total=0 closed=0
  local num state child_labels child_repo title line child_ref
  # 1. PROPAGATION + 2. ESCALATION, per child.
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    _epic_parse_child_line "$line"
    num="$REPLY_NUM"; state="$REPLY_STATE"; child_labels="$REPLY_LABELS"
    child_repo="$REPLY_REPO"; title="$REPLY_TITLE"
    [ -n "$num" ] || continue
    # The child's home repo (issue #92); origin-mode fallback children may carry
    # no repo → the epic's repo. child_ref names it for humans: `owner/repo#N`
    # for a cross-repo child, plain `#N` for a same-repo one.
    [ -n "$child_repo" ] || child_repo="$owner_repo"
    child_ref="$(_epic_child_ref "$child_repo" "$owner_repo" "$num")"
    total=$((total + 1))
    if [ "$state" = "closed" ]; then
      closed=$((closed + 1))
      continue  # closed children are already done — never labelled or escalated
    fi

    # --- opt-out: a human parks a child with `wip` (§3.3). Detectable only on
    # the native path (fallback children carry no label data); that is fine —
    # the realistic epics use native sub-issues. A wip child skips BOTH
    # propagation and escalation (it is a deliberate human hold).
    if _epic_csv_has "$child_labels" "wip"; then
      _epic_log "epic #$epic: child $child_ref is wip — skipping"
      continue
    fi

    # --- propagate the run labels the child is missing (idempotent). This goes
    # through the SINGLE propagation primitive shared with run-epic.sh (#82,
    # AC4: no second label-propagation implementation). It targets the CHILD's
    # own repo (issue #92) and carries the merge label (issue #284) unless opted
    # out on the epic (merge_label empty) or on this child (manual-merge).
    _epic_propagate_child "$epic" "$child_repo" "$num" "$child_labels" "$labels_csv" "$merge_label"

    # --- escalate a stalled child to the epic, once per child. The marker is
    # repo-qualified for a cross-repo child (edge #92: two repos may share an
    # issue number and must not cancel each other's escalations); a same-repo
    # child keeps the historic `child=<N>` marker for backward compatibility.
    if _epic_csv_has "$child_labels" "needs-human"; then
      local attn_marker
      attn_marker="$(_epic_attn_marker "$child_repo" "$owner_repo" "$num")"
      if _epic_issue_has_comment_marker "$epic_json" "$attn_marker"; then
        : # already escalated for this child — stay silent (SKIP_CLOSED idiom)
      else
        _epic_escalate_child "$repo" "$epic" "$num" "$child_ref" "$title" "$owner_repo" "$remote" "$attn_marker"
      fi
    fi
  done <<EOF
$children
EOF

  # 3a. A HALF-DONE FINDINGS CONVERSION (issue #546) is finished at once, even
  # though its first children are open: the check reads only the epic and child
  # list already in hand, so an epic without one costs nothing more.
  if [ "$total" -gt "$closed" ]; then
    local open_fp
    open_fp="$(epic_review_children_fp "$children")"
    if epic_auto_close_convert_pending "$epic" "$epic_json" "$children" "$open_fp"; then
      if epic_auto_close_apply "$repo" "$epic" "$owner_repo" "$remote" "$epic_json" \
           "$(epic_auto_close_decision "$epic_json" "$open_fp" 0)"; then :; fi
    fi
  fi

  # 3. COMPLETION — every child closed, at least one child, announced once.
  if [ "$total" -gt 0 ] && [ "$closed" -eq "$total" ]; then
    local complete_marker="<!-- run-issues:epic-complete -->"
    local announced_now=0 children_fp dec
    children_fp="$(epic_review_children_fp "$children")"
    if _epic_labels_have "$epic_json" "epic-complete" \
       || _epic_issue_has_comment_marker "$epic_json" "$complete_marker"; then
      : # already announced — do not repeat
    else
      _epic_announce_complete "$repo" "$epic" "$epic_title" "$children" "$owner_repo" "$remote" "$complete_marker" "$epic_labels_csv" "$children_fp"
      announced_now=1
    fi
    # 4. AUTOMATIC CLOSE (issue #546, default on): the ONE close rule
    # (epic_auto_close_decision) on the epic read this tick. Findings with
    # rounds left become children (any epic, supervised too — the conversion is
    # not a close); a close is applied here unless the epic is supervised, whose
    # sulje_epic applies the same rule as the supervision's action. An epic
    # acted on this tick is not named for review.
    dec="$(epic_auto_close_decision "$epic_json" "$children_fp" "$announced_now")"
    case "$dec" in
      "wait first_tick"*)
        # Condition c's first tick for THIS child set: record it (the
        # announcement carries it when it was posted this tick). The marker is
        # bound to the child-set fingerprint, so a child added after an earlier
        # completion needs two ticks again — epic-complete is never removed.
        if [ "$announced_now" != "1" ] && [ -n "$children_fp" ] \
           && [ "${RUN_ISSUES_EPIC_AUTO_REVIEW:-0}" != "1" ] \
           && ! _epic_issue_has_comment_marker "$epic_json" "$(epic_all_closed_marker "$children_fp")"; then
          comment_issue "$repo" "$epic" "$(epic_all_closed_marker "$children_fp")
Epicin kaikki alaissueet ovat kiinni. Jos ne ovat yhä kiinni seuraavalla tarkistuksella, runner sulkee epicin." \
            "$owner_repo" "$remote" >/dev/null 2>&1 || true
          _epic_log "epic #$epic: every child closed for child set $children_fp — the close follows on the next tick"
        fi ;;
      convert*)
        if epic_auto_close_apply "$repo" "$epic" "$owner_repo" "$remote" "$epic_json" "$dec"; then :; fi
        return 0 ;;
      close*)
        if _epic_close_by_supervision "$epic_labels_csv"; then
          _epic_log "epic #$epic: close due ($dec) — left to the supervision's sulje_epic"
        else
          if epic_auto_close_apply "$repo" "$epic" "$owner_repo" "$remote" "$epic_json" "$dec"; then :; fi
          return 0
        fi ;;
    esac
    # 5. REVIEW DUE (opt-in, issue #446): only NAME the epic; the poller starts
    # the review detached (epic-review.sh in tmux), at most one per tick. Running
    # it here would block the tick for the agent call and run it without the
    # machine env file the poller never reads (CLAUDE.md §8).
    if _epic_review_due "$epic_json" "$announced_now" "$children_fp"; then
      EPIC_REVIEW_DUE="${EPIC_REVIEW_DUE:+$EPIC_REVIEW_DUE }$epic"
      _epic_log "epic #$epic: complete and a review round (or its cap note) is due — review due"
    fi
  fi

  return 0
}

# _epic_close_by_supervision <epic-labels-csv> — 0 when the epic's close belongs
# to the supervision (lib/epic-supervise.sh sulje_epic, issue #527): the epic
# carries the supervised label and the event log — the supervision's only
# driver — is on. The label's trust is the supervision's own check; an
# untrusted label logs valvonta_ei_kaytossa there, once.
_epic_close_by_supervision() {
  [ "${RUN_ISSUES_EPIC_LOG:-0}" = "1" ] || return 1
  _epic_csv_has "$1" "${SUPERVISED_LABEL:-supervised}"
}

# _epic_review_due <epic-json-file> <announced-now> <children-fp> — 0 when the
# automatic epic review should be started for this (complete) epic:
# RUN_ISSUES_EPIC_AUTO_REVIEW=1 (read at call time, CLAUDE.md §5.5), the epic
# carries epic-complete or was announced complete in this very call, and
# epic_review_round_state names a round to run (`none`, `due`) or a round cap to
# note (`cap` — epic-review.sh writes that note without the agent). A round is
# spent only by its marker: a launch failure writes nothing, so the epic stays
# due and the next tick retries.
_epic_review_due() {
  local epic_json="$1" announced_now="${2:-0}" children_fp="${3:-}"
  [ "${RUN_ISSUES_EPIC_AUTO_REVIEW:-0}" = "1" ] || return 1
  if [ "$announced_now" != "1" ] && ! _epic_labels_have "$epic_json" "epic-complete"; then
    return 1
  fi
  local st
  st="$(epic_review_round_state "$epic_json" "$children_fp")"
  case "${st%% *}" in
    none|due|cap) return 0 ;;
    *) return 1 ;;
  esac
}

# epic_review_children_fp <children-tsv> — the child-set fingerprint carried in
# the review marker: sha256 over the sorted child references (`owner/repo#N`, or
# `#N` when list_epic_children named no repo), first 12 hex chars. Only the SET
# counts — states, labels and titles do not — so a child added to or removed
# from the epic changes it, and a child merely closing does not. An empty set
# prints nothing. A thin TSV wrapper over epic_review_fp_from_refs, which the
# supervision (lib/epic-supervise.sh) calls with the log's child set, so both
# sides hash the same set the same way (single-rule, #527).
epic_review_children_fp() {
  local children="$1" line refs=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    _epic_parse_child_line "$line"
    [ -n "$REPLY_NUM" ] || continue
    refs="${refs}${REPLY_REPO}#${REPLY_NUM}"$'\n'
  done <<EOF
$children
EOF
  printf '%s' "$refs" | epic_review_fp_from_refs
}

# epic_review_fp_from_refs — stdin: one child reference per line (`owner/repo#N`
# or `#N`). THE fingerprint core: lower-case, de-duplicate, sort, sha256, first
# 12 hex chars. No reference prints nothing.
epic_review_fp_from_refs() {
  local refs
  refs="$(grep -v '^$' | tr '[:upper:]' '[:lower:]' | LC_ALL=C sort -u)" || true
  [ -n "$refs" ] || return 0
  printf '%s\n' "$refs" | sha256_hex | cut -c1-12
}

# epic_review_max_rounds — the round cap, RUN_ISSUES_EPIC_REVIEW_ROUNDS read at
# call time (CLAUDE.md §5.5); default 3, and a non-numeric or zero value falls
# back to the default rather than disabling reviews.
epic_review_max_rounds() {
  local v="${RUN_ISSUES_EPIC_REVIEW_ROUNDS:-}"
  case "$v" in
    ''|*[!0-9]*) echo 3; return 0 ;;
  esac
  v=$((10#$v))
  [ "$v" -gt 0 ] || v=3
  echo "$v"
}

# EPIC_REVIEW_FORWARD_VARS — the ONE list of settings the poller passes on to
# the epic-review.sh it starts in tmux (issue #528). A tmux session inherits the
# tmux SERVER's environment, not the poller's, and poller.env is sourced into
# the poller without export — so without this list the automatic review ran
# with RUN_ISSUES_EPIC_LOG off (no katselmus_tulos line in the event log) and
# the default round cap instead of the one the poller decided "due" with.
# An allowlist, not the poller's whole environment: nothing else in poller.env
# (App credentials, other policy) reaches the session. The notify settings are
# here because they steer the event log's notifications; epic-review.sh does
# not run the notify command itself — the poller's epic_notify_tick sends from
# the log lines the review writes.
EPIC_REVIEW_FORWARD_VARS="RUN_ISSUES_EPIC_LOG RUN_ISSUES_EPIC_AUTO_CLOSE RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET RUN_ISSUES_EPIC_REVIEW_ROUNDS RUN_ISSUES_EPIC_REVIEW_MAX RUN_ISSUES_EPIC_REVIEW_TIMEOUT RUN_ISSUES_EPIC_NOTIFY_CMD RUN_ISSUES_EPIC_NOTIFY_TIMEOUT"

# epic_review_forward_env — prints ` NAME=<%q value>` for every name in
# EPIC_REVIEW_FORWARD_VARS that is SET in this process (an empty value counts as
# set), ready to prefix a shell command line. An unset name is not printed, so
# the review keeps its own default. Pure: reads only the environment.
epic_review_forward_env() {
  local n
  for n in $EPIC_REVIEW_FORWARD_VARS; do
    [ -n "${!n+x}" ] || continue
    printf ' %s=%q' "$n" "${!n}"
  done
}

# epic_review_marker <round> <result> <children-fp> — the marker line a review
# round writes on the first line of its comment.
epic_review_marker() {
  printf '<!-- run-issues:epic-review round=%s result=%s children=%s -->' "$1" "$2" "$3"
}

# epic_review_cap_marker <round> — the once-per-round "cap reached" marker.
epic_review_cap_marker() {
  printf '%s round=%s -->' "$EPIC_REVIEW_CAP_PREFIX" "$1"
}

# _EPIC_REVIEW_ROUNDS_JQ — THE marker parser (#527): a jq definition
# `review_rounds($legacy; $heading)` that turns an epic's comments into
# [{round, result, fp}]. A legacy un-numbered marker is round 1 with an empty
# fp, its result read from the heading. epic_review_round_state and
# epic_review_close_ready both read the markers through it.
#
# `covers_set($fp)` (#540) is THE fingerprint comparison "does this round prove
# the current child set": a non-empty recorded fp equal to the current one. The
# close gate's `stale` and the round state's criteria_met trigger are both its
# negation, so the gate can never wait on a review the round state calls done.
_EPIC_REVIEW_ROUNDS_JQ='
def covers_set($fp): ((.fp // "") != "") and .fp == $fp;
def review_rounds($legacy; $heading):
  [ .comments[]? | (.body // "") as $b
    | if ($b | test("<!-- run-issues:epic-review round=[0-9]+ ")) then
        ($b | capture("<!-- run-issues:epic-review round=(?<r>[0-9]+) result=(?<res>[a-z_]+) children=(?<fp>[0-9a-f]*) -->"))
        | {round: (.r | tonumber), result: .res, fp: .fp}
      elif ($b | contains($legacy)) then
        {round: 1, result: (if ($b | contains($heading)) then "findings" else "criteria_met" end), fp: ""}
      else empty end ];
'

# epic_review_round_state <epic-json-file> <children-fp> — THE round decision
# (single-rule: the poller's _epic_review_due and epic-review.sh's gate both
# call it). Read from the epic's comments and labels in GitHub, never from a
# local file. Prints `<state> <round>`:
#
#   none <1>       no review marker — round 1 is due (on the callers' terms)
#   done <N>       the last round N met the criteria for the current child
#                  set, or found gaps but no trigger fired since — nothing to do
#   due <N+1>      a trigger fired after the last round N and N is below the
#                  cap — round N+1 is due
#   cap <N>        as `due`, but N rounds already ran — the cap note for round
#                  N is due (once)
#   cap_noted <N>  the cap note for round N is already on the epic
#
# Triggers after a findings round: the child set differs from the one the
# round recorded (a legacy marker records none, so only the label can trigger
# it), or epic-attention is no longer on the epic (a human cleared the
# findings). Trigger after a criteria_met round (#540): the round does not
# cover the current child set (`covers_set`, the same comparison the close gate
# epic_review_close_ready uses) — a child was added or removed since, or a
# legacy marker names no set. An empty current fingerprint never triggers
# (fail-closed). "Every child closed" is the callers' condition. The highest round
# wins. An unreadable epic JSON prints `done 0`: fail-closed, no re-review.
epic_review_round_state() {
  local epic_json="$1" children_fp="${2:-}" max out
  max="$(epic_review_max_rounds)"
  out="$(jq -r --arg legacy "$EPIC_REVIEW_MARKER" --arg cap "$EPIC_REVIEW_CAP_PREFIX" \
      --arg heading "$EPIC_REVIEW_FINDINGS_HEADING" --arg fp "$children_fp" \
      --argjson max "$max" "$_EPIC_REVIEW_ROUNDS_JQ"'
    review_rounds($legacy; $heading) as $rounds
    | [ .comments[]? | (.body // "")
        | select(contains($cap))
        | capture("round=(?<r>[0-9]+)") | .r | tonumber ] as $caps
    | any(.labels[]?; .name == "epic-attention") as $held
    | if ($rounds | length) == 0 then "none 1"
      else ($rounds | max_by(.round)) as $last
      | (if $last.result == "criteria_met" then
           ($fp != "") and ($last | covers_set($fp) | not)
         elif $last.result == "findings" then
           (($last.fp != "") and ($fp != "") and ($last.fp != $fp)) or ($held | not)
         else false end) as $trig
      | if ($trig | not) then "done \($last.round)"
        elif $last.round < $max then "due \($last.round + 1)"
        elif any($caps[]; . == $last.round) then "cap_noted \($last.round)"
        else "cap \($last.round)" end
      end' "$epic_json" 2>/dev/null)" || out=""
  case "$out" in
    "none "*|"done "*|"due "*|"cap "*|"cap_noted "*) printf '%s\n' "$out" ;;
    *) echo "done 0" ;;
  esac
}

# epic_review_last_result <epic-json-file> — the result of the highest review
# round (`findings` / `criteria_met`), read through the same marker parser.
# Prints nothing when there is no marker or the JSON is unreadable.
epic_review_last_result() {
  jq -r --arg legacy "$EPIC_REVIEW_MARKER" --arg heading "$EPIC_REVIEW_FINDINGS_HEADING" \
      "$_EPIC_REVIEW_ROUNDS_JQ"'
    review_rounds($legacy; $heading) | if length == 0 then empty else max_by(.round).result end' \
    "$1" 2>/dev/null || true
}

# epic_review_close_ready <epic-json-file> <children-fp> — THE close gate (#527,
# single-rule): may the epic be closed as completed on its review? Both closers
# ask it — the supervision's sulje_epic (lib/epic-supervise.sh) and
# epic-review.sh --close-on-met — on epic JSON read from GitHub
# (server-state-guard). Prints `<state> <round>` (round 0 when none):
#
#   ready <N>       round N (the highest) met the criteria for THIS child set
#                   and epic-attention is not on the epic — rc 0
#   missing 0       no review marker yet — the review is awaited
#   findings <N>    round N found gaps
#   stale <N>       round N met the criteria, but for another child set (a child
#                   was added or removed since), or a legacy marker that names
#                   no set — it does not prove the current one
#   held <N>        round N met the criteria, but epic-attention is on the epic
#   unreadable 0    unreadable epic JSON or an empty fingerprint (fail-closed)
#
# rc is 0 only for `ready`.
epic_review_close_ready() {
  local epic_json="$1" children_fp="${2:-}" out
  [ -n "$children_fp" ] || { echo "unreadable 0"; return 1; }
  out="$(jq -r --arg legacy "$EPIC_REVIEW_MARKER" \
      --arg heading "$EPIC_REVIEW_FINDINGS_HEADING" --arg fp "$children_fp" "$_EPIC_REVIEW_ROUNDS_JQ"'
    select(type == "object")
    | review_rounds($legacy; $heading) as $rounds
    | any(.labels[]?; .name == "epic-attention") as $held
    | if ($rounds | length) == 0 then "missing 0"
      else ($rounds | max_by(.round)) as $last
      | if $last.result != "criteria_met" then "findings \($last.round)"
        elif ($last | covers_set($fp) | not) then "stale \($last.round)"
        elif $held then "held \($last.round)"
        else "ready \($last.round)" end
      end' "$epic_json" 2>/dev/null)" || out=""
  case "$out" in
    "ready "*) printf '%s\n' "$out"; return 0 ;;
    "missing "*|"findings "*|"stale "*|"held "*) printf '%s\n' "$out"; return 1 ;;
    *) echo "unreadable 0"; return 1 ;;
  esac
}

# _epic_escalate_child <repo> <epic> <child> <child-ref> <child-title> <owner/repo> <remote> <marker>
# Post a one-time attention comment on the EPIC naming the stalled child, and add
# the filterable epic-attention label. <child-ref> is the human-facing reference
# (`owner/repo#N` for a cross-repo child, `#N` for same-repo, issue #92). All
# best-effort. The comment + label live on the EPIC, so they use the epic's repo.
_epic_escalate_child() {
  local repo="$1" epic="$2" child="$3" child_ref="$4" child_title="$5" owner_repo="$6" remote="$7" marker="$8"
  local body_file
  body_file=$(mktemp -t epic-attn.XXXXXX)
  {
    echo "$marker"
    echo "## /run-issues — Epicin alaissue vaatii ihmistä"
    echo
    echo "Alaissue ${child_ref} (${child_title:-ei otsikkoa}) on merkitty \`needs-human\`-tilaan, joten epicin ketju on osittain pysähtynyt tästä haarasta. Muut riippumattomat alaissueet jatkavat normaalisti (S2b-portti ajaa vain ne, joiden estäjät ovat kiinni)."
    echo
    echo "Selvitä alaissueen ${child_ref} tilanne — kun se etenee, epic jatkaa itsestään."
  } > "$body_file"
  _epic_post_attention "$repo" "$epic" "$owner_repo" "$remote" "$body_file" 1 || true
  rm -f "$body_file"
  _epic_log "epic #$epic: escalated stalled child $child_ref to epic (once)"
}

# _epic_post_attention <repo> <epic> <owner/repo> <remote> <body-file> <with-label>
# The shared "record on the epic" write: when <with-label> is 1, ensure and add
# the filterable epic-attention label FIRST, then post <body-file> (which carries
# the caller's once-marker on its first line) as a comment. Label before comment
# on purpose: the comment's marker is what makes the write once-only, so it goes
# last. Both writes are always attempted; rc 1 if the label add or the comment
# failed (the poller's escalation ignores it — best-effort — while
# epic-review.sh reports it). <with-label> 0 = comment only (a clean review).
_epic_post_attention() {
  local repo="$1" epic="$2" owner_repo="$3" remote="$4" body_file="$5" with_label="${6:-1}"
  local rc=0
  if [ "$with_label" = "1" ]; then
    ( cd "$repo" && labels_ensure "$owner_repo" epic-attention D4C5F9 \
        "Epicin alaissue vaatii ihmistä" ) 2>&1 \
        | while IFS= read -r _l; do _epic_log "$_l"; done || true
    local lrc=0
    ( cd "$repo" && labels_add "$owner_repo" "$epic" epic-attention ) > "$body_file.lerr" 2>&1 || lrc=$?
    while IFS= read -r _l; do _epic_log "$_l"; done < "$body_file.lerr"
    rm -f "$body_file.lerr"
    [ "$lrc" -eq 0 ] || rc=1
  fi
  comment_issue "$repo" "$epic" "$(cat "$body_file")" "$owner_repo" "$remote" >/dev/null 2>&1 || rc=1
  return "$rc"
}

# _epic_announce_complete <repo> <epic> <epic-title> <children-tsv> <owner/repo> <remote> <marker> [<epic-labels-csv>] [<children-fp>]
# Post a one-time completion summary listing every child (and its PRs,
# best-effort) and add the epic-complete label. Does NOT close the epic itself;
# the text says what the automatic close (issue #546) will do next, or — when it
# is off (setting, or epic-keep-open in <epic-labels-csv>) — that the close is a
# human's.
_epic_announce_complete() {
  local repo="$1" epic="$2" epic_title="$3" children="$4" owner_repo="$5" remote="$6" marker="$7" elabels="${8:-}" fp="${9:-}"
  local body_file auto_close=0
  if epic_auto_close_enabled && ! _epic_csv_has "$elabels" "$EPIC_KEEP_OPEN_LABEL"; then auto_close=1; fi
  body_file=$(mktemp -t epic-done.XXXXXX)
  {
    echo "$marker"
    # Condition c's first tick (issue #546): this child set was seen closed.
    [ -z "$fp" ] || epic_all_closed_marker "$fp"; [ -z "$fp" ] || echo
    echo "## /run-issues — Epicin kaikki alaissueet valmiit"
    echo
    if [ "$auto_close" = "1" ] && [ "${RUN_ISSUES_EPIC_AUTO_REVIEW:-0}" = "1" ]; then
      echo "Epicin \`${epic_title:-#$epic}\` jokainen alaissue on suljettu. Seuraavaksi automaattinen katselmus vertaa alaissueiden muutoksia epicin hyväksyntäkriteereihin: jos kriteerit täyttyvät, runner sulkee epicin. Jos katselmus löytää puutteita, runner tekee jokaisesta löydöksestä epicin alaissueen, ja uusi katselmuskierros tarkistaa korjaukset. Kun kierrosten enimmäismäärä täyttyy, jäljelle jääneet löydökset siirtyvät jatkoissueen ilman ajolabeleita, ja runner sulkee epicin. Sulun voi estää lisäämällä epicille labelin \`$EPIC_KEEP_OPEN_LABEL\`."
    elif [ "$auto_close" = "1" ]; then
      echo "Epicin \`${epic_title:-#$epic}\` jokainen alaissue on suljettu. Jos alaissueet ovat yhä kiinni seuraavalla tarkistuksella, runner sulkee epicin. Sulun voi estää lisäämällä epicille labelin \`$EPIC_KEEP_OPEN_LABEL\`."
    else
      echo "Epicin \`${epic_title:-#$epic}\` jokainen alaissue on suljettu. Runner **ei sulje epiciä** — sulkupäätös jää ihmiselle (epicin runko voi sisältää hyväksyntäkriteereitä, jotka on tarkistettava). Jos repo käyttää GitHubin natiivia auto-closea, se sulkee epicin itse."
    fi
    echo
    echo "**Alaissueet:**"
    local line num title prs child_repo child_ref
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      _epic_parse_child_line "$line"
      num="$REPLY_NUM"; title="$REPLY_TITLE"; child_repo="$REPLY_REPO"
      [ -n "$num" ] || continue
      # Name (and query PRs for) the child in its OWN repo (issue #92): a
      # cross-repo child is listed as `owner/repo#N` and its PRs come from that
      # repo, not the epic's.
      [ -n "$child_repo" ] || child_repo="$owner_repo"
      child_ref="$(_epic_child_ref "$child_repo" "$owner_repo" "$num")"
      prs=$(_epic_child_pr_refs "$repo" "$num" "$child_repo") || prs=""
      if [ -n "$prs" ]; then
        echo "- ${child_ref} ${title} — PR: ${prs}"
      else
        echo "- ${child_ref} ${title}"
      fi
    done <<INNER
$children
INNER
  } > "$body_file"
  ( cd "$repo" && labels_ensure "$owner_repo" epic-complete 0E8A16 \
      "Epicin kaikki alaissueet valmiit" ) 2>&1 \
      | while IFS= read -r _l; do _epic_log "$_l"; done || true
  comment_issue "$repo" "$epic" "$(cat "$body_file")" "$owner_repo" "$remote" >/dev/null 2>&1 || true
  ( cd "$repo" && labels_add "$owner_repo" "$epic" epic-complete ) 2>&1 \
      | while IFS= read -r _l; do _epic_log "$_l"; done || true
  rm -f "$body_file"
  _epic_log "epic #$epic: announced completion (once)"
}
