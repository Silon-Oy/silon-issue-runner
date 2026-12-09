#!/usr/bin/env bash
# lib/runner-pr.sh — what makes a branch or a PR the runner's own (issue #375).
#
# RUNNER_BRANCH_PREFIX is the ONE definition of the runner's head-branch prefix:
# orchestrate.sh names branches with it, and every reader that tells a runner PR
# or branch from a human's (pick-up gates, merge gates, audits, teardown) asks
# it. A second literal would let naming and recognition drift apart silently.
#
# runner_merged_prs is the ONE listing of merged runner PRs: the semantic merge
# gate (pr-watch.sh) and the coherence audit both page the same REST listing,
# and two pagers had two different stop rules.
#
# runner_branch_issue is the ONE branch -> issue rule: the escape trace, the
# review evaluation and the epic review's PR fallback all read a runner head
# branch's issue number through it.
#
# prs_closing_issue_in is the ONE closing-keyword rule (`Closes #N` in a PR
# description, issue #555); the epic PR source reads a rebase-merged human PR
# through it and merged_prs_of_closing_commit.
#
# runner_rest_list is the generic REST pager behind the read-only views: the
# digest's fix-rate meter and status.sh's human queue (#414) page through it.
#
# Functions and constants only, no top-level work, no dependencies.

RUNNER_BRANCH_PREFIX="auto-run/"

# Rows per listing page. The stop rule below compares a page's length with it.
RUNNER_PR_PER_PAGE=100

# runner_branch_issue <head-ref> — the issue number of a runner head branch
# (RUNNER_BRANCH_PREFIX[<ts>-]<org>-<repo>-issue-<N>-<slug>, orchestrate.sh).
# The first `-issue-<digits>` segment wins, so a repo name holding `-issue-`
# (`claude-issue-runner`) is passed over. Prints nothing for any other branch.
runner_branch_issue() {
  local ref="${1:-}" rest n
  case "$ref" in "$RUNNER_BRANCH_PREFIX"*) ;; *) return 0 ;; esac
  rest="${ref#"$RUNNER_BRANCH_PREFIX"}"
  while :; do
    case "$rest" in *-issue-*) ;; *) return 0 ;; esac
    rest="${rest#*-issue-}"
    n="${rest%%[!0-9]*}"
    if [ -n "$n" ]; then
      case "${rest#"$n"}" in ''|-*) printf '%s\n' "$n"; return 0 ;; esac
    fi
  done
}

# runner_pr_page_needs_more <pulls-json> <since-iso> — whether the next page of
# an updated-desc listing may still hold a PR updated at or after <since-iso>:
# rc 0 when the page is full (RUNNER_PR_PER_PAGE rows) and its last row's
# updated_at is not older than <since-iso>; rc 1 otherwise. rc 2 if the page is
# not a JSON array. A PR's updated_at is never older than its merge, so a page
# that ends before the window has listed every PR merged in it.
runner_pr_page_needs_more() {
  local json="$1" since="$2" out
  out=$(jq -r --argjson n "$RUNNER_PR_PER_PAGE" --arg s "$since" '
    if type != "array" then error("not an array") else . end
    | if length >= $n and ((last.updated_at // "") >= $s) then "more" else "done" end' \
    <<<"$json" 2>/dev/null) || return 2
  [ "$out" = more ]
}

# runner_merged_prs <gh-runner> <owner/repo> <base> <since-iso> <max-pages> <err-file>
# The runner's PRs (RUNNER_BRANCH_PREFIX head) merged into <base>, as ONE JSON
# array of the listing's PR objects on stdout, read page by page newest update
# first and only as far as <since-iso> reaches (runner_pr_page_needs_more) — the
# cost is the work in the window, not the repo's PR history (CLAUDE.md §5.4).
# REST, never search (§5.2).
#
#   <gh-runner>   the command that runs `gh` for the caller (`gh_route`,
#                 `labels_gh`, …) — the caller picks identity and rate-limit route
#   <owner/repo>  empty = `{owner}/{repo}` (gh resolves it from the cwd)
#   <base>        the base branch, raw; it is URI-encoded here
#   <err-file>    a failed page's stderr is written here for the caller to classify
#
# The window and "not this PR" are the caller's: the listing filters only on
# merged_at != null and the prefix.
#
# rc 0 complete · 1 a page could not be read (stderr in <err-file>) · 2 a page was
# not a JSON array · 3 <max-pages> pages read and the last one still reaches
# into the window: the list may be cut short, so it is never a complete answer.
runner_merged_prs() {
  local gh_runner="$1" owner_repo="$2" base="$3" since="$4" max="$5" errf="$6"
  local base_q page=1 json picked all="" more=0
  [ -n "$owner_repo" ] || owner_repo='{owner}/{repo}'
  base_q=$(jq -rn --arg s "$base" '$s|@uri') || return 2
  while :; do
    : > "$errf"
    json=$("$gh_runner" api "repos/$owner_repo/pulls?state=closed&base=$base_q&sort=updated&direction=desc&per_page=$RUNNER_PR_PER_PAGE&page=$page" 2>"$errf") \
      || return 1
    picked=$(jq -c --arg p "$RUNNER_BRANCH_PREFIX" '
      if type != "array" then error("not an array") else . end
      | [ .[] | select(.merged_at != null and ((.head.ref // "") | startswith($p))) ]' \
      <<<"$json" 2>/dev/null) || return 2
    all="${all:+$all$'\n'}$picked"
    more=0
    runner_pr_page_needs_more "$json" "$since" && more=1
    [ "$more" = 1 ] && [ "$page" -lt "$max" ] || break
    page=$((page + 1))
  done
  jq -cs 'add // []' <<<"$all" 2>/dev/null || return 2
  [ "$more" = 1 ] && return 3
  return 0
}

# runner_rest_list <gh-runner> <path[?query]> <stop-jq> <max-pages> <out-file> <err-file>
# Page a REST listing into <out-file> as ONE JSON array. Stops on a short page or
# when <stop-jq> (evaluated on the page array) is true. REST, never search
# (CLAUDE.md §5.2); the cost is pages read, bounded by <max-pages> (§5.4).
# <gh-runner> is as in runner_merged_prs (e.g. gha_gh for the App identity);
# <path> may carry its own query, the paging parameters are appended to it.
#
# rc 0 complete · 1 gh failure or a page that is not a JSON array (stderr kept in
# <err-file>) · 2 <max-pages> pages read and the last was full: the list may be
# cut short, so it is never a complete answer.
runner_rest_list() {
  local gh_runner="$1" path="$2" stop="$3" max="$4" out="$5" err="$6" page=1 n sep='?'
  case "$path" in *\?*) sep='&' ;; esac
  # Pages go to files, never through argv: a REST page of 100 PR objects is
  # megabytes, past ARG_MAX for `--argjson`.
  rm -f "$out".page.*
  while [ "$page" -le "$max" ]; do
    "$gh_runner" api "${path}${sep}per_page=${RUNNER_PR_PER_PAGE}&page=${page}" >"$out.page.$page" 2>"$err" \
      || { rm -f "$out".page.*; return 1; }
    n="$(jq 'if type == "array" then length else error end' "$out.page.$page" 2>/dev/null)" \
      || { rm -f "$out".page.*; return 1; }
    if [ "$n" -lt "$RUNNER_PR_PER_PAGE" ] || [ "$(jq -r "$stop" "$out.page.$page" 2>/dev/null)" = "true" ]; then
      break
    fi
    page=$((page + 1))
  done
  local last="$page" i=1 rc=0
  [ "$page" -le "$max" ] || { last="$max"; rc=2; }
  local -a files=()
  while [ "$i" -le "$last" ]; do files+=("$out.page.$i"); i=$((i + 1)); done
  jq -s 'add // []' "${files[@]}" > "$out" 2>/dev/null || rc=1
  rm -f "$out".page.*
  return "$rc"
}

# runner_closed_prs_window <gh-runner> <owner/repo> <since-iso> <max-pages> <out-file> <err-file>
# The closed-PR listing behind the per-issue PR sources, written to <out-file> as
# ONE JSON array: updated-desc, any base, only as far back as <since-iso>
# (CLAUDE.md §5.4), REST, never search (§5.2). Read ONCE and filtered by several
# rules (runner_prs_for_issue_in, prs_closing_issue_in), so a second source costs
# no second listing. rc as runner_rest_list (0 complete · 1 read failure ·
# 2 page cap reached inside the window: maybe cut short).
runner_closed_prs_window() {
  local gh_runner="$1" owner_repo="$2" since="$3" max="$4" out="$5" errf="$6" since_lit
  [ -n "$owner_repo" ] || owner_repo='{owner}/{repo}'
  # The stop expression is a jq program string; the ISO timestamp is embedded
  # through @json so no character of it can break out of the literal.
  since_lit=$(jq -rn --arg s "$since" '$s|@json') || return 1
  runner_rest_list "$gh_runner" "repos/$owner_repo/pulls?state=closed&sort=updated&direction=desc" \
    "(last.updated_at // \"\") < $since_lit" "$max" "$out" "$errf"
}

# runner_prs_for_issue_in <listing-file> <issue-N> — the merged runner PRs of a
# runner_closed_prs_window listing whose head branch belongs to <issue-N>
# (runner_branch_issue), `#<n>` space-separated, or nothing. rc 1 unreadable.
runner_prs_for_issue_in() {
  local listing="$1" issue="$2" rows num head refs=""
  rows=$(jq -r --arg p "$RUNNER_BRANCH_PREFIX" '
    .[] | select(.merged_at != null and ((.head.ref // "") | startswith($p)))
    | "\(.number)\t\(.head.ref)"' "$listing" 2>/dev/null) || return 1
  while IFS=$'\t' read -r num head; do
    [ -n "$num" ] || continue
    [ "$(runner_branch_issue "$head")" = "$issue" ] || continue
    refs="${refs:+$refs }#$num"
  done <<<"$rows"
  [ -n "$refs" ] && printf '%s\n' "$refs"
  return 0
}

# runner_merged_prs_for_issue <gh-runner> <owner/repo> <issue-N> <since-iso> <max-pages> <err-file>
# The merged runner PRs whose head branch belongs to issue <issue-N>
# (runner_branch_issue), as `#<n>` references space-separated on stdout — or
# nothing. Any base: the PR watcher's fallback close also covers non-default
# bases. runner_closed_prs_window + runner_prs_for_issue_in.
#
# rc 0 complete (possibly empty) · 1 a page could not be read or was not a JSON
# array (stderr in <err-file>) · 2 <max-pages> pages read and the listing still
# reaches into the window: the answer may be cut short, never a complete "none".
runner_merged_prs_for_issue() {
  local gh_runner="$1" owner_repo="$2" issue="$3" since="$4" max="$5" errf="$6"
  local out rc=0
  out=$(mktemp "${TMPDIR:-/tmp}/runner-prs-issue.XXXXXX") || return 1
  runner_closed_prs_window "$gh_runner" "$owner_repo" "$since" "$max" "$out" "$errf" || rc=$?
  if [ "$rc" -eq 0 ]; then runner_prs_for_issue_in "$out" "$issue" || rc=1; fi
  rm -f "$out"
  return "$rc"
}

# prs_closing_issue_in <listing-file> <owner/repo> <issue-N> — the merged PRs of
# a runner_closed_prs_window listing whose description closes <issue-N> with a
# GitHub closing keyword (close/closes/closed, fix/fixes/fixed,
# resolve/resolves/resolved; optional colon), as `#<n>` or `<owner/repo>#<n>`
# (case-insensitive), `#<n>` space-separated, or nothing (issue #555). Any head
# branch: this is how a rebase-merged human PR is found when GitHub kept no link.
# The ONE closing-reference rule. The number matches whole (#10 never hits #100)
# and a reference to another repo's issue never matches. rc 1 unreadable.
prs_closing_issue_in() {
  local listing="$1" owner_repo="$2" issue="$3" out
  case "$issue" in ''|*[!0-9]*) return 1 ;; esac
  out=$(jq -r --arg nwo "$owner_repo" --arg n "$issue" '
    ($nwo | gsub("(?<c>[^A-Za-z0-9_/])"; "\\\(.c)")) as $q
    | ("\\b(close[sd]?|fix(e[sd])?|resolve[sd]?)\\b:?\\s+(" + $q + ")?#" + $n + "(?![0-9])") as $re
    | [ .[] | select(.merged_at != null and ((.body // "") | test($re; "i"))) | "#\(.number)" ]
    | join(" ")' "$listing" 2>/dev/null) || return 1
  [ -n "$out" ] && printf '%s\n' "$out"
  return 0
}

# merged_prs_of_closing_commit <gh-runner> <owner/repo> <issue-N> <err-file>
# The merged PRs that carry the commit which closed <issue-N> (issue #555): the
# latest `closed` event with a commit_id in the same repo, then that commit's
# PRs (commits/{sha}/pulls), merged only — `#<n>` space-separated, or nothing
# when no commit closed the issue. REST, never search (§5.2).
#
# rc 0 complete (possibly empty) · 1 a read failed or was not a JSON array ·
# 2 a listing hit its page cap: maybe cut short, never a complete "none".
merged_prs_of_closing_commit() {
  local gh_runner="$1" owner_repo="$2" issue="$3" errf="$4" out rc=0 sha refs
  out=$(mktemp "${TMPDIR:-/tmp}/runner-closing-commit.XXXXXX") || return 1
  # Events are oldest first, so no early stop; the cap bounds the cost.
  runner_rest_list "$gh_runner" "repos/$owner_repo/issues/$issue/events" false 3 "$out" "$errf" || rc=$?
  if [ "$rc" -ne 0 ]; then rm -f "$out"; return "$rc"; fi
  sha=$(jq -r --arg nwo "$owner_repo" '
    [ .[] | select(.event == "closed" and (.commit_id // "") != ""
                   and ((.commit_url // "") | ascii_downcase
                        | contains("/repos/" + ($nwo | ascii_downcase) + "/commits/"))) ]
    | (last // {}) | .commit_id // ""' "$out" 2>/dev/null) || { rm -f "$out"; return 1; }
  [ -n "$sha" ] || { rm -f "$out"; return 0; }
  case "$sha" in *[!0-9a-fA-F]*) rm -f "$out"; return 1 ;; esac
  runner_rest_list "$gh_runner" "repos/$owner_repo/commits/$sha/pulls" false 1 "$out" "$errf" || rc=$?
  if [ "$rc" -ne 0 ]; then rm -f "$out"; return "$rc"; fi
  refs=$(jq -r '[ .[] | select(.merged_at != null) | "#\(.number)" ] | join(" ")' "$out" 2>/dev/null) \
    || { rm -f "$out"; return 1; }
  rm -f "$out"
  [ -n "$refs" ] && printf '%s\n' "$refs"
  return 0
}
