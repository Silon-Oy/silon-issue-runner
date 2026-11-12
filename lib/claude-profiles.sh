#!/usr/bin/env bash
# lib/claude-profiles.sh — an ordered list of Claude subscriptions to fall over
# between when one hits its usage limit (issue #295).
#
# WHY THIS EXISTS. lib/usage-limit.sh (issue #294) treats the limit as a property
# of the MACHINE'S subscription and pauses all claude work until it resets. A
# machine configured with several subscriptions has no such single property:
# one subscription being full says nothing about the next. So the limit is
# tracked PER PROFILE, the step is re-run at once on the next free profile, and
# the machine-wide gate trips only when every profile is full — at the EARLIEST
# profile reset, because that is when claude work becomes possible again.
#
# CONFIGURATION. RUN_ISSUES_CLAUDE_PROFILES is a whitespace-separated, ordered
# list of `name=path` entries; the first entry is the preferred profile:
#
#   RUN_ISSUES_CLAUDE_PROFILES="main=$HOME/.config/run-issues/claude-main.token
#                               spare=$HOME/.config/run-issues/claude-spare.token"
#
# Each path is a file holding one `claude setup-token` OAuth token, mode 600.
# Only the PATH lives in the env file, never the token — the same split as the
# GitHub App private key. The token is handed to the claude process as
# CLAUDE_CODE_OAUTH_TOKEN and to nothing else: logs and state carry the profile
# NAME only. Paths may not contain whitespace (it is the list separator).
#
# Unset or empty = off: call_claude runs on the CLI's own login, as before.
#
# FAIL-CLOSED ON A BROKEN PROFILE. A missing, unreadable or empty token file
# skips that profile with a log line; it never falls through to the CLI's
# default login, for the same reason App mode never silently degrades to the
# personal gh identity: a configured identity that quietly turns into a
# different one is worse than a step that does not run.
#
# STATE. One lib/deadline-file.sh file per profile, through usage_limit_trip, so
# the per-profile state has exactly the shape, atomicity and fail-soft reading of
# the machine-wide gate — and is shared by every run on the machine the same way.
# The file is never cleared: it expires, after which the profile is picked again
# in list order, so the preferred profile returns by itself after its reset.
# A trip also records the token's fingerprint (`fp=`, issue #452), so the limit
# follows the SUBSCRIPTION, not the profile name: after a token swap the old
# limit is ignored (claude_profile_limit). The token itself is stored nowhere.
#
# Defines functions only; no top-level work and no `set`. Sourcing is
# side-effect-free.

_CLAUDE_PROFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=usage-limit.sh
. "$_CLAUDE_PROFILES_DIR/usage-limit.sh"

# _claude_profiles_log <message> — the caller's `log` when it has one, else
# stderr. Same discovery pattern as lib/claude-call.sh's _claude_call_log.
_claude_profiles_log() {
  # CLAUDE_PROFILES_QUIET=1 (set `local` by a caller that reports by itself,
  # e.g. the poller's per-tick status) silences the per-call lines.
  [ "${CLAUDE_PROFILES_QUIET:-0}" = "1" ] && return 0
  if declare -F log >/dev/null 2>&1; then
    log "claude-profiles: $1"
  else
    printf '[claude-profiles %s] %s\n' "$(date -u +%FT%TZ)" "$1" >&2
  fi
}

# claude_profiles_configured — 0 when a profile list is set (non-blank).
claude_profiles_configured() {
  case "${RUN_ISSUES_CLAUDE_PROFILES:-}" in
    *[![:space:]]*) return 0 ;;
  esac
  return 1
}

# claude_profiles_list — print one "<name> <path>" line per well-formed entry,
# in configured order. A malformed entry (no `=`, empty path, or a name outside
# [A-Za-z0-9_-] — the name becomes part of a state-file path) is skipped with a
# log line, never guessed at. A repeated name keeps its first position.
claude_profiles_list() {
  local entry name path seen=" "
  # Whitespace (newlines included) IS the list syntax. `read -a` splits without
  # pathname expansion, which an unquoted `for … in $VAR` would also apply.
  local -a entries=()
  IFS=$' \t\n' read -r -d '' -a entries <<<"${RUN_ISSUES_CLAUDE_PROFILES:-}" || true
  for entry in ${entries[@]+"${entries[@]}"}; do
    name="${entry%%=*}"
    path="${entry#*=}"
    if [ "$name" = "$entry" ] || [ -z "$name" ] || [ -z "$path" ]; then
      _claude_profiles_log "WARNING: ignoring malformed RUN_ISSUES_CLAUDE_PROFILES entry (expected name=path)"
      continue
    fi
    case "$name" in
      *[!A-Za-z0-9_-]*)
        _claude_profiles_log "WARNING: ignoring Claude profile with invalid name '$name' (allowed: A-Z a-z 0-9 _ -)"
        continue ;;
    esac
    case "$seen" in *" $name "*) continue ;; esac
    seen="$seen$name "
    printf '%s %s\n' "$name" "$path"
  done
}

# claude_profile_state_file <name> — the profile's usage-limit deadline file,
# next to the machine-wide one.
claude_profile_state_file() {
  printf '%s.profile-%s' "$(usage_limit_state_file)" "$1"
}

# claude_profile_token_reason <path> — print why the token file is or is not
# usable: ok | missing | unreadable | empty. The ONE place that decides it
# (single-rule): claude_profile_token_usable, the machine status and the
# poller's health lines all read this verdict. Pure — logs nothing.
claude_profile_token_reason() {
  local path="${1:-}"
  if [ ! -f "$path" ]; then
    printf 'missing'
  elif [ ! -r "$path" ]; then
    printf 'unreadable'
  elif [ ! -s "$path" ]; then
    printf 'empty'
  else
    printf 'ok'
  fi
}

# claude_profile_token_usable <name> <path> — 0 when the token file exists, is
# readable and non-empty. Group/world-readable permissions only warn, like the
# GitHub App key: permission models differ across hosts.
claude_profile_token_usable() {
  local name="$1" path="$2" perm=""
  case "$(claude_profile_token_reason "$path")" in
    missing)
      _claude_profiles_log "ERROR: token file for Claude profile '$name' not found at $path — skipping the profile (create it with 'claude setup-token', chmod 600)"
      return 1 ;;
    unreadable)
      _claude_profiles_log "ERROR: token file for Claude profile '$name' not readable: $path — skipping the profile"
      return 1 ;;
    empty)
      _claude_profiles_log "ERROR: token file for Claude profile '$name' is empty: $path — skipping the profile"
      return 1 ;;
  esac
  if [ "$(uname -s)" = "Darwin" ]; then
    perm=$(stat -f '%Lp' "$path" 2>/dev/null || echo "")
  else
    perm=$(stat -c '%a' "$path" 2>/dev/null || echo "")
  fi
  case "$perm" in
    600|400|"") : ;;
    *) _claude_profiles_log "WARNING: token file for Claude profile '$name' has permissions $perm — recommend 'chmod 600 $path'" ;;
  esac
  return 0
}

# claude_profile_token <path> — print the token with all whitespace removed
# (setup-token output pasted into a file usually ends in a newline). The
# caller must hand it straight to the child process and nowhere else.
claude_profile_token() {
  tr -d '[:space:]' < "$1" 2>/dev/null
}

# claude_profile_fingerprint <path> — print the first 12 hex characters of the
# sha256 of the token (whitespace removed, as handed to the CLI), or nothing
# when the token file is unusable or no sha256 tool exists. The token travels
# through a pipe only — never an argument (ps) and never a variable here. The
# fingerprint is what ties a recorded limit to a SUBSCRIPTION rather than to a
# profile NAME (issue #452): swap two token files and the names stay, the
# subscriptions move.
claude_profile_fingerprint() {
  local path="${1:-}" fp=""
  [ "$(claude_profile_token_reason "$path")" = "ok" ] || return 0
  if command -v sha256sum >/dev/null 2>&1; then
    fp=$(claude_profile_token "$path" | sha256sum 2>/dev/null)
  elif command -v shasum >/dev/null 2>&1; then
    fp=$(claude_profile_token "$path" | shasum -a 256 2>/dev/null)
  fi
  fp="${fp%% *}"
  fp="${fp:0:12}"
  case "$fp" in
    *[!0-9a-f]*|'') return 0 ;;
  esac
  [ "${#fp}" -eq 12 ] && printf '%s' "$fp"
  return 0
}

# _claude_profile_state_fp <state-file> — print the `fp=` field of a profile
# state line, or nothing (a legacy line, written before #452, has none).
_claude_profile_state_fp() {
  local line w
  line=$(head -n 1 "${1:-}" 2>/dev/null || printf '')
  for w in $line; do
    case "$w" in fp=*) printf '%s' "${w#fp=}"; return 0 ;; esac
  done
  return 0
}

# claude_profile_limit <name> <path> [<now-epoch>] — 0 while the profile is at
# its usage limit, setting CLAUDE_PROFILE_LIMIT_DEADLINE and
# CLAUDE_PROFILE_LIMIT_SOURCE. The ONE reading of a profile's state
# (single-rule): pick, earliest reset and the machine status all ask here.
#
# A limit recorded with a token fingerprint counts only while the profile's
# token still has that fingerprint: a different token is a different
# subscription, and an old limit must neither park a free one nor make a full
# one look free. A mismatch reads as "no limit", sets
# CLAUDE_PROFILE_LIMIT_STALE=1 and logs one line carrying fingerprints only. A
# legacy line without `fp=` is read as before. The kill switch reads as free.
claude_profile_limit() {
  local name="$1" path="$2" now="${3:-$(date +%s)}" f pair d stored cur
  CLAUDE_PROFILE_LIMIT_DEADLINE=0
  CLAUDE_PROFILE_LIMIT_SOURCE=""
  CLAUDE_PROFILE_LIMIT_STALE=0
  usage_limit_enabled || return 1
  f=$(claude_profile_state_file "$name")
  pair=$(deadline_file_read "$f")
  d="${pair%% *}"
  [ "$d" -gt "$now" ] 2>/dev/null || return 1
  stored=$(_claude_profile_state_fp "$f")
  if [ -n "$stored" ]; then
    cur=$(claude_profile_fingerprint "$path")
    if [ "$cur" != "$stored" ]; then
      # An unusable token is reported as such elsewhere; only a READABLE
      # different token is a stale limit worth saying so.
      if [ -n "$cur" ]; then
        CLAUDE_PROFILE_LIMIT_STALE=1
        _claude_profiles_log "stale usage limit for Claude profile '$name' ignored: token fingerprint changed ($stored → $cur)"
      fi
      return 1
    fi
  fi
  CLAUDE_PROFILE_LIMIT_DEADLINE="$d"
  CLAUDE_PROFILE_LIMIT_SOURCE="${pair#* }"
  return 0
}

# claude_profile_pick [<exclude-names>] [<now-epoch>] — print "<name> <path>" of
# the first profile, in configured order, that is not at its limit, has a usable
# token file and is not listed in <exclude-names> (space-separated: the profiles
# this call has already tried, so an unwritable state file cannot loop a step
# forever on the same full profile). 1 when none qualifies.
claude_profile_pick() {
  local exclude=" ${1:-} " now="${2:-$(date +%s)}" name path
  while read -r name path; do
    [ -n "$name" ] || continue
    case "$exclude" in *" $name "*) continue ;; esac
    claude_profile_limit "$name" "$path" "$now" && continue
    claude_profile_token_usable "$name" "$path" || continue
    printf '%s %s' "$name" "$path"
    return 0
  done < <(claude_profiles_list)
  return 1
}

# claude_profile_trip <name> <deadline-epoch> <source> [<token-path>] — mark the
# profile full until <deadline>. With <token-path>, the line carries the token's
# fingerprint (`<deadline> <source> fp=<12hex>`), binding the limit to the
# subscription. Later deadline wins within the SAME fingerprint (or against a
# legacy line, read as the same subscription); a different stored fingerprint is
# REPLACED, because the old subscription's deadline says nothing about this one.
# Without a path, or when no fingerprint can be computed: as before.
claude_profile_trip() {
  local name="$1" d="${2:-0}" src="${3:-}" path="${4:-}" f fp stored pair cur cur_src
  f=$(claude_profile_state_file "$name")
  [ -n "$path" ] && fp=$(claude_profile_fingerprint "$path") || fp=""
  if [ -z "$fp" ]; then
    usage_limit_trip "$f" "$d" "$src"
    return
  fi
  usage_limit_enabled || return 1
  case "$d" in ''|*[!0-9]*) return 1 ;; esac
  stored=$(_claude_profile_state_fp "$f")
  if [ -z "$stored" ] || [ "$stored" = "$fp" ]; then
    pair=$(deadline_file_read "$f")
    cur="${pair%% *}"
    cur_src="${pair#* }"
    if [ "$cur" -ge "$d" ] 2>/dev/null; then
      [ "$stored" = "$fp" ] && return 0
      d="$cur"
      src="${cur_src:-$src}"
    fi
  fi
  deadline_file_write "$f" "$d" "$src fp=$fp" || true
  return 0
}

# claude_profiles_earliest_reset [<now-epoch>] — print "<deadline-epoch> <source>"
# of the profile that frees up first among those at their limit, or nothing when
# none is. This is when the machine-wide gate should lift once all are full.
claude_profiles_earliest_reset() {
  local now="${1:-$(date +%s)}" name path best="" best_src=""
  while read -r name path; do
    [ -n "$name" ] || continue
    claude_profile_limit "$name" "$path" "$now" || continue
    if [ -z "$best" ] || [ "$CLAUDE_PROFILE_LIMIT_DEADLINE" -lt "$best" ]; then
      best="$CLAUDE_PROFILE_LIMIT_DEADLINE"
      best_src="$CLAUDE_PROFILE_LIMIT_SOURCE"
    fi
  done < <(claude_profiles_list 2>/dev/null)
  [ -n "$best" ] && printf '%s %s' "$best" "${best_src:-reset}"
  return 0
}

# ---------- what the poller sees (issue #452) ----------
# RUN_ISSUES_CLAUDE_PROFILES lives in the secrets `env` file, which the pollers
# never read (CLAUDE.md §8). So call_claude PUBLISHES the parsed list — names
# and token PATHS, never a token — next to the machine gate, and the poller
# loads it when its own environment (poller.env) sets no list. The env file
# stays the one source; the published file is its secret-free projection.

# claude_profiles_published_file — path of the published profile list.
claude_profiles_published_file() {
  printf '%s.profiles' "$(usage_limit_state_file)"
}

# claude_profiles_publish — atomically write claude_profiles_list's output to
# the published file (unchanged content is not rewritten). Never fails loudly.
claude_profiles_publish() {
  local f tmp
  f=$(claude_profiles_published_file)
  tmp=$(mktemp "${f}.XXXXXX" 2>/dev/null) || return 1
  if ! CLAUDE_PROFILES_QUIET=1 claude_profiles_list > "$tmp" 2>/dev/null; then
    rm -f "$tmp"; return 1
  fi
  if cmp -s "$tmp" "$f" 2>/dev/null; then
    rm -f "$tmp"; return 0
  fi
  mv -f "$tmp" "$f" 2>/dev/null || { rm -f "$tmp"; return 1; }
  return 0
}

# claude_profiles_unpublish — remove the published list (profiles are off).
claude_profiles_unpublish() {
  rm -f "$(claude_profiles_published_file)" 2>/dev/null
  return 0
}

# claude_profiles_load_published — when RUN_ISSUES_CLAUDE_PROFILES is blank, set
# it (NOT exported — a spawned orchestrator reads its own env file, and a
# caller-set RUN_ISSUES_* would win over it, lib/machine-env.sh) from the
# published file. Parsing and validation stay in claude_profiles_list.
claude_profiles_load_published() {
  claude_profiles_configured && return 0
  local f name path list=""
  f=$(claude_profiles_published_file)
  [ -f "$f" ] || return 0
  while read -r name path; do
    [ -n "$name" ] && [ -n "$path" ] || continue
    list="${list:+$list }$name=$path"
  done < "$f"
  [ -n "$list" ] || return 0
  RUN_ISSUES_CLAUDE_PROFILES="$list"
  export -n RUN_ISSUES_CLAUDE_PROFILES 2>/dev/null || true
  return 0
}

# _claude_profiles_iso <epoch> — UTC ISO 8601, BSD or GNU date.
_claude_profiles_iso() {
  date -u -r "$1" +%FT%TZ 2>/dev/null || date -u -d "@$1" +%FT%TZ 2>/dev/null || printf '%s' "$1"
}

# claude_profiles_machine_status [<now-epoch>] — the machine-wide gate computed
# from the profiles, every time it is asked, so a reset, a swapped token or a
# new token file frees the machine on the next tick with nothing to clear.
# Sets:
#   CLAUDE_PROFILES_FREE      1 when some profile has a usable token and no limit
#   CLAUDE_PROFILES_DEADLINE  earliest profile reset (0 when none is limited)
#   CLAUDE_PROFILES_SUMMARY   "limited=a(until <ISO>),… unusable=b(missing),…
#                             stale-ignored=c" — names, reasons and times only
# Logs nothing (quiet); the caller decides what to report.
claude_profiles_machine_status() {
  local now="${1:-$(date +%s)}" name path reason limited="" unusable="" stale=""
  local CLAUDE_PROFILES_QUIET=1
  CLAUDE_PROFILES_FREE=0
  CLAUDE_PROFILES_DEADLINE=0
  CLAUDE_PROFILES_SUMMARY=""
  while read -r name path; do
    [ -n "$name" ] || continue
    reason=$(claude_profile_token_reason "$path")
    if claude_profile_limit "$name" "$path" "$now"; then
      limited="${limited:+$limited,}$name(until $(_claude_profiles_iso "$CLAUDE_PROFILE_LIMIT_DEADLINE"))"
      if [ "$CLAUDE_PROFILES_DEADLINE" -eq 0 ] || [ "$CLAUDE_PROFILE_LIMIT_DEADLINE" -lt "$CLAUDE_PROFILES_DEADLINE" ]; then
        CLAUDE_PROFILES_DEADLINE="$CLAUDE_PROFILE_LIMIT_DEADLINE"
      fi
    elif [ "$reason" = "ok" ]; then
      CLAUDE_PROFILES_FREE=1
    fi
    [ "$CLAUDE_PROFILE_LIMIT_STALE" = "1" ] && stale="${stale:+$stale,}$name"
    [ "$reason" = "ok" ] || unusable="${unusable:+$unusable,}$name($reason)"
  done < <(claude_profiles_list 2>/dev/null)
  CLAUDE_PROFILES_SUMMARY="limited=${limited:-none} unusable=${unusable:-none}"
  [ -n "$stale" ] && CLAUDE_PROFILES_SUMMARY="$CLAUDE_PROFILES_SUMMARY stale-ignored=$stale"
  return 0
}

# claude_profiles_health_changes <health-file> [<now-epoch>] — print one line per
# profile whose health CHANGED since the previous call (the previous state is
# the one-line <health-file>, rewritten atomically only on a change), so a
# poller ticking every few minutes says it once, not every tick (§5.7):
#   Claude profile '<name>' unusable: <missing|unreadable|empty>
#   Claude profile '<name>' usable again
#   stale usage limit for Claude profile '<name>' ignored: token fingerprint changed
# Names and reasons only — never a path or a token. A profile absent from the
# previous state counts as previously healthy.
claude_profiles_health_changes() {
  local hf="${1:-}" now="${2:-$(date +%s)}" name path reason prev="" cur="" entry old tmp
  local CLAUDE_PROFILES_QUIET=1
  [ -n "$hf" ] || return 1
  prev=" $(head -n 1 "$hf" 2>/dev/null || printf '') "
  while read -r name path; do
    [ -n "$name" ] || continue
    reason=$(claude_profile_token_reason "$path")
    claude_profile_limit "$name" "$path" "$now" || true
    [ "$CLAUDE_PROFILE_LIMIT_STALE" = "1" ] && reason="$reason+stale"
    entry="$name=$reason"
    cur="${cur:+$cur }$entry"
    old="ok"
    case "$prev" in *" $name="*) old="${prev#* "$name"=}"; old="${old%% *}" ;; esac
    [ "$old" = "$reason" ] && continue
    case "${reason%+stale}" in
      ok) case "${old%+stale}" in ok) : ;; *) printf "Claude profile '%s' usable again\n" "$name" ;; esac ;;
      *) [ "${old%+stale}" = "${reason%+stale}" ] || printf "Claude profile '%s' unusable: %s\n" "$name" "${reason%+stale}" ;;
    esac
    case "$reason" in
      *+stale) case "$old" in *+stale) : ;; *) printf "stale usage limit for Claude profile '%s' ignored: token fingerprint changed\n" "$name" ;; esac ;;
    esac
  done < <(claude_profiles_list 2>/dev/null)
  [ "$prev" = " $cur " ] && return 0
  tmp=$(mktemp "${hf}.XXXXXX" 2>/dev/null) || return 0
  if printf '%s\n' "$cur" > "$tmp" 2>/dev/null && mv -f "$tmp" "$hf" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  return 0
}
