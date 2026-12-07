#!/usr/bin/env bash
# lib/epic-log.sh — per-epic event log (issue #504).
#
# WHY. Watching an epic meant a human (or a session) re-building the same
# picture every time: snapshot the children, compare with the previous look,
# keep the deadlines in their head. Nothing survived a break. This module lets
# the poller write that comparison down once per tick as a numbered JSONL log per
# open epic, so every consumer (a session, notifications, a report) resumes from
# the sequence number it last read and no break loses an event.
#
# Pieces (the generic mechanism; the consumers own what they do with the log):
#   epic_log_path / epic_log_state_path   — the ONE place the file paths are
#       resolved. The poller, epic-review.sh and the read command (epic-log.sh)
#       all call these, so they cannot disagree about which file is an epic's log.
#   epic_log_append <owner/repo> <epic> <event-json>
#       — the ONE writer of a log line: seq + ts + schema version + level are
#       assigned here, the record is built from named fields only
#       (allowlist-output) and appended with json_line_append (one write(2),
#       atomic-write). Two writers exist (the poller and epic-review.sh), so the
#       seq read-and-append runs under a short mkdir lock per log file.
#   _EPIC_LOG_SNAPSHOT_JQ — status.sh --github JSON → one snapshot object per
#       epic. The child set comes from epics[] (list_epic_children, via
#       status.sh), the run class and PR verdict from runs[] (status_classify /
#       pr_decide, via status.sh): nothing is resolved a second time here
#       (single-rule).
#   _epic_log_resolve_closed_prs — a child closed with no PR in the local run
#       record gets its PR from lib/epic.sh's _epic_child_pr_refs, the epic
#       review's ONE PR source (single-rule): the log and the review cannot
#       disagree about whether a child was delivered by a PR.
#   _EPIC_LOG_DIFF_JQ — pure: previous state + snapshot → events + next state.
#   epic_log_tick [<watchlist>] — the poller's per-tick entry point.
#
# Noise rules (the reason a state file exists next to every log):
#   - a failed read logs ONE haku_epaonnistui when it starts and ONE
#     haku_palautui when it ends; during the failure nothing else is derived and
#     the stored snapshot is kept;
#   - a derived condition (ajo_jumissa, merge_odottaa, mergetty_issue_auki) is
#     logged only when it held on two consecutive ticks, once per entry;
#   - epic_valmis only when the child set was READ (source sub_issues/task_list),
#     is non-empty and every child is closed; once until it stops holding;
#     never from the baseline snapshot (an epic already complete when first
#     seen records done=true silently);
#   - pr_mergevalmis when a child's PR enters a merge-ready period (verdict
#     MERGE), once per period — the start merge_odottaa cannot show, which the
#     epic report (lib/epic-report.sh) pairs with pr_mergetty.
# The first snapshot of an epic is a baseline: no transition events.
#
# Write order: event lines first, then the state file (mktemp + mv -f). An
# interruption between the two can repeat a line on the next tick, never lose
# one; a consumer can deduplicate on (laji, lapsi, tiedot).
#
# An epic missing from a successful snapshot is NOT taken as gone on sight:
# status.sh drops a repo's epics when that repo's fetch failed (repos_failed),
# when a rate limit ended the sweep before reaching it, or when its best-effort
# epic fetch quietly failed. Missing therefore means "unknown" until proven:
#   - its repo is in repos_failed            → read failure (haku_epaonnistui);
#   - GitHub confirms it CLOSED              → marked absent + closed, nothing
#                                              logged; a supervised epic is
#                                              queued for its report (`report:
#                                              "pending"`, issue #510);
#   - GitHub confirms it open but no longer
#     carrying the `epic` label              → marked absent, nothing logged;
#   - anything else (still an open epic, the
#     lookup failed, or the per-tick lookup
#     budget is spent)                       → read failure.
# An absent epic is no longer named in a global read failure.
#
# Requires lib/paths.sh (default_log_dir) and lib/tick-log.sh
# (json_line_append); lib/rate-limit.sh for epic_log_tick. Sources them itself
# when they are missing. Defines functions only; no `set`.

_EPIC_LOG_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
declare -F default_log_dir >/dev/null 2>&1 || . "$_EPIC_LOG_LIB_DIR/paths.sh"
declare -F json_line_append >/dev/null 2>&1 || . "$_EPIC_LOG_LIB_DIR/tick-log.sh"
declare -F rate_limit_active >/dev/null 2>&1 || . "$_EPIC_LOG_LIB_DIR/rate-limit.sh"

EPIC_LOG_SCHEMA_VERSION=1

# epic_log_dir — the directory every epic log and state file lives in.
epic_log_dir() {
  printf '%s/epic-events' "${RUN_ISSUES_LOG_DIR:-$(default_log_dir)}"
}

# _epic_log_base <owner/repo> <epic> — "<dir>/<owner>__<repo>__<N>", or rc 1 for
# a value that is not a plain owner/repo and a number (it becomes a file name).
_epic_log_base() {
  local or="$1" n="$2"
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$or" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || return 1
  case "$or" in *..*) return 1 ;; esac
  printf '%s/%s__%s__%s' "$(epic_log_dir)" "${or%%/*}" "${or#*/}" "$n"
}

# epic_supervise_state_path <owner/repo> <epic> — the supervision state file
# (written by lib/epic-supervise.sh). Defined here so the readers that only ask
# whether it exists need not load that module.
epic_supervise_state_path() {
  local b
  b="$(_epic_log_base "$1" "$2")" || return 1
  printf '%s.supervise.json' "$b"
}

# epic_is_supervised <owner/repo> <epic> — rc 0 when the epic has been
# supervised: the supervision state file exists. It outlives the label and a
# snapshot read failure, so an epic is never re-classified mid-life. Used by
# the report queue (_epic_log_mark_closed, epic_report_is_supervised) and the
# supervision after-phase, and by epic_ends_on_close.
epic_is_supervised() {
  local sp
  sp="$(epic_supervise_state_path "$1" "$2")" || return 1
  [ -f "$sp" ]
}

# epic_auto_close_env_enabled — rc 0 when the automatic close of a complete
# epic (issue #546, lib/epic-close.sh) is on for this machine.
# RUN_ISSUES_EPIC_AUTO_CLOSE wins when set (non-empty); otherwise the
# transitional alias RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET; otherwise ON. Only the
# value 0 turns it off. Read at call time (CLAUDE.md §5.5). THE one reading of
# the setting (single-rule): epic_auto_close_enabled adds the per-epic
# epic-keep-open label on top of it; epic_ends_on_close reads it here because
# the notifier never calls gh.
epic_auto_close_env_enabled() {
  local v=1
  if [ -n "${RUN_ISSUES_EPIC_AUTO_CLOSE:-}" ]; then
    v="$RUN_ISSUES_EPIC_AUTO_CLOSE"
  elif [ -n "${RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET:-}" ]; then
    v="$RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET"
  fi
  [ "$v" != "0" ]
}

# epic_ends_on_close <owner/repo> <epic> — rc 0 when the epic's end is its
# closure, rc 1 when its end is `epic_valmis` (every child closed). THE one rule
# (single-rule, issues #544 and #546) for what ends an epic, used by the final
# notification (lib/epic-notify.sh). The end is the closure when something
# other than a human closes the epic after `epic_valmis`:
#   - a supervised epic (epic_is_supervised) is closed by the supervision after
#     an approved final review;
#   - with the automatic close on (epic_auto_close_env_enabled, the default) a
#     complete epic is closed by the runner — and a review's findings become new
#     children AFTER `epic_valmis`, so `epic_valmis` is not the end.
# Only with the automatic close off is an unsupervised epic closed by a human,
# so its end is `epic_valmis`. An epic carrying epic-keep-open under an enabled
# automatic close ends on its (human) closure: the label is not in the log and
# the notifier never calls gh.
epic_ends_on_close() {
  epic_is_supervised "$1" "$2" && return 0
  epic_auto_close_env_enabled
}

# epic_log_path <owner/repo> <epic> — the epic's JSONL event log.
epic_log_path() {
  local b
  b="$(_epic_log_base "$1" "$2")" || return 1
  printf '%s.jsonl' "$b"
}

# epic_log_state_path <owner/repo> <epic> — the previous snapshot + noise state.
epic_log_state_path() {
  local b
  b="$(_epic_log_base "$1" "$2")" || return 1
  printf '%s.state.json' "$b"
}

# _epic_log_last_seq <file> — the highest seq among the last lines, 0 for none.
# Only the tail is read (CLAUDE.md §5.3's rule for growing JSONL files).
_epic_log_last_seq() {
  local f="$1" s
  [ -s "$f" ] || { printf '0'; return 0; }
  s="$(tail -n 20 "$f" 2>/dev/null \
    | jq -R -s '[split("\n")[] | (fromjson? // null) | .seq? | numbers] | max // 0' 2>/dev/null)"
  case "$s" in ''|*[!0-9]*) s=0 ;; esac
  printf '%s' "$s"
}

# epic_log_append <owner/repo> <epic> <event-json> — append ONE event line.
# event-json: {laji, luokka, lapsi?: <number>, viesti, tiedot?: {...}}.
# luokka is one of eteneminen / huomio / runnerin_poikkeama; taso follows it
# (info / warn / error). rc 1 only for an invalid argument (nothing written);
# a write failure is reported on stderr by json_line_append and swallowed.
epic_log_append() {
  local or="$1" n="$2" ev="$3" f lock seq ts line i=0
  f="$(epic_log_path "$or" "$n")" || { echo "epic_log_append: invalid owner/repo or epic: $or #$n" >&2; return 1; }
  if ! jq -e 'type == "object"
        and ((.laji // "") | type == "string" and length > 0)
        and ((.luokka // "") | IN("eteneminen", "huomio", "runnerin_poikkeama"))' \
        >/dev/null 2>&1 <<<"$ev"; then
    echo "epic_log_append: invalid event for $or #$n" >&2
    return 1
  fi
  mkdir -p "$(dirname "$f")" 2>/dev/null || true
  # Holders keep the lock for one tail + one append, so ~5 s of waiting means a
  # holder died with it; take it over rather than drop the event.
  lock="$f.lock"
  until mkdir "$lock" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 50 ]; then
      rm -rf "$lock" 2>/dev/null
      mkdir "$lock" 2>/dev/null || true
      break
    fi
    sleep 0.1
  done
  seq=$(( $(_epic_log_last_seq "$f") + 1 ))
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  line="$(jq -c --argjson seq "$seq" --arg ts "$ts" --argjson v "$EPIC_LOG_SCHEMA_VERSION" \
      --argjson epic "$n" --arg repo "$or" '
    {seq: $seq, ts: $ts, v: $v,
     taso: ({eteneminen: "info", huomio: "warn", runnerin_poikkeama: "error"}[.luokka]),
     viesti: ((.viesti // "") | tostring),
     laji: .laji, luokka: .luokka, epic: $epic, repo: $repo}
    + (if (.lapsi | type) == "number" then {lapsi: .lapsi} else {} end)
    + {tiedot: (if (.tiedot | type) == "object" then .tiedot else {} end)}' <<<"$ev" 2>/dev/null)"
  if [ -n "$line" ]; then
    json_line_append "$f" "$line"
  else
    echo "epic_log_append: could not build the record for $or #$n" >&2
  fi
  rmdir "$lock" 2>/dev/null || true
  return 0
}

# _EPIC_LOG_SNAPSHOT_JQ — status.sh --github document → one snapshot per epic:
#   {owner_repo, epic, source, failed, children:[{number, repo, state, labels,
#    run:{class, class_reason, status, pr_url, pr_state, merged, verdict, ci}|null}]}
# `merged` is true when the run's own record or status.sh already knows the PR
# was merged, null otherwise; _epic_log_resolve_merged settles the null ones
# whose PR is NOT_OPEN, because a merge by anything but this machine's watcher
# (web UI, another machine, a hand-run `gh pr merge`) leaves status != merged.
# A child joins its NEWEST run by (owner/repo, issue number); a run without a
# resolved owner falls back to (repo_slug, number). `failed` is true when the
# epic's repo is in enrichment.repos_failed. Every field is picked by name.
# A SUPERVISED epic (epics[].supervised, issue #505) also carries
#   supervised: true, supervise_runs: {"<repo>#<n>": {run_id, blocked_reason,
#   repo_path, remote, is_local} | null}
# — the run fields only lib/epic-supervise.sh needs, joined by the same newest-run
# rule as `run`. They stay out of `children`, so the stored state (and an
# unsupervised epic's snapshot) is byte-for-byte what it was before.
_EPIC_LOG_SNAPSHOT_JQ='
(.runs // []) as $runs
| (.enrichment.repos_failed // []) as $failed
| (.epics // [])[]
| ((.epic_url // "") | (capture("github\\.com/(?<o>[^/]+/[^/]+)/issues/").o)? // "") as $or
| select($or != "" and (.epic_number | type) == "number")
| (.supervised == true) as $sup
| {owner_repo: $or, epic: .epic_number, source: (.source // ""),
   failed: (($failed | index($or)) != null),
   children: ([ (.sub_issues // [])[] | . as $c
     | (if (($c.repo // "") == "") then $or else $c.repo end) as $crepo
     | ([ $runs[]
          | select(.issue_number == $c.number
                   and (((.owner_repo // "") == $crepo)
                        or ((.owner_repo // "") == "" and (.repo_slug // "") == ($c.repo_slug // "-"))))
        ] | sort_by(.started_at // "") | last) as $r
     | {number: $c.number, repo: $crepo,
        state: (($c.state // "") | ascii_downcase),
        labels: ($c.labels // []),
        run: (if $r == null then null else
               {class: ($r.class // null), class_reason: ($r.class_reason // null),
                status: ($r.status // null), pr_url: ($r.pr_url // null),
                pr_state: ($r.github.pr_state // null),
                merged: (if ($r.status // "") == "merged"
                            or ($r.github.closed_as // "") == "MERGED" then true
                         else null end),
                verdict: ($r.github.pr_decide_verdict // null),
                ci: ($r.github.ci // null)} end),
        _sup: (if $r == null then null else
               {run_id: ($r.run_id // null), blocked_reason: ($r.blocked_reason // null),
                repo_path: ($r.repo_path // null), remote: ($r.remote // null),
                is_local: ($r.is_local == true)} end)}
   ] | sort_by(.repo, .number))}
| . as $s
| (.children |= map(del(._sup)))
  + (if $sup then
       {supervised: true,
        supervise_runs: (reduce $s.children[] as $c ({}; .["\($c.repo)#\($c.number)"] = $c._sup))}
     else {} end)'

# _EPIC_LOG_DIFF_JQ — pure. Args: $prev (state object or null), $snap (snapshot
# or null when the read failed), $or, $epic, $now (epoch), $wait (seconds),
# $reason (why the read failed). Output: {events:[...], state:{...}}.
_EPIC_LOG_DIFF_JQ='
def ckey: "\(.repo)#\(.number)";
def ev($laji; $luokka; $lapsi; $viesti; $tiedot):
  {laji: $laji, luokka: $luokka, lapsi: $lapsi, viesti: $viesti, tiedot: $tiedot};
def stuck: .state == "open" and .run != null
  and (.run.class == "stalled" or ((.run.class_reason // "") | IN("blocked", "timed_out")));
(if ($prev | type) == "object" then $prev else {} end) as $p
| if $snap == null or $snap.failed == true or $snap.source == "unreadable"
     or ($snap.source | IN("sub_issues", "task_list") | not) then
    (if $snap == null then $reason
     elif $snap.failed == true then "repon GitHub-haku epäonnistui"
     else "epicin alaissueita ei voitu lukea" end) as $why
    | {events: (if ($p.fetch_failed // false) then []
                else [ev("haku_epaonnistui"; "huomio"; null;
                         "Epicin tilan haku epäonnistui: \($why)"; {syy: $why})] end),
       state: ($p + {v: 1, owner_repo: $or, epic: $epic, fetch_failed: true,
                     absent: false, pending: {}})}
  else
    ($p.children == null) as $baseline
    | (reduce ($p.children // [])[] as $c ({}; .[$c | ckey] = $c)) as $pm
    | (if ($p.fetch_failed // false) then
         [ev("haku_palautui"; "huomio"; null; "Epicin tilan haku palautui"; {})]
       else [] end) as $recovered
    | [ $snap.children[] as $c | ($c | ckey) as $k
        | ($pm[$k] // {state: $c.state, labels: $c.labels, run: null}) as $pc
        | ($pc.run.pr_url // "") as $ppr | ($c.run.pr_url // "") as $cpr
        | {lapsi_repo: $c.repo} as $base
        | if $baseline then empty else
            (if $pc.run == null and $c.run != null then
               ev("lapsi_poimittu"; "eteneminen"; $c.number;
                  "Lapsi #\($c.number) poimittu ajoon";
                  $base + {ajon_luokka: $c.run.class, syy: $c.run.class_reason})
             else empty end),
            (if $cpr != "" and ($cpr != $ppr
                 or ((($pc.run.pr_state // "OPEN") != "OPEN") and $c.run.pr_state == "OPEN")) then
               ev("pr_avattu"; "eteneminen"; $c.number;
                  "Lapsen #\($c.number) PR avattu: \($cpr)"; $base + {pr_url: $cpr})
             else empty end),
            (if $c.run.merged == true
                and ($pc.run.merged != true and ($pc.run.status // "") != "merged") then
               ev("pr_mergetty"; "eteneminen"; $c.number;
                  "Lapsen #\($c.number) PR mergetty"; $base + {pr_url: $c.run.pr_url})
             else empty end),
            (if $pc.state == "open" and $c.state == "closed" then
               (if $cpr == "" and $ppr == "" then
                  # No local run record of a PR: the epic PR source
                  # (_epic_child_pr_refs, settled by _epic_log_resolve_closed_prs)
                  # decides. A string = a good read ("" = no PR); null = unread.
                  ($c.delivered_prs) as $dp
                  | if ($dp | type) == "string" and $dp != "" then
                      ev("lapsi_suljettu"; "eteneminen"; $c.number;
                         "Lapsi #\($c.number) suljettu (PR: \($dp))"; $base + {pr_url: null, pr_viitteet: $dp})
                    elif ($dp | type) == "string" then
                      ev("lapsi_suljettu"; "runnerin_poikkeama"; $c.number;
                         "Lapsi #\($c.number) suljettu ilman PR-viitettä"; $base + {pr_url: null})
                    else
                      ev("lapsi_suljettu"; "huomio"; $c.number;
                         "Lapsi #\($c.number) suljettu, PR-viitettä ei voitu tarkistaa"; $base + {pr_url: null})
                    end
                else
                  ev("lapsi_suljettu"; "eteneminen"; $c.number;
                     "Lapsi #\($c.number) suljettu"; $base + {pr_url: (if $cpr != "" then $cpr else $ppr end)})
                end)
             else empty end),
            (if ($c.run.class_reason // "") == "awaiting_clarification"
                and ($pc.run.class_reason // "") != "awaiting_clarification" then
               ev("ajo_kysyy"; "huomio"; $c.number;
                  "Lapsen #\($c.number) ajo kysyy tarkennusta ja odottaa vastausta"; $base)
             else empty end)
          end
      ] as $transitions
    | (reduce ($snap.children[] | select(.state == "open" and .run.verdict == "MERGE")) as $c
         ({}; .[$c | ckey] = (($p.merge_ready_since // {})[$c | ckey] // $now))) as $mrs
    # pr_mergevalmis: the START of a merge-ready period, logged when it starts
    # (merge_odottaa only fires after the wait threshold). The epic report pairs
    # it with pr_mergetty to measure the wait from merge-ready to merge.
    | (if $baseline then [] else
         [ $snap.children[] as $c | ($c | ckey) as $k
           | select($mrs[$k] != null and (($p.merge_ready_since // {})[$k] == null))
           | ev("pr_mergevalmis"; "eteneminen"; $c.number;
                "Lapsen #\($c.number) PR on mergevalmis";
                {lapsi_repo: $c.repo, pr_url: $c.run.pr_url}) ]
       end) as $ready
    | [ $snap.children[] as $c | ($c | ckey) as $k | {lapsi_repo: $c.repo} as $base
        | (if ($c | stuck) then
             {k: "ajo_jumissa|\($k)",
              ev: ev("ajo_jumissa"; "huomio"; $c.number;
                     "Lapsen #\($c.number) ajo on jumissa tai pysähtynyt (\($c.run.class_reason))";
                     $base + {syy: $c.run.class_reason})}
           else empty end),
          (if $mrs[$k] != null and ($now - $mrs[$k]) >= $wait then
             {k: "merge_odottaa|\($k)",
              ev: ev("merge_odottaa"; "huomio"; $c.number;
                     "Lapsen #\($c.number) mergevalmis PR on odottanut \((($now - $mrs[$k]) / 60) | floor) min";
                     $base + {pr_url: $c.run.pr_url, odottanut_s: ($now - $mrs[$k])})}
           else empty end),
          (if $c.state == "open" and $c.run.merged == true then
             {k: "mergetty_issue_auki|\($k)",
              ev: ev("mergetty_issue_auki"; "runnerin_poikkeama"; $c.number;
                     "Lapsen #\($c.number) PR on mergetty, mutta issue on yhä auki";
                     $base + {pr_url: $c.run.pr_url})}
           else empty end)
      ] as $held
    | (reduce $held[] as $h ({}; .[$h.k] = ((($p.pending // {})[$h.k] // 0) + 1))) as $pending
    | [ $held[] | select($pending[.k] >= 2 and ((($p.emitted // {})[.k] // false) | not)) | .ev ] as $derived
    | (reduce ($held[] | select($pending[.k] >= 2)) as $h ({}; .[$h.k] = true)) as $emitted
    | (($snap.children | length) > 0
       and ([$snap.children[] | select(.state != "closed")] | length) == 0) as $complete
    | (if $complete and ($baseline | not) and (($p.done // false) | not) then
         [ev("epic_valmis"; "eteneminen"; null;
             "Kaikki epicin \($snap.children | length) lasta on suljettu";
             {lapsia: ($snap.children | length)})]
       else [] end) as $valmis
    | {events: ($recovered + $transitions + $ready + $derived + $valmis),
       state: {v: 1, owner_repo: $or, epic: $epic, fetch_failed: false, absent: false,
               done: $complete, children: $snap.children, pending: $pending,
               emitted: $emitted, merge_ready_since: $mrs}}
  end'

# _epic_log_resolve_merged <snapshot-json> <prev-state-file> <timeout-bin>
# A merge is a PR state, not this machine's deed: pr-watch.sh records
# status=merged only after its OWN merge, so a child merged any other way stays
# status=completed with pr_state NOT_OPEN. For every child whose PR is NOT_OPEN
# and `merged` is still null, carry the answer from the previous state when it
# covered the same PR while NOT_OPEN (a merged PR never un-merges; a reopened one
# goes back through OPEN and is asked again), otherwise ask GitHub once
# (status_github_closed_state, bounded by the timeout). A failed lookup stays
# null and is retried next tick; the answer is stored with the state, so the
# cost is one read per PR closure, not per tick. At most
# _EPIC_LOG_MERGE_LOOKUPS lookups per tick (shared across epics, and with the
# absent-epic confirmations in epic_log_tick) keep the tick
# bounded. Prints the snapshot with `merged` settled where it could be.
_EPIC_LOG_MERGE_LOOKUPS=10
_EPIC_LOG_MERGE_LOOKUPS_LEFT=0
_epic_log_resolve_merged() {
  local snap="$1" sf="$2" tb="$3" prev="null" todo url or num ans merged
  if [ -s "$sf" ] && jq -e 'type == "object"' "$sf" >/dev/null 2>&1; then
    prev="$(jq -c . "$sf")"
  fi
  snap="$(jq -c --argjson prev "$prev" '
    (reduce (($prev.children // [])[] | select(.run != null)) as $c
       ({}; .["\($c.repo)#\($c.number)"] = $c.run)) as $pm
    | .children |= map(
        if .run != null and .run.merged == null and .run.pr_state == "NOT_OPEN"
           and (.run.pr_url // "") != "" then
          ($pm["\(.repo)#\(.number)"]) as $pr
          | if $pr != null and $pr.pr_url == .run.pr_url and $pr.pr_state == "NOT_OPEN"
               and ($pr.merged | type) == "boolean"
            then .run.merged = $pr.merged else . end
        else . end)' <<<"$snap" 2>/dev/null)" || { printf '%s' "$1"; return 0; }
  todo="$(jq -r '.children[] | select(.run != null and .run.merged == null
                   and .run.pr_state == "NOT_OPEN" and (.run.pr_url // "") != "")
                 | .run.pr_url' <<<"$snap")"
  while IFS= read -r url; do
    [ -n "$url" ] || continue
    [ "$_EPIC_LOG_MERGE_LOOKUPS_LEFT" -gt 0 ] || break
    _EPIC_LOG_MERGE_LOOKUPS_LEFT=$((_EPIC_LOG_MERGE_LOOKUPS_LEFT - 1))
    or="$(sed -nE 's#^https://github\.com/([^/]+/[^/]+)/pull/[0-9]+.*#\1#p' <<<"$url")"
    num="$(sed -nE 's#^https://github\.com/[^/]+/[^/]+/pull/([0-9]+).*#\1#p' <<<"$url")"
    [ -n "$or" ] && [ -n "$num" ] || continue
    # external-timeout: the lookup runs in a child bash so the GNU timeout can
    # bound it; status_github_closed_state is the one MERGED/CLOSED rule.
    ans="$("$tb" --kill-after=5 15 bash -c '
        declare -F gha_with_token >/dev/null 2>&1 || . "$1/github-app-auth.sh"
        . "$1/status-github.sh"
        status_github_closed_state "$2" "$3"' _ "$_EPIC_LOG_LIB_DIR" "$or" "$num" \
        2>/dev/null </dev/null)"
    case "$ans" in
      MERGED) merged=true ;;
      CLOSED) merged=false ;;
      *) continue ;;
    esac
    snap="$(jq -c --arg u "$url" --argjson m "$merged" '
      .children |= map(if .run != null and .run.pr_url == $u then .run.merged = $m else . end)
      ' <<<"$snap")"
  done <<EOF
$todo
EOF
  printf '%s' "$snap"
}

# _epic_log_resolve_closed_prs <snapshot-json> <state-file> <timeout-bin>
# For every child that closed since the stored state (open there, closed now)
# with no PR in either run record, ask the epic's ONE PR source — lib/epic.sh's
# _epic_child_pr_refs (GitHub's link, then the merged runner PRs of the child) —
# and store the answer as `.delivered_prs`: the `#<n>` references, "" for a good
# read with no PR, absent (null) when the read failed, timed out or the per-tick
# lookup budget was spent. The run record is local to this machine and its live
# runs; a child delivered by another machine or an archived run has none, and the
# log must not call it an anomaly while the epic review finds its PR. Only the
# open->closed transition is asked, so the cost is one read per closure.
_epic_log_resolve_closed_prs() {
  local snap="$1" sf="$2" tb="$3" prev="null" todo key or num ans
  if [ -s "$sf" ] && jq -e 'type == "object"' "$sf" >/dev/null 2>&1; then
    prev="$(jq -c . "$sf")"
  fi
  todo="$(jq -r --argjson prev "$prev" '
    (reduce (($prev.children // [])[]) as $c ({}; .["\($c.repo)#\($c.number)"] = $c)) as $pm
    | .children[] | . as $c | $pm["\($c.repo)#\($c.number)"] as $pc
    | select($pc != null and $pc.state == "open" and $c.state == "closed"
             and ($c.run.pr_url // "") == "" and ($pc.run.pr_url // "") == "")
    | "\($c.repo)\t\($c.number)"' <<<"$snap" 2>/dev/null)" || { printf '%s' "$snap"; return 0; }
  while IFS=$'\t' read -r or num; do
    [ -n "$or" ] && [ -n "$num" ] || continue
    [ "$_EPIC_LOG_MERGE_LOOKUPS_LEFT" -gt 0 ] || break
    _EPIC_LOG_MERGE_LOOKUPS_LEFT=$((_EPIC_LOG_MERGE_LOOKUPS_LEFT - 1))
    # external-timeout: lib/epic.sh sets -euo pipefail, so it runs in a child bash.
    ans="$("$tb" --kill-after=5 30 bash -c '
        . "$1/epic.sh"
        refs=$(_epic_child_pr_refs "${TMPDIR:-/tmp}" "$3" "$2") || exit 1
        printf "ok %s\n" "$refs"' _ "$_EPIC_LOG_LIB_DIR" "$or" "$num" \
        2>/dev/null </dev/null)" || continue
    case "$ans" in ok*) ;; *) continue ;; esac
    ans="${ans#ok}"; ans="${ans# }"
    key="$or#$num"
    snap="$(jq -c --arg k "$key" --arg r "$ans" '
      .children |= map(if "\(.repo)#\(.number)" == $k then .delivered_prs = $r else . end)
      ' <<<"$snap")"
  done <<EOF
$todo
EOF
  printf '%s' "$snap"
}

# _epic_log_confirm_gone <owner/repo> <epic> <timeout-bin> — rc 0 when GitHub
# confirms the epic CLOSED (its closedAt, possibly empty, on stdout); rc 2 when
# it is open but no longer labelled `epic`; rc 1 when it is still an open epic,
# or the lookup failed or timed out (unknown is never "gone"). Only rc 0 is a
# close: the epic report (lib/epic-report.sh) is bound to it, never to a label
# removal (server-state-guard).
_epic_log_confirm_gone() {
  local or="$1" n="$2" tb="$3" ans
  # external-timeout: bounded like the merge lookup; the App identity when set.
  ans="$("$tb" --kill-after=5 15 bash -c '
      declare -F gha_with_token >/dev/null 2>&1 || . "$1/github-app-auth.sh"
      gha_with_token gh issue view "$3" --repo "$2" --json state,labels,closedAt \
        --jq "[.state, ([.labels[].name] | index(\"epic\") != null), (.closedAt // \"\")] | @tsv"' \
      _ "$_EPIC_LOG_LIB_DIR" "$or" "$n" 2>/dev/null </dev/null)" || return 1
  case "$ans" in
    CLOSED*)
      ans="$(printf '%s' "$ans" | cut -f3)"
      case "$ans" in [0-9][0-9][0-9][0-9]-*) printf '%s' "$ans" ;; esac
      return 0 ;;
    $'OPEN\tfalse'*) return 2 ;;
    *) return 1 ;;
  esac
}

# _epic_log_write_state <file> <json> — mktemp in the same directory + mv -f, so
# an interruption leaves the old state or the new one, never half of either.
_epic_log_write_state() {
  local f="$1" json="$2" tmp
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 1
  tmp="$(mktemp "$f.tmp.XXXXXX" 2>/dev/null)" || return 1
  if printf '%s\n' "$json" > "$tmp" 2>/dev/null && mv -f "$tmp" "$f" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  return 1
}

# epic_log_process <owner/repo> <epic> <snapshot-json|null> [<reason>]
# Diff one epic against its stored state, append the events, then store the new
# state. Prints the number of events written.
epic_log_process() {
  local or="$1" n="$2" snap="${3:-null}" reason="${4:-}" sf prev res count i wait
  sf="$(epic_log_state_path "$or" "$n")" || return 1
  # A non-numeric poller.env value would make --argjson fail and stall every
  # epic's diff on every tick; fall back to the default like the timeout does.
  wait="${RUN_ISSUES_EPIC_LOG_MERGE_WAIT:-1800}"
  case "$wait" in ''|*[!0-9]*) wait=1800 ;; esac
  prev="null"
  if [ -s "$sf" ] && jq -e 'type == "object"' "$sf" >/dev/null 2>&1; then
    prev="$(jq -c . "$sf")"
  fi
  [ -n "$snap" ] || snap="null"
  res="$(jq -nc --argjson prev "$prev" --argjson snap "$snap" --arg or "$or" \
      --argjson epic "$n" --argjson now "$(date +%s)" \
      --argjson wait "$wait" --arg reason "$reason" \
      "$_EPIC_LOG_DIFF_JQ" 2>/dev/null)"
  if [ -z "$res" ]; then
    echo "epic_log_process: diff failed for $or #$n" >&2
    printf '0'
    return 1
  fi
  count="$(jq '.events | length' <<<"$res")"
  i=0
  while [ "$i" -lt "$count" ]; do
    epic_log_append "$or" "$n" "$(jq -c ".events[$i]" <<<"$res")" || true
    i=$((i + 1))
  done
  _epic_log_write_state "$sf" "$(jq -c '.state' <<<"$res")" \
    || echo "epic_log_process: could not write the state of $or #$n" >&2
  printf '%s' "$count"
}

# _epic_log_timeout_bin — preflight_timeout_bin, sourcing lib/preflight.sh on
# demand without letting its `set -euo pipefail` leak into the caller.
_epic_log_timeout_bin() {
  if ! declare -F preflight_timeout_bin >/dev/null 2>&1; then
    local opts
    opts="$(set +o)"
    # shellcheck source=lib/preflight.sh
    . "$_EPIC_LOG_LIB_DIR/preflight.sh"
    eval "$opts"
  fi
  preflight_timeout_bin
}

# _epic_log_supervise <owner/repo> <epic> <snapshot-json|null> <timeout-bin>
# The supervision after-phase (issue #505): runs right after the epic's log
# state was written, so the supervisor reads the observations the log just made
# instead of deriving them a second time. An epic that is not supervised now and
# never was (no supervision state file) returns here without loading the module
# or touching a file — its behaviour is bit-for-bit the log's alone.
_epic_log_supervise() {
  local or="$1" n="$2" snap="${3:-null}" tb="$4"
  if [ "$snap" = "null" ] || ! jq -e '.supervised == true' >/dev/null 2>&1 <<<"$snap"; then
    epic_is_supervised "$or" "$n" || return 0
  fi
  if ! declare -F epic_supervise_after >/dev/null 2>&1; then
    # shellcheck source=lib/epic-supervise.sh
    . "$_EPIC_LOG_LIB_DIR/epic-supervise.sh"
  fi
  epic_supervise_after "$or" "$n" "$snap" "$tb" || true
}

# _epic_log_report_lib — load lib/epic-report.sh on demand (an epic closing is
# rare; the tick of an epic that never closes never loads it).
_epic_log_report_lib() {
  declare -F epic_report_on_close >/dev/null 2>&1 && return 0
  # shellcheck source=lib/epic-report.sh
  . "$_EPIC_LOG_LIB_DIR/epic-report.sh"
}

# _epic_log_mark_closed <owner/repo> <epic> <state-file> <closed-at|"">
# GitHub confirmed the epic CLOSED: mark it absent + closed. A supervised epic
# (epic_is_supervised: the supervision state file exists, which outlives the
# label) is also queued for its report (`report: "pending"`); an
# unsupervised one never is. closed_at falls back to now when GitHub gave none.
_epic_log_mark_closed() {
  local or="$1" n="$2" sf="$3" closed_at="$4" patch
  [ -n "$closed_at" ] || closed_at="$(date -u +%FT%TZ)"
  patch='{"absent": true, "closed": true}'
  if epic_is_supervised "$or" "$n"; then
    patch="$(jq -nc --arg c "$closed_at" '{absent: true, closed: true, closed_at: $c, report: "pending"}')"
  fi
  _epic_log_write_state "$sf" "$(jq -c --argjson p "$patch" '. + $p' "$sf")" || true
}

# _epic_log_reports <timeout-bin> — write the report of every closed supervised
# epic still `report: "pending"`, at most _EPIC_LOG_REPORTS_PER_TICK per tick.
# Success => `report: "done"` (never retried); failure => the state stays
# pending and `report_defers` grows, so the next tick retries. After
# EPIC_REPORT_MAX_DEFERS failed tries the report may be published with the
# unidentified actors counted apart (see lib/epic-report.sh) — a read failure
# still never publishes. RUN_ISSUES_RUNNER_DEFECT_REPO (poller.env) is read here,
# at the poller's entry, and handed to the report as an argument.
_EPIC_LOG_REPORTS_PER_TICK=2
_epic_log_reports() {
  local tb="$1" sf line or n defers partial left="$_EPIC_LOG_REPORTS_PER_TICK" msg
  for sf in "$(epic_log_dir)"/*.state.json; do
    [ -f "$sf" ] || continue
    line="$(jq -r 'select(.absent == true and .closed == true and .report == "pending")
      | "\(.owner_repo // "")\t\(.epic // "")\t\(.report_defers // 0)"' "$sf" 2>/dev/null)"
    [ -n "$line" ] || continue
    [ "$left" -gt 0 ] || break
    left=$((left - 1))
    IFS=$'\t' read -r or n defers <<<"$line"
    case "$defers" in ''|*[!0-9]*) defers=0 ;; esac
    _epic_log_report_lib || return 0
    partial=0
    [ "$defers" -ge "$EPIC_REPORT_MAX_DEFERS" ] && partial=1
    if msg="$(epic_report_on_close "$or" "$n" "$tb" "$partial" "${RUN_ISSUES_RUNNER_DEFECT_REPO:-}")"; then
      _epic_log_write_state "$sf" "$(jq -c '.report = "done" | del(.report_defers)' "$sf")" || true
      echo "$(date -u +%FT%TZ) epic-report: $or#$n ${msg:-done}"
    else
      _epic_log_write_state "$sf" "$(jq -c '.report_defers = ((.report_defers // 0) + 1)' "$sf")" || true
      echo "$(date -u +%FT%TZ) epic-report: $or#$n deferred — ${msg:-failed}"
    fi
  done
  return 0
}

# epic_log_tick [<watchlist>] — the poller's per-tick entry. Reads ONE
# `status.sh --github --json` (shared TTL cache with the status page) under an
# explicit timeout that bounds every gh call inside it, and logs every open epic
# in it. A failed, timed-out or malformed read logs haku_epaonnistui for every
# epic already known from its state file. Prints one summary line; returns 0.
# Test injection: RUN_ISSUES_EPIC_LOG_STATUS_CMD replaces status.sh.
epic_log_tick() {
  local watchlist="${1:-}" tb tmo cmd out rc reason="" snaps line or n cnt total=0 epics=0 sf
  local closed_at gone
  local stamp; stamp="$(date -u +%FT%TZ)"
  if rate_limit_active "$(rate_limit_state_file)"; then
    echo "$stamp epic-log: skipped — GitHub rate limit backoff in force"
    return 0
  fi
  tb="$(_epic_log_timeout_bin)"
  if [ -z "$tb" ]; then
    # external-timeout: an unbounded status read could hold the tick forever.
    echo "$stamp epic-log: skipped — no GNU timeout binary (timeout/gtimeout) on PATH"
    return 0
  fi
  tmo="${RUN_ISSUES_EPIC_LOG_TIMEOUT:-60}"
  # One supervised fix round (korjaa_pidatetty_pr) per tick across every epic:
  # each round may hold the tick for its whole timeout (lib/epic-supervise.sh).
  _EPIC_SUPERVISE_FIX_LEFT=1
  case "$tmo" in ''|*[!0-9]*) tmo=60 ;; esac
  cmd="${RUN_ISSUES_EPIC_LOG_STATUS_CMD:-$_EPIC_LOG_LIB_DIR/../status.sh}"
  out="$(mktemp "${TMPDIR:-/tmp}/epic-log-status.XXXXXX" 2>/dev/null)" || {
    echo "$stamp epic-log: skipped — mktemp failed"; return 0; }
  if [ -n "$watchlist" ]; then
    "$tb" --kill-after=10 "$tmo" "$cmd" --github --json --watchlist "$watchlist" \
      >"$out" 2>/dev/null </dev/null
  else
    "$tb" --kill-after=10 "$tmo" "$cmd" --github --json >"$out" 2>/dev/null </dev/null
  fi
  rc=$?
  case "$rc" in
    0|3) jq -e '.schema_version == 1 and (.epics | type) == "array"' "$out" >/dev/null 2>&1 \
           || reason="tilan JSON oli epämuotoinen" ;;
    124|137) reason="aikakatkaisu (${tmo} s)" ;;
    *) reason="status.sh päättyi koodiin $rc" ;;
  esac

  if [ -n "$reason" ]; then
    for sf in "$(epic_log_dir)"/*.state.json; do
      [ -f "$sf" ] || continue
      line="$(jq -r 'select(.absent != true) | "\(.owner_repo // "")\t\(.epic // "")"' "$sf" 2>/dev/null)"
      [ -n "$line" ] || continue
      or="${line%%	*}"; n="${line#*	}"
      cnt="$(epic_log_process "$or" "$n" null "$reason")" || cnt=0
      total=$((total + ${cnt:-0})); epics=$((epics + 1))
      _epic_log_supervise "$or" "$n" null "$tb"
    done
    rm -f "$out"
    echo "$stamp epic-log: read failed ($reason) — $epics known epic(s), $total event(s)"
    return 0
  fi

  snaps="$(jq -c "$_EPIC_LOG_SNAPSHOT_JQ" "$out" 2>/dev/null)"
  local failed_repos
  failed_repos=" $(jq -r '(.enrichment.repos_failed // [])[]' "$out" 2>/dev/null | tr '\n' ' ')"
  rm -f "$out"
  local seen=" "
  _EPIC_LOG_MERGE_LOOKUPS_LEFT="$_EPIC_LOG_MERGE_LOOKUPS"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    or="$(jq -r '.owner_repo' <<<"$line")"; n="$(jq -r '.epic' <<<"$line")"
    sf="$(epic_log_state_path "$or" "$n")" \
      && line="$(_epic_log_resolve_merged "$line" "$sf" "$tb")" \
      && line="$(_epic_log_resolve_closed_prs "$line" "$sf" "$tb")"
    cnt="$(epic_log_process "$or" "$n" "$line")" || cnt=0
    total=$((total + ${cnt:-0})); epics=$((epics + 1))
    _epic_log_supervise "$or" "$n" "$line" "$tb"
    seen="$seen$or#$n "
  done <<EOF
$snaps
EOF
  # Epics missing from a successful read: absent only when proven (see header).
  # Confirmations share the per-tick lookup budget with the merge lookups.
  for sf in "$(epic_log_dir)"/*.state.json; do
    [ -f "$sf" ] || continue
    line="$(jq -r 'select(.absent != true) | "\(.owner_repo // "")#\(.epic // "")"' "$sf" 2>/dev/null)"
    [ -n "$line" ] || continue
    case "$seen" in *" $line "*) continue ;; esac
    or="${line%#*}"; n="${line##*#}"
    case "$failed_repos" in
      *" $or "*)
        cnt="$(epic_log_process "$or" "$n" null "repon GitHub-haku epäonnistui")" || cnt=0
        total=$((total + ${cnt:-0})); epics=$((epics + 1))
        _epic_log_supervise "$or" "$n" null "$tb"
        continue ;;
    esac
    if [ "$_EPIC_LOG_MERGE_LOOKUPS_LEFT" -gt 0 ]; then
      _EPIC_LOG_MERGE_LOOKUPS_LEFT=$((_EPIC_LOG_MERGE_LOOKUPS_LEFT - 1))
      gone=0
      closed_at="$(_epic_log_confirm_gone "$or" "$n" "$tb")" || gone=$?
      if [ "$gone" = 0 ]; then
        # Closed: a supervised epic is queued for its report (lib/epic-report.sh,
        # issue #510). Bound to the CLOSED state, not to whoever closed it.
        _epic_log_mark_closed "$or" "$n" "$sf" "$closed_at"
        continue
      elif [ "$gone" = 2 ]; then
        _epic_log_write_state "$sf" "$(jq -c '. + {absent: true}' "$sf")" || true
        continue
      fi
    fi
    cnt="$(epic_log_process "$or" "$n" null "epic puuttui tilakuvasta, eikä sen sulkeutumista voitu todentaa")" || cnt=0
    total=$((total + ${cnt:-0})); epics=$((epics + 1))
    _epic_log_supervise "$or" "$n" null "$tb"
  done
  _epic_log_reports "$tb"
  echo "$stamp epic-log: $epics epic(s), $total event(s)"
  return 0
}
