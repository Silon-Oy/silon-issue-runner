#!/usr/bin/env bash
# orchestrate.sh — /run-issues orchestrator with resume support.
#
# Usage:
#   orchestrate.sh <repo-root> <issue-number>
#   orchestrate.sh --resume <run-dir> --decision PROCEED|CANCEL
#
# The state machine runs in two phases:
#   Phase A (S1..S6)  pick → claim → worktree → db-clone → cycle-review
#   Review gate (S7)  auto-mode: in-process; interactive: exit 10
#   Phase B (S7b..S12) env-bootstrap → provision-test-env → implementer →
#                     evolution → push → PR
#
# S7b (env bootstrap) is a fail-fast dependency-install gate before the
# implementer: a failed install (e.g. missing GITHUB_TOKEN for private deps)
# finalizes the run as blocked/env_bootstrap_failed and hands it to a human
# instead of letting the implementer burn its whole timeout budget silently.
#
# S0 (preflight gate) runs before the MODE dispatch, so all four entry paths
# (start, --resume, --restart, --continue) are guarded alike. Its position is
# forced by three constraints: it must run AFTER ensure_node_runtime (a poller
# launches this script in a tmux server without the interactive nvm PATH, so an
# earlier npx check would report a false negative on every poller run) and AFTER
# source_machine_env (which may supply GITHUB_TOKEN and RUN_ISSUES_CLAUDE_CMD),
# but BEFORE phase_a — which creates the run dir before taking the lock, so any
# later gate would leave state behind on a failure.
#
# S7c (provision-test-env) is an opt-in, target-repo-owned hook that provisions
# whatever external resources a run's tests need (a migrated test database,
# Redis, …) with run-id isolation, and injects their addresses as KEY=VALUE env
# vars into the implementer. Missing hook -> no-op; a failed hook fail-fasts as
# blocked/provision_test_env_failed (same hand-off as S7b).
#
# Exit code 10 means "awaiting human review": the run dir and lock are kept
# alive, and the caller (slash command or poller) is expected to inspect the
# cycle-review output, ask the human, and invoke this script again with
# --resume <run-dir> --decision PROCEED|CANCEL.
#
# Env:
#   RUN_ISSUES_AUTO         "1" = no interactive prompts (default 0)
#   RUN_ISSUES_REVIEW_GATE  "auto" or "interactive" (default: interactive
#                           unless RUN_ISSUES_AUTO=1)
#   RUN_ISSUES_PR_LABELS_CSV  labels to propagate from the source issue to the
#                           created PR, if present on the issue (default
#                           "auto-merge"). Enables the autoflow chain
#                           issue -> PR -> pr-watch auto-merge.
#   RUN_ISSUES_SKIP_PREFLIGHT  "1" = skip the S0 dependency gate (escape hatch;
#                           the gate must never be the reason a run cannot start)
#   RUN_ISSUES_SKIP_REPO_WRITE_CHECK  "1" = skip the S0 repo write-access probe
#                           (same escape-hatch rationale; issue #256)
#   RUN_ISSUES_USAGE_LIMIT_DETECTION  "0" = do not detect the Claude usage limit
#                           (escape hatch; default 1 — issue #294)
#   RUN_ISSUES_USAGE_LIMIT_BACKOFF  seconds to wait when the usage-limit message
#                           carries no parseable reset time (default 3600)
#   RUN_ISSUES_CLAIM_VERIFY_DELAY  seconds S3 waits between the claim and
#                           verify_claim (default 5; test injection point)
#   RUN_ISSUES_OBSERVED_DEFECTS  "1" = file the cycle review's
#                           CYCLE_REVIEW_OBSERVED_DEFECT lines as `observed`
#                           issues after S6 (default 0; the poller sets 1 —
#                           issue #391)
#   RUN_ISSUES_OBSERVED_DEFECT_MAX  at most this many defect issues per run
#                           (default 3; the rest are logged)
#
# Exit codes:
#   0   success — PR opened, or resume cancelled cleanly
#   1   fatal — invalid usage / missing run.json on resume / `poll` argument
#       (automatic pickup is the poller's job, not the orchestrator's — issue #99)
#   3   lock/claim race lost
#   4   cycle review blocked the run (auto mode only)
#   5   blocked before/at the implementer — db-clone failed, the .nvmrc-pinned
#       Node could not be activated (S7b, env_bootstrap_node_unavailable), env
#       bootstrap (S7b dependency install) failed or timed out, the test-env
#       provisioning hook (S7c) failed, or implementer returned BLOCKED
#   6   PR open failed
#   7   implementer (S8) timed out or was killed by a signal — run finalized as timed_out, eligible for
#       auto-restart via --restart (or budget-exhausted handed to a human)
#   8   missing required dependency OR insufficient repo write access — the S0
#       preflight gate refused to start the run; nothing was locked, claimed or
#       created. The stderr message names the missing tool AND its fix command,
#       or (issue #256) the missing Write role — in GitHub App mode the missing
#       installation or grant — AND who grants it.
#   9   issue is blocked by an open dependency — refused between the lock and the
#       claim (S2b), before the issue is assigned to us. The run dir is finalized
#       blocked/blocked_by_dependency and the lock released; nothing is claimed.
#       The pickup search's `-is:blocked` reads GitHub's eventually-consistent
#       SEARCH index, so a lagging index once leaked 25 blocked issues into
#       pickup (issue #28); this gate re-checks the strongly consistent
#       dependency GRAPH and is FAIL-CLOSED (an unreadable graph counts as
#       blocked). A named run can override with --force.
#  10   awaiting human review — invoke --resume to continue
#  11   awaiting clarification — cycle review returned NEEDS_CLARIFICATION; the
#       run is finalized as awaiting_clarification with the waiting label and an
#       answerable situation comment. Poller's scan_answered restarts it via
#       --continue once the issue author replies.
#  12   issue carries the epic label — refused between the lock and the claim
#       (S2c, issue #81), before the issue is assigned to us. An epic collects
#       runnable sub-issues but is never itself runnable; the pickup search's
#       `-label:epic` reads GitHub's eventually-consistent SEARCH index, so this
#       gate re-checks the label authoritatively and is FAIL-CLOSED (unreadable
#       labels count as epic). The run dir is finalized blocked/is_epic_not_runnable
#       (or blocked/epic_check_failed when unreadable) and the lock released;
#       nothing is claimed and NO needs-human label is added (a pre-claim gate,
#       like S2b). A named run can override with --force.
#  13   a claude call hit the Claude subscription's usage limit (S6, S8 or S9,
#       issue #294) — the run is finalized usage_limited with the reset time in
#       run.json (usage_limit_reset_at), NO needs-human label and no comment; the
#       poller resumes it via --restart once the reset has passed, and starts no
#       other claude work on this machine until then.
#  14   serialized behind an older sibling run (S7, auto mode only, issue #338) —
#       the cycle review returned SERIALIZE #N for a same-repo sibling run that
#       started BEFORE this one; the runner added the blocked_by edge "this issue
#       is blocked by #N", posted a non-answerable comment, released the claim
#       and tore the local artefacts down (cleanup-run.sh). The run is finalized
#       blocked/serialized_behind_sibling with NO needs-human label: S2b lets the
#       issue run again once #N closes. If the auto-claimed label could not be
#       verified gone, the run exits 15 instead. A rejected SERIALIZE (not an
#       older listed sibling, unparseable) or a failed edge write never exits
#       14 or 15: it is logged as serialize_rejected / serialize_edge_failed and
#       the run continues as PROCEED.
#  15   serialized, but the auto-claimed label could not be verified gone (S7,
#       issue #355) — the run is finalized blocked/serialize_unclaim_failed,
#       keeps its artefacts and is handed to a human (needs-human + answerable
#       comment); a reply tears the run down via scan_blocked_answered.
#  16   cycle review dismissed a finding issue as a false positive (S7, auto mode
#       only, issue #481) — the issue body carries an audit's finding marker, so
#       the runner closed it as not planned with the review's reasoning (an
#       audit never reopens a not-planned finding), released the claim and tore
#       the local artefacts down. The run is finalized cancelled/finding_dismissed
#       with NO needs-human label. A DISMISS on an issue without the marker, or a
#       close that failed, never exits 16: it is logged as dismiss_rejected /
#       dismiss_close_failed and the run is handled as a BLOCKER (exit 4).
#
# --restart <run-dir> resumes a timed_out run with a ramped, capped timeout
# (base*(1+retry_count), cap RUN_ISSUES_CLAUDE_TIMEOUT_MAX). It skips pick/claim
# and re-enters Phase B. Budget is RUN_ISSUES_MAX_RETRIES (default 1).
# It also resumes a usage_limited run, from the phase the limit interrupted
# (S6 cycle review, S8 implementer or S9 evolution), WITHOUT spending that
# budget or ramping the timeout: a usage limit says nothing about the task.
#
# --continue <run-dir> resumes an awaiting_clarification run after the issue
# author has replied: it re-takes the lock, increments clarification_round,
# re-runs S6 cycle-review with the reply as context, and falls through the
# review gate.
# Loop cap is RUN_ISSUES_MAX_CLARIFICATIONS (default 3).

set -euo pipefail

# ---------- argument parsing ----------
MODE="start"
RESUME_RUN_DIR=""
RESUME_DECISION=""
RESTART_RUN_DIR=""
CONTINUE_RUN_DIR=""
REPO_ROOT=""
ISSUE_ARG=""
# Multi-remote (issue #53): the git remote name in the local clone that this
# run targets. Default "origin" preserves the legacy single-remote path. The
# poller passes --remote <name> per (repo × remote) iteration; resume/restart/
# continue read it from run.json (set in phase_a or via state_set).
REMOTE_NAME="origin"
# --force overrides the S2b blocked-by gate for a named run (issue #28): running
# an issue with an open dependency is almost always a mistake, so it must be a
# visible, deliberate act rather than a silent default. Never set by the poller.
FORCE=0

usage() {
  cat >&2 <<'USAGE'
usage:
  orchestrate.sh [--remote <name>] [--force] <repo-root> <issue-number>
  orchestrate.sh --resume <run-dir> --decision PROCEED|CANCEL
  orchestrate.sh --restart <run-dir>
  orchestrate.sh --continue <run-dir>
  orchestrate.sh --version
USAGE
  exit 1
}

# --version (issue #32): the first thing a diagnosis reaches for. Report which
# runner version is executing and how far it has drifted, then exit — before any
# mode dispatch, lock, or run-dir. Self-contained so it works even with no repo
# or issue argument. SCRIPT_DIR is redefined identically in the library-loading
# section below; that path is never reached here because we exit.
if [ "${1:-}" = "--version" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=lib/version.sh
  . "$SCRIPT_DIR/lib/version.sh"
  printf 'run-issues %s\n' "$(runner_version_summary "$SCRIPT_DIR")"
  exit 0
fi

if [ "${1:-}" = "--restart" ]; then
  MODE="restart"
  shift
  RESTART_RUN_DIR="${1:-}"
  [ -n "$RESTART_RUN_DIR" ] || usage
  [ -d "$RESTART_RUN_DIR" ] || { echo "orchestrate: run-dir not found: $RESTART_RUN_DIR" >&2; exit 1; }
elif [ "${1:-}" = "--continue" ]; then
  MODE="continue"
  shift
  CONTINUE_RUN_DIR="${1:-}"
  [ -n "$CONTINUE_RUN_DIR" ] || usage
  [ -d "$CONTINUE_RUN_DIR" ] || { echo "orchestrate: run-dir not found: $CONTINUE_RUN_DIR" >&2; exit 1; }
elif [ "${1:-}" = "--resume" ]; then
  MODE="resume"
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --decision)
        RESUME_DECISION="${2:-}"
        shift 2 || true
        ;;
      --decision=*)
        RESUME_DECISION="${1#*=}"
        shift
        ;;
      *)
        if [ -z "$RESUME_RUN_DIR" ]; then
          RESUME_RUN_DIR="$1"
          shift
        else
          usage
        fi
        ;;
    esac
  done
  [ -n "$RESUME_RUN_DIR" ] && [ -n "$RESUME_DECISION" ] || usage
  case "$RESUME_DECISION" in
    PROCEED|CANCEL) ;;
    *) echo "orchestrate: --decision must be PROCEED or CANCEL (got '$RESUME_DECISION')" >&2; exit 1 ;;
  esac
  [ -d "$RESUME_RUN_DIR" ] || { echo "orchestrate: run-dir not found: $RESUME_RUN_DIR" >&2; exit 1; }
else
  # Optional `--remote <name>` flag before the two positional args. Default
  # "origin" preserves the legacy invocation shape used by the slash command
  # (`orchestrate.sh <repo> <issue>`). Use a case-based glob match so the
  # `--remote=<name>` and `--remote <name>` shapes are both accepted.
  while :; do
    case "${1:-}" in
      --remote)
        REMOTE_NAME="${2:-origin}"
        shift 2 || true
        ;;
      --remote=*)
        REMOTE_NAME="${1#*=}"
        shift
        ;;
      --force)
        FORCE=1
        shift
        ;;
      *) break ;;
    esac
  done
  [ -n "$REMOTE_NAME" ] || REMOTE_NAME="origin"
  if [ "$#" -ne 2 ]; then usage; fi
  REPO_ROOT="$1"
  ISSUE_ARG="$2"
  # The repo check precedes library loading below, so resolve the lib dir here.
  # shellcheck source=lib/git-repo.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/git-repo.sh"
  is_git_repo_root "$REPO_ROOT" || { echo "orchestrate: not a git repo: $REPO_ROOT" >&2; exit 1; }
fi

RUN_ISSUES_AUTO="${RUN_ISSUES_AUTO:-0}"
if [ -z "${RUN_ISSUES_REVIEW_GATE:-}" ]; then
  if [ "$RUN_ISSUES_AUTO" = "1" ]; then
    RUN_ISSUES_REVIEW_GATE="auto"
  else
    RUN_ISSUES_REVIEW_GATE="interactive"
  fi
fi
# Merge-relevant labels copied from the source issue onto the created PR.
PR_LABELS_CSV="${RUN_ISSUES_PR_LABELS_CSV:-auto-merge}"

# ---------- library loading ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/machine-env.sh
# source_machine_env with CALLER PRECEDENCE (issue #144). Shared with pr-watch.sh
# so the precedence rule exists once; the copy that used to live here silently
# overwrote a caller's RUN_ISSUES_* choice, which let the test suite run the real
# claude CLI against its own stub.
#
# Loaded FIRST and captured immediately (issue #200): machine_env_capture defines
# "what the caller set" as the process environment at startup. Every library below
# materialises its own `${VAR:-default}` at source time, and the snapshot used to
# be taken after all of them — so lib/claude-call.sh's own default counted as a
# caller choice and was restored over whatever ~/.config/run-issues/env said,
# making RUN_ISSUES_CLAUDE_CMD/_MODEL unsettable from the machine's only config
# channel for a hand-started run. Pure function definitions, so an early source
# has no side effects; source_machine_env itself still runs later, before the S0
# gate (and now before ensure_node_runtime, which reads the final CLAUDE_CMD).
source "$SCRIPT_DIR/lib/machine-env.sh"
machine_env_capture
# NOTE the deliberate asymmetry with RUN_ISSUES_AUTO/RUN_ISSUES_REVIEW_GATE
# above: those are resolved BEFORE this point and are therefore part of the
# capture, so the env file cannot flip a run into auto mode. Whether a run is
# interactive is a property of how it was invoked, not of the machine it runs on
# — and RUN_ISSUES_REVIEW_GATE is derived from RUN_ISSUES_AUTO right there, so a
# later change to one would leave the other stale.
# Windows/Git Bash: give `jq` its --binary flag so its output is LF, not CRLF.
# Sourced before every library that reads jq output (lib/jq-binary.sh); only
# lib/machine-env.sh above precedes it, and it never calls jq.
# shellcheck source=lib/jq-binary.sh
. "$SCRIPT_DIR/lib/jq-binary.sh"
# shellcheck source=lib/git-remote.sh
source "$SCRIPT_DIR/lib/git-remote.sh"
# shellcheck source=lib/locking.sh
source "$SCRIPT_DIR/lib/locking.sh"
# shellcheck source=lib/issue.sh
source "$SCRIPT_DIR/lib/issue.sh"
# shellcheck source=lib/issue-images.sh
source "$SCRIPT_DIR/lib/issue-images.sh"
# shellcheck source=lib/worktree.sh
source "$SCRIPT_DIR/lib/worktree.sh"
# shellcheck source=lib/gitignore.sh
source "$SCRIPT_DIR/lib/gitignore.sh"
# shellcheck source=lib/host.sh
# runner_host (issue #213) — the one resolver for this machine's short
# hostname. state.sh sources it too (it writes run.json.host); named here as
# well because this script calls it directly in the situation reports.
source "$SCRIPT_DIR/lib/host.sh"
# shellcheck source=lib/state.sh
source "$SCRIPT_DIR/lib/state.sh"
# shellcheck source=lib/sibling-runs.sh
source "$SCRIPT_DIR/lib/sibling-runs.sh"
# shellcheck source=lib/review-guide.sh
source "$SCRIPT_DIR/lib/review-guide.sh"
# The runner's head-branch prefix (S4 names the branch with it).
# shellcheck source=lib/runner-pr.sh
source "$SCRIPT_DIR/lib/runner-pr.sh"
# shellcheck source=lib/status-read.sh
# For _iso_to_epoch: the S7 serialize gate compares a sibling's start with this
# run's in the same epoch arithmetic the poller and status.sh use (issue #338).
source "$SCRIPT_DIR/lib/status-read.sh"
# shellcheck source=lib/claude-call.sh
source "$SCRIPT_DIR/lib/claude-call.sh"
# shellcheck source=lib/evolution-findings.sh
source "$SCRIPT_DIR/lib/evolution-findings.sh"
# shellcheck source=lib/test-skips.sh
source "$SCRIPT_DIR/lib/test-skips.sh"
# shellcheck source=lib/accretion.sh
source "$SCRIPT_DIR/lib/accretion.sh"
# shellcheck source=lib/preflight.sh
source "$SCRIPT_DIR/lib/preflight.sh"
# shellcheck source=lib/hook-runner.sh
source "$SCRIPT_DIR/lib/hook-runner.sh"
# shellcheck source=lib/env-bootstrap.sh
source "$SCRIPT_DIR/lib/env-bootstrap.sh"
# shellcheck source=lib/labels.sh
source "$SCRIPT_DIR/lib/labels.sh"
# shellcheck source=lib/observed-defects.sh
source "$SCRIPT_DIR/lib/observed-defects.sh"
# shellcheck source=lib/version.sh
# Runner-version visibility (issue #32): read by _post_situation_to_issue so a
# hand-off report names the code version that produced it, and by --version.
source "$SCRIPT_DIR/lib/version.sh"
# lib/machine-env.sh is sourced at the TOP of this section, before every other
# library — see the comment there.
# shellcheck source=lib/github-app-auth.sh
# Sourced AFTER source_machine_env (below) populates env vars. We require the
# file to exist; the helper guards every side effect on gha_enabled, so loading
# it is a no-op when the App env vars are not set.
source "$SCRIPT_DIR/lib/github-app-auth.sh"

export POST_COMMIT_SYNC=1
export RUN_ISSUES_AUTO

# ---------- claude timeout configuration ----------
# Base wall-clock budget per claude invocation. Resolution order:
#   1. RUN_ISSUES_CLAUDE_TIMEOUT already set in the environment or the machine
#      env file (explicit override)
#   2. claude_timeout_seconds in the target repo's .claude/run-issues.json (opt-in,
#      same convention as .claude/db-clone.json)
#   3. claude-call.sh's own default (RUN_ISSUES_CLAUDE_TIMEOUT_DEFAULT, 3600s),
#      applied by claude_call_timeout at call time
# Step 2 was dead until issue #200: claude-call.sh materialised the default at
# source time, so the "already set?" test below was true on every run and no
# repo config ever applied. The variable is now left UNSET unless someone
# actually configured it, which is what makes that test mean what it says.
# On restart we ramp the budget up per retry; see restart_load_state.
RUN_ISSUES_CLAUDE_TIMEOUT_MAX="${RUN_ISSUES_CLAUDE_TIMEOUT_MAX:-3600}"

# The always-on coding standard (issue #175) follows the same three-step order
# and the same .claude/run-issues.json convention, but its resolver lives in
# lib/claude-call.sh rather than here: unlike the timeout, pr-watch.sh needs the
# repo-level lookup too, and CLAUDE.md §7 forbids a second copy of a shared
# primitive. load_repo_principles_file is called from the same places as
# load_repo_timeout, and like it must run after source_machine_env.

# load_repo_timeout <repo-root> — sets and exports RUN_ISSUES_CLAUDE_TIMEOUT from
# the repo config if present and not already overridden via the environment.
load_repo_timeout() {
  local repo="$1"
  # An explicit environment override always wins.
  if [ -n "${RUN_ISSUES_CLAUDE_TIMEOUT:-}" ]; then
    export RUN_ISSUES_CLAUDE_TIMEOUT
    return 0
  fi
  local cfg="$repo/.claude/run-issues.json"
  if [ -f "$cfg" ] && jq -e . "$cfg" >/dev/null 2>&1; then
    local t
    t=$(jq -r '.claude_timeout_seconds // empty' "$cfg" 2>/dev/null || true)
    case "$t" in
      ''|*[!0-9]*) : ;;  # absent or non-numeric: fall through to default
      *)
        RUN_ISSUES_CLAUDE_TIMEOUT="$t"
        export RUN_ISSUES_CLAUDE_TIMEOUT
        log "using repo claude_timeout_seconds=$t from $cfg"
        ;;
    esac
  fi
}

# load_repo_base_branch <repo-root> — prints the base branch name (or empty).
# Resolution order:
#   1. RUN_ISSUES_BASE_BRANCH from the environment (explicit override)
#   2. base_branch in the target repo's .claude/run-issues.json (opt-in, same
#      file/convention as claude_timeout_seconds)
#   3. empty -> caller treats it as "use the repo default" (origin/HEAD for the
#      worktree base, no --base for the PR) — fully backward compatible.
# Unlike load_repo_timeout this does NOT export: the base branch is only needed
# in this process (worktree base + `gh pr create --base`), so it prints to
# stdout for $(...) capture, keeping the function pure and testable.
load_repo_base_branch() {
  local repo="$1"
  if [ -n "${RUN_ISSUES_BASE_BRANCH:-}" ]; then
    printf '%s' "$RUN_ISSUES_BASE_BRANCH"
    return 0
  fi
  local cfg="$repo/.claude/run-issues.json"
  if [ -f "$cfg" ] && jq -e . "$cfg" >/dev/null 2>&1; then
    jq -r '.base_branch // empty' "$cfg" 2>/dev/null || true
  fi
}

# repo_declares_languages <worktree-path> — 0 = the target repo declares the
# languages of its human-visible surfaces, 1 = it does not.
#
# The package must not assert which human language a target repo speaks: that
# choice belongs to the repo, and shipping the operator's own preference would
# make a correct hit a coincidence rather than a derivation. The declaration
# therefore lives in the TARGET repo's own CLAUDE.md, and this reader is the
# machine half of the shape documented in principles/coding.md ("Määrittelyn
# muoto"): a heading line carrying the word `Languages`. Documented shape and
# detected shape are the same sentence on purpose — two ideas of "what counts as
# a declaration" is precisely the duplication CLAUDE.md §7 forbids.
#
# Deliberately NOT fail-closed, unlike the S2b/S2c gates: the gate that closes
# this hole sits at issue-writing time, where a human is present
# (/issue-runner:new-issue, /issue-runner:new-epic). A run must not stop because
# a repo has not been asked yet — it falls back to the coding standard's
# portable default (code and commit messages in English) and says so once, in
# the PR body.
LANGUAGE_DECL_PATTERN='^#{1,6}[^#]*languages'

repo_declares_languages() {
  local f="$1/CLAUDE.md"
  [ -f "$f" ] || return 1
  grep -qiE "$LANGUAGE_DECL_PATTERN" "$f"
}

# repo_loads_coding_standard <worktree-path> — 0 = the target repo's CLAUDE.md
# pulls the coding standard into project memory, 1 = it does not.
#
# principles/coding.md reaches the orchestrated agent as a system prompt, but a
# co-developer coding by hand in the target repo only ever loads what Claude Code
# reads as project memory: the repo's own CLAUDE.md and its `@` imports. The
# adoption procedure in README.md §5 therefore writes two things — a copy at
# .claude/principles.md and one import line pointing at it — and this reader is
# the machine half of exactly that shape. Documented shape and detected shape are
# the same sentence on purpose, the same way repo_declares_languages above is the
# machine half of the language block: two ideas of "what counts" is the
# duplication CLAUDE.md §7 forbids.
#
# The existence check is part of the sentence, not a bonus: an import line whose
# target was never committed loads nothing, so it must read the same as no import
# at all.
#
# Deliberately NOT fail-closed, for the same reason as the language reader: the
# adoption is a human's reviewed change in the target repo, and a run must not
# stop because it has not been made yet. A missing CLAUDE.md is a missing import.
CODING_STANDARD_IMPORT_PATH='.claude/principles.md'

repo_loads_coding_standard() {
  local wt="$1"
  local f="$wt/CLAUDE.md"
  [ -f "$f" ] || return 1
  local target
  while IFS= read -r target; do
    target="${target#./}"
    [ "$target" = "$CODING_STANDARD_IMPORT_PATH" ] || continue
    [ -f "$wt/$target" ] && return 0
  done < <(sed -n 's/^[[:space:]]*@\([^[:space:]][^[:space:]]*\).*$/\1/p' "$f")
  return 1
}

# ---------- helpers ----------
slugify_title() {
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | tr -c '[:alnum:]' '_' \
    | sed 's/_\{2,\}/_/g; s/^_//; s/_$//' \
    | cut -c1-32
}

log() {
  printf '[orchestrate %s] %s\n' "$(date -u +%FT%TZ)" "$*" >&2
}

# ---------- node runtime ----------
# The poller launches this script via a fresh tmux server whose environment
# lacks the interactive shell's nvm PATH (nvm is sourced in zsh/shared.zsh,
# interactive only). Only the npx invocation of RUN_ISSUES_CLAUDE_CMD needs a
# node bin: without it that override's claude calls die with exit 127 and the
# run stalls at S6. The default `claude` command needs no node runtime, so this
# is a no-op unless the configured command's first token is `npx`. When it is,
# source nvm (mirroring zsh/shared.zsh) so npx resolves regardless of launch
# context — poller/tmux, manual --restart, or --continue. Also a no-op when npx
# is already on PATH (the common interactive case).
# _source_nvm — source nvm's shell integration (nvm.sh) if present, so `nvm`
# becomes an available shell function in the CURRENT shell. Candidates, in order:
# an explicit RUN_ISSUES_NVM_SH override (the ONLY candidate when set — a
# non-existent override does NOT fall back, matching the watchlist-override rule,
# which also keeps tests hermetic against a real Homebrew nvm on the host), then
# $NVM_DIR/nvm.sh, then the Homebrew location. nvm.sh is NOT written for
# `set -euo pipefail`, so callers MUST relax `set +eu` around this call. Shared by
# ensure_node_runtime (npx resolution for the operator's driver) and
# select_node_runtime (.nvmrc activation, issue #287) so the two cannot drift on
# WHERE nvm lives. No-op when no candidate exists; callers verify with
# `command -v nvm` afterwards.
_source_nvm() {
  local -a candidates
  if [ -n "${RUN_ISSUES_NVM_SH:-}" ]; then
    candidates=("$RUN_ISSUES_NVM_SH")
  else
    candidates=("${NVM_DIR:-$HOME/.nvm}/nvm.sh" "/opt/homebrew/opt/nvm/nvm.sh")
  fi
  local c
  for c in "${candidates[@]}"; do
    if [ -s "$c" ]; then
      # shellcheck disable=SC1090
      . "$c"
      return 0
    fi
  done
}

ensure_node_runtime() {
  case "${RUN_ISSUES_CLAUDE_CMD%% *}" in
    npx) ;;
    *) return 0 ;;
  esac
  command -v npx >/dev/null 2>&1 && return 0
  # nvm.sh is not written for `set -euo pipefail`; relax while sourcing/using,
  # then restore. pipefail is unaffected by `set +eu`.
  set +eu
  _source_nvm
  command -v nvm >/dev/null 2>&1 && nvm use default >/dev/null 2>&1 || true
  set -eu
  command -v npx >/dev/null 2>&1 \
    || log "WARNING: npx not found after sourcing nvm; the npx RUN_ISSUES_CLAUDE_CMD will fail (exit 127)"
}

# ---------- machine-local secret provisioning ----------
# The Studio poller runs as a LaunchAgent, which does NOT inherit the
# interactive shell's environment. Secrets that the implementer needs to install
# private dependencies — most importantly GITHUB_TOKEN (read:packages) for
# @scope/* packages on GitHub Packages — are therefore absent, and a silent
# dependency-install failure used to burn the whole implementer timeout budget.
#
# Source a machine-local, gitignored env file (default ~/.config/run-issues/env,
# override via RUN_ISSUES_ENV_FILE) so those secrets reach EVERY path that ends
# in the implementer: normal start, --resume, --restart and --continue. Running
# this once at top level (before the MODE dispatch) covers all four uniformly.
#
# The file lives OUTSIDE any repo and MUST NOT be committed or baked into a
# plist (plists are deployed from the repo → forbidden for secrets). It is shell
# code that gets sourced, so it must be user-owned with chmod 600 — we warn (but
# do not fail) on laxer permissions. When the file is absent the behaviour is
# unchanged from before (one log line, no secrets injected) — no regression.
# The default path is applied by source_machine_env itself, not restated here:
# a second `${RUN_ISSUES_ENV_FILE:-...}` would be a copy of the same decision,
# and after issue #200 it would also materialise the variable AFTER the caller
# snapshot was taken — leaving the process pointing at a path the env file could
# then redirect, with nothing left to source.
#
# lib/machine-env.sh owns the sourcing and the precedence rule: inside the
# package's own RUN_ISSUES_*/PR_WATCH_* namespaces the caller's already-set value
# WINS over the file; everything else (secrets) keeps file-wins. Running this once
# at top level, before the MODE dispatch, covers start / --resume / --restart /
# --continue uniformly.
source_machine_env

# Runs AFTER source_machine_env because it reads the FINAL RUN_ISSUES_CLAUDE_CMD:
# the env file may set it to the npx invocation, and only then does a node
# runtime matter. Reading it any earlier (before the env file is sourced) would
# see the default `claude` and skip nvm for a machine that actually needs npx.
ensure_node_runtime

# ---------- S0: preflight dependency gate (issue #7) ----------
# A missing external dependency used to be diagnosed as something else entirely:
# an absent claude CLI made npx exit 127, which left an empty cycle-review output,
# which became an UNKNOWN decision, which finally posted "the implementer got
# stuck" on the issue — after the run had already taken a lock, claimed the issue
# and created a worktree. This gate moves the observation forward in time to the
# last moment at which nothing has happened yet.
#
# Placement is forced (see the header): after ensure_node_runtime and
# source_machine_env, before the MODE dispatch and therefore before phase_a
# creates the run dir.
#
# All output goes through log() to stderr. The poller pipes this script through
# `tee`, so stderr is the only channel that reaches the runs log — and `tee`
# swallows the exit code, which makes the message itself the diagnosis.
preflight_gate() {
  if [ "${RUN_ISSUES_SKIP_PREFLIGHT:-0}" = "1" ]; then
    log "S0_Preflight skipped (RUN_ISSUES_SKIP_PREFLIGHT=1)"
    return 0
  fi

  # Probing only the default invocation is what keeps the gate honest: an
  # overridden RUN_ISSUES_CLAUDE_CMD is the user's own driver, and running
  # `--version` on it would both guess its flags and fire a call the caller
  # never asked for.
  local mode="have"
  if [ "$RUN_ISSUES_CLAUDE_CMD" = "$RUN_ISSUES_CLAUDE_CMD_DEFAULT" ]; then
    mode="probe"
  fi

  local findings="" rc=0
  # shellcheck disable=SC2086
  findings=$(preflight_gate_report "$mode" $RUN_ISSUES_CLAUDE_CMD) || rc=$?

  # gh authentication is policy, not a fact about a tool, so it lives here
  # rather than in the pure module. `gh auth token` is deliberate: `gh auth
  # status` calls the API, which would make a network outage a new way for a
  # run to fail to start. Token validity and scopes are a deeper check that
  # belongs to an explicit doctor command, not to a per-run gate.
  if preflight_have gh && ! gh auth token >/dev/null 2>&1; then
    local auth_hint
    auth_hint="$(preflight_install_hint gh-auth)"
    if gha_enabled; then
      # In App mode the runs authenticate with an installation token, so a
      # missing personal login only affects remotes the App does not cover.
      findings="${findings}${findings:+$'\n'}MISSING (optional): gh auth — ${auth_hint} (GitHub App mode is enabled; personal login is only needed for non-App remotes)"
    else
      findings="${findings}${findings:+$'\n'}MISSING (required): gh auth — ${auth_hint}"
      rc=2
    fi
  fi

  # Repo write-access probe (issue #256). The `gh auth token` check above proves
  # a token EXISTS, not that it can write; a Read-only token sails through and
  # fails only after the run has reserved the issue (auto-claimed label needs
  # Triage) or built a worktree (push needs Write). This moves that failure to
  # S0, where nothing has happened yet.
  #
  # Guarded on REPO_ROOT because only the new-run (pick -> claim) path has a
  # target repo at this point: resume/restart/continue reload REPO_ROOT from
  # run.json later, and by then the claim is long past, so the failure this
  # guards against cannot occur. An unresolvable slug (a clone with no parseable
  # GitHub remote) is left un-probed on purpose: such a repo cannot fetch its
  # issue at all, so S1 fails visibly with no claim — there is no Read-only
  # token to slip a green light past here.
  #
  # The identity is the one the run WRITES with, and each identity has its own
  # probe: the App installation's grants in App mode, the personal login's repo
  # role otherwise. The personal probe must not run with the App's token — an
  # installation token's repo read reports every permission false, so it refused
  # every App-mode run (preflight_app_write_report has the details).
  if [ "${RUN_ISSUES_SKIP_REPO_WRITE_CHECK:-0}" != "1" ] && [ -n "$REPO_ROOT" ]; then
    local write_slug write_line write_rc=0
    write_slug=$(resolve_remote_to_owner_repo "$REPO_ROOT" "$REMOTE_NAME" 2>/dev/null) || write_slug=""
    if [ -n "$write_slug" ]; then
      if gha_enabled; then
        write_line=$(preflight_app_write_report "$write_slug") || write_rc=$?
      else
        write_line=$(preflight_repo_write_report "$write_slug") || write_rc=$?
      fi
      if [ "$write_rc" -eq 2 ]; then
        # A real verdict (no write, or an unreadable API answer).
        findings="${findings}${findings:+$'\n'}${write_line}"
        rc=2
      elif [ "$write_rc" -ne 0 ]; then
        # The App probe's advisory rc 1: the App identity itself was unavailable,
        # so the probe never ran — App-auth territory that surfaces through its
        # own channel. Warn, don't block.
        findings="${findings}${findings:+$'\n'}${write_line:-MISSING (optional): repo write access to ${write_slug} — the probe exited ${write_rc} without a finding}"
      fi
    fi
  fi

  local line
  if [ "$rc" -eq 2 ]; then
    log "S0_Preflight FAILED — required dependencies missing; nothing was locked, claimed or created:"
    while IFS= read -r line; do
      [ -n "$line" ] && log "  $line"
    done <<< "$findings"
    log "fix the above and re-run (exit 8)"
    exit 8
  fi

  if [ -n "$findings" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && log "WARNING: $line"
    done <<< "$findings"
  fi
  log "S0_Preflight ok (claude check: $mode)"
  return 0
}
preflight_gate

# ---------- globals (populated as we progress; also restored on resume) ----------
ISSUE_NUM=""
ISSUE_TITLE=""
ISSUE_BODY=""
ISSUE_COMMENTS=""
# ISSUE_IMAGES holds the rendered {{ISSUE_IMAGES}} prompt block (a list of
# locally downloaded image paths + a Read-tool instruction), or empty when the
# issue references no images. Computed once per process (see
# prepare_issue_images) and reused by both the cycle-review and implementer
# renders, so it is never persisted to run.json.
ISSUE_IMAGES=""
# Once-per-process guard for prepare_issue_images: the start/continue paths call
# it at S6 and again at S8, but a single process must download only once. A fresh
# --continue/--restart/--resume process starts with this reset to 0, so it
# re-downloads from the freshest issue.json (picking up a clarification reply's
# new image).
ISSUE_IMAGES_PREPARED=0
RUN_ID=""
RUN_DIR=""
BRANCH=""
WORKTREE_PATH=""
BASE_BRANCH=""
# run.json self_preassigned (issue #357): empty = legacy run, unclaim removes @me.
SELF_PREASSIGNED=""
CR_DECISION=""
CR_SERIALIZE_TARGET=""
DB_CLONE_VALUE=""
# PROVISION_TEST_ENV_PAIRS holds the KEY=VALUE lines emitted by the opt-in
# per-run test-env provisioning hook (S7c). It is repopulated on every path that
# reaches the implementer (the hook is re-run idempotently), so it is exported
# into the implementer's environment without needing to be persisted/restored.
PROVISION_TEST_ENV_PAIRS=""
LOCK_HELD=0
CLAIMED=0
CURRENT_STATE=""
RESTART_CONTEXT=""
# PHASE_B_FROM (issue #294): empty = phase_b runs from S7b. "S9_Evolution" =
# the implementer already finished and a usage limit interrupted evolution, so a
# restart resumes at S9 instead of re-running the implementer.
PHASE_B_FROM=""
# USAGE_LIMIT_RESUME_PHASE: the phase a usage_limited run is resumed in by
# --restart (S6_CycleReview, S8_Implementer, S9_Evolution); empty otherwise.
USAGE_LIMIT_RESUME_PHASE=""
# CLARIFICATION_CONTEXT is rendered into the cycle-review prompt. Empty on a
# normal first pass (the prompt section collapses); the --continue path fills
# it with the prior clarification headline + the issue author's reply.
CLARIFICATION_CONTEXT=""
# IS_CONTINUE distinguishes a first NEEDS_CLARIFICATION (exit 11, post marker)
# from a re-evaluation after a reply (still NEEDS_CLARIFICATION -> new marker,
# round+1, exit 11; BLOCKER -> hand to human, no loop).
IS_CONTINUE=0
# OWNER_REPO is the "owner/repo" string derived from `git remote get-url
# $REMOTE_NAME` (issue #53). When non-empty it is passed to every `gh issue …`
# / `gh pr create` call so the gh routes to the right org instead of inferring
# from cwd (which is wrong for non-origin remotes). Empty -> gh's legacy
# cwd-based resolution (origin); full backward compatibility.
OWNER_REPO=""
# REPO_SLUG is the repo component of this run's identity (issue #67): the
# filename-safe slug of `owner/repo` (fallback: repo dir basename). It is part
# of the lock name, run-id, branch and tmux session so two repos' issue #42
# cannot collide in the global lock/tmux namespaces. Persisted to run.json as
# `repo_slug`, and read back verbatim by --resume/--restart/--continue: a run
# created before #67 has no such field, keeps REPO_SLUG empty, and therefore
# keeps the legacy names it was started with for its whole life.
REPO_SLUG=""

# Retry budget: how many auto-restarts a single timed-out run may receive.
RUN_ISSUES_MAX_RETRIES="${RUN_ISSUES_MAX_RETRIES:-1}"
# Clarification loop cap: how many answer-and-re-review rounds before the run
# is handed to a human (the clarification loop does not converge).
RUN_ISSUES_MAX_CLARIFICATIONS="${RUN_ISSUES_MAX_CLARIFICATIONS:-3}"

# enter_state <state> — record the state both in a process global (cheap,
# used by the cleanup trap) and in run.json's current_state field (durable,
# survives a SIGKILL of the claude child). Before this, current_state was a
# dead field written only once as S0_Idle.
enter_state() {
  CURRENT_STATE="$1"
  [ -n "$RUN_DIR" ] && state_set "$RUN_DIR" current_state "$1" || true
}

# _status_is_terminal <run-dir> — returns 0 if run.json has a terminal
# status (anything other than initialized). Used to avoid double-finalizing
# from the trap when the rc-path already finalized.
# shellcheck disable=SC2329  # invoked indirectly from finalize_timeout / trap
_status_is_terminal() {
  local rd="$1"
  [ -f "$rd/run.json" ] || return 1
  local st
  st=$(jq -r '.status // "initialized"' "$rd/run.json" 2>/dev/null || echo "initialized")
  [ "$st" != "initialized" ]
}

# finalize_timeout <phase> [<reason>] — shared timeout finalization. Marks the
# run timed_out, records which phase was running, and emits an event. Idempotent
# guard lives in the callers (rc-path checks imp_rc=124; trap checks status).
#
# When the timed-out run has already spent its retry budget, hand it to a human
# here. This is the load-bearing path for the poller flow: a restarted run that
# times out AGAIN finalizes via this function, but the poller's scan_timed_out
# gate (retry_count < MAX) means restart_load_state's own budget branch never
# runs in autoflow. Without this check the issue would wedge silently with no
# needs-human signal. _hand_to_human is best-effort (all gh calls `|| true`), so
# a GitHub hiccup never breaks finalization — run.json is already terminal.
finalize_timeout() {
  local phase="$1"
  local reason="${2:-implementer_timeout}"
  log "implementer timed out in $phase — finalizing run as timed_out"
  state_set "$RUN_DIR" timeout_phase "$phase"
  state_finalize "$RUN_DIR" "timed_out" "$reason"
  state_event "$RUN_DIR" "implementer_timed_out" "phase=$phase" "reason=$reason"

  # Re-read retry_count from run.json (not a global): finalize_timeout is reached
  # from both the rc-path and the EXIT trap, where globals may be stale.
  local rc_now
  rc_now=$(jq -r '.retry_count // 0' "$RUN_DIR/run.json" 2>/dev/null || echo 0)
  if [ -n "$ISSUE_NUM" ] && [ "$rc_now" -ge "$RUN_ISSUES_MAX_RETRIES" ]; then
    log "timed_out run has exhausted its retry budget (retry_count=$rc_now >= max=$RUN_ISSUES_MAX_RETRIES) — handing to human"
    state_finalize "$RUN_DIR" "timed_out" "timeout_budget_exhausted"
    _hand_to_human "auto-restart-budgetti loppui ($rc_now/$RUN_ISSUES_MAX_RETRIES). Implementer-vaihe aikakatkesi toistuvasti." "$RUN_DIR/02-implementer.out" || true
    state_event "$RUN_DIR" "handed_to_human" "reason=timeout_budget_exhausted" "retry_count=$rc_now"
  fi
}

# finalize_usage_limit <phase> — the run hit the Claude usage limit (call_claude
# returned CLAUDE_USAGE_LIMIT_RC, issue #294). Finalize as usage_limited and exit
# 13. call_claude has already tripped the machine-wide gate and recorded
# usage_limit_reset_at in run.json; this records WHERE the run stopped so
# --restart resumes there.
#
# Deliberately NOT a hand-off: no needs-human label and no situation comment.
# Nothing is wrong that a human could fix — the poller resumes the run itself
# once the reset passes, and a comment per limited run would be noise exactly
# when every run on the machine is hitting the same limit.
#
# A limit inside a --continue cycle review must not lose the issue author's
# reply: the restart re-runs S6, and CLARIFICATION_CONTEXT is rebuilt from the
# file written here rather than from a marker scan that would no longer find
# the reply "new".
finalize_usage_limit() {
  local phase="$1"
  log "claude usage limit hit in $phase — finalizing run as usage_limited (resumes after the reset)"
  state_set "$RUN_DIR" usage_limit_phase "$phase"
  if [ "$phase" = "S6_CycleReview" ] && [ "$IS_CONTINUE" = "1" ]; then
    printf '%s' "$CLARIFICATION_CONTEXT" > "$RUN_DIR/usage-limit-clarification-context.txt"
    state_set "$RUN_DIR" usage_limit_continue "1"
  fi
  state_finalize "$RUN_DIR" "usage_limited" "usage_limit"
  local reset
  reset=$(jq -r '.usage_limit_reset_at // ""' "$RUN_DIR/run.json" 2>/dev/null || echo "")
  state_event "$RUN_DIR" "usage_limited" "phase=$phase" "reset_at=$reset"
  exit 13
}

# shellcheck disable=SC2329  # invoked indirectly via the EXIT trap
cleanup_on_exit() {
  local rc=$?
  # Safety net: if S8 killed the claude child hard enough that the rc-path
  # never ran (e.g. the whole subshell was signalled), the run could be left
  # non-terminal. Detect that here and finalize as timed_out so the issue is
  # eligible for auto-restart instead of wedging forever. We trust run.json
  # (re-read via jq) over the CURRENT_STATE global because the global may be
  # stale if a deeper failure occurred.
  if [ "$rc" != "10" ] && [ "$CURRENT_STATE" = "S8_Implementer" ] \
     && [ -n "$RUN_DIR" ] && ! _status_is_terminal "$RUN_DIR"; then
    finalize_timeout "S8_Implementer" "implementer_killed_in_S8" || true
  fi
  # Awaiting-review exit (10) keeps the lock alive so --resume still owns
  # the issue. Any other exit releases it — including awaiting_clarification
  # (exit 11): that state is parked across machines via the GitHub waiting
  # label + assignee, not the per-machine advisory lock, so --continue re-takes
  # the lock cleanly. The GitHub assignee remains in place as the durable claim.
  if [ "$LOCK_HELD" = "1" ] && [ -n "$ISSUE_NUM" ] && [ "$rc" != "10" ]; then
    unlock_issue "$ISSUE_NUM" "$REMOTE_NAME" "$REPO_SLUG" || true
  fi
  exit "$rc"
}
trap cleanup_on_exit EXIT

# resolve_owner_repo — derive OWNER_REPO from REPO_ROOT + REMOTE_NAME so every
# subsequent gh call can route via `gh --repo owner/repo` instead of relying on
# the cwd-based remote inference (which only picks up origin). For the legacy
# "origin" remote we leave OWNER_REPO EMPTY on purpose: the existing tests
# stub gh in repos that lack a github.com URL, and the empty value preserves
# the historical cwd-based gh path. A non-origin remote that does not resolve
# is fail-fast — the WHOLE point of opting in was to route to it.
resolve_owner_repo() {
  case "$REMOTE_NAME" in
    ""|origin)
      OWNER_REPO=""
      return 0
      ;;
  esac
  if ! OWNER_REPO=$(resolve_remote_to_owner_repo "$REPO_ROOT" "$REMOTE_NAME"); then
    log "ERROR: remote '$REMOTE_NAME' not found in $REPO_ROOT or URL not parseable — cannot continue"
    exit 1
  fi
  log "remote: routing gh via --repo $OWNER_REPO (remote=$REMOTE_NAME)"
}

# trust_filter_issue_json <issue-json> — narrow the run's issue snapshot, in
# place, to comments whose authors have write access (issue #343). Every prompt,
# the clarification-reply detection and the image download read this file, so
# filtering it once here covers all of them. The author cache is per run.
trust_filter_issue_json() {
  local f="$1"
  if ! issue_trusted_json "$f" "$f" "$REPO_ROOT" "$REMOTE_NAME" "$RUN_DIR/comment-authors.tsv" "$OWNER_REPO"; then
    log "WARNING: issue snapshot $f unreadable — comment trust filter not applied (nothing to leak)"
    return 0
  fi
  local omitted
  omitted=$(jq -r '.omitted_untrusted_comments // 0' "$f" 2>/dev/null || echo 0)
  [ "$omitted" = "0" ] || log "comment-trust: $omitted comment(s) left out — author lacks write access"
}

# resolve_repo_slug — derive REPO_SLUG from REPO_ROOT + REMOTE_NAME (issue #67).
# Called only on the NEW-run path: resume/restart/continue read the slug from
# run.json instead, so a run's identity never changes under it (a remote URL
# edit mid-run must not rename the lock the run is holding).
#
# Unlike resolve_owner_repo this is never fatal: repo_slug falls back to the repo
# dir basename, and an empty result simply means legacy naming.
resolve_repo_slug() {
  REPO_SLUG=$(repo_slug "$REPO_ROOT" "$REMOTE_NAME")
  if [ -n "$REPO_SLUG" ]; then
    log "repo: identity namespaced as '$REPO_SLUG' (remote=$REMOTE_NAME)"
  else
    log "WARNING: could not derive a repo slug for $REPO_ROOT — falling back to legacy (repo-agnostic) naming"
  fi
}

# ===========================================================================
# Phase A: pick → cycle-review
# ===========================================================================
phase_a() {
  load_repo_timeout "$REPO_ROOT"
  load_repo_principles_file "$REPO_ROOT"
  # Resolve OWNER_REPO from REMOTE_NAME up front so every subsequent gh call
  # can route via `gh --repo` for non-origin remotes (multi-org support), and
  # REPO_SLUG so lock / run-id / branch / tmux naming is repo-namespaced.
  resolve_owner_repo
  resolve_repo_slug

  # ---------- S1: pick issue ----------
  # A named issue number is REQUIRED (issue #99): the orchestrator no longer polls.
  # Automatic pickup is the poller's job — the package has exactly one pickup search
  # (pick_oldest_candidate, driven by the poller). A literal `poll` argument (or any
  # non-numeric value) falls through the numeric validation and exits 1 as a usage
  # error, naming the poller as the owner of automatic pickup.
  log "S1_PickIssue (remote=$REMOTE_NAME)"
  ISSUE_NUM=$(printf '%s' "$ISSUE_ARG" | sed 's/^#//')
  case "$ISSUE_NUM" in
    poll)        echo "orchestrate: automatic pickup is the poller's job — pass a concrete issue number" >&2; exit 1 ;;
    ''|*[!0-9]*) echo "orchestrate: invalid issue argument '$ISSUE_ARG' — expected an issue number" >&2; exit 1 ;;
  esac

  # Snapshot issue payload — used now for branch name and later (incl. resume).
  # Run-id is namespaced by repo AND remote so the same issue number in two
  # repos / two orgs gets distinct run-dirs, branches, locks and tmux sessions
  # (e.g. `<ts>-example-org-app-issue-5` vs `<ts>-example-org-report-issue-5`).
  # One label feeds all of them so the four derivations cannot drift apart.
  local id_label
  id_label=$(remote_label "$REMOTE_NAME" "$ISSUE_NUM" "$REPO_SLUG")
  RUN_ID="$(date +%Y%m%d-%H%M%S)-${id_label}"
  RUN_DIR="$REPO_ROOT/.claude/run-issues/$RUN_ID"
  mkdir -p "$RUN_DIR"
  local issue_json="$RUN_DIR/issue.json"
  fetch_issue_json "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$REMOTE_NAME" > "$issue_json"
  trust_filter_issue_json "$issue_json"
  ISSUE_TITLE=$(jq -r '.title // empty' "$issue_json")
  ISSUE_BODY=$(jq -r '.body // ""' "$issue_json")
  ISSUE_COMMENTS=$(issue_comments_block "$issue_json")
  local slug
  slug=$(slugify_title "$ISSUE_TITLE")
  [ -n "$slug" ] || slug="issue_${ISSUE_NUM}"

  state_init "$RUN_DIR" "$RUN_ID" "$REPO_ROOT" "$ISSUE_NUM"
  state_set "$RUN_DIR" "remote" "$REMOTE_NAME"
  [ -n "$OWNER_REPO" ] && state_set "$RUN_DIR" "owner_repo" "$OWNER_REPO"
  # repo_slug is the durable record of this run's naming generation: present =>
  # repo-namespaced names (post-#67), absent => legacy names. Every teardown path
  # (poller finalize_stalled, cleanup-run.sh, auto-clean.sh) reads it back so it
  # releases the lock this run actually holds — and no other repo's.
  [ -n "$REPO_SLUG" ] && state_set "$RUN_DIR" "repo_slug" "$REPO_SLUG"
  # A/B arm (issue #308): assigned once, here, on the only path that creates a
  # run. --resume/--restart/--continue never reach this line; they and every
  # call_claude read the arm back from run.json. No experiment = no field.
  local ab_arm
  ab_arm=$(ab_arm_assign "$RUN_DIR")
  if [ -n "$ab_arm" ]; then
    log "ab_arm=$ab_arm"
    state_event "$RUN_DIR" "ab_arm_assigned" "arm=$ab_arm"
  fi
  # Record the run path now, from the same issue.json snapshot every later phase
  # reads, so --continue / --restart cannot see a different path (issue #313).
  current_run_path >/dev/null
  enter_state "S1_PickIssue"
  state_event "$RUN_DIR" "issue_picked" "issue_number=$ISSUE_NUM" "title=$ISSUE_TITLE" "remote=$REMOTE_NAME"

  # Branch is also namespaced for non-origin so two orgs' issue #5 do not
  # collide on a single local branch name in the shared clone.
  BRANCH="${RUNNER_BRANCH_PREFIX}${id_label}-${slug}"
  state_set "$RUN_DIR" "branch" "$BRANCH"

  # ---------- S2: lock ----------
  enter_state "S2_Lock"
  log "S2_Lock issue=$ISSUE_NUM remote=$REMOTE_NAME"
  if ! lock_issue "$ISSUE_NUM" "$REMOTE_NAME" "$REPO_SLUG"; then
    log "lock held by another runner; exiting"
    state_finalize "$RUN_DIR" "lost_race" "lock_held"
    exit 3
  fi
  LOCK_HELD=1
  state_event "$RUN_DIR" "lock_acquired"

  # ---------- S2b: authoritative blocked-by gate (issue #28) ----------
  # The pickup search's `-is:blocked` reads GitHub's eventually-consistent SEARCH
  # index; a lag once leaked 25 blocked issues into pickup, launched one tick
  # apart in creation order. Re-check the strongly consistent dependency GRAPH
  # here — AFTER the lock (so only the runner that won the lock spends the API
  # call) and BEFORE the claim (so a blocked issue is never assigned to us). The
  # count is logged either way, so a bad pickup is visible in the log, not just
  # in colliding PRs. Fail-closed: an unreadable graph counts as blocked. --force
  # makes running a blocked issue a visible, deliberate act.
  local open_blockers=""
  if [ "$FORCE" = "1" ]; then
    log "S2b_BlockedCheck: --force set — bypassing blocked-by gate for issue=$ISSUE_NUM"
    state_event "$RUN_DIR" "blocked_check_forced"
  elif open_blockers=$(count_open_blockers "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO"); then
    log "S2b_BlockedCheck: issue=$ISSUE_NUM open_blockers=$open_blockers"
    state_event "$RUN_DIR" "blocked_check_done" "open_blockers=$open_blockers"
    if [ "$open_blockers" -gt 0 ]; then
      log "issue #$ISSUE_NUM is blocked by $open_blockers open dependency(ies) — refusing (pass --force to override)"
      state_finalize "$RUN_DIR" "blocked" "blocked_by_dependency"
      state_event "$RUN_DIR" "blocked_by_dependency" "open_blockers=$open_blockers"
      exit 9
    fi
  else
    log "issue #$ISSUE_NUM: blocked_by dependency graph unreadable — assuming blocked (fail-closed; pass --force to override)"
    state_finalize "$RUN_DIR" "blocked" "blocked_check_failed"
    state_event "$RUN_DIR" "blocked_check_failed"
    exit 9
  fi

  # ---------- S2c: authoritative epic gate (issue #81) ----------
  # The pickup search's `-label:epic` reads GitHub's eventually-consistent SEARCH
  # index, the same class of lag that once leaked 25 blocked issues past
  # `-is:blocked` (issue #28). An epic COLLECTS runnable sub-issues; it is never
  # itself runnable — running it launches the implementer against an aggregating
  # body and burns the whole timeout budget. Re-check the label authoritatively
  # here — AFTER the lock (only the lock winner pays the read) and BEFORE the
  # claim (an epic is never assigned to us). Same placement, cost and fail-closed
  # posture as S2b (docs/epic-orchestration.md §2.3). No needs-human label: like
  # S2b's pre-claim gates the issue is not ours, and an epic reaching here is a
  # rare index-lag artefact, not a human task. --force overrides (a named run may
  # deliberately target an epic). Lock is released by the EXIT trap (rc != 10).
  local is_epic_flag=""
  if [ "$FORCE" = "1" ]; then
    log "S2c_EpicCheck: --force set — bypassing epic gate for issue=$ISSUE_NUM"
    state_event "$RUN_DIR" "epic_check_forced"
  elif is_epic_flag=$(is_epic "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO"); then
    log "S2c_EpicCheck: issue=$ISSUE_NUM is_epic=$is_epic_flag"
    state_event "$RUN_DIR" "epic_check_done" "is_epic=$is_epic_flag"
    if [ "$is_epic_flag" = "1" ]; then
      log "issue #$ISSUE_NUM carries the epic label — not runnable; refusing (pass --force to override)"
      state_finalize "$RUN_DIR" "blocked" "is_epic_not_runnable"
      state_event "$RUN_DIR" "is_epic_not_runnable"
      exit 12
    fi
  else
    log "issue #$ISSUE_NUM: labels unreadable — assuming epic (fail-closed; pass --force to override)"
    state_finalize "$RUN_DIR" "blocked" "epic_check_failed"
    state_event "$RUN_DIR" "epic_check_failed"
    exit 12
  fi

  # ---------- S3: claim ----------
  enter_state "S3_Claim"
  log "S3_Claim issue=$ISSUE_NUM"
  # Snapshot the assignee set BEFORE claiming (issue #99): verify_claim now accepts
  # a pre-assigned issue (a human may have assigned themselves or a colleague), so
  # it checks the post-claim set equals this snapshot ∪ {@me} rather than "@me is
  # the sole assignee". A racing runner on another account still shows up as an
  # extra login and loses the race.
  local before_assignees before_rc=0
  before_assignees=$(issue_assignees "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$REMOTE_NAME") || before_rc=$?
  # Record whether @me was already assigned BEFORE the claim (issue #357), so every
  # unclaim path — here, serialize, resume_cancel, cleanup-run.sh — removes only an
  # assignment this run made and never a human's routing assignment (#238).
  SELF_PREASSIGNED=$(claim_self_preassigned "$before_assignees" "$before_rc")
  state_set "$RUN_DIR" "self_preassigned" "$SELF_PREASSIGNED"
  claim_issue "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO"
  state_event "$RUN_DIR" "claim_attempted"
  # Give a competing claim time to become visible before verify_claim reads the
  # assignees. Tests set the delay to 0 (issue #358); production keeps 5 s.
  sleep "${RUN_ISSUES_CLAIM_VERIFY_DELAY:-5}"
  if ! verify_claim "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$before_assignees" "$REMOTE_NAME"; then
    log "claim race lost after verification — unclaiming and exiting"
    unclaim_issue "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$SELF_PREASSIGNED"
    state_finalize "$RUN_DIR" "lost_race" "claim_lost"
    exit 3
  fi
  CLAIMED=1
  state_event "$RUN_DIR" "claim_verified"

  # ---------- S4: worktree ----------
  enter_state "S4_Worktree"
  # Resolve the opt-in base branch once and persist it so the --resume,
  # --restart and --continue paths (which never re-enter phase_a) read the
  # SAME base from run.json instead of re-reading config that may have drifted.
  BASE_BRANCH=$(load_repo_base_branch "$REPO_ROOT")
  state_set "$RUN_DIR" "base_branch" "$BASE_BRANCH"
  log "S4_Worktree run_id=$RUN_ID branch=$BRANCH base=${BASE_BRANCH:-<default>}"

  # Refresh the chosen remote BEFORE branching so the worktree's base is the
  # real remote tip. On a new run a stale base is unrecoverable (the whole run
  # builds on the wrong commit), so a failed fetch is fail-fast: blocked +
  # needs-human. Never `git pull` into a checkout — only fetch and let
  # create_worktree branch off <remote>/HEAD (or <remote>/<base_branch>).
  local fetch_rc=0
  refresh_origin "$REPO_ROOT" "$REMOTE_NAME" 2>"$RUN_DIR/origin-fetch.log" || fetch_rc=$?
  case "$fetch_rc" in
    0) state_event "$RUN_DIR" "origin_fetched" "phase=S4" "remote=$REMOTE_NAME" ;;
    2) log "S4: no '$REMOTE_NAME' remote — skipping fetch (local repo)"
       state_event "$RUN_DIR" "origin_fetch_skipped" "phase=S4" "reason=no_origin" "remote=$REMOTE_NAME" ;;
    1) log "S4: 'git fetch $REMOTE_NAME' failed — base would be stale; blocking"
       state_finalize "$RUN_DIR" "blocked" "origin_fetch_failed"
       state_event "$RUN_DIR" "origin_fetch_failed" "phase=S4" "remote=$REMOTE_NAME"
       _post_situation_to_issue "origin_fetch_failed" \
         "Remote-haku (\`git fetch $REMOTE_NAME\`) epäonnistui ennen worktreen luontia — feature-haara haarautuisi vanhentuneesta \`$REMOTE_NAME/main\`:sta. Tyypillisesti verkkokatko tai auth-ongelma. Tarkista yhteys — ajo yritetään uudelleen kun kommentoit issueen." \
         "$RUN_DIR/origin-fetch.log" blocked log
       _add_needs_human_label
       exit 5 ;;
  esac

  # create_worktree fails fast rather than branching off a wrong base. Its exit
  # code identifies WHICH failure so we attribute the block correctly (issue
  # #34 — one code made every failure look like a missing <remote>/HEAD and
  # printed the wrong fix): 2 = base ref unresolved (issue #27), 3 = leftover
  # branch from a previous run of this issue, 4 = other `git worktree add`
  # failure whose cause we do not name. The stderr captured into worktree_log
  # carries git's real error for cases 3 and 4.
  local worktree_log="$RUN_DIR/worktree-create.log"
  local worktree_rc=0
  WORKTREE_PATH=$(create_worktree "$REPO_ROOT" "$RUN_ID" "$BRANCH" "$BASE_BRANCH" "$REMOTE_NAME" 2>"$worktree_log") || worktree_rc=$?
  if [ "$worktree_rc" -ne 0 ]; then
    case "$worktree_rc" in
      2)
        log "S4: create_worktree failed — base ref unresolved; see $worktree_log"
        state_finalize "$RUN_DIR" "blocked" "worktree_base_unresolved"
        state_event "$RUN_DIR" "worktree_create_failed" "phase=S4" "remote=$REMOTE_NAME" "reason=base_unresolved"
        _post_situation_to_issue "worktree_base_unresolved" \
          "Worktreen base-haaraa ei voitu ratkaista ennen worktreen luontia — feature-haara olisi haarautunut väärästä commitista. Yleisin syy: \`$REMOTE_NAME/HEAD\` puuttuu kloonista (\`git remote add\` ei aseta sitä, vain \`git clone\`). Korjaus on lokissa nimetyllä komennolla, tai aseta \`base_branch\` repon \`.claude/run-issues.json\`:iin. Kun korjaus on tehty, kommentoi issueen — ajo yritetään uudelleen." \
          "$worktree_log" blocked log
        ;;
      3)
        log "S4: create_worktree failed — leftover branch '$BRANCH' from a previous run; see $worktree_log"
        state_finalize "$RUN_DIR" "blocked" "worktree_leftover_branch"
        state_event "$RUN_DIR" "worktree_create_failed" "phase=S4" "remote=$REMOTE_NAME" "reason=leftover_branch"
        _post_situation_to_issue "worktree_leftover_branch" \
          "Worktreen luonti epäonnistui: paikallinen haara \`$BRANCH\` on jäänne saman issuen edellisestä ajosta. Suljettu PR (\`gh pr close --delete-branch\`) poistaa vain remote-haaran, joten paikallinen jää. Kommentoi issueen niin ajo siivotaan ja yritetään uudelleen automaattisesti — tai siivoa käsin \`cleanup-run.sh --repo $REPO_ROOT --issue $ISSUE_NUM\`. Älä aja \`git remote set-head\`, se ei liity tähän." \
          "$worktree_log" blocked log
        ;;
      *)
        log "S4: create_worktree failed (rc=$worktree_rc) — 'git worktree add' error; see $worktree_log"
        state_finalize "$RUN_DIR" "blocked" "worktree_create_failed"
        state_event "$RUN_DIR" "worktree_create_failed" "phase=S4" "remote=$REMOTE_NAME" "reason=create_failed"
        _post_situation_to_issue "worktree_create_failed" \
          "Worktreen luonti epäonnistui (\`git worktree add\`) — base-haara ratkesi, joten syy on itse luonnissa (esim. olemassa oleva worktree-hakemisto, levytila tai oikeudet). Todellinen virhe on liitetyssä lokissa; en arvaa syytä sen yli. Korjaa este ja kommentoi issueen — ajo yritetään uudelleen." \
          "$worktree_log" blocked log
        ;;
    esac
    _add_needs_human_label
    exit 5
  fi
  state_set "$RUN_DIR" "worktree_path" "$WORKTREE_PATH"
  state_event "$RUN_DIR" "worktree_created" "path=$WORKTREE_PATH"

  # ---------- S5: db clone (opt-in) ----------
  enter_state "S5_DBClone"
  log "S5_DBClone"
  local db_clone_log="$RUN_DIR/db-clone.log"
  set +e
  "$SCRIPT_DIR/db-clone/db-clone.sh" "$REPO_ROOT" "$RUN_ID" > "$db_clone_log" 2>&1
  local db_rc=$?
  set -e
  case "$db_rc" in
    0)
      DB_CLONE_VALUE=$(grep -E '^RUN_ISSUES_DB_CLONE=' "$db_clone_log" | tail -1 | cut -d= -f2-)
      state_set "$RUN_DIR" "db_clone" "$DB_CLONE_VALUE"
      state_event "$RUN_DIR" "db_clone_ok" "value=$DB_CLONE_VALUE"
      ;;
    1)
      state_event "$RUN_DIR" "db_clone_skipped"
      ;;
    *)
      log "db-clone failed (rc=$db_rc) — see $db_clone_log"
      state_finalize "$RUN_DIR" "blocked" "db_clone_rc_$db_rc"
      _post_situation_to_issue "db_clone_failed" \
        "Tietokannan kloonaus epäonnistui (rc=$db_rc) ennen toteutusvaihetta. Tarkista DB-klooni-konfiguraatio ja palvelut — ajo yritetään uudelleen kun kommentoit issueen." \
        "$db_clone_log" blocked
      _add_needs_human_label
      exit 5
      ;;
  esac

  # ---------- S6: cycle review ----------
  run_cycle_review
}

# prepare_issue_images — download images embedded in the issue (body + comments)
# into <run-dir>/attachments/ and populate the ISSUE_IMAGES prompt block. Pure
# best-effort: any failure (auth/network/404/non-image) leaves ISSUE_IMAGES empty
# and the run proceeds in text mode, exactly like an issue with no images.
#
# The run dir is already gitignored (ensure_run_issues_gitignore covers
# .claude/run-issues/), so attachments never leak into the target repo. The gh
# token used for the download stays inside download_issue_images and is never
# logged or persisted. Called on every path that renders a prompt; the download
# is idempotent (reuses already-downloaded files), so the S6->S8 chain and the
# --resume/--restart/--continue re-runs do not re-fetch.
prepare_issue_images() {
  # Once per process: S6 (cycle-review) and S8 (implementer) both call this, but
  # the download must happen once. A separate --continue/--restart/--resume
  # process has this reset, so it re-evaluates the freshest issue.json.
  [ "$ISSUE_IMAGES_PREPARED" = "1" ] && return 0
  ISSUE_IMAGES_PREPARED=1

  ISSUE_IMAGES=""
  local issue_json="$RUN_DIR/issue.json"
  [ -f "$issue_json" ] || return 0
  local dest="$RUN_DIR/attachments"

  local paths
  paths=$(download_issue_images "$issue_json" "$dest" 2>>"$RUN_DIR/issue-images.log") || true
  # URLs on non-GitHub hosts are never fetched (SSRF); the prompt names them.
  local skipped=""
  [ -f "$dest/skipped-urls.txt" ] && skipped=$(cat "$dest/skipped-urls.txt" 2>/dev/null || true)
  [ -n "$paths" ] || [ -n "$skipped" ] || return 0

  local -a arr=()
  while IFS= read -r p; do
    [ -n "$p" ] && arr+=("$p")
  done <<EOF
$paths
EOF
  [ "${#arr[@]}" -gt 0 ] || [ -n "$skipped" ] || return 0

  ISSUE_IMAGES=$(ISSUE_IMAGES_SKIPPED="$skipped" build_issue_images_block ${arr[@]+"${arr[@]}"})
  log "issue-images: prepared ${#arr[@]} image(s) for the prompt"
  state_event "$RUN_DIR" "issue_images_prepared" "count=${#arr[@]}" || true
}

# prepare_sibling_runs — fills SIBLING_RUNS with the cycle-review section of
# the same repo's sibling runs (lib/sibling-runs.sh, issue #337) and logs the
# outcome. Never fatal: the section is an optimisation, not a gate.
#
# The rows the section was rendered from are kept in $RUN_DIR/sibling-runs.jsonl
# so the S7 serialize gate validates SERIALIZE #N against exactly the set the
# review saw (issue #338). Removed first: a --continue's fresh S6 must never read
# the previous pass's list, and an absent file means "unknown".
SIBLING_RUNS=""
prepare_sibling_runs() {
  local rows_file="$RUN_DIR/sibling-runs.jsonl"
  rm -f "$rows_file"
  SIBLING_RUNS=$(sibling_runs_section "$REPO_ROOT" "$OWNER_REPO" "$REMOTE_NAME" \
    "$RUN_DIR" "$ISSUE_NUM" "$rows_file" 2>/dev/null) || true
  # The review can only judge "started before this run" (SERIALIZE) if it is
  # told when this run started — the gate compares against the same field.
  local own_started
  own_started=$(jq -r '.started_at // ""' "$RUN_DIR/run.json" 2>/dev/null || true)
  SIBLING_RUNS="Tämän ajon aloitusaika: \`${own_started:-tuntematon}\`."$'\n\n'"$SIBLING_RUNS"
  local count
  count=$(printf '%s\n' "$SIBLING_RUNS" | grep -c '^- \*\*' || true)
  case "$SIBLING_RUNS" in
    *"ei voitu lukea"*)
      log "sibling-runs: could not be read — the review prompt says so"
      state_event "$RUN_DIR" "sibling_runs_read" "result=error" || true ;;
    *)
      log "sibling-runs: $count sibling run(s)"
      state_event "$RUN_DIR" "sibling_runs_read" "result=ok" "count=$count" || true ;;
  esac
}

# run_light_review — the light-run branch of S6 (issue #312). Runs a short
# prompt that checks only two things — the code still matches the issue, and the
# change is bounded — under its own step id (01-cycle-review-light), so the
# LIGHT_REVIEW phase settings of lib/claude-call.sh apply without new machinery.
# Returns 0 with CR_DECISION=PROCEED when the light classification holds; its
# output then BECOMES 01-cycle-review.out, so S7/S8/S9 read it exactly where they
# read a full review. Returns 1 when the run must escalate to the full review —
# on an explicit ESCALATE and on anything unparseable (an empty .out, a crashed
# CLI): escalating costs one full review, guessing "light" would skip it. The
# escalation needs no human; the caller just carries on into the full review.
run_light_review() {
  local lr_prompt="$RUN_DIR/01-cycle-review-light.prompt"
  render_prompt \
    "$SCRIPT_DIR/prompts/01-cycle-review-light.md" \
    "$lr_prompt" \
    "ISSUE_BODY=$ISSUE_BODY" \
    "ISSUE_COMMENTS=$ISSUE_COMMENTS" \
    "ISSUE_IMAGES=$ISSUE_IMAGES" \
    "REPO_ROOT=$REPO_ROOT" \
    "SIBLING_RUNS=$SIBLING_RUNS"

  local lr_rc=0
  (
    cd "$WORKTREE_PATH"
    call_claude "$RUN_DIR" "01-cycle-review-light" "$lr_prompt"
  ) || lr_rc=$?
  [ "$lr_rc" = "$CLAUDE_USAGE_LIMIT_RC" ] && finalize_usage_limit "S6_CycleReview"

  local lr_out="$RUN_DIR/01-cycle-review-light.out" lr_decision
  lr_decision=$(grep -E '^LIGHT_REVIEW_DECISION:' "$lr_out" 2>/dev/null | tail -1 | awk '{print $2}' || true)
  state_set "$RUN_DIR" "light_review_decision" "${lr_decision:-UNKNOWN}"
  state_event "$RUN_DIR" "light_review_done" "decision=${lr_decision:-UNKNOWN}"

  if [ "$lr_decision" = "LIGHT" ]; then
    cp "$lr_out" "$RUN_DIR/01-cycle-review.out"
    CR_DECISION="PROCEED"
    state_set "$RUN_DIR" "cycle_review_decision" "$CR_DECISION"
    state_event "$RUN_DIR" "cycle_review_done" "decision=$CR_DECISION" "path=light"
    return 0
  fi
  local reason="escalate"
  [ "$lr_decision" = "ESCALATE" ] || reason="no_decision"
  log "light review did not hold (decision=${lr_decision:-UNKNOWN}) — escalating to the full cycle review"
  RUN_PATH="light_escalated"
  state_set "$RUN_DIR" "run_path" "$RUN_PATH"
  state_event "$RUN_DIR" "light_review_escalated" "reason=$reason"
  return 1
}

# run_cycle_review — S6. Renders and runs the cycle-review prompt, parses the
# decision into CR_DECISION, and records it. Reads the optional global
# CLARIFICATION_CONTEXT: phase_a leaves it empty (the prompt section collapses);
# the --continue path fills it with the prior headline + the reply so the
# review is re-evaluated in light of the answer. This is the single cycle-review
# code path — there is no second one; the light review (issue #312) is a branch
# in front of it that either replaces it or falls through into it.
#
# run.json's run_path records which path the run took — standard, heavy, light,
# or light_escalated — so consumption reports can tell them apart. The path is
# classified by issue_run_path alone (the one run-path label reader; heavy wins
# over light), from the run's cached issue.json on every S6 entry, so --restart
# and the usage-limit re-run follow the labels as they stand. The RUN_PATH cache
# and run.json are always written together: a heavy run is recorded as heavy
# here, so a --continue in a new process still reads heavy from run.json and
# keeps the review merge gate and the diagnosis gate (issue #435). A --continue always takes
# the full review and keeps the recorded run_path: only the full review asks for
# clarification, and the reply must be re-evaluated by the analysis that asked.
run_cycle_review() {
  enter_state "S6_CycleReview"
  log "S6_CycleReview"
  local repo_claude_md=""
  [ -f "$REPO_ROOT/CLAUDE.md" ] && repo_claude_md=$(cat "$REPO_ROOT/CLAUDE.md")

  # Download any embedded issue images so the cycle-review agent can Read them.
  prepare_issue_images

  # The same repo's other live runs and open runner PRs (issue #337), computed
  # once for both review branches. Advisory: a read failure renders as such in
  # the prompt and never stops the run.
  prepare_sibling_runs

  # A --continue keeps the run_path its first S6 pass recorded.
  if [ -z "$CLARIFICATION_CONTEXT" ]; then
    RUN_PATH=$(issue_run_path "$RUN_DIR/issue.json")
    state_set "$RUN_DIR" "run_path" "$RUN_PATH"   # heavy | light | standard
    if [ "$RUN_PATH" = "light" ]; then
      log "S6_CycleReview: issue carries $RUN_PATH_LIGHT_LABEL — running the light review"
      run_light_review && return 0
    fi
  fi

  # The target repo's REVIEW.md (issue #472), from the run's worktree: S4 just
  # branched it off a fresh base, whereas REPO_ROOT's checkout can sit on any
  # old branch. The light review does not take it.
  local review_guide
  review_guide=$(review_guide_section "$(review_guide_from_file "$WORKTREE_PATH/REVIEW.md")")

  local cr_prompt="$RUN_DIR/01-cycle-review.prompt"
  render_prompt \
    "$SCRIPT_DIR/prompts/01-cycle-review.md" \
    "$cr_prompt" \
    "ISSUE_BODY=$ISSUE_BODY" \
    "ISSUE_COMMENTS=$ISSUE_COMMENTS" \
    "ISSUE_IMAGES=$ISSUE_IMAGES" \
    "REPO_ROOT=$REPO_ROOT" \
    "REPO_CLAUDE_MD=$repo_claude_md" \
    "CLARIFICATION_CONTEXT=$CLARIFICATION_CONTEXT" \
    "SIBLING_RUNS=$SIBLING_RUNS" \
    "REVIEW_GUIDE=$review_guide" \
    "RUN_PATH_SECTION=$(run_path_section 01-cycle-review)"

  local cr_rc=0
  (
    cd "$WORKTREE_PATH"
    call_claude "$RUN_DIR" "01-cycle-review" "$cr_prompt"
  ) || cr_rc=$?
  [ "$cr_rc" = "$CLAUDE_USAGE_LIMIT_RC" ] && finalize_usage_limit "S6_CycleReview"

  local cr_out="$RUN_DIR/01-cycle-review.out"
  # `|| true`: an output with no decision line (an empty .out, a crashed CLI)
  # makes grep exit 1, and under `set -euo pipefail` that used to kill the
  # orchestrator right here — silently, with no finalization (issue #294). An
  # empty decision is handled by review_gate as a blocker instead.
  local cr_line
  cr_line=$(grep -E '^CYCLE_REVIEW_DECISION:' "$cr_out" 2>/dev/null | tail -1 || true)
  CR_DECISION=$(printf '%s\n' "$cr_line" | awk '{print $2}')
  # SERIALIZE #N (issue #338): the target is taken only from the exact form; any
  # other shape leaves it empty and the serialize gate rejects it as unparseable.
  CR_SERIALIZE_TARGET=""
  if [[ "$cr_line" =~ ^CYCLE_REVIEW_DECISION:[[:space:]]+SERIALIZE[[:space:]]+#([0-9]+)[[:space:]]*$ ]]; then
    CR_SERIALIZE_TARGET="${BASH_REMATCH[1]}"
  fi
  state_set "$RUN_DIR" "cycle_review_decision" "${CR_DECISION:-UNKNOWN}"
  [ "$CR_DECISION" = "SERIALIZE" ] \
    && state_set "$RUN_DIR" "cycle_review_serialize_target" "${CR_SERIALIZE_TARGET:-}"
  state_event "$RUN_DIR" "cycle_review_done" "decision=${CR_DECISION:-UNKNOWN}"
  record_observed_defects
}

# record_observed_defects — file the full cycle review's
# CYCLE_REVIEW_OBSERVED_DEFECT lines as `observed` issues (issue #391). Opt-in
# (RUN_ISSUES_OBSERVED_DEFECTS=1, the poller's default) and never a gate: it
# runs after the decision is recorded, for every decision, and nothing it does
# changes CR_DECISION or the run's exit. The light review returns before this.
record_observed_defects() {
  [ "${RUN_ISSUES_OBSERVED_DEFECTS:-0}" = 1 ] || return 0
  local res line found=0 written=0
  res=$(observed_defects_record "$RUN_DIR/01-cycle-review.out" "$OWNER_REPO" "$ISSUE_NUM" \
          "${RUN_ISSUES_OBSERVED_DEFECT_MAX:-$OBSERVED_DEFECT_MAX_DEFAULT}" \
          "$RUN_DIR/observed-defects.index.tsv" 2>&1) || true
  [ -n "$res" ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    log "S6_CycleReview: $line"
    case "$line" in
      "observed-defect: created "*|"observed-defect: reopened "*)
        found=$((found + 1)); written=$((written + 1)) ;;
      "observed-defect: exists "*|"observed-defect: dismissed "*|"observed-defect: FAILED "*)
        found=$((found + 1)) ;;
    esac
  done <<EOF
$res
EOF
  state_event "$RUN_DIR" "observed_defects" "count=$found" "written=$written" || true
}

# _serialize_reject <reason> — a SERIALIZE that is not taken: the run carries on
# as PROCEED (the behaviour before issue #338), the reason is logged and kept.
_serialize_reject() {
  log "serialize gate: SERIALIZE #${CR_SERIALIZE_TARGET:-?} rejected ($1) — continuing as PROCEED"
  state_event "$RUN_DIR" "serialize_rejected" "reason=$1" "target=${CR_SERIALIZE_TARGET:-}"
  CR_DECISION="PROCEED"
  state_set "$RUN_DIR" "cycle_review_decision" "$CR_DECISION"
}

# serialize_gate — S7, auto mode, CR_DECISION=SERIALIZE (issue #338). Turns an
# overlap with a sibling run into a dependency: "this issue is blocked by #N",
# after which S2b runs it once #N closes. Either exits 14 (or 15) or returns with
# CR_DECISION=PROCEED.
#
# Acyclic by construction: the edge is written only when the sibling's start key
# (a local run's started_at, a PR's created_at — never earlier than that run's
# own start) is STRICTLY earlier than this run's started_at. Every edge points to
# an earlier start, so no chain of edges can return to where it began. The key
# comes from the rows S6 recorded, never from the review's text.
#
# Order is what keeps the issue out of a half state: the edge is written first
# (and verified by a re-read); if it fails nothing has been written to GitHub
# and the run carries on as PROCEED — exactly the pre-#338 behaviour. Only after
# the edge holds are the comment, the unclaim and the local teardown done.
serialize_gate() {
  local target="${CR_SERIALIZE_TARGET:-}"
  local rows_file="$RUN_DIR/sibling-runs.jsonl"
  local cr_out="$RUN_DIR/01-cycle-review.out"

  [ -n "$target" ] || { _serialize_reject unparseable; return 0; }
  [ "$target" != "$ISSUE_NUM" ] || { _serialize_reject self; return 0; }
  [ -f "$rows_file" ] || { _serialize_reject siblings_unknown; return 0; }
  local sibling
  sibling=$(jq -c --argjson n "$target" 'select(.issue == $n)' "$rows_file" 2>/dev/null | head -1 || true)
  [ -n "$sibling" ] || { _serialize_reject not_a_sibling; return 0; }

  local sib_started own_started sib_epoch own_epoch
  sib_started=$(printf '%s' "$sibling" | jq -r '.started_at // ""')
  own_started=$(jq -r '.started_at // ""' "$RUN_DIR/run.json" 2>/dev/null || true)
  sib_epoch=$(_iso_to_epoch "$sib_started")
  own_epoch=$(_iso_to_epoch "$own_started")
  if [ -z "$sib_epoch" ] || [ -z "$own_epoch" ] || [ "$sib_epoch" -ge "$own_epoch" ]; then
    _serialize_reject not_older
    return 0
  fi
  # Belt and braces for edges a human drew: never block on an issue that is
  # already blocked by this one. An unreadable graph does not stop the gate —
  # the start-time order above already rules out a cycle among runner edges.
  local sib_blockers
  if sib_blockers=$(list_blocked_by "$REPO_ROOT" "$target" "$OWNER_REPO"); then
    if printf '%s\n' "$sib_blockers" | cut -f1 | grep -qx "$ISSUE_NUM"; then
      _serialize_reject would_cycle
      return 0
    fi
  fi

  # (b) The edge, verified. A closed target is no wait at all: S2b would pick
  # the issue straight back up and the same sibling row would serialize it
  # again on every tick. Any other failure leaves GitHub as it was (an edge
  # that could not be verified is removed again): carry on.
  local edge_rc=0
  add_blocked_by "$REPO_ROOT" "$ISSUE_NUM" "$target" "$OWNER_REPO" "$REMOTE_NAME" || edge_rc=$?
  if [ "$edge_rc" = 3 ]; then
    _serialize_reject target_closed
    return 0
  fi
  if [ "$edge_rc" != 0 ]; then
    log "serialize gate: could not add the blocked_by edge #$ISSUE_NUM -> #$target — continuing as PROCEED"
    state_event "$RUN_DIR" "serialize_edge_failed" "target=$target"
    CR_DECISION="PROCEED"
    state_set "$RUN_DIR" "cycle_review_decision" "$CR_DECISION"
    return 0
  fi
  log "serialize gate: #$ISSUE_NUM is now blocked by #$target (sibling started $sib_started)"
  state_set "$RUN_DIR" "serialized_behind" "$target"

  # (c) Why — not answerable: the wait ends by itself when #N closes.
  local src
  src=$(printf '%s' "$sibling" | jq -r 'if .source == "pr" then "PR #\(.pr)" else "paikallinen ajo" end')
  _post_situation_to_issue "serialized" \
    "Ajo sarjoitettiin sisarajon #$target perään. Cycle review totesi, että #$target (aloitettu $sib_started, lähde: $src) toteuttaa saman muutoksen, joten tätä ei toteuteta rinnakkain. Issuelle lisättiin riippuvuus \"blocked by #$target\" ja varaus vapautettiin: ajo käynnistyy uudelleen automaattisesti, kun #$target suljetaan. Tämä ei vaadi toimenpiteitä." \
    "$cr_out" 0 prose

  # (d) Release the claim and verify the reservation label is gone: a blocked
  # issue that stays auto-claimed would never re-enter pickup.
  unclaim_issue "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$SELF_PREASSIGNED"
  [ "$IS_CONTINUE" = "1" ] && _remove_waiting_label
  local labels
  if ! labels=$(issue_label_names "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$REMOTE_NAME") \
     || printf '%s\n' "$labels" | grep -qx "$AUTO_CLAIMED_LABEL"; then
    # The one half state left: blocked AND still reserved — the wait no longer
    # ends by itself. Keep the artefacts and hand to a human with an answerable
    # comment; a reply tears the run down (scan_blocked_answered) and S2b takes
    # it from there.
    state_finalize "$RUN_DIR" "blocked" "serialize_unclaim_failed"
    state_event "$RUN_DIR" "serialized" "behind=$target" "unclaim=failed"
    _hand_to_human \
      "Ajo sarjoitettiin sisarajon #$target perään, mutta varauslabelin \`$AUTO_CLAIMED_LABEL\` poistoa ei voitu varmistaa, joten issue ei palaa poimintaan itsestään. Kommentoi tähän issueen — ajo siivotaan ja issue odottaa #$target:n sulkeutumista. (Pelkkä labelin poisto jättäisi ajon jäänteet, joihin seuraava ajo kaatuisi.)" \
      "" blocked
    exit 15
  fi

  # (e) Finalize, then (f) tear the local artefacts down so the next run of
  # this issue does not trip over the leftover branch (worktree_leftover_branch).
  # cleanup-run.sh archives the run-dir, so nothing is written to it afterwards;
  # the EXIT trap's lock release is idempotent.
  state_finalize "$RUN_DIR" "blocked" "serialized_behind_sibling"
  state_event "$RUN_DIR" "serialized" "behind=$target"
  local cl_rc=0
  "$SCRIPT_DIR/cleanup-run.sh" --repo "$REPO_ROOT" "$RUN_ID" --yes >&2 || cl_rc=$?
  [ "$cl_rc" = 0 ] || log "serialize gate: cleanup-run.sh exited $cl_rc — local artefacts may remain"
  exit 14
}

# _dismiss_reject <reason> — a DISMISS that is not taken. Unlike a rejected
# SERIALIZE (whose fallback is the pre-#338 PROCEED), a rejected DISMISS falls
# back to BLOCKER: the review said "no code change", so implementing anyway
# would act against it, and the run goes to a human the way any unknown
# decision does.
_dismiss_reject() {
  log "dismiss gate: DISMISS rejected ($1) — handling as BLOCKER"
  state_event "$RUN_DIR" "$2" "reason=$1"
  CR_DECISION="BLOCKER"
  state_set "$RUN_DIR" "cycle_review_decision" "$CR_DECISION"
}

# dismiss_gate — S7, auto mode, CR_DECISION=DISMISS (issue #481). The cycle
# review showed an audit finding to be a false positive: the task is done and
# no code changes. Either exits 16 or returns with CR_DECISION=BLOCKER.
#
# server-state-guard: the open → closed-as-not-planned transition is taken only
# for an issue whose body (fetched by the orchestrator at S1, not reported by
# the agent) carries a finding marker — an issue an audit wrote. A human's
# issue is never closed on the agent's word.
#
# Order (atomic-write): the GitHub close comes first; only once it holds is the
# run finalized locally. A failed close leaves the run on the BLOCKER path, so
# no "closed here, open on GitHub" half state exists. The close is idempotent
# (finding_issue_close): an issue a human already closed gets no second comment.
#
# not_planned is what keeps it closed: finding_issues_index reads it as
# dismissed, and an audit never reopens a dismissed finding.
dismiss_gate() {
  local cr_out="$RUN_DIR/01-cycle-review.out"
  if ! finding_marker_present "$ISSUE_BODY"; then
    _dismiss_reject not_a_finding dismiss_rejected
    return 0
  fi
  local body
  body=$(_situation_body "finding_dismissed" \
    "Ajo totesi löydöksen vääräksi hälytykseksi ja sulki issuen tilaan *not planned*. Koodia ei muutettu, eikä auditointi avaa issueta uudelleen. Perustelu on alla olevassa cycle review -tulosteessa. Jos luokittelu on väärä, avaa issue uudelleen." \
    "$cr_out" 0 prose)
  # pipefail: the pipeline fails when the close does (_log_label_err only
  # forwards its diagnostics into the run log).
  if ! ( cd "$REPO_ROOT" && finding_issue_close "$OWNER_REPO" "$ISSUE_NUM" "$body" not_planned ) \
       2>&1 | _log_label_err; then
    _dismiss_reject close_failed dismiss_close_failed
    return 0
  fi
  log "dismiss gate: #$ISSUE_NUM closed as not planned (finding false positive)"
  state_event "$RUN_DIR" "situation_posted" "kind=finding_dismissed" "awaitable=0" || true

  # Release the claim. The issue is closed, so a leftover reservation label
  # stops nothing now — but a human who reopens the issue would find it never
  # picked up, so say so in the log rather than fail a run that is done.
  unclaim_issue "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$SELF_PREASSIGNED"
  [ "$IS_CONTINUE" = "1" ] && _remove_waiting_label
  local labels
  if ! labels=$(issue_label_names "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$REMOTE_NAME") \
     || printf '%s\n' "$labels" | grep -qx "$AUTO_CLAIMED_LABEL"; then
    log "dismiss gate: could not verify $AUTO_CLAIMED_LABEL gone from #$ISSUE_NUM — remove it by hand if the issue is reopened"
    state_event "$RUN_DIR" "dismiss_unclaim_unverified" || true
  fi

  # Finalize as cancelled (a status the view already classifies as cleanup),
  # then tear the local artefacts down as the serialize gate does: there is no
  # PR, so nothing else would. cleanup-run.sh archives the run-dir.
  state_finalize "$RUN_DIR" "cancelled" "finding_dismissed"
  state_event "$RUN_DIR" "finding_dismissed"
  local cl_rc=0
  "$SCRIPT_DIR/cleanup-run.sh" --repo "$REPO_ROOT" "$RUN_ID" --yes >&2 || cl_rc=$?
  [ "$cl_rc" = 0 ] || log "dismiss gate: cleanup-run.sh exited $cl_rc — local artefacts may remain"
  exit 16
}

# ===========================================================================
# Review gate (S7) — between phase A and phase B
# ===========================================================================
review_gate() {
  enter_state "S7_ReviewGate"
  log "S7_ReviewGate decision=$CR_DECISION mode=$RUN_ISSUES_REVIEW_GATE"
  case "$RUN_ISSUES_REVIEW_GATE" in
    auto)
      # SERIALIZE (issue #338): exits 14/15, or falls through as PROCEED.
      [ "$CR_DECISION" = "SERIALIZE" ] && serialize_gate
      # DISMISS (issue #481): exits 16, or falls through as BLOCKER.
      [ "$CR_DECISION" = "DISMISS" ] && dismiss_gate
      if [ "$CR_DECISION" = "PROCEED" ]; then
        state_event "$RUN_DIR" "review_gate_auto_proceed"
        # A continue that now PROCEEDs clears the waiting label so the issue is
        # no longer parked; phase_b takes it from here.
        [ "$IS_CONTINUE" = "1" ] && _remove_waiting_label
        return 0
      fi
      log "auto review-gate did not PROCEED (decision=$CR_DECISION)"
      local cr_out="$RUN_DIR/01-cycle-review.out"
      if [ "$CR_DECISION" = "NEEDS_CLARIFICATION" ]; then
        # Answer-and-continue (α2): finalize awaiting_clarification, attach the
        # waiting label, and post an answerable marker. On a re-review that is
        # STILL unclear (IS_CONTINUE=1) the round was already incremented in
        # continue_load_state, so this posts a NEW marker (newer ts, higher
        # round) — the issue author answers again, the poller continues again,
        # up to the cap.
        _finalize_awaiting_clarification
        exit 11
      fi
      # BLOCKER (or empty/unknown): a technical obstacle, not a spec gap. There
      # is no loop here — hand to a human in both first-pass and continue mode.
      local reason="cycle_review_${CR_DECISION:-empty}"
      state_finalize "$RUN_DIR" "blocked" "$reason"
      if [ "$IS_CONTINUE" = "1" ]; then
        _remove_waiting_label
        _hand_to_human \
          "Cycle review esti ajon tarkennuksen jälkeen (\`$reason\`). Tarkista issue ja korjaa este — ajo yritetään uudelleen kun kommentoit issueen." \
          "$cr_out" blocked
        exit 4
      fi
      _post_situation_to_issue "cycle_review_blocker" \
        "Cycle review esti ajon (\`$reason\`). Tarkista issue ja korjaa este — ajo yritetään uudelleen kun kommentoit issueen." \
        "$cr_out" blocked prose
      _add_needs_human_label
      exit 4
      ;;
    interactive)
      # Pause for human. Keep lock, keep claim, keep worktree.
      # The caller (slash command or poller) reads the run-dir, presents
      # the cycle-review summary to the user, and re-invokes with --resume.
      state_event "$RUN_DIR" "awaiting_review" "decision=${CR_DECISION:-UNKNOWN}" "run_dir=$RUN_DIR"
      log "awaiting human review — re-run with: orchestrate.sh --resume $RUN_DIR --decision PROCEED|CANCEL"
      exit 10
      ;;
    *)
      log "unknown RUN_ISSUES_REVIEW_GATE='$RUN_ISSUES_REVIEW_GATE' — treating as auto"
      if [ "$CR_DECISION" = "PROCEED" ]; then return 0; fi
      state_finalize "$RUN_DIR" "blocked" "cycle_review_unknown_gate"
      exit 4
      ;;
  esac
}

# ===========================================================================
# Resume: restore state from a prior run-dir
# ===========================================================================
resume_load_state() {
  RUN_DIR="$RESUME_RUN_DIR"
  RUN_ID="$(basename "$RUN_DIR")"
  local rj="$RUN_DIR/run.json"
  [ -f "$rj" ] || { echo "orchestrate: no run.json in $RUN_DIR" >&2; exit 1; }

  REPO_ROOT=$(jq -r '.repo // ""' "$rj")
  ISSUE_NUM=$(jq -r '.issue_number // empty | tostring' "$rj")
  BRANCH=$(jq -r '.branch // ""' "$rj")
  WORKTREE_PATH=$(jq -r '.worktree_path // ""' "$rj")
  CR_DECISION=$(jq -r '.cycle_review_decision // ""' "$rj")
  DB_CLONE_VALUE=$(jq -r '.db_clone // ""' "$rj")
  BASE_BRANCH=$(jq -r '.base_branch // ""' "$rj")
  SELF_PREASSIGNED=$(jq -r '.self_preassigned // ""' "$rj")
  # Multi-remote: empty -> "origin" (legacy run.json predating the field).
  REMOTE_NAME=$(jq -r '.remote // "origin"' "$rj")
  OWNER_REPO=$(jq -r '.owner_repo // ""' "$rj")
  # Repo namespacing (issue #67): read the slug back verbatim and do NOT
  # re-derive it. Absent field = a run created before #67, whose lock, branch
  # and tmux session all carry the legacy repo-agnostic names; keeping the slug
  # empty means we address exactly those names instead of orphaning them.
  REPO_SLUG=$(jq -r '.repo_slug // ""' "$rj")

  if [ -z "$REPO_ROOT" ] || [ -z "$ISSUE_NUM" ] || [ -z "$WORKTREE_PATH" ]; then
    echo "orchestrate: incomplete run.json (missing repo/issue_number/worktree_path)" >&2
    exit 1
  fi

  # Re-derive OWNER_REPO if missing from a legacy run.json (best-effort: an
  # unparseable URL leaves it empty, which is the correct legacy fallback).
  if [ -z "$OWNER_REPO" ] && [ "$REMOTE_NAME" != "origin" ]; then
    resolve_owner_repo
  fi

  local issue_json="$RUN_DIR/issue.json"
  if [ ! -f "$issue_json" ]; then
    log "issue.json missing in $RUN_DIR — re-fetching from GitHub"
    fetch_issue_json "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$REMOTE_NAME" > "$issue_json"
  fi
  # Also re-filters a legacy run's unfiltered snapshot; idempotent otherwise.
  trust_filter_issue_json "$issue_json"
  ISSUE_TITLE=$(jq -r '.title // ""' "$issue_json")
  ISSUE_BODY=$(jq -r '.body // ""' "$issue_json")
  ISSUE_COMMENTS=$(issue_comments_block "$issue_json")

  # The original run held the lock and the GitHub assignee; the trap kept
  # them alive on exit 10. Mark our globals so cleanup behaves correctly.
  LOCK_HELD=1
  CLAIMED=1

  state_event "$RUN_DIR" "resumed" "decision=$RESUME_DECISION"
}

# ===========================================================================
# Restart: resume a timed-out run with a higher budget (no re-pick/re-claim)
# ===========================================================================
# restart_load_state — validates a timed_out run, takes the lock, increments the
# retry counter, validates the worktree, ramps the timeout, and prepares globals
# so phase_b can run again. Exhausted budget or a corrupt worktree finalize and
# exit cleanly (the issue is handed to a human via the needs-human label).
restart_load_state() {
  RUN_DIR="$RESTART_RUN_DIR"
  RUN_ID="$(basename "$RUN_DIR")"
  local rj="$RUN_DIR/run.json"
  [ -f "$rj" ] || { echo "orchestrate: no run.json in $RUN_DIR" >&2; exit 1; }

  REPO_ROOT=$(jq -r '.repo // ""' "$rj")
  ISSUE_NUM=$(jq -r '.issue_number // empty | tostring' "$rj")
  BRANCH=$(jq -r '.branch // ""' "$rj")
  WORKTREE_PATH=$(jq -r '.worktree_path // ""' "$rj")
  CR_DECISION=$(jq -r '.cycle_review_decision // ""' "$rj")
  DB_CLONE_VALUE=$(jq -r '.db_clone // ""' "$rj")
  BASE_BRANCH=$(jq -r '.base_branch // ""' "$rj")
  SELF_PREASSIGNED=$(jq -r '.self_preassigned // ""' "$rj")
  REMOTE_NAME=$(jq -r '.remote // "origin"' "$rj")
  OWNER_REPO=$(jq -r '.owner_repo // ""' "$rj")
  # Repo namespacing (issue #67): read the slug back verbatim and do NOT
  # re-derive it. Absent field = a run created before #67, whose lock, branch
  # and tmux session all carry the legacy repo-agnostic names; keeping the slug
  # empty means we address exactly those names instead of orphaning them.
  REPO_SLUG=$(jq -r '.repo_slug // ""' "$rj")
  local prior_status retry_count
  prior_status=$(jq -r '.status // ""' "$rj")
  retry_count=$(jq -r '.retry_count // 0' "$rj")

  if [ -z "$REPO_ROOT" ] || [ -z "$ISSUE_NUM" ] || [ -z "$WORKTREE_PATH" ]; then
    echo "orchestrate: incomplete run.json (missing repo/issue_number/worktree_path)" >&2
    exit 1
  fi

  # Backfill OWNER_REPO from REMOTE_NAME when a legacy run.json predates it.
  if [ -z "$OWNER_REPO" ] && [ "$REMOTE_NAME" != "origin" ]; then
    resolve_owner_repo
  fi

  # Only timed_out and usage_limited runs are restartable. Anything else is a
  # usage error.
  case "$prior_status" in
    timed_out|usage_limited) ;;
    *)
      echo "orchestrate: --restart only applies to timed_out or usage_limited runs (status='$prior_status')" >&2
      exit 1
      ;;
  esac

  # Take the per-issue lock for the duration of the restart.
  if ! lock_issue "$ISSUE_NUM" "$REMOTE_NAME" "$REPO_SLUG"; then
    log "restart: lock held by another runner for issue #$ISSUE_NUM — skipping"
    exit 3
  fi
  LOCK_HELD=1
  CLAIMED=1

  # Budget check. Exhausted -> hand to a human, exit 0 (terminal, not an error).
  # A usage_limited run is exempt: the limit interrupted it, the task did not
  # overrun, so it neither checks nor spends the timeout budget (issue #294).
  if [ "$prior_status" = "timed_out" ] && [ "$retry_count" -ge "$RUN_ISSUES_MAX_RETRIES" ]; then
    log "restart: retry budget exhausted (retry_count=$retry_count >= max=$RUN_ISSUES_MAX_RETRIES) — handing to human"
    state_finalize "$RUN_DIR" "timed_out" "timeout_budget_exhausted"
    _hand_to_human "auto-restart-budgetti loppui ($retry_count/$RUN_ISSUES_MAX_RETRIES). Implementer-vaihe aikakatkesi toistuvasti." "$RUN_DIR/02-implementer.out"
    exit 0
  fi

  # Worktree validation. Clear a stale index.lock first (best effort), then a
  # plain `git status` proves the worktree is usable. Corruption -> human.
  rm -f "$WORKTREE_PATH/.git/index.lock" 2>/dev/null || true
  if [ -z "$WORKTREE_PATH" ] || [ ! -d "$WORKTREE_PATH" ] \
     || ! git -C "$WORKTREE_PATH" status >/dev/null 2>&1; then
    log "restart: worktree unusable at '$WORKTREE_PATH' — handing to human"
    state_finalize "$RUN_DIR" "blocked" "restart_worktree_corrupt"
    _hand_to_human "Restart epäonnistui: worktree \`$WORKTREE_PATH\` on rikki tai puuttuu. Kommentoi issueen, niin ajo siivotaan ja yritetään uudelleen automaattisesti." "" blocked
    exit 0
  fi

  # Increment the retry counter BEFORE the claude call so the spend is durable
  # under the lock even if this attempt times out again (idempotency).
  #
  # A usage_limited run keeps its count: it resumes the attempt the limit
  # interrupted — if that was itself a timeout restart, it is the same retry,
  # with the same ramped timeout below — and it resumes in the phase the limit
  # hit, which for S6/S9 is not the implementer at all.
  local new_retry
  if [ "$prior_status" = "usage_limited" ]; then
    new_retry="$retry_count"
    USAGE_LIMIT_RESUME_PHASE=$(jq -r '.usage_limit_phase // "S8_Implementer"' "$rj")
    local reset_at now_epoch
    reset_at=$(jq -r '.usage_limit_reset_at // ""' "$rj")
    now_epoch=$(date +%s)
    # Not a gate: the poller only restarts after the reset, and a hand-run
    # --restart is the operator's explicit call. Logged so the trace shows it.
    if [ -n "$reset_at" ] && [ "$reset_at" -gt "$now_epoch" ] 2>/dev/null; then
      log "restart: WARNING usage limit recorded until $reset_at is still in the future — restarting anyway (explicit --restart)"
    fi
    case "$USAGE_LIMIT_RESUME_PHASE" in
      S9_Evolution) PHASE_B_FROM="S9_Evolution" ;;
      S6_CycleReview)
        if [ "$(jq -r '.usage_limit_continue // ""' "$rj")" = "1" ]; then
          IS_CONTINUE=1
          CLARIFICATION_CONTEXT=$(cat "$RUN_DIR/usage-limit-clarification-context.txt" 2>/dev/null || true)
        fi
        ;;
    esac
    state_event "$RUN_DIR" "usage_limit_resume" "phase=$USAGE_LIMIT_RESUME_PHASE" "retry_count=$new_retry"
  else
    new_retry=$(state_increment_retry "$RUN_DIR")
    state_event "$RUN_DIR" "restart_attempt" "retry_count=$new_retry"
  fi

  # Re-open the run as in-progress; phase_b will re-finalize on its own.
  state_set "$RUN_DIR" "status" "initialized"
  state_set "$RUN_DIR" "finished_at" ""

  # Restore issue payload (needed by phase_b's prompt rendering).
  local issue_json="$RUN_DIR/issue.json"
  if [ ! -f "$issue_json" ]; then
    log "issue.json missing in $RUN_DIR — re-fetching from GitHub"
    fetch_issue_json "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$REMOTE_NAME" > "$issue_json"
  fi
  # Also re-filters a legacy run's unfiltered snapshot; idempotent otherwise.
  trust_filter_issue_json "$issue_json"
  ISSUE_TITLE=$(jq -r '.title // ""' "$issue_json")
  ISSUE_BODY=$(jq -r '.body // ""' "$issue_json")
  ISSUE_COMMENTS=$(issue_comments_block "$issue_json")

  # Refresh the chosen remote so RESTART_CONTEXT (git log <remote>/<base>..HEAD)
  # compares the branch against the real remote tip. Soft: a failed fetch only
  # risks a slightly stale comparison base — not worth blocking an in-flight run.
  local rfrc=0
  refresh_origin "$REPO_ROOT" "$REMOTE_NAME" 2>>"$RUN_DIR/origin-fetch.log" || rfrc=$?
  case "$rfrc" in
    0) state_event "$RUN_DIR" "origin_fetched" "phase=restart" "remote=$REMOTE_NAME" ;;
    2) state_event "$RUN_DIR" "origin_fetch_skipped" "phase=restart" "reason=no_origin" "remote=$REMOTE_NAME" ;;
    1) log "restart: 'git fetch $REMOTE_NAME' failed — RESTART_CONTEXT may use a stale $REMOTE_NAME/main (non-fatal)"
       state_event "$RUN_DIR" "origin_fetch_failed_soft" "phase=restart" "remote=$REMOTE_NAME" ;;
  esac

  # Restart context: the commits already on the feature branch so the
  # implementer continues from verification instead of starting over.
  # Diff against the SAME base the branch was cut from, so the restart context
  # lists only this run's own commits (not commits that diverged on the base).
  RESTART_CONTEXT=$(git -C "$WORKTREE_PATH" log --oneline "${REMOTE_NAME}/${BASE_BRANCH:-main}..HEAD" 2>/dev/null || true)
  [ -n "$RESTART_CONTEXT" ] || RESTART_CONTEXT="(ei committeja vielä haaralla — edellinen ajo katkesi ennen ensimmäistä committia)"

  # Ramped, capped timeout: base * (1 + retry_count). load_repo_timeout sets the
  # base (env override > repo config > claude-call default).
  load_repo_timeout "$REPO_ROOT"
  load_repo_principles_file "$REPO_ROOT"
  # claude_call_timeout, not a second `:-` default: this line used to say 1800
  # while claude-call.sh said 3600, so an unconfigured run ramped from a base it
  # never actually used.
  local base
  base=$(claude_call_timeout)
  local ramped=$(( base * (1 + new_retry) ))
  if [ "$ramped" -gt "$RUN_ISSUES_CLAUDE_TIMEOUT_MAX" ]; then
    ramped="$RUN_ISSUES_CLAUDE_TIMEOUT_MAX"
  fi
  RUN_ISSUES_CLAUDE_TIMEOUT="$ramped"
  export RUN_ISSUES_CLAUDE_TIMEOUT
  log "restart: retry=$new_retry timeout=${RUN_ISSUES_CLAUDE_TIMEOUT}s (base=$base, cap=$RUN_ISSUES_CLAUDE_TIMEOUT_MAX)"

  state_event "$RUN_DIR" "restarted" "retry_count=$new_retry" "timeout=$RUN_ISSUES_CLAUDE_TIMEOUT"
}

# ===========================================================================
# Continue: resume an awaiting_clarification run after the issue author replied
# ===========================================================================
# continue_load_state — validates an awaiting_clarification run, takes the lock,
# checks the loop cap, validates the worktree, fetches the reply, increments
# clarification_round, builds CLARIFICATION_CONTEXT, and re-opens the run so the
# main flow can re-run S6 cycle-review. Cap exhaustion or a corrupt worktree
# hand to a human (exit 0). A missing reply (race: poller saw it, it's gone now)
# re-parks the run as awaiting_clarification and exits 0 — not an error.
continue_load_state() {
  RUN_DIR="$CONTINUE_RUN_DIR"
  RUN_ID="$(basename "$RUN_DIR")"
  local rj="$RUN_DIR/run.json"
  [ -f "$rj" ] || { echo "orchestrate: no run.json in $RUN_DIR" >&2; exit 1; }

  REPO_ROOT=$(jq -r '.repo // ""' "$rj")
  ISSUE_NUM=$(jq -r '.issue_number // empty | tostring' "$rj")
  BRANCH=$(jq -r '.branch // ""' "$rj")
  WORKTREE_PATH=$(jq -r '.worktree_path // ""' "$rj")
  DB_CLONE_VALUE=$(jq -r '.db_clone // ""' "$rj")
  BASE_BRANCH=$(jq -r '.base_branch // ""' "$rj")
  SELF_PREASSIGNED=$(jq -r '.self_preassigned // ""' "$rj")
  REMOTE_NAME=$(jq -r '.remote // "origin"' "$rj")
  OWNER_REPO=$(jq -r '.owner_repo // ""' "$rj")
  # Repo namespacing (issue #67): read the slug back verbatim and do NOT
  # re-derive it. Absent field = a run created before #67, whose lock, branch
  # and tmux session all carry the legacy repo-agnostic names; keeping the slug
  # empty means we address exactly those names instead of orphaning them.
  REPO_SLUG=$(jq -r '.repo_slug // ""' "$rj")
  local prior_status round
  prior_status=$(jq -r '.status // ""' "$rj")
  round=$(jq -r '.clarification_round // 0' "$rj")

  if [ -z "$REPO_ROOT" ] || [ -z "$ISSUE_NUM" ] || [ -z "$WORKTREE_PATH" ]; then
    echo "orchestrate: incomplete run.json (missing repo/issue_number/worktree_path)" >&2
    exit 1
  fi

  # Backfill OWNER_REPO from REMOTE_NAME when a legacy run.json predates it.
  if [ -z "$OWNER_REPO" ] && [ "$REMOTE_NAME" != "origin" ]; then
    resolve_owner_repo
  fi

  # Only awaiting_clarification runs are continuable. Anything else is a usage error.
  if [ "$prior_status" != "awaiting_clarification" ]; then
    echo "orchestrate: --continue only applies to awaiting_clarification runs (status='$prior_status')" >&2
    exit 1
  fi

  # Take the per-issue lock for the duration of the continue.
  if ! lock_issue "$ISSUE_NUM" "$REMOTE_NAME" "$REPO_SLUG"; then
    log "continue: lock held by another runner for issue #$ISSUE_NUM — skipping"
    exit 3
  fi
  LOCK_HELD=1
  CLAIMED=1
  IS_CONTINUE=1

  # Loop cap. Exhausted -> hand to a human, exit 0 (terminal, not an error).
  if [ "$round" -ge "$RUN_ISSUES_MAX_CLARIFICATIONS" ]; then
    log "continue: clarification budget exhausted (round=$round >= max=$RUN_ISSUES_MAX_CLARIFICATIONS) — handing to human"
    state_finalize "$RUN_DIR" "blocked" "clarification_loop_exhausted"
    _remove_waiting_label
    _hand_to_human "clarification-silmukka ei suppene $round kierroksen jälkeen. Cycle review tarvitsee yhä tarkennusta — tarkenna issue ja kommentoi, niin ajo yritetään uudelleen." \
      "$RUN_DIR/01-cycle-review.out" blocked
    exit 0
  fi

  # Worktree validation (restart model): clear a stale index.lock, then prove
  # the worktree is usable. Corruption -> human.
  rm -f "$WORKTREE_PATH/.git/index.lock" 2>/dev/null || true
  if [ -z "$WORKTREE_PATH" ] || [ ! -d "$WORKTREE_PATH" ] \
     || ! git -C "$WORKTREE_PATH" status >/dev/null 2>&1; then
    log "continue: worktree unusable at '$WORKTREE_PATH' — handing to human"
    state_finalize "$RUN_DIR" "blocked" "continue_worktree_corrupt"
    _remove_waiting_label
    _hand_to_human "Continue epäonnistui: worktree \`$WORKTREE_PATH\` on rikki tai puuttuu. Kommentoi issueen, niin ajo siivotaan ja yritetään uudelleen automaattisesti." "" blocked
    exit 0
  fi

  # Fetch the freshest issue payload and locate the human reply via the marker.
  local issue_json="$RUN_DIR/issue.json"
  fetch_issue_json "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$REMOTE_NAME" > "$issue_json"
  # Marker and reply are read from the trusted comments only: an untrusted reply
  # neither continues the run nor spends a clarification round, and an untrusted
  # (forged) marker cannot move the boundary.
  trust_filter_issue_json "$issue_json"

  local marker_line marker_ts answer
  marker_line=$(parse_marker "$issue_json")
  marker_ts=$(printf '%s' "$marker_line" | sed -n 's/.*ts=\([^ ]*\).*/\1/p')
  if [ -z "$marker_ts" ]; then
    log "continue: no awaiting-answer marker found on issue #$ISSUE_NUM — re-parking"
    state_finalize "$RUN_DIR" "awaiting_clarification" "no_marker_on_continue"
    exit 0
  fi
  answer=$(detect_answer "$issue_json" "$marker_ts")
  if [ -z "$answer" ]; then
    # Race: scan_answered saw a reply, but it's gone now (deleted/edited). Park
    # the run again so the next poll re-checks. Not an error.
    log "continue: no reply detected after marker — re-parking as awaiting_clarification"
    state_finalize "$RUN_DIR" "awaiting_clarification" "no_reply_on_continue"
    exit 0
  fi

  # Increment the clarification round BEFORE the claude call so the loop-cap
  # spend is durable under the lock even if this attempt dies (idempotency).
  local new_round
  new_round=$(state_increment_clarification "$RUN_DIR")
  state_event "$RUN_DIR" "continue_attempt" "clarification_round=$new_round"

  # Re-open the run as in-progress; the gate will re-finalize on its own.
  state_set "$RUN_DIR" "status" "initialized"
  state_set "$RUN_DIR" "finished_at" ""

  # Restore issue text fields for the cycle-review prompt.
  ISSUE_TITLE=$(jq -r '.title // ""' "$issue_json")
  ISSUE_BODY=$(jq -r '.body // ""' "$issue_json")
  ISSUE_COMMENTS=$(issue_comments_block "$issue_json")

  # Refresh the chosen remote so the re-run cycle-review reasons against the
  # real remote tip. Soft: a failed fetch only means cycle-review sees a
  # possibly stale <remote>/main — not worth blocking a parked clarification run.
  local rfrc=0
  refresh_origin "$REPO_ROOT" "$REMOTE_NAME" 2>>"$RUN_DIR/origin-fetch.log" || rfrc=$?
  case "$rfrc" in
    0) state_event "$RUN_DIR" "origin_fetched" "phase=continue" "remote=$REMOTE_NAME" ;;
    2) state_event "$RUN_DIR" "origin_fetch_skipped" "phase=continue" "reason=no_origin" "remote=$REMOTE_NAME" ;;
    1) log "continue: 'git fetch $REMOTE_NAME' failed — cycle-review sees possibly stale $REMOTE_NAME/main (non-fatal)"
       state_event "$RUN_DIR" "origin_fetch_failed_soft" "phase=continue" "remote=$REMOTE_NAME" ;;
  esac

  # Build the clarification context fed into the re-run cycle-review prompt.
  # render_prompt substitutes in a single pass, so any {{...}} inside the
  # reply passes through verbatim (no placeholder injection).
  CLARIFICATION_CONTEXT="Aiempi tarkennuspyyntö (kierros $((new_round - 1))): cycle review palautti NEEDS_CLARIFICATION."$'\n\n'
  CLARIFICATION_CONTEXT+="Issuen kirjoittajan vastaus:"$'\n'"$answer"

  load_repo_timeout "$REPO_ROOT"
  load_repo_principles_file "$REPO_ROOT"
  log "continue: round=$new_round — re-running cycle review with the reply as context"
}

# Byte budget for an artifact embedded in a situation comment. GitHub caps a
# comment body at ~65536 bytes; we leave headroom for the headline, meta lines,
# code fences, marker, and human instructions.
RUN_ISSUES_SITUATION_ARTIFACT_MAX="${RUN_ISSUES_SITUATION_ARTIFACT_MAX:-60000}"

# _post_situation_to_issue <kind> <headline> [<artifact-file>] [<awaitable>]
# Builds a full Finnish situation report and posts it as an issue comment.
# Best-effort: always returns 0 — the run's terminal status already lives in
# run.json, so a GitHub hiccup must never break finalization. Does NOT mutate
# run.json status; the caller finalizes first.
#
#   <kind>          slug for logging/event (e.g. cycle_review_clarification)
#   <headline>      1–3 Finnish sentences: WHAT happened + WHAT the human should do
#   <artifact-file> optional absolute path to attach
#   <awaitable>     answerability flavour; default "0" (not answerable). Any
#                   answerable flavour embeds a marker (build_marker) so a human
#                   reply can be tied back to this run by its timestamp:
#                     "clarification" (alias "1") — clarification loop: the reply
#                       resumes THIS run via --continue (poller scan_answered).
#                     "blocked"       — terminal blocked run (issue #57): the
#                       reply tears the run down and lets normal pickup retry it
#                       fresh (poller scan_blocked_answered). Different reply
#                       instruction because there is no --continue, a whole new
#                       run starts.
#   <artifact-mode> "prose" renders the artifact as Markdown (wraps on GitHub —
#                   right for cycle-review/implementer output); "log" (default)
#                   wraps it in a code fence to keep monospace log formatting.
_post_situation_to_issue() {
  local kind="$1"
  local body
  body=$(_situation_body "$@")
  comment_issue "$REPO_ROOT" "$ISSUE_NUM" "$body" "$OWNER_REPO" "$REMOTE_NAME" || true
  state_event "$RUN_DIR" "situation_posted" "kind=${kind}" "awaitable=${4:-0}" || true
  return 0
}

# _situation_body <kind> <headline> [<artifact-file>] [<awaitable>]
#                 [<artifact-mode>]
# The situation report _post_situation_to_issue posts, on stdout, built from
# the same arguments. Split out so a caller that posts through another write
# (the DISMISS gate's finding_issue_close, issue #481) reports in the same shape.
_situation_body() {
  local kind="$1"
  local headline="$2"
  local artifact_file="${3:-}"
  local awaitable="${4:-0}"
  local artifact_mode="${5:-log}"

  local host
  host=$(runner_host)

  local body
  body="## /run-issues — ${headline}"$'\n\n'
  body+="- Issue: #${ISSUE_NUM}"$'\n'
  body+="- Branch: \`${BRANCH}\`"$'\n'
  body+="- Status/syy: \`${kind}\`"$'\n'
  body+="- Host: \`${host}\`"$'\n'
  body+="- Run-id: \`${RUN_ID}\`"$'\n'
  # Runner-version (issue #32): the code version that produced this report. When
  # the running runner is a pinned submodule drifting behind origin/main, this
  # is the line that reveals it to whoever reads the report — not just to whoever
  # can ssh into the host. SCRIPT_DIR is the package root, not the target repo.
  body+="- Runner-version: \`$(runner_version_summary "$SCRIPT_DIR")\`"$'\n'

  case "$awaitable" in
    1|clarification|blocked)
      local marker
      marker=$(build_marker "$RUN_ID" "$ISSUE_NUM" "$(date -u +%FT%TZ)")
      # Marker first so the poller's scanner finds it deterministically at the top.
      body="${marker}"$'\n'"${body}"
      if [ "$awaitable" = "blocked" ]; then
        # Terminal block: a reply does NOT resume this run — it triggers a fresh
        # pickup after the poller tears this run down. Say so, so the human's
        # mental model matches ("comment when the blocker is gone → bot retries").
        body+=$'\n'"**Kun este on poistettu, kommentoi tähän issueen — ajo yritetään uudelleen automaattisesti (≤5 min).**"$'\n'
      else
        body+=$'\n'"**Vastaa tähän issueen kommentilla — Studio jatkaa automaattisesti (≤5 min).**"$'\n'
      fi
      ;;
  esac

  if [ -n "$artifact_file" ] && [ -f "$artifact_file" ]; then
    local raw raw_bytes rendered
    raw=$(cat "$artifact_file")
    raw_bytes=$(printf '%s' "$raw" | wc -c | tr -d ' ')
    rendered=$(printf '%s' "$raw" | truncate_for_github "$RUN_ISSUES_SITUATION_ARTIFACT_MAX")
    if [ "$artifact_mode" = "prose" ]; then
      # Prose (Markdown) artifacts like cycle-review output render as text so
      # long lines wrap on GitHub — a code fence would force horizontal scroll.
      # A blank line after <summary> is required for GitHub to render Markdown
      # inside <details>.
      body+=$'\n'"<details open>"$'\n'"<summary>$(basename "$artifact_file")</summary>"$'\n\n'
      body+="${rendered}"$'\n\n'
      body+="</details>"$'\n'
    else
      # Log/plain artifacts keep monospace formatting in a code fence.
      body+=$'\n'"### $(basename "$artifact_file")"$'\n'
      body+='```'$'\n'
      body+="${rendered}"$'\n'
      body+='```'$'\n'
    fi
    if [ "$raw_bytes" -gt "$RUN_ISSUES_SITUATION_ARTIFACT_MAX" ]; then
      body+=$'\n'"Täysi loki Studiolla: \`${RUN_DIR}\` (host \`${host}\`)."$'\n'
    fi
  fi

  printf '%s\n' "$body"
}

# _gh_for_labels — choose the gh-invocation flavour for label management.
# Mirrors _issue_gh's per-org App scope-out: when REMOTE_NAME is origin we go
# through gha_with_token so labels are attributed to <app>[bot]; otherwise we
# fall back to plain gh (the App's installation token is per-org and would be
# the wrong credential for a non-origin remote). Keeps the label helpers tight.
_gh_for_labels() {
  case "$REMOTE_NAME" in
    ""|origin) gha_with_token gh "$@" ;;
    *)         gh "$@" ;;
  esac
}

# lib/labels.sh routes every label write through this same App-aware wrapper.
# Label mutations go via the REST API rather than `gh issue/pr edit`, which
# demands the read:project OAuth scope and failed silently for weeks — see the
# header of lib/labels.sh.
LABELS_GH_FN=_gh_for_labels

# _log_label_err — pipe target for label helpers: forward their diagnostics
# into the run log instead of /dev/null. Label management stays best-effort
# (every call site ends in `|| true`, since set -e + pipefail would otherwise
# turn a cosmetic label failure into a dead run), but "best-effort" must not
# mean "silent" — that is exactly how the read:project breakage hid for five
# weeks across 16 runs.
_log_label_err() {
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    log "$line"
  done
}

# _add_waiting_label / _remove_waiting_label — best-effort label management for
# the awaiting_clarification state. The `waiting` label keeps pick_oldest_candidate
# and the poller from re-picking the issue while it waits for a reply (both
# exclude -label:waiting). Failures are non-fatal.
_add_waiting_label() {
  ( cd "$REPO_ROOT" && labels_ensure "$OWNER_REPO" waiting FBCA04 \
      "Odottaa ihmisen vastausta — automaattinen ajo jatkaa kommentista" ) 2>&1 | _log_label_err || true
  ( cd "$REPO_ROOT" && labels_add "$OWNER_REPO" "$ISSUE_NUM" waiting ) 2>&1 | _log_label_err || true
}
_remove_waiting_label() {
  ( cd "$REPO_ROOT" && labels_remove "$OWNER_REPO" "$ISSUE_NUM" waiting ) 2>&1 | _log_label_err || true
}

# _finalize_awaiting_clarification — shared NEEDS_CLARIFICATION terminal path.
# Finalizes the run as awaiting_clarification, records the round + timestamp,
# attaches the waiting label, and posts an answerable situation comment (marker
# + reply prompt). The poller's scan_answered restarts via --continue once the
# issue author replies. Used by both the first NEEDS_CLARIFICATION (review_gate,
# IS_CONTINUE=0) and a re-review that is still unclear (IS_CONTINUE=1).
_finalize_awaiting_clarification() {
  local cr_out="$RUN_DIR/01-cycle-review.out"
  local round
  round=$(jq -r '.clarification_round // 0' "$RUN_DIR/run.json" 2>/dev/null || echo 0)
  state_finalize "$RUN_DIR" "awaiting_clarification" "cycle_review_needs_clarification"
  state_set "$RUN_DIR" "awaiting_answer_since" "$(date -u +%FT%TZ)"
  _add_waiting_label
  _post_situation_to_issue "cycle_review_clarification" \
    "Cycle review tarvitsee tarkennusta (kierros $round) ennen kuin toteutus voi jatkua. Kerro puuttuvat tiedot kommentissa." \
    "$cr_out" clarification prose
  state_event "$RUN_DIR" "awaiting_clarification" "round=$round"
}

# _add_needs_human_label — best-effort: ensure the needs-human label exists in
# the repo and is attached to the issue. Failures are non-fatal (the run is
# already finalized in run.json regardless). Shared by _hand_to_human and the
# env-bootstrap gate, which posts its own log-mode situation comment but still
# needs the same hand-off signal.
_add_needs_human_label() {
  ( cd "$REPO_ROOT" && labels_ensure "$OWNER_REPO" needs-human B60205 \
      "Vaatii ihmisen — automaattinen ajo ei onnistunut" ) 2>&1 | _log_label_err || true
  ( cd "$REPO_ROOT" && labels_add "$OWNER_REPO" "$ISSUE_NUM" needs-human ) 2>&1 | _log_label_err || true
}

# _hand_to_human <message> [<artifact-file>] [<awaitable>] — best-effort: post a
# full situation report and ensure the needs-human label is attached. All
# failures are non-fatal (the run is already finalized in run.json regardless).
# The artifact (when present) is implementer output, so render it as prose.
#
# <awaitable> defaults to "0" (not answerable) so the timed_out hand-offs
# (finalize_timeout, restart budget) keep their non-answerable comment — that
# path resumes via --restart, not a human reply. A terminal BLOCKED hand-off
# passes "blocked" so the comment carries a marker and a human reply re-triggers
# a fresh run (issue #57, poller scan_blocked_answered).
_hand_to_human() {
  local msg="$1"
  local artifact_file="${2:-}"
  local awaitable="${3:-0}"
  _post_situation_to_issue "needs_human" "$msg" "$artifact_file" "$awaitable" prose
  _add_needs_human_label
}

# ===========================================================================
# Run path (issue #313): light-run / standard / heavy-run
# ===========================================================================
# current_run_path — echo this run's path ("heavy", "light" or "standard").
# run.json is authoritative once recorded; the first call records it from the
# cached issue.json (issue_run_path, the one shared label reader). A run that
# predates the field gets it recorded on its first continue/restart.
current_run_path() {
  if [ -z "${RUN_PATH:-}" ]; then
    RUN_PATH=$(jq -r '.run_path // empty' "$RUN_DIR/run.json" 2>/dev/null || true)
    if [ -z "$RUN_PATH" ]; then
      RUN_PATH=$(issue_run_path "$RUN_DIR/issue.json")
      state_set "$RUN_DIR" "run_path" "$RUN_PATH"
    fi
  fi
  printf '%s' "$RUN_PATH"
}

# heavy_run_kind — echo "BUG" or "NOT_BUG" from the cycle review's
# HEAVY_RUN_KIND line. No label marks a bug, so the cycle review classifies.
# Fail-closed: a missing or unreadable line is BUG — the hypothesis gate is the
# stricter path, and only an explicit NOT_BUG opts out of it.
heavy_run_kind() {
  local kind
  kind=$(grep -E '^HEAVY_RUN_KIND:' "$RUN_DIR/01-cycle-review.out" 2>/dev/null | tail -1 | awk '{print $2}' || true)
  [ "$kind" = "NOT_BUG" ] && echo NOT_BUG || echo BUG
}

# diagnosis_gate_applies — exit 0 when this run must confirm a hypothesis
# before fixing: a heavy-run whose cycle review did not classify it NOT_BUG.
diagnosis_gate_applies() {
  [ "$(current_run_path)" = "heavy" ] && [ "$(heavy_run_kind)" = "BUG" ]
}

# run_path_section <step> — echo the run-path-specific prompt section for
# <step> (01-cycle-review / 02-implementer / 03-evolution), or nothing. The
# section is its own template, rendered first, because render_prompt never
# re-scans a substituted value for placeholders. Only heavy runs have sections.
# The evolution one (the review guide, issue #413) applies to every heavy run,
# its diagnosis part and the implementer section only behind the diagnosis gate.
DIAGNOSIS_FILE_NAME="diagnosis.md"
run_path_section() {
  local step="$1"
  [ "$(current_run_path)" = "heavy" ] || return 0
  case "$step" in
    01-cycle-review) _render_run_path_part "$step" ;;
    03-evolution)
      _render_run_path_part "$step"
      if diagnosis_gate_applies; then
        echo
        _render_run_path_part "$step-diagnosis"
      fi
      ;;
    *) diagnosis_gate_applies && _render_run_path_part "$step" ;;
  esac
  return 0
}

# _render_run_path_part <name> — render prompts/heavy-run/<name>.md into its own
# .section file and echo it; nothing when the template is missing.
_render_run_path_part() {
  local tpl="$SCRIPT_DIR/prompts/heavy-run/$1.md"
  [ -f "$tpl" ] || return 0
  local out="$RUN_DIR/heavy-run-$1.section"
  render_prompt "$tpl" "$out" "DIAGNOSIS_FILE=$RUN_DIR/$DIAGNOSIS_FILE_NAME"
  cat "$out"
}

# pr_is_heavy_run — exit 0 when this run's PR is a heavy-run PR. The ONE
# predicate behind the PR body's heavy-run parts (review guide at the top, the
# review-gate note), so the body and the PR watcher's code review gate, which
# reads the same issue.json label, describe the same PR.
pr_is_heavy_run() {
  [ "$(current_run_path)" = "heavy" ]
}

# diagnosis_result <implementer-out> — the DIAGNOSIS_RESULT payload, or empty.
diagnosis_result() {
  grep -E '^DIAGNOSIS_RESULT:' "$1" 2>/dev/null | tail -1 | sed 's/^DIAGNOSIS_RESULT: *//' || true
}

# enforce_diagnosis_gate <implementer-out> — behind the diagnosis gate, the
# implementer must have run the diagnostic experiment, recorded its raw result
# and confirmed one hypothesis. Anything else — refuted, unexpected, no result
# line, no raw record — finalizes blocked through the same hand-off as every
# other terminal block (needs-human + answerable situation comment), so a
# guessed fix never reaches a PR. Returns 0 when the gate passes or does not
# apply; never returns otherwise.
enforce_diagnosis_gate() {
  local imp_out="$1"
  diagnosis_gate_applies || return 0
  local diag_file="$RUN_DIR/$DIAGNOSIS_FILE_NAME"
  local result
  result=$(diagnosis_result "$imp_out")
  state_event "$RUN_DIR" "diagnosis_done" "result=${result:-NONE}"
  local why=""
  case "$result" in
    CONFIRMED\ ?*)
      if [ ! -s "$diag_file" ]; then
        why="Toteutus ilmoitti hypoteesin vahvistetuksi, mutta diagnostisen kokeen raakatulosta ei kirjattu tiedostoon \`$DIAGNOSIS_FILE_NAME\`."
      fi
      ;;
    REFUTED*)
      why="Diagnostinen koe kumosi kaikki cycle reviewn hypoteesit. Korjausta ei arvattu." ;;
    UNEXPECTED*)
      why="Diagnostisen kokeen tulos oli odottamaton eikä vahvistanut yhtäkään hypoteesia. Korjausta ei arvattu." ;;
    *)
      why="Toteutus ei raportoinut diagnostisen kokeen tulosta (\`DIAGNOSIS_RESULT\`-rivi puuttuu tai on tunnistamaton). Korjausta ei hyväksytä ilman vahvistettua syytä." ;;
  esac
  if [ -z "$why" ]; then
    state_set "$RUN_DIR" "confirmed_hypothesis" "${result#CONFIRMED }"
    log "diagnosis gate: confirmed ${result#CONFIRMED }"
    return 0
  fi
  log "diagnosis gate: ${result:-no result} — finalizing blocked"
  state_finalize "$RUN_DIR" "blocked" "diagnosis_unconfirmed"
  local artifact="$imp_out"
  [ -s "$diag_file" ] && artifact="$diag_file"
  _post_situation_to_issue "diagnosis_unconfirmed" \
    "heavy-run: $why Tarkista alla oleva diagnostiikka, täydennä issueen hypoteesit tai havainnot ja kommentoi — ajo yritetään uudelleen." \
    "$artifact" blocked prose
  _add_needs_human_label
  exit 5
}

# propagate_pr_labels <pr-url> — best-effort: copy merge-relevant labels from
# the source issue onto the freshly created PR. GitHub does not copy issue
# labels to PRs automatically, so without this the pr-watch merge-policy
# (auto-merge label + CI + mergeable) never fires and the autoflow chain
# (issue -> PR -> auto-merge) stalls on the last step.
#
# The propagate-list is configurable via RUN_ISSUES_PR_LABELS_CSV (default
# "auto-merge"); only labels actually present on the source issue are added.
# Labels are added even on draft PRs: pr-watch skips a draft on its isDraft flag
# (SKIP_DRAFT — GitHub reports a draft as CLEAN and MERGEABLE, so the merge state
# alone would not hold it), and once it is marked ready the label is already in
# place. Reads labels from the cached issue.json (populated in
# both normal and --restart paths). All failures are non-fatal — the PR already
# exists, so a label error must not flip a completed run to blocked.
propagate_pr_labels() {
  local pr="$1"
  local issue_json="$RUN_DIR/issue.json"
  [ -f "$issue_json" ] || { log "propagate_pr_labels: issue.json missing — skipping"; return 0; }

  local issue_labels matched="" want
  issue_labels=$(jq -r '[.labels[]?.name] | join("\n")' "$issue_json")

  # Intersect the configured propagate-list with labels actually on the issue.
  while IFS= read -r want; do
    want="$(printf '%s' "$want" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [ -n "$want" ] || continue
    if printf '%s\n' "$issue_labels" | grep -qxF -- "$want"; then
      matched="${matched:+$matched,}$want"
    fi
  done <<EOF
$(printf '%s' "$PR_LABELS_CSV" | tr ',' '\n')
EOF

  if [ -z "$matched" ]; then
    log "propagate_pr_labels: no propagatable labels on issue #$ISSUE_NUM (configured: $PR_LABELS_CSV)"
    return 0
  fi

  # The PR URL names its own repo and number, which beats cwd inference: it is
  # correct even when OWNER_REPO is empty (origin runs leave it so on purpose).
  # If the URL is not parseable we fall back to OWNER_REPO / cwd inference.
  local pr_repo pr_num
  pr_repo=$(labels_owner_repo_from_url "$pr")
  pr_num=$(labels_number_from_url "$pr")
  [ -n "$pr_repo" ] || pr_repo="$OWNER_REPO"
  [ -n "$pr_num" ] || pr_num="$pr"

  # Best-effort: ensure each label exists in the target repo before adding it.
  local lbl
  while IFS= read -r lbl; do
    [ -n "$lbl" ] || continue
    ( cd "$REPO_ROOT" && labels_ensure "$pr_repo" "$lbl" ) 2>&1 | _log_label_err || true
  done <<EOF
$(printf '%s' "$matched" | tr ',' '\n')
EOF

  local add_err add_rc=0
  add_err=$( ( cd "$REPO_ROOT" && labels_add "$pr_repo" "$pr_num" "$matched" ) 2>&1 >/dev/null ) || add_rc=$?
  if [ "$add_rc" -eq 0 ]; then
    log "propagate_pr_labels: added [$matched] to PR (issue #$ISSUE_NUM)"
    state_event "$RUN_DIR" "pr_labels_propagated" "labels=$matched"
  else
    # Log the CAUSE, not just the fact. The silent-failure mode this replaces
    # cost five weeks of un-merged PRs.
    log "propagate_pr_labels: adding [$matched] to PR failed (non-fatal — PR already created): $add_err"
    state_event "$RUN_DIR" "pr_labels_propagation_failed" "labels=$matched" || true
  fi
}

resume_cancel() {
  log "Resume cancelled at review gate"
  state_finalize "$RUN_DIR" "cancelled" "cancelled_at_gate"
  comment_issue "$REPO_ROOT" "$ISSUE_NUM" \
    "/run-issues peruutettu review-gate-vaiheessa. Worktree ja branch jätettiin paikoilleen: \`$WORKTREE_PATH\` ja \`$BRANCH\`. Voit jatkaa manuaalisesti tai poistaa nuo." \
    "$OWNER_REPO" "$REMOTE_NAME" \
    || true
  unclaim_issue "$REPO_ROOT" "$ISSUE_NUM" "$OWNER_REPO" "$SELF_PREASSIGNED" || true
  exit 0
}

# commit_run_issues_gitignore — ensure the target repo's .gitignore ignores the
# /run-issues runtime artefacts (run-issues/, run-issues-archive/, worktrees/),
# committing the change on the feature branch so it lands in the PR. Run before
# the implementer so the run-dir artefacts are already ignored when the
# implementer stages files. Idempotent: on a restart/resume where the block is
# already present (and current) the helper reports no change and we skip the
# commit entirely. Best-effort — a .gitignore hiccup must not block the run.
commit_run_issues_gitignore() {
  [ -n "$WORKTREE_PATH" ] && [ -d "$WORKTREE_PATH" ] || return 0
  if ensure_run_issues_gitignore "$WORKTREE_PATH/.gitignore"; then
    (
      cd "$WORKTREE_PATH"
      git add .gitignore
      # Defensive: only commit when there is a staged delta. The helper writes
      # only on a content change, so this is normally always true.
      if ! git diff --cached --quiet; then
        sync_commit "chore: gitignore /run-issues runtime artifacts"
      fi
    ) || log "commit_run_issues_gitignore: .gitignore update failed (non-fatal)"
    state_event "$RUN_DIR" "gitignore_updated" || true
  fi
}

# ===========================================================================
# S7b: env bootstrap — fail-fast dependency install before the implementer
# ===========================================================================
# run_env_bootstrap — install the worktree's dependencies BEFORE the implementer
# so an environment obstacle (e.g. a missing GITHUB_TOKEN that breaks private
# @scope/* installs) surfaces as an immediate, diagnosable blocked run instead
# of a silent implementer timeout that burns the whole budget.
#
# Two ecosystems are handled INDEPENDENTLY, because a Bedrock-style WordPress
# repo carries both:
#   - PHP/Composer: a composer.lock at the worktree root -> `composer install`
#     (materializes vendor/ and the WP core under web/wp/).
#   - JS: a package.json (+ optional lockfile) -> pnpm/yarn/npm install, in the
#     frozen form when a lockfile exists (env_install_command, #468).
# Neither precludes the other; whichever signals are present run.
#
#   neither present    -> no-op (the dotfiles repo itself hits this); proceed.
#   install succeeds   -> proceed to the implementer normally.
#   install fails      -> finalize blocked / env_bootstrap_failed, attach the
#                         needs-human label, post the install log to the issue,
#                         and exit 5 WITHOUT spending any implementer timeout.
#
# Runs on every path that reaches phase_b (start, --resume, --restart,
# --continue), so it is the single chokepoint before S8. Idempotent: both
# composer install and the JS install are safe to re-run on a restart.
# select_node_runtime — honour the target repo's .nvmrc BEFORE installing
# dependencies (issue #287), so native addons (better-sqlite3, ...) compile and
# run against the ABI the repo declares — not whatever Node happens to sit on the
# run process's PATH. Undeclared machine state (a Homebrew `node` upgrade) used to
# break a run with NOTHING in the run record naming the Node that did the install;
# the diagnosis only surfaced from the compiler's V8 symbol errors.
#
#   no .nvmrc              -> no-op: keep the PATH Node, exactly as before this
#                            issue (no new coercion, no new failure cause). The
#                            chosen Node + source=default are still traced (AC4).
#   .nvmrc + activatable   -> `nvm use <pin>` mutates PATH IN THIS SHELL; because
#                            phase_b runs the S7b installs, the S7c provision hook
#                            and the S8 implementer as child subshells, they all
#                            inherit the same Node (AC2 — a version wrapped around
#                            only the install would leave the tests on a different
#                            ABI than the freshly built node_modules).
#   .nvmrc + NOT activatable -> the run does NOT silently fall back to the default
#                            Node (that silent fallback is the whole bug). It
#                            finalizes as its own diagnosable blocked state,
#                            env_bootstrap_node_unavailable, so the cause is
#                            legible in the issue's situation comment.
#
# Runs at the top of phase_b (before run_env_bootstrap) so every entry path
# (start/resume/restart/continue) is covered uniformly.
select_node_runtime() {
  local pin
  pin=$(detect_node_version "$WORKTREE_PATH")

  if [ -z "$pin" ]; then
    local cur="none"
    command -v node >/dev/null 2>&1 && cur=$(node --version 2>/dev/null || printf 'unknown')
    log "node-runtime: no .nvmrc in worktree — using PATH node ($cur)"
    state_event "$RUN_DIR" "node_runtime_selected" "source=default" "version=$cur"
    return 0
  fi

  # .nvmrc present: source nvm and try to activate the pinned version. nvm.sh is
  # not written for `set -euo pipefail`; relax around sourcing + `nvm use`.
  local have_nvm=0 use_rc=1
  set +eu
  _source_nvm
  if command -v nvm >/dev/null 2>&1; then
    have_nvm=1
    nvm use "$pin" >/dev/null 2>&1
    use_rc=$?
  fi
  set -eu

  if [ "$have_nvm" -eq 0 ] || [ "$use_rc" -ne 0 ]; then
    log "node-runtime: .nvmrc pins '$pin' but nvm could not activate it (nvm_present=$have_nvm, use_rc=$use_rc) — finalizing blocked (no implementer budget spent)"
    state_finalize "$RUN_DIR" "blocked" "env_bootstrap_node_unavailable"
    state_event "$RUN_DIR" "env_bootstrap_node_unavailable" "requested=$pin" "nvm_present=$have_nvm"
    local detail
    if [ "$have_nvm" -eq 0 ]; then
      detail="Kohderepo pinnaa Node-version \`$pin\` (\`.nvmrc\`), mutta nvm:ää ei löytynyt tältä koneelta, joten pinnattua versiota ei voitu aktivoida. Ajo ei valu koneen PATH-Nodeen, koska väärä ABI rikkoo natiivit addonit (esim. \`better-sqlite3\`). Asenna nvm ja pinnattu Node-versio (\`nvm install $pin\`) tälle koneelle, ja kommentoi issueen — ajo yritetään uudelleen."
    else
      detail="Kohderepo pinnaa Node-version \`$pin\` (\`.nvmrc\`), mutta sitä ei ole asennettu tälle koneelle (\`nvm use $pin\` epäonnistui). Ajo ei valu koneen oletus-Nodeen, koska väärä ABI rikkoo natiivit addonit (esim. \`better-sqlite3\`). Asenna versio (\`nvm install $pin\`) ja kommentoi issueen — ajo yritetään uudelleen."
    fi
    _post_situation_to_issue "env_bootstrap_node_unavailable" "$detail" "" blocked prose
    _add_needs_human_label
    exit 5
  fi

  # nvm use mutated PATH in this shell; PATH is already exported, so child
  # subshells (S7b installs, S7c hook, S8 implementer) inherit the pinned Node.
  local active="unknown"
  command -v node >/dev/null 2>&1 && active=$(node --version 2>/dev/null || printf 'unknown')
  log "node-runtime: .nvmrc pins '$pin' — activated node $active via nvm"
  state_event "$RUN_DIR" "node_runtime_selected" "source=nvmrc" "requested=$pin" "version=$active"
}

run_env_bootstrap() {
  enter_state "S7b_EnvBootstrap"
  log "S7b_EnvBootstrap"

  local ran=0

  # PHP/Composer first: Bedrock-style repos need vendor/ and the WP core present
  # before anything else. Independent of the JS bootstrap below.
  if [ -n "$(detect_composer "$WORKTREE_PATH")" ]; then
    ran=1
    _run_env_install "composer" "$RUN_DIR/env-bootstrap-composer.log"
  fi

  # JS: pnpm/yarn/npm per the root lockfile (precedence pnpm > yarn > npm).
  local pm
  pm=$(detect_package_manager "$WORKTREE_PATH")
  if [ -n "$pm" ]; then
    ran=1
    _run_env_install "$pm" "$RUN_DIR/env-bootstrap.log"
  fi

  if [ "$ran" -eq 0 ]; then
    log "env-bootstrap: no package.json or composer.lock in $WORKTREE_PATH — no-op"
    state_event "$RUN_DIR" "env_bootstrap_skipped" "reason=nothing_to_install"
    return 0
  fi
}

# Wall-clock budget per env-bootstrap install (composer/pnpm/yarn/npm). A
# network/lock/auth hiccup used to hang the install forever and burn the whole
# implementer timeout budget silently (issue #49). With this budget the
# fail-fast gate actually fires: rc=124 -> env_bootstrap_timeout (distinct from
# rc!=0 env_bootstrap_failed so diagnosis stays separable in logs/issue
# comments). 1200s = 20 min is generous for cold pnpm/composer installs on a
# slow network but won't let a stuck process wedge the whole factory.
RUN_ISSUES_ENV_BOOTSTRAP_TIMEOUT="${RUN_ISSUES_ENV_BOOTSTRAP_TIMEOUT:-1200}"

# _resolve_env_bootstrap_timeout — same shape as claude-call.sh's
# _resolve_timeout. Prints the `timeout --kill-after=60 N` prefix, or empty if
# neither timeout nor gtimeout is available (then the install runs unbounded,
# which is the pre-fix behaviour — we WARN once to make the gap visible).
# Binary selection is delegated to preflight_timeout_bin (preflight.sh, sourced
# at the top of this script) so timeout/gtimeout detection lives in one place.
_resolve_env_bootstrap_timeout() {
  local tb
  tb=$(preflight_timeout_bin)
  if [ -n "$tb" ]; then
    printf '%s --kill-after=60 %s' "$tb" "$RUN_ISSUES_ENV_BOOTSTRAP_TIMEOUT"
  else
    printf ''
  fi
}

# _run_env_install <manager> <log-path> — run the dependency install for one
# ecosystem (composer | pnpm | yarn | npm), capturing all output to <log-path>.
# Shared by every branch of run_env_bootstrap so composer and JS get identical
# fail-fast semantics. Wrapped in timeout(1) with --kill-after=60 (same shape
# as claude-call.sh) so a hung install can't wedge the run forever.
#   rc == 0   -> emit env_bootstrap_ok and return.
#   rc == 124 -> finalize blocked / env_bootstrap_timeout, post the install log,
#                attach needs-human, exit 5 (no implementer budget spent).
#   rc != 0,124 -> finalize blocked / env_bootstrap_failed (same path; missing
#                  manager binary lands here as rc=127).
_run_env_install() {
  local manager="$1" boot_log="$2"
  # The command comes from env_install_command (lib/env-bootstrap.sh) so the
  # frozen-lockfile rule lives in one place: with a lockfile present the
  # install must not rewrite it (issue #468).
  local cmd
  cmd=$(env_install_command "$WORKTREE_PATH" "$manager") || cmd="$manager install"
  log "env-bootstrap: detected $manager — running '$cmd' (timeout=${RUN_ISSUES_ENV_BOOTSTRAP_TIMEOUT}s)"

  local timeout_prefix
  timeout_prefix=$(_resolve_env_bootstrap_timeout)
  [ -n "$timeout_prefix" ] \
    || log "WARNING: no timeout binary available (timeout/gtimeout) — env-bootstrap '$cmd' will run unbounded (install coreutils: brew install coreutils)"

  set +e
  (
    cd "$WORKTREE_PATH"
    # shellcheck disable=SC2086
    $timeout_prefix $cmd
  ) > "$boot_log" 2>&1
  local boot_rc=$?
  set -e

  if [ "$boot_rc" -eq 124 ]; then
    log "env-bootstrap: '$cmd' timed out after ${RUN_ISSUES_ENV_BOOTSTRAP_TIMEOUT}s — finalizing blocked (no implementer budget spent)"
    state_finalize "$RUN_DIR" "blocked" "env_bootstrap_timeout"
    state_event "$RUN_DIR" "env_bootstrap_timeout" "pm=$manager" "timeout=$RUN_ISSUES_ENV_BOOTSTRAP_TIMEOUT"
    local detail
    detail="Riippuvuuksien asennus ($manager) aikakatkesi (${RUN_ISSUES_ENV_BOOTSTRAP_TIMEOUT}s) ennen toteutusvaihetta. Yleisin syy on jumiutunut paketinhallinta-lukko, hidas/jumahtava verkkoyhteys (Packagist/npm-registry/GitHub Packages) tai vialliset auth-tokenit. Tarkista asennusloki ja koneellinen env-tiedosto — ajo yritetään uudelleen kun kommentoit issueen. Asennusloki (kesken jäänyt) alla."
    _post_situation_to_issue "env_bootstrap_timeout" "$detail" "$boot_log" blocked log
    _add_needs_human_label
    exit 5
  fi

  if [ "$boot_rc" -ne 0 ]; then
    log "env-bootstrap: '$cmd' failed (rc=$boot_rc) — finalizing blocked (no implementer budget spent)"
    state_finalize "$RUN_DIR" "blocked" "env_bootstrap_failed"
    state_event "$RUN_DIR" "env_bootstrap_failed" "pm=$manager" "rc=$boot_rc"
    local detail
    if [ "$manager" = "composer" ]; then
      detail="Composer-riippuvuuksien asennus epäonnistui ennen toteutusvaihetta (rc=$boot_rc). Bedrockin riippuvuudet ovat yleensä julkisia (Packagist), mutta jos kohderepossa on yksityisiä Composer-paketteja, tarvitaan GITHUB_TOKEN kuten JS-puolella — tarkista koneellinen env-tiedosto. Asennusvirhe alla."
    else
      detail="Riippuvuuksien asennus ($manager) epäonnistui ennen toteutusvaihetta (rc=$boot_rc). Yleisin syy on puuttuva GITHUB_TOKEN yksityisille @scope/*-paketeille — tarkista koneellinen env-tiedosto. Asennusvirhe alla."
    fi
    # Post the install log in log-mode (monospace) — it is tool output, not prose.
    detail+=" Korjaa este ja kommentoi issueen — ajo yritetään uudelleen automaattisesti."
    _post_situation_to_issue "env_bootstrap_failed" "$detail" "$boot_log" blocked log
    _add_needs_human_label
    exit 5
  fi

  log "env-bootstrap: '$cmd' succeeded"
  state_event "$RUN_DIR" "env_bootstrap_ok" "pm=$manager"
}

# ===========================================================================
# S7c: per-run test-env provisioning hook (opt-in, target-repo owned)
# ===========================================================================
# run_provision_test_env — run the target repo's opt-in provisioning hook
# (<worktree>/.claude/provision-test-env.sh) so a run gets whatever external
# resources its tests need — a migrated test database, a Redis instance, an
# object-store stub — provisioned automatically, with run-id isolation so two
# concurrent runs never share state. This generalizes the db-clone pattern: the
# project owns the project-specific logic (migration command, connection-string
# shape); the orchestrator stays generic.
#
# Contract (see provision-test-env.README.md):
#   - invoked as `provision-test-env.sh provision <run-id>` with the worktree
#     root as CWD (so e.g. `pnpm prisma` resolves the schema path and the
#     node_modules S7b just installed);
#   - <run-id> is the MANDATORY isolation key — the hook derives resource names
#     from it (e.g. test_<run-id>) so concurrent runs do not collide;
#   - the hook prints `KEY=VALUE` lines to stdout; the orchestrator injects them
#     into the implementer's environment. Diagnostics go to stderr (or any
#     non-KEY=VALUE stdout line, which is ignored);
#   - static credentials (Postgres host/user/password) come from the existing
#     machine-local env file (source_machine_env), never from the committed hook;
#   - the hook receives RUN_ISSUES_DB_CLONE in its environment: the S5 clone
#     name (DB_CLONE_VALUE, reloaded from run.json on resume/restart/continue).
#     It is always set explicitly — empty means no clone — so a stale value
#     inherited from the caller's environment never reaches the hook.
#
#   no hook / not executable -> no-op (benign skip), proceed.
#   hook succeeds            -> collect KEY=VALUE, record keys in run.json,
#                               proceed to the implementer.
#   hook fails (rc != 0)     -> finalize blocked / provision_test_env_failed,
#                               attach needs-human, post the log to the issue,
#                               exit 5 WITHOUT spending any implementer budget.
#
# Runs on every path that reaches phase_b (start, --resume, --restart,
# --continue) right after S7b, so it is the single chokepoint where node_modules
# are present but the implementer has not yet started. Idempotent: a restart
# re-runs the hook, which (per contract) reuses or recreates the run-id-keyed
# resource rather than provisioning a second one.
run_provision_test_env() {
  enter_state "S7c_ProvisionTestEnv"
  log "S7c_ProvisionTestEnv"
  PROVISION_TEST_ENV_PAIRS=""

  local hook="$WORKTREE_PATH/.claude/provision-test-env.sh"
  if [ ! -x "$hook" ]; then
    log "provision-test-env: no executable hook at $hook — no-op"
    state_event "$RUN_DIR" "provision_test_env_skipped" "reason=no_hook"
    return 0
  fi

  log "provision-test-env: running hook with run-id $RUN_ID"
  local prov_stdout="$RUN_DIR/provision-test-env.stdout"
  local prov_stderr="$RUN_DIR/provision-test-env.stderr"
  local prov_log="$RUN_DIR/provision-test-env.log"
  set +e
  (
    cd "$WORKTREE_PATH"
    RUN_ISSUES_DB_CLONE="$DB_CLONE_VALUE" "$hook" provision "$RUN_ID"
  ) > "$prov_stdout" 2> "$prov_stderr"
  local prov_rc=$?
  set -e

  # Combined log for the failure comment: both streams, clearly separated.
  {
    echo "# provision-test-env.sh provision $RUN_ID (rc=$prov_rc)"
    echo "## stdout"
    cat "$prov_stdout"
    echo "## stderr"
    cat "$prov_stderr"
  } > "$prov_log"

  if [ "$prov_rc" -ne 0 ]; then
    log "provision-test-env: hook failed (rc=$prov_rc) — finalizing blocked (no implementer budget spent)"
    state_finalize "$RUN_DIR" "blocked" "provision_test_env_failed"
    state_event "$RUN_DIR" "provision_test_env_failed" "rc=$prov_rc"
    _post_situation_to_issue "provision_test_env_failed" \
      "Testiympäristön provisiointi (\`.claude/provision-test-env.sh\`) epäonnistui ennen toteutusvaihetta (rc=$prov_rc). Tyypillisesti puuttuva tai väärä tietokantayhteys/migraatio — tarkista koneellinen env-tiedosto ja hookin loki alla. Korjaa este ja kommentoi issueen — ajo yritetään uudelleen." \
      "$prov_log" blocked log
    _add_needs_human_label
    exit 5
  fi

  # Parse KEY=VALUE lines from stdout ONLY (stderr is diagnostics). A line counts
  # as an injection only when its key is a valid shell env-var name — anything
  # else (prose diagnostics that happened to land on stdout) is ignored.
  local injected_keys="" line key
  while IFS= read -r line; do
    case "$line" in
      [A-Za-z_]*=*)
        key="${line%%=*}"
        if printf '%s' "$key" | grep -qE '^[A-Za-z_][A-Za-z0-9_]*$'; then
          PROVISION_TEST_ENV_PAIRS+="${line}"$'\n'
          injected_keys="${injected_keys:+$injected_keys,}$key"
        fi
        ;;
    esac
  done < "$prov_stdout"

  # Persist the injected key NAMES (never the values — they may carry secrets such
  # as a connection-string password) so teardown knows provisioning ran and what
  # was injected. A non-empty value gates cleanup-run.sh's hook teardown; if the
  # hook provisioned a resource without emitting any keys we still mark it so the
  # resource gets torn down. The run-id is the teardown handle, not these keys.
  state_set "$RUN_DIR" "provision_test_env" "${injected_keys:-provisioned}"
  state_event "$RUN_DIR" "provision_test_env_ok" "keys=${injected_keys:-none}"
  log "provision-test-env: injected keys [${injected_keys:-none}]"
}

# ===========================================================================
# Phase B: implementer → evolution → PR
# ===========================================================================
# phase_b — the whole of Phase B. PHASE_B_FROM=S9_Evolution (a usage-limited
# run whose implementer had already finished) skips straight to delivery.
phase_b() {
  if [ "$PHASE_B_FROM" = "S9_Evolution" ]; then
    log "resuming at S9_Evolution — the implementer finished before the usage limit"
    # The pinned Node still has to be on PATH for the evolution agent; the
    # dependency install and test-env hook are S8's prerequisites, not S9's.
    select_node_runtime
  else
    phase_b_implement
  fi
  phase_b_deliver
}

# phase_b_implement — S7b env bootstrap → S7c test env → S8 implementer.
phase_b_implement() {
  # ---------- S7b: node runtime (.nvmrc) then env bootstrap (fail-fast dep install) ----------
  # select_node_runtime FIRST: it exports the target repo's pinned Node onto PATH
  # so the installs below — and every later subshell (S7c hook, S8 implementer
  # + its tests) — build and run against the ABI the repo declares (issue #287).
  select_node_runtime
  run_env_bootstrap

  # ---------- S7c: per-run test-env provisioning (opt-in hook) ----------
  # After S7b so the hook can rely on installed node_modules (e.g. pnpm prisma).
  run_provision_test_env

  # ---------- S8: implementer ----------
  enter_state "S8_Implementer"
  commit_run_issues_gitignore
  log "S8_Implementer"
  local cr_out="$RUN_DIR/01-cycle-review.out"
  local cr_full=""
  [ -f "$cr_out" ] && cr_full=$(cat "$cr_out")

  # Download any embedded issue images so the implementer can Read them. On the
  # normal/continue path cycle-review already downloaded them; this reuses the
  # files. On --resume/--restart (cycle-review not re-run) this is the download.
  prepare_issue_images

  local imp_prompt="$RUN_DIR/02-implementer.prompt"
  render_prompt \
    "$SCRIPT_DIR/prompts/02-implementer.md" \
    "$imp_prompt" \
    "REPO_ROOT=$REPO_ROOT" \
    "WORKTREE_PATH=$WORKTREE_PATH" \
    "BRANCH=$BRANCH" \
    "ISSUE_NUMBER=$ISSUE_NUM" \
    "ISSUE_TITLE=$ISSUE_TITLE" \
    "ISSUE_BODY=$ISSUE_BODY" \
    "ISSUE_IMAGES=$ISSUE_IMAGES" \
    "RUN_ISSUES_DB_CLONE=$DB_CLONE_VALUE" \
    "CYCLE_REVIEW_OUTPUT=$cr_full" \
    "RESTART_CONTEXT=$RESTART_CONTEXT" \
    "RUN_PATH_SECTION=$(run_path_section 02-implementer)"

  # rc-preserving: timeout(1) returns 124 when the claude child overruns its
  # budget. The Phase 0 probe (tests/test-timeout-detection.sh) confirms the
  # subshell survives the child's SIGKILL, so imp_rc=124 is the load-bearing
  # signal here; the cleanup trap is a belt-and-suspenders safety net.
  set +e
  (
    cd "$WORKTREE_PATH"
    # Inject the per-run provisioned test-env vars (run-id-isolated) so the
    # implementer's test run sees e.g. DATABASE_URL_TEST. Empty on the no-op path.
    if [ -n "$PROVISION_TEST_ENV_PAIRS" ]; then
      while IFS= read -r _kv; do
        [ -n "$_kv" ] && export "$_kv"
      done <<PROVISION_ENV
$PROVISION_TEST_ENV_PAIRS
PROVISION_ENV
    fi
    call_claude "$RUN_DIR" "02-implementer" "$imp_prompt"
  )
  local imp_rc=$?
  set -e

  if [ "$imp_rc" = "124" ]; then
    finalize_timeout "S8_Implementer" "implementer_timeout"
    exit 7
  fi
  [ "$imp_rc" = "$CLAUDE_USAGE_LIMIT_RC" ] && finalize_usage_limit "S8_Implementer"
  # Killed by a signal (rc > 128: TERM/KILL reached the claude child or its
  # timeout wrapper) is the same outcome the EXIT trap's safety net records —
  # the attempt was cut short, not answered — so it is finalized as such here.
  # This used to happen only by accident: the empty output's missing result line
  # killed the script under `set -e` and the trap caught it (issue #294).
  if [ "$imp_rc" -gt 128 ]; then
    finalize_timeout "S8_Implementer" "implementer_killed_in_S8"
    exit 7
  fi

  local imp_out="$RUN_DIR/02-implementer.out"
  local imp_result
  imp_result=$(_implementer_result "$imp_out")
  state_event "$RUN_DIR" "implementer_done" "result=${imp_result:-UNKNOWN}"
  # The outcome class as a run.json scalar too (issue #308): reports read run.json,
  # never state.jsonl in full (CLAUDE.md §5.3), and archived runs keep it.
  state_set "$RUN_DIR" implementer_result "$(_result_class "$imp_result")"

  # Before the result line: an unconfirmed diagnosis is the more precise reason
  # even when the implementer also reported BLOCKED (issue #313).
  if [ "$(current_run_path)" = "heavy" ]; then
    state_set "$RUN_DIR" "heavy_run_kind" "$(heavy_run_kind)"
  fi
  enforce_diagnosis_gate "$imp_out"

  case "$imp_result" in
    SUCCESS*) : ;;
    PARTIAL*) log "implementer returned PARTIAL — continuing to evolution with what we have" ;;
    BLOCKED*|"")
      log "implementer blocked or no result line"
      state_finalize "$RUN_DIR" "blocked" "implementer_${imp_result:-no_result}"
      _post_situation_to_issue "implementer_blocked" \
        "Toteutusvaihe (implementer) jäi jumiin eikä tuottanut valmista tulosta. Tarkista alla oleva tuloste ja issuen vaatimukset — ajo yritetään uudelleen kun kommentoit issueen." \
        "$imp_out" blocked prose
      _add_needs_human_label
      exit 5
      ;;
  esac
}

# _implementer_result <implementer-out> — the IMPLEMENTER_RESULT payload, or
# empty. Never fails: a missing line must reach the caller as "no result", not
# kill the script under `set -e` (issue #294).
_implementer_result() {
  grep -E '^IMPLEMENTER_RESULT:' "$1" 2>/dev/null | tail -1 | sed 's/^IMPLEMENTER_RESULT: *//' || true
}

# _result_class <result-payload> — the leading keyword of an IMPLEMENTER_RESULT /
# EVOLUTION_RESULT payload ("PARTIAL — why" -> PARTIAL), UNKNOWN when empty.
_result_class() {
  local w="${1%%[!A-Z_]*}"
  printf '%s' "${w:-UNKNOWN}"
}

# _test_skip_rows <flagged|justified> — test_skips_added TSV on stdin as PR
# body rows "- `file:line` — kind — `text`". Flagged = every focus marker and
# every unjustified skip. Backticks would break the inline code span, so they
# become quotes; a long line is cut at 200 characters.
_test_skip_rows() {
  awk -F '\t' -v want="$1" '
    NF >= 5 && (want == "flagged" ? ($3 == "only" || $4 == "0") : ($3 == "skip" && $4 == "1")) {
      t = $5; gsub(/`/, "\047", t)
      if (length(t) > 200) t = substr(t, 1, 200) "…"
      printf "- `%s:%s` — %s — `%s`\n", $1, $2, ($3 == "only" ? "only (focus: every other test is skipped)" : "skip"), t
    }'
}

# phase_b_deliver — S9 evolution → S10 push → S11 PR → S12 finalize. Split from
# phase_b_implement (issue #294) so a usage limit that interrupted evolution can
# resume HERE instead of re-running a finished implementer. Everything it needs
# from S8 is read back from the run dir, so both entries behave identically.
phase_b_deliver() {
  local cr_out="$RUN_DIR/01-cycle-review.out"
  local cr_full=""
  [ -f "$cr_out" ] && cr_full=$(cat "$cr_out")
  local imp_out="$RUN_DIR/02-implementer.out"
  local imp_result
  imp_result=$(_implementer_result "$imp_out")

  # ---------- S9: evolution ----------
  enter_state "S9_Evolution"
  log "S9_Evolution"
  local imp_tail
  imp_tail=$(tail -200 "$imp_out" 2>/dev/null || true)
  local evo_prompt="$RUN_DIR/03-evolution.prompt"
  render_prompt \
    "$SCRIPT_DIR/prompts/03-evolution.md" \
    "$evo_prompt" \
    "REPO_ROOT=$REPO_ROOT" \
    "WORKTREE_PATH=$WORKTREE_PATH" \
    "BRANCH=$BRANCH" \
    "ISSUE_NUMBER=$ISSUE_NUM" \
    "ISSUE_TITLE=$ISSUE_TITLE" \
    "ISSUE_BODY=$ISSUE_BODY" \
    "CYCLE_REVIEW_OUTPUT=$cr_full" \
    "IMPLEMENTER_OUTPUT_TAIL=$imp_tail" \
    "RUN_PATH_SECTION=$(run_path_section 03-evolution)"

  local evo_rc=0
  (
    cd "$WORKTREE_PATH"
    call_claude "$RUN_DIR" "03-evolution" "$evo_prompt"
  ) || evo_rc=$?
  [ "$evo_rc" = "$CLAUDE_USAGE_LIMIT_RC" ] && finalize_usage_limit "S9_Evolution"

  local evo_out="$RUN_DIR/03-evolution.out"
  local evo_result
  # No result line is "UNKNOWN", not a silent death of the orchestrator: the
  # shared parser (lib/evolution-findings.sh, also read by evolution-digest.sh)
  # never fails.
  evo_result=$(evolution_result_payload "$evo_out")
  state_event "$RUN_DIR" "evolution_done" "result=${evo_result:-UNKNOWN}"
  state_set "$RUN_DIR" evolution_result "$(_result_class "$evo_result")"
  # Δψ observations: structural problems evolution saw but left out of this PR.
  # The PR is created only in S11, so evolution cannot edit its description;
  # these lines are its route into the body. Absent lines = no section; the
  # section has one subheading per class (#392), an empty one is not printed.
  local evo_delta_psi
  evo_delta_psi=$(evolution_delta_psi_classified "$evo_out")
  # Test-run counts (#410): how many tests evolution's Ω run actually ran.
  # Missing lines are "[]", recorded as data and never a change to the run.
  state_set_json "$RUN_DIR" test_runs "$(evolution_test_runs_json "$evo_out")" \
    || log "S9_Evolution test_runs not recorded"
  # Skip and focus markers the branch adds (#410), scanned from the local diff
  # after evolution, which may itself commit. A git error is zero hits.
  local test_skips test_skips_flagged
  test_skips=$(cd "$WORKTREE_PATH" && test_skips_added "${REMOTE_NAME}/${BASE_BRANCH:-HEAD}" HEAD) || test_skips=""
  test_skips_flagged=$(printf '%s\n' "$test_skips" | awk -F '\t' 'NF >= 5 && ($3 == "only" || $4 == "0")')
  if [ -n "$test_skips" ]; then
    state_event "$RUN_DIR" "test_skips_added" \
      "count=$(printf '%s\n' "$test_skips" | grep -c .)" \
      "unjustified=$(printf '%s\n' "$test_skips" | awk -F '\t' '$3 == "skip" && $4 == "0"' | grep -c .)" \
      "only=$(printf '%s\n' "$test_skips" | awk -F '\t' '$3 == "only"' | grep -c .)"
  fi

  # File accretion (#411): a deterministic line-count meter, advisory only. It
  # feeds the follow-up section and run.json, never evo_result or the draft
  # flag. Base is the merge-base with the same base ref create_worktree used;
  # an unresolved ref (brand-new repo) or a git error skips the measurement.
  local accretion_rows="" accretion_ref accretion_base
  if [ -n "$BASE_BRANCH" ]; then
    accretion_ref="$REMOTE_NAME/$BASE_BRANCH"
  else
    accretion_ref=$(git -C "$WORKTREE_PATH" symbolic-ref --short "refs/remotes/$REMOTE_NAME/HEAD" 2>/dev/null || true)
  fi
  if [ -n "$accretion_ref" ] \
    && accretion_base=$(git -C "$WORKTREE_PATH" merge-base HEAD "$accretion_ref" 2>/dev/null); then
    accretion_rows=$(accretion_findings "$accretion_base" HEAD "$WORKTREE_PATH" || true)
    state_set_json "$RUN_DIR" accretion "$(printf '%s\n' "$accretion_rows" | accretion_to_json)" || true
    state_event "$RUN_DIR" "accretion_measured" "count=$(printf '%s' "$accretion_rows" | grep -c . || true)"
  else
    log "S9: accretion meter skipped — base ref '${accretion_ref:-<none>}' does not resolve"
  fi

  # ---------- S10: PR ----------
  enter_state "S10_PR"
  log "S10_PR"
  # The review guide (issue #413): a heavy-run PR is reviewed before its merge —
  # by the PR watcher's code review gate, which reads the same guide, and by a
  # human when the gate holds it — so the evolution step's `## Katselmointiohje`
  # section opens the body. A missing section is one advisory line, never a
  # blocker. Other paths ignore it, so their body stays byte-identical even when
  # evolution wrote one anyway.
  local evo_guide=""
  pr_is_heavy_run && evo_guide=$(evolution_review_guide "$evo_out")
  local pr_body="$RUN_DIR/pr-body.md"
  {
    if pr_is_heavy_run; then
      if [ -n "$evo_guide" ]; then
        echo "## Katselmointiohje"
        echo
        # Agent-written and published: the prompt forbids secrets in it. Capped
        # so it fits GitHub's 65536-byte body limit beside the cycle review and
        # the diagnosis (20000).
        local guide_body
        guide_body=$(printf '%s\n' "$evo_guide" | truncate_for_github 15000)
        printf '%s\n' "$guide_body"
        # Unfenced agent markdown before `Closes #N`: close any block it (or the
        # tail-keeping cut) leaves open, or the keyword is swallowed (#502).
        markdown_open_fence "$guide_body"
        echo
      else
        echo "> **Review guide missing:** the heavy-run evolution step did not write a \`## Katselmointiohje\` section — review the diff and the cycle review's Ω directly."
        echo
      fi
    fi
    echo "Auto-run for issue #$ISSUE_NUM — $ISSUE_TITLE"
    echo
    # The closing keyword precedes every embedded output (issue #502): text
    # written after an agent's output cannot be swallowed by a code block that
    # output leaves open, and GitHub links the PR to the issue only when the
    # keyword is outside every block.
    echo "Closes #$ISSUE_NUM"
    echo
    # One line, only when the target repo has not declared the languages of its
    # human-visible surfaces. Never a blocker (see repo_declares_languages).
    if ! repo_declares_languages "$WORKTREE_PATH"; then
      echo "> **No language declaration** in this repository's \`CLAUDE.md\`, so this run fell back to the coding standard's default (code and commit messages in English) — declare the languages of the human-visible surfaces there; \`/issue-runner:new-issue\` and \`/issue-runner:new-epic\` ask for them."
      echo
    fi
    # Same shape, same asymmetry: one advisory line when the repo's CLAUDE.md
    # does not pull the coding standard into project memory, so a co-developer
    # without the package installed never sees it (see repo_loads_coding_standard).
    if ! repo_loads_coding_standard "$WORKTREE_PATH"; then
      echo "> **Coding standard not loaded** into this repository's project memory: \`CLAUDE.md\` has no \`@$CODING_STANDARD_IMPORT_PATH\` import resolving to an existing file, so a co-developer without the runner installed never reads it — run the adoption procedure in the runner's \`README.md\` §5 (\"Koodausstandardi kohderepoon (\`.claude/principles.md\`)\")."
      echo
    fi
    echo "## Cycle review"
    echo
    # Every embedded output is fenced by markdown_fence (lib/markdown-fence.sh):
    # the output carries its own fenced blocks, and a fixed ``` would pair with
    # them instead (issue #502).
    local embed_fence
    embed_fence=$(markdown_fence "$cr_full")
    echo "$embed_fence"
    echo "$cr_full"
    echo "$embed_fence"
    echo
    if pr_is_heavy_run; then
      echo "> **heavy-run:** before any automatic merge, the PR watcher runs a code review of this PR's final head (merge gate \`review\`). A finding at or above the hold threshold is fixed by an agent or the PR is held for a human."
      echo
    fi
    if diagnosis_gate_applies; then
      echo "## Diagnosis (heavy-run)"
      echo
      echo "Confirmed hypothesis: $(jq -r '.confirmed_hypothesis // "?"' "$RUN_DIR/run.json" 2>/dev/null || echo "?")"
      echo
      echo "Raw result of the diagnostic experiment:"
      echo
      # Agent-written and published: the implementer prompt forbids secrets in
      # it. Capped to a third of GitHub's 65536-byte body limit, which it shares
      # with the cycle review above.
      local diag_raw="(missing)"
      if [ -s "$RUN_DIR/$DIAGNOSIS_FILE_NAME" ]; then
        diag_raw=$(truncate_for_github 20000 < "$RUN_DIR/$DIAGNOSIS_FILE_NAME")
      fi
      embed_fence=$(markdown_fence "$diag_raw")
      echo "$embed_fence"
      printf '%s\n' "$diag_raw"
      echo "$embed_fence"
      echo
    fi
    echo "## Evolution result"
    echo
    embed_fence=$(markdown_fence "${evo_result:-UNKNOWN}")
    echo "$embed_fence"
    echo "${evo_result:-UNKNOWN}"
    echo "$embed_fence"
    echo
    if [ -n "$test_skips_flagged" ]; then
      echo "## Added test skips"
      echo
      echo "This branch adds test skip or focus markers that make a green suite say less than it seems. A \`.only\` always drafts the PR; a skip drafts it unless a comment on the same or the previous line, or the marker's own reason argument, explains it."
      echo
      printf '%s\n' "$test_skips" | _test_skip_rows flagged
      local justified_rows
      justified_rows=$(printf '%s\n' "$test_skips" | _test_skip_rows justified)
      if [ -n "$justified_rows" ]; then
        echo
        echo "Justified skips (informational):"
        echo
        echo "$justified_rows"
      fi
      echo
    fi
    if [ -n "$evo_delta_psi" ] || [ -n "$accretion_rows" ]; then
      echo "## Δψ — follow-up outside this PR"
      echo
      local dp_class dp_heading dp_rows
      for dp_class in product tooling unclassified; do
        dp_rows=$(printf '%s\n' "$evo_delta_psi" | awk -F '\t' -v c="$dp_class" '$1 == c { sub(/^[^\t]*\t/, ""); print "- " $0 }')
        [ -n "$dp_rows" ] || continue
        case "$dp_class" in
          product) dp_heading="Product (target application)" ;;
          tooling) dp_heading="Tooling (test environment, provisioning, runner)" ;;
          *)       dp_heading="Unclassified" ;;
        esac
        echo "### $dp_heading"
        echo
        echo "$dp_rows"
        echo
      done
      if [ -n "$accretion_rows" ]; then
        echo "### Structural (file accretion)"
        echo
        printf '%s\n' "$accretion_rows" | accretion_format_markdown
        echo
      fi
    fi
    echo "Run dir: \`$RUN_DIR\`"
  } > "$pr_body"

  local pr_draft_flag=""
  case "${imp_result}${evo_result}" in
    *PARTIAL*|*NEEDS_FOLLOWUP*) pr_draft_flag="--draft" ;;
  esac
  # An unjustified skip or any focus marker holds the PR as a draft (#410):
  # a green suite that skipped its tests must not auto-merge.
  if [ -n "$test_skips_flagged" ]; then
    pr_draft_flag="--draft"
    log "S10_PR draft: added test skips or focus markers"
  fi

  # When App mode is on AND the remote is origin, push as the App via
  # `git -c http.extraheader=...` so the commit's pusher event (and any GitHub
  # Actions triggered by it) is attributed to <app>[bot]. The header value is
  # captured into a LOCAL variable that we never echo to stdout/stderr, and the
  # `git -c` flag keeps the token out of .git/config (unlike `git remote
  # set-url` with a tokenised URL, which would persist the secret). For
  # non-origin remotes we skip the App header (per-org App scope-out — the
  # token is minted for the wrong org) and let the credential helper handle
  # auth.
  local _push_auth_header=""
  local _gha_hdr=""
  if [ "$REMOTE_NAME" = "origin" ] && _gha_hdr=$(gha_git_push_header 2>/dev/null); then
    _push_auth_header="$_gha_hdr"
  fi
  _gha_hdr=""
  set +e
  if [ -n "$_push_auth_header" ]; then
    (
      cd "$WORKTREE_PATH"
      # Quoting matters: $_push_auth_header contains a space. Pass it as one
      # token via -c "http.extraheader=..."; do not let the shell split it.
      git -c "http.extraheader=$_push_auth_header" push --set-upstream "$REMOTE_NAME" "$BRANCH"
    ) >> "$RUN_DIR/git-push.log" 2>&1
  else
    (
      cd "$WORKTREE_PATH"
      git push --set-upstream "$REMOTE_NAME" "$BRANCH"
    ) >> "$RUN_DIR/git-push.log" 2>&1
  fi
  local push_rc=$?
  set -e
  # Belt-and-braces: scrub the header value from memory after the push.
  # The `git -c` invocation already kept it out of .git/config; this just
  # ensures no later `env`/`set` dump in this process can echo it.
  _push_auth_header=""
  if [ "$push_rc" -ne 0 ]; then
    log "git push failed (rc=$push_rc)"
    state_finalize "$RUN_DIR" "blocked" "git_push_failed"
    _post_situation_to_issue "git_push_failed" \
      "Toteutus valmistui, mutta haaran push GitHubiin epäonnistui (rc=$push_rc). Tarkista push-loki ja remote-oikeudet — ajo yritetään uudelleen kun kommentoit issueen." \
      "$RUN_DIR/git-push.log" blocked
    _add_needs_human_label
    exit 6
  fi

  # Target the opt-in base branch when set; empty -> repo default (backward
  # compatible). Unquoted on the command line so an empty flag disappears,
  # mirroring $pr_draft_flag.
  local base_flag=""
  [ -n "$BASE_BRANCH" ] && base_flag="--base $BASE_BRANCH"

  local pr_url=""
  set +e
  # `gh pr create` is routed via _gh_for_labels so the PR's author is the App
  # for origin and the personal account for non-origin (per-org App scope-out).
  # The repo flag pins it to the source remote's org so a non-origin remote
  # opens the PR there instead of in origin's repo.
  pr_url=$(
    cd "$REPO_ROOT"
    # shellcheck disable=SC2046
    _gh_for_labels pr create \
      $(_repo_args "$OWNER_REPO") \
      --head "$BRANCH" \
      $base_flag \
      --title "Auto: $ISSUE_TITLE (#$ISSUE_NUM)" \
      --body-file "$pr_body" \
      $pr_draft_flag \
      2>&1 | tee "$RUN_DIR/gh-pr-create.log" | grep -E '^https://github.com/' | tail -1
  )
  local pr_rc=$?
  set -e
  if [ -z "$pr_url" ] || [ "$pr_rc" -ne 0 ]; then
    log "gh pr create failed"
    state_finalize "$RUN_DIR" "blocked" "pr_create_failed"
    _post_situation_to_issue "pr_create_failed" \
      "Haara pushattiin, mutta pull requestin avaaminen epäonnistui. Tarkista alla oleva gh-loki ja avaa PR tarvittaessa käsin — ajo yritetään uudelleen kun kommentoit issueen." \
      "$RUN_DIR/gh-pr-create.log" blocked
    _add_needs_human_label
    exit 6
  fi

  state_set "$RUN_DIR" "pr_url" "$pr_url"
  state_event "$RUN_DIR" "pr_opened" "url=$pr_url"

  # Propagate merge-relevant labels (e.g. auto-merge) from the issue to the PR
  # so the pr-watch merge-policy can fire. Best-effort; never fatal.
  propagate_pr_labels "$pr_url"

  # ---------- S11/S12: finalize ----------
  # Worktree is kept intentionally as a forensic artefact. The lock is
  # released by cleanup_on_exit.
  enter_state "S12_Finalize"
  log "S12_Finalize pr_url=$pr_url"
  state_finalize "$RUN_DIR" "completed"
}

# ===========================================================================
# Main flow
# ===========================================================================
case "$MODE" in
  start)
    phase_a
    review_gate     # auto: returns; interactive: exits 10
    phase_b
    ;;
  resume)
    resume_load_state
    case "$RESUME_DECISION" in
      PROCEED) phase_b ;;
      CANCEL)  resume_cancel ;;
    esac
    ;;
  restart)
    restart_load_state   # exits 0/3 on budget/lock/worktree problems
    # A usage limit inside the cycle review left no decision to act on, so the
    # restart re-runs S6 and the gate before Phase B (issue #294).
    if [ "$USAGE_LIMIT_RESUME_PHASE" = "S6_CycleReview" ]; then
      run_cycle_review
      review_gate
    fi
    phase_b
    ;;
  continue)
    continue_load_state  # exits 0/1/3 on cap/usage/lock/worktree/no-reply
    run_cycle_review     # re-run S6 with the reply as context
    review_gate          # PROCEED -> phase_b; NEEDS_CLARIFICATION -> exit 11; BLOCKER -> human
    phase_b
    ;;
esac

exit 0
