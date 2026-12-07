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
# same tick. Issue #541 added the fix of a held child PR (korjaa_pidatetty_pr):
# the findings of a merge-gate or CI hold are fixed in the PR's branch through
# pr-watch.sh --supervise-fix, within RUN_ISSUES_SUPERVISE_FIX_ROUNDS rounds per PR.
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
#       Later issues add rows here; the driver iterates it unchanged. A row
#       whose condition and action are `-` is an action another path triggers
#       (vie_tuotantoon: pr-watch's lib/critical-deploy.sh, bound to a merge);
#       the driver skips it, but its class is still read from this table.
#   epic_supervise_action_class <toimi> — the row's reversibility class.
#   epic_supervise_classes — every class in the table, as a sorted JSON array
#       (the report's class set: lib/epic-report.sh).
#
# Server-state guard: every action needs an observation the log made from a
# successful GitHub read on two consecutive ticks (the log's `emitted`), or — for
# the irreversible epic close — `done_streak >= 2`: two consecutive successful
# reads with every child closed (a read failure resets it). epic_valmis cannot be
# the trigger: the log writes it on the FIRST complete read. The streak alone is
# not enough (#527): the epic's final review must also have met the criteria for
# the CURRENT child set with no epic-attention on the epic. That is lib/epic.sh's
# epic_review_close_ready — the same gate epic-review.sh --close-on-met asks —
# on the epic read from GitHub (bounded, in a child bash) only while the streak
# holds, so the extra read follows waiting work, not history (CLAUDE.md §5.4).
# While the gate says no, ONE event per gate state is logged
# (valvonta_odottaa_katselmusta / valvonta_katselmus_loydoksia /
# valvonta_katselmus_kierrokset_taynna, remembered in the state's `close_wait`);
# an unreadable epic logs nothing (CLAUDE.md §5.7). A `stale` gate whose round
# state (epic_review_round_state, same epic JSON) is at the round cap becomes
# `capped` (#540): no new round can prove the changed child set, so the wait is
# a `huomio` the notifier sends instead of a silent `eteneminen`.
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
# pr_supervise_fixable_reason & co (issue #541): the ONE allowlist of fixable
# hold reasons, shared with pr-watch.sh --supervise-fix. Functions only.
declare -F pr_supervise_fixable_reason >/dev/null 2>&1 || . "$_EPIC_SUPERVISE_LIB_DIR/pr-watch-lib.sh"

# Pages of issue events read for the label check; a full last page means the
# list may be cut, which fails closed.
_EPIC_SUPERVISE_EVENT_PAGES=10
# Restarts of one child's stalled run, across run ids. A run that stalls again
# after this many fresh starts is left for a human.
_EPIC_SUPERVISE_MAX_RESTARTS=2

# _epic_supervise_fix_rounds — fix rounds per held PR (korjaa_pidatetty_pr,
# issue #541): RUN_ISSUES_SUPERVISE_FIX_ROUNDS, default 3, read at call time so
# poller.env sourced after this library still counts. Non-numeric => 3.
_epic_supervise_fix_rounds() {
  local r="${RUN_ISSUES_SUPERVISE_FIX_ROUNDS:-3}"
  case "$r" in ''|*[!0-9]*) r=3 ;; esac
  printf '%s' "$r"
}

# toimi <TAB> peruttavuus <TAB> condition <TAB> action. A condition reads the
# context object {log, snap, sup, gate, fix, fix_cap} on stdin and prints one
# target object per line: {key, lapsi?, viesti, tiedot, ...action args}. An
# action gets <owner/repo> <epic> <target-json> <timeout-bin> and returns
#   0 done — it may print a JSON object {luokka?, viesti?, tiedot?} that refines
#     the logged event (tiedot merged, luokka / viesti replaced);
#   1 failed — it prints the reason; logged once, retried next tick;
#   2 nothing to do after all (a fresh read found no work) — not done, not
#     failed, nothing logged.
# `-` in both: triggered elsewhere, never by the driver (see the header).
_EPIC_SUPERVISE_ACTIONS="sulje_lapsi	peruttava	_epic_supervise_when_close_child	_epic_supervise_close_child
kaynnista_uudelleen	peruttava	_epic_supervise_when_restart	_epic_supervise_restart
korjaa_pidatetty_pr	peruttava	_epic_supervise_when_fix_held_pr	_epic_supervise_fix_held_pr
sulje_epic	peruuttamaton	_epic_supervise_when_close_epic	_epic_supervise_close_epic
vie_tuotantoon	peruuttamaton	-	-"

# epic_supervise_action_class <toimi> — print the action's reversibility class;
# rc 1 for an action the table does not name.
epic_supervise_action_class() {
  local toimi pr rest
  while IFS=$'\t' read -r toimi pr rest; do
    [ "$toimi" = "$1" ] && [ -n "$pr" ] && { printf '%s' "$pr"; return 0; }
  done <<EOF
$_EPIC_SUPERVISE_ACTIONS
EOF
  return 1
}

# epic_supervise_classes — the table's distinct classes as a sorted JSON array.
epic_supervise_classes() {
  printf '%s\n' "$_EPIC_SUPERVISE_ACTIONS" | cut -f2 | jq -R -s -c 'split("\n") | map(select(. != "")) | unique'
}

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

# korjaa_pidatetty_pr (issue #541) — a merge gate or the CI path held an open
# child's runner PR for a reason a fix agent can address
# (pr_supervise_fixable_reason, the allowlist; everything else stays with a
# human). The supervisor fixes the hold's findings in the PR's branch, pushes a
# new head and removes needs-human; the merge gates review the new head as
# usual, so nothing is merged here and the action is reversible.
#
# Which holds wait (`.fix` of the context, _epic_supervise_fix_pending): a run of
# THIS machine whose finalised blocked_reason is fixable and whose state.jsonl
# tail names a pr_held event with a fixable reason on a head that carries no
# supervised-fix marker yet. That is a LOCAL read; whether the hold is still in
# force (PR open, needs-human on it, the newest hold marker fixable and on the
# current head) is read from GitHub by pr-watch.sh --supervise-fix before
# anything is written (server-state guard).
#
# Rounds: at most _epic_supervise_fix_rounds per PR, counted from the done keys
# `korjaa_pidatetty_pr|<repo>#<n>|pr<P>|<head>` — per PR, not per head, because
# every new head of epic #501's children brought a new finding. The head in the
# key means a head is never fixed twice (idempotent-retry; pr-watch's marker
# covers a round that crashed before the key was written). A spent round (no
# fix, a diverged worktree) is still a round. When the rounds are spent and a
# fresh hold waits, _epic_supervise_note_fix_cap logs ONE huomio per PR and
# needs-human stays.

# _epic_supervise_fix_pending <snapshot-json> — print {"<repo>#<n>": {pr, pr_url,
# reason, head, run_id, repo_path}} for the open children with a waiting
# fixable hold (see above). Reads only the local run-dirs of those children.
_epic_supervise_fix_pending() {
  local snap="$1" rows k url rid rp br reason pr hold rd out='{}'
  rows="$(jq -r '. as $s | ($s.supervise_runs // {}) as $ext
    | ($s.children // [])[] | "\(.repo)#\(.number)" as $k | $ext[$k] as $x
    | select(.state == "open" and (.run.pr_url // "") != "" and $x != null
             and $x.is_local == true and ($x.run_id // "") != ""
             and ($x.repo_path // "") != "" and ($x.blocked_reason // "") != "")
    | [$k, .run.pr_url, $x.run_id, $x.repo_path, $x.blocked_reason] | @tsv' <<<"$snap" 2>/dev/null)"
  while IFS=$'\t' read -r k url rid rp br; do
    [ -n "$k" ] || continue
    case "$rid" in */*|.*) continue ;; esac
    reason="$(pr_supervise_reason_from_blocked "$br")"
    pr_supervise_fixable_reason "$reason" || continue
    pr="$(printf '%s' "$url" | sed -nE 's#^https?://[^/]+/[^/]+/[^/]+/pull/([0-9]+)([/?#].*)?$#\1#p')"
    [ -n "$pr" ] || continue
    rd="$rp/.claude/run-issues/$rid"
    hold="$(pr_supervise_pending_hold "$rd" "$pr")" || continue
    out="$(jq -c --arg k "$k" --argjson pr "$pr" --arg url "$url" --arg r "${hold%% *}" \
      --arg h "${hold#* }" --arg rid "$rid" --arg rp "$rp" \
      '.[$k] = {pr: $pr, pr_url: $url, reason: $r, head: $h, run_id: $rid, repo_path: $rp}' <<<"$out")"
  done <<EOF
$rows
EOF
  printf '%s' "$out"
}

_epic_supervise_when_fix_held_pr() {
  jq -c '.log as $l | (.fix // {}) as $fix | (.fix_cap // 0) as $cap
    | ((.sup.done // {}) | keys) as $done
    | select($l.fetch_failed == false)
    | ($l.children // [])[] | "\(.repo)#\(.number)" as $k | $fix[$k] as $f
    | select(.state == "open" and $f != null)
    | "korjaa_pidatetty_pr|\($k)|pr\($f.pr)|" as $pfx
    | ([$done[] | select(startswith($pfx))] | length) as $prior
    | select($prior < $cap)
    | {key: "\($pfx)\($f.head)", lapsi: .number, repo: .repo, repo_path: $f.repo_path,
       run_id: $f.run_id, pr: $f.pr, head: $f.head, kierros: ($prior + 1), katto: $cap,
       viesti: "Valvonta korjasi lapsen #\(.number) pidätetyn PR:n (kierros \($prior + 1)/\($cap), \($f.reason))",
       tiedot: {lapsi_repo: .repo, pr_url: $f.pr_url, syy: $f.reason,
                kierros: ($prior + 1), katto: $cap, vanha_head: $f.head}}' 2>/dev/null
}

# The round itself is pr-watch.sh --supervise-fix, which owns every primitive it
# needs; it prints one `SUPERVISE_FIX_RESULT: {…}` line. Its exit code decides:
# 0 fixed and pushed; 12 a spent round / 13 held on a diverged worktree (done:
# the round counts, logged as huomio); 11 nothing to fix after all (rc 2); any
# other (lock race, a transient read, the timeout) is a failure retried next
# tick. Test injection: RUN_ISSUES_EPIC_SUPERVISE_FIX_CMD.
_epic_supervise_fix_held_pr() {
  local t="$3" tb="$4" path rid pr head k c n cmd secs rc out res rd errlog x
  path="$(jq -r '.repo_path' <<<"$t")"; rid="$(jq -r '.run_id' <<<"$t")"
  pr="$(jq -r '.pr' <<<"$t")"; head="$(jq -r '.head' <<<"$t")"
  k="$(jq -r '.kierros' <<<"$t")"; c="$(jq -r '.katto' <<<"$t")"; n="$(jq -r '.lapsi' <<<"$t")"
  if [ ! -d "$path" ]; then
    printf 'repo puuttuu tältä koneelta: %s' "$path"
    return 1
  fi
  # Per-tick budget (_EPIC_SUPERVISE_FIX_LEFT): a round already spent this tick
  # defers this one to the next tick — neither done nor failed (rc 2).
  if [ -n "${_EPIC_SUPERVISE_FIX_SPENT:-}" ] && [ -s "$_EPIC_SUPERVISE_FIX_SPENT" ]; then
    _epic_supervise_say "korjaa_pidatetty_pr: PR #$pr — deferred, this tick's fix round is spent"
    return 2
  fi
  cmd="${RUN_ISSUES_EPIC_SUPERVISE_FIX_CMD:-$_EPIC_SUPERVISE_LIB_DIR/../pr-watch.sh}"
  # external-timeout: the longest fix budget pr-watch may spend, plus the reads,
  # the sync and the push around it.
  secs=0
  for x in "${PR_WATCH_REVIEW_FIX_TIMEOUT:-1800}" "${PR_WATCH_SEMANTIC_FIX_TIMEOUT:-1800}" \
           "${PR_WATCH_CI_REPAIR_TIMEOUT:-1800}"; do
    case "$x" in ''|*[!0-9]*) x=1800 ;; esac
    [ "$x" -gt "$secs" ] && secs="$x"
  done
  secs=$((secs + 300))
  rd="$path/.claude/run-issues/$rid"
  errlog="$rd/supervise-fix.log"; [ -d "$rd" ] || errlog=/dev/null
  out="$("$tb" --kill-after=30 "$secs" "$cmd" --supervise-fix --run "$rid" --head "$head" \
    --round "$k" --cap "$c" "$path" "$pr" 2>>"$errlog" </dev/null)"
  rc=$?
  # Only a round that found nothing to fix (rc 11, reads only) leaves the budget.
  if [ "$rc" -ne 11 ] && [ -n "${_EPIC_SUPERVISE_FIX_SPENT:-}" ]; then
    printf 'spent\n' > "$_EPIC_SUPERVISE_FIX_SPENT" 2>/dev/null || true
  fi
  res="$(printf '%s\n' "$out" | sed -n 's/^SUPERVISE_FIX_RESULT: //p' | tail -n 1)"
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$res" || res='{}'
  case "$rc" in
    0)
      jq -c '{luokka: (if .label_poistettu == false then "huomio" else "eteneminen" end),
              tiedot: ({tulos: "korjattu"} + (if .uusi_head then {uusi_head} else {} end)
                       + (if .label_poistettu == false then {label_poistettu: false} else {} end))}' <<<"$res"
      return 0 ;;
    12|13)
      jq -c --arg n "$n" --arg k "$k" --arg c "$c" --argjson rc "$rc" '
        (if $rc == 13 then "pidatetty_erkaantunut" else "ei_korjattu" end) as $t
        | {luokka: "huomio",
           viesti: "Valvonnan korjauskierros \($k)/\($c) ei korjannut lapsen #\($n) PR:ää: \(.selitys // "syy ei tiedossa"); needs-human jää",
           tiedot: {tulos: $t, selitys: (.selitys // "")}}' <<<"$res"
      return 0 ;;
    11)
      _epic_supervise_say "korjaa_pidatetty_pr: PR #$pr — ei korjattavaa: $(jq -r '.selitys // ""' <<<"$res")"
      return 2 ;;
  esac
  printf 'pr-watch --supervise-fix päättyi koodiin %s%s' "$rc" \
    "$(jq -r 'if .selitys then ": \(.selitys)" else "" end' <<<"$res")"
  return 1
}

# _epic_supervise_note_fix_cap <owner/repo> <epic> <ctx-json> <state-json> — for
# each waiting fixable hold whose PR has spent every round, log ONE huomio
# (valvonta_korjauskatto_taynna, remembered per PR in `fix_cap_noted`) and print
# the updated state. A head the driver just fixed this tick is not a waiting
# hold. The event names no peruttavuus: it is a note, not an action, so the
# epic report does not count it among the actions.
_epic_supervise_note_fix_cap() {
  local or="$1" n="$2" ctx="$3" ss="$4" evs ev nk
  evs="$(jq -c --argjson s "$ss" '(.fix // {}) as $fix | (.fix_cap // 0) as $cap
    | (($s.done // {}) | keys) as $done | ($s.fix_cap_noted // {}) as $noted
    | $fix | to_entries[] | .key as $k | .value as $f
    | "korjaa_pidatetty_pr|\($k)|pr\($f.pr)|" as $pfx
    | ([$done[] | select(startswith($pfx))] | length) as $prior
    | select($prior >= $cap and (($done | index(["\($pfx)\($f.head)"])) == null)
             and ($noted["\($k)|pr\($f.pr)"] != true))
    | ($k | split("#")) as $kk
    | {nk: "\($k)|pr\($f.pr)",
       ev: {laji: "valvonta_korjauskatto_taynna", luokka: "huomio", lapsi: ($kk[1] | tonumber),
            viesti: "Lapsen #\($kk[1]) PR on pidätetty taas (\($f.reason)), mutta valvonnan korjauskierrokset (\($prior)/\($cap)) on käytetty: needs-human jää ihmiselle",
            tiedot: {lapsi_repo: $kk[0], pr_url: $f.pr_url, syy: $f.reason,
                     kierroksia: $prior, katto: $cap}}}' <<<"$ctx" 2>/dev/null)"
  while IFS= read -r ev; do
    [ -n "$ev" ] || continue
    nk="$(jq -r '.nk' <<<"$ev")"
    epic_log_append "$or" "$n" "$(jq -c '.ev' <<<"$ev")" || true
    ss="$(jq -c --arg k "$nk" '.fix_cap_noted[$k] = true' <<<"$ss")"
    _epic_supervise_say "$or#$n fix rounds spent: $nk"
  done <<EOF
$evs
EOF
  printf '%s' "$ss"
}

# sulje_epic — irreversible, so it needs two consecutive successful reads with
# every child closed (done_streak), not the log's first-sight epic_valmis, AND
# the close gate (`.gate`, filled by epic_supervise_after) saying `ready`: THE
# close rule (epic_auto_close_decision, lib/epic-close.sh, issue #546) said
# `close` with condition `.gate.ehto` (a / b / c).
_epic_supervise_when_close_epic() {
  jq -c 'select(.log.fetch_failed == false and .log.done == true
                and (.sup.done_streak // 0) >= 2
                and (.gate.state // "") == "ready")
    | (.log.children | length) as $c | (.gate.ehto // "a") as $e
    | {key: "sulje_epic",
       viesti: ({a: "Valvonta sulki epicin (ehto a): kaikki \($c) lasta suljettu ja loppukatselmus (kierros \(.gate.round)) totesi kriteerit täyttyneiksi",
                 b: "Valvonta sulki epicin (ehto b): kaikki \($c) lasta suljettu, ja katselmuksen (kierros \(.gate.round)) löydökset siirtyivät jatkoissueen",
                 c: "Valvonta sulki epicin (ehto c): kaikki \($c) lasta suljettu, eikä automaattinen katselmus ole käytössä"}[$e]),
       tiedot: {lapsia: $c, kierroksia: .sup.done_streak, katselmuskierros: .gate.round,
                ehto: $e, peruste: (.gate.peruste // "")}}' 2>/dev/null
}

# _epic_supervise_close_epic — the close through lib/epic-close.sh's
# epic_auto_close_close (the follow-up issue first for condition b, the close
# last), in a child bash bounded by the timeout, on the epic re-read there. A
# follow-up issue makes the event a `huomio` (#509 notifies it).
_epic_supervise_close_epic() {
  local or="$1" n="$2" t="$3" tb="$4" c r e why lead out rc
  c="$(jq -r '.tiedot.lapsia' <<<"$t")"
  r="$(jq -r '.tiedot.katselmuskierros' <<<"$t")"
  e="$(jq -r '.tiedot.ehto // "a"' <<<"$t")"
  why="$(jq -r '.tiedot.peruste // ""' <<<"$t")"
  lead="Epicin valvonta sulki epicin: kaikki $c alaissuetta olivat kiinni kahdella peräkkäisellä valvontakierroksella."
  out="$(_epic_supervise_close_env "$tb" --kill-after=5 60 bash -c '
      declare -F gha_with_token >/dev/null 2>&1 || . "$1/github-app-auth.sh"
      . "$1/epic.sh"
      set +e
      f="$(mktemp "${TMPDIR:-/tmp}/epic-close.XXXXXX")" || exit 1
      # Only condition b reads the epic: its findings go to the follow-up.
      if [ "$4" = "b" ] && { ! fetch_issue_json "${TMPDIR:-/tmp}" "$3" "$2" origin > "$f" 2>/dev/null || [ ! -s "$f" ]; }; then
        rm -f "$f"; echo "epicin luku epäonnistui"; exit 1
      fi
      epic_auto_close_close "${TMPDIR:-/tmp}" "$3" "$2" origin "$f" "$4" "$5" "$6" "$7" 2>/dev/null
      rc=$?; rm -f "$f"
      [ "$rc" -eq 0 ] || { echo "sulku tai jatkoissue epäonnistui"; exit 1; }
      printf "FOLLOWUP=%s\n" "$EPIC_AUTO_CLOSE_FOLLOWUP"' \
      _ "$_EPIC_SUPERVISE_LIB_DIR" "$or" "$n" "$e" "$r" "$why" "$lead" 2>/dev/null </dev/null)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'sulku epäonnistui: %s' "$(printf '%s' "$out" | tail -n 1 | cut -c1-200)"
    return 1
  fi
  out="$(printf '%s\n' "$out" | sed -n 's/^FOLLOWUP=//p' | tail -n 1)"
  case "$out" in
    ''|*[!0-9]*) return 0 ;;
  esac
  jq -nc --argjson fu "$out" '{luokka: "huomio", tiedot: {jatkoissue: $fu}}'
}

# _epic_supervise_close_env <cmd> [<arg>...] — run the command with the automatic
# close settings passed on explicitly: poller.env is sourced into the poller
# without export, so a child bash would not see them (#528). Only set names go.
_epic_supervise_close_env() {
  local -a ev=()
  local v
  for v in RUN_ISSUES_EPIC_AUTO_CLOSE RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET RUN_ISSUES_EPIC_AUTO_REVIEW \
           RUN_ISSUES_EPIC_REVIEW_ROUNDS; do
    [ -n "${!v+x}" ] && ev+=("$v=${!v}")
  done
  env ${ev[@]+"${ev[@]}"} "$@"
}

# _epic_supervise_close_gate <owner/repo> <epic> <log-state-json> <timeout-bin>
# Print the close gate as {state, round, fp, ehto, peruste}. THE close rule
# (epic_auto_close_decision, issue #546) decides: a `close` is state `ready`
# with its condition in `ehto`; `convert` is `converting` (the poller's epic
# pass turns the findings into children); `off` is `off`. Any other answer
# keeps the #527 gate's state (missing / findings / stale / held / capped) for
# the waiting line. The child-set fingerprint is
# hashed from the log's children with epic_review_fp_from_refs (the review's own
# core), and the epic is read from GitHub with fetch_issue_json — both in a
# child bash (lib/epic.sh sets -euo pipefail), bounded by the timeout. Any
# failure is {state: "unreadable"}: no close (fail-closed).
_epic_supervise_close_gate() {
  local or="$1" n="$2" ls="$3" tb="$4" out st rd fp
  out="$(jq -r '(.children // [])[] | "\(.repo)#\(.number)"' <<<"$ls" 2>/dev/null \
    | _epic_supervise_close_env "$tb" --kill-after=5 60 bash -c '
        declare -F gha_with_token >/dev/null 2>&1 || . "$1/github-app-auth.sh"
        . "$1/epic.sh"
        set +e
        fp="$(epic_review_fp_from_refs)"
        e="-"; w="-"
        f="$(mktemp "${TMPDIR:-/tmp}/epic-gate.XXXXXX")" || exit 1
        if fetch_issue_json "${TMPDIR:-/tmp}" "$3" "$2" origin > "$f" 2>/dev/null && [ -s "$f" ]; then
          dec="$(epic_auto_close_decision "$f" "$fp" 0)"
          case "$dec" in
            "close "*) read -r _k e r w <<<"$dec"; st="ready $r"; [ -n "$w" ] || w="-" ;;
            "convert "*) st="converting ${dec#* }" ;;
            off) st="off 0" ;;
            *)
              st="$(epic_review_close_ready "$f" "$fp")"
              case "$st" in
                "ready "*) st="off 0" ;;
                "stale "*)
                  rs="$(epic_review_round_state "$f" "$fp")"
                  case "${rs%% *}" in cap|cap_noted) st="capped ${st#* }" ;; esac ;;
              esac ;;
          esac
        else
          st="unreadable 0"
        fi
        rm -f "$f"
        printf "%s %s %s %s\n" "$st" "${fp:--}" "$e" "$w"' _ "$_EPIC_SUPERVISE_LIB_DIR" "$or" "$n" 2>/dev/null)"
  read -r st rd fp ehto why <<<"$out"
  case "$st" in
    ready|missing|findings|stale|held|capped|converting|off) ;;
    *) st="unreadable"; rd=0 ;;
  esac
  case "$rd" in ''|*[!0-9]*) rd=0 ;; esac
  [ "$fp" != "-" ] || fp=""
  case "$ehto" in a|b|c) ;; *) ehto="" ;; esac
  [ "$why" != "-" ] || why=""
  jq -nc --arg s "$st" --argjson r "$rd" --arg fp "${fp:-}" --arg e "$ehto" --arg w "${why:-}" \
    '{state: $s, round: $r, fp: $fp} + (if $e != "" then {ehto: $e, peruste: $w} else {} end)'
}

# _epic_supervise_note_wait <owner/repo> <epic> <gate-json> <state-json>
# Log why the epic is not closed yet — once per gate state (`close_wait`) — and
# print the updated state. `ready` needs no line (the close logs itself) and an
# unreadable epic is only said, never logged.
_epic_supervise_note_wait() {
  local or="$1" n="$2" gate="$3" ss="$4" st key ev
  st="$(jq -r '.state' <<<"$gate")"
  case "$st" in
    ready) printf '%s' "$ss"; return 0 ;;
    unreadable)
      _epic_supervise_say "$or#$n epic close gate unreadable — not closing"
      printf '%s' "$ss"; return 0 ;;
  esac
  key="$(jq -r 'if .state == "missing" then "missing|\(.fp)" else "\(.state)|\(.round)" end' <<<"$gate")"
  if [ "$(jq -r '.close_wait // ""' <<<"$ss")" = "$key" ]; then
    printf '%s' "$ss"; return 0
  fi
  ev="$(jq -c '
    .round as $r
    | {missing:  ["valvonta_odottaa_katselmusta", "eteneminen",
                  "Kaikki lapset ovat kiinni, mutta epicin loppukatselmusta ei ole vielä kirjattu: valvonta odottaa katselmusta ennen epicin sulkua"],
       stale:    ["valvonta_odottaa_katselmusta", "eteneminen",
                  "Loppukatselmus (kierros \($r)) koski eri alaissuejoukkoa kuin nykyinen: valvonta odottaa nykyisen joukon katselmusta ennen epicin sulkua"],
       findings: ["valvonta_katselmus_loydoksia", "huomio",
                  "Loppukatselmus (kierros \($r)) löysi puutteita hyväksyntäkriteereissä: valvonta ei sulje epiciä"],
       capped:   ["valvonta_katselmus_kierrokset_taynna", "huomio",
                  "Lapsijoukko muuttui kriteerit täyttäneen loppukatselmuksen (kierros \($r)) jälkeen, eikä uutta kierrosta voi ajaa, koska kierrosten enimmäismäärä täyttyi: valvonta ei sulje epiciä, päätös jää ihmiselle"],
       held:     ["valvonta_katselmus_loydoksia", "huomio",
                  "Loppukatselmus (kierros \($r)) totesi kriteerit täyttyneiksi, mutta epicillä on epic-attention-label: valvonta ei sulje epiciä ennen kuin label poistetaan"],
       converting: ["valvonta_odottaa_katselmusta", "eteneminen",
                  "Loppukatselmus (kierros \($r)) löysi puutteita: löydökset muutetaan epicin alaissueiksi, ja valvonta odottaa niiden valmistumista ja uutta katselmusta"],
       off:      ["valvonta_sulku_pois", "eteneminen",
                  "Kaikki lapset ovat kiinni, mutta epicin automaattinen sulku on kytketty pois (epic-keep-open tai RUN_ISSUES_EPIC_AUTO_CLOSE=0): valvonta ei sulje epiciä"]
      }[.state] as $e
    | {laji: $e[0], luokka: $e[1], viesti: $e[2],
       tiedot: {katselmus: .state, katselmuskierros: $r, lapsijoukko: .fp}}' <<<"$gate")"
  epic_log_append "$or" "$n" "$ev" || true
  _epic_supervise_say "$or#$n epic not closed — review gate: $key"
  jq -c --arg k "$key" '.close_wait = $k' <<<"$ss"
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
  local toimi pr when act targets t key out ev arc
  while IFS=$'\t' read -r toimi pr when act; do
    [ -n "$toimi" ] || continue
    [ "$when" = "-" ] && continue
    ctx="$(jq -c --argjson s "$ss" '.sup = $s' <<<"$ctx")"
    targets="$("$when" <<<"$ctx")"
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      key="$(jq -r '.key' <<<"$t")"
      [ "$(jq -r --arg k "$key" '(.done // {})[$k] // false' <<<"$ss")" = "true" ] && continue
      arc=0
      out="$("$act" "$or" "$n" "$t" "$tb")" || arc=$?
      if [ "$arc" -eq 2 ]; then
        continue
      elif [ "$arc" -eq 0 ]; then
        # The action's own JSON object (if any) refines the event.
        ev="$(jq -c --arg toimi "$toimi" --arg pr "$pr" --arg out "$out" '
          (($out | try fromjson catch null) | if type == "object" then . else {} end) as $o
          | {laji: "valvonta_\($toimi)", luokka: ($o.luokka // "eteneminen"),
             viesti: ($o.viesti // .viesti),
             tiedot: ((.tiedot // {}) + ($o.tiedot // {}) + {toimi: $toimi, peruttavuus: $pr})}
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
  local or="$1" n="$2" snap="${3:-null}" tb="$4" sp ss new ls ctx gate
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
    new="$(jq -c '.done_streak = 0 | del(.close_wait)' <<<"$ss")"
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
                    then (.done_streak // 0) + 1 else 0 end)
    | if .done_streak == 0 then del(.close_wait) else . end' <<<"$ss")"
  if new="$(epic_supervise_label_trusted "$or" "$n" "$tb" "$ss")"; then
    ss="$new"
    if [ "$ls" != "null" ]; then
      # The close gate is read only when the streak would allow the close and
      # the close is not done yet: one epic read per tick of waiting work.
      gate="null"
      if jq -e '(.done_streak // 0) >= 2 and ((.done // {}).sulje_epic != true)' >/dev/null 2>&1 <<<"$ss" \
         && jq -e '.fetch_failed == false and .done == true' >/dev/null 2>&1 <<<"$ls"; then
        gate="$(_epic_supervise_close_gate "$or" "$n" "$ls" "$tb")"
        ss="$(_epic_supervise_note_wait "$or" "$n" "$gate" "$ss")"
      fi
      ctx="$(jq -nc --argjson l "$ls" --argjson s "$snap" --argjson g "$gate" \
        --argjson f "$(_epic_supervise_fix_pending "$snap")" --argjson c "$(_epic_supervise_fix_rounds)" \
        '{log: $l, snap: $s, gate: $g, fix: $f, fix_cap: $c}')"
      # Per-tick fix budget: the fix round runs synchronously in the poller's
      # tick (up to the fix timeout + 300 s), so the rounds per PR alone would
      # let N held PRs hold the tick N times as long. epic_log_tick sets
      # _EPIC_SUPERVISE_FIX_LEFT to 1 each tick; the round that spends it marks
      # _EPIC_SUPERVISE_FIX_SPENT (it runs in a command substitution, so a file
      # carries the mark back) and every later held PR waits for a later tick.
      # Unset (a direct caller, not a tick) = no budget.
      local spent="" fb_before=""
      if [ -n "${_EPIC_SUPERVISE_FIX_LEFT:-}" ]; then
        spent="$(mktemp "${TMPDIR:-/tmp}/epic-supervise-fix.XXXXXX" 2>/dev/null)" || spent=""
        if [ -n "$spent" ] && [ "$_EPIC_SUPERVISE_FIX_LEFT" -le 0 ] 2>/dev/null; then
          printf 'spent\n' > "$spent"; fb_before=spent
        fi
      fi
      ss="$(_EPIC_SUPERVISE_FIX_SPENT="$spent" _epic_supervise_run_actions "$or" "$n" "$ctx" "$ss" "$tb")"
      if [ -n "$spent" ]; then
        if [ -z "$fb_before" ] && [ -s "$spent" ]; then
          _EPIC_SUPERVISE_FIX_LEFT=$((_EPIC_SUPERVISE_FIX_LEFT - 1))
        fi
        rm -f "$spent"
      fi
      if jq -e '.log.fetch_failed == false' >/dev/null 2>&1 <<<"$ctx"; then
        ss="$(_epic_supervise_note_fix_cap "$or" "$n" "$ctx" "$ss")"
      fi
    fi
  else
    [ -n "$new" ] && ss="$new"
  fi
  _epic_log_write_state "$sp" "$ss" \
    || _epic_supervise_say "$or#$n could not write the supervision state"
  epic_supervise_unlock "$or" "$n"
  return 0
}
