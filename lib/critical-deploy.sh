#!/usr/bin/env bash
# lib/critical-deploy.sh — immediate production deploy of a critical fix after
# its merge (issue #506).
#
# WHY. pr-watch.sh ends its work at the merge; a critical bug fix then waits for
# a human like everything else. A deploy always ships the WHOLE default branch,
# so the critical label alone is not enough: if anything else was merged since
# the last deploy, the fix would carry it to production. This module deploys only
# when every commit between production and the default branch comes from a PR
# whose issue a HUMAN marked with the repo's immediate-deploy label.
#
# Configuration is per repo in the watchlist (scalars, read with
# poller_watchlist_repo_value): deploy_command, deploy_health_url,
# deploy_production_commit_command, deploy_immediate_label. With none of them
# set the module is a silent no-op (no gh call, nothing on disk); with only some
# set it records ONE huomio per merge and deploys nothing.
#
# Conditions (critical_deploy_evaluate — the ONE implementation; both trigger
# paths in pr-watch.sh call it):
#   label            the merged PR's issue carries the label
#   lisaaja          the label's newest adder passes lib/epic-supervise.sh's
#                    trust rule (human with write access, not a Bot or the
#                    runner's App) and is not the runner's own login
#                    (critical_label_added_by_human — also used for every PR in
#                    the window, so the rule exists once)
#   tuotannon_commit the production commit can be read (bounded command, hex sha)
#   ikkuna           production...default branch holds only commits of merged
#                    PRs whose issues carry the same human-added label, and the
#                    merged PR's commit is among them
# After the deploy and the health check, production is read again and must be
# the judged head: a deploy that shipped a newer, unjudged branch tip is a
# failed deploy (tuotannon_commit), not a success.
# Every read failure is a SKIP (fail-closed, server-state-guard).
#
# Idempotence (idempotent-retry + atomic-write): the marker directory
# <log-dir>/deploy/<owner>__<repo>/pr-<N>-<merge-sha> is created with ONE mkdir
# before anything is evaluated or run, so the same merge never deploys — or
# records its skip — twice, whichever path saw it first. A failed deploy keeps
# its marker: no automatic retry, no rollback; a human takes it from the comment.
#
# Records (allowlist-output): the repo's JSONL log
# <log-dir>/deploy/<owner>__<repo>.jsonl, the epic's event log when the issue is
# an epic child (epic_log_append), and a PR comment. A done or failed deploy's
# epic log line carries tiedot.toimi/peruttavuus, the class read from
# lib/epic-supervise.sh's action table (row vie_tuotantoon), so the epic report
# counts it; a skipped one does not. All three are built from
# named fields; the deploy command's output goes to stderr (the watcher's own
# log) only, because it can contain secrets.
#
# External calls are all bounded (external-timeout): the two operator commands
# through preflight_timeout_bin (no timeout binary = not deployed), curl with
# --max-time and an overall deadline, gh through the caller's wrapper.
#
# Requires lib/poller-config.sh, lib/tick-log.sh, lib/paths.sh, lib/epic-log.sh,
# lib/runner-pr.sh, lib/epic-supervise.sh, lib/pr-watch-lib.sh and
# preflight_timeout_bin (lib/preflight.sh); sources the first seven itself when
# missing. Defines functions only; no `set`, no top-level work.

_CRITICAL_DEPLOY_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
declare -F poller_watchlist_repo_value >/dev/null 2>&1 || . "$_CRITICAL_DEPLOY_LIB_DIR/poller-config.sh"
declare -F default_log_dir >/dev/null 2>&1 || . "$_CRITICAL_DEPLOY_LIB_DIR/paths.sh"
declare -F json_line_append >/dev/null 2>&1 || . "$_CRITICAL_DEPLOY_LIB_DIR/tick-log.sh"
declare -F epic_log_append >/dev/null 2>&1 || . "$_CRITICAL_DEPLOY_LIB_DIR/epic-log.sh"
declare -F runner_branch_issue >/dev/null 2>&1 || . "$_CRITICAL_DEPLOY_LIB_DIR/runner-pr.sh"
declare -F _epic_supervise_actor_verdict >/dev/null 2>&1 || . "$_CRITICAL_DEPLOY_LIB_DIR/epic-supervise.sh"
declare -F pr_watch_revisits >/dev/null 2>&1 || . "$_CRITICAL_DEPLOY_LIB_DIR/pr-watch-lib.sh"

# The watchlist keys, in the order a partial configuration names the missing ones.
CRITICAL_DEPLOY_KEYS="deploy_command deploy_health_url deploy_production_commit_command deploy_immediate_label"

_critical_deploy_log() {
  if declare -F log >/dev/null 2>&1; then
    log "critical-deploy: $*"
  else
    printf '%s critical-deploy: %s\n' "$(date -u +%FT%TZ)" "$*" >&2
  fi
}

# _critical_deploy_num <value> <default> — a positive integer or the default.
_critical_deploy_num() {
  case "${1-}" in ''|*[!0-9]*|0) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac
}

# _cd_gh <args…> — gh through the watcher's router when present (App token,
# rate-limit detection), else through the App wrapper, else bare. The module
# only issues `gh api` calls, which carry the repository in the path, so the
# router's --repo routing never applies to them.
_cd_gh() {
  if declare -F gh_route >/dev/null 2>&1; then
    gh_route "$@"
  elif declare -F gha_with_token >/dev/null 2>&1; then
    gha_with_token gh "$@"
  else
    gh "$@"
  fi
}

# critical_deploy_watchlist — the watchlist path pr-watch reads, resolved with
# the same candidates as the pollers, or nothing.
critical_deploy_watchlist() {
  poller_resolve_watchlist "${RUN_ISSUES_WATCHLIST:-}" \
    "$HOME/.config/run-issues/watchlist.json" \
    "$HOME/dotfiles/machine-studio/run-issues-watchlist.json" 2>/dev/null || true
}

# critical_deploy_config <watchlist> <repo-root> — read the four keys into
# CD_COMMAND, CD_HEALTH_URL, CD_PROD_COMMIT_COMMAND and CD_LABEL.
#   rc 0  all four set
#   rc 1  none set (not configured: a benign no-op)
#   rc 2  some set; CD_MISSING names the missing keys
critical_deploy_config() {
  local wl="${1-}" repo="${2-}" key val set=0 missing=""
  CD_COMMAND="" CD_HEALTH_URL="" CD_PROD_COMMIT_COMMAND="" CD_LABEL="" CD_MISSING=""
  for key in $CRITICAL_DEPLOY_KEYS; do
    val=$(poller_watchlist_repo_value "$wl" "$repo" "$key")
    [ "$val" = "@absent" ] && val=""
    if [ -z "$val" ]; then
      missing="${missing:+$missing }$key"
      continue
    fi
    set=$((set + 1))
    case "$key" in
      deploy_command) CD_COMMAND="$val" ;;
      deploy_health_url) CD_HEALTH_URL="$val" ;;
      deploy_production_commit_command) CD_PROD_COMMIT_COMMAND="$val" ;;
      deploy_immediate_label) CD_LABEL="$val" ;;
    esac
  done
  CD_MISSING="$missing"
  [ "$set" -eq 0 ] && return 1
  [ -n "$missing" ] && return 2
  return 0
}

# critical_deploy_runner_logins <repo-root> <owner/repo> — the logins that count
# as the runner, one per line: the App's slug (bare and with [bot]) when App
# mode is on, and the watcher's own bare `gh api user` login. The bare login is
# the runner too, because agents write with the machine's personal token (they
# never receive the App token). In personal-account mode that login is the
# maintainer's own, so a label they add cannot be told apart from the runner's
# and the deploy never starts — the fail-closed reading, recorded as such.
critical_deploy_runner_logins() {
  local repo="${1-}" or="${2-}" slug="" me=""
  if declare -F _issue_app_login >/dev/null 2>&1; then
    slug=$(_issue_app_login "$repo" origin "" "$or" 2>/dev/null || true)
  fi
  if [ -n "$slug" ]; then
    printf '%s\n%s[bot]\n' "$slug" "$slug"
  fi
  # An unread own login would let a runner-added label pass as human, so it is
  # a failure (rc 1), never an empty exclusion list.
  local tbin
  tbin=$(preflight_timeout_bin 2>/dev/null || true)
  [ -n "$tbin" ] || return 1
  me=$("$tbin" 30 gh api user --jq '.login' 2>/dev/null || true)
  [ -n "$me" ] || return 1
  printf '%s\n' "$me"
  return 0
}

# _cd_issue_has_label <owner/repo> <issue> <label> — rc 0 carries it, 1 does
# not, 2 the issue could not be read.
_cd_issue_has_label() {
  local or="$1" n="$2" label="$3" names
  names=$(_cd_gh api "repos/$or/issues/$n" --jq '[.labels[]?.name] | join("\n")' 2>/dev/null) || return 2
  printf '%s\n' "$names" | grep -qxF -- "$label" && return 0
  return 1
}

# critical_label_added_by_human <owner/repo> <issue> <label> <runner-logins>
# The label-adder trust rule is lib/epic-supervise.sh's (issue #505): the newest
# `labeled` event of <label> is read with _epic_supervise_label_event and its
# actor judged with _epic_supervise_actor_verdict — a human with admin, maintain
# or write access, not a Bot and not the runner's App. A deploy adds one
# condition on top, because it ships to production and agents write with the
# machine's personal token: the adder must not be one of <runner-logins>
# (newline-separated, critical_deploy_runner_logins). Prints the reason on refusal.
#   rc 0  a trusted human added it
#   rc 1  the adder is not trusted, or is the runner's own login
#   rc 2  the events or the adder's permission could not be read, or no
#         labeled event exists
critical_label_added_by_human() {
  local or="$1" n="$2" label="$3" runners="${4-}" tb ev id login type verdict
  tb=$(preflight_timeout_bin 2>/dev/null || true)
  if [ -z "$tb" ]; then
    printf 'aikarajaa ei voi asettaa: timeout-ohjelma puuttuu (issue #%s)' "$n"; return 2
  fi
  if ! ev=$(_epic_supervise_label_event "$or" "$n" "$tb" "$label"); then
    printf 'labelin tapahtumia ei voitu lukea (issue #%s)' "$n"; return 2
  fi
  if [ -z "$ev" ] || [ "$ev" = none ]; then
    printf 'labelin lisäystä ei löytynyt tapahtumista (issue #%s)' "$n"; return 2
  fi
  IFS=$'\t' read -r id login type <<<"$ev"
  verdict=$(_epic_supervise_actor_verdict "$or" "$login" "$type" "$tb")
  case "$verdict" in
    allow) ;;
    deny)
      printf 'labelin lisääjällä %s ei ole kirjoitusoikeutta tai se on botti tai runnerin App (issue #%s)' "${login:-?}" "$n"
      return 1 ;;
    *)
      printf 'labelin lisääjän %s oikeuksia ei voitu lukea (issue #%s)' "${login:-?}" "$n"
      return 2 ;;
  esac
  if [ -n "$runners" ] && printf '%s\n' "$runners" | grep -qxF -- "$login"; then
    printf 'labelin lisääjää %s ei voi erottaa runnerin tunnuksesta (issue #%s)' "$login" "$n"; return 1
  fi
  return 0
}

# _cd_bounded <seconds> <dir> <command> [env assignments…] — run an operator
# command with `bash -c` in <dir> under the timeout binary. rc 124 on timeout,
# rc 125 when no timeout binary exists (an unbounded call is not made).
_cd_bounded() {
  local secs="$1" dir="$2" cmd="$3" tbin
  shift 3
  tbin=$(preflight_timeout_bin 2>/dev/null || true)
  [ -n "$tbin" ] || return 125
  ( cd "$dir" && env "$@" "$tbin" -k 5 "$secs" bash -c "$cmd" )
}

# critical_deploy_prod_sha <repo-root> — print the production commit, or rc 1
# with the reason printed.
critical_deploy_prod_sha() {
  local repo="$1" secs out rc=0
  secs=$(_critical_deploy_num "${RUN_ISSUES_DEPLOY_COMMIT_TIMEOUT:-}" 60)
  out=$(_cd_bounded "$secs" "$repo" "$CD_PROD_COMMIT_COMMAND" </dev/null 2>/dev/null) || rc=$?
  case "$rc" in
    0) ;;
    124|137) printf 'tuotannon commitin selvitys aikakatkaistiin (%ss)' "$secs"; return 1 ;;
    125) printf 'aikarajaa ei voi asettaa: timeout-ohjelma puuttuu'; return 1 ;;
    *) printf 'tuotannon commitin selvitys epäonnistui (rc %s)' "$rc"; return 1 ;;
  esac
  out=$(printf '%s' "$out" | tr -d '[:space:]')
  if ! printf '%s' "$out" | grep -Eq '^[0-9a-fA-F]{7,40}$'; then
    printf 'tuotannon commitin selvitys ei palauttanut commit-tunnistetta'; return 1
  fi
  printf '%s' "$out"
}

# _cd_pr_issues <owner/repo> <pr> — the issue numbers a merged PR belongs to,
# one per line: its closing references plus the issue a runner branch names
# (auto-run/…-issue-<N>-…). rc 1 on a read failure.
_cd_pr_issues() {
  local or="$1" pr="$2" out q ref
  # shellcheck disable=SC2016  # GraphQL variables, not shell
  q='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){headRefName closingIssuesReferences(first:20){nodes{number}}}}}'
  out=$(_cd_gh api graphql -F owner="${or%%/*}" -F name="${or#*/}" -F number="$pr" -f query="$q" 2>/dev/null) || return 1
  jq -e '.data.repository.pullRequest' >/dev/null 2>&1 <<<"$out" || return 1
  ref=$(jq -r '.data.repository.pullRequest.headRefName // ""' <<<"$out" 2>/dev/null || true)
  {
    jq -r '.data.repository.pullRequest.closingIssuesReferences.nodes[]?.number' <<<"$out" 2>/dev/null
    runner_branch_issue "$ref"; echo
  } | grep -E '^[0-9]+$' | sort -un
}

# critical_deploy_evaluate <owner/repo> <repo-root> <pr> <issue> <merge-sha>
# Prints "OK <prod-sha> <head-sha>" or "SKIP <ehto> <syy>"; always rc 0.
# Needs critical_deploy_config to have filled CD_*.
critical_deploy_evaluate() {
  local or="$1" repo="$2" pr="$3" issue="$4" merge_sha="$5"
  local runners reason rc prod branch cmp status total shas head max sha prs p issues i
  local ok_issues=" " ok_prs=" " seen_merge=0

  # 1. label on the merged PR's issue
  if [ -z "$issue" ]; then
    echo "SKIP label PR:llä ei ole tunnettua issueta"; return 0
  fi
  rc=0; _cd_issue_has_label "$or" "$issue" "$CD_LABEL" || rc=$?
  case "$rc" in
    0) ;;
    1) echo "SKIP label issuella #$issue ei ole labelia $CD_LABEL"; return 0 ;;
    *) echo "SKIP label issueta #$issue ei voitu lukea"; return 0 ;;
  esac

  # 2. a human added it
  if ! runners=$(critical_deploy_runner_logins "$repo" "$or"); then
    echo "SKIP lisaaja runnerin omaa tunnusta ei voitu lukea"; return 0
  fi
  if ! reason=$(critical_label_added_by_human "$or" "$issue" "$CD_LABEL" "$runners"); then
    echo "SKIP lisaaja $reason"; return 0
  fi
  ok_issues="$ok_issues$issue "

  # 4. the production commit (checked before the window, which needs it)
  if ! prod=$(critical_deploy_prod_sha "$repo"); then
    echo "SKIP tuotannon_commit $prod"; return 0
  fi

  # 3. the window production...default branch
  branch=$(_cd_gh api "repos/$or" --jq '.default_branch // empty' 2>/dev/null || true)
  if [ -z "$branch" ]; then
    echo "SKIP ikkuna oletushaaraa ei voitu lukea"; return 0
  fi
  if ! cmp=$(_cd_gh api "repos/$or/compare/$prod...$branch" 2>/dev/null) \
     || ! status=$(jq -r '.status // empty' <<<"$cmp" 2>/dev/null) || [ -z "$status" ]; then
    echo "SKIP ikkuna vertailua $prod...$branch ei voitu lukea"; return 0
  fi
  case "$status" in
    identical) echo "SKIP ikkuna oletushaara on jo tuotannossa"; return 0 ;;
    ahead) ;;
    *) echo "SKIP ikkuna oletushaara ei ole tuotannon edellä (status $status)"; return 0 ;;
  esac
  max=$(_critical_deploy_num "${RUN_ISSUES_DEPLOY_MAX_COMMITS:-}" 50)
  total=$(jq -r '.total_commits // 0' <<<"$cmp" 2>/dev/null || echo 0)
  shas=$(jq -r '.commits[]?.sha' <<<"$cmp" 2>/dev/null || true)
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  if [ "$total" -gt "$max" ]; then
    echo "SKIP ikkuna ikkunassa on $total committia (katto $max)"; return 0
  fi
  if [ "$total" -eq 0 ] || [ "$(printf '%s\n' "$shas" | grep -c .)" -ne "$total" ]; then
    echo "SKIP ikkuna ikkunan committeja ei voitu lukea kokonaan"; return 0
  fi
  head=$(printf '%s\n' "$shas" | tail -n 1)
  for sha in $shas; do
    [ "$sha" = "$merge_sha" ] && seen_merge=1
    if ! prs=$(_cd_gh api "repos/$or/commits/$sha/pulls" \
          --jq '[.[] | select(.merged_at != null) | .number] | join(" ")' 2>/dev/null); then
      echo "SKIP ikkuna commitin ${sha:0:12} PR:ää ei voitu lukea"; return 0
    fi
    if [ -z "$prs" ]; then
      echo "SKIP ikkuna commit ${sha:0:12} ei kuulu mergettyyn PR:ään"; return 0
    fi
    for p in $prs; do
      case "$ok_prs" in *" $p "*) continue ;; esac
      if [ "$p" = "$pr" ]; then
        issues="$issue"
      elif ! issues=$(_cd_pr_issues "$or" "$p"); then
        echo "SKIP ikkuna PR:n #$p issueta ei voitu lukea"; return 0
      fi
      if [ -z "$issues" ]; then
        echo "SKIP ikkuna PR #$p (commit ${sha:0:12}) ei liity issueen"; return 0
      fi
      for i in $issues; do
        case "$ok_issues" in *" $i "*) continue ;; esac
        rc=0; _cd_issue_has_label "$or" "$i" "$CD_LABEL" || rc=$?
        case "$rc" in
          0) ;;
          1) echo "SKIP ikkuna PR:n #$p issuella #$i ei ole labelia $CD_LABEL"; return 0 ;;
          *) echo "SKIP ikkuna PR:n #$p issueta #$i ei voitu lukea"; return 0 ;;
        esac
        if ! reason=$(critical_label_added_by_human "$or" "$i" "$CD_LABEL" "$runners"); then
          echo "SKIP ikkuna PR #$p: $reason"; return 0
        fi
        ok_issues="$ok_issues$i "
      done
      ok_prs="$ok_prs$p "
    done
  done
  if [ "$seen_merge" != 1 ]; then
    echo "SKIP ikkuna PR:n merge-commit ${merge_sha:0:12} ei ole ikkunassa (jo tuotannossa?)"; return 0
  fi
  echo "OK $prod $head"
}

# _cd_epic_of <owner/repo> <issue> — print "<owner/repo> <epic>" when the issue's
# parent carries the `epic` label, else nothing. Best effort.
_cd_epic_of() {
  local or="$1" n="$2" out
  out=$(_cd_gh api "repos/$or/issues/$n/parent" 2>/dev/null) || return 0
  jq -r 'select([.labels[]?.name] | index("epic")) | select((.number | type) == "number")
         | ((.repository_url // "") | sub("^.*/repos/"; "")) + " " + (.number | tostring)' \
    <<<"$out" 2>/dev/null | awk -v d="$or" 'NF == 2 && $1 ~ /^[^\/]+\/[^\/]+$/ { print $1, $2; next } NF >= 1 { print d, $NF }'
}

# critical_deploy_outcome_class <laji> — the event class of a deploy outcome.
# The ONE place the class is chosen (single-rule); critical_deploy_record calls
# it, so no call site can pick a class of its own.
#
# The boundary: the deploy command, the health URL and the production commit
# command are all owned by the TARGET repo's configuration, so every way a
# deploy fails or is skipped is the target repo's problem that needs a human —
# `huomio`, which lib/epic-notify.sh announces. `runnerin_poikkeama` is reserved
# for unexpected states of the runner's own machinery (#504); lib/epic-report.sh
# files those as runner-anomaly issues in the runner's repo, so this module
# never produces it. An unknown laji is `huomio` (fail-closed: a human hears).
critical_deploy_outcome_class() {
  case "${1-}" in
    vienti_onnistui) echo eteneminen ;;
    *) echo huomio ;;
  esac
}

# critical_deploy_record <owner/repo> <pr> <issue> <laji> <ehto> <syy> <prod> <head>
# Write the outcome to the repo log, the epic log (epic child) and the PR.
critical_deploy_record() {
  local or="$1" pr="$2" issue="$3" laji="$4" ehto="$5" syy="$6" prod="$7" head="$8"
  local luokka taso line f epic body title act cls
  luokka=$(critical_deploy_outcome_class "$laji")
  case "$luokka" in eteneminen) taso=info ;; huomio) taso=warn ;; *) taso=error ;; esac
  f="${RUN_ISSUES_LOG_DIR:-$(default_log_dir)}/deploy/${or%%/*}__${or#*/}.jsonl"
  line=$(jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg taso "$taso" --arg laji "$laji" \
      --arg luokka "$luokka" --arg repo "$or" --arg pr "$pr" --arg issue "$issue" \
      --arg ehto "$ehto" --arg syy "$syy" --arg prod "$prod" --arg head "$head" \
    '{ts: $ts, taso: $taso, laji: $laji, luokka: $luokka, repo: $repo,
      pr: ($pr | tonumber? // null), issue: ($issue | tonumber? // null),
      ehto: $ehto, syy: $syy, prod_sha: $prod, head_sha: $head}')
  [ -n "$line" ] && json_line_append "$f" "$line"

  if [ -n "$issue" ]; then
    epic=$(_cd_epic_of "$or" "$issue")
    if [ -n "$epic" ]; then
      # A done or failed deploy is a supervision action: its class comes from
      # lib/epic-supervise.sh's table (single-rule), so the epic report counts
      # it. A skipped deploy is no action and carries no class.
      act=""; cls=""
      case "$laji" in
        vienti_onnistui|vienti_epaonnistui)
          if cls=$(epic_supervise_action_class vie_tuotantoon); then
            act=vie_tuotantoon
          else
            cls=""
            _critical_deploy_log "$or#$issue: no reversibility class for vie_tuotantoon in the action table; epic log line written without it"
          fi ;;
      esac
      epic_log_append "${epic% *}" "${epic#* }" "$(jq -nc --arg laji "$laji" --arg luokka "$luokka" \
          --arg syy "$syy" --arg ehto "$ehto" --arg pr "$pr" --arg prod "$prod" --arg head "$head" \
          --argjson lapsi "$issue" --arg toimi "$act" --arg cls "$cls" \
        '{laji: $laji, luokka: $luokka, lapsi: $lapsi, viesti: $syy,
          tiedot: ({pr: ($pr | tonumber? // null), ehto: $ehto, prod_sha: $prod, head_sha: $head}
                   + (if $toimi != "" and $cls != "" then {toimi: $toimi, peruttavuus: $cls} else {} end))}')" \
        >/dev/null 2>&1 || true
    fi
  fi

  case "$laji" in
    vienti_onnistui) title="Kriittinen korjaus vietiin tuotantoon" ;;
    vienti_epaonnistui) title="Kriittisen korjauksen vienti tuotantoon epäonnistui" ;;
    *) title="Kriittisen korjauksen välitön vienti ohitettu" ;;
  esac
  body="**$title**

- Ehto: \`${ehto:--}\`
- Syy: $syy
- Tuotannon commit ennen vientiä: \`${prod:--}\`
- Viety commit: \`${head:--}\`"
  case "$laji" in
    vienti_epaonnistui) body="$body

Vientiä ei yritetä uudelleen eikä peruta automaattisesti. Selvitä tilanne ja vie tarvittaessa käsin." ;;
    vienti_ohitettu) body="$body

Muutos odottaa tavallista, ihmisen käynnistämää vientiä." ;;
  esac
  _cd_gh api "repos/$or/issues/$pr/comments" -f body="$body" >/dev/null 2>&1 \
    || _critical_deploy_log "PR #$pr: comment could not be posted"
  return 0
}

# _cd_health <url> — poll until a 2xx or the deadline. rc 0 healthy.
_cd_health() {
  local url="$1" total interval deadline per now
  total=$(_critical_deploy_num "${RUN_ISSUES_DEPLOY_HEALTH_TIMEOUT:-}" 300)
  interval=$(_critical_deploy_num "${RUN_ISSUES_DEPLOY_HEALTH_INTERVAL:-}" 10)
  deadline=$(( $(date +%s) + total ))
  while :; do
    now=$(date +%s)
    per=$((deadline - now))
    [ "$per" -gt 0 ] || return 1
    [ "$per" -gt "$interval" ] && per="$interval"
    curl -fsS -o /dev/null --max-time "$per" "$url" 2>/dev/null && return 0
    now=$(date +%s)
    [ $((now + interval)) -lt "$deadline" ] || return 1
    sleep "$interval"
  done
}

# critical_deploy_run <owner/repo> <repo-root> <pr> <issue> <merge-sha>
# The whole flow for one merge, given a filled configuration. Always rc 0: the
# deploy is reported, it never changes the merge outcome.
critical_deploy_run() {
  local or="$1" repo="$2" pr="$3" issue="$4" merge_sha="$5"
  local marker res kind ehto syy prod head secs rc=0 out
  # Both triggers fire once per merge (the watcher's own merge, the first
  # SKIP_CLOSED), so a skip recorded here without a marker is not repeated —
  # and a skip that is only logged would never be seen at all.
  case "$merge_sha" in ''|*[!0-9a-fA-F]*)
    _critical_deploy_log "PR #$pr: merge commit unknown — not deploying"
    critical_deploy_record "$or" "$pr" "$issue" vienti_ohitettu mergen_commit \
      "mergen commitia ei saatu luettua GitHubista" "" ""
    return 0 ;;
  esac
  marker="${RUN_ISSUES_LOG_DIR:-$(default_log_dir)}/deploy/${or%%/*}__${or#*/}/pr-$pr-$merge_sha"
  mkdir -p "$(dirname "$marker")" 2>/dev/null || true
  if ! mkdir "$marker" 2>/dev/null; then
    [ -d "$marker" ] && return 0
    _critical_deploy_log "PR #$pr: idempotence marker could not be created — not deploying"
    critical_deploy_record "$or" "$pr" "$issue" vienti_ohitettu merkki \
      "viennin kertakäyttömerkkiä ei voitu luoda, joten vientiä ei tehty" "" "$merge_sha"
    return 0
  fi

  if [ -n "${CD_MISSING:-}" ]; then
    critical_deploy_record "$or" "$pr" "$issue" vienti_ohitettu asetukset \
      "vientiasetukset vajaat: $CD_MISSING" "" ""
    return 0
  fi

  res=$(critical_deploy_evaluate "$or" "$repo" "$pr" "$issue" "$merge_sha")
  kind="${res%% *}"
  if [ "$kind" != OK ]; then
    res="${res#SKIP }"
    ehto="${res%% *}"; syy="${res#* }"
    _critical_deploy_log "PR #$pr: deploy skipped ($ehto): $syy"
    critical_deploy_record "$or" "$pr" "$issue" vienti_ohitettu "$ehto" "$syy" "" ""
    return 0
  fi
  res="${res#OK }"; prod="${res%% *}"; head="${res#* }"

  secs=$(_critical_deploy_num "${RUN_ISSUES_DEPLOY_TIMEOUT:-}" 900)
  _critical_deploy_log "PR #$pr: deploying $head (production $prod)"
  out=$(_cd_bounded "$secs" "$repo" "$CD_COMMAND" \
        RUN_ISSUES_DEPLOY_SHA="$head" RUN_ISSUES_DEPLOY_PR="$pr" </dev/null 2>&1) || rc=$?
  # The command's output stays in the watcher's own log: it may hold secrets.
  [ -n "$out" ] && printf '%s\n' "$out" | tail -n 20 | sed 's/^/  deploy> /' >&2
  case "$rc" in
    0) ;;
    124|137) syy="vientikomento aikakatkaistiin (${secs}s)" ;;
    125) syy="aikarajaa ei voi asettaa: timeout-ohjelma puuttuu" ;;
    *) syy="vientikomento epäonnistui (rc $rc)" ;;
  esac
  if [ "$rc" -ne 0 ]; then
    critical_deploy_record "$or" "$pr" "$issue" vienti_epaonnistui vienti "$syy" "$prod" "$head"
    return 0
  fi
  if ! _cd_health "$CD_HEALTH_URL"; then
    critical_deploy_record "$or" "$pr" "$issue" vienti_epaonnistui terveys \
      "terveysosoite ei vastannut onnistuneesti aikarajan sisällä" "$prod" "$head"
    return 0
  fi
  # The deploy command ships the default branch as it is NOW, which may have
  # moved since the window was judged (RUN_ISSUES_DEPLOY_SHA is only offered to
  # it). Production must hold exactly the judged commit, or an unchecked merge
  # went out with it — read back, fail-closed.
  local after
  if ! after=$(critical_deploy_prod_sha "$repo"); then
    critical_deploy_record "$or" "$pr" "$issue" vienti_epaonnistui tuotannon_commit \
      "viennin jälkeen tuotannon commitia ei voitu tarkistaa: $after" "$prod" "$head"
    return 0
  fi
  if ! _cd_sha_eq "$after" "$head"; then
    critical_deploy_record "$or" "$pr" "$issue" vienti_epaonnistui tuotannon_commit \
      "tuotannossa on viennin jälkeen ${after}, tarkistettu commit oli ${head}: välissä on tarkistamattomia muutoksia" "$prod" "$head"
    return 0
  fi
  critical_deploy_record "$or" "$pr" "$issue" vienti_onnistui "" \
    "vienti, terveystarkistus ja tuotannon commitin tarkistus onnistuivat" "$prod" "$head"
  return 0
}

# _cd_sha_eq <a> <b> — rc 0 when two commit ids name the same commit: the
# shorter (at least 7 hex) is a case-insensitive prefix of the longer.
_cd_sha_eq() {
  local a b
  a=$(printf '%s' "${1-}" | tr 'A-F' 'a-f'); b=$(printf '%s' "${2-}" | tr 'A-F' 'a-f')
  [ "${#a}" -ge 7 ] && [ "${#b}" -ge 7 ] || return 1
  case "$a" in "$b"*) return 0 ;; esac
  case "$b" in "$a"*) return 0 ;; esac
  return 1
}

# critical_deploy_pending <repo-root> <owner/repo> <pr> <run-dir> — rc 0 while a
# run's closed PR still awaits its deploy decision: the repo carries deploy_*
# keys, no decision marker exists for the PR, and the watcher has not yet seen
# the PR closed (no SKIP_CLOSED classification in the run's state.jsonl). The
# poller's scan_finished holds the teardown on it, because the decision is made
# on the watcher's first SKIP_CLOSED and a torn-down run is never seen again
# (issue #506). Only a run the watcher revisits (pr_watch_revisits: completed
# or a needs-human handover) can be pending: any other finalised run is never
# classified again, so holding it would keep its worktree and branch forever
# for a decision nobody makes. Local reads only; an unconfigured repo is never
# pending.
critical_deploy_pending() {
  local repo="$1" or="${2-}" pr="$3" rd="$4" wl rc=0 m st why
  [ -n "$pr" ] || return 1
  st=$(jq -r '.status // ""' "$rd/run.json" 2>/dev/null) || st=""
  why=$(jq -r '.blocked_reason // ""' "$rd/run.json" 2>/dev/null) || why=""
  pr_watch_revisits "$st" "$why" || return 1
  wl=$(critical_deploy_watchlist)
  [ -n "$wl" ] || return 1
  critical_deploy_config "$wl" "$repo" || rc=$?
  [ "$rc" -eq 1 ] && return 1
  if [ -n "$or" ]; then
    for m in "${RUN_ISSUES_LOG_DIR:-$(default_log_dir)}/deploy/${or%%/*}__${or#*/}/pr-$pr-"*; do
      [ -d "$m" ] && return 1
    done
  fi
  [ "$(pr_last_decision "$rd/state.jsonl")" = SKIP_CLOSED ] && return 1
  return 0
}

# critical_deploy_maybe <repo-root> <owner/repo> <pr> <issue> [<merge-sha>]
# The entry point both pr-watch trigger paths call. An unconfigured repo returns
# before any gh call or disk write. An empty <owner/repo> is resolved from the
# clone's origin; an empty <merge-sha> is read from the PR (REST).
critical_deploy_maybe() {
  local repo="$1" or="$2" pr="$3" issue="$4" merge_sha="${5-}" wl rc=0
  wl=$(critical_deploy_watchlist)
  [ -n "$wl" ] || return 0
  critical_deploy_config "$wl" "$repo" || rc=$?
  [ "$rc" -eq 1 ] && return 0
  if [ -z "$or" ] && declare -F resolve_remote_to_owner_repo >/dev/null 2>&1; then
    or=$(resolve_remote_to_owner_repo "$repo" origin 2>/dev/null || true)
  fi
  if [ -z "$or" ]; then
    _critical_deploy_log "PR #$pr: owner/repo unknown — no deploy decision"; return 0
  fi
  if [ -z "$merge_sha" ]; then
    merge_sha=$(_cd_gh api "repos/$or/pulls/$pr" --jq '.merge_commit_sha // empty' 2>/dev/null || true)
  fi
  critical_deploy_run "$or" "$repo" "$pr" "$issue" "$merge_sha"
  return 0
}
