#!/usr/bin/env bash
# lib/epic-notify.sh — push an epic's `huomio` events to a human (issue #509).
#
# WHY. The epic event log (lib/epic-log.sh, RUN_ISSUES_EPIC_LOG=1) records what
# needs a human — a run asking, a stuck run, a merge waiting, review findings,
# a reached cap — but nothing carried it to anyone; the only push channel was a
# once-a-day digest. This module is the log's notification consumer: once per
# poller tick it runs a machine-configured command once for every new `huomio`
# event and once when the epic ends. The channel (mail, chat, push) is the
# command's business — configuration, not package content.
#
# Pieces:
#   epic_notify_tick — the poller's per-tick entry (after epic_log_tick).
#   _epic_notify_need_and_link — the ONE table from an event to "what is needed
#       from the human" + the direct link (single-rule).
#   _epic_notify_payload — the notification JSON, built from named fields only
#       (allowlist-output): an unknown field of a log line never reaches the
#       command.
#
# Selection is by the log's `luokka`, never by a list of kinds: every `huomio`
# event is sent, so a new kind written by any writer (the poller, epic-review.sh,
# a future one) is covered without touching this file. The final notification
# is the one exception keyed by kind or by state, guarded by `final_sent` so an
# epic gets exactly one. Which event ends an epic is epic_ends_on_close
# (lib/epic-log.sh; issues #544, #546):
#   - closed by a human (unsupervised, automatic close off): `epic_valmis`,
#     every child closed;
#   - closed by the supervision or by the runner's automatic close (the
#     default): the closure — `valvonta_sulje_epic`, `epic_automaattisulku`, or
#     the log state file's `absent: true` (GitHub confirmed the epic closed or
#     unlabelled). Its `epic_valmis` sends nothing: findings become new
#     children after it, and a review ending in findings already reaches the
#     human as a `huomio`.
# The closure kinds and `absent` end either kind (an epic whose `epic_valmis`
# predates the baseline still gets its one notification).
#
# Idempotence (idempotent-retry). Per epic a cursor `<base>.notify.json`
# {seq, final_sent} remembers the last handled seq. It moves only after the
# command returned 0, and is saved after every send (atomic-write, through
# _epic_log_write_state). A failed or timed-out send stops that epic for this
# tick; the same event is tried again next tick. The one remaining window — the
# command succeeded and the process died before the cursor was saved — can
# repeat ONE notification; every payload carries a stable `ilmoitus_id` the
# command can deduplicate on.
#
# Baseline. The first tick with the command set (no `enabled_since` in the
# status yet) is the baseline tick: every existing epic's cursor is set to the
# highest seq of its log and nothing is sent (no backlog flood). The baseline is
# a seq cursor, never a timestamp: timestamps have one-second resolution, and
# the poller writes the log in the same second as this tick. After the baseline
# an epic seen for the first time starts from seq 0 — every line of its log was
# written while notifications were on. An epic already absent when baselined
# gets no closure notification. `enabled_since` is stored only after all
# baseline cursors were written (an interrupted baseline repeats, it never
# floods) and is informational. Clearing the command clears it, so re-enabling
# starts a new baseline. The rule lives in _epic_notify_baseline_cursor.
#
# Every tick writes `<log dir>/epic-events/notify-status.json`
# {configured, checked_at, pending, sent_tick, last_error, enabled_since}, the
# file status.sh reads into runner.epic_notify.
#
# Env:
#   RUN_ISSUES_EPIC_NOTIFY_CMD      command run with `bash -c`, the notification
#                                   JSON on stdin; unset/empty = no notifications
#   RUN_ISSUES_EPIC_NOTIFY_TIMEOUT  seconds per send (default 30)
#
# Requires lib/epic-log.sh (sources it itself). Defines functions only; no `set`.

_EPIC_NOTIFY_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
declare -F epic_log_append >/dev/null 2>&1 || . "$_EPIC_NOTIFY_LIB_DIR/epic-log.sh"

# Sends per tick across all epics; the rest go on the next tick, so a slow
# command cannot stretch one poller tick without bound (with the per-send cap).
_EPIC_NOTIFY_MAX_SENDS=20
_EPIC_NOTIFY_SCHEMA_VERSION=1

# epic_notify_status_path — the tick summary status.sh reads.
epic_notify_status_path() {
  printf '%s/notify-status.json' "$(epic_log_dir)"
}

# _epic_notify_cursor_path <state-or-log-file> — "<base>.notify.json".
_epic_notify_cursor_path() {
  local f="$1"
  f="${f%.state.json}"; f="${f%.jsonl}"
  printf '%s.notify.json' "$f"
}

# _epic_notify_need_and_link <event-json> — {tarvitaan, linkki} for one event
# (a log record, or the synthetic closure record). The ONE table (single-rule).
_epic_notify_need_and_link() {
  jq -c '
    ("https://github.com/\(.repo)/issues/\(.epic)") as $epic_url
    | (if (.lapsi | type) == "number"
       then "https://github.com/\((.tiedot.lapsi_repo // .repo))/issues/\(.lapsi)"
       else $epic_url end) as $child_url
    | (if (.lapsi | type) == "number" then "lapsen #\(.lapsi)" else "epicin" end) as $who
    | if .laji == "ajo_kysyy" then
        {tarvitaan: "Vastaa \($who) ajon kysymykseen issuessa; runner jatkaa vastauksesta.", linkki: $child_url}
      elif .laji == "ajo_jumissa" then
        {tarvitaan: "Lue \($who) tilannekommentti ja poista este (syy: \(.tiedot.syy // "?")).", linkki: $child_url}
      elif .laji == "merge_odottaa" then
        {tarvitaan: "Tarkista \($who) mergevalmis PR: mergeä se tai selvitä, miksi se odottaa.",
         linkki: (.tiedot.pr_url // $child_url)}
      elif .laji == "lapsi_suljettu" then
        {tarvitaan: "Tarkista, mikä PR toimitti \($who); PR-viitettä ei voitu tarkistaa.", linkki: $child_url}
      elif .laji == "katselmus_tulos" then
        {tarvitaan: "Lue epicin katselmuksen tulos ja löydökset ja päätä jatko.", linkki: $epic_url}
      elif .laji == "haku_epaonnistui" then
        {tarvitaan: "Tarkista runnerin GitHub-yhteys: epicin tilaa ei voitu lukea.", linkki: $epic_url}
      elif .laji == "haku_palautui" then
        {tarvitaan: "Haku toimii taas; tarkista, ettei katkon aikana jäänyt mitään huomaamatta.", linkki: $epic_url}
      elif .laji == "epic_valmis" then
        {tarvitaan: "Kaikki lapset on suljettu: tarkista epic ja sulje se tai aja katselmus.", linkki: $epic_url}
      elif .laji == "valvonta_sulje_epic" or .laji == "epic_suljettu" then
        {tarvitaan: "Ei toimenpidettä: epic on päättynyt. Loppukommentti on epicissä.", linkki: $epic_url}
      else
        {tarvitaan: "Tarkista epicin tilanne: \(.viesti // .laji)", linkki: $child_url}
      end' <<<"$1"
}

# _epic_notify_payload <event-json> <tyyppi: huomio|loppu> — the notification.
_epic_notify_payload() {
  local ev="$1" tyyppi="$2" nl
  nl="$(_epic_notify_need_and_link "$ev")" || return 1
  [ -n "$nl" ] || return 1
  jq -c --arg t "$tyyppi" --argjson nl "$nl" --argjson v "$_EPIC_NOTIFY_SCHEMA_VERSION" '
    {v: $v,
     ilmoitus_id: ("\(.repo)#\(.epic):" + (if $t == "loppu" then "loppu" else "\(.seq)" end)),
     tyyppi: $t,
     epic: {repo: .repo, numero: .epic, url: "https://github.com/\(.repo)/issues/\(.epic)"},
     tapahtuma: {seq: .seq, ts: .ts, laji: .laji, luokka: .luokka,
                 lapsi: (if (.lapsi | type) == "number" then .lapsi else null end),
                 viesti: (.viesti // "")},
     tarvitaan: $nl.tarvitaan,
     linkki: $nl.linkki}' <<<"$ev"
}

# _epic_notify_final_kinds <ends-on-close: true|false> — the log kinds that end
# an epic, as a JSON array. The one list both the send loop and the pending
# count read (single-rule); which applies is epic_ends_on_close's answer. The
# closure kinds: valvonta_sulje_epic (the supervision closed it) and
# epic_automaattisulku (the runner's automatic close, issue #546).
_epic_notify_final_kinds() {
  if [ "$1" = "true" ]; then
    printf '["valvonta_sulje_epic","epic_automaattisulku"]'
  else
    printf '["epic_valmis","valvonta_sulje_epic","epic_automaattisulku"]'
  fi
}

# _epic_notify_remaining <events-json> <from-index> <final-kinds-json> — how
# many events from the index on would be sent (the `pending` count of a stopped
# epic).
_epic_notify_remaining() {
  jq --argjson i "$2" --argjson finals "$3" '
    [.[$i:][] | select(.luokka == "huomio" or (.laji as $l | $finals | index([$l]) != null))]
    | length' <<<"$1" 2>/dev/null || printf '1'
}

# _epic_notify_baseline_cursor <base> <absent: true|false> <baseline: true|false>
# — the starting cursor JSON of one epic. The ONE baseline rule (single-rule).
# On the baseline tick: the highest seq of the epic's log (nothing logged so far
# is sent) and final_sent kept from an existing cursor or set when the epic is
# already absent. Otherwise (an epic first seen after the baseline): seq 0, so
# every logged event is a real one.
_epic_notify_baseline_cursor() {
  local base="$1" absent="$2" baseline="$3" max=0 prev_final="false"
  if [ "$baseline" = "true" ]; then
    if [ -s "$base.jsonl" ]; then
      max="$(jq -R -n '[inputs | fromjson? // empty | select((.seq | type) == "number") | .seq]
        | max // 0' "$base.jsonl" 2>/dev/null)"
      case "$max" in ''|*[!0-9]*) max=0 ;; esac
    fi
    prev_final="$(jq -r '.final_sent == true' "$(_epic_notify_cursor_path "$base.jsonl")" 2>/dev/null)"
    [ "$prev_final" = "true" ] || prev_final="false"
  fi
  jq -nc --argjson s "$max" --argjson a "$absent" --argjson pf "$prev_final" \
    '{seq: $s, final_sent: ($a or $pf)}'
}

# _epic_notify_send <timeout-bin> <seconds> <payload> — run the command once,
# the payload on stdin, under an explicit bound (external-timeout). rc of the
# command; 124/137 = timed out. The command's output is not kept (it may echo
# what it was given; last_error holds only a short reason).
_epic_notify_send() {
  local tb="$1" tmo="$2" payload="$3"
  printf '%s\n' "$payload" \
    | "$tb" --kill-after=5 "$tmo" bash -c "$RUN_ISSUES_EPIC_NOTIFY_CMD" >/dev/null 2>&1
}

# _epic_notify_write_status <configured> <pending> <sent> <last_error> <enabled_since>
_epic_notify_write_status() {
  _epic_log_write_state "$(epic_notify_status_path)" "$(jq -nc \
    --argjson c "$1" --argjson p "$2" --argjson s "$3" --arg e "$4" --arg es "$5" \
    --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    {v: 1, configured: $c, checked_at: $now, pending: $p, sent_tick: $s,
     last_error: (if $e == "" then null else $e end),
     enabled_since: (if $es == "" then null else $es end)}')"
}

# epic_notify_tick — the poller's per-tick entry. Prints one summary line;
# returns 0. Never calls gh.
epic_notify_tick() {
  local stamp dir sf prev_since since tb tmo f base cursor_f cursor seq final
  local or n absent events count i ev laji luokka payload rc finals
  local sent=0 pending=0 err="" seen=" " budget="$_EPIC_NOTIFY_MAX_SENDS" stop
  local baseline baseline_ok=1
  stamp="$(date -u +%FT%TZ)"
  dir="$(epic_log_dir)"
  sf="$(epic_notify_status_path)"
  mkdir -p "$dir" 2>/dev/null || true

  if [ -z "${RUN_ISSUES_EPIC_NOTIFY_CMD:-}" ]; then
    _epic_notify_write_status false 0 0 "" "" || true
    echo "$stamp epic-notify: not configured (RUN_ISSUES_EPIC_NOTIFY_CMD unset)"
    return 0
  fi

  prev_since="$(jq -r '.enabled_since // empty' "$sf" 2>/dev/null)"
  since="${prev_since:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
  if [ -z "$prev_since" ]; then baseline=true; else baseline=false; fi

  tb="$(_epic_log_timeout_bin)"
  if [ -z "$tb" ]; then
    # external-timeout: an unbounded command could hold the tick forever.
    # No baseline cursors were written: keep enabled_since unset so the
    # baseline runs once the binary is there.
    _epic_notify_write_status true 0 0 "no GNU timeout binary (timeout/gtimeout)" "$prev_since" || true
    echo "$stamp epic-notify: skipped — no GNU timeout binary (timeout/gtimeout) on PATH"
    return 0
  fi
  tmo="${RUN_ISSUES_EPIC_NOTIFY_TIMEOUT:-30}"
  case "$tmo" in ''|*[!0-9]*|0) tmo=30 ;; esac

  for f in "$dir"/*.state.json "$dir"/*.jsonl; do
    [ -f "$f" ] || continue
    base="${f%.state.json}"; base="${base%.jsonl}"
    case "$seen" in *" $base "*) continue ;; esac
    seen="$seen$base "

    # owner/repo and epic number: the state file names them; a log without one
    # (only epic-review.sh has written) names them in its records.
    or=""; n=""; absent="false"
    if [ -f "$base.state.json" ]; then
      or="$(jq -r '.owner_repo // empty' "$base.state.json" 2>/dev/null)"
      n="$(jq -r '.epic // empty' "$base.state.json" 2>/dev/null)"
      absent="$(jq -r '.absent == true' "$base.state.json" 2>/dev/null)"
    fi
    if { [ -z "$or" ] || [ -z "$n" ]; } && [ -s "$base.jsonl" ]; then
      or="$(head -n 1 "$base.jsonl" | jq -r '.repo // empty' 2>/dev/null)"
      n="$(head -n 1 "$base.jsonl" | jq -r '.epic // empty' 2>/dev/null)"
    fi
    [ "$(_epic_log_base "$or" "$n" 2>/dev/null)" = "$base" ] || continue

    if epic_ends_on_close "$or" "$n"; then
      finals="$(_epic_notify_final_kinds true)"
    else
      finals="$(_epic_notify_final_kinds false)"
    fi

    cursor_f="$(_epic_notify_cursor_path "$base.jsonl")"
    if [ "$baseline" = "true" ] || [ ! -f "$cursor_f" ]; then
      # Baseline tick (every epic, re-enabling included) or first sight after it.
      cursor="$(_epic_notify_baseline_cursor "$base" "$absent" "$baseline")"
      if [ -z "$cursor" ] || ! _epic_log_write_state "$cursor_f" "$cursor"; then
        err="cursor write failed"; [ "$baseline" = "true" ] && baseline_ok=0
        continue
      fi
    fi
    seq="$(jq -r '.seq // 0' "$cursor_f" 2>/dev/null)"
    final="$(jq -r '.final_sent == true' "$cursor_f" 2>/dev/null)"
    case "$seq" in ''|*[!0-9]*) seq=0 ;; esac
    [ "$final" = "true" ] || final="false"

    stop=0
    if [ -s "$base.jsonl" ]; then
      # One epic's log is small (one line per change; see epic-log.sh), so a
      # filtered pass over it is bounded by that epic's own history.
      events="$(jq -R -c --argjson s "$seq" '
        fromjson? // empty
        | select((.seq | type) == "number" and .seq > $s)' "$base.jsonl" 2>/dev/null \
        | jq -s -c 'sort_by(.seq)' 2>/dev/null)"
      [ -n "$events" ] || events="[]"
      count="$(jq 'length' <<<"$events")"
      i=0
      while [ "$i" -lt "$count" ]; do
        ev="$(jq -c ".[$i]" <<<"$events")"
        i=$((i + 1))
        laji="$(jq -r '.laji // ""' <<<"$ev")"
        luokka="$(jq -r '.luokka // ""' <<<"$ev")"
        payload=""
        if [ "$final" = "false" ] \
             && jq -e --arg l "$laji" 'index([$l]) != null' >/dev/null 2>&1 <<<"$finals"; then
          payload="$(_epic_notify_payload "$ev" loppu)"
        elif [ "$luokka" = "huomio" ]; then
          payload="$(_epic_notify_payload "$ev" huomio)"
        fi
        if [ -n "$payload" ]; then
          if [ "$budget" -le 0 ]; then
            pending=$((pending + $(_epic_notify_remaining "$events" "$((i - 1))" "$finals"))); stop=1; break
          fi
          budget=$((budget - 1))
          _epic_notify_send "$tb" "$tmo" "$payload"; rc=$?
          if [ "$rc" -ne 0 ]; then
            case "$rc" in
              124|137) err="send timed out (${tmo} s) for $or#$n seq $(jq -r '.seq' <<<"$ev")" ;;
              *) err="send failed (rc $rc) for $or#$n seq $(jq -r '.seq' <<<"$ev")" ;;
            esac
            pending=$((pending + $(_epic_notify_remaining "$events" "$((i - 1))" "$finals"))); stop=1; break
          fi
          sent=$((sent + 1))
          if jq -e '.tyyppi == "loppu"' >/dev/null 2>&1 <<<"$payload"; then final="true"; fi
        fi
        # The cursor moves only past a handled event (sent, or nothing to send).
        seq="$(jq -r '.seq' <<<"$ev")"
        _epic_log_write_state "$cursor_f" \
          "$(jq -nc --argjson s "$seq" --argjson f "$final" '{seq: $s, final_sent: $f}')" \
          || { err="cursor write failed for $or#$n"; stop=1; break; }
      done
    fi

    # The closure: GitHub confirmed the epic closed or unlabelled (absent).
    if [ "$stop" -eq 0 ] && [ "$absent" = "true" ] && [ "$final" = "false" ]; then
      ev="$(jq -nc --arg or "$or" --argjson n "$n" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        {seq: null, ts: $ts, laji: "epic_suljettu", luokka: "eteneminen", epic: $n, repo: $or,
         viesti: "Epic on suljettu tai sen epic-label on poistettu", tiedot: {}}')"
      payload="$(_epic_notify_payload "$ev" loppu)"
      if [ "$budget" -le 0 ]; then
        pending=$((pending + 1))
      else
        budget=$((budget - 1))
        _epic_notify_send "$tb" "$tmo" "$payload"; rc=$?
        if [ "$rc" -eq 0 ]; then
          sent=$((sent + 1))
          _epic_log_write_state "$cursor_f" \
            "$(jq -nc --argjson s "$seq" '{seq: $s, final_sent: true}')" \
            || err="cursor write failed for $or#$n"
        else
          case "$rc" in
            124|137) err="send timed out (${tmo} s) for $or#$n closure" ;;
            *) err="send failed (rc $rc) for $or#$n closure" ;;
          esac
          pending=$((pending + 1))
        fi
      fi
    fi
  done

  # enabled_since only after every baseline cursor is on disk (atomic-write):
  # a failed baseline repeats next tick instead of starting cursors from seq 0.
  [ "$baseline_ok" -eq 1 ] || since=""
  _epic_notify_write_status true "$pending" "$sent" "$err" "$since" || true
  if [ -n "$err" ]; then
    echo "$stamp epic-notify: $sent sent, $pending pending — $err"
  else
    echo "$stamp epic-notify: $sent sent, $pending pending"
  fi
  return 0
}
