#!/usr/bin/env bash
# lib/finding-issues.sh — audit findings to GitHub issues, deduplicated by a
# fingerprint (issue #339).
#
# An audit (security-audit.sh; the coherence audit of #342 next) produces
# findings. Each finding becomes ONE issue carrying a hidden marker with the
# finding's fingerprint, so the next audit recognises it:
#
#   <!-- run-issues:finding kind=<kind> fp=<fingerprint> -->
#
# The mechanism is audit-agnostic. An audit contributes only its kind (which is
# also the label the issues carry), its fingerprint key and its issue text; the
# fingerprint, the marker, the index, the dedup decision and the GitHub writes
# live here once, so two audits cannot drift into two notions of "the same
# finding".
#
# What happens to a finding (finding_issue_plan):
#
#   no issue with the fingerprint    create  — a new issue
#   an open issue                    exists  — nothing (also: the same finding
#                                              twice in one audit)
#   closed as completed              reopen  — the finding recurred after a fix
#   closed as not planned            dismissed — a human decided it is not a
#                                              finding; an audit does not
#                                              overrule that, ever
#   an open issue lacking some of    update  — the body is rewritten and a
#   the finding's ids (optional)               comment names the new ids
#
# A finding may carry a set of ids (a package version's advisories, #397). They
# ride in a second marker next to the first, so the next audit sees which ids
# the issue already covers:
#
#   <!-- run-issues:finding-ids fp=<fingerprint> ids=<id>,<id>,... -->
#
# finding_issue_supersede closes an issue a finding has replaced (a per-advisory
# issue of before #397) with a comment pointing at its replacement.
#
# The index is a REST label listing (state=all), never a search: the search
# connection can be blocked on its own (CLAUDE.md §5.2). Its cost is
# O(issues carrying the label), paid once per audit, not per finding (§5.4).
#
# Fingerprint: sha256 over "<source>|<location without line>|<key>", first 16
# hex. The line number is dropped because code moves; the key is a stable class
# (a scanner's rule or advisory id, the agent's category slug). An unstable
# fingerprint costs a duplicate issue, never a lost finding.
#
# Sourced; defines functions only and does no top-level work. Needs
# lib/labels.sh and lib/merge-gate.sh (sourced here if not yet loaded).

if ! declare -F _labels_repo_path >/dev/null 2>&1; then
  # shellcheck source=labels.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/labels.sh"
fi
if ! declare -F merge_gate_severity_rank >/dev/null 2>&1; then
  # shellcheck source=merge-gate.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/merge-gate.sh"
fi

# _finding_sha256 — sha256 hex of stdin (shasum on macOS, sha256sum elsewhere).
_finding_sha256() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 | awk '{print $1}'
  else sha256sum | awk '{print $1}'; fi
}

# finding_location_file <location> — the location without a trailing line or
# line range (`a/b.php:12`, `a/b.php:12-14`, `a/b.php:L12`) and without `./`.
finding_location_file() {
  printf '%s' "$1" | sed -E -e 's/^[[:space:]]+|[[:space:]]+$//g' -e 's#^\./##' \
    -e 's/:L?[0-9]+(-L?[0-9]+)?$//'
}

# finding_fingerprint <source> <location> <key> — 16 hex characters.
finding_fingerprint() {
  local src key loc
  src=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  loc=$(finding_location_file "$2")
  key=$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')
  printf '%s|%s|%s' "$src" "$loc" "$key" | _finding_sha256 | cut -c1-16
}

# finding_marker <kind> <fingerprint> — the hidden marker an issue body carries.
# finding_marker_present below reads the same shape: change the two together.
finding_marker() {
  printf '<!-- run-issues:finding kind=%s fp=%s -->' "$1" "$2"
}

# FINDING_MARKER_RE — the extended regex of finding_marker's output, for the
# readers (finding_marker_present). finding_issues_index's jq scan uses the
# same character classes.
FINDING_MARKER_RE='<!-- run-issues:finding kind=[a-z0-9-]+ fp=[0-9a-f]+ -->'

# finding_marker_present [<body>] — rc 0 when the issue body (the argument, or
# stdin without one) carries a finding marker, i.e. the issue was written by an
# audit (or the cycle review's observed defects), not by a human. The
# orchestrator's DISMISS gate (issue #481) closes only such issues.
finding_marker_present() {
  if [ "$#" -gt 0 ]; then
    printf '%s\n' "$1" | grep -qE "$FINDING_MARKER_RE"
  else
    grep -qE "$FINDING_MARKER_RE"
  fi
}

# finding_ids_marker <fingerprint> <ids-csv> — the marker of the ids an issue
# covers (finding_issue_plan's update).
finding_ids_marker() {
  printf '<!-- run-issues:finding-ids fp=%s ids=%s -->' "$1" "$2"
}

# finding_issues_index <owner/repo> <label> <index-file> — write every issue
# carrying <label> that has a finding marker, one TSV row per marker:
#   fingerprint  kind  number  state  title  ids
# ids: the issue's finding-ids marker for that fingerprint, else empty.
# state is open | closed | dismissed (closed as not planned). PRs are dropped
# (REST /issues returns them too). rc 1 if the listing failed: the caller must
# then write NOTHING — an empty index would turn every known finding into a
# duplicate.
finding_issues_index() {
  local owner_repo="$1" label="$2" index="$3" raw enc
  enc=$(jq -rn --arg s "$label" '$s|@uri' 2>/dev/null) || enc="$label"
  if ! raw=$(labels_gh api --paginate "repos/$owner_repo/issues?labels=$enc&state=all&per_page=100" 2>/dev/null); then
    return 1
  fi
  printf '%s' "$raw" | jq -r '
      .[]? | select(.pull_request | not)
      | . as $i
      | ($i.body // "") as $b
      | ([$b | scan("<!-- run-issues:finding-ids fp=([0-9a-f]+) ids=([^ >]*) -->") | {(.[0]): .[1]}]
         | add // {}) as $ids
      | $b | [scan("<!-- run-issues:finding kind=([a-z0-9-]+) fp=([0-9a-f]+) -->")][]
      | [.[1], .[0], ($i.number | tostring),
         (if $i.state == "open" then "open"
          elif ($i.state_reason // "") == "not_planned" then "dismissed"
          else "closed" end),
         ($i.title // "" | gsub("[\t\r\n]"; " ")),
         ($ids[.[1]] // "")]
      | @tsv' > "$index" 2>/dev/null || return 1
}

# finding_issue_plan <index-file> <kind> <fingerprint> [<ids-csv>] — prints one
# of "create", "exists <N>", "update <N>", "reopen <N>", "dismissed <N>". An open
# issue wins over a closed one with the same fingerprint (a human may have
# opened a fresh copy). update: <ids-csv> was given and the open issue does not
# cover all of it (finding_issue_ids).
finding_issue_plan() {
  local index="$1" kind="$2" fp="$3" ids="${4:-}" rows n
  rows=$(awk -F'\t' -v fp="$fp" -v k="$kind" '$1 == fp && $2 == k' "$index" 2>/dev/null)
  if [ -z "$rows" ]; then printf 'create'; return 0; fi
  n=$(printf '%s\n' "$rows" | awk -F'\t' '$4 == "open" { print $3; exit }')
  if [ -n "$n" ]; then
    if [ -n "$ids" ] && [ -n "$(finding_ids_missing "$ids" "$(finding_issue_ids "$index" "$kind" "$fp")")" ]; then
      printf 'update %s' "$n"
    else
      printf 'exists %s' "$n"
    fi
    return 0
  fi
  n=$(printf '%s\n' "$rows" | awk -F'\t' '$4 == "dismissed" { print $3; exit }')
  if [ -n "$n" ]; then printf 'dismissed %s' "$n"; return 0; fi
  n=$(printf '%s\n' "$rows" | awk -F'\t' 'NR == 1 { print $3 }')
  printf 'reopen %s' "$n"
}

# finding_issue_note <index-file> <kind> <fingerprint> <number> <title> [<ids>]
# — record that the finding now has an OPEN issue, so a second occurrence in
# the same audit plans "exists" instead of a second create or reopen.
finding_issue_note() {
  printf '%s\t%s\t%s\topen\t%s\t%s\n' "$3" "$2" "$4" "$(printf '%s' "$5" | tr '\t\r\n' '   ')" "${6:-}" >> "$1"
}

# finding_issue_ids <index-file> <kind> <fingerprint> — the ids the OPEN issues
# of the fingerprint cover, comma-separated (empty when none recorded).
finding_issue_ids() {
  awk -F'\t' -v fp="$3" -v k="$2" '$1 == fp && $2 == k && $4 == "open" { print $6 }' "$1" 2>/dev/null \
    | tr ',' '\n' | awk 'NF && !seen[$0]++' | paste -sd, -
}

# finding_ids_missing <ids-csv> <covered-csv> — the ids of the first list that
# the second lacks, comma-separated (empty when all are covered).
finding_ids_missing() {
  printf '%s\n' "$1" | tr ',' '\n' | awk -v c=",$2," 'NF && index(c, "," $0 ",") == 0 && !seen[$0]++' \
    | paste -sd, -
}

# finding_issue_close <owner/repo> <number> <comment> <state-reason>
# Close issue <number> as <state-reason> (completed | not_planned) with
# <comment>. The one place an issue is closed with a reason (single-rule):
# finding_issue_supersede and the orchestrator's DISMISS gate both call it.
# <owner/repo> may be empty: the API path then uses gh's {owner}/{repo}
# placeholders, filled from the cwd's git remote.
#
# Idempotent: the state is read first, and an issue that is already closed
# gets no comment and no PATCH (rc 0) — a retried close, or a human who closed
# it first, must not produce a second comment. An unreadable state is a
# failure (rc 1), not "open": a close we cannot see is no close. rc 1 on a
# failed GitHub write; the diagnostic goes to stderr.
finding_issue_close() {
  local owner_repo="$1" n="$2" comment="$3" reason="$4" path resp state
  path="repos/$(_labels_repo_path "$owner_repo")/issues/$n"
  if ! state=$(labels_gh api "$path" --jq .state 2>&1); then
    _labels_diag "finding_issue_close($owner_repo#$n: read state)" "$state"
    return 1
  fi
  state=$(printf '%s' "$state" | tr -d '[:space:]')
  case "$state" in
    closed) return 0 ;;
    open) ;;
    *) _labels_diag "finding_issue_close($owner_repo#$n: read state)" "unexpected state '$state'"
       return 1 ;;
  esac
  if ! resp=$(labels_gh api --method POST "$path/comments" -f "body=$comment" 2>&1 >/dev/null); then
    _labels_diag "finding_issue_close($owner_repo#$n: comment)" "$resp"
    return 1
  fi
  if ! resp=$(labels_gh api --method PATCH "$path" -f state=closed \
                -f "state_reason=$reason" 2>&1 >/dev/null); then
    _labels_diag "finding_issue_close($owner_repo#$n: close)" "$resp"
    return 1
  fi
}

# finding_issue_supersede <owner/repo> <index-file> <number> <comment>
#                         [<state-reason>]
# Close issue <number> as replaced by another: post <comment> (which names the
# replacement), then close it as <state-reason> (default completed), through
# finding_issue_close. Every index row of the issue is marked closed, so the
# same audit does not close it twice. Prints "superseded #<N>"; rc 1 on a
# failed GitHub write.
finding_issue_supersede() {
  local owner_repo="$1" index="$2" n="$3" comment="$4" reason="${5:-completed}"
  finding_issue_close "$owner_repo" "$n" "$comment" "$reason" || return 1
  awk -F'\t' -v OFS='\t' -v n="$n" '$3 == n { $4 = "closed" } { print }' "$index" > "$index.tmp" \
    && mv "$index.tmp" "$index"
  printf 'superseded #%s' "$n"
}

# finding_issue_apply <owner/repo> <index-file> <kind> <fingerprint> <title>
#                     <body> <labels-csv> <reopen-comment> [<assignee>] [<ids-csv>]
# Carries out finding_issue_plan. <labels-csv> is every label the issue should
# carry (the kind's label first, then e.g. pickup labels); each is ensured in the
# repo before use. A reopened issue gets <reopen-comment> and the labels.
#
# <ids-csv> (optional, #397): the finding's ids, which the body's
# finding_ids_marker must list. An open issue lacking some of them is updated:
# its body is replaced, a comment names the new ids and the labels are added (a
# new id may raise the severity past the auto-run threshold). A reopened issue
# gets the new body too, so its ids marker is current.
#
# <assignee> (optional, issue #374) routes the issue to a login — the caller
# resolves it with pick_assignee_route so the issue matches this machine's
# pickup in a repo with an `assignees` list. A created issue gets it in the SAME
# POST, so there is never a labelled-but-unrouted issue (the #239 rule). A
# reopened issue gets it only when it has no assignee: an existing assignment
# is a human's routing and stays. GitHub silently drops an assignee without
# repo access; that, like a failed assignee write on reopen, is a warning on
# stderr and not rc 1 — the issue exists either way.
# The body must already contain finding_marker. Prints "<action> #<N>" (create
# prints "created #N"); rc 1 on a failed GitHub write, with the reason on stderr.
finding_issue_apply() {
  local owner_repo="$1" index="$2" kind="$3" fp="$4" title="$5" body="$6" labels="$7" comment="$8"
  local assignee="${9:-}" ids="${10:-}"
  local plan action n lbl resp
  plan=$(finding_issue_plan "$index" "$kind" "$fp" "$ids")
  action="${plan%% *}"
  n="${plan#* }"
  case "$action" in
    exists|dismissed)
      printf '%s #%s' "$action" "$n"
      return 0
      ;;
  esac

  local -a label_args=()
  while IFS= read -r lbl; do
    lbl=$(_labels_trim "$lbl")
    [ -n "$lbl" ] || continue
    labels_ensure "$owner_repo" "$lbl" || return 1
    label_args+=(-f "labels[]=$lbl")
  done <<EOF
$(printf '%s' "$labels" | tr ',' '\n')
EOF

  local -a assignee_args=()
  [ -n "$assignee" ] && assignee_args=(-f "assignees[]=$assignee")

  if [ "$action" = "create" ]; then
    if ! resp=$(labels_gh api --method POST "repos/$owner_repo/issues" \
                  -f "title=$title" -f "body=$body" ${label_args[@]+"${label_args[@]}"} \
                  ${assignee_args[@]+"${assignee_args[@]}"} 2>&1); then
      _labels_diag "finding_issue_apply($owner_repo: create $fp)" "$resp"
      return 1
    fi
    n=$(printf '%s' "$resp" | jq -r '.number // empty' 2>/dev/null)
    if [ -z "$n" ]; then
      _labels_diag "finding_issue_apply($owner_repo: create $fp)" "no issue number in the response"
      return 1
    fi
    if [ -n "$assignee" ] \
       && ! printf '%s' "$resp" | jq -e --arg a "$assignee" 'any(.assignees[]?; .login == $a)' >/dev/null 2>&1; then
      _labels_diag "finding_issue_apply($owner_repo#$n: assign $assignee)" \
        "GitHub did not keep the assignee (no repo access?) — the issue is not routed"
    fi
    finding_issue_note "$index" "$kind" "$fp" "$n" "$title" "$ids"
    printf 'created #%s' "$n"
    return 0
  fi

  if [ "$action" = "update" ]; then
    local added
    added=$(finding_ids_missing "$ids" "$(finding_issue_ids "$index" "$kind" "$fp")")
    if ! resp=$(labels_gh api --method PATCH "repos/$owner_repo/issues/$n" -f "body=$body" 2>&1 >/dev/null); then
      _labels_diag "finding_issue_apply($owner_repo#$n: update)" "$resp"
      return 1
    fi
    finding_issue_note "$index" "$kind" "$fp" "$n" "$title" "$ids"
    if ! resp=$(labels_gh api --method POST "repos/$owner_repo/issues/$n/comments" \
                  -f "body=Auditointi löysi tälle löydökselle uusia tunnisteita: ${added//,/, }. Kuvaus päivitettiin kattamaan ne." 2>&1 >/dev/null); then
      _labels_diag "finding_issue_apply($owner_repo#$n: comment)" "$resp"
      return 1
    fi
    if [ -n "$labels" ]; then
      labels_add "$owner_repo" "$n" "$labels" || return 1
    fi
    printf 'updated #%s' "$n"
    return 0
  fi

  # reopen
  local -a body_args=()
  [ -n "$ids" ] && body_args=(-f "body=$body")
  if ! resp=$(labels_gh api --method PATCH "repos/$owner_repo/issues/$n" -f state=open \
                ${body_args[@]+"${body_args[@]}"} 2>&1); then
    _labels_diag "finding_issue_apply($owner_repo#$n: reopen)" "$resp"
    return 1
  fi
  local assigned
  assigned=$(printf '%s' "$resp" | jq -r '(.assignees // []) | length' 2>/dev/null)
  if [ -n "$assignee" ] && [ "$assigned" = 0 ]; then
    local aresp
    if ! aresp=$(labels_gh api --method POST "repos/$owner_repo/issues/$n/assignees" \
                   -f "assignees[]=$assignee" 2>&1 >/dev/null); then
      _labels_diag "finding_issue_apply($owner_repo#$n: assign $assignee)" "$aresp"
    fi
  fi
  finding_issue_note "$index" "$kind" "$fp" "$n" "$title" "$ids"
  if ! resp=$(labels_gh api --method POST "repos/$owner_repo/issues/$n/comments" -f "body=$comment" 2>&1 >/dev/null); then
    _labels_diag "finding_issue_apply($owner_repo#$n: comment)" "$resp"
    return 1
  fi
  if [ -n "$labels" ]; then
    labels_add "$owner_repo" "$n" "$labels" || return 1
  fi
  printf 'reopened #%s' "$n"
}

# finding_issues_auto_run_min <repo-config-json> <section> <machine-value> — the
# mildest severity whose issue gets the pickup labels, or `none`. The REPO's
# `.<section>.audit_auto_run_min_severity` wins over the machine value, which
# wins over the default `high` — the same order as merge_gate_hold_min, for the
# same reason: how much an audit may start on its own is a property of the
# application, not of the machine that happens to run the audit.
#
# Fails the OTHER way from the merge gate, on purpose: an unparseable config or
# an unknown value resolves to `none` (issues are still created, nothing runs on
# its own). The gate's safe side is "hold more"; an audit's safe side is "start
# fewer unattended code changes".
finding_issues_auto_run_min() {
  local cfg="$1" section="$2" machine="$3" repo_val=""
  if [ -n "$cfg" ]; then
    if ! repo_val=$(jq -r --arg s "$section" '.[$s].audit_auto_run_min_severity // empty' <<<"$cfg" 2>/dev/null); then
      echo "finding-issues: .claude/run-issues.json on the default branch is not valid JSON — no $section finding gets pickup labels" >&2
      printf 'none'
      return 0
    fi
  fi
  local val="${repo_val:-${machine:-high}}"
  val=$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')
  if [ "$val" = none ] || merge_gate_severity_rank "$val" >/dev/null; then
    printf '%s' "$val"
  else
    echo "finding-issues: unknown $section audit_auto_run_min_severity '$val' (want none or one of: $MERGE_GATE_SEVERITIES) — no finding gets pickup labels" >&2
    printf 'none'
  fi
}

# finding_issues_auto_runs <min> <severity> — rc 0 when a finding of <severity>
# reaches <min> (finding_issues_auto_run_min). `none` and unknown severities
# never do.
finding_issues_auto_runs() {
  local min="$1" sev="$2" mr sr
  [ "$min" = none ] && return 1
  mr=$(merge_gate_severity_rank "$min") || return 1
  sr=$(merge_gate_severity_rank "$sev") || return 1
  [ "$sr" -ge "$mr" ]
}

# finding_issues_dependency_auto_merge <repo-config-json> <section> <machine-value>
# — 1 when a DEPENDENCY finding that gets the pickup labels also gets the merge
# label (poller_merge_label), else 0 (#397). A version upgrade is the kind of
# change the merge gates (security review, semantic check, CI) are built to
# judge, so it merges without a human by default; a code finding never gets the
# label — that is the caller's rule, not a setting.
#
# The repo's `.<section>.dependency_auto_merge` wins over the machine value
# (the watchlist entry, else the environment / poller.env), which wins over the
# default 1 — the chain of finding_issues_auto_run_min. Accepted: true/false,
# 1/0, yes/no, on/off. An unparseable config or an unknown value resolves to 0:
# the safe side is a human merging, not an unattended merge.
finding_issues_dependency_auto_merge() {
  local cfg="$1" section="$2" machine="$3" repo_val="@absent" val
  if [ -n "$cfg" ]; then
    if ! repo_val=$(jq -r --arg s "$section" '
        (if type == "object" then (.[$s] // {}) else error("not an object") end) as $c
        | if ($c | type) == "object" and ($c | has("dependency_auto_merge")) and $c.dependency_auto_merge != null
          then ($c.dependency_auto_merge | tostring) else "@absent" end' <<<"$cfg" 2>/dev/null); then
      echo "finding-issues: .claude/run-issues.json on the default branch is not a valid JSON object — no $section dependency finding gets the merge label" >&2
      printf '0'
      return 0
    fi
  fi
  if [ "$repo_val" = "@absent" ]; then val="${machine:-1}"; else val="$repo_val"; fi
  case "$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on)  printf '1' ;;
    0|false|no|off) printf '0' ;;
    *)
      echo "finding-issues: unknown $section dependency_auto_merge '$val' (want true or false) — no dependency finding gets the merge label" >&2
      printf '0' ;;
  esac
}
