#!/usr/bin/env bash
# review-eval.sh — the merge-gate reviewer's regression set (issue #471).
#
# lib/fix-rate.sh counts the runner PRs that were later reverted or needed an
# after-fix; nothing checked that a change to a review prompt, its tools or the
# model still finds those defects. This script keeps such PRs as CASES — what
# the reviewer saw before the merge, plus where the defect turned out to be —
# and replays a merge gate's review on every case: the same prompt
# (_merge_gate_spec's GATE_REVIEW_STEP), the same agent call (call_claude) and
# the same result parser (lib/merge-gate.sh) as pr-watch.sh, followed by the
# gate's finding verify pass when it has one (GATE_VERIFY_STEP, the same
# set-aside rule merge_gate_verify_sets_aside). lib/review-eval.sh
# decides per case whether the defect was found (see there for the rule).
#
# Run it by hand before merging a change to prompts/06-security-review.md,
# prompts/16-code-review.md, the reviewer's model or its tools. A real run is a
# billed agent call per case; the test suite never makes one (CLAUDE.md §5.5).
#
# Adding a case IS the human qualification: run `add` only for a PR whose defect
# was really in its diff before the merge. The case is written with
# confirmed_by_human: true, and `--dry-run` shows it first without writing.
#
# READ-ONLY towards target repos and GitHub, by contract. Every gh call is a GET
# `gh api`. `run` clones each case into a fresh mktemp directory (from GitHub, or
# from --local-clone without hardlinks) and removes it afterwards; nothing is
# written into a target repo's work tree or .git (no `git worktree add`). The
# only things written are the case files (`add`) and the report on stdout.
#
# Usage:
#   review-eval.sh add --repo <owner/repo> --pr <N> [--location <path[:line]>]...
#                      [--fix <PR-or-issue-number|commit-sha>]... [--note <text>]
#                      [--force] [--dry-run]
#   review-eval.sh list
#   review-eval.sh run [--gate review|security] [--case <id>]...
#                      [--local-clone <path>] [--json]
#
#   add       store a reverted / after-fixed PR as a case. Without --fix the
#             revert or after-fix is looked up with lib/fix-rate.sh (window
#             from the PR's merge); without --location the known locations are
#             the files both the PR and its fix PRs/commits changed (line
#             unknown). A REVERTED PR needs --location: its revert touches every
#             file of the PR, which would locate nothing.
#   list      the stored cases, one row each.
#   run       replay the gate's review on every case (or the --case ids).
#             --gate      review (default; prompts/16-code-review.md) or
#                         security (prompts/06-security-review.md). The semantic
#                         gate compares sibling PRs a stored case does not have.
#             --local-clone <path>  clone cases of the repo whose origin <path>
#                         is from that local clone instead of GitHub (read only).
#             --json      one JSON document instead of the table.
#
# Output of run: a header row, then one tab-separated row per case:
#   case  gate  result  matched  findings  set_aside
# result found|missed|launch_failed, matched the number of findings that hit a
# known location, findings the review's finding count, set_aside the findings
# the gate's verify pass (GATE_VERIFY: the code-review gate) refuted or found
# pre-existing — those do not hold the merge, so they are never judged and a
# case whose only hit was set aside is `missed`. A summary follows:
# found rate = found / (found + missed); launch_failed is counted apart, never
# as missed. With --json: {gate, reviewer, cases: [{case, repo, pr, gate,
# result, matched: [<finding>…], findings_count,
# set_aside: ["<verdict>|<reason>|<finding>"…], why}], summary: {total, found,
# missed, launch_failed, found_rate}, limitation}.
#
# Exit codes (own space):
#   0  add/list succeeded; run: every case found
#   1  usage error (unknown flag, missing or bad value, bad case id)
#   2  git/gh/jq is missing, the data set has no cases, a named case does not
#      exist or is invalid, or (run) the claude CLI cannot start
#   3  reading GitHub failed, or add could not derive a known defect (no
#      revert/after-fix found, no file shared with the fix, a reverted PR
#      without --location, or the PR is not merged)
#   4  add: the case already exists (use --force to replace it)
#   5  run: at least one case missed
#   6  run: at least one case launch_failed and none missed
#
# Env:
#   RUN_ISSUES_REVIEW_EVAL_DIR         the data set (default
#        ${XDG_DATA_HOME:-$HOME/.local/share}/run-issues/review-eval); cases
#        live in cases/<owner>__<repo>__<pr>.json
#   RUN_ISSUES_REVIEW_EVAL_TIMEOUT     review call time cap in seconds (default 1800)
#   RUN_ISSUES_REVIEW_EVAL_GIT_TIMEOUT clone/fetch time cap in seconds (default 600)
#   RUN_ISSUES_REVIEW_EVAL_LINE_SLACK  line tolerance of a hit (default 10)
#   RUN_ISSUES_CLAUDE_CMD and the rest of lib/claude-call.sh's settings. The
#   machine env file is sourced like orchestrate.sh does (lib/machine-env.sh).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Snapshot the caller's environment before any library assigns defaults
# (lib/machine-env.sh, CLAUDE.md §5.5).
# shellcheck source=lib/machine-env.sh
. "$SCRIPT_DIR/lib/machine-env.sh"
machine_env_capture
# Windows/Git Bash: LF jq output (lib/jq-binary.sh).
# shellcheck source=lib/jq-binary.sh
. "$SCRIPT_DIR/lib/jq-binary.sh"

usage() { sed -n '/^# Usage:/,/^# Output of run:/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; }
die() { echo "review-eval: $2" >&2; exit "$1"; }
warn() { echo "review-eval: WARNING: $*" >&2; }

CMD="${1-}"
[ $# -gt 0 ] && shift
case "$CMD" in
  add|list|run) ;;
  -h|--help) usage; exit 0 ;;
  '') usage >&2; die 1 "a subcommand is required: add, list or run" ;;
  *) usage >&2; die 1 "unknown subcommand: $CMD" ;;
esac

REPO="" PR="" NOTE="" FORCE=0 DRY_RUN=0 GATE="review" LOCAL_CLONE="" JSON_MODE=0
LOCATIONS=() FIXES=() CASES=()
while [ $# -gt 0 ]; do
  case "$CMD:$1" in
    add:--repo|add:--pr|add:--location|add:--fix|add:--note|run:--gate|run:--case|run:--local-clone)
      [ $# -ge 2 ] && [ -n "$2" ] || die 1 "$1 needs a value"
      case "$1" in
        --repo) REPO="$2" ;; --pr) PR="$2" ;; --note) NOTE="$2" ;;
        --location) LOCATIONS+=("$2") ;; --fix) FIXES+=("$2") ;;
        --gate) GATE="$2" ;; --case) CASES+=("$2") ;; --local-clone) LOCAL_CLONE="$2" ;;
      esac
      shift 2 ;;
    add:--force) FORCE=1; shift ;;
    add:--dry-run) DRY_RUN=1; shift ;;
    run:--json) JSON_MODE=1; shift ;;
    *:-h|*:--help) usage; exit 0 ;;
    *) usage >&2; die 1 "unknown argument for $CMD: $1" ;;
  esac
done

for t in git gh jq; do command -v "$t" >/dev/null 2>&1 || die 2 "$t is not installed"; done

# Libraries. claude-call.sh and git-remote.sh carry `set -e`; this script does
# not (every failure below is an explicit exit code), so it is switched off
# again after sourcing. claude-call.sh reads its defaults at source time, hence
# after the machine env file.
source_machine_env
# shellcheck source=lib/git-remote.sh
. "$SCRIPT_DIR/lib/git-remote.sh"
# shellcheck source=lib/rate-limit.sh
. "$SCRIPT_DIR/lib/rate-limit.sh"
# shellcheck source=lib/github-app-auth.sh
. "$SCRIPT_DIR/lib/github-app-auth.sh"
# shellcheck source=lib/runner-pr.sh
. "$SCRIPT_DIR/lib/runner-pr.sh"
# shellcheck source=lib/fix-rate.sh
. "$SCRIPT_DIR/lib/fix-rate.sh"
# shellcheck source=lib/escape-trace.sh
. "$SCRIPT_DIR/lib/escape-trace.sh"
# shellcheck source=lib/claude-call.sh
. "$SCRIPT_DIR/lib/claude-call.sh"
# shellcheck source=lib/review-eval.sh
. "$SCRIPT_DIR/lib/review-eval.sh"
# shellcheck source=lib/review-guide.sh
. "$SCRIPT_DIR/lib/review-guide.sh"
set +e

EVAL_DIR="$(review_eval_dir)"
CASES_DIR="$EVAL_DIR/cases"
RUN_ISSUES_REVIEW_EVAL_TIMEOUT="${RUN_ISSUES_REVIEW_EVAL_TIMEOUT:-1800}"
RUN_ISSUES_REVIEW_EVAL_GIT_TIMEOUT="${RUN_ISSUES_REVIEW_EVAL_GIT_TIMEOUT:-600}"
case "$RUN_ISSUES_REVIEW_EVAL_TIMEOUT" in ''|*[!0-9]*) die 1 "RUN_ISSUES_REVIEW_EVAL_TIMEOUT is not a number of seconds" ;; esac
case "$RUN_ISSUES_REVIEW_EVAL_GIT_TIMEOUT" in ''|*[!0-9]*) die 1 "RUN_ISSUES_REVIEW_EVAL_GIT_TIMEOUT is not a number of seconds" ;; esac

WORK=$(mktemp -d "${TMPDIR:-/tmp}/review-eval.XXXXXX") || die 2 "mktemp failed"
trap 'rm -rf "$WORK"' EXIT

# gh_get <path> — GET <path> to stdout. rc 1 on failure, the error in $WORK/err.
gh_get() {
  gha_gh api "$1" 2>"$WORK/err"
}

# =============================================================================
# add
# =============================================================================
cmd_add() {
  [ -n "$REPO" ] || die 1 "--repo is required"
  [ -n "$PR" ] || die 1 "--pr is required"
  printf '%s' "$REPO" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || die 1 "--repo must be owner/repo: $REPO"
  case "$PR" in *[!0-9]*|0*) die 1 "--pr must be a positive number: $PR" ;; esac
  local f
  for f in ${FIXES[@]+"${FIXES[@]}"}; do
    printf '%s' "$f" | grep -Eq '^([1-9][0-9]*|[0-9a-f]{7,40})$' \
      || die 1 "--fix must be a PR/issue number or a commit SHA: $f"
  done

  local id case_file
  id=$(review_eval_case_id "$REPO" "$PR")
  case_file="$CASES_DIR/$id.json"
  if [ -f "$case_file" ] && [ "$FORCE" -ne 1 ] && [ "$DRY_RUN" -ne 1 ]; then
    die 4 "case $id already exists ($case_file) — use --force to replace it"
  fi

  # ---- the PR as it was merged ----
  gh_get "repos/$REPO/pulls/$PR" > "$WORK/pr.json" \
    || die 3 "reading PR #$PR of $REPO failed: $(head -c 300 "$WORK/err")"
  local merged_at head_ref
  merged_at=$(jq -r '.merged_at // empty' "$WORK/pr.json")
  [ -n "$merged_at" ] || die 3 "PR #$PR of $REPO is not merged — only a merged PR can have been reverted or after-fixed"
  head_ref=$(jq -r '.head.ref // ""' "$WORK/pr.json")
  case "$head_ref" in
    "$RUNNER_BRANCH_PREFIX"*) ;;
    *) warn "PR #$PR head '$head_ref' is not a runner branch ($RUNNER_BRANCH_PREFIX…) — the case is stored anyway" ;;
  esac

  # ---- the revert / after-fix ----
  local fix_refs kind=""
  if [ "${#FIXES[@]}" -gt 0 ]; then
    fix_refs=$(printf '%s\n' "${FIXES[@]}" | jq -R . | jq -sc 'map(if test("^[0-9]+$") then {kind: "number", ref: tonumber} else {kind: "commit", ref: .} end)')
  else
    local scan
    scan=$(fix_rate_scan "$merged_at" 10 "$REPO")
    if [ "$(jq -r '.[0].error // empty' <<<"$scan")" != "" ]; then
      die 3 "looking up the revert/after-fix of $REPO failed ($(jq -r '.[0].error' <<<"$scan")) — pass --fix to name it"
    fi
    fix_refs=$(jq -c --arg n "$PR" '.[0].reverted_by[$n] // empty' <<<"$scan")
    if [ -n "$fix_refs" ]; then kind="reverted"
    else
      fix_refs=$(jq -c --arg n "$PR" '.[0].fixed_by[$n] // empty' <<<"$scan")
      [ -n "$fix_refs" ] && kind="fixed"
    fi
    [ -n "$fix_refs" ] || die 3 "no revert or after-fix of PR #$PR found since its merge ($merged_at) — pass --fix <number|sha> to name it"
  fi

  # Resolve each ref: its kind (number → pr or issue), whether it is a revert,
  # and the files it changed. An issue changed no files.
  local refs_resolved='[]' r rk rv title files is_revert any_revert=0 fix_files=""
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    rk=$(jq -r '.kind' <<<"$r"); rv=$(jq -r '.ref' <<<"$r")
    is_revert=0 files=""
    case "$rk" in
      commit)
        gh_get "repos/$REPO/commits/$rv" > "$WORK/ref.json" \
          || die 3 "reading commit $rv of $REPO failed: $(head -c 300 "$WORK/err")"
        jq -r '.commit.message // ""' "$WORK/ref.json" | head -n 1 | grep -q '^Revert' && is_revert=1
        files=$(jq -r '.files[]?.filename' "$WORK/ref.json")
        rv=$(jq -r '.sha' "$WORK/ref.json")
        ;;
      *)
        gh_get "repos/$REPO/issues/$rv" > "$WORK/ref.json" \
          || die 3 "reading #$rv of $REPO failed: $(head -c 300 "$WORK/err")"
        title=$(jq -r '.title // ""' "$WORK/ref.json")
        case "$title" in Revert*) is_revert=1 ;; esac
        if jq -e '.pull_request != null' "$WORK/ref.json" >/dev/null 2>&1; then
          rk="pr"
          gh_get "repos/$REPO/pulls/$rv/files?per_page=100" > "$WORK/ref-files.json" \
            || die 3 "reading the files of PR #$rv of $REPO failed: $(head -c 300 "$WORK/err")"
          files=$(jq -r '.[]?.filename' "$WORK/ref-files.json")
        else
          rk="issue"
        fi
        ;;
    esac
    [ "$is_revert" -eq 1 ] && any_revert=1
    [ -n "$files" ] && fix_files="${fix_files}${files}"$'\n'
    refs_resolved=$(jq -c --arg k "$rk" --arg v "$rv" '. + [{kind: $k, ref: (if $k == "commit" then $v else ($v | tonumber) end)}]' <<<"$refs_resolved")
  done < <(jq -c '.[]' <<<"$fix_refs")
  [ -n "$kind" ] || { [ "$any_revert" -eq 1 ] && kind="reverted" || kind="fixed"; }

  # ---- known locations ----
  local known='[]' loc parsed p l
  if [ "${#LOCATIONS[@]}" -gt 0 ]; then
    for loc in "${LOCATIONS[@]}"; do
      parsed=$(review_eval_parse_location "$loc")
      p="${parsed%%	*}" l="${parsed#*	}"
      [ -n "$p" ] || die 1 "--location needs a path: $loc"
      known=$(jq -c --arg p "$p" --arg l "$l" '. + [{path: $p, line: (if $l == "" then null else ($l | tonumber) end)}]' <<<"$known")
    done
  else
    [ "$kind" = "reverted" ] && die 3 "PR #$PR was reverted: the revert changes every file of the PR and locates nothing — name the defect with --location <path[:line]>"
    gh_get "repos/$REPO/pulls/$PR/files?per_page=100" > "$WORK/pr-files.json" \
      || die 3 "reading the files of PR #$PR of $REPO failed: $(head -c 300 "$WORK/err")"
    known=$(jq -c --arg fx "$fix_files" '
      ($fx | split("\n") | map(select(length > 0))) as $fix
      | [ .[]?.filename | select(. as $f | $fix | index($f)) ] | unique | map({path: ., line: null})' \
      "$WORK/pr-files.json")
    [ "$(jq 'length' <<<"$known")" -gt 0 ] \
      || die 3 "the after-fix of PR #$PR shares no file with it — name the defect with --location <path[:line]>"
  fi

  # ---- the issue the PR implemented, as the gate's GATE_CONTEXT would carry it ----
  local issue_n issue_context=""
  issue_n=$(escape_trace_issue_from_branch "$head_ref")
  if [ -n "$issue_n" ] && gh_get "repos/$REPO/issues/$issue_n" > "$WORK/issue.json"; then
    issue_context=$(jq -r '"### \(.title // "")\n\n\(.body // "")"' "$WORK/issue.json")
  else
    [ -n "$issue_n" ] && warn "reading issue #$issue_n failed — the PR's own title and body stand in for it"
    issue_context=$(jq -r '"### \(.title // "")\n\n\(.body // "")"' "$WORK/pr.json")
  fi

  local doc
  doc=$(jq -n --slurpfile pr "$WORK/pr.json" --arg repo "$REPO" --arg kind "$kind" \
          --arg ctx "$issue_context" --argjson refs "$refs_resolved" --argjson known "$known" \
          --arg note "$NOTE" --arg now "$(date -u +%FT%TZ)" '
    $pr[0] as $p
    | {schema_version: 1, repo: $repo, pr: $p.number, kind: $kind,
       base_ref: $p.base.ref, base_sha: $p.base.sha, head_sha: $p.head.sha,
       head_ref: $p.head.ref, merged_at: $p.merged_at, title: ($p.title // ""),
       issue_context: $ctx, fix_refs: $refs, known_locations: $known,
       note: (if $note == "" then null else $note end),
       confirmed_by_human: true, added_at: $now}')

  {
    echo "case:      $id"
    echo "PR:        $REPO#$PR — $(jq -r '.title' <<<"$doc")"
    echo "kind:      $kind (by $(jq -r '[.fix_refs[] | if .kind == "commit" then .ref[0:7] else "#\(.ref)" end] | join(", ")' <<<"$doc"))"
    echo "locations: $(jq -r '[.known_locations[] | if .line == null then .path else "\(.path):\(.line)" end] | join(", ")' <<<"$doc")"
    echo "file:      $case_file"
  } >&2

  if [ "$DRY_RUN" -eq 1 ]; then
    echo "review-eval: --dry-run — nothing written" >&2
    printf '%s\n' "$doc"
    return 0
  fi

  mkdir -p "$CASES_DIR" || die 2 "cannot create $CASES_DIR"
  # atomic-write: a temp file in the SAME directory and a rename, so `run`
  # never reads a half-written case.
  local tmp
  tmp=$(mktemp "$CASES_DIR/.$id.json.tmp.XXXXXX") || die 2 "cannot write into $CASES_DIR"
  printf '%s\n' "$doc" > "$tmp" || { rm -f "$tmp"; die 2 "writing $tmp failed"; }
  review_eval_case_valid "$tmp" || { rm -f "$tmp"; die 3 "the derived case is not valid (see above)"; }
  mv -f "$tmp" "$case_file" || { rm -f "$tmp"; die 2 "renaming into $case_file failed"; }
  echo "review-eval: case $id written" >&2
}

# _case_files — every case file named by --case, or all of them.
_case_files() {
  local id
  if [ "${#CASES[@]}" -gt 0 ]; then
    for id in "${CASES[@]}"; do printf '%s\n' "$CASES_DIR/$id.json"; done
  else
    find "$CASES_DIR" -maxdepth 1 -type f -name '*.json' ! -name '.*' 2>/dev/null | sort
  fi
}

# =============================================================================
# list
# =============================================================================
cmd_list() {
  local files f
  files=$(_case_files)
  [ -n "$files" ] || die 2 "no cases in $CASES_DIR"
  printf 'case\tkind\tlocations\tadded_at\tnote\n'
  while IFS= read -r f; do
    if ! review_eval_case_valid "$f"; then continue; fi
    jq -r --arg id "$(basename "$f" .json)" \
      '[$id, .kind, ([.known_locations[] | if .line == null then .path else "\(.path):\(.line)" end] | join(",")), .added_at, (.note // "")] | @tsv' "$f"
  done <<<"$files"
}

# =============================================================================
# run
# =============================================================================
_timeout_prefix() {
  local bin
  bin=$(preflight_timeout_bin)
  [ -n "$bin" ] && printf '%s %s' "$bin" "$RUN_ISSUES_REVIEW_EVAL_GIT_TIMEOUT"
}

# _verify_findings <case-file> <case-dir> <clone> <out-file> — the gate's verify
# pass (GATE_VERIFY, pr-watch.sh's _pr_gate_verify) on the review's findings:
# each one alone, in a fresh call, with the gate's verifier prompt. Writes the
# kept findings (CONFIRMED / UNSURE, and every one whose verifier failed: a
# finding must not vanish because its verifier did) to <case-dir>/kept and the
# set-aside ones as "<verdict>|<reason>|<row>" to <case-dir>/set-aside.
_verify_findings() {
  local cf="$1" case_dir="$2" clone="$3" out="$4" row i=0 step prompt verdict
  : > "$case_dir/kept"; : > "$case_dir/set-aside"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    i=$((i + 1))
    step="$GATE_VERIFY_STEP-$i"
    prompt="$case_dir/$step.prompt"
    verdict=""
    if merge_gate_verify_render "$SCRIPT_DIR/prompts/$GATE_VERIFY_STEP.md" "$prompt" "$row" \
         PR_NUMBER="$(jq -r '.pr' "$cf")" BRANCH="$(jq -r '.head_ref // "-"' "$cf")" \
         BASE_REF="$(jq -r '.base_ref' "$cf")" HEAD_SHA="$(jq -r '.head_sha' "$cf")" \
         REMOTE="origin" GATE_TITLE="$GATE_TITLE" \
         GATE_CONTEXT="$(jq -r '.issue_context' "$cf")" 2>/dev/null; then
      if ( cd "$clone" && RUN_ISSUES_CLAUDE_TIMEOUT="$RUN_ISSUES_REVIEW_EVAL_TIMEOUT" \
             call_claude "$case_dir" "$step" "$prompt" ) </dev/null >&2; then
        verdict=$(merge_gate_verify_verdict "$case_dir/$step.out" "$MERGE_GATE_VERIFY_VERDICTS")
      fi
    fi
    if merge_gate_verify_sets_aside "$verdict"; then
      printf '%s|%s|%s\n' "$verdict" "$(merge_gate_verify_reason "$case_dir/$step.out")" "$row" >> "$case_dir/set-aside"
    else
      printf '%s\n' "$row" >> "$case_dir/kept"
    fi
  done < <(merge_gate_findings "$out" 2>/dev/null)
}

# _prepare_clone <case-file> <dir> — a fresh clone at the case's head with
# refs/remotes/origin/<base_ref> at its base. rc 1 with the reason on stdout.
_prepare_clone() {
  local cf="$1" dir="$2" repo pr base_ref base_sha head_sha src="" tp
  repo=$(jq -r '.repo' "$cf"); pr=$(jq -r '.pr' "$cf")
  base_ref=$(jq -r '.base_ref' "$cf"); base_sha=$(jq -r '.base_sha' "$cf"); head_sha=$(jq -r '.head_sha' "$cf")
  tp=$(_timeout_prefix)
  # shellcheck disable=SC2086  # deliberate split of "<bin> <secs>"
  if [ -n "$LOCAL_CLONE" ] && [ "$LOCAL_CLONE_REPO" = "$repo" ]; then
    src="$LOCAL_CLONE"
    $tp git clone -q --no-checkout --no-hardlinks "$src" "$dir" >"$dir.log" 2>&1 \
      || { echo "kloonaus paikallisesta kloonista epäonnistui"; return 1; }
  else
    src="https://github.com/$repo.git"
    $tp git clone -q --no-checkout --filter=blob:none "$src" "$dir" >"$dir.log" 2>&1 \
      || { echo "kloonaus GitHubista epäonnistui"; return 1; }
  fi
  # The reviewer runs with permissions skipped in this clone, and its origin is
  # the source (GitHub or the local clone): disable push to it so a misbehaving
  # review cannot write back. Fetches below still read from it.
  git -C "$dir" remote set-url --push origin "review-eval-push-disabled" \
    || { echo "kloonin push-esto epäonnistui"; return 1; }
  # The head may live only under the PR ref once its branch is deleted.
  if ! git -C "$dir" cat-file -e "$head_sha^{commit}" 2>/dev/null; then
    $tp git -C "$dir" fetch -q origin "+refs/pull/$pr/head:refs/review-eval/head" >>"$dir.log" 2>&1 \
      || $tp git -C "$dir" fetch -q origin "$head_sha" >>"$dir.log" 2>&1
  fi
  git -C "$dir" cat-file -e "$head_sha^{commit}" 2>/dev/null || { echo "head-committia $head_sha ei saatu"; return 1; }
  if ! git -C "$dir" cat-file -e "$base_sha^{commit}" 2>/dev/null; then
    $tp git -C "$dir" fetch -q origin "$base_sha" >>"$dir.log" 2>&1
  fi
  git -C "$dir" cat-file -e "$base_sha^{commit}" 2>/dev/null || { echo "base-committia $base_sha ei saatu"; return 1; }
  if ! git -C "$dir" update-ref "refs/remotes/origin/$base_ref" "$base_sha" \
     || ! git -C "$dir" checkout -q --detach "$head_sha" >>"$dir.log" 2>&1; then
    echo "kloonin valmistelu epäonnistui"; return 1
  fi
}

cmd_run() {
  case "$GATE" in
    review|security) ;;
    semantic) die 1 "--gate semantic is not supported: it compares sibling PRs a stored case does not have" ;;
    *) die 1 "unknown --gate: $GATE (want review or security)" ;;
  esac
  local id
  for id in ${CASES[@]+"${CASES[@]}"}; do
    review_eval_id_valid "$id" || die 1 "not a case id: $id (want owner__repo__N)"
    [ -f "$CASES_DIR/$id.json" ] || die 2 "no such case: $id"
  done
  LOCAL_CLONE_REPO=""
  if [ -n "$LOCAL_CLONE" ]; then
    LOCAL_CLONE_REPO=$(resolve_remote_to_owner_repo "$LOCAL_CLONE" origin 2>/dev/null) \
      || die 1 "--local-clone: $LOCAL_CLONE is not a git clone with a github.com origin"
  fi
  local files
  files=$(_case_files)
  [ -n "$files" ] || die 2 "no cases in $CASES_DIR — add one with: review-eval.sh add --repo <owner/repo> --pr <N>"
  local f
  while IFS= read -r f; do review_eval_case_valid "$f" || die 2 "invalid case: $f"; done <<<"$files"

  _merge_gate_spec "$GATE" || die 1 "unknown gate: $GATE"
  local reason
  if reason=$(preflight_claude_cmd_unusable); then
    die 2 "the claude CLI cannot start: $reason"
  fi

  local rows="$WORK/rows.jsonl" n=0
  : > "$rows"
  while IFS= read -r f; do
    n=$((n + 1))
    local cid case_dir clone why="" result matched="" fcount=0 repo pr set_aside=""
    cid=$(basename "$f" .json)
    case_dir="$WORK/case-$n"; clone="$case_dir/clone"
    mkdir -p "$case_dir"
    repo=$(jq -r '.repo' "$f"); pr=$(jq -r '.pr' "$f")
    echo "review-eval: [$n] $cid — $GATE review" >&2
    if why=$(_prepare_clone "$f" "$clone"); then
      local scanner_results="Tälle portille ei ole deterministisiä skannereita."
      if [ "$GATE_SCANNERS" = 1 ]; then
        security_scan diff "$clone" "$case_dir/scan" "origin/$(jq -r '.base_ref' "$f")" >&2 \
          || warn "security scan did not start for $cid"
        scanner_results=$(security_scan_prompt_text "$case_dir/scan")
      fi
      # Same source as the gate (pr-watch.sh): REVIEW.md from the case's base.
      local review_guide=""
      [ "${GATE_REVIEW_GUIDE:-0}" = 1 ] \
        && review_guide=$(review_guide_section "$(review_guide_from_ref "$clone" "origin/$(jq -r '.base_ref' "$f")")")
      render_prompt "$SCRIPT_DIR/prompts/$GATE_REVIEW_STEP.md" "$case_dir/$GATE_REVIEW_STEP.prompt" \
        PR_NUMBER="$pr" BRANCH="$(jq -r '.head_ref // "-"' "$f")" BASE_REF="$(jq -r '.base_ref' "$f")" \
        HEAD_SHA="$(jq -r '.head_sha' "$f")" REMOTE="origin" SCANNER_RESULTS="$scanner_results" \
        GATE_CONTEXT="$(jq -r '.issue_context' "$f")" REVIEW_GUIDE="$review_guide"
      local arc=0
      ( cd "$clone" && RUN_ISSUES_CLAUDE_TIMEOUT="$RUN_ISSUES_REVIEW_EVAL_TIMEOUT" \
          call_claude "$case_dir" "$GATE_REVIEW_STEP" "$case_dir/$GATE_REVIEW_STEP.prompt" ) </dev/null >&2 || arc=$?
      # The gate's verify pass runs on the reviewer's findings before they may
      # hold; the replay judges what is left, so the found rate measures what
      # the gate actually holds on (scanner rows never count, see the docs).
      local verdict
      local -a kept_arg=()
      if [ "$arc" -eq 0 ] && [ "${GATE_VERIFY:-0}" = 1 ] \
         && [ "$(merge_gate_parse "$case_dir/$GATE_REVIEW_STEP.out" "$case_dir/$GATE_REVIEW_STEP.exit")" = findings ]; then
        _verify_findings "$f" "$case_dir" "$clone" "$case_dir/$GATE_REVIEW_STEP.out"
        kept_arg=("$case_dir/kept")
        set_aside=$(cat "$case_dir/set-aside")
      fi
      verdict=$(review_eval_judge "$case_dir/$GATE_REVIEW_STEP.out" "$case_dir/$GATE_REVIEW_STEP.exit" "$f" ${kept_arg[@]+"${kept_arg[@]}"})
      result=$(printf '%s\n' "$verdict" | head -n 1)
      matched=$(printf '%s\n' "$verdict" | tail -n +2)
      [ "$arc" -ne 0 ] && { result="launch_failed"; matched=""; set_aside=""; why="katselmointiagentti päättyi virheeseen (rc=$arc)"; }
      [ "$result" = launch_failed ] && [ -z "$why" ] && why="katselmuksen tulos oli tyhjä tai jäsentymätön"
      fcount=$(merge_gate_findings "$case_dir/$GATE_REVIEW_STEP.out" 2>/dev/null | grep -c . || true)
    else
      result="launch_failed"
    fi
    jq -nc --arg c "$cid" --arg r "$repo" --argjson p "$pr" --arg g "$GATE" --arg res "$result" \
      --arg m "$matched" --argjson fc "${fcount:-0}" --arg why "$why" --arg sa "$set_aside" \
      '{case: $c, repo: $r, pr: $p, gate: $g, result: $res,
        matched: ($m | split("\n") | map(select(length > 0))), findings_count: $fc,
        set_aside: ($sa | split("\n") | map(select(length > 0))),
        why: (if $why == "" then null else $why end)}' >> "$rows"
    rm -rf "$clone" "$clone.log"
  done <<<"$files"

  local doc
  doc=$(jq -s --arg g "$GATE" '
    {gate: $g, reviewer: "claude", cases: .,
     summary: ({total: length,
                found: (map(select(.result == "found")) | length),
                missed: (map(select(.result == "missed")) | length),
                launch_failed: (map(select(.result == "launch_failed")) | length)}
               | . + {found_rate: (if (.found + .missed) == 0 then null
                                   else ((.found * 100 / (.found + .missed)) | floor) / 100 end)}),
     limitation: "Osuma ratkaistaan sijainnista (tiedosto ja rivi ±toleranssi), ei löydöksen kuvauksesta: tulos kertoo, osoittiko katselmoija vian paikkaan, ei sitä, kuvasiko se vian oikein."}' "$rows")

  if [ "$JSON_MODE" -eq 1 ]; then
    printf '%s\n' "$doc"
  else
    printf 'case\tgate\tresult\tmatched\tfindings\tset_aside\n'
    jq -r '.cases[] | [.case, .gate, .result, (.matched | length), .findings_count, (.set_aside | length)] | @tsv' <<<"$doc"
    jq -r '.cases[] | select(.why != null) | "  \(.case): \(.why)"' <<<"$doc"
    jq -r '.summary | "found \(.found)/\(.found + .missed) (\(if .found_rate == null then "-" else "\(.found_rate * 100 | floor) %" end)), launch_failed \(.launch_failed), total \(.total)"' <<<"$doc"
    jq -r '.limitation' <<<"$doc"
  fi

  local missed lf
  missed=$(jq '.summary.missed' <<<"$doc"); lf=$(jq '.summary.launch_failed' <<<"$doc")
  [ "$missed" -gt 0 ] && return 5
  [ "$lf" -gt 0 ] && return 6
  return 0
}

case "$CMD" in
  add) cmd_add ;;
  list) cmd_list ;;
  run) cmd_run ;;
esac
exit $?
