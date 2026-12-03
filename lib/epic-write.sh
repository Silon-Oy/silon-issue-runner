#!/usr/bin/env bash
# lib/epic-write.sh — write epics, their child issues, the sub-issue links and
# the blocked_by dependencies to GitHub in /issue-runner:new-epic's order
# (issue #396).
#
# The order is the command's (commands/issue-runner/new-epic.md §3): the epic
# first so the children can be linked to it, then the children, then the
# sub-issue links, then the dependencies. Dependencies are written after EVERY
# epic of the plan has been created, so a child may wait for a child of another
# epic. Both link endpoints take an issue's `id`, not its number, so issues are
# created with `gh api` whose answer carries both.
#
# This writer never adds a pickup label or an assignee: it writes the labels the
# plan names and nothing else. Starting a run is a separate, human decision
# (/issue-runner:run-epic). That is also why the labels may go in with the
# create call instead of last: what new-epic must keep for last is the pickup
# label, and there is none here.
#
# Failures (new-epic §3.1): an epic that cannot be created skips its children
# and every dependency touching them; a child that cannot be created, or a link
# or dependency that fails, does not stop the rest. Every SUCCESSFUL write is
# recorded in the ledger as it happens — a half-written plan nobody is told
# about is the worst outcome — and rc 1 says at least one write failed.
#
# Plan JSON (the input contract):
#   { "epics": [ { "key", "title", "body", "labels": [..],
#                  "children": [ { "key", "title", "body", "labels": [..],
#                                  "blocked_by": [<child key>, ..] } ] } ] }
# Keys are unique across the whole plan. A blocked_by key that names no
# written child is reported as a failed dependency.
#
# Sourced; defines functions only. Needs lib/labels.sh (labels_gh,
# labels_ensure), sourced here if not yet loaded.

if ! declare -F labels_ensure >/dev/null 2>&1; then
  # shellcheck source=labels.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/labels.sh"
fi

# epic_write_create_issue <owner/repo> <title> <body-file> <labels-csv> — create
# one issue; prints "<number>\t<id>". The body comes from a file so markdown,
# newlines and backticks arrive untouched; the labels go in the same call.
# rc 1 with the reason on stderr.
epic_write_create_issue() {
  local owner_repo="$1" title="$2" body_file="$3" labels="$4" resp line
  if ! resp=$(jq -n --arg t "$title" --rawfile b "$body_file" --arg l "$labels" \
                '{title: $t, body: $b}
                 + ([$l | split(",")[] | gsub("^\\s+|\\s+$"; "") | select(length > 0)]
                    | if length > 0 then {labels: .} else {} end)' \
              | labels_gh api --method POST "repos/$owner_repo/issues" --input - 2>&1); then
    _labels_diag "epic_write_create_issue($owner_repo: $title)" "$resp"
    return 1
  fi
  line=$(printf '%s' "$resp" | jq -r 'select(.number and .id) | [.number, .id] | @tsv' 2>/dev/null)
  if [ -z "$line" ]; then
    _labels_diag "epic_write_create_issue($owner_repo: $title)" "no issue number or id in the response"
    return 1
  fi
  printf '%s' "$line"
}

# epic_write_link_sub_issue <owner/repo> <epic-number> <child-id> — rc 1 on failure.
epic_write_link_sub_issue() {
  local resp
  if ! resp=$(labels_gh api --method POST "repos/$1/issues/$2/sub_issues" -F "sub_issue_id=$3" 2>&1 >/dev/null); then
    _labels_diag "epic_write_link_sub_issue($1#$2 <- id $3)" "$resp"
    return 1
  fi
}

# epic_write_block <owner/repo> <blocked-number> <blocker-id> — mark the issue
# blocked by the blocker. rc 1 on failure.
epic_write_block() {
  local resp
  if ! resp=$(labels_gh api --method POST "repos/$1/issues/$2/dependencies/blocked_by" -F "issue_id=$3" 2>&1 >/dev/null); then
    _labels_diag "epic_write_block($1#$2 blocked by id $3)" "$resp"
    return 1
  fi
}

# epic_write_plan <owner/repo> <plan-file> <ledger> — write the plan (contract
# above). Prints one line per write, FAIL lines included; appends each
# successful write to <ledger> as TSV:
#   epic <key> <number> <id> | child <key> <number> <id>
#   sub_issue <child-number> <epic-number> | blocked_by <blocked-number> <blocker-number>
# rc 1 when any write failed (or the plan is unreadable), 0 otherwise.
epic_write_plan() {
  local owner_repo="$1" plan="$2" ledger="$3"
  local failed=0 ne nc e c key title labels line num id epic_num tmp ensured=" " lbl
  local -a created_keys=() created_nums=() created_ids=()

  ne=$(jq -r '.epics | length' "$plan" 2>/dev/null) || ne=""
  case "$ne" in ''|*[!0-9]*) _labels_diag "epic_write_plan" "unreadable plan $plan"; return 1 ;; esac
  tmp=$(mktemp "${TMPDIR:-/tmp}/epic-write.XXXXXX") || return 1

  # Every label the plan names, ensured once before the first create.
  while IFS= read -r lbl; do
    [ -n "$lbl" ] || continue
    if [[ "$ensured" != *" $lbl "* ]]; then
      labels_ensure "$owner_repo" "$lbl" || failed=1
      ensured="$ensured$lbl "
    fi
  done < <(jq -r '[.epics[] | .labels[]?, (.children[]? | .labels[]?)] | unique | .[]' "$plan" 2>/dev/null)

  e=0
  while [ "$e" -lt "$ne" ]; do
    title=$(jq -r --argjson e "$e" '.epics[$e].title' "$plan")
    labels=$(jq -r --argjson e "$e" '(.epics[$e].labels // []) | join(",")' "$plan")
    jq -j --argjson e "$e" '.epics[$e].body' "$plan" > "$tmp"
    if ! line=$(epic_write_create_issue "$owner_repo" "$title" "$tmp" "$labels"); then
      failed=1
      printf 'FAIL epic: %s — its children were not written\n' "$title"
      e=$((e + 1)); continue
    fi
    IFS=$'\t' read -r epic_num id <<<"$line"
    printf 'epic\t%s\t%s\t%s\n' "$(jq -r --argjson e "$e" '.epics[$e].key' "$plan")" "$epic_num" "$id" >> "$ledger"
    printf 'created epic #%s: %s\n' "$epic_num" "$title"

    nc=$(jq -r --argjson e "$e" '(.epics[$e].children // []) | length' "$plan")
    local -a child_nums=() child_ids=()
    c=0
    while [ "$c" -lt "$nc" ]; do
      key=$(jq -r --argjson e "$e" --argjson c "$c" '.epics[$e].children[$c].key' "$plan")
      title=$(jq -r --argjson e "$e" --argjson c "$c" '.epics[$e].children[$c].title' "$plan")
      labels=$(jq -r --argjson e "$e" --argjson c "$c" '(.epics[$e].children[$c].labels // []) | join(",")' "$plan")
      jq -j --argjson e "$e" --argjson c "$c" '.epics[$e].children[$c].body' "$plan" > "$tmp"
      if line=$(epic_write_create_issue "$owner_repo" "$title" "$tmp" "$labels"); then
        IFS=$'\t' read -r num id <<<"$line"
        created_keys+=("$key"); created_nums+=("$num"); created_ids+=("$id")
        child_nums+=("$num"); child_ids+=("$id")
        printf 'child\t%s\t%s\t%s\n' "$key" "$num" "$id" >> "$ledger"
        printf 'created #%s: %s\n' "$num" "$title"
      else
        failed=1
        printf 'FAIL child: %s\n' "$title"
      fi
      c=$((c + 1))
    done

    c=0
    while [ "$c" -lt "${#child_nums[@]}" ]; do
      if epic_write_link_sub_issue "$owner_repo" "$epic_num" "${child_ids[$c]}"; then
        printf 'sub_issue\t%s\t%s\n' "${child_nums[$c]}" "$epic_num" >> "$ledger"
        printf 'sub-issue: #%s -> epic #%s\n' "${child_nums[$c]}" "$epic_num"
      else
        failed=1
        printf 'FAIL sub-issue: #%s -> epic #%s\n' "${child_nums[$c]}" "$epic_num"
      fi
      c=$((c + 1))
    done
    unset child_nums child_ids
    e=$((e + 1))
  done
  rm -f "$tmp"

  # Dependencies last, over the whole plan. A child or blocker that was not
  # written cannot be linked: reported, never guessed.
  local blocked blocker bi ki k
  while IFS=$'\t' read -r blocked blocker; do
    [ -n "$blocked" ] || continue
    bi=""; ki=""
    k=0
    while [ "$k" -lt "${#created_keys[@]}" ]; do
      [ "${created_keys[$k]}" = "$blocked" ] && bi="$k"
      [ "${created_keys[$k]}" = "$blocker" ] && ki="$k"
      k=$((k + 1))
    done
    if [ -z "$bi" ] || [ -z "$ki" ]; then
      failed=1
      printf 'FAIL blocked_by: %s waits for %s — one of them was not written\n' "$blocked" "$blocker"
      continue
    fi
    if epic_write_block "$owner_repo" "${created_nums[$bi]}" "${created_ids[$ki]}"; then
      printf 'blocked_by\t%s\t%s\n' "${created_nums[$bi]}" "${created_nums[$ki]}" >> "$ledger"
      printf 'blocked_by: #%s waits for #%s\n' "${created_nums[$bi]}" "${created_nums[$ki]}"
    else
      failed=1
      printf 'FAIL blocked_by: #%s waits for #%s\n' "${created_nums[$bi]}" "${created_nums[$ki]}"
    fi
  done < <(jq -r '.epics[].children[]? | .key as $k | (.blocked_by // [])[] | [$k, .] | @tsv' "$plan" 2>/dev/null)

  return "$failed"
}

# ---------------------------------------------------------------------------
# One child into a RUNNING epic (issue #508) — epic-add-child.sh is the CLI.
#
# The order is the plan writer's: issue → sub-issue link → blocked_by. A running
# epic differs from a new plan in one way that matters: the poller's scan_epics
# propagates the run labels to EVERY open sub-issue every tick
# (_epic_propagate_child). A child that is linked but whose dependency write
# failed would therefore be picked up before its blocker. So the child is
# created WITH `wip` (which both propagation and pickup skip) in the same create
# call, and `wip` is removed LAST, only after every link and dependency landed.
# Any failure or interruption in between leaves the child parked, never runnable.
# The pickup label itself is never written here: a running epic's poller
# propagation brings it on its next tick.
#
# The automation cap (issue #508 AK2) is counted from GitHub, not local state: a
# child the automation added carries EPIC_ADDED_CHILD_MARKER_FMT in its body, and
# the count is the number of the epic's sub-issues (open and closed) carrying it.
# A local counter would not see another machine's additions.

EPIC_ADDED_CHILD_MARKER_FMT='<!-- run-issues:epic-added-child epic=%s -->'

# epic_added_child_marker <epic-N> — the marker an automation-added child carries.
epic_added_child_marker() {
  # shellcheck disable=SC2059
  printf "$EPIC_ADDED_CHILD_MARKER_FMT" "$1"
}

# epic_write_read_sub_issues <owner/repo> <epic-N> — ONE paginated read of the
# epic's native sub-issues; prints a compact JSON array of
# {number, state, title, body}. The cap and the duplicate check both answer from
# this one read, so the cost is one call regardless of the child count.
# rc 2 when the read fails or the answer is not JSON (fail-closed).
epic_write_read_sub_issues() {
  local raw out
  if ! raw=$(labels_gh api --paginate "repos/$1/issues/$2/sub_issues" 2>/dev/null); then
    _labels_diag "epic_write_read_sub_issues($1#$2)" "sub_issues read failed"
    return 2
  fi
  if ! out=$(printf '%s' "$raw" \
        | jq -s -c 'if length > 0 and all(.[]; type == "array") then . else error("not a sub-issue list") end
                    | [.[][] | select(type == "object" and .number != null)
                     | {number, state: (.state // ""), title: (.title // ""), body: (.body // "")}]' 2>/dev/null) \
     || [ -z "$out" ]; then
    _labels_diag "epic_write_read_sub_issues($1#$2)" "unreadable sub_issues answer"
    return 2
  fi
  printf '%s' "$out"
}

# epic_write_added_child_count <sub-issues-json> <epic-N> — pure: how many of
# the epic's sub-issues (open or closed) carry the automation marker for THIS
# epic. rc 2 when the input is not a readable array.
epic_write_added_child_count() {
  local n
  n=$(printf '%s' "$1" | jq -r --arg m "$(epic_added_child_marker "$2")" \
        'if type == "array" then [.[] | select((.body // "") | contains($m))] | length else error("not an array") end' 2>/dev/null)
  case "$n" in ''|*[!0-9]*) return 2 ;; esac
  printf '%s' "$n"
}

# epic_write_open_child_titled <sub-issues-json> <title> — pure: print the number
# of an OPEN sub-issue with exactly this title, nothing if none. A retried add
# must not create a second child (idempotent-retry).
epic_write_open_child_titled() {
  printf '%s' "$1" | jq -r --arg t "$2" \
    '[.[]? | select((.state | ascii_downcase) == "open" and .title == $t) | .number] | first // empty' 2>/dev/null
}

# epic_write_add_child <owner/repo> <epic-N> <title> <body-file> <labels-csv>
#                      <blocker-numbers-csv>
# Write one child into the epic: blocker ids read first, then issue (labels +
# wip) → sub-issue link → blocked_by per blocker → wip removed. Prints one report
# line per step (FAIL lines included). Runs in the caller's shell (no subshell)
# so the outcome is left in globals:
#   EPIC_WRITE_ADDED_NUMBER   the created child's number (empty if not created)
#   EPIC_WRITE_FAILED_STEP    the write that failed (empty on success)
# rc: 0 every write landed · 4 a blocker could not be read (nothing written)
#     5 the issue could not be created (nothing written)
#     6 partial — the child exists but a link, a dependency or the wip removal
#       failed; the chain stopped there and the child keeps `wip`.
epic_write_add_child() {
  local owner_repo="$1" epic="$2" title="$3" body_file="$4" labels="$5" blockers="$6"
  local b id line num child_id lbl keep_wip=0
  local -a blocker_nums=() blocker_ids=()
  EPIC_WRITE_ADDED_NUMBER=""; EPIC_WRITE_FAILED_STEP=""

  # Blocker ids first: an unreadable blocker must stop the add before ANY write.
  for b in $(printf '%s' "$blockers" | tr ',' ' '); do
    b="${b#\#}"
    case "$b" in ''|*[!0-9]*) EPIC_WRITE_FAILED_STEP="blocker '$b' is not an issue number"
                              printf 'FAIL blocker: %s is not an issue number\n' "$b"; return 4 ;; esac
    id=$(labels_gh api "repos/$owner_repo/issues/$b" --jq .id 2>/dev/null)
    case "$id" in ''|*[!0-9]*) EPIC_WRITE_FAILED_STEP="blocker #$b unreadable"
                               printf 'FAIL blocker: #%s could not be read — nothing written\n' "$b"; return 4 ;; esac
    blocker_nums+=("$b"); blocker_ids+=("$id")
  done

  # A caller that asked for wip itself keeps it: the removal is ours only.
  case ",$(printf '%s' "$labels" | tr -d ' ')," in *,wip,*) keep_wip=1 ;; esac
  [ "$keep_wip" -eq 1 ] || labels="${labels:+$labels,}wip"
  for lbl in $(printf '%s' "$labels" | tr ',' ' '); do
    labels_ensure "$owner_repo" "$lbl" || true
  done

  if ! line=$(epic_write_create_issue "$owner_repo" "$title" "$body_file" "$labels"); then
    EPIC_WRITE_FAILED_STEP="issue create"
    printf 'FAIL child: %s — nothing written\n' "$title"
    return 5
  fi
  IFS=$'\t' read -r num child_id <<<"$line"
  EPIC_WRITE_ADDED_NUMBER="$num"
  printf 'created #%s: %s\n' "$num" "$title"

  if ! epic_write_link_sub_issue "$owner_repo" "$epic" "$child_id"; then
    EPIC_WRITE_FAILED_STEP="sub-issue link #$num -> epic #$epic"
    printf 'FAIL sub-issue: #%s -> epic #%s — child keeps wip\n' "$num" "$epic"
    return 6
  fi
  printf 'sub-issue: #%s -> epic #%s\n' "$num" "$epic"

  local i=0
  while [ "$i" -lt "${#blocker_nums[@]}" ]; do
    if ! epic_write_block "$owner_repo" "$num" "${blocker_ids[$i]}"; then
      EPIC_WRITE_FAILED_STEP="blocked_by #$num waits for #${blocker_nums[$i]}"
      printf 'FAIL blocked_by: #%s waits for #%s — child keeps wip\n' "$num" "${blocker_nums[$i]}"
      return 6
    fi
    printf 'blocked_by: #%s waits for #%s\n' "$num" "${blocker_nums[$i]}"
    i=$((i + 1))
  done

  [ "$keep_wip" -eq 1 ] && return 0
  if ! labels_remove "$owner_repo" "$num" "wip"; then
    EPIC_WRITE_FAILED_STEP="wip removal from #$num"
    printf 'FAIL wip: could not remove wip from #%s — child stays parked\n' "$num"
    return 6
  fi
  printf 'released: #%s (wip removed)\n' "$num"
}
