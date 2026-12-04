#!/usr/bin/env bash
# lib/epic-report.sh — the supervision report of a closed supervised epic, and
# the runner's own anomalies as development issues (issue #510).
#
# WHY. Supervision (lib/epic-supervise.sh) was meant to free a human's time, but
# nothing measured whether it did, and the log's runnerin_poikkeama lines stayed
# in a JSONL file nobody reads. When a supervised epic closes, the poller now
# writes ONE comment on the epic with the metrics of the run, and files each
# runner anomaly as an issue in the runner's own repo when the machine names one.
#
# Trigger (bound to state, not to a deed — CLAUDE.md §5.6): epic-log.sh marks an
# epic `closed` only when GitHub confirms it CLOSED (_epic_log_confirm_gone rc 0;
# a removed `epic` label is not a close), and queues the report (`report:
# "pending"`) only when epic_report_is_supervised. A human close, the
# supervisor's close and GitHub's own close all report the same way. epic-log.sh
# calls epic_report_on_close and stores `report: "done"` on rc 0.
#
# Metrics (_EPIC_REPORT_METRICS_JQ, pure, over the epic's OWN log):
#   - total duration: the first lapsi_poimittu → the epic's closedAt (the first
#     log line when the log has no pickup, and the report says so);
#   - per merged PR: the FIRST pr_mergevalmis of that PR → its pr_mergetty, at
#     tick resolution; a PR whose merge-ready start the log never saw is "not
#     measured";
#   - automatic actions per reversibility class: every line whose
#     tiedot.peruttavuus is one of the classes of lib/epic-supervise.sh's action
#     table (the supervisor's valvonta_* lines and the critical deploy's
#     vienti_* lines; epic_supervise_classes is the one source of the set, every
#     class starts at 0, an unknown class is not counted); a line whose laji ends
#     in _epaonnistui counts apart as failed;
#   - the runnerin_poikkeama lines.
# Human interventions are read from GitHub ONCE, at close: the events and the
# comments of the epic and of every child in the log state — O(children) once
# per epic, never per tick (§5.4). Counted from the first pickup on:
#   - answers: a reply to an awaiting-answer marker, found with lib/issue.sh's
#     parse_marker / detect_answer (at most one per marker);
#   - hand closes: `closed` events, except a close by a commit/PR and a close the
#     log records as the supervisor's own (valvonta_sulje_*);
#   - label changes: `labeled` / `unlabeled` events, except the claim label and
#     an added needs-human (the runner writes those itself).
#   Who is a human is lib/epic-supervise.sh's _epic_supervise_actor_verdict (one
#   permission read per login). In App mode the runner acts as a Bot and is never
#   counted; in personal-account mode it shares the human's login, so a runner
#   write the exclusions above do not cover counts as a human one.
#
# Fail-closed, write-once (AK3):
#   - the epic's comments are read first; a failed read writes nothing (rc 1);
#   - the marker EPIC_REPORT_MARKER on the epic means the report exists: rc 0;
#   - an unreadable log, or a failed GitHub read of an intervention source,
#     writes nothing (rc 1, the state stays pending and the next tick retries);
#   - an actor whose permission cannot be read defers the report too, until
#     epic-log.sh has deferred it EPIC_REPORT_MAX_DEFERS times; then the report
#     is published with those actors counted apart (a deleted account would
#     otherwise hold it forever).
#
# Anomaly issues (epic_report_file_anomalies): the observed-defects pattern
# (lib/observed-defects.sh) on lib/finding-issues.sh — kind and label
# RUNNER_ANOMALY_LABEL, a fingerprint of the event kind and its message with
# every number normalised away, so the same anomaly in another child or another
# epic is the SAME issue. Only that label is ever given: never a pickup label,
# never an assignee. The target repo is an argument (epic-log.sh passes
# RUN_ISSUES_RUNNER_DEFECT_REPO); empty => no GitHub call at all, the anomalies
# are only in the report. A failed index writes nothing; a
# failed issue write is reported and does not block the report.
#
# The report decides nothing and starts nothing: it reads, posts one comment and
# files issues. Defines functions only; no `set`.

_EPIC_REPORT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
declare -F epic_log_append >/dev/null 2>&1 || . "$_EPIC_REPORT_LIB_DIR/epic-log.sh"
declare -F epic_supervise_state_path >/dev/null 2>&1 || . "$_EPIC_REPORT_LIB_DIR/epic-supervise.sh"
if ! declare -F finding_issue_apply >/dev/null 2>&1; then
  # shellcheck source=lib/finding-issues.sh
  . "$_EPIC_REPORT_LIB_DIR/finding-issues.sh"
fi

EPIC_REPORT_MARKER="<!-- run-issues:epic-report -->"
RUNNER_ANOMALY_LABEL="runner-anomaly"
RUNNER_ANOMALY_KIND="runner-anomaly"
# Failed tries (epic-log.sh's report_defers) before unidentified actors no longer
# hold the report back. At the default 300 s tick, about an hour.
EPIC_REPORT_MAX_DEFERS=12
# Pages of events / comments read per issue; a full last page fails closed.
_EPIC_REPORT_PAGES=10

_epic_report_say() {
  printf '%s epic-report: %s\n' "$(date -u +%FT%TZ)" "$*" >&2
}

# epic_report_is_supervised <owner/repo> <epic> — rc 0 when the epic has been
# supervised: its supervision state file exists. The file outlives the label, so
# an epic whose label went before the close is still recognised.
epic_report_is_supervised() {
  local sp
  sp="$(epic_supervise_state_path "$1" "$2")" || return 1
  [ -f "$sp" ]
}

# _EPIC_REPORT_METRICS_JQ — pure. Input: the epic log's lines (jq -s). Args
# $closed_at (ISO) and $classes (JSON array, epic_supervise_classes). Output: {start, start_kind, closed_at, duration_s, prs[],
# actions{}, failed{}, anomalies[], supervisor_closes[]}. Every field is picked
# by name (allowlist-output): no other tiedot key reaches the report.
_EPIC_REPORT_METRICS_JQ='
def t: (. // "") | (try fromdateiso8601 catch null);
. as $L
| ([$L[] | select(.laji == "lapsi_poimittu")] | sort_by(.seq) | first) as $pick
| (if $pick != null then {ts: $pick.ts, kind: "poiminta"}
   else {ts: ($L | sort_by(.seq) | first | .ts), kind: "loki"} end) as $start
| {start: $start.ts, start_kind: $start.kind, closed_at: $closed_at,
   duration_s: (if ($start.ts | t) != null and ($closed_at | t) != null
                then (($closed_at | t) - ($start.ts | t)) else null end),
   prs: [ $L[] | select(.laji == "pr_mergetty" and ((.tiedot.pr_url // "") != "")) | . as $m
          | ([$L[] | select(.laji == "pr_mergevalmis" and .tiedot.pr_url == $m.tiedot.pr_url
                            and .seq < $m.seq)] | sort_by(.seq) | first) as $r
          | {lapsi: $m.lapsi, pr_url: $m.tiedot.pr_url, merged_ts: $m.ts,
             ready_ts: ($r.ts // null),
             wait_s: (if $r == null then null else (($m.ts | t) - ($r.ts | t)) end)} ],
   actions: (reduce ($L[] | select(((.tiedot.peruttavuus // "") as $c | $classes | index([$c]))
                                   and (((.laji // "") | endswith("_epaonnistui")) | not)))
               as $a (reduce $classes[] as $c ({}; .[$c] = 0); .[$a.tiedot.peruttavuus] += 1)),
   failed: (reduce ($L[] | select(((.tiedot.peruttavuus // "") as $c | $classes | index([$c]))
                                  and ((.laji // "") | endswith("_epaonnistui"))))
               as $a ({}; .[$a.tiedot.peruttavuus] += 1)),
   anomalies: [ $L[] | select(.luokka == "runnerin_poikkeama")
                | {seq, ts, laji, lapsi: (.lapsi // null),
                   lapsi_repo: (.tiedot.lapsi_repo // .repo // null),
                   pr_url: (.tiedot.pr_url // null), viesti} ],
   supervisor_closes: [ $L[] | select(.laji == "valvonta_sulje_lapsi" or .laji == "valvonta_sulje_epic")
                        | if .laji == "valvonta_sulje_epic" then "\(.repo)#\(.epic)"
                          else "\(.tiedot.lapsi_repo // .repo)#\(.lapsi)" end ]}'

# epic_report_metrics <log-file> <closed-at> — the metrics object, or rc 1 for a
# missing, empty or unparseable log (one bad line fails the whole read).
epic_report_metrics() {
  local lf="$1" ca="$2"
  [ -s "$lf" ] || return 1
  local classes
  classes="$(epic_supervise_classes)" || return 1
  jq -sc --arg closed_at "$ca" --argjson classes "$classes" "$_EPIC_REPORT_METRICS_JQ" "$lf" 2>/dev/null
}

# _epic_report_activity <owner/repo> <n> <timeout-bin> <out-file> — the issue's
# REST events and comments as {repo, number, events, comments}. rc 1 when a page
# could not be read or a listing may be cut (fail-closed).
_epic_report_activity() {
  local or="$1" n="$2" tb="$3" out="$4"
  # external-timeout: both paged reads bounded as a whole.
  "$tb" --kill-after=5 90 bash -c '
      declare -F gha_with_token >/dev/null 2>&1 || . "$1/github-app-auth.sh"
      . "$1/runner-pr.sh"
      t=$(mktemp -d "${TMPDIR:-/tmp}/epic-report-act.XXXXXX") || exit 1
      trap "rm -rf \"\$t\"" EXIT
      runner_rest_list gha_gh "repos/$2/issues/$3/events" false "$5" "$t/ev.json" "$t/err" || exit 1
      runner_rest_list gha_gh "repos/$2/issues/$3/comments" false "$5" "$t/co.json" "$t/err" || exit 1
      jq -nc --arg r "$2" --argjson n "$3" --slurpfile e "$t/ev.json" --slurpfile c "$t/co.json" \
        "{repo: \$r, number: \$n, events: \$e[0], comments: \$c[0]}" > "$4"' \
      _ "$_EPIC_REPORT_LIB_DIR" "$or" "$n" "$out" "$_EPIC_REPORT_PAGES" 2>/dev/null </dev/null \
    && jq -e '(.events | type) == "array" and (.comments | type) == "array"' "$out" >/dev/null 2>&1
}

# _EPIC_REPORT_CANDIDATES_JQ — pure. Input: [activity…]. Args: $start (ISO),
# $sup (supervisor-closed "repo#n" keys), $claim (the claim label). Output: the
# acts a human may have done, {kind: sulku|label|kommentti, repo, number, login,
# type}. Bots are dropped here (never a human); comments carrying a run-issues
# marker are the runner's own.
_EPIC_REPORT_CANDIDATES_JQ='
def hand_close($i): .event == "closed" and .commit_id == null
  and ($sup | index("\($i.repo)#\($i.number)")) == null;
def label_change: (.event == "labeled" or .event == "unlabeled")
  and (.label.name // "") != $claim
  and ((.event == "labeled" and (.label.name // "") == "needs-human") | not);
[ .[] | . as $i
  | ( ($i.events[]
       | select((.created_at // "") >= $start and (.actor.type // "") != "Bot")
       | select(hand_close($i) or label_change)
       | {kind: (if .event == "closed" then "sulku" else "label" end),
          repo: $i.repo, number: $i.number, login: (.actor.login // ""), type: (.actor.type // "")}),
      ($i.comments[]
       | select((.created_at // "") >= $start and (.user.type // "") != "Bot"
                and ((.body // "") | contains("run-issues:") | not))
       | {kind: "kommentti", repo: $i.repo, number: $i.number,
          login: (.user.login // ""), type: (.user.type // "")}) ) ]'

# _epic_report_verdict <cache> <owner/repo> <login> <type> <timeout-bin> — the
# actor verdict through _epic_supervise_actor_verdict, cached per repo + login
# for one report (a login costs one permission read, not one per act).
_epic_report_verdict() {
  local c="$1" or="$2" login="$3" type="$4" tb="$5" v
  v="$(awk -F '\t' -v r="$or" -v l="$login" '$1 == r && $2 == l { print $3; exit }' "$c" 2>/dev/null)"
  if [ -z "$v" ]; then
    v="$(_epic_supervise_actor_verdict "$or" "$login" "$type" "$tb")"
    printf '%s\t%s\t%s\n' "$or" "$login" "$v" >> "$c"
  fi
  printf '%s' "$v"
}

# _epic_report_answers <activity-file> <trusted-logins-file> — the number of
# awaiting-answer markers on the issue that a trusted human answered. The
# comments are narrowed to the runner's own (a run-issues marker) and trusted
# authors, then lib/issue.sh's parse_marker / detect_answer peel the markers off
# newest first: each marker counts once at most (one reply = one answer).
_epic_report_answers() {
  local af="$1" tf="$2"
  (
    # lib/issue.sh sets -euo pipefail: kept inside this subshell.
    . "$_EPIC_REPORT_LIB_DIR/issue.sh"
    set +eu
    t="$(mktemp "${TMPDIR:-/tmp}/epic-report-ans.XXXXXX")" || { echo 0; exit 0; }
    jq -c --rawfile ok "$tf" '
      ($ok | split("\n") | map(select(. != ""))) as $ok
      | {comments: [ .comments[]
          | {author: {login: (.user.login // "")}, createdAt: (.created_at // ""), body: (.body // "")}
          | select((.body | contains("run-issues:")) or ((.author.login as $l | $ok | index($l)) != null)) ]}' \
      "$af" > "$t" 2>/dev/null || { rm -f "$t"; echo 0; exit 0; }
    count=0; prev=-1
    while :; do
      m="$(parse_marker "$t" 2>/dev/null)"
      [ -n "$m" ] || break
      ts="${m#ts=}"; ts="${ts%% *}"
      [ -n "$(detect_answer "$t" "$ts" 2>/dev/null)" ] && count=$((count + 1))
      jq -c --arg ts "$ts" '.comments |= map(select(.createdAt < $ts))' "$t" > "$t.n" && mv -f "$t.n" "$t"
      len="$(jq '.comments | length' "$t")"
      [ "$len" != "$prev" ] || break
      prev="$len"
    done
    rm -f "$t" "$t.n"
    echo "$count"
  )
}

# epic_report_interventions <dir-of-activity-files> <metrics-json> <partial 0|1>
#                           <timeout-bin>
# {vastaukset, sulut, labelit, tunnistamatta} on stdout. rc 1 when an actor's
# verdict is `unknown` and <partial> is 0 (fail-closed: the report waits).
epic_report_interventions() {
  local d="$1" metrics="$2" partial="$3" tb="$4" acts cands c row or login type kind v
  local sulut=0 labelit=0 vastaukset=0 unknown=0 af tf
  acts="$(jq -s -c '.' "$d"/*.act.json 2>/dev/null)" || return 1
  cands="$(jq -c --arg start "$(jq -r '.start // ""' <<<"$metrics")" \
      --argjson sup "$(jq -c '.supervisor_closes // []' <<<"$metrics")" \
      --arg claim "$AUTO_CLAIMED_LABEL_FOR_REPORT" \
      "$_EPIC_REPORT_CANDIDATES_JQ | .[]" <<<"$acts" 2>/dev/null)" || return 1
  c="$d/verdicts.tsv"; : > "$c"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\t' read -r kind or login type <<<"$(jq -r '[.kind, .repo, .login, .type] | @tsv' <<<"$row")"
    v="$(_epic_report_verdict "$c" "$or" "$login" "$type" "$tb")"
    case "$v" in
      allow)
        case "$kind" in
          sulku) sulut=$((sulut + 1)) ;;
          label) labelit=$((labelit + 1)) ;;
        esac ;;
      deny) ;;
      *) [ "$partial" = 1 ] || { echo "toimijan @$login oikeuksia ei voitu lukea"; return 1; }
         unknown=$((unknown + 1)) ;;
    esac
  done <<EOF
$cands
EOF
  for af in "$d"/*.act.json; do
    [ -f "$af" ] || continue
    or="$(jq -r '.repo' "$af")"
    tf="$af.trusted"
    awk -F '\t' -v r="$or" '$1 == r && $3 == "allow" { print $2 }' "$c" > "$tf"
    vastaukset=$((vastaukset + $(_epic_report_answers "$af" "$tf")))
  done
  jq -nc --argjson v "$vastaukset" --argjson s "$sulut" --argjson l "$labelit" --argjson u "$unknown" \
    '{vastaukset: $v, sulut: $s, labelit: $l, tunnistamatta: $u}'
}

# epic_report_anomaly_key <message> — the fingerprint key: lower case, URLs and
# every digit run normalised, whitespace collapsed. The same anomaly in another
# child (#3 vs #7) or another epic is one key; a different kind of message is
# another.
epic_report_anomaly_key() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' \
    | sed -E -e 's#https?://[^ )]+#<url>#g' -e 's/[0-9]+/n/g' \
    | tr -s '[:space:]' ' ' | sed -E 's/^ +| +$//g'
}

# _epic_report_anomaly_body <anomaly-json> <owner/repo> <epic> <fingerprint>
# Named fields only (allowlist-output).
_epic_report_anomaly_body() {
  local a="$1" or="$2" n="$3" fp="$4" laji viesti lapsi lrepo pr ts seq
  laji="$(jq -r '.laji' <<<"$a")"; viesti="$(jq -r '.viesti // ""' <<<"$a")"
  lapsi="$(jq -r '.lapsi // ""' <<<"$a")"; lrepo="$(jq -r '.lapsi_repo // ""' <<<"$a")"
  pr="$(jq -r '.pr_url // ""' <<<"$a")"; ts="$(jq -r '.ts // ""' <<<"$a")"
  seq="$(jq -r '.seq // ""' <<<"$a")"
  cat <<EOF
## Tavoite

Selvitä ja korjaa runnerin poikkeama, jonka epicin tapahtumaloki kirjasi valvotussa epicissä $or#$n (https://github.com/$or/issues/$n). Poikkeama on runnerin oma: se tarkoittaa, että runner toimi tavalla, jota sen ei pitäisi.

- **Laji:** \`$laji\`
- **Havainto:** $viesti
$( [ -n "$lapsi" ] && printf -- '- **Lapsi:** %s#%s\n' "${lrepo:-$or}" "$lapsi" )$( [ -n "$pr" ] && printf -- '- **PR:** %s\n' "$pr" )- **Kirjattu:** $ts (lokirivi $seq)

## Hyväksyntäkriteerit

- [ ] Poikkeaman syy on selvitetty runnerin koodista, ja syy on korjattu tai kirjattu tietoiseksi rajaukseksi.
- [ ] Korjaukselle on testi.

## Rajaukset

- Vain tämä poikkeamatyyppi. Sama poikkeama toisessa lapsessa tai toisessa epicissä tunnistetaan sormenjäljestä, joten siitä ei synny uutta issueta.
- Kirjattu automaattisesti epicin valvontaraportista: issue ei saa poimintalabeleita, vaan ihminen päättää jatkosta. Lisää poimintalabel itse, jos haluat runnerin korjaavan poikkeaman.
- Jos poikkeama osoittautuu vääräksi, sulje issue tilaan *not planned*, niin sama poikkeama ei avaa sitä uudelleen.

$(finding_marker "$RUNNER_ANOMALY_KIND" "$fp")
EOF
}

# epic_report_file_anomalies_now <defect-repo> <owner/repo> <epic> <metrics-file>
# File every anomaly of the metrics as an issue in <defect-repo>, one per
# fingerprint. Prints "<seq>\t<result>" per anomaly (finding_issue_apply's
# result, or FAILED). rc 1 when the index could not be read (nothing written).
# No timeout of its own: epic_report_file_anomalies bounds the whole call.
epic_report_file_anomalies_now() {
  local drepo="$1" or="$2" n="$3" mf="$4" index a laji viesti seq fp key title body res short
  index="$(mktemp "${TMPDIR:-/tmp}/epic-report-idx.XXXXXX")" || return 1
  if ! finding_issues_index "$drepo" "$RUNNER_ANOMALY_LABEL" "$index"; then
    rm -f "$index"
    echo "epic-report: listing the $RUNNER_ANOMALY_LABEL issues of $drepo failed — nothing filed" >&2
    return 1
  fi
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    laji="$(jq -r '.laji' <<<"$a")"; viesti="$(jq -r '.viesti // ""' <<<"$a")"
    seq="$(jq -r '.seq' <<<"$a")"
    key="$(epic_report_anomaly_key "$viesti")"
    fp="$(finding_fingerprint "$RUNNER_ANOMALY_KIND" "$laji" "$key")"
    short="$(printf '%s' "$viesti" | cut -c1-90)"
    [ "${#viesti}" -gt 90 ] && short="$short…"
    title="Runnerin poikkeama ($laji): $short"
    body="$(_epic_report_anomaly_body "$a" "$or" "$n" "$fp")"
    # Only RUNNER_ANOMALY_LABEL, never a pickup label or an assignee.
    if res="$(finding_issue_apply "$drepo" "$index" "$RUNNER_ANOMALY_KIND" "$fp" "$title" "$body" \
                "$RUNNER_ANOMALY_LABEL" "Sama runnerin poikkeama toistui epicissä $or#$n.")"; then
      printf '%s\t%s\n' "$seq" "$res"
    else
      printf '%s\tFAILED\n' "$seq"
    fi
  done <<EOF
$(jq -c '.anomalies[]?' "$mf" 2>/dev/null)
EOF
  rm -f "$index"
  return 0
}

# epic_report_file_anomalies <owner/repo> <epic> <metrics-file> <timeout-bin>
#                            <defect-repo>
# The bounded entry: an empty <defect-repo> or no anomaly => no gh call, prints
# nothing. Otherwise the "<seq>\t<result>" lines; a failure is
# logged on stderr and never fails the report.
epic_report_file_anomalies() {
  local or="$1" n="$2" mf="$3" tb="$4" drepo="${5:-}"
  [ -n "$drepo" ] || return 0
  if ! printf '%s' "$drepo" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'; then
    _epic_report_say "runner defect repo is not owner/repo: $drepo — anomalies not filed"
    return 0
  fi
  [ "$(jq '.anomalies | length' "$mf" 2>/dev/null)" -gt 0 ] 2>/dev/null || return 0
  # external-timeout: the index read and every issue write, bounded as a whole.
  "$tb" --kill-after=5 180 bash -c '
      . "$1/epic-report.sh"
      epic_report_file_anomalies_now "$2" "$3" "$4" "$5"' \
      _ "$_EPIC_REPORT_LIB_DIR" "$drepo" "$or" "$n" "$mf" </dev/null \
    || _epic_report_say "$or#$n anomaly issues in $drepo failed or timed out"
  return 0
}

# _EPIC_REPORT_BODY_JQ — pure. Input: {m: metrics, i: interventions,
# filed: {"<seq>": result}, drepo, or, partial}. Output: the comment markdown.
_EPIC_REPORT_BODY_JQ='
def dur: if . == null then "ei mitattu" else
  (. | floor) as $s | ($s / 86400 | floor) as $d | (($s % 86400) / 3600 | floor) as $h
  | (($s % 3600) / 60 | floor) as $mi
  | ([ (if $d > 0 then "\($d) d" else empty end), (if $h > 0 then "\($h) h" else empty end),
       "\($mi) min" ] | join(" ")) end;
.m as $m | .i as $i | (.filed // {}) as $f
| ([ "## Valvontaraportti", "", $marker, "",
     "Epic suljettiin \($m.closed_at). Raportti on koottu epicin tapahtumalokista ja GitHubin tapahtumista sulkuhetkellä. Se ei päätä eikä käynnistä mitään.",
     "",
     "**Kokonaiskesto:** \($m.duration_s | dur) "
       + (if $m.start_kind == "poiminta" then "(ensimmäisestä poiminnasta \($m.start) sulkuun)"
          else "(ensimmäisestä lokirivistä \($m.start) sulkuun: lokissa ei ole poimintaa)" end),
     "",
     "### PR:ien odotus mergevalmiista mergeen",
     "" ]
   + (if ($m.prs | length) == 0 then ["Lokissa ei ole mergettyjä PR:iä."]
      else ["| Lapsi | PR | Odotus |", "|---|---|---|"]
           + [ $m.prs[] | "| \(if .lapsi then "#\(.lapsi)" else "–" end) | \(.pr_url) | "
                 + (if .wait_s == null then "ei mitattu (mergevalmiutta ei havaittu lokissa)"
                    else (.wait_s | dur) end) + " |" ]
           + ["", "Odotus on mitattu pollerin kierroksen tarkkuudella."] end)
   + [ "", "### Ihmisen väliintulot: \($i.vastaukset + $i.sulut + $i.labelit)", "",
       "- Vastaukset tarkennuskysymyksiin: \($i.vastaukset)",
       "- Käsin tehdyt sulut: \($i.sulut)",
       "- Labelimuutokset: \($i.labelit)" ]
   + (if ($i.tunnistamatta // 0) > 0 then
        ["- Toimet, joiden tekijää ei voitu tunnistaa ihmiseksi tai automaatioksi: \($i.tunnistamatta)"]
      else [] end)
   + [ "", "### Automaattiset toimet peruttavuusluokittain", "" ]
   + (if (([$m.actions[]] | add // 0) + ($m.failed | length)) == 0 then ["Valvonta ei tehnyt automaattisia toimia."]
      else [ $m.actions | to_entries[] | "- \(.key): \(.value)" ]
           + [ $m.failed | to_entries[] | "- epäonnistuneet (\(.key)): \(.value)" ] end)
   + [ "", "### Runnerin poikkeamat: \($m.anomalies | length)", "" ]
   + (if ($m.anomalies | length) == 0 then ["Lokissa ei ole runnerin poikkeamia."]
      else [ $m.anomalies[] | ($f["\(.seq)"] // null) as $r
             | "- \(.ts) `\(.laji)`\(if .lapsi then " lapsi #\(.lapsi)" else "" end): \(.viesti)"
               + (if $r == null then ""
                  elif ($r | test("^(created|exists|reopened|updated|dismissed) #[0-9]+$")) then
                    " — \($drepo)#\($r | sub("^[a-z]+ #"; ""))"
                  else " — issuen kirjaus epäonnistui" end) ]
           + [ "", (if $drepo == "" then
                      "Poikkeamia ei kirjattu issueiksi: koneelle ei ole asetettu runnerin repoa (`RUN_ISSUES_RUNNER_DEFECT_REPO`)."
                    else "Poikkeamat kirjataan issueiksi repoon \($drepo) ilman poimintalabeleita." end) ] end)
  ) | join("\n")'

# epic_report_body <metrics-json> <interventions-json> <filed-tsv> <defect-repo>
# — the comment.
epic_report_body() {
  local m="$1" i="$2" filed="$3" drepo="${4:-}" fj
  fj="$(printf '%s\n' "$filed" | jq -R -s -c '
    [split("\n")[] | select(contains("\t")) | split("\t") | {(.[0]): .[1]}] | add // {}')"
  jq -nr --argjson m "$m" --argjson i "$i" --argjson f "$fj" \
    --arg drepo "$drepo" --arg marker "$EPIC_REPORT_MARKER" \
    '{m: $m, i: $i, filed: $f} | '"$_EPIC_REPORT_BODY_JQ"
}

# _epic_report_post <owner/repo> <epic> <body-file> <timeout-bin> — one comment.
# A timeout after GitHub accepted the write is safe: the marker check of the
# next try finds the comment (idempotent-retry).
_epic_report_post() {
  local or="$1" n="$2" bf="$3" tb="$4" in
  in="$bf.json"
  jq -n --rawfile b "$bf" '{body: $b}' > "$in" 2>/dev/null || return 1
  "$tb" --kill-after=5 60 bash -c '
      declare -F gha_with_token >/dev/null 2>&1 || . "$1/github-app-auth.sh"
      gha_with_token gh api --method POST "repos/$2/issues/$3/comments" --input "$4" >/dev/null' \
      _ "$_EPIC_REPORT_LIB_DIR" "$or" "$n" "$in" 2>/dev/null </dev/null
}

# epic_report_on_close <owner/repo> <epic> <timeout-bin> [<partial 0|1>]
#                      [<defect-repo>]
# rc 0 = the report exists (written now, or found by its marker); rc 1 = nothing
# was written to the epic, retry next tick. Prints one status line on stdout.
epic_report_on_close() {
  local or="$1" n="$2" tb="$3" partial="${4:-0}" drepo="${5:-}" sf lf ca d rc=1 metrics inter filed child crepo cnum
  sf="$(epic_log_state_path "$or" "$n")" || { echo "virheellinen epic"; return 1; }
  lf="$(epic_log_path "$or" "$n")"
  ca="$(jq -r '.closed_at // empty' "$sf" 2>/dev/null)"
  [ -n "$ca" ] || { echo "sulkuhetki puuttuu tilasta"; return 1; }
  d="$(mktemp -d "${TMPDIR:-/tmp}/epic-report.XXXXXX")" || { echo "mktemp epäonnistui"; return 1; }
  # The claim label is lib/issue.sh's AUTO_CLAIMED_LABEL; issue.sh sets
  # -euo pipefail, so it is read in a subshell instead of sourced here.
  AUTO_CLAIMED_LABEL_FOR_REPORT="$( (. "$_EPIC_REPORT_LIB_DIR/issue.sh" >/dev/null 2>&1; printf '%s' "${AUTO_CLAIMED_LABEL:-auto-claimed}") )"

  if ! _epic_report_activity "$or" "$n" "$tb" "$d/0-epic.act.json"; then
    echo "epicin kommenttien tai tapahtumien luku epäonnistui"
  elif jq -e --arg mk "$EPIC_REPORT_MARKER" 'any(.comments[]; (.body // "") | contains($mk))' \
         "$d/0-epic.act.json" >/dev/null 2>&1; then
    # Already reported; the anomaly issues are idempotent, so a try that died
    # between the post and the filing completes them here.
    if metrics="$(epic_report_metrics "$lf" "$ca")"; then
      printf '%s' "$metrics" > "$d/metrics.json"
      epic_report_file_anomalies "$or" "$n" "$d/metrics.json" "$tb" "$drepo" >/dev/null
    fi
    echo "raportti oli jo epicillä"
    rc=0
  elif ! metrics="$(epic_report_metrics "$lf" "$ca")" || [ -z "$metrics" ]; then
    echo "tapahtumaloki puuttuu tai on lukukelvoton"
  else
    printf '%s' "$metrics" > "$d/metrics.json"
    rc=0
    while IFS=$'\t' read -r crepo cnum; do
      [ -n "$crepo" ] && [ -n "$cnum" ] || continue
      if ! _epic_report_activity "$crepo" "$cnum" "$tb" "$d/c-${crepo%%/*}__${crepo#*/}__$cnum.act.json"; then
        echo "lapsen $crepo#$cnum tapahtumien luku epäonnistui"
        rc=1; break
      fi
    done <<EOF
$(jq -r '(.children // [])[] | "\(.repo)\t\(.number)"' "$sf" 2>/dev/null)
EOF
    if [ "$rc" = 0 ]; then
      if ! inter="$(epic_report_interventions "$d" "$metrics" "$partial" "$tb")"; then
        echo "ihmisen väliintuloja ei voitu tunnistaa: $inter"
        rc=1
      else
        filed="$(epic_report_file_anomalies "$or" "$n" "$d/metrics.json" "$tb" "$drepo")"
        epic_report_body "$metrics" "$inter" "$filed" "$drepo" > "$d/body.md"
        if [ -s "$d/body.md" ] && _epic_report_post "$or" "$n" "$d/body.md" "$tb"; then
          echo "raportti kirjattu"
        else
          echo "raportin kirjoitus epäonnistui"
          rc=1
        fi
      fi
    fi
  fi
  rm -rf "$d"
  return "$rc"
}
