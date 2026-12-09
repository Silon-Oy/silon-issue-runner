#!/usr/bin/env bash
# poller.sh — host-gated auto-run poller for /run-issues.
#
# Iterates the watchlist (RUN_ISSUES_WATCHLIST, else
# $HOME/.config/run-issues/watchlist.json, else the legacy dotfiles path), and
# for each repo with at least one unclaimed issue that matches the
# configured labels, launches a DETACHED tmux session running
# `orchestrate.sh` in auto mode.
#
# This script must be safe to run multiple times in parallel — the
# per-issue lock in lib/locking.sh prevents double-runs, and tmux
# session names are unique per issue (so the second one fails fast).
#
# StartInterval in the LaunchAgent: 300s.

set -euo pipefail

# --- Configuration resolution ------------------------------------------------
# The order below is load-bearing and documented in
# docs/diagrams/poller-config-resolution.mmd.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Windows/Git Bash: give `jq` its --binary flag so its output is LF, not CRLF.
# Sourced before any other library because they all read jq output (lib/jq-binary.sh).
# shellcheck source=lib/jq-binary.sh
. "$SCRIPT_DIR/lib/jq-binary.sh"

# The package root. Read from the environment ONLY (never from poller.env),
# because it must be known before any file is sourced. It exists as a test
# injection point, the way RUN_ISSUES_CLAUDE_HOME does for install.sh — in
# normal use SCRIPT_DIR is already correct and nobody needs to set this.
RUN_ISSUES_HOME="${RUN_ISSUES_HOME:-$SCRIPT_DIR}"

# shellcheck source=lib/poller-config.sh
. "${RUN_ISSUES_HOME}/lib/poller-config.sh"

# default_log_dir (issue #216). Sourced here because LOG_DIR is resolved above
# the host gate, which is above everything else. Functions only; no top-level
# work, so sourcing it on a foreign machine still creates nothing.
# shellcheck source=lib/paths.sh
. "${RUN_ISSUES_HOME}/lib/paths.sh"
# shellcheck source=lib/git-repo.sh
. "${RUN_ISSUES_HOME}/lib/git-repo.sh"

# rotate_log_if_big (issue #65). Sourced here — before the exec redirect below —
# because rotating .stdout.log/.stderr.log AFTER their fds are opened would leave
# the fd writing to the moved inode. Defines one function; no top-level work.
# shellcheck source=lib/log-rotate.sh
. "${RUN_ISSUES_HOME}/lib/log-rotate.sh"

# rate_limit_* (issue #126). Sourced here so the backoff gate below can run
# before the first gh call of the tick. Defines functions only; no top-level work.
# shellcheck source=lib/rate-limit.sh
. "${RUN_ISSUES_HOME}/lib/rate-limit.sh"

# usage_limit_* (issue #294). The machine-wide Claude usage-limit gate: while it
# is in force this tick starts no claude work. Defines functions only.
# shellcheck source=lib/usage-limit.sh
. "${RUN_ISSUES_HOME}/lib/usage-limit.sh"

# claude_profiles_* (issue #452). With several Claude subscriptions the gate
# below is computed from the per-profile state, not read from the machine file.
# Sources usage-limit.sh again (idempotent). Defines functions only.
# shellcheck source=lib/claude-profiles.sh
. "${RUN_ISSUES_HOME}/lib/claude-profiles.sh"

# host_gate_notice (issue #152 follow-up). Sourced here because the host gate
# below runs before any log path is opened and still has to be able to report a
# missing host list. Defines one function; no top-level work.
# shellcheck source=lib/host-gate-notice.sh
. "${RUN_ISSUES_HOME}/lib/host-gate-notice.sh"

# runner_host (issue #213). Sourced above the gate because the gate is its first
# caller. Defines functions only; no top-level work.
# shellcheck source=lib/host.sh
. "${RUN_ISSUES_HOME}/lib/host.sh"

# Machine configuration. launchd hands an agent no environment of its own and
# the login files hold nothing run-issues-specific, so this file is the only
# channel through which a machine can configure its pollers. It is sourced, so
# the FILE WINS over an inherited environment variable — the same idiom
# pr-watch.sh uses for its own env file.
#
# Deliberately not ~/.config/run-issues/env: that file holds secrets, which the
# orchestrator and the watcher source themselves. A poller needs none of them,
# and it logs copiously.
POLLER_ENV_FILE="${RUN_ISSUES_POLLER_ENV_FILE:-${HOME}/.config/run-issues/poller.env}"
if [ -f "$POLLER_ENV_FILE" ]; then
  set +eu
  # shellcheck disable=SC1090
  . "$POLLER_ENV_FILE"
  set -eu
fi

# Resolved above the gate, created below it. Reading a variable makes nothing,
# so the foreign-machine branch still leaves no trace on disk — but the unset
# branch needs the path to report itself into.
LOG_DIR="${RUN_ISSUES_LOG_DIR:-$(default_log_dir)}"

# Host gate. Bail out silently on a machine that was never configured to run
# the pollers, so that deploying the LaunchAgent somewhere else does nothing.
# This runs BEFORE any path is created: an unknown host must not so much as
# make a log directory.
#
# There is no default host list (#152). Unset and "set but matching nothing"
# are different failures and are reported differently: the first is an operator
# error on THIS machine and says so, the second is a foreign machine, where
# silence is the feature. Both exit 0 — a non-zero exit here would only make
# launchd retry a decision that will not change until a human edits poller.env.
#
# The unset branch reports through host_gate_notice rather than a bare `>&2`,
# because under a LaunchAgent stderr is not connected yet at this point: the
# redirect below is what connects it, and it deliberately comes after the gate.
# The notice therefore also appends to the poller's own log, which is where the
# question "why has nothing run?" gets asked.
HOST=$(runner_host)
THIS_HOST="$HOST"
if [ -z "${RUN_ISSUES_POLLER_HOSTS:-}" ]; then
  host_gate_notice \
    "$(poller_host_unset_message RUN_ISSUES_POLLER_HOSTS "$POLLER_ENV_FILE" "$HOST")" \
    "${LOG_DIR}/run-issues-poller.log"
  exit 0
fi
poller_host_allowed "$HOST" "$RUN_ISSUES_POLLER_HOSTS" || exit 0

mkdir -p "$LOG_DIR"
LOG="${LOG_DIR}/run-issues-poller.log"
RUNS_LOG="${LOG_DIR}/run-issues-poller.runs.log"

# Size-based log rotation (issue #65). At the start of the tick, before the first
# write and before the exec redirect below, rotate any of the four log files that
# has grown past RUN_ISSUES_LOG_MAX_BYTES (default 10 MB; 0 disables). One .1
# generation is kept. The .stdout/.stderr rotation MUST precede the exec below.
RUN_ISSUES_LOG_MAX_BYTES="${RUN_ISSUES_LOG_MAX_BYTES:-10485760}"
rotate_log_if_big "$LOG"                                    "$RUN_ISSUES_LOG_MAX_BYTES"
rotate_log_if_big "$RUNS_LOG"                               "$RUN_ISSUES_LOG_MAX_BYTES"
rotate_log_if_big "${LOG_DIR}/run-issues-poller.stdout.log" "$RUN_ISSUES_LOG_MAX_BYTES"
rotate_log_if_big "${LOG_DIR}/run-issues-poller.stderr.log" "$RUN_ISSUES_LOG_MAX_BYTES"

# The plists carry no StandardOutPath/StandardErrorPath keys, because launchd
# performs no variable expansion in them. The poller therefore owns all four of
# its log paths itself. Not on a TTY: a manual run must still print.
if [ ! -t 1 ]; then
  exec >>"${LOG_DIR}/run-issues-poller.stdout.log" 2>>"${LOG_DIR}/run-issues-poller.stderr.log"
fi

# The pre-package layout. A fallback only — never a primary path — so that a
# machine whose watchlist still lives in the dotfiles tree keeps working.
LEGACY_DOTFILES_DIR="${HOME}/dotfiles"

ORCH="${RUN_ISSUES_HOME}/orchestrate.sh"

WATCHLIST_CONFIG="${HOME}/.config/run-issues/watchlist.json"
WATCHLIST_LEGACY="${LEGACY_DOTFILES_DIR}/machine-studio/run-issues-watchlist.json"
WATCHLIST_TRIED="${RUN_ISSUES_WATCHLIST:-${WATCHLIST_CONFIG}, ${WATCHLIST_LEGACY}}"

# preflight_have is the shared command-presence probe (lib/preflight.sh) behind
# the gh/jq/tmux checks below, so tool detection lives in one place. Sourced
# here — after the host gate, right before its first use — and unguarded like
# the poller's other libs: a lib that failed to resolve must fail loudly, not
# limp on with `command not found` deep inside a scan. Pure functions, no
# top-level work.
# shellcheck source=lib/preflight.sh
. "${RUN_ISSUES_HOME}/lib/preflight.sh"
# critical_deploy_pending: scan_finished holds a closed run's teardown until the
# PR watcher has made its post-merge deploy decision (issue #506). Functions only.
# shellcheck source=lib/critical-deploy.sh
. "${RUN_ISSUES_HOME}/lib/critical-deploy.sh"

# Hard requirements; bail fast if anything is missing.
WATCHLIST=$(poller_resolve_watchlist "${RUN_ISSUES_WATCHLIST:-}" "$WATCHLIST_CONFIG" "$WATCHLIST_LEGACY") \
  || { echo "$(date -u +%FT%TZ) poller: watchlist missing, tried: $WATCHLIST_TRIED" >> "$LOG"; exit 0; }
[ -x "$ORCH" ]      || { echo "$(date -u +%FT%TZ) poller: orchestrator not executable at $ORCH" >> "$LOG"; exit 0; }
preflight_have gh     || { echo "$(date -u +%FT%TZ) poller: gh not in PATH" >> "$LOG"; exit 0; }
preflight_have jq     || { echo "$(date -u +%FT%TZ) poller: jq not in PATH" >> "$LOG"; exit 0; }
preflight_have tmux   || { echo "$(date -u +%FT%TZ) poller: tmux not in PATH" >> "$LOG"; exit 0; }

if ! jq -e . "$WATCHLIST" >/dev/null 2>&1; then
  echo "$(date -u +%FT%TZ) poller: watchlist is not valid JSON" >> "$LOG"
  exit 0
fi

GLOBAL_MAX=$(jq -r '.global_max_concurrent // 2' "$WATCHLIST")
# The raw watchlist-wide default. The fallback chain that turns it (and the per
# repo `labels`) into the pickup label set lives in poller_pick_labels, so the
# built-in `auto-run` default is not spelled out a second time here.
DEFAULT_LABELS=$(jq -r '(.default_labels // []) | map(select(type == "string" and length > 0)) | join(",")' "$WATCHLIST")
RUN_ISSUES_MAX_RETRIES="${RUN_ISSUES_MAX_RETRIES:-1}"
RUN_ISSUES_MAX_CLARIFICATIONS="${RUN_ISSUES_MAX_CLARIFICATIONS:-3}"
RUN_ISSUES_CLEAN_LABEL="${RUN_ISSUES_CLEAN_LABEL:-auto-clean}"
# The sibling teardown label (issue #202). auto-reset runs the SAME teardown as
# auto-clean and then leaves the issue OPEN, so pickup starts the run over from a
# clean base. Two labels, one mechanism — see lib/teardown.sh.
RUN_ISSUES_RESET_LABEL="${RUN_ISSUES_RESET_LABEL:-auto-reset}"
# Liveness threshold for scan_stalled: if state.jsonl's last event timestamp
# (or run.json.started_at as fallback) is older than this, the run is treated
# as stalled — its tmux session is killed and the run finalized as
# blocked/stalled_in_<current_state>. The bound MUST exceed the longest
# legitimate single-phase claude call so a slow-but-progressing run is not
# killed mid-flight; the default 3600s aligns with claude-call.sh's own
# timeout (after which it finalizes via finalize_timeout and writes an event,
# resetting the staleness clock).
RUN_ISSUES_STALE_AFTER="${RUN_ISSUES_STALE_AFTER:-3600}"
AUTO_CLEAN="${RUN_ISSUES_HOME}/auto-clean.sh"
AUTO_RESET="${RUN_ISSUES_HOME}/auto-reset.sh"
# cleanup-run.sh tears down a run WITHOUT closing the issue — the retry path for
# an answered blocked run (issue #57) uses it, not auto-clean.sh (which closes).
CLEANUP="${RUN_ISSUES_HOME}/cleanup-run.sh"

# The four libs below are sourced UNGUARDED on purpose. A `[ -f ] && .` guard
# does not abort under `set -e`, so a lib that failed to resolve used to make
# the poller run on without parse_marker, state_finalize, session_suffix or
# labels_add, and surface as `command not found` deep inside a scan. Sourcing
# unguarded fails where the fault actually is.

# parse_marker / detect_answer / fetch_issue_json live in lib/issue.sh; the
# poller needs them for scan_answered. Sourcing is safe — lib/issue.sh only
# defines functions, no top-level work.
LIB_ISSUE="${RUN_ISSUES_HOME}/lib/issue.sh"
# shellcheck source=lib/issue.sh
. "$LIB_ISSUE"

# gha_with_token / gha_enabled live in lib/github-app-auth.sh. Sourcing this
# DEFINES the App-identity wrapper so pick_oldest_candidate, epic_list_open and
# scan_clean's label read route their per-tick LIST reads through the App's rate
# limit instead of the maintainer's personal one (issue #127) — the whole reason
# the runner gets its own quota. It is a benign no-op without App config:
# gha_enabled reads the RUN_ISSUES_GITHUB_APP_* env vars at CALL time (not
# source time, so this reads no secret), and returns 1 unless they are set AND
# the private key is readable, in which case gha_with_token passes straight
# through to bare gh — bit-for-bit the pre-#127 behaviour. The App identity vars
# reach the poller via poller.env (identity config, NOT the key itself — the
# .pem stays a 0600 file referenced by path; see
# examples/run-issues-poller.env.example). Function-only, no top-level work;
# safe to source.
LIB_GHA="${RUN_ISSUES_HOME}/lib/github-app-auth.sh"
# shellcheck source=lib/github-app-auth.sh
. "$LIB_GHA"

# state_finalize / state_event are sourced from lib/state.sh — finalize_stalled
# writes run.json + state.jsonl directly (the orchestrator process is dead by
# the time we tap the session, so there is no other code path to delegate to).
# Pure functions, no top-level work, safe to source.
LIB_STATE="${RUN_ISSUES_HOME}/lib/state.sh"
# shellcheck source=lib/state.sh
. "$LIB_STATE"

# remote_label / session_suffix / repo_slug / resolve_remote_to_owner_repo live
# in lib/git-remote.sh. Used by the (repo × remote) iteration to derive owner/repo
# for `gh --repo` routing and the repo-namespaced tmux session / lock names.
# Pure functions; safe to source.
LIB_GIT_REMOTE="${RUN_ISSUES_HOME}/lib/git-remote.sh"
# shellcheck source=lib/git-remote.sh
. "$LIB_GIT_REMOTE"

# labels_add / labels_ensure live in lib/labels.sh — REST-based label writes
# that do not need the read:project OAuth scope `gh issue edit` demands.
# Pure functions; safe to source.
LIB_LABELS="${RUN_ISSUES_HOME}/lib/labels.sh"
# shellcheck source=lib/labels.sh
. "$LIB_LABELS"

# runner_version / runner_behind_origin / runner_fetch_throttled report which
# runner version is actually executing (issue #32). Pure functions; safe to
# source. Used by the tick-start version banner below.
LIB_VERSION="${RUN_ISSUES_HOME}/lib/version.sh"
# shellcheck source=lib/version.sh
. "$LIB_VERSION"

# _iso_to_epoch lives in lib/status-read.sh (issue #59): status.sh and the
# poller must agree bit-for-bit on how a timestamp becomes epoch seconds, so
# scan_stalled's liveness clock and status.sh's idle_seconds share one
# definition. Pure function + jq-program constants; no top-level work.
LIB_STATUS_READ="${RUN_ISSUES_HOME}/lib/status-read.sh"
# shellcheck source=lib/status-read.sh
. "$LIB_STATUS_READ"

# run_terminate is the safe live-run teardown extracted from finalize_stalled
# (issue #63) so a future stop-run.sh can reuse it without duplicating a
# safety-critical path. finalize_stalled below is now a thin caller. The lib is
# function-only and pulls in its own deps, so sourcing it is safe.
LIB_RUN_TERMINATE="${RUN_ISSUES_HOME}/lib/run-terminate.sh"
# shellcheck source=lib/run-terminate.sh
. "$LIB_RUN_TERMINATE"

# epic_list_open / epic_process_one live in lib/epic.sh (issue #81): the epic
# scan phase below propagates auto-run to an epic's children, escalates stalled
# children to the epic, and announces completion — all idempotently. Pure
# functions (pulls in its own issue.sh/labels.sh deps); safe to source.
LIB_EPIC="${RUN_ISSUES_HOME}/lib/epic.sh"
# shellcheck source=lib/epic.sh
. "$LIB_EPIC"

# audit_kinds / audit_interval_days / audit_due / audit_record live in
# lib/audit-schedule.sh (issue #340): when a whole-repo audit is due for a repo ×
# remote. _dispatch_audit_pass below spawns it. Functions only; safe to source.
# shellcheck source=lib/audit-schedule.sh
. "${RUN_ISSUES_HOME}/lib/audit-schedule.sh"

# epic_log_tick (issue #504, opt-in RUN_ISSUES_EPIC_LOG=1): one numbered event
# log per open epic, written after the repo loop. Functions only; safe to source.
# shellcheck source=lib/epic-log.sh
. "${RUN_ISSUES_HOME}/lib/epic-log.sh"
# epic_notify_tick (issue #509): the log's notification consumer — one run of
# RUN_ISSUES_EPIC_NOTIFY_CMD per new `huomio` event and one per finished epic.
# shellcheck source=lib/epic-notify.sh
. "${RUN_ISSUES_HOME}/lib/epic-notify.sh"

# _running_session_name <prefix> <remote> <repo-slug> <issue>
# Prints the name of an existing tmux session for this (repo, remote, issue) and
# returns 0, or returns 1 when none is running.
#
# Two names are probed (issue #67): the repo-namespaced one this poller version
# spawns, and the legacy repo-agnostic one a session started by the PREVIOUS
# version still carries. Missing the legacy name would be the worst possible
# failure of the rollout — the poller would consider the issue free, take a
# repo-namespaced lock nobody else holds, and run a SECOND orchestrator against
# a live run. `=` forces an exact tmux target match so `run-issues-3` cannot
# prefix-match `run-issues-34`.
_running_session_name() {
  local prefix="$1" remote="$2" slug="$3" issue="$4"
  local s name
  for s in "$(session_suffix "$remote" "$issue" "$slug")" "$(session_suffix "$remote" "$issue")"; do
    name="${prefix}${s}"
    if tmux has-session -t "=$name" 2>/dev/null; then
      printf '%s' "$name"
      return 0
    fi
  done
  return 1
}

# scan_stalled <repo-path> — prints "<issue-number> <run-dir>" lines for runs
# on THIS host whose structural progress has stopped advancing for more than
# RUN_ISSUES_STALE_AFTER seconds. "Structural progress" = state.jsonl's last
# event timestamp; falls back to run.json.started_at when state.jsonl is empty
# (so a run that crashed before its first event is still detectable).
#
# Only the in-progress (status=initialized) runs are stallable. Terminal
# statuses are already finalized; awaiting_review and awaiting_clarification
# wait for documented human action by contract and must NOT be killed under the
# human's feet. Host-gated (same convention as scan_timed_out/scan_answered/
# scan_clean) — a foreign machine's live session is never touched. Pure: no
# tmux kill, no gh call — just selection. The caller (finalize_stalled) does
# the side effects under its own log line.
#
# Multi-remote: scan_stalled does NOT filter by remote — a stalled run on ANY
# remote should be finalized regardless. The run.json .remote field is read by
# finalize_stalled to build the right namespaced tmux session names to kill.
scan_stalled() {
  local repo_path="$1"
  local runs_dir="$repo_path/.claude/run-issues"
  [ -d "$runs_dir" ] || return 0
  local now stale_after rj status host inum rd jsonl last_ts last_epoch age
  now=$(date -u +%s)
  stale_after="${RUN_ISSUES_STALE_AFTER:-3600}"
  shopt -s nullglob
  for rj in "$runs_dir"/*/run.json; do
    # jq's `// "initialized"` default treats a stray null/missing as in-progress
    # — defensive, but only the explicit initialized case proceeds (everything
    # else falls into the catch-all skip).
    status=$(jq -r '.status // "initialized"' "$rj" 2>/dev/null || echo "")
    case "$status" in
      initialized) ;;
      *) continue ;;
    esac
    host=$(jq -r '.host // ""' "$rj" 2>/dev/null || echo "")
    # Empty host = pre-host-field run.json; treat as local (best effort).
    if [ -n "$host" ] && [ "$host" != "$THIS_HOST" ]; then
      continue
    fi
    rd=$(dirname "$rj")
    jsonl="$rd/state.jsonl"
    # Prefer the last state.jsonl event ts (structural progress). Empty file ->
    # fall back to run.json.started_at so a crash-on-init run is still caught.
    last_ts=""
    if [ -s "$jsonl" ]; then
      last_ts=$(tail -n 1 "$jsonl" 2>/dev/null | jq -r '.ts // empty' 2>/dev/null || echo "")
    fi
    [ -n "$last_ts" ] || last_ts=$(jq -r '.started_at // empty' "$rj" 2>/dev/null || echo "")
    [ -n "$last_ts" ] || continue   # nothing comparable — leave it alone
    last_epoch=$(_iso_to_epoch "$last_ts")
    [ -n "$last_epoch" ] || continue
    age=$(( now - last_epoch ))
    [ "$age" -gt "$stale_after" ] || continue
    inum=$(jq -r '.issue_number // empty' "$rj" 2>/dev/null || echo "")
    [ -n "$inum" ] && printf '%s %s\n' "$inum" "$rd"
  done
  # Return 0 regardless: callers capture this in a command substitution under
  # `set -e`, where a trailing-false branch would otherwise abort the caller.
  return 0
}

# finalize_stalled <issue-number> <run-dir> — terminate a stalled run.
#
# Thin wrapper over run_terminate (lib/run-terminate.sh, issue #63): the actual
# teardown — host gate, exact tmux kill, blocked/<reason> finalize + event,
# best-effort needs-human label + situation comment, lock release from the run's
# own recorded identity — lives there so a future stop-run.sh can reuse it. Here
# we only compute the stalled reason (`stalled_in_<current_state>`) and delegate.
# run_terminate reads the issue number from run.json itself, so $1 is unused.
#
# After finalization the run carries terminal status=blocked + label
# needs-human, so subsequent scan_timed_out/scan_answered/scan_stalled passes
# will NOT re-pick it (terminal status). run_terminate deliberately leaves the
# assignment AND the auto-claimed reservation label in place (issue #99), so
# pick_oldest_candidate keeps skipping the issue (-label:auto-claimed) until a
# cleanup releases the reservation — a stalled run stays reserved, exactly as it
# did under the old no:assignee reservation.
finalize_stalled() {
  local run_dir="$2"
  # run_terminate is sourced at the top of poller.sh; the guard here is for the
  # stale-detection test, which extracts this function in isolation and evals it
  # without sourcing the lib. In the poller the guard is always a no-op.
  if ! declare -F run_terminate >/dev/null 2>&1; then
    # shellcheck source=lib/run-terminate.sh
    . "${RUN_ISSUES_HOME:-.}/lib/run-terminate.sh"
  fi
  local current_state
  current_state=$(jq -r '.current_state // "unknown"' "$run_dir/run.json" 2>/dev/null || echo "unknown")
  run_terminate "$run_dir" "stalled_in_${current_state}" "stalled"
}

# scan_timed_out <repo-path> [<remote>] — prints "<issue-number> <run-dir>"
# lines for timed_out runs on THIS host that still have retry budget. Modelled
# on pr-watch.sh's scan_candidates: iterate run.json files, gate on host so we
# never restart a worktree that lives on another machine.
#
# Multi-remote: when <remote> is provided, only emit runs whose run.json
# .remote field matches (empty remote in run.json is treated as "origin", so
# legacy runs are picked up by the default origin iteration). When <remote> is
# omitted (legacy single-arg call), no remote filter is applied — every local
# timed-out run is emitted regardless of remote.
scan_timed_out() {
  local repo_path="$1"
  local want_remote="${2:-}"
  local runs_dir="$repo_path/.claude/run-issues"
  [ -d "$runs_dir" ] || return 0
  local rj status host retry inum rem
  shopt -s nullglob
  for rj in "$runs_dir"/*/run.json; do
    status=$(jq -r '.status // ""' "$rj" 2>/dev/null || echo "")
    [ "$status" = "timed_out" ] || continue
    host=$(jq -r '.host // ""' "$rj" 2>/dev/null || echo "")
    # Empty host = pre-host-field run.json; treat as local (best effort).
    if [ -n "$host" ] && [ "$host" != "$THIS_HOST" ]; then
      continue
    fi
    if [ -n "$want_remote" ]; then
      rem=$(jq -r '.remote // "origin"' "$rj" 2>/dev/null || echo "origin")
      [ "$rem" = "$want_remote" ] || continue
    fi
    retry=$(jq -r '.retry_count // 0' "$rj" 2>/dev/null || echo 0)
    [ "$retry" -lt "$RUN_ISSUES_MAX_RETRIES" ] || continue
    inum=$(jq -r '.issue_number // empty' "$rj" 2>/dev/null || echo "")
    [ -n "$inum" ] && printf '%s %s\n' "$inum" "$(dirname "$rj")"
  done
  # See scan_answered: return 0 so a trailing-false `&&` cannot abort a caller
  # that captures the output in a command substitution under `set -e`.
  return 0
}

# scan_usage_limited <repo-path> [<remote>] [<now-epoch>] — prints
# "<issue-number> <run-dir>" lines for usage_limited runs on THIS host whose
# recorded reset time (run.json usage_limit_reset_at) has passed (issue #294).
# Sibling of scan_timed_out, feeding the same restart loop: the orchestrator's
# --restart resumes both, and a usage-limited run has no retry budget to check —
# the limit says nothing about the task.
#
# A missing or unparseable reset time counts as passed. Fail-OPEN on purpose,
# and safe: the machine-wide gate still holds every restart until the limit's
# own deadline, so the worst case is one more limited call after it, never a
# run parked forever behind a field nobody will write again.
scan_usage_limited() {
  local repo_path="$1"
  local want_remote="${2:-}"
  local now="${3:-$(date +%s)}"
  local runs_dir="$repo_path/.claude/run-issues"
  [ -d "$runs_dir" ] || return 0
  local rj status host reset inum rem
  shopt -s nullglob
  for rj in "$runs_dir"/*/run.json; do
    status=$(jq -r '.status // ""' "$rj" 2>/dev/null || echo "")
    [ "$status" = "usage_limited" ] || continue
    host=$(jq -r '.host // ""' "$rj" 2>/dev/null || echo "")
    if [ -n "$host" ] && [ "$host" != "$THIS_HOST" ]; then
      continue
    fi
    if [ -n "$want_remote" ]; then
      rem=$(jq -r '.remote // "origin"' "$rj" 2>/dev/null || echo "origin")
      [ "$rem" = "$want_remote" ] || continue
    fi
    reset=$(jq -r '.usage_limit_reset_at // ""' "$rj" 2>/dev/null || echo "")
    case "$reset" in ''|*[!0-9]*) reset=0 ;; esac
    # A free Claude profile (issue #452) makes the run's own reset moot: the
    # profile gate already decided claude work may start this tick.
    if [ "${CLAUDE_PROFILES_FREE:-0}" != "1" ]; then
      [ "$reset" -le "$now" ] || continue
    fi
    inum=$(jq -r '.issue_number // empty' "$rj" 2>/dev/null || echo "")
    [ -n "$inum" ] && printf '%s %s\n' "$inum" "$(dirname "$rj")"
  done
  return 0
}

# scan_answered <repo-path> [<remote>] [<owner/repo>] — prints
# "<issue-number> <run-dir>" lines for awaiting_clarification runs on THIS host
# that (a) still have clarification budget and (b) have a fresh human reply on
# the issue. Sibling of scan_timed_out with the same host gate. Kept cheap: it
# only hits the network (fetch_issue_json + parse_marker + detect_answer) for
# LOCAL runs that are actually parked — never a blanket scan of all issues.
#
# Multi-remote: when <remote> is provided, only emit runs whose run.json
# .remote field matches, and route the gh fetch through `gh --repo owner/repo`
# so the right org's API is queried. When omitted, behaves like the legacy
# single-arg version (no remote filter, gh inferred from cwd).
scan_answered() {
  local repo_path="$1"
  local want_remote="${2:-}"
  local owner_repo="${3:-}"
  local runs_dir="$repo_path/.claude/run-issues"
  [ -d "$runs_dir" ] || return 0
  local rj status host round inum repo marker_ts answer rem effective_remote
  shopt -s nullglob
  for rj in "$runs_dir"/*/run.json; do
    status=$(jq -r '.status // ""' "$rj" 2>/dev/null || echo "")
    [ "$status" = "awaiting_clarification" ] || continue
    host=$(jq -r '.host // ""' "$rj" 2>/dev/null || echo "")
    # Empty host = pre-host-field run.json; treat as local (best effort).
    if [ -n "$host" ] && [ "$host" != "$THIS_HOST" ]; then
      continue
    fi
    if [ -n "$want_remote" ]; then
      rem=$(jq -r '.remote // "origin"' "$rj" 2>/dev/null || echo "origin")
      [ "$rem" = "$want_remote" ] || continue
      effective_remote="$want_remote"
    else
      effective_remote="origin"
    fi
    round=$(jq -r '.clarification_round // 0' "$rj" 2>/dev/null || echo 0)
    [ "$round" -lt "$RUN_ISSUES_MAX_CLARIFICATIONS" ] || continue
    inum=$(jq -r '.issue_number // empty' "$rj" 2>/dev/null || echo "")
    [ -n "$inum" ] || continue
    repo=$(jq -r '.repo // empty' "$rj" 2>/dev/null || echo "")
    [ -n "$repo" ] || repo="$repo_path"

    # Network: only for this local, parked run. Find the marker, then a reply.
    local issue_json
    issue_json=$(fetch_issue_json "$repo" "$inum" "$owner_repo" "$effective_remote" 2>>"${RUN_ISSUES_GH_ERR:-/dev/null}" || true)
    [ -n "$issue_json" ] || continue
    local tmp_json
    tmp_json=$(mktemp)
    printf '%s' "$issue_json" > "$tmp_json"
    # Only write-access authors count (issue #343): an untrusted reply emits no
    # line, so --continue never starts and no clarification round is spent. The
    # author cache is the run's own, so a tick costs O(new authors).
    if ! issue_trusted_json "$tmp_json" "$tmp_json" "$repo" "$effective_remote" "$(dirname "$rj")/comment-authors.tsv" "$owner_repo"; then
      rm -f "$tmp_json"; continue
    fi
    marker_ts=$(parse_marker "$tmp_json" | sed -n 's/.*ts=\([^ ]*\).*/\1/p')
    if [ -z "$marker_ts" ]; then rm -f "$tmp_json"; continue; fi
    answer=$(detect_answer "$tmp_json" "$marker_ts")
    rm -f "$tmp_json"
    [ -n "$answer" ] && printf '%s %s\n' "$inum" "$(dirname "$rj")"
  done
  # Return 0 regardless of the last iteration's test: callers may capture this
  # in a command substitution under `set -e`, where a trailing-false `&&` would
  # otherwise abort the caller.
  return 0
}

# scan_blocked_answered <repo-path> [<remote>] [<owner/repo>] — sibling of
# scan_answered for TERMINAL blocked runs (issue #57). Prints
# "<issue-number> <run-dir>" for blocked runs on THIS host whose issue is still
# OPEN and carries a human reply AFTER the run's awaiting-answer marker.
#
# The difference from scan_answered is the mental model, not the plumbing:
#   - status == "blocked" (not awaiting_clarification), and no round cap — the
#     loop guard is structural, not a counter. A reply tears the run down and
#     lets normal pickup start a WHOLE NEW run from a fresh base (a blocked run's
#     worktree is typically branched before the merge that cleared the blocker,
#     so resuming it would build on stale work). If the blocker is still there
#     the new run blocks again and posts a NEW marker, so one reply => at most
#     one retry.
#   - the issue must be OPEN. A blocked run whose issue was closed is done — we
#     never resurrect it. State comes from the SAME fetch used for the marker.
#
# Same host/remote gate and the same parse_marker/detect_answer pair as
# scan_answered. A legacy blocked run finalized before this change carries no
# marker, so parse_marker returns empty and it is skipped silently — never a
# per-tick error or log line.
scan_blocked_answered() {
  local repo_path="$1"
  local want_remote="${2:-}"
  local owner_repo="${3:-}"
  local runs_dir="$repo_path/.claude/run-issues"
  [ -d "$runs_dir" ] || return 0
  local rj status host inum repo marker_ts answer rem effective_remote issue_state
  shopt -s nullglob
  for rj in "$runs_dir"/*/run.json; do
    status=$(jq -r '.status // ""' "$rj" 2>/dev/null || echo "")
    [ "$status" = "blocked" ] || continue
    host=$(jq -r '.host // ""' "$rj" 2>/dev/null || echo "")
    # Empty host = pre-host-field run.json; treat as local (best effort).
    if [ -n "$host" ] && [ "$host" != "$THIS_HOST" ]; then
      continue
    fi
    if [ -n "$want_remote" ]; then
      rem=$(jq -r '.remote // "origin"' "$rj" 2>/dev/null || echo "origin")
      [ "$rem" = "$want_remote" ] || continue
      effective_remote="$want_remote"
    else
      effective_remote="origin"
    fi
    inum=$(jq -r '.issue_number // empty' "$rj" 2>/dev/null || echo "")
    [ -n "$inum" ] || continue
    repo=$(jq -r '.repo // empty' "$rj" 2>/dev/null || echo "")
    [ -n "$repo" ] || repo="$repo_path"

    # Network: only for this local, blocked run. One fetch yields state + comments.
    local issue_json
    issue_json=$(fetch_issue_json "$repo" "$inum" "$owner_repo" "$effective_remote" 2>>"${RUN_ISSUES_GH_ERR:-/dev/null}" || true)
    [ -n "$issue_json" ] || continue
    local tmp_json
    tmp_json=$(mktemp)
    printf '%s' "$issue_json" > "$tmp_json"
    # Closed issue -> the run is done for good; never resurrect it. `state` from
    # fetch_issue_json is "OPEN"/"CLOSED"; a missing field (mocked/old gh) is
    # treated as OPEN so the marker/answer gate still decides.
    issue_state=$(jq -r '.state // "OPEN"' "$tmp_json" 2>/dev/null || echo "OPEN")
    if [ "$issue_state" != "OPEN" ]; then rm -f "$tmp_json"; continue; fi
    # Trusted comments only — same rule and cache as scan_answered.
    if ! issue_trusted_json "$tmp_json" "$tmp_json" "$repo" "$effective_remote" "$(dirname "$rj")/comment-authors.tsv" "$owner_repo"; then
      rm -f "$tmp_json"; continue
    fi
    marker_ts=$(parse_marker "$tmp_json" | sed -n 's/.*ts=\([^ ]*\).*/\1/p')
    if [ -z "$marker_ts" ]; then rm -f "$tmp_json"; continue; fi
    answer=$(detect_answer "$tmp_json" "$marker_ts")
    rm -f "$tmp_json"
    [ -n "$answer" ] && printf '%s %s\n' "$inum" "$(dirname "$rj")"
  done
  # Return 0 regardless (see scan_answered): callers capture this under `set -e`.
  return 0
}

# scan_teardown <repo-path> <remote> <owner/repo> <trigger-label> <skipped-label>
# — prints UNIQUE "<issue-number> <repo-path>" lines for issues that (a) have at
# least one LOCAL run-dir on THIS host (filtered by remote when provided) and
# (b) currently carry <trigger-label> but NOT <skipped-label>.
#
# ONE scan, TWO verbs (issue #202). auto-clean and auto-reset select their
# targets by exactly the same rule and differ only in which two labels they read,
# so the selection lives here once and each verb is a one-line wrapper below.
# Copying the scan per verb would double the cost invariant this function exists
# to protect, in the place where a regression is least visible.
#
# Two phases keep network use minimal (the same discipline as scan_answered):
#   Phase 1 — collect the unique set of issue numbers that have a local run-dir
#             matching the (host, remote) gate. No network.
#   Phase 2 — ONE REST label query for the whole repo, then intersect against
#             phase 1 locally (issue #124, moved to REST by issue #133). The query
#             routes through _issue_gh (issue #127): a per-tick per-repo LIST read
#             whose volume belongs on the App's rate limit, not the
#             maintainer's personal one. Identity does not change the label
#             set it returns.
#
# Phase 2 used to be one `gh issue view` PER unique local issue. That made the
# cost O(historical run-dirs) rather than O(work): measured at 337 GraphQL calls
# per tick across the Studio watchlist (~4000/hour from this function alone),
# which is what exhausted the shared GitHub quota on 2026-08-28 and stalled all
# 18 repos for over ten hours. Asking about the LABEL instead of about every
# issue makes it O(1) per repo while the answer stays identical: the label list
# comes from the issues connection (authoritative), NOT the eventually-consistent
# search index, and the skipped label is read from the same payload.
#
# `--state all` is REQUIRED. A clean target is frequently already closed (PR
# merged => issue auto-closed => run-dir still on disk; the Ohjaamo "Siivoa"
# button targets exactly those). `--state open` would drop them silently —
# measured 2026-08-29: every auto-clean-labelled issue in the org was closed.
# A reset target is normally open, but the flag is shared and harmless there.
#
# COST (CLAUDE.md §5.4). The second verb adds ONE list read per repo per tick,
# not a second scan shape: the "no local run-dirs => no network at all" guard
# below applies to both, so a repo with nothing on this host still makes zero
# calls. tests/test-scan-clean.sh asserts the counts explicitly rather than
# inferring them from the result.
#
# TRUNCATION. gh caps the list at --limit rows, and past that the list is no
# longer proof of ABSENCE. Every local issue the list did not cover is therefore
# resolved with the old targeted `gh issue view`, and a WARNING names the repo.
# Without that fallback the fast path would be a SILENT correctness regression:
# a truncated list would read as "nothing to clean" exactly when there is
# something to clean. The ceiling is real rather than theoretical because the
# label OUTLIVES most of the issues it is added to. auto-clean.sh removes it
# only on the success path, and only best-effort (a failed removal is logged,
# never retried); both non-cleanable exits keep it in place and add
# auto-clean-skipped beside it, so a skipped issue stays labelled until a human
# intervenes — in exactly the closed state `--state all` above deliberately
# includes (measured 2026-08-29: a production repo 100, claude-issue-runner 29).
# bash 3.2 has no associative arrays, so both the unique set and the label map
# are temp files.
scan_teardown() {
  local repo_path="$1"
  local want_remote="${2:-}"
  local owner_repo="${3:-}"
  local trigger_label="$4"
  local skipped_label="$5"
  local runs_dir="$repo_path/.claude/run-issues"
  [ -d "$runs_dir" ] || return 0

  local rj host inum rem
  local seen
  seen=$(mktemp)

  # Phase 1: collect unique LOCAL issue numbers (host-gated, remote-gated).
  shopt -s nullglob
  for rj in "$runs_dir"/*/run.json; do
    host=$(jq -r '.host // ""' "$rj" 2>/dev/null || echo "")
    # Empty host = pre-host-field run.json; treat as local (best effort).
    if [ -n "$host" ] && [ "$host" != "$THIS_HOST" ]; then
      continue
    fi
    if [ -n "$want_remote" ]; then
      rem=$(jq -r '.remote // "origin"' "$rj" 2>/dev/null || echo "origin")
      [ "$rem" = "$want_remote" ] || continue
    fi
    inum=$(jq -r '.issue_number // empty' "$rj" 2>/dev/null || echo "")
    [ -n "$inum" ] && printf '%s\n' "$inum" >> "$seen"
  done

  # Nothing local to intersect (every run-dir belongs to another host or to
  # another remote) => no network at all. Without this guard the repo-wide label
  # query below would ADD a call to repos that previously made none.
  if [ ! -s "$seen" ]; then
    rm -f "$seen"
    return 0
  fi

  # Phase 2: ONE label query for the whole repo. The owner/repo is baked into the
  # REST path (_rest_issues_path) so a non-origin remote hits the right org's API;
  # an empty owner/repo falls back to gh's {owner}/{repo} placeholders, which it
  # substitutes from the cwd's remote.
  local limit="${RUN_ISSUES_CLEAN_SCAN_LIMIT:-200}"
  local labelled rows truncated page chunk got
  truncated=0
  labelled=$(mktemp)
  # REST, not `gh issue list --label` (issue #133): a FILTERED gh issue list
  # routes through GitHub's GraphQL search connection, which was blocked for 27
  # hours on 2026-08-28/29 while REST answered normally. Issue #124 had moved
  # this query from `gh issue view` (unfiltered, unaffected) onto that blocked
  # path as a side effect of collapsing 337 calls into one — the call-count win
  # stands, but the one remaining call has to leave the search connection too.
  #
  # Pagination is explicit and BOUNDED rather than `gh api --paginate`: the
  # label survives every non-cleanable outcome (see the TRUNCATION note above),
  # so it accumulates on closed issues (measured 2026-08-29: a production repo
  # carried 100 of them), and an unbounded walk would grow without limit for a
  # signal whose live set is nearly always empty.
  page=1
  rows=0
  : > "$labelled"
  while [ "$rows" -lt "$limit" ]; do
    chunk=$(
      cd "$repo_path"
      _issue_gh --remote "$want_remote" -- api "$(_rest_issues_path "$owner_repo" "labels=${trigger_label}&state=all&per_page=100&page=${page}")" \
        --jq '.[] | select(.pull_request == null) | "\(.number)\t\([.labels[].name] | join(","))"' \
        2>>"${RUN_ISSUES_GH_ERR:-/dev/null}"
    ) || break
    [ -n "$chunk" ] || break
    printf '%s\n' "$chunk" >> "$labelled"
    got=$(printf '%s\n' "$chunk" | grep -c .) || got=0
    rows=$((rows + got))
    [ "$got" -lt 100 ] && break
    page=$((page + 1))
  done
  if [ "$rows" -ge "$limit" ] 2>/dev/null; then
    truncated=1
    printf '%s scan_teardown: WARNING %s carries >= %s "%s" issues — list truncated, falling back to per-issue reads for uncovered runs\n' \
      "$(date -u +%FT%TZ)" "${owner_repo:-$repo_path}" "$limit" "$trigger_label" >&2
  fi

  local n labels tab
  tab=$(printf '\t')
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    if grep -q "^${n}${tab}" "$labelled"; then
      labels=$(sed -n "s/^${n}${tab}//p" "$labelled" | head -1)
    elif [ "$truncated" -eq 1 ]; then
      # Absence is not proof while the list is truncated — ask about this one.
      labels=$(
        cd "$repo_path"
        _issue_gh --remote "$want_remote" -- api "$(_rest_issue_path "$owner_repo" "$n")" \
          --jq '[.labels[].name] | join(",")' 2>>"${RUN_ISSUES_GH_ERR:-/dev/null}" || echo ""
      )
    else
      # The list is complete and does not mention this issue => not labelled.
      continue
    fi
    # The verb's own skipped label wins: already handed to a human, never
    # re-emit. Each verb has its OWN loop guard so the two teardown verbs can
    # never read each other's state.
    case ",$labels," in
      *,"$skipped_label",*) continue ;;
    esac
    case ",$labels," in
      *,"$trigger_label",*) printf '%s %s\n' "$n" "$repo_path" ;;
    esac
  done < <(sort -u "$seen")

  rm -f "$seen" "$labelled"
  # Return 0 regardless: callers capture this in a command substitution under
  # `set -e`, where a trailing-false branch would otherwise abort the caller.
  return 0
}

# The two teardown verbs, each a name for one label pair. The skipped labels are
# HARDCODED (matching auto-clean.sh / auto-reset.sh) while the trigger labels are
# configurable, exactly as the scripts themselves have it.
scan_clean() { scan_teardown "$1" "${2:-}" "${3:-}" "$RUN_ISSUES_CLEAN_LABEL" "auto-clean-skipped"; }
scan_reset() { scan_teardown "$1" "${2:-}" "${3:-}" "$RUN_ISSUES_RESET_LABEL" "auto-reset-skipped"; }

# _dispatch_teardown_pass <session-prefix> <delegate> <verb> <gerund> — reads
# "<issue> <repo-path>" lines from STDIN (a scan_* wrapper) and launches the
# delegate for each, under the poller's three standing constraints: the
# duplicate-session guard, the repo/remote-scoped session name, and GLOBAL_MAX.
#
# Extracted from the clean pass so the reset pass is a second CALL rather than a
# second copy (issue #202). Reads REMOTE / REPO_SLUG / GLOBAL_MAX / LOG /
# RUNS_LOG from the loop scope, exactly as the inline version did.
_dispatch_teardown_pass() {
  local prefix="$1" delegate="$2" verb="$3" gerund="$4"
  local line issue repo existing suffix session active
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    issue="${line%% *}"
    repo="${line#* }"
    if existing=$(_running_session_name "$prefix" "$REMOTE" "$REPO_SLUG" "$issue"); then
      echo "$(date -u +%FT%TZ) poller: $verb session $existing already running" >> "$LOG"
      continue
    fi
    suffix=$(session_suffix "$REMOTE" "$issue" "$REPO_SLUG")
    session="${prefix}${suffix}"
    active=$(tmux ls 2>/dev/null | grep -c '^run-issues-') || active=0
    if [ "$active" -ge "$GLOBAL_MAX" ]; then
      echo "$(date -u +%FT%TZ) poller: at cap ($active/$GLOBAL_MAX), deferring $verb of issue $issue (remote=$REMOTE)" >> "$LOG"
      break
    fi
    echo "$(date -u +%FT%TZ) poller: $gerund $session for repo=$repo issue=$issue remote=$REMOTE" >> "$LOG"
    tmux new-session -d -s "$session" \
      "'$delegate' --repo '$repo' --issue '$issue' --remote '$REMOTE' 2>&1 | tee -a '$RUNS_LOG'"
  done
  return 0
}

# _dispatch_audit_pass <kind> — starts the whole-repo audit of <kind> for the
# current repo × remote when its interval has passed (issue #340). Reads
# REPO_PATH / REMOTE / REPO_SLUG / WATCHLIST / GLOBAL_MAX / LOG / LOG_DIR /
# RUNS_LOG / ORCH_ENV from the loop scope, like _dispatch_teardown_pass.
#
# Local reads only — no gh call: the interval comes from this repo's watchlist
# entry (`<kind>_audit_interval_days`, #373), else the environment (poller.env
# is already sourced), and .claude/run-issues.json at the remote's default
# branch as the last fetch left it wins over both — that is where the audit
# itself reads its policy. The audit runs detached in tmux, so the tick never
# waits for its agent call, and its session name starts with `run-issues-` so
# it counts against GLOBAL_MAX like every other spawn.
_dispatch_audit_pass() {
  local kind="$1" script var days ref cfg="" state session active now problem wl machine
  # The slug keys both the state file and the session; without one, every repo
  # would share a single "last audited" time.
  [ -n "$REPO_SLUG" ] || return 0
  script=$(audit_kind_script "$kind") || return 0
  var=$(audit_kind_env_var "$kind") || return 0
  if ref=$(git -C "$REPO_PATH" rev-parse --verify -q "refs/remotes/$REMOTE/HEAD" 2>/dev/null); then
    cfg=$(git -C "$REPO_PATH" show "$ref:.claude/run-issues.json" 2>/dev/null || true)
  fi
  state=$(audit_state_file "$LOG_DIR" "$kind" "$REPO_SLUG")
  # The watchlist entry is this machine's per-repo choice and stands in for the
  # environment's value when set, 0 included (#373).
  wl=$(audit_watchlist_interval "$WATCHLIST" "$REPO_PATH" "$kind")
  machine=$(audit_machine_interval "$wl" "${!var:-}")
  problem=$(audit_watchlist_interval_problem "$wl" "$kind")
  if [ -n "$problem" ]; then
    audit_notice "$state" "$LOG" watchlist "$problem for $REPO_PATH (watchlist=$WATCHLIST)"
  else
    audit_notice_clear "$state" watchlist
  fi
  # A config that leaves the audit unscheduled by mistake is logged once (#360,
  # §5.7) — audit_interval_days alone reads it as "off" in silence.
  problem=$(audit_interval_problem "$cfg" "$kind" "$machine")
  if [ -n "$problem" ]; then
    audit_notice "$state" "$LOG" config "$problem in $REPO_PATH (remote=$REMOTE)"
    return 0
  fi
  audit_notice_clear "$state" config
  days=$(audit_interval_days "$cfg" "$kind" "$machine")
  [ -n "$days" ] || return 0
  now=$(date +%s)
  audit_due "$state" "$days" "$now" || return 0
  session=$(audit_session_name "$kind" "$REPO_SLUG")
  if tmux has-session -t "=$session" 2>/dev/null; then
    echo "$(date -u +%FT%TZ) poller: audit session $session already running" >> "$LOG"
    return 0
  fi
  if [ ! -x "${RUN_ISSUES_HOME}/$script" ]; then
    audit_notice "$state" "$LOG" script "$kind audit script not executable at ${RUN_ISSUES_HOME}/$script"
    return 0
  fi
  audit_notice_clear "$state" script
  active=$(tmux ls 2>/dev/null | grep -c '^run-issues-') || active=0
  if [ "$active" -ge "$GLOBAL_MAX" ]; then
    echo "$(date -u +%FT%TZ) poller: at cap ($active/$GLOBAL_MAX), deferring $kind audit of $REPO_PATH (remote=$REMOTE)" >> "$LOG"
    return 0
  fi
  if ! audit_record "$state" "$now" "$kind"; then
    audit_notice "$state" "$LOG" record "cannot record $kind audit start in $state — not starting it"
    return 0
  fi
  audit_notice_clear "$state" record
  echo "$(date -u +%FT%TZ) poller: auditing ($kind, every ${days}d) $session for repo=$REPO_PATH remote=$REMOTE" >> "$LOG"
  # audit_run records the outcome against this start, so a failed audit is
  # retried after RUN_ISSUES_AUDIT_RETRY_HOURS rather than a whole interval.
  # RUN_ISSUES_POLLER_ENV_FILE is passed on because a tmux session inherits the
  # tmux server's environment, not this poller's: an audit script reads its
  # policy from the same poller.env the poller sourced (#360). Only here, not in
  # ORCH_ENV — the orchestrator never reads poller.env (CLAUDE.md §8).
  tmux new-session -d -s "$session" \
    "$ORCH_ENV RUN_ISSUES_POLLER_ENV_FILE='$POLLER_ENV_FILE' ${AUDIT_ENV:-} bash -c '. \"\$0\"; audit_run \"\$@\"' '${RUN_ISSUES_HOME}/lib/audit-schedule.sh' '$state' '$now' '${RUN_ISSUES_HOME}/$script' '$REPO_PATH' --remote '$REMOTE' --watchlist '$WATCHLIST' 2>&1 | tee -a '$RUNS_LOG'"
  return 0
}

# _dispatch_epic_review_pass — starts the automatic review of ONE complete epic
# (issue #446) when RUN_ISSUES_EPIC_AUTO_REVIEW=1. epic_process_one named the
# due epics of this repo × remote in EPIC_REVIEW_DUE; the budget is one review
# per TICK across every repo (EPIC_REVIEWS_STARTED). Reads REPO_PATH / REMOTE /
# REPO_SLUG / GLOBAL_MAX / LOG / RUNS_LOG / ORCH_ENV from the loop scope.
#
# The review runs detached in tmux like an audit: the tick never waits for the
# agent, epic-review.sh sources the machine env file this poller never reads
# (CLAUDE.md §8), and the session name starts with `run-issues-` so it counts
# against GLOBAL_MAX. The tmux session inherits the tmux server's environment,
# not this poller's, so the review's poller.env settings (event log, round cap,
# …) are passed on the command line from the one list in lib/epic.sh
# (epic_review_forward_env, issue #528) — the review and the poller then agree
# on the round cap. Once-only is the script's own marker check on GitHub; a
# launch failure (exit 5) writes nothing, so the epic is due again next tick.
_dispatch_epic_review_pass() {
  local epic session active close_arg="" fwd
  [ "${RUN_ISSUES_EPIC_AUTO_REVIEW:-0}" = "1" ] || return 0
  [ "${EPIC_REVIEWS_STARTED:-0}" -lt 1 ] || return 0
  epic="${EPIC_REVIEW_DUE%% *}"
  [ -n "$epic" ] || return 0
  if session=$(_running_session_name "run-issues-epic-review-" "$REMOTE" "$REPO_SLUG" "$epic"); then
    echo "$(date -u +%FT%TZ) poller: epic-review session $session already running" >> "$LOG"
    return 0
  fi
  session="run-issues-epic-review-$(session_suffix "$REMOTE" "$epic" "$REPO_SLUG")"
  active=$(tmux ls 2>/dev/null | grep -c '^run-issues-') || active=0
  if [ "$active" -ge "$GLOBAL_MAX" ]; then
    echo "$(date -u +%FT%TZ) poller: at cap ($active/$GLOBAL_MAX), deferring review of epic $epic (remote=$REMOTE)" >> "$LOG"
    return 0
  fi
  # The automatic close (issue #546, default on): the setting alone decides the
  # flag; the epic's own epic-keep-open label is read by the review's close rule.
  epic_auto_close_enabled && close_arg=" --close-on-met"
  EPIC_REVIEWS_STARTED=$((EPIC_REVIEWS_STARTED + 1))
  echo "$(date -u +%FT%TZ) poller: reviewing epic $session for repo=$REPO_PATH epic=$epic remote=$REMOTE close_on_met=$([ -n "$close_arg" ] && echo 1 || echo 0)" >> "$LOG"
  fwd="$(epic_review_forward_env)"
  tmux new-session -d -s "$session" \
    "$ORCH_ENV${fwd} '${RUN_ISSUES_HOME}/epic-review.sh' '$epic' --repo '$REPO_PATH' --remote '$REMOTE'${close_arg} 2>&1 | tee -a '$RUNS_LOG'"
  return 0
}

# _finished_log <message> — scan_finished's per-decision trace. Issue #107 AC7:
# every gate decision must be CHECKABLE from the log rather than inferred from a
# missing line, because "nothing was reconciled" and "the gate blocked it" look
# identical otherwise. Writes to $LOG (the tick log an operator actually reads)
# when the poller set one, and to stderr otherwise — the tests source the
# extracted function with no $LOG.
_finished_log() {
  local msg
  msg="$(date -u +%FT%TZ) scan_finished: $1"
  if [ -n "${LOG:-}" ]; then
    printf '%s\n' "$msg" >> "$LOG"
  else
    printf '%s\n' "$msg" >&2
  fi
}

# scan_finished <repo-path> [<remote>] [<owner/repo>] — prints
# "<issue-number> <run-dir>" lines for THIS HOST's runs whose issue is
# CONFIRMED closed on GitHub and which clear every safety gate (issue #107).
#
# WHY THIS EXISTS. pr-watch.sh ties teardown to the merge ACT, not the merge
# STATE: it runs cleanup only in the branch where the watcher itself performed
# the merge (P9). Every other route to a merge — the other machine's watcher,
# GitHub's web UI, a hand-run `gh pr merge`, a repo starved by the rotation
# cursor (#47) — leaves the run-dir, worktree and branch behind, and since #65
# leaves them behind SILENTLY (a repeated SKIP_CLOSED writes no event). A run
# that never got a PR at all is not even in the watcher's scan, which requires a
# non-empty pr_url. Measured on Studio 2026-08-24: 331 runs, 314 classified
# `cleanup`, 309 worktrees still on disk totalling 166.9 GB.
#
# The class was already correct — #96 and #103 made the situation READABLE. What
# was missing is an actuator wired to the diagnosis. This is that actuator, and
# it deliberately owns no teardown logic: it decides WHICH runs are finished and
# delegates the HOW to cleanup-run.sh, exactly as scan_clean delegates to
# auto-clean.sh.
#
# NOT auto-clean. Reconciliation is routine maintenance, not an event: it posts
# no comment, writes no label, and NEVER closes an issue — it reacts to a close,
# so causing one would make the signal self-fulfilling. 300+ comments would be
# worse than the problem they announce.
#
# GATES (all mandatory, all fail-closed — a gate that cannot be evaluated skips
# the run rather than tearing it down):
#   G1 live run        — status == "initialized" is an ACTIVE run. Covers "issue
#                        closed by hand while the run is still working".
#   G2 foreign host    — run.json.host != THIS_HOST. The system's clearest
#                        safety boundary; never crossed.
#   G3 issue not closed— open, or state unreadable.
#   G4 open PR         — the run's PR is still OPEN. The worktree is the PR
#                        watcher's tool; an issue can be closed by hand before
#                        its PR merges.
#   G5 unpushed work   — commits on the feature branch that never reached the
#                        remote. `git branch -D` is destructive, so this is the
#                        life insurance: measured 2026-08-24 no closed-issue run
#                        had any, i.e. the gate is a no-op today and a guarantee
#                        tomorrow.
#   G6 deploy pending  — the repo has deploy_* keys and the PR watcher has not
#                        yet seen the run's PR closed, so its critical-deploy
#                        decision (issue #506) is still to be made.
#
# NETWORK DISCIPLINE (the same two-phase shape as scan_clean, and for the same
# reason — #124/#125/#133 all came from per-item reads):
#   Phase 1  local only. No candidates => not a single API call.
#   Phase 2a ONE paginated REST list of the repo's OPEN issues. Absence from a
#            COMPLETE enumeration of open issues is proof of closure; absence
#            from a TRUNCATED one is not, so uncovered candidates fall back to a
#            targeted per-issue read (same rescue as scan_clean's).
#   Phase 2b ONE paginated REST list of OPEN PRs — skipped entirely unless a
#            confirmed-closed candidate actually carries a PR.
#   Phase 3  local git only (G5).
scan_finished() {
  local repo_path="$1"
  local want_remote="${2:-}"
  local owner_repo="${3:-}"
  local runs_dir="$repo_path/.claude/run-issues"
  [ -d "$runs_dir" ] || return 0

  local cand
  cand=$(mktemp)

  # ---- Phase 1: local candidates (host, remote, liveness). No network. ----
  local rj host rem status inum pr_url pr_num branch
  shopt -s nullglob
  for rj in "$runs_dir"/*/run.json; do
    host=$(jq -r '.host // ""' "$rj" 2>/dev/null || echo "")
    # G2. An empty host is a pre-host-field run.json; scan_clean treats it as
    # local and so do we, but ONLY because the run-dir is physically here.
    if [ -n "$host" ] && [ "$host" != "$THIS_HOST" ]; then
      continue
    fi
    if [ -n "$want_remote" ]; then
      rem=$(jq -r '.remote // "origin"' "$rj" 2>/dev/null || echo "origin")
      [ "$rem" = "$want_remote" ] || continue
    fi
    inum=$(jq -r '.issue_number // empty' "$rj" 2>/dev/null || echo "")
    [ -n "$inum" ] || continue
    status=$(jq -r '.status // ""' "$rj" 2>/dev/null || echo "")
    # G1. A live run is always `initialized` (restart/continue reset it), so any
    # other status is a finalised run. An unreadable status is not "finalised".
    if [ -z "$status" ] || [ "$status" = "initialized" ]; then
      _finished_log "skip run=$(basename "$(dirname "$rj")") reason=live_run status=${status:-unreadable}"
      continue
    fi
    pr_url=$(jq -r '.pr_url // ""' "$rj" 2>/dev/null || echo "")
    pr_num=""
    case "$pr_url" in
      */pull/*) pr_num="${pr_url##*/pull/}"; pr_num="${pr_num%%/*}" ;;
    esac
    case "$pr_num" in ''|*[!0-9]*) pr_num="" ;; esac
    branch=$(jq -r '.branch // ""' "$rj" 2>/dev/null || echo "")
    printf '%s\t%s\t%s\t%s\n' "$inum" "$(dirname "$rj")" "$pr_num" "$branch" >> "$cand"
  done

  if [ ! -s "$cand" ]; then
    rm -f "$cand"
    return 0
  fi

  # ---- Phase 2a: ONE list of OPEN issues; absence from a complete list is ----
  # ---- proof of closure, absence from a truncated one is not.            ----
  local limit="${RUN_ISSUES_FINISHED_SCAN_LIMIT:-500}"
  local open_issues page rows chunk got truncated
  open_issues=$(mktemp)
  truncated=0
  page=1
  rows=0
  : > "$open_issues"
  while [ "$rows" -lt "$limit" ]; do
    chunk=$(
      cd "$repo_path"
      _issue_gh --remote "$want_remote" -- api "$(_rest_issues_path "$owner_repo" "state=open&per_page=100&page=${page}")" \
        --jq '.[] | select(.pull_request == null) | .number' \
        2>>"${RUN_ISSUES_GH_ERR:-/dev/null}"
    ) || { rm -f "$cand" "$open_issues"; return 0; }   # read failed => fail-closed, whole repo
    [ -n "$chunk" ] || break
    printf '%s\n' "$chunk" >> "$open_issues"
    got=$(printf '%s\n' "$chunk" | grep -c .) || got=0
    rows=$((rows + got))
    [ "$got" -lt 100 ] && break
    page=$((page + 1))
  done
  if [ "$rows" -ge "$limit" ] 2>/dev/null; then
    truncated=1
    printf '%s scan_finished: WARNING %s carries >= %s open issues — list truncated, falling back to per-issue reads\n' \
      "$(date -u +%FT%TZ)" "${owner_repo:-$repo_path}" "$limit" >&2
  fi

  local closed
  closed=$(mktemp)
  local line rd state
  while IFS=$'\t' read -r inum rd pr_num branch; do
    [ -n "$inum" ] || continue
    if grep -qx -- "$inum" "$open_issues"; then
      _finished_log "skip run=$(basename "$rd") reason=issue_open issue=$inum"
      continue
    fi
    if [ "$truncated" -eq 1 ]; then
      # Absence is not proof while the list is truncated — ask about this one.
      state=$(
        cd "$repo_path"
        _issue_gh --remote "$want_remote" -- api "$(_rest_issue_path "$owner_repo" "$inum")" \
          --jq '.state // ""' 2>>"${RUN_ISSUES_GH_ERR:-/dev/null}" || echo ""
      )
      if [ "$state" != "closed" ]; then
        _finished_log "skip run=$(basename "$rd") reason=issue_state_unconfirmed issue=$inum state=${state:-unreadable}"
        continue
      fi
    fi
    printf '%s\t%s\t%s\t%s\n' "$inum" "$rd" "$pr_num" "$branch" >> "$closed"
  done < "$cand"

  if [ ! -s "$closed" ]; then
    rm -f "$cand" "$open_issues" "$closed"
    return 0
  fi

  # ---- Phase 2b: ONE list of OPEN PRs — only if a candidate carries one. ----
  local open_prs need_prs
  open_prs=$(mktemp)
  : > "$open_prs"
  need_prs=0
  while IFS=$'\t' read -r inum rd pr_num branch; do
    [ -n "$pr_num" ] && { need_prs=1; break; }
  done < "$closed"

  local pr_truncated=0
  if [ "$need_prs" -eq 1 ]; then
    page=1
    rows=0
    while [ "$rows" -lt "$limit" ]; do
      chunk=$(
        cd "$repo_path"
        _issue_gh --remote "$want_remote" -- api "$(_rest_pulls_path "$owner_repo" "state=open&per_page=100&page=${page}")" \
          --jq '.[].number' 2>>"${RUN_ISSUES_GH_ERR:-/dev/null}"
      ) || { rm -f "$cand" "$open_issues" "$closed" "$open_prs"; return 0; }  # fail-closed
      [ -n "$chunk" ] || break
      printf '%s\n' "$chunk" >> "$open_prs"
      got=$(printf '%s\n' "$chunk" | grep -c .) || got=0
      rows=$((rows + got))
      [ "$got" -lt 100 ] && break
      page=$((page + 1))
    done
    [ "$rows" -ge "$limit" ] 2>/dev/null && pr_truncated=1
  fi

  # ---- Phase 3: G4 (open PR) and G5 (unpushed work). Local git only for G5. --
  local unpushed upstream pr_state
  while IFS=$'\t' read -r inum rd pr_num branch; do
    if [ -n "$pr_num" ]; then
      if grep -qx -- "$pr_num" "$open_prs"; then
        _finished_log "skip run=$(basename "$rd") reason=pr_open issue=$inum pr=$pr_num"
        continue
      fi
      if [ "$pr_truncated" -eq 1 ]; then
        # Absence is not proof while the list is truncated — ask about this one.
        # Symmetric with the issue-side rescue above: truncation must cost extra
        # CALLS, never extra SKIPS, or a busy repo would stop reconciling
        # entirely and the gap would be invisible.
        pr_state=$(
          cd "$repo_path"
          _issue_gh --remote "$want_remote" -- api "$(_rest_pull_path "$owner_repo" "$pr_num")" \
            --jq '.state // ""' 2>>"${RUN_ISSUES_GH_ERR:-/dev/null}" || echo ""
        )
        if [ "$pr_state" != "closed" ]; then
          _finished_log "skip run=$(basename "$rd") reason=pr_state_unconfirmed issue=$inum pr=$pr_num state=${pr_state:-unreadable}"
          continue
        fi
      fi
    fi

    # G6. A merged PR's critical deploy (issue #506) is decided by the watcher
    # on its first SKIP_CLOSED sight; tearing the run down before that drops
    # the PR from the watcher's scan, so the deploy and its huomio would never
    # happen. Local reads only; an unconfigured repo never holds.
    if [ -n "$pr_num" ] && critical_deploy_pending "$repo_path" "$owner_repo" "$pr_num" "$rd"; then
      _finished_log "skip run=$(basename "$rd") reason=deploy_decision_pending issue=$inum pr=$pr_num"
      continue
    fi

    # G5. `--set-upstream` on the orchestrator's push (S10) means a pushed
    # branch always has an upstream configured. No upstream => never pushed =>
    # every commit on it is unpushed. With an upstream, compare against the
    # remote-tracking ref; if that ref is gone the branch was pushed and then
    # deleted on merge, which is the normal end state, not unpushed work.
    if [ -n "$branch" ] && git -C "$repo_path" show-ref --verify --quiet "refs/heads/$branch"; then
      upstream=$(git -C "$repo_path" rev-parse --abbrev-ref --symbolic-full-name "$branch@{upstream}" 2>/dev/null || echo "")
      if [ -z "$upstream" ]; then
        _finished_log "skip run=$(basename "$rd") reason=branch_never_pushed issue=$inum branch=$branch"
        continue
      fi
      if git -C "$repo_path" show-ref --verify --quiet "refs/remotes/$upstream"; then
        unpushed=$(git -C "$repo_path" rev-list --count "$upstream..$branch" 2>/dev/null || echo "")
        case "$unpushed" in
          ''|*[!0-9]*)
            _finished_log "skip run=$(basename "$rd") reason=unpushed_check_failed issue=$inum branch=$branch"
            continue
            ;;
        esac
        if [ "$unpushed" -gt 0 ]; then
          _finished_log "skip run=$(basename "$rd") reason=unpushed_commits issue=$inum branch=$branch n=$unpushed"
          continue
        fi
      fi
    fi

    _finished_log "reconcile run=$(basename "$rd") issue=$inum pr=${pr_num:-none} status=closed_issue"
    printf '%s %s\n' "$inum" "$rd"
  done < "$closed"

  rm -f "$cand" "$open_issues" "$closed" "$open_prs"
  # Return 0 regardless (see scan_clean): callers capture this under `set -e`.
  return 0
}

# ----- Tick-start version banner (issue #32) -------------------------------
# Log which runner version is actually executing, every tick. A pinned dotfiles
# submodule (CLAUDE.md §3) advances only on an explicit bump, and nothing used
# to reveal when the running code had drifted behind origin/main — a blind spot
# that produced three wrong diagnoses in one incident. A throttled fetch keeps
# behind_origin honest (≤ once/hour) without a fetch on every 300s tick; the
# WARNING makes an out-of-date runner impossible to miss on a glance at the log.
runner_fetch_throttled "$RUN_ISSUES_HOME" "${LOG_DIR}/run-issues-poller.fetch-stamp" 3600 "$(preflight_timeout_bin)"
RUNNER_VER=$(runner_version "$RUN_ISSUES_HOME")
RUNNER_BEHIND=$(runner_behind_origin "$RUN_ISSUES_HOME")
echo "$(date -u +%FT%TZ) poller: version=$RUNNER_VER behind_origin=$RUNNER_BEHIND" >> "$LOG"
if [ "$RUNNER_BEHIND" != "?" ] && [ "$RUNNER_BEHIND" -gt 0 ] 2>/dev/null; then
  echo "$(date -u +%FT%TZ) poller: WARNING running $RUNNER_BEHIND commits behind origin/main (pinned submodule?)" >> "$LOG"
fi

# ----- Rate-limit backoff gate (issue #126) --------------------------------
# GitHub's blocking limit is secondary and invisible to `gh api rate_limit`
# (measured: the counters do not move, and during the outage the endpoint
# reported a full quota while every call failed). So the only signal is a
# rejection, and the only safe response is to stop asking for a while: each
# rejected request feeds the very limit that produced it, which is how one
# outage lasted ten hours and wrote 1754 identical stderr lines.
#
# The deadline is checked BEFORE any network work — including the liveness
# sweep, which posts situation comments — and the tick exits 0. One log line per
# skipped tick, not one per call: the suppression IS the feature (issue #65's
# lesson). State is shared with pr-watch-poller because they spend one quota.
RATE_LIMIT_FILE="$(rate_limit_state_file)"
if rate_limit_active "$RATE_LIMIT_FILE"; then
  echo "$(date -u +%FT%TZ) poller: backing off after GitHub rate limit — skipping tick until $(date -u -r "$RATE_LIMIT_DEADLINE" +%FT%TZ 2>/dev/null || echo "$RATE_LIMIT_DEADLINE")" >> "$LOG"
  exit 0
fi

# Every gh call this tick appends its stderr here as well as to its usual sink,
# so a rejection is detectable even on the paths that deliberately discard it
# (epic_list_open, the clean-label query, fetch_issue_json). Library helpers
# honour RUN_ISSUES_GH_ERR and fall back to /dev/null when it is unset, so no
# other caller changes behaviour.
GH_ERR=$(mktemp -t run-issues-gh-err.XXXXXX)
export RUN_ISSUES_GH_ERR="$GH_ERR"
trap 'rm -f "$GH_ERR"' EXIT
RATE_LIMIT_HIT=0

# _rl_hit — 0 when a rejection has appeared in this tick's captured stderr. On
# the first hit it escalates the backoff and logs once; callers break out of the
# repo loop. Runs already spawned into tmux are left alone: they are long-lived
# and can make progress without the listing calls that failed here.
_rl_hit() {
  [ "$RATE_LIMIT_HIT" -eq 0 ] || return 0
  rate_limit_file_matches "$GH_ERR" || return 1
  RATE_LIMIT_HIT=1
  local info
  info="$(rate_limit_trip "$RATE_LIMIT_FILE")"
  echo "$(date -u +%FT%TZ) poller: GitHub rate limit hit — aborting tick, backing off ${info##* }s" >> "$LOG"
  return 0
}

# ----- Pre-loop liveness sweep (across ALL watchlist repos) ----------------
# A wedged orchestrator can keep its tmux session alive forever (issue #49: a
# composer install hanging in S7b held a GLOBAL_MAX slot for 48+ hours and
# blocked the whole factory). This sweep walks the watchlist, kills the tmux
# session of every stalled run on THIS host, and finalizes it as
# blocked/stalled_in_<state> — BEFORE the ACTIVE-cap check below measures
# capacity. Without this, a single jammed repo could starve every other repo
# even with the cap check working as designed. finalize_stalled is best-effort
# and host-gated (defense in depth on top of scan_stalled's own gate). Empty
# REPO_PATH and missing .git get skipped silently (same guard as the main
# loop). Walking the same watchlist twice is cheap — scan_stalled does no
# network work, only filesystem reads.
while IFS= read -r stalled_repo_json; do
  [ -n "$stalled_repo_json" ] || continue
  STALLED_REPO_PATH=$(jq -r '.path // empty' <<<"$stalled_repo_json")
  [ -n "$STALLED_REPO_PATH" ] && is_git_repo_root "$STALLED_REPO_PATH" || continue
  while IFS= read -r stalled_line; do
    [ -n "$stalled_line" ] || continue
    finalize_stalled "${stalled_line%% *}" "${stalled_line#* }" || true
  done < <(scan_stalled "$STALLED_REPO_PATH")
done < <(jq -c '.repos[]?' "$WATCHLIST")

# ----- Claude usage-limit gate (issue #294) ----------------------------------
# The limit belongs to this machine's Claude subscription, so while it is in
# force nothing here may START claude work: no new pickup, no restart, no
# continue — each would only hit the same limit, and a timeout restart would
# spend its retry budget doing so. Teardown, reconciliation, blocked-run
# cleanup and epic propagation make no claude call and keep running; the
# liveness sweep above already did. One log line per tick (§5.7).
#
# With Claude profiles (issue #452) the gate is COMPUTED from the profiles every
# tick — the machine file is ignored, because a reset, a swapped token or a new
# token file must free the machine with nothing to clear. The list comes from
# poller.env when set there, else from the copy call_claude publishes (the env
# file it lives in is never read here, §8). Each profile's token file is checked
# every tick with the same function claude_profile_pick uses, and a change in
# its health is logged once.
USAGE_LIMIT_FILE="$(usage_limit_state_file)"
CLAUDE_WORK_ALLOWED=1
CLAUDE_PROFILES_FREE=0
claude_profiles_load_published
if usage_limit_enabled && claude_profiles_configured; then
  while IFS= read -r _health_line; do
    [ -n "$_health_line" ] && echo "$(date -u +%FT%TZ) poller: $_health_line" >> "$LOG"
  done < <(claude_profiles_health_changes "$USAGE_LIMIT_FILE.health")
  claude_profiles_machine_status
  if [ "$CLAUDE_PROFILES_FREE" != "1" ]; then
    CLAUDE_WORK_ALLOWED=0
    USAGE_LIMIT_DEADLINE="$CLAUDE_PROFILES_DEADLINE"
    if [ "$USAGE_LIMIT_DEADLINE" -gt 0 ] 2>/dev/null; then
      _gate_what="Claude usage limit in force until $(date -u -r "$USAGE_LIMIT_DEADLINE" +%FT%TZ 2>/dev/null || date -u -d "@$USAGE_LIMIT_DEADLINE" +%FT%TZ 2>/dev/null || echo "$USAGE_LIMIT_DEADLINE")"
    else
      _gate_what="no usable Claude profile"
    fi
    echo "$(date -u +%FT%TZ) poller: $_gate_what — profiles: $CLAUDE_PROFILES_SUMMARY — starting no claude work this tick" >> "$LOG"
  fi
elif usage_limit_active "$USAGE_LIMIT_FILE"; then
  CLAUDE_WORK_ALLOWED=0
  echo "$(date -u +%FT%TZ) poller: Claude usage limit in force until $(date -u -r "$USAGE_LIMIT_DEADLINE" +%FT%TZ 2>/dev/null || date -u -d "@$USAGE_LIMIT_DEADLINE" +%FT%TZ 2>/dev/null || echo "$USAGE_LIMIT_DEADLINE") — starting no claude work this tick" >> "$LOG"
fi

# _claude_work_allowed — 0 when this tick may start claude work. Used as a guard
# in front of the scans that feed claude-spending spawns, so a limited tick also
# skips their network reads.
_claude_work_allowed() {
  [ "$CLAUDE_WORK_ALLOWED" = "1" ]
}

# The orchestrator records a usage limit in the same file this poller reads. A
# tmux session inherits the tmux SERVER's environment, not ours, so the log dir
# is passed on the command line — otherwise an overridden RUN_ISSUES_LOG_DIR
# would have the run write one file and the poller read another.
ORCH_ENV="RUN_ISSUES_AUTO=1 RUN_ISSUES_LOG_DIR='$LOG_DIR'"

# File the cycle review's inherited-defect lines as `observed` issues (issue
# #391). orchestrate.sh defaults this OFF (0); the poller flips it ON, and
# poller.env can export RUN_ISSUES_OBSERVED_DEFECTS=0 to disable. Passed on the
# command line for the same tmux-environment reason as the log dir.
RUN_ISSUES_OBSERVED_DEFECTS="${RUN_ISSUES_OBSERVED_DEFECTS:-1}"
ORCH_ENV="$ORCH_ENV RUN_ISSUES_OBSERVED_DEFECTS='$RUN_ISSUES_OBSERVED_DEFECTS'"
if [ -n "${RUN_ISSUES_OBSERVED_DEFECT_MAX:-}" ]; then
  ORCH_ENV="$ORCH_ENV RUN_ISSUES_OBSERVED_DEFECT_MAX='$RUN_ISSUES_OBSERVED_DEFECT_MAX'"
fi

# Verify every audit finding before it becomes an issue (issue #394). The audit
# scripts default this OFF (0); the poller flips it ON, and poller.env can
# export RUN_ISSUES_AUDIT_VERIFY=0 to disable. Only the audit session gets it:
# the orchestrator never reads it, so it is not part of ORCH_ENV.
AUDIT_ENV="RUN_ISSUES_AUDIT_VERIFY='${RUN_ISSUES_AUDIT_VERIFY:-1}'"

# Count currently active run-issues tmux sessions to respect the cap.
# The `|| ACTIVE=0` fallback lives OUTSIDE the command substitution on purpose:
# grep -c always prints a count to stdout (0 on no matches) but exits 1 when the
# count is 0, and pipefail propagates that. Putting `|| echo 0` *inside* the
# substitution would append a second "0" to grep's own "0", yielding "0\n0" and
# crashing the numeric comparison below under set -e. Out here, the fallback only
# fires when the substitution exits non-zero, keeping ACTIVE a clean integer.
ACTIVE=$(tmux ls 2>/dev/null | grep -c '^run-issues-') || ACTIVE=0
if [ "$ACTIVE" -ge "$GLOBAL_MAX" ]; then
  echo "$(date -u +%FT%TZ) poller: at cap ($ACTIVE/$GLOBAL_MAX), skipping" >> "$LOG"
  exit 0
fi

# Automatic epic reviews started this tick, over every repo (issue #446): at
# most one.
EPIC_REVIEWS_STARTED=0

# Iterate repos. We use a while-read loop instead of mapfile because
# macOS ships bash 3.2 by default, which lacks the mapfile builtin.
#
# Multi-remote (issue #53): each repo entry may carry a `remotes` array of
# git-remote names (default `["origin"]`). We iterate (repo × remote), routing
# scans + spawns per remote so a single clone can poll issues from multiple
# orgs at once without colliding their identities. owner/repo is derived
# per-remote from `git remote get-url`; an unresolvable remote is skipped with
# a WARNING (the other remotes still proceed).
while IFS= read -r repo_json; do
  [ -n "$repo_json" ] || continue

  REPO_PATH=$(jq -r '.path // empty' <<<"$repo_json")
  REPO_LABELS=$(jq -r '(.labels // []) | map(select(type == "string" and length > 0)) | join(",")' <<<"$repo_json")

  if [ -z "$REPO_PATH" ] || ! is_git_repo_root "$REPO_PATH"; then
    echo "$(date -u +%FT%TZ) poller: skip invalid repo entry: $repo_json" >> "$LOG"
    continue
  fi

  # Pickup labels for this repo: entry `labels`, else `default_labels`, else the
  # built-in default. Shared with /issue-runner:new-epic via
  # lib/poller-config.sh so the command cannot label a new epic with a set this
  # poller would never pick up.
  LABELS_CSV=$(poller_pick_labels "$REPO_LABELS" "$DEFAULT_LABELS")

  # Optional per-repo assignee allow-list (watchlist key `assignees`, issue
  # #238). Empty — the normal case — means pickup is unchanged. Resolved
  # through poller_watchlist_pick_assignees rather than off the $repo_json we
  # already hold, because drain-queue.sh resolves it the same way: the poller
  # and the window model must not be able to disagree about what this host
  # picks up. The cost is one local jq read per repo per tick, not an API call.
  ASSIGNEES_CSV=$(poller_watchlist_pick_assignees "$WATCHLIST" "$REPO_PATH")

  # remotes array (default ["origin"]) — newline-separated for the inner loop.
  # A bad/empty array (missing field, non-array, empty) is treated as ["origin"]
  # so the entry keeps working unchanged. We tolerate stringly-typed values to
  # protect against a human watchlist edit slip.
  REMOTES_LIST=$(jq -r '
    (.remotes // ["origin"])
    | if type == "array" then . else ["origin"] end
    | map(select(type == "string" and length > 0))
    | if length == 0 then ["origin"] else . end
    | join("\n")
  ' <<<"$repo_json")

  for REMOTE in $REMOTES_LIST; do
    # Resolve owner/repo via `git remote get-url <REMOTE>`. A missing or
    # un-parseable URL means we cannot route gh calls correctly — skip this
    # remote with a WARNING and let the other remotes proceed. Origin keeps
    # legacy behaviour: owner/repo MAY be empty (existing gh-CLI cwd default).
    OWNER_REPO=""
    if ! OWNER_REPO=$(resolve_remote_to_owner_repo "$REPO_PATH" "$REMOTE" 2>/dev/null); then
      if [ "$REMOTE" = "origin" ]; then
        # origin special case: an un-parseable URL is non-fatal at the poller
        # level — the orchestrator falls back to gh-CLI cwd resolution. Many
        # existing repos have github.com SSH/HTTPS URLs that DO parse, so this
        # is just defense in depth.
        OWNER_REPO=""
      else
        echo "$(date -u +%FT%TZ) poller: WARNING remote '$REMOTE' missing or URL un-parseable in $REPO_PATH — skipping" >> "$LOG"
        continue
      fi
    fi

    # Repo component of every name spawned below (issue #67). Derived per
    # (repo × remote) so two repos' issue #42 get distinct tmux sessions and
    # distinct locks, and can therefore run in parallel within GLOBAL_MAX
    # instead of the second one being skipped every cycle as a "duplicate".
    REPO_SLUG=$(repo_slug "$REPO_PATH" "$REMOTE")

    # ----- Teardown passes FIRST (before restart/continue/pick) -------------
    # Two verbs, one dispatcher (_dispatch_teardown_pass): auto-clean tears the
    # run down and CLOSES the issue, auto-reset tears the same run down and
    # leaves it OPEN so pickup starts it over. Both must run before the pick
    # pass — an issue whose teardown is pending must not be claimed first.
    _dispatch_teardown_pass "run-issues-clean-" "$AUTO_CLEAN" "clean" "cleaning" \
      < <(scan_clean "$REPO_PATH" "$REMOTE" "$OWNER_REPO")
    _dispatch_teardown_pass "run-issues-reset-" "$AUTO_RESET" "reset" "resetting" \
      < <(scan_reset "$REPO_PATH" "$REMOTE" "$OWNER_REPO")

    # ----- Reconcile finished runs (issue #107) -----------------------------
    # Sibling of the clean pass above, but a different verb: auto-clean is a
    # human declaring an issue done (it closes the issue and comments);
    # reconciliation only tears down what a close already made dead. It runs
    # after scan_clean so an issue carrying auto-clean is handled by the
    # explicit channel first and never torn down twice in one tick — the
    # per-issue lock would serialise them anyway, but the ordering keeps the
    # human's verb authoritative.
    while IFS= read -r finished_line; do
      [ -n "$finished_line" ] || continue
      FIN_ISSUE="${finished_line%% *}"
      FIN_DIR="${finished_line#* }"
      if EXISTING=$(_running_session_name "run-issues-finished-" "$REMOTE" "$REPO_SLUG" "$FIN_ISSUE"); then
        echo "$(date -u +%FT%TZ) poller: reconcile session $EXISTING already running" >> "$LOG"
        continue
      fi
      FIN_SUFFIX=$(session_suffix "$REMOTE" "$FIN_ISSUE" "$REPO_SLUG")
      FIN_SESSION="run-issues-finished-${FIN_SUFFIX}"
      ACTIVE=$(tmux ls 2>/dev/null | grep -c '^run-issues-') || ACTIVE=0
      if [ "$ACTIVE" -ge "$GLOBAL_MAX" ]; then
        echo "$(date -u +%FT%TZ) poller: at cap ($ACTIVE/$GLOBAL_MAX), deferring reconcile of issue $FIN_ISSUE (remote=$REMOTE)" >> "$LOG"
        break
      fi
      echo "$(date -u +%FT%TZ) poller: reconciling $FIN_SESSION for run=$FIN_DIR issue=$FIN_ISSUE remote=$REMOTE" >> "$LOG"
      # cleanup-run.sh, NOT auto-clean.sh: no issue close, no comment, no label.
      # --force because a reconciled run is by definition `completed` in the
      # common case, which cleanup-run.sh's own local gate would otherwise skip
      # — scan_finished has already confirmed remotely that nothing is open.
      tmux new-session -d -s "$FIN_SESSION" \
        "'$CLEANUP' --repo '$REPO_PATH' --issue '$FIN_ISSUE' --remote '$REMOTE' --force --yes 2>&1 | tee -a '$RUNS_LOG'"
    done < <(scan_finished "$REPO_PATH" "$REMOTE" "$OWNER_REPO")

    # ----- Restart timed-out and usage-limited runs FIRST (before picking) ---
    while IFS= read -r restart_line; do
      [ -n "$restart_line" ] || continue
      RESTART_ISSUE="${restart_line%% *}"
      RESTART_DIR="${restart_line#* }"
      if EXISTING=$(_running_session_name "run-issues-restart-" "$REMOTE" "$REPO_SLUG" "$RESTART_ISSUE"); then
        echo "$(date -u +%FT%TZ) poller: restart session $EXISTING already running" >> "$LOG"
        continue
      fi
      R_SUFFIX=$(session_suffix "$REMOTE" "$RESTART_ISSUE" "$REPO_SLUG")
      R_SESSION="run-issues-restart-${R_SUFFIX}"
      ACTIVE=$(tmux ls 2>/dev/null | grep -c '^run-issues-') || ACTIVE=0
      if [ "$ACTIVE" -ge "$GLOBAL_MAX" ]; then
        echo "$(date -u +%FT%TZ) poller: at cap ($ACTIVE/$GLOBAL_MAX), deferring restart of issue $RESTART_ISSUE (remote=$REMOTE)" >> "$LOG"
        break
      fi
      echo "$(date -u +%FT%TZ) poller: restarting $R_SESSION for run=$RESTART_DIR remote=$REMOTE" >> "$LOG"
      tmux new-session -d -s "$R_SESSION" \
        "$ORCH_ENV '$ORCH' --restart '$RESTART_DIR' 2>&1 | tee -a '$RUNS_LOG'"
    done < <(_claude_work_allowed && { scan_timed_out "$REPO_PATH" "$REMOTE"; scan_usage_limited "$REPO_PATH" "$REMOTE"; })

    # ----- Continue answered clarifications --------------------------------
    while IFS= read -r continue_line; do
      [ -n "$continue_line" ] || continue
      CONTINUE_ISSUE="${continue_line%% *}"
      CONTINUE_DIR="${continue_line#* }"
      if EXISTING=$(_running_session_name "run-issues-continue-" "$REMOTE" "$REPO_SLUG" "$CONTINUE_ISSUE"); then
        echo "$(date -u +%FT%TZ) poller: continue session $EXISTING already running" >> "$LOG"
        continue
      fi
      C_SUFFIX=$(session_suffix "$REMOTE" "$CONTINUE_ISSUE" "$REPO_SLUG")
      C_SESSION="run-issues-continue-${C_SUFFIX}"
      ACTIVE=$(tmux ls 2>/dev/null | grep -c '^run-issues-') || ACTIVE=0
      if [ "$ACTIVE" -ge "$GLOBAL_MAX" ]; then
        echo "$(date -u +%FT%TZ) poller: at cap ($ACTIVE/$GLOBAL_MAX), deferring continue of issue $CONTINUE_ISSUE (remote=$REMOTE)" >> "$LOG"
        break
      fi
      echo "$(date -u +%FT%TZ) poller: continuing $C_SESSION for run=$CONTINUE_DIR remote=$REMOTE" >> "$LOG"
      tmux new-session -d -s "$C_SESSION" \
        "$ORCH_ENV '$ORCH' --continue '$CONTINUE_DIR' 2>&1 | tee -a '$RUNS_LOG'"
    done < <(_claude_work_allowed && scan_answered "$REPO_PATH" "$REMOTE" "$OWNER_REPO")

    # ----- Retry answered blocked runs (issue #57) -------------------------
    # A human reply on a blocked run's issue means the blocker is (claimed to be)
    # gone. Unlike a clarification, we do NOT resume the run: we tear it down via
    # cleanup-run.sh (worktree, branch, run-dir, GitHub assignment, needs-human
    # label, lock — issue NOT closed) so normal pickup starts a FRESH run from the
    # current base on a later tick. auto-clean.sh is deliberately NOT used here —
    # it closes the issue. cleanup-run.sh --issue cleans every run-dir for the
    # issue (so multiple blocked runs collapse to one retry) but skips completed
    # runs, protecting any open PR. --yes because there is no human at the prompt.
    #
    # Failure is logged (tee to RUNS_LOG) and non-fatal: the run-dir is gone after
    # a successful teardown, so the same reply cannot trigger a second retry; a
    # partial teardown leaves state for the next tick to notice. The duplicate-
    # session guard stops a slow cleanup from being respawned while it runs.
    while IFS= read -r blocked_line; do
      [ -n "$blocked_line" ] || continue
      BLOCKED_ISSUE="${blocked_line%% *}"
      BLOCKED_DIR="${blocked_line#* }"
      if EXISTING=$(_running_session_name "run-issues-blocked-clean-" "$REMOTE" "$REPO_SLUG" "$BLOCKED_ISSUE"); then
        echo "$(date -u +%FT%TZ) poller: blocked-clean session $EXISTING already running" >> "$LOG"
        continue
      fi
      BC_SUFFIX=$(session_suffix "$REMOTE" "$BLOCKED_ISSUE" "$REPO_SLUG")
      BC_SESSION="run-issues-blocked-clean-${BC_SUFFIX}"
      ACTIVE=$(tmux ls 2>/dev/null | grep -c '^run-issues-') || ACTIVE=0
      if [ "$ACTIVE" -ge "$GLOBAL_MAX" ]; then
        echo "$(date -u +%FT%TZ) poller: at cap ($ACTIVE/$GLOBAL_MAX), deferring blocked-retry cleanup of issue $BLOCKED_ISSUE (remote=$REMOTE)" >> "$LOG"
        break
      fi
      echo "$(date -u +%FT%TZ) poller: blocked run answered — cleaning $BC_SESSION for repo=$REPO_PATH issue=$BLOCKED_ISSUE run=$BLOCKED_DIR remote=$REMOTE (fresh pickup next tick)" >> "$LOG"
      tmux new-session -d -s "$BC_SESSION" \
        "'$CLEANUP' --repo '$REPO_PATH' --issue '$BLOCKED_ISSUE' --remote '$REMOTE' --yes 2>&1 | tee -a '$RUNS_LOG'"
    done < <(scan_blocked_answered "$REPO_PATH" "$REMOTE" "$OWNER_REPO")

    # ----- Scan epics: propagate auto-run + lifecycle markers (issue #81) ---
    # BEFORE pickup, so a child that just received auto-run in this same tick is
    # already pickable below. An epic is never spawned as a run (S2c + the pickup
    # search's -label:epic keep it out); this phase only PREPARES its children so
    # the normal dependency-run picks up the chain. epic_process_one is entirely
    # best-effort (always returns 0) — a single epic's GitHub hiccup must not
    # abort the tick — and idempotent, so repeating it every tick is safe.
    # It names the complete, not-yet-reviewed epics in EPIC_REVIEW_DUE (opt-in,
    # issue #446); the review itself starts below, behind the usage-limit gate.
    EPIC_REVIEW_DUE=""
    while IFS= read -r epic_num; do
      [ -n "$epic_num" ] || continue
      epic_process_one "$REPO_PATH" "$epic_num" "$LABELS_CSV" "$OWNER_REPO" "$REMOTE" \
        >> "$LOG" 2>&1 || true
    done < <(epic_list_open "$REPO_PATH" "$LABELS_CSV" "$OWNER_REPO" "$REMOTE")

    # Everything above this line touched the network. Stop the whole sweep on
    # the first rejection rather than repeating it for the remaining repos.
    if _rl_hit; then break 2; fi

    # Usage limit in force: no pickup and no audit (logged once above, not per repo).
    _claude_work_allowed || continue

    # ----- Scheduled whole-repo audits (issue #340) ------------------------
    # Before pickup, and local-only: an audit that is not due costs one file
    # read. A due one takes a GLOBAL_MAX slot like any run.
    for AUDIT_KIND in $(audit_kinds); do
      _dispatch_audit_pass "$AUDIT_KIND"
    done

    # ----- Automatic epic review (issue #446, opt-in) ----------------------
    _dispatch_epic_review_pass

    # ----- Pick a new candidate issue (per remote) -------------------------
    # The ONLY pickup search in the package lives in lib/issue.sh (issue #99): the
    # poller delegates to pick_oldest_candidate so there is a single query and a
    # single change point (label CSV encoding, standing filters, owner/repo routing,
    # and the IFS=',' word-split guard all live there). This converges the two
    # searches the way issue #91 converged the epic child resolver — the poller can
    # never drift from the library. pick_oldest_candidate is testable by sourcing;
    # this inline call site is not (the poller exits at source time on a foreign
    # host), which is the other half of the reason to move it into the library.
    ISSUE_NUM=$(pick_oldest_candidate "$REPO_PATH" "$LABELS_CSV" "$OWNER_REPO" "$REMOTE" "$ASSIGNEES_CSV" 2>>"$GH_ERR" || true)

    if _rl_hit; then break 2; fi

    if [ -z "$ISSUE_NUM" ]; then
      continue
    fi

    # The duplicate-suppression check is repo-scoped (issue #67): before the fix
    # this compared `run-issues-<N>` across every repo, so repo B's issue #42 was
    # skipped with a log line that looked like normal duplicate suppression for
    # as long as repo A's issue #42 ran — silent starvation, invisible in the log.
    if EXISTING=$(_running_session_name "run-issues-" "$REMOTE" "$REPO_SLUG" "$ISSUE_NUM"); then
      echo "$(date -u +%FT%TZ) poller: session $EXISTING already running (repo=$REPO_PATH issue=$ISSUE_NUM)" >> "$LOG"
      continue
    fi
    NEW_SUFFIX=$(session_suffix "$REMOTE" "$ISSUE_NUM" "$REPO_SLUG")
    SESSION="run-issues-${NEW_SUFFIX}"

    # Re-check cap before spawning.
    ACTIVE=$(tmux ls 2>/dev/null | grep -c '^run-issues-') || ACTIVE=0
    if [ "$ACTIVE" -ge "$GLOBAL_MAX" ]; then
      echo "$(date -u +%FT%TZ) poller: hit cap during loop ($ACTIVE/$GLOBAL_MAX) — breaking remote iter" >> "$LOG"
      break 2  # break out of both the for-remote loop and the while-repos loop
    fi

    echo "$(date -u +%FT%TZ) poller: launching $SESSION for repo=$REPO_PATH issue=$ISSUE_NUM remote=$REMOTE" >> "$LOG"

    # Pass --remote to the orchestrator so it threads the right remote through
    # every gh call, git push, fetch, and lock — the entire (issue → PR) chain
    # routes to the source org.
    tmux new-session -d -s "$SESSION" \
      "$ORCH_ENV RUN_ISSUES_REVIEW_GATE=auto '$ORCH' --remote '$REMOTE' '$REPO_PATH' '$ISSUE_NUM' 2>&1 | tee -a '$RUNS_LOG'"
  done
done < <(jq -c '.repos[]?' "$WATCHLIST")

# ----- Epic event log (issue #504, opt-in) ----------------------------------
# Once per tick, not per repo: one `status.sh --github` read (bounded by
# RUN_ISSUES_EPIC_LOG_TIMEOUT, shared TTL cache with the status page) covers every
# watchlist repo. Best-effort: it records only, never acts, and never fails the
# tick. Skipped after a rate-limit rejection in this tick.
if [ "${RUN_ISSUES_EPIC_LOG:-0}" = "1" ] && [ "$RATE_LIMIT_HIT" -eq 0 ]; then
  epic_log_tick "$WATCHLIST" >> "$LOG" 2>&1 || true
fi
# Notifications (issue #509) read only local files and make no gh call, so they
# run under a rate-limit rejection too: events epic-review.sh logged, or ones a
# failed send left pending, still go out. Bounded per send and per tick.
if [ "${RUN_ISSUES_EPIC_LOG:-0}" = "1" ]; then
  epic_notify_tick >> "$LOG" 2>&1 || true
fi

# A tick that got through every repo without a rejection means GitHub is serving
# us again — forget the ladder so the next outage starts from the first rung.
if [ "$RATE_LIMIT_HIT" -eq 0 ]; then
  rate_limit_clear "$RATE_LIMIT_FILE"
fi
