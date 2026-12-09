#!/usr/bin/env bash
# lib/epic-close.sh — the automatic close of a complete epic (issue #546).
#
# WHY. An epic whose every child was closed stayed open for good unless its
# final review ended in `criteria_met`: findings waited for a human behind
# epic-attention, the round cap only left a note, and without the automatic
# review nothing closed it at all. This module drives the loop to its end:
#
#   findings, rounds left   → every finding becomes a child of the epic (one
#                             native sub-issue each); the poller propagates the
#                             run labels, the children run, and the changed
#                             child set triggers the next review round (#507)
#   (a) criteria met        → close (the #446 / #527 behaviour)
#   (b) findings at the cap → ONE follow-up issue without run labels carrying
#       or legacy findings    the findings, a `huomio` event, then close
#   (c) no automatic review → close once every child was closed on an earlier
#                             tick too
#
# THE RULE IS ONE FUNCTION (single-rule): epic_auto_close_decision. The
# poller's epic pass (lib/epic.sh epic_process_one), the supervision's
# sulje_epic gate (lib/epic-supervise.sh) and epic-review.sh --close-on-met all
# ask it, on epic JSON read from GitHub in the same tick (server-state-guard) —
# never from a local file.
#
# Idempotent retry: every write is recognised from GitHub on the next tick, not
# from local state. A finding's child carries
#   <!-- run-issues:epic-finding epic=<N> round=<R> i=<K> -->
# in its body; a follow-up issue carries
#   <!-- run-issues:epic-followup epic=<N> round=<R> -->
# Order (atomic-write): the children and their links first, epic-attention off
# LAST — an interrupted conversion keeps the label, so the same child set is
# never re-reviewed by mistake; the follow-up issue first, the epic closed LAST.
#
# "Older than the feature" is deterministic, without a clock: a findings round
# whose comment carries no machine-readable findings block (written by
# epic-review.sh since #546) is legacy, and legacy findings never become
# runnable children — they go to a follow-up issue like (b).
#
# Defines functions only. Needs lib/epic.sh (sourced by it at the end) and
# lib/epic-write.sh (sourced here).

_EPIC_CLOSE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
declare -F epic_write_add_child >/dev/null 2>&1 || . "$_EPIC_CLOSE_LIB_DIR/epic-write.sh"
declare -F epic_auto_close_env_enabled >/dev/null 2>&1 || . "$_EPIC_CLOSE_LIB_DIR/epic-log.sh"

# The opt-out label on an epic, and the label a follow-up issue carries.
EPIC_KEEP_OPEN_LABEL="epic-keep-open"
EPIC_FOLLOWUP_LABEL="epic-followup"
# The machine-readable findings block epic-review.sh writes into a findings
# comment, right after the round marker. One line: base64 of a JSON array
# [{i, crit, desc}], so a "-->" inside a finding cannot end the comment.
EPIC_FINDINGS_BLOCK_PREFIX="<!-- run-issues:epic-findings"

# epic_all_closed_marker <children-fp> — the marker that records "every child
# of THIS child set was seen closed" (condition c's first tick). It is bound to
# the child-set fingerprint, not to the sticky epic-complete label: a child
# added after an earlier completion changes the fingerprint, so the close again
# needs two ticks that both see the new set closed.
epic_all_closed_marker() {
  printf '<!-- run-issues:epic-all-closed fp=%s -->' "$1"
}

# epic_auto_close_enabled [<epic-json-file>] — rc 0 when the automatic close is
# on: the machine setting (epic_auto_close_env_enabled, lib/epic-log.sh — the
# same reading the final notification's epic_ends_on_close uses). With an epic
# JSON, the epic's epic-keep-open label turns it off too.
epic_auto_close_enabled() {
  local f="${1:-}"
  epic_auto_close_env_enabled || return 1
  if [ -n "$f" ] && _epic_labels_have "$f" "$EPIC_KEEP_OPEN_LABEL"; then
    return 1
  fi
  return 0
}

# epic_review_findings_block <round> <findings> — the findings block line for a
# findings comment. <findings> is epic_review_findings' "crit|desc" lines.
epic_review_findings_block() {
  local data
  data="$(printf '%s\n' "$2" | jq -R -s -c '
    [split("\n")[] | select(length > 0) | index("|") as $p | select($p != null)
     | {crit: .[0:$p], desc: .[$p + 1:]}]
    | to_entries | map({i: (.key + 1), crit: .value.crit, desc: .value.desc}) | @base64' -r 2>/dev/null)"
  printf '%s round=%s data=%s -->' "$EPIC_FINDINGS_BLOCK_PREFIX" "$1" "$data"
}

# epic_fetch_json <repo-root> <N> [<owner/repo>] [<remote>] — the epic read
# for the close rule: fetch_issue_json, then a findings block is kept only in a
# comment whose author the comment trust rule of #343 trusts (the runner's App,
# or write access to the repo; lib/issue.sh). A findings block becomes child
# issue bodies, which the implementer runs without permission prompts — so a
# block from anyone else is an instruction channel. Only the block is removed
# from such a comment; the rest of the comment (its round marker included) is
# kept, so the round count does not depend on who could be resolved. Only
# authors of block-bearing comments are resolved (normally just the runner: one
# call, none in App mode). Prints the JSON; rc 1 when the fetch or the filter
# failed, or when an author's trust could not be read (a failed permission call,
# or App mode with the App's login unresolved): the caller treats the epic as
# unreadable this tick (fail-closed) instead of reading the runner's own
# findings as absent.
epic_fetch_json() {
  local repo="$1" n="$2" owner_repo="${3:-}" remote="${4:-origin}"
  local raw app_login="" logins login trusted="" rc
  raw="$(fetch_issue_json "$repo" "$n" "$owner_repo" "$remote" 2>/dev/null)" || return 1
  jq -e 'type == "object"' <<<"$raw" >/dev/null 2>&1 || return 1
  logins="$(jq -r --arg p "$EPIC_FINDINGS_BLOCK_PREFIX" \
    '[.comments[]? | select((.body // "") | contains($p)) | .author.login // ""] | unique | .[]' \
    <<<"$raw" 2>/dev/null)" || return 1
  if [ -n "$logins" ]; then
    app_login="$(_issue_app_login "$repo" "$remote" "" "$owner_repo")"
    # App mode on the origin remote but the App's login unresolved: the
    # runner's own blocks would read as untrusted. Unreadable, not "no".
    if [ -z "$app_login" ] && { [ -z "$remote" ] || [ "$remote" = "origin" ]; } \
       && declare -F gha_enabled >/dev/null 2>&1 && gha_enabled 2>/dev/null; then
      return 1
    fi
  fi
  while IFS= read -r login; do
    [ -n "$login" ] || continue
    if [ -n "$app_login" ] && [ "$login" = "$app_login" ]; then
      trusted="$trusted$login"$'\n'; continue
    fi
    rc=0; issue_author_can_write "$login" "$repo" "$remote" "" "$owner_repo" || rc=$?
    case "$rc" in
      0) trusted="$trusted$login"$'\n' ;;
      1) ;;
      *) return 1 ;;
    esac
  done <<<"$logins"
  jq --arg p "$EPIC_FINDINGS_BLOCK_PREFIX" --arg t "$trusted" '
    ($t | split("\n") | map(select(. != ""))) as $ok
    | .comments = [ .comments[]?
        | if ((.body // "") | contains($p) | not)
             or ((.author.login // "") as $l | $ok | index($l) != null)
          then .
          else .body |= gsub("<!-- run-issues:epic-findings [^>]*-->"; "")
             # anything block-like the strip did not remove: drop the comment
             | select((.body // "") | contains($p) | not)
          end ]' <<<"$raw" 2>/dev/null
}

# _EPIC_FINDINGS_JQ — `findings_of($r)`: round R's findings array from the
# block, or null when no comment carries a readable block for that round. The
# epic JSON must come from epic_fetch_json: that read strips blocks written by
# untrusted authors; this jq does not see who wrote a comment.
_EPIC_FINDINGS_JQ='
def findings_of($r):
  [ .comments[]? | (.body // "")
    | select(contains("<!-- run-issues:epic-findings round=\($r) "))
    | (try (capture("<!-- run-issues:epic-findings round=[0-9]+ data=(?<d>[A-Za-z0-9+/=]*) -->").d
            | @base64d | fromjson) catch null)
    | select(type == "array") ] | last;
'

# epic_review_findings_read <epic-json-file> <round> — print round R's findings
# as a compact JSON array; rc 1 (nothing printed) when there is no block.
epic_review_findings_read() {
  local out
  out="$(jq -c --argjson r "$2" "$_EPIC_FINDINGS_JQ"'findings_of($r) // empty' "$1" 2>/dev/null)" || out=""
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# epic_auto_close_decision <epic-json-file> <children-fp> <announced-now> [<review-on>]
# THE close rule (single-rule). Pure: reads the epic JSON (GitHub's state, read
# by the caller this tick) and the environment, writes nothing. The caller has
# established that every child is closed. <review-on> defaults to
# RUN_ISSUES_EPIC_AUTO_REVIEW == 1; epic-review.sh passes 1 (it IS the review).
# Prints one line:
#
#   off                   the automatic close is off (setting or epic-keep-open)
#   close a <R>           round R met the criteria for this child set
#                         (epic_review_close_ready says ready)
#   close b <R> <why>     findings that will not become children: <why> is
#                         `cap` (round R is at the cap), `legacy` (no findings
#                         block: the round predates #546) or `noreview` (the
#                         automatic review is off, so no round would follow)
#   close c 0             the automatic review is off and every child of this
#                         child set was closed on an earlier tick too (the
#                         epic carries epic_all_closed_marker for <children-fp>,
#                         written by an earlier tick)
#   convert <R>           round R's findings are held, rounds are left: make
#                         them children
#   wait <state> <R>      nothing to do yet; <state> is the close gate's
#                         vocabulary (missing / stale / held / findings /
#                         capped / unreadable) or `first_tick` / `review`
epic_auto_close_decision() {
  local f="$1" fp="${2:-}" announced="${3:-0}" review_on="${4:-}"
  local gate info lr res held block complete rs max
  [ -n "$review_on" ] || { [ "${RUN_ISSUES_EPIC_AUTO_REVIEW:-0}" = "1" ] && review_on=1 || review_on=0; }
  if ! epic_auto_close_enabled "$f"; then echo "off"; return 0; fi

  gate="$(epic_review_close_ready "$f" "$fp")"
  if [ "${gate%% *}" = "ready" ]; then echo "close a ${gate#* }"; return 0; fi

  info="$(jq -r --arg legacy "$EPIC_REVIEW_MARKER" --arg heading "$EPIC_REVIEW_FINDINGS_HEADING" \
      "$_EPIC_REVIEW_ROUNDS_JQ$_EPIC_FINDINGS_JQ"'
    select(type == "object")
    | review_rounds($legacy; $heading) as $rounds
    | (if any(.labels[]?; .name == "epic-attention") then 1 else 0 end) as $held
    | (if any(.labels[]?; .name == "epic-complete") then 1 else 0 end) as $complete
    | if ($rounds | length) == 0 then "0 none \($held) 0 \($complete)"
      else ($rounds | max_by(.round)) as $last
      | (if ((findings_of($last.round) // []) | length) > 0 then 1 else 0 end) as $block
      | "\($last.round) \($last.result) \($held) \($block) \($complete)" end' "$f" 2>/dev/null)" || info=""
  read -r lr res held block complete <<<"$info"
  case "$lr" in ''|*[!0-9]*) echo "wait unreadable 0"; return 0 ;; esac

  if [ "$review_on" != "1" ]; then
    if [ "$res" = "findings" ] && [ "$held" = "1" ]; then echo "close b $lr noreview"; return 0; fi
    if [ -n "$fp" ] && [ "$complete" = "1" ] && [ "$announced" != "1" ] \
       && jq -e --arg m "$(epic_all_closed_marker "$fp")" \
            'any(.comments[]?; (.body // "") | contains($m))' "$f" >/dev/null 2>&1; then
      echo "close c 0"; return 0
    fi
    echo "wait first_tick 0"; return 0
  fi

  [ -n "$fp" ] || { echo "wait unreadable 0"; return 0; }
  max="$(epic_review_max_rounds)"
  # Held findings first: while epic-attention is on, a conversion may be half
  # done (its first children already changed the child set), and finishing it
  # must win over the re-review that change would otherwise trigger.
  if [ "$res" = "findings" ] && [ "$held" = "1" ]; then
    if [ "$block" != "1" ]; then echo "close b $lr legacy"
    elif [ "$lr" -ge "$max" ]; then echo "close b $lr cap"
    else echo "convert $lr"; fi
    return 0
  fi
  rs="$(epic_review_round_state "$f" "$fp")"
  case "${rs%% *}" in
    none) echo "wait missing 0"; return 0 ;;
    due)  echo "wait review $lr"; return 0 ;;
  esac
  if [ "$res" = "findings" ]; then
    case "${rs%% *}" in
      cap|cap_noted) echo "close b $lr cap"; return 0 ;;
    esac
    echo "wait findings $lr"; return 0
  fi
  # criteria_met that does not prove this child set (stale) or is held: the
  # cycle review left both with a human (a met round is not a finding).
  case "${rs%% *}" in
    cap|cap_noted) [ "${gate%% *}" = "stale" ] && { echo "wait capped ${gate#* }"; return 0; } ;;
  esac
  echo "wait ${gate%% *} ${gate#* }"
}

# _epic_close_owner_repo <repo-root> <owner/repo> — the owner/repo to write to:
# the given one, or the one the working copy names (origin mode).
_epic_close_owner_repo() {
  if [ -n "${2:-}" ]; then printf '%s' "$2"; return 0; fi
  ( cd "$1" && gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null )
}

# epic_finding_title <epic> <round> <i> <crit> — a finding child's title. The
# prefix `Epicin #N löydös R.` names the round, so a half-done conversion is
# visible in the child list the poller already reads (epic_auto_close_convert_pending).
epic_finding_title() {
  printf 'Epicin #%s löydös %s.%s: %s' "$1" "$2" "$3" "$(printf '%s' "$4" | cut -c1-120)"
}

# epic_auto_close_convert_pending <epic> <epic-json-file> <children-tsv> <children-fp>
# rc 0 when the epic's findings conversion is due or half done: the close rule
# says `convert R` and fewer of the epic's children than round R has findings
# carry the round's title prefix without `wip` (a child whose link or release
# failed). Reads only what the caller already has — no GitHub call — so the
# poller can ask it for an epic whose children are open (an interrupted
# conversion would otherwise wait for every other child to close).
epic_auto_close_convert_pending() {
  local epic="$1" f="$2" children="$3" fp="$4" dec r want have=0 line
  dec="$(epic_auto_close_decision "$f" "$fp" 0)"
  case "$dec" in "convert "*) r="${dec#convert }" ;; *) return 1 ;; esac
  want="$(epic_review_findings_read "$f" "$r" | jq 'length' 2>/dev/null)" || want=0
  case "$want" in ''|*[!0-9]*) return 1 ;; esac
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    _epic_parse_child_line "$line"
    case "$REPLY_TITLE" in "Epicin #$epic löydös $r."*) ;; *) continue ;; esac
    _epic_csv_has "$REPLY_LABELS" wip && continue
    have=$((have + 1))
  done <<EOF
$children
EOF
  [ "$have" -lt "$want" ]
}

# epic_finding_marker <epic> <round> <i> — the marker a finding's child carries.
epic_finding_marker() {
  printf '<!-- run-issues:epic-finding epic=%s round=%s i=%s -->' "$1" "$2" "$3"
}

# epic_followup_marker <epic> <round> — the marker the follow-up issue carries.
epic_followup_marker() {
  printf '<!-- run-issues:epic-followup epic=%s round=%s -->' "$1" "$2"
}

# _epic_close_list_marked <owner/repo> <label> <state> <marker-prefix> — ONE
# REST listing of the repo's issues carrying <label> (CLAUDE.md §5.2: REST, not
# search; pull requests dropped), printed as a JSON array of {number, id, body}
# whose body contains <marker-prefix>. rc 2 on a failed read (fail-closed).
_epic_close_list_marked() {
  local raw
  raw="$(labels_gh api --paginate "repos/$1/issues?labels=$2&state=$3&per_page=100" 2>/dev/null)" || return 2
  printf '%s' "$raw" | jq -s -c --arg m "$4" '
    if length > 0 and all(.[]; type == "array") then . else error("not a list") end
    | [.[][] | select(type == "object" and .pull_request == null)
       | select((.body // "") | contains($m)) | {number, id, body: (.body // "")}]' 2>/dev/null || return 2
}

# _epic_finding_child_body <epic> <round> <max> <i> <crit> <desc> <out-file>
_epic_finding_child_body() {
  {
    epic_finding_marker "$1" "$2" "$4"; echo
    echo "## Tavoite"
    echo
    echo "Epicin #$1 loppukatselmus (kierros $2/$3) totesi, että hyväksyntäkriteeri ei täyty:"
    echo
    echo "> **$5**"
    echo
    echo "Löydös: $6"
    echo
    echo "## Hyväksyntäkriteerit"
    echo
    echo "- [ ] Kriteeri «$5» täyttyy, ja yllä kuvattu puute on korjattu."
    echo "- [ ] Muutos on testattu projektin olemassa olevien testauskäytäntöjen mukaisesti."
    echo
    echo "## Rajaukset"
    echo
    echo "- Koskee vain tätä löydöstä. Saman katselmuksen muut löydökset ovat omina alaissueinaan."
    echo "- Ei muuta epicin hyväksyntäkriteerejä. Kun alaissueet ovat valmiita, epicin seuraava katselmuskierros tarkistaa korjauksen."
  } > "$7"
}

# epic_auto_close_convert <repo-root> <epic> <owner/repo> <remote> <epic-json-file> <round>
# Make every finding of round R a child of the epic, then remove epic-attention.
# Idempotent: a finding whose marker is already on a sub-issue is skipped, and
# a marked child a previous tick left parked (created with wip, link or wip
# removal failed — epic_write_add_child rc 6) is found by one REST listing of
# the repo's open wip issues and finished instead of created again. The
# children carry no run label: the poller's propagation brings it. Sets
# EPIC_AUTO_CLOSE_CREATED (the numbers this call created). rc 0 every child in
# place and epic-attention removed; rc 1 anything failed — epic-attention stays,
# so the next tick retries and the child set is never re-reviewed half-made.
epic_auto_close_convert() {
  local repo="$1" epic="$2" or="$3" f="$5" r="$6"
  local findings subs parked max n i crit desc m hit num id body_file failed=0
  EPIC_AUTO_CLOSE_CREATED=""
  or="$(_epic_close_owner_repo "$repo" "$or")" || or=""
  [ -n "$or" ] || { _epic_log "epic #$epic: convert — owner/repo unresolved"; return 1; }
  findings="$(epic_review_findings_read "$f" "$r")" || { _epic_log "epic #$epic: convert — no findings block for round $r"; return 1; }
  subs="$(epic_write_read_sub_issues "$or" "$epic" 2>/dev/null)" || { _epic_log "epic #$epic: convert — sub-issues unreadable"; return 1; }
  parked="$(_epic_close_list_marked "$or" wip open "<!-- run-issues:epic-finding epic=$epic round=$r ")" \
    || { _epic_log "epic #$epic: convert — parked children unreadable"; return 1; }
  max="$(epic_review_max_rounds)"
  n="$(jq 'length' <<<"$findings")"
  body_file="$(mktemp "${TMPDIR:-/tmp}/epic-finding.XXXXXX")" || return 1
  i=0
  while [ "$i" -lt "$n" ]; do
    crit="$(jq -r --argjson i "$i" '.[$i].crit' <<<"$findings")"
    desc="$(jq -r --argjson i "$i" '.[$i].desc' <<<"$findings")"
    i=$((i + 1))
    m="$(epic_finding_marker "$epic" "$r" "$i")"
    # A parked child of an earlier, interrupted tick: finish it.
    hit="$(jq -r --arg m "$m" '[.[] | select(.body | contains($m))] | first | select(. != null) | "\(.number) \(.id)"' <<<"$parked")"
    if [ -n "$hit" ]; then
      read -r num id <<<"$hit"
      if ! jq -e --argjson n "$num" 'any(.[]; .number == $n)' >/dev/null 2>&1 <<<"$subs"; then
        if ! epic_write_link_sub_issue "$or" "$epic" "$id" 2>/dev/null; then
          _epic_log "epic #$epic: finding $r/$i — linking parked #$num failed"; failed=1; continue
        fi
      fi
      if ! labels_remove "$or" "$num" wip 2>/dev/null; then
        _epic_log "epic #$epic: finding $r/$i — releasing parked #$num failed"; failed=1; continue
      fi
      _epic_log "epic #$epic: finding $r/$i — finished parked child #$num"
      continue
    fi
    if jq -e --arg m "$m" 'any(.[]; .body | contains($m))' >/dev/null 2>&1 <<<"$subs"; then
      continue
    fi
    _epic_finding_child_body "$epic" "$r" "$max" "$i" "$crit" "$desc" "$body_file"
    if epic_write_add_child "$or" "$epic" "$(epic_finding_title "$epic" "$r" "$i" "$crit")" \
         "$body_file" "" "" >/dev/null 2>&1; then
      EPIC_AUTO_CLOSE_CREATED="${EPIC_AUTO_CLOSE_CREATED:+$EPIC_AUTO_CLOSE_CREATED }$EPIC_WRITE_ADDED_NUMBER"
      _epic_log "epic #$epic: finding $r/$i — child #$EPIC_WRITE_ADDED_NUMBER created"
    else
      _epic_log "epic #$epic: finding $r/$i — child write failed (${EPIC_WRITE_FAILED_STEP:-unknown})"
      failed=1
    fi
  done
  rm -f "$body_file"
  [ "$failed" -eq 0 ] || return 1
  if ! labels_remove "$or" "$epic" epic-attention 2>/dev/null; then
    _epic_log "epic #$epic: findings of round $r are children, but removing epic-attention failed"
    return 1
  fi
  _epic_log "epic #$epic: findings of round $r are children ($n), epic-attention removed"
  return 0
}

# _epic_close_findings_md <epic-json-file> <round> — the findings as markdown
# list lines: from the block, or (legacy) from the round's comment lines
# `- **crit** — desc`. Prints nothing when none can be read.
_epic_close_findings_md() {
  local f="$1" r="$2" fs
  if fs="$(epic_review_findings_read "$f" "$r")"; then
    jq -r '.[] | "- **\(.crit)** — \(.desc)"' <<<"$fs"
    return 0
  fi
  jq -r --arg legacy "$EPIC_REVIEW_MARKER" --arg heading "$EPIC_REVIEW_FINDINGS_HEADING" \
      --arg rp "$EPIC_REVIEW_ROUND_PREFIX" --argjson r "$r" '
    [ .comments[]? | (.body // "")
      | select(contains("\($rp)\($r) result=findings ")
               or (contains($legacy) and contains($heading))) ] | last // ""
    | split("\n")[] | select(test("^- \\*\\*.+\\*\\* — "))' "$f" 2>/dev/null || true
}

# _epic_close_review_url <epic-json-file> <round> — the URL of round R's review
# comment (the newest findings comment for a legacy marker), or nothing.
_epic_close_review_url() {
  jq -r --arg legacy "$EPIC_REVIEW_MARKER" --arg rp "$EPIC_REVIEW_ROUND_PREFIX" --argjson r "$2" '
    [ .comments[]? | select((.body // "") | contains("\($rp)\($r) ")
                            or contains($legacy)) | .url // empty ] | last // empty' "$1" 2>/dev/null || true
}

# epic_auto_close_followup <repo-root> <epic> <owner/repo> <epic-json-file> <round> <why>
# Make sure ONE follow-up issue "Epicin #N avoimet löydökset" exists for round
# R: labelled epic-followup, no run label, not a sub-issue (an open child would
# keep the epic open). Found again by its marker (one REST listing, open and
# closed), so a retry never makes a second. Prints its number; rc 1 on failure.
epic_auto_close_followup() {
  local repo="$1" epic="$2" or="$3" f="$4" r="$5" why="$6"
  local m found title body_file line num url max
  or="$(_epic_close_owner_repo "$repo" "$or")" || or=""
  [ -n "$or" ] || return 1
  m="$(epic_followup_marker "$epic" "$r")"
  found="$(_epic_close_list_marked "$or" "$EPIC_FOLLOWUP_LABEL" all "$m")" || return 1
  num="$(jq -r 'first | .number // empty' <<<"$found")"
  if [ -n "$num" ]; then printf '%s\n' "$num"; return 0; fi
  max="$(epic_review_max_rounds)"
  url="$(_epic_close_review_url "$f" "$r")"
  title="Epicin #$epic avoimet löydökset"
  body_file="$(mktemp "${TMPDIR:-/tmp}/epic-followup.XXXXXX")" || return 1
  {
    echo "$m"
    echo "## Tavoite"
    echo
    case "$why" in
      cap)      echo "Epicin #$epic loppukatselmus jätti löydöksiä, eikä uutta katselmuskierrosta voi ajaa, koska kierrosten enimmäismäärä ($max) täyttyi. Runner sulki epicin ja kokosi jäljelle jääneet löydökset tähän issueen." ;;
      legacy)   echo "Epicin #$epic loppukatselmus jätti löydöksiä ennen kuin runner osasi muuttaa löydökset alaissueiksi. Runner sulki epicin ja kokosi löydökset tähän issueen sen sijaan, että olisi käynnistänyt uusia ajoja." ;;
      *)        echo "Epicin #$epic katselmus jätti löydöksiä, eikä automaattinen katselmus ole käytössä, joten uutta kierrosta ei tule. Runner sulki epicin ja kokosi löydökset tähän issueen." ;;
    esac
    echo
    echo "**Löydökset (kierros $r):**"
    echo
    line="$(_epic_close_findings_md "$f" "$r")"
    if [ -n "$line" ]; then printf '%s\n' "$line"; else echo "- Löydöksiä ei voitu lukea katselmuskommentista; katso katselmus."; fi
    echo
    [ -z "$url" ] || { echo "Viimeisin katselmus: $url"; echo; }
    echo "## Hyväksyntäkriteerit"
    echo
    echo "- [ ] Jokaisesta löydöksestä on päätetty: korjataan (oma issue) tai hyväksytään sellaisenaan."
    echo
    echo "## Rajaukset"
    echo
    echo "- Tällä issuella ei ole ajolabeleita: runner ei aja sitä. Jatkosta päättää ihminen."
  } > "$body_file"
  labels_ensure "$or" "$EPIC_FOLLOWUP_LABEL" C5DEF5 "Suljetun epicin avoimet löydökset" >/dev/null 2>&1 || true
  if ! line="$(epic_write_create_issue "$or" "$title" "$body_file" "$EPIC_FOLLOWUP_LABEL" 2>/dev/null)"; then
    rm -f "$body_file"; return 1
  fi
  rm -f "$body_file"
  printf '%s\n' "${line%%$'\t'*}"
}

# epic_auto_close_text <ehto> <round> <why> <followup> — the close comment.
epic_auto_close_text() {
  local e="$1" r="$2" why="$3" fu="$4" t
  case "$e" in
    a) t="Runner sulki epicin automaattisesti (ehto a): kaikki alaissueet ovat kiinni, ja loppukatselmus (kierros $r) totesi hyväksyntäkriteerit täyttyneiksi nykyiselle alaissuejoukolle." ;;
    b) case "$why" in
         cap)    t="Runner sulki epicin automaattisesti (ehto b): kaikki alaissueet ovat kiinni, ja katselmuskierrosten enimmäismäärä täyttyi löydösten kanssa (kierros $r)." ;;
         legacy) t="Runner sulki epicin automaattisesti (ehto b): kaikki alaissueet ovat kiinni, ja katselmuksen löydökset (kierros $r) ovat ajalta ennen löydösten automaattista käsittelyä, joten niistä ei käynnistetty uusia ajoja." ;;
         *)      t="Runner sulki epicin automaattisesti (ehto b): kaikki alaissueet ovat kiinni, katselmus jätti löydöksiä (kierros $r), eikä automaattinen katselmus ole käytössä." ;;
       esac
       [ -z "$fu" ] || t="$t Jäljelle jääneet löydökset ovat jatkoissuessa #$fu, jolla ei ole ajolabeleita: sen jatko on ihmisen päätös." ;;
    c) t="Runner sulki epicin automaattisesti (ehto c): kaikki alaissueet olivat kiinni kahdella peräkkäisellä tarkistuksella, eikä automaattinen katselmus ole käytössä." ;;
  esac
  printf '%s Jos sulku oli ennenaikainen, avaa epic uudelleen ja lisää sille label `%s`. Sulku ei koske alaissueita.' "$t" "$EPIC_KEEP_OPEN_LABEL"
}

# epic_auto_close_close <repo-root> <epic> <owner/repo> <remote> <epic-json-file>
#                       <ehto> <round> <why> [<lead-text>]
# Close the epic on a `close` decision: for (b) the follow-up issue FIRST, then
# the close with a comment naming the condition (and the follow-up). Sets
# EPIC_AUTO_CLOSE_FOLLOWUP. rc 0 closed; rc 1 a write failed — the epic stays
# open (the safe direction) and the next tick retries without a second
# follow-up.
epic_auto_close_close() {
  local repo="$1" epic="$2" or="$3" remote="$4" f="$5" e="$6" r="$7" why="$8" lead="${9:-}" text
  EPIC_AUTO_CLOSE_FOLLOWUP=""
  if [ "$e" = "b" ]; then
    EPIC_AUTO_CLOSE_FOLLOWUP="$(epic_auto_close_followup "$repo" "$epic" "$or" "$f" "$r" "$why")" \
      || { EPIC_AUTO_CLOSE_FOLLOWUP=""; _epic_log "epic #$epic: follow-up issue write failed — not closing"; return 1; }
  fi
  text="$(epic_auto_close_text "$e" "$r" "$why" "$EPIC_AUTO_CLOSE_FOLLOWUP")"
  [ -z "$lead" ] || text="$lead $text"
  if ! close_issue_completed "$repo" "$epic" "$text" "$or" "$remote" >/dev/null 2>&1; then
    _epic_log "epic #$epic: automatic close ($e) failed"
    return 1
  fi
  _epic_log "epic #$epic: closed automatically (condition $e${EPIC_AUTO_CLOSE_FOLLOWUP:+, follow-up #$EPIC_AUTO_CLOSE_FOLLOWUP})"
  return 0
}

# epic_auto_close_log <repo-root> <owner/repo> <epic> <ehto> <round> <followup>
# The close into the epic's event log (RUN_ISSUES_EPIC_LOG=1): a `huomio`
# epic_jatkoissue when a follow-up issue was made (#509 notifies it), then the
# `eteneminen` epic_automaattisulku. A log failure never changes the outcome.
epic_auto_close_log() {
  [ "${RUN_ISSUES_EPIC_LOG:-0}" = "1" ] || return 0
  local or e="$4" r="$5" fu="$6"
  or="$(_epic_close_owner_repo "$1" "$2")" || or=""
  [ -n "$or" ] || return 0
  declare -F epic_log_append >/dev/null 2>&1 || . "$_EPIC_CLOSE_LIB_DIR/epic-log.sh"
  case "$r" in ''|*[!0-9]*) r=0 ;; esac
  if [ -n "$fu" ]; then
    epic_log_append "$or" "$3" "$(jq -nc --argjson r "$r" --argjson fu "$fu" '
      {laji: "epic_jatkoissue", luokka: "huomio",
       viesti: "Epicin löydökset siirrettiin jatkoissueen #\($fu) ilman ajolabeleita: jatko on ihmisen päätös",
       tiedot: {jatkoissue: $fu, kierros: $r}}')" >/dev/null 2>&1 || true
  fi
  epic_log_append "$or" "$3" "$(jq -nc --arg e "$e" --argjson r "$r" --arg fu "$fu" '
    {laji: "epic_automaattisulku", luokka: "eteneminen",
     viesti: "Runner sulki epicin automaattisesti (ehto \($e))",
     tiedot: ({ehto: $e, kierros: $r} + (if $fu != "" then {jatkoissue: ($fu | tonumber)} else {} end))}')" \
    >/dev/null 2>&1 || true
}

# epic_auto_close_log_convert <repo-root> <owner/repo> <epic> <round> <created>
epic_auto_close_log_convert() {
  [ "${RUN_ISSUES_EPIC_LOG:-0}" = "1" ] || return 0
  local or
  or="$(_epic_close_owner_repo "$1" "$2")" || or=""
  [ -n "$or" ] || return 0
  declare -F epic_log_append >/dev/null 2>&1 || . "$_EPIC_CLOSE_LIB_DIR/epic-log.sh"
  epic_log_append "$or" "$3" "$(jq -nc --argjson r "${4:-0}" --arg c "$5" '
    {laji: "epic_loydokset_lapsiksi", luokka: "eteneminen",
     viesti: "Katselmuksen (kierros \($r)) löydökset muutettiin epicin alaissueiksi",
     tiedot: {kierros: $r, lapset: [$c | split(" ")[] | select(length > 0) | tonumber]}}')" \
    >/dev/null 2>&1 || true
}

# epic_auto_close_apply <repo-root> <epic> <owner/repo> <remote> <epic-json-file> <decision>
# The poller's and epic-review.sh's applier of a decision: convert, or close
# (+ follow-up), and the event-log lines. `off` / `wait` do nothing (rc 0).
# rc 1 when a write failed (retried next tick).
epic_auto_close_apply() {
  local repo="$1" epic="$2" or="$3" remote="$4" f="$5" dec="$6" kind e r why
  read -r kind e r why <<<"$dec"
  case "$kind" in
    convert)
      epic_auto_close_convert "$repo" "$epic" "$or" "$remote" "$f" "$e" || return 1
      epic_auto_close_log_convert "$repo" "$or" "$epic" "$e" "$EPIC_AUTO_CLOSE_CREATED"
      return 0 ;;
    close)
      epic_auto_close_close "$repo" "$epic" "$or" "$remote" "$f" "$e" "$r" "${why:-}" || return 1
      epic_auto_close_log "$repo" "$or" "$epic" "$e" "$r" "$EPIC_AUTO_CLOSE_FOLLOWUP"
      return 0 ;;
  esac
  return 0
}
