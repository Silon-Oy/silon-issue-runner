#!/usr/bin/env bash
# lib/epic-supervise.sh — epic supervision: switch, lock, reversibility table
# (issue #505).
#
# WHY. The epic event log (lib/epic-log.sh) records what happens to an epic but
# never acts. The routine follow-ups a watching human did by hand — close a child
# whose runner PR merged but whose issue stayed open, restart a stalled run, close
# the epic once every child is closed — needed an open session. Supervision makes
# them an epic property: a human adds the `supervised` label (SUPERVISED_LABEL in
# lib/status-github.sh) and the poller does them itself, after the log, in the
# same tick.
#
# Pieces:
#   epic_supervise_after <owner/repo> <epic> <snapshot|null> <timeout-bin>
#       — the entry, called by epic-log.sh's _epic_log_supervise right after the
#       epic's log state was written. Observations are READ from that state
#       (emitted / done / fetch_failed), never derived again (single-rule).
#   epic_supervise_lock / epic_supervise_unlock — one supervisor per epic.
#       mkdir(2) is the atomic take; a lock whose owner process is gone on THIS
#       host is taken over, as is one older than RUN_ISSUES_LOCK_STALE_SECS.
#       The lock root is per machine (RUN_ISSUES_LOCK_ROOT, like lib/locking.sh):
#       two machines' pollers on the same epic do not exclude each other.
#   epic_supervise_label_trusted — the switch is the label PLUS who added it:
#       the newest `labeled` event for the label must be by a human with write
#       access (not a Bot, not the runner's App). Fail-closed: an unread or cut
#       event list means no supervision this tick.
#   _EPIC_SUPERVISE_ACTIONS — THE table of actions, one row each:
#       toimi <TAB> peruttavuus <TAB> condition-fn <TAB> action-fn
#       Later issues add rows here; the driver iterates it unchanged.
#
# Server-state guard: every action needs an observation the log made from a
# successful GitHub read on two consecutive ticks (the log's `emitted`), or — for
# the irreversible epic close — `done_streak >= 2`: two consecutive successful
# reads with every child closed (a read failure resets it). epic_valmis cannot be
# the trigger: the log writes it on the FIRST complete read.
#
# Idempotent retry: a done action is marked in the supervision state (`done`,
# keyed per target) and never repeated; a failed one is retried next tick and
# logged once. State: <epic-log dir>/<owner>__<repo>__<N>.supervise.json, written
# with mktemp + mv -f. An epic that was never supervised has no such file and is
# never touched.
#
# The runner never WRITES the label. Defines functions only; no `set`.

_EPIC_SUPERVISE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
declare -F epic_log_append >/dev/null 2>&1 || . "$_EPIC_SUPERVISE_LIB_DIR/epic-log.sh"
declare -F runner_host >/dev/null 2>&1 || . "$_EPIC_SUPERVISE_LIB_DIR/host.sh"
[ -n "${SUPERVISED_LABEL:-}" ] || . "$_EPIC_SUPERVISE_LIB_DIR/status-github.sh"

# Pages of issue events read for the label check; a full last page means the
# list may be cut, which fails closed.
_EPIC_SUPERVISE_EVENT_PAGES=10
# Restarts of one child's stalled run, across run ids. A run that stalls again
# after this many fresh starts is left for a human.
_EPIC_SUPERVISE_MAX_RESTARTS=2

# toimi <TAB> peruttavuus <TAB> condition <TAB> action. A condition reads the
# context object {log, snap, sup} on stdin and prints one target object per line:
# {key, lapsi?, viesti, tiedot, ...action args}. An action gets
# <owner/repo> <epic> <target-json> <timeout-bin>, returns 0 when done and
# prints the reason when it fails.
_EPIC_SUPERVISE_ACTIONS="sulje_lapsi	peruttava	_epic_supervise_when_close_child	_epic_supervise_close_child
kaynnista_uudelleen	peruttava	_epic_supervise_when_restart	_epic_supervise_restart
sulje_epic	peruuttamaton	_epic_supervise_when_close_epic	_epic_supervise_close_epic"

_epic_supervise_say() {
  printf '%s epic-supervise: %s\n' "$(date -u +%FT%TZ)" "$*" >&2
}

# epic_supervise_state_path <owner/repo> <epic> — the supervision state file.
epic_supervise_state_path() {
  local b
  b="$(_epic_log_base "$1" "$2")" || return 1
  printf '%s.supervise.json' "$b"
}

# ---------------------------------------------------------------------------
# Lock
# ---------------------------------------------------------------------------

# _epic_supervise_lock_dir <owner/repo> <epic>
_epic_supervise_lock_dir() {
  local b
  b="$(_epic_log_base "$1" "$2")" || return 1
  printf '%s/epic-supervise-%s.lock' "${RUN_ISSUES_LOCK_ROOT:-$(default_lock_root)}" "${b##*/}"
}

_epic_supervise_lock_take() {
  local d="$1"
  mkdir "$d" 2>/dev/null || return 1
  printf '%s' "$$" > "$d/pid"
  runner_host > "$d/host"
  date -u +%FT%TZ > "$d/acquired_at"
  return 0
}

# _epic_supervise_lock_dead <dir> — rc 0 when the holder is provably gone: same
# host and its pid no longer runs, or the lock is older than
# RUN_ISSUES_LOCK_STALE_SECS (lib/locking.sh's _lock_mtime, the one mtime rule).
# A foreign host, an unreadable pid or an unreadable mtime is a live holder.
_epic_supervise_lock_dead() {
  local d="$1" host pid mtime stale
  host="$(cat "$d/host" 2>/dev/null)"
  pid="$(cat "$d/pid" 2>/dev/null)"
  if [ -n "$host" ] && [ "$host" = "$(runner_host)" ]; then
    case "$pid" in
      ''|*[!0-9]*) ;;
      *) kill -0 "$pid" 2>/dev/null || return 0 ;;
    esac
  fi
  # locking.sh sets -euo pipefail at its top: read the mtime in a child bash.
  mtime="$(bash -c '. "$1/locking.sh"; _lock_mtime "$2"' _ "$_EPIC_SUPERVISE_LIB_DIR" "$d" 2>/dev/null)" \
    || return 1
  case "$mtime" in ''|*[!0-9]*) return 1 ;; esac
  stale="${RUN_ISSUES_LOCK_STALE_SECS:-86400}"
  case "$stale" in ''|*[!0-9]*) stale=86400 ;; esac
  [ $(( $(date +%s) - mtime )) -gt "$stale" ]
}

# epic_supervise_lock <owner/repo> <epic> — rc 0 taken, 1 held by another.
epic_supervise_lock() {
  local d
  d="$(_epic_supervise_lock_dir "$1" "$2")" || return 1
  mkdir -p "$(dirname "$d")" 2>/dev/null || return 1
  _epic_supervise_lock_take "$d" && return 0
  [ -d "$d" ] || { _epic_supervise_lock_take "$d"; return $?; }
  _epic_supervise_lock_dead "$d" || return 1
  rm -rf "$d"
  _epic_supervise_lock_take "$d"
}

# epic_supervise_unlock <owner/repo> <epic> — removes the lock only when this
# process holds it, so a late unlock never frees a lock another supervisor took.
epic_supervise_unlock() {
  local d
  d="$(_epic_supervise_lock_dir "$1" "$2")" || return 0
  [ "$(cat "$d/pid" 2>/dev/null)" = "$$" ] || return 0
  [ "$(cat "$d/host" 2>/dev/null)" = "$(runner_host)" ] || return 0
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# Switch: who added the label
# ---------------------------------------------------------------------------

# _epic_supervise_label_event <owner/repo> <issue> <timeout-bin> [<label>] — the
# newest `labeled` event for <label> (default SUPERVISED_LABEL) as
# "<id>\t<login>\t<actor-type>", or "none". rc 1 when the events could not be
# read or the list may be cut. lib/critical-deploy.sh reads its deploy label's
# adder through this too, so the label-adder rule exists once.
_epic_supervise_label_event() {
  local or="$1" n="$2" tb="$3" label="${4:-$SUPERVISED_LABEL}"
  # external-timeout: one paged REST read, bounded as a whole.
  "$tb" --kill-after=5 60 bash -c '
      declare -F gha_with_token >/dev/null 2>&1 || . "$1/github-app-auth.sh"
      . "$1/runner-pr.sh"
      t=$(mktemp -d "${TMPDIR:-/tmp}/epic-supervise-ev.XXXXXX") || exit 1
      runner_rest_list gha_gh "repos/$2/issues/$3/events" false "$5" "$t/ev.json" "$t/ev.err"
      rc=$?
      if [ "$rc" -ne 0 ]; then rm -rf "$t"; exit 1; fi
      jq -r --arg l "$4" "[.[] | select(.event == \"labeled\" and (.label.name // \"\") == \$l)]
        | last
        | if . == null then \"none\"
          else \"\(.id)\t\(.actor.login // \"\")\t\(.actor.type // \"\")\" end" "$t/ev.json"
      rc=$?
      rm -rf "$t"
      exit "$rc"' _ "$_EPIC_SUPERVISE_LIB_DIR" "$or" "$n" "$label" \
      "$_EPIC_SUPERVISE_EVENT_PAGES" 2>/dev/null </dev/null
}

# _epic_supervise_actor_verdict <owner/repo> <login> <actor-type> <timeout-bin>
# — "allow" (human with admin/maintain/write), "deny", or "unknown" (the
# permission could not be read). The permission rule is lib/issue.sh's
# issue_author_can_write; the runner's App login is lib/issue.sh's
# _issue_app_login — the same trust rule the comment filter uses.
_epic_supervise_actor_verdict() {
  local or="$1" login="$2" type="$3" tb="$4" ans
  case "$type" in Bot) printf 'deny'; return 0 ;; esac
  case "$login" in
    ""|-*|*[!A-Za-z0-9-]*) printf 'deny'; return 0 ;;
  esac
  ans="$("$tb" --kill-after=5 30 bash -c '
      declare -F gha_with_token >/dev/null 2>&1 || . "$1/github-app-auth.sh"
      . "$1/issue.sh"
      set +e
      c=$(mktemp "${TMPDIR:-/tmp}/epic-supervise-trust.XXXXXX") || exit 1
      app=$(_issue_app_login "${TMPDIR:-/tmp}" origin "$c" "$2")
      if [ -n "$app" ] && [ "$3" = "$app" ]; then echo deny
      elif issue_author_can_write "$3" "${TMPDIR:-/tmp}" origin "$c" "$2" 2>/dev/null; then echo allow
      elif [ "$(_issue_trust_cache_get "$c" "$3")" = deny ]; then echo deny
      else echo unknown; fi
      rm -f "$c"' _ "$_EPIC_SUPERVISE_LIB_DIR" "$or" "$login" 2>/dev/null </dev/null)"
  case "$ans" in allow|deny) printf '%s' "$ans" ;; *) printf 'unknown' ;; esac
}

# epic_supervise_is_supervised <owner/repo> <epic> <timeout-bin> <labels-csv> [<cache-file>]
# The READ-ONLY form of the switch (issue #512), for a caller outside the
# supervisor (pr-watch.sh's merge gates): the same rule as
# epic_supervise_label_trusted — the label plus a trusted newest adder, through
# the same _epic_supervise_label_event / _epic_supervise_actor_verdict — but it
# writes neither the epic log nor the supervision state.
#   rc 0 supervised; rc 1 not (no label, no label event, untrusted adder);
#   rc 2 could not be decided (events or permission unreadable).
# <labels-csv> is the epic's label set the caller already read (no second read
# when the label is absent). <cache-file> keeps "<event-id>\t<verdict>" so the
# permission is read once per label addition; only allow/deny are kept.
epic_supervise_is_supervised() {
  local or="$1" n="$2" tb="$3" labels="${4:-}" cache="${5:-}" ev id login type verdict=""
  case ",$labels," in *",$SUPERVISED_LABEL,"*) ;; *) return 1 ;; esac
  ev="$(_epic_supervise_label_event "$or" "$n" "$tb")" || return 2
  [ "$ev" = "none" ] && return 1
  IFS=$'\t' read -r id login type <<<"$ev"
  if [ -n "$cache" ] && [ -f "$cache" ]; then
    verdict="$(awk -F'\t' -v id="$id" '$1 == id { print $2; exit }' "$cache" 2>/dev/null)"
  fi
  if [ -z "$verdict" ]; then
    verdict="$(_epic_supervise_actor_verdict "$or" "$login" "$type" "$tb")"
    if [ -n "$cache" ] && [ "$verdict" != "unknown" ]; then
      local tmp
      tmp="$(mktemp "$cache.XXXXXX" 2>/dev/null)" \
        && printf '%s\t%s\n' "$id" "$verdict" > "$tmp" && mv -f "$tmp" "$cache" \
        || rm -f "${tmp:-}"
    fi
  fi
  case "$verdict" in
    allow) return 0 ;;
    deny) return 1 ;;
    *) return 2 ;;
  esac
}

# epic_supervise_label_trusted <owner/repo> <epic> <timeout-bin> <state-json>
# Prints the updated state on stdout; rc 0 when the label's newest adder is
# trusted. The verdict is cached per event id in .trust, so the permission is
# read once per label addition, not per tick; only definitive verdicts are kept.
# Untrusted logs ONE valvonta_ei_kaytossa per cause (.ei_kaytossa) to the epic log.
epic_supervise_label_trusted() {
  local or="$1" n="$2" tb="$3" ss="$4" ev id login type verdict cause syy
  if ev="$(_epic_supervise_label_event "$or" "$n" "$tb")"; then
    if [ "$ev" = "none" ]; then
      cause="none"; syy="labelin lisäystapahtumaa ei löytynyt"
    else
      IFS=$'\t' read -r id login type <<<"$ev"
      verdict="$(jq -r --arg id "$id" 'if (.trust.event_id // "") == $id then .trust.verdict else "" end' <<<"$ss")"
      if [ -z "$verdict" ]; then
        verdict="$(_epic_supervise_actor_verdict "$or" "$login" "$type" "$tb")"
        if [ "$verdict" != "unknown" ]; then
          ss="$(jq -c --arg id "$id" --arg v "$verdict" '.trust = {event_id: $id, verdict: $v}' <<<"$ss")"
        fi
      fi
      case "$verdict" in
        allow)
          printf '%s' "$(jq -c 'del(.ei_kaytossa)' <<<"$ss")"
          return 0 ;;
        deny) cause="deny:$id"; syy="labelin lisääjällä @$login ei ole kirjoitusoikeutta tai se on botti" ;;
        *) cause="unknown:$id"; syy="labelin lisääjän @$login oikeuksia ei voitu lukea" ;;
      esac
    fi
  else
    cause="read"; syy="epicin tapahtumia ei voitu lukea"
  fi
  if [ "$(jq -r '.ei_kaytossa // ""' <<<"$ss")" != "$cause" ]; then
    epic_log_append "$or" "$n" "$(jq -nc --arg s "$syy" --arg l "$SUPERVISED_LABEL" '
      {laji: "valvonta_ei_kaytossa", luokka: "huomio",
       viesti: "Valvonta ei toimi: \($s)", tiedot: {syy: $s, label: $l}}')" || true
    ss="$(jq -c --arg c "$cause" '.ei_kaytossa = $c' <<<"$ss")"
  fi
  printf '%s' "$ss"
  return 1
}

# ---------------------------------------------------------------------------
# Action table rows
# ---------------------------------------------------------------------------

# sulje_lapsi — the log saw the child's runner PR merged and its issue open on
# two consecutive ticks (emitted mergetty_issue_auki); pr_url comes from the
# runner's own run record, so the PR is a runner PR.
_epic_supervise_when_close_child() {
  jq -c '.log as $l | select($l.fetch_failed == false)
    | ($l.children // [])[] | "\(.repo)#\(.number)" as $k
    | select(.state == "open" and (.run.pr_url // "") != ""
             and (($l.emitted // {})["mergetty_issue_auki|\($k)"] == true))
    | {key: "sulje_lapsi|\($k)", lapsi: .number, repo: .repo, pr_url: .run.pr_url,
       viesti: "Valvonta sulki lapsen #\(.number): runner-PR mergetty, issue jäi auki",
       tiedot: {lapsi_repo: .repo, pr_url: .run.pr_url}}' 2>/dev/null
}

_epic_supervise_close_child() {
  local t="$3" tb="$4" repo num pr text
  repo="$(jq -r '.repo' <<<"$t")"; num="$(jq -r '.lapsi' <<<"$t")"; pr="$(jq -r '.pr_url' <<<"$t")"
  text="Epicin valvonta sulki tämän issuen: sen runner-PR $pr on mergetty, mutta issue jäi auki. Toimi on peruttava: avaa issue uudelleen, jos työ on kesken."
  _epic_supervise_close_issue "$repo" "$num" "$text" "$tb"
}

# kaynnista_uudelleen — the log saw the child's run stuck on two consecutive
# ticks and the run is blocked by the poller's stall detection (stalled_in_*).
# Other blocked reasons are a human's to answer; timed_out / usage_limited runs
# the poller restarts itself. Only a run of THIS machine, once per run id, at
# most _EPIC_SUPERVISE_MAX_RESTARTS times per child.
_epic_supervise_when_restart() {
  jq -c --argjson max "$_EPIC_SUPERVISE_MAX_RESTARTS" '
    .log as $l | (.snap.supervise_runs // {}) as $ext | ((.sup.done // {}) | keys) as $done
    | select($l.fetch_failed == false)
    | ($l.children // [])[] | "\(.repo)#\(.number)" as $k | $ext[$k] as $x
    | select(.state == "open" and (.run.status // "") == "blocked"
             and (($l.emitted // {})["ajo_jumissa|\($k)"] == true)
             and $x != null and $x.is_local == true
             and (($x.blocked_reason // "") | startswith("stalled_in_"))
             and ($x.run_id // "") != "" and ($x.repo_path // "") != "")
    | ([$done[] | select(startswith("kaynnista_uudelleen|\($k)|"))] | length) as $prior
    | select($prior < $max)
    | {key: "kaynnista_uudelleen|\($k)|\($x.run_id)", lapsi: .number, repo: .repo,
       repo_path: $x.repo_path, remote: ($x.remote // "origin"), run_id: $x.run_id,
       viesti: "Valvonta käynnisti lapsen #\(.number) pysähtyneen ajon uudelleen (\($x.blocked_reason))",
       tiedot: {lapsi_repo: .repo, run_id: $x.run_id, syy: $x.blocked_reason,
                uudelleenkaynnistys: ($prior + 1)}}' 2>/dev/null
}

# The poller's own retry path for a blocked run (scan_blocked_answered):
# cleanup-run.sh tears the run down without closing the issue, and normal pickup
# starts a fresh run. Test injection: RUN_ISSUES_EPIC_SUPERVISE_CLEANUP_CMD.
_epic_supervise_restart() {
  local t="$3" tb="$4" path num remote cmd rc
  path="$(jq -r '.repo_path' <<<"$t")"; num="$(jq -r '.lapsi' <<<"$t")"
  remote="$(jq -r '.remote' <<<"$t")"
  if [ ! -d "$path" ]; then
    printf 'repo puuttuu tältä koneelta: %s' "$path"
    return 1
  fi
  cmd="${RUN_ISSUES_EPIC_SUPERVISE_CLEANUP_CMD:-$_EPIC_SUPERVISE_LIB_DIR/../cleanup-run.sh}"
  # external-timeout: the teardown is bounded like every other call here.
  "$tb" --kill-after=10 300 "$cmd" --repo "$path" --issue "$num" --remote "$remote" --yes \
    >/dev/null 2>&1 </dev/null
  rc=$?
  [ "$rc" -eq 0 ] && return 0
  printf 'cleanup-run.sh päättyi koodiin %s' "$rc"
  return 1
}

# sulje_epic — irreversible, so it needs two consecutive successful reads with
# every child closed (done_streak), not the log's first-sight epic_valmis.
_epic_supervise_when_close_epic() {
  jq -c 'select(.log.fetch_failed == false and .log.done == true
                and (.sup.done_streak // 0) >= 2)
    | (.log.children | length) as $c
    | {key: "sulje_epic",
       viesti: "Valvonta sulki epicin: kaikki \($c) lasta suljettu kahdella peräkkäisellä kierroksella",
       tiedot: {lapsia: $c, kierroksia: .sup.done_streak}}' 2>/dev/null
}

_epic_supervise_close_epic() {
  local or="$1" n="$2" t="$3" tb="$4" c text
  c="$(jq -r '.tiedot.lapsia' <<<"$t")"
  text="Epicin valvonta sulki epicin: kaikki $c alaissuetta olivat kiinni kahdella peräkkäisellä valvontakierroksella."
  _epic_supervise_close_issue "$or" "$n" "$text" "$tb"
}

# _epic_supervise_close_issue <owner/repo> <n> <text> <timeout-bin> — the close
# write is lib/issue.sh's close_issue_completed (lib/issue.sh sets -euo pipefail,
# so it runs in a child bash, bounded by the timeout).
_epic_supervise_close_issue() {
  local or="$1" n="$2" text="$3" tb="$4" err
  err="$("$tb" --kill-after=5 60 bash -c '
      declare -F gha_with_token >/dev/null 2>&1 || . "$1/github-app-auth.sh"
      . "$1/issue.sh"
      set +e
      close_issue_completed "${TMPDIR:-/tmp}" "$3" "$4" "$2" origin >/dev/null' \
      _ "$_EPIC_SUPERVISE_LIB_DIR" "$or" "$n" "$text" 2>&1 </dev/null)" && return 0
  printf 'sulku epäonnistui: %s' "$(printf '%s' "$err" | tail -n 1 | cut -c1-200)"
  return 1
}

# ---------------------------------------------------------------------------
# Driver
# ---------------------------------------------------------------------------

# _epic_supervise_run_actions <owner/repo> <epic> <ctx-json> <state-json> <tb>
# Iterate the table; print the updated state.
_epic_supervise_run_actions() {
  local or="$1" n="$2" ctx="$3" ss="$4" tb="$5"
  local toimi pr when act targets t key out ev
  while IFS=$'\t' read -r toimi pr when act; do
    [ -n "$toimi" ] || continue
    ctx="$(jq -c --argjson s "$ss" '.sup = $s' <<<"$ctx")"
    targets="$("$when" <<<"$ctx")"
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      key="$(jq -r '.key' <<<"$t")"
      [ "$(jq -r --arg k "$key" '(.done // {})[$k] // false' <<<"$ss")" = "true" ] && continue
      if out="$("$act" "$or" "$n" "$t" "$tb")"; then
        ev="$(jq -c --arg toimi "$toimi" --arg pr "$pr" '
          {laji: "valvonta_\($toimi)", luokka: "eteneminen", viesti: .viesti,
           tiedot: ((.tiedot // {}) + {toimi: $toimi, peruttavuus: $pr})}
          + (if (.lapsi | type) == "number" then {lapsi: .lapsi} else {} end)' <<<"$t")"
        epic_log_append "$or" "$n" "$ev" || true
        ss="$(jq -c --arg k "$key" '.done[$k] = true | del(.failed[$k])' <<<"$ss")"
        _epic_supervise_say "$or#$n $toimi ($pr) done: $key"
      else
        _epic_supervise_say "$or#$n $toimi ($pr) failed: $key — $out"
        if [ "$(jq -r --arg k "$key" '(.failed // {})[$k] // false' <<<"$ss")" != "true" ]; then
          ev="$(jq -c --arg toimi "$toimi" --arg pr "$pr" --arg syy "$out" '
            {laji: "valvonta_toimi_epaonnistui", luokka: "huomio",
             viesti: "Valvonnan toimi \($toimi) epäonnistui: \($syy)",
             tiedot: ((.tiedot // {}) + {toimi: $toimi, peruttavuus: $pr, syy: $syy})}
            + (if (.lapsi | type) == "number" then {lapsi: .lapsi} else {} end)' <<<"$t")"
          epic_log_append "$or" "$n" "$ev" || true
          ss="$(jq -c --arg k "$key" '.failed[$k] = true' <<<"$ss")"
        fi
      fi
    done <<EOF
$targets
EOF
  done <<EOF
$_EPIC_SUPERVISE_ACTIONS
EOF
  printf '%s' "$ss"
}

# epic_supervise_after <owner/repo> <epic> <snapshot-json|null> <timeout-bin>
epic_supervise_after() {
  local or="$1" n="$2" snap="${3:-null}" tb="$4" sp ss new ls ctx
  sp="$(epic_supervise_state_path "$or" "$n")" || return 0
  ss='{"v":1}'
  if [ -s "$sp" ] && jq -e 'type == "object"' "$sp" >/dev/null 2>&1; then
    ss="$(jq -c . "$sp")"
  fi
  [ -n "$snap" ] || snap="null"
  if ! jq -e '.supervised == true' >/dev/null 2>&1 <<<"$snap"; then
    # A read failure, or the label is gone: no action, and the irreversible
    # close starts counting from zero again. Never-supervised epics have no file.
    [ -f "$sp" ] || return 0
    new="$(jq -c '.done_streak = 0' <<<"$ss")"
    [ "$new" = "$ss" ] || _epic_log_write_state "$sp" "$new" || true
    return 0
  fi
  if ! epic_supervise_lock "$or" "$n"; then
    _epic_supervise_say "$or#$n skipped — another supervisor holds the lock"
    return 0
  fi
  ls="null"
  local lsf
  lsf="$(epic_log_state_path "$or" "$n")"
  if [ -s "$lsf" ] && jq -e 'type == "object"' "$lsf" >/dev/null 2>&1; then
    ls="$(jq -c . "$lsf")"
  fi
  # done_streak: consecutive successful reads with every child closed.
  ss="$(jq -c --argjson l "$ls" '
    .done_streak = (if ($l | type) == "object" and $l.fetch_failed == false and $l.done == true
                    then (.done_streak // 0) + 1 else 0 end)' <<<"$ss")"
  if new="$(epic_supervise_label_trusted "$or" "$n" "$tb" "$ss")"; then
    ss="$new"
    if [ "$ls" != "null" ]; then
      ctx="$(jq -nc --argjson l "$ls" --argjson s "$snap" '{log: $l, snap: $s}')"
      ss="$(_epic_supervise_run_actions "$or" "$n" "$ctx" "$ss" "$tb")"
    fi
  else
    [ -n "$new" ] && ss="$new"
  fi
  _epic_log_write_state "$sp" "$ss" \
    || _epic_supervise_say "$or#$n could not write the supervision state"
  epic_supervise_unlock "$or" "$n"
  return 0
}
