#!/usr/bin/env bash
# lib/review-eval.sh — the pure parts of review-eval.sh, the merge-gate
# reviewer's regression set (issue #471).
#
# A CASE is one runner PR that was later reverted or needed an after-fix, kept
# as what the reviewer saw before the merge (repo, base and head SHAs, the issue
# text) plus where the defect turned out to be (known_locations). review-eval.sh
# replays the gate's review on it and this module decides, deterministically,
# whether the review found the defect:
#
#   found          at least one FINDING's location hits a known location
#   missed         a well-formed result (CLEAN, or FINDINGS elsewhere)
#   launch_failed  the review did not happen in a form we can trust
#                  (lib/merge-gate.sh's merge_gate_parse) — never `missed`,
#                  never `found`
#
# A hit is the same file (after normalising `./`, `a/`, `b/` and backticks; a
# path may be a suffix of the other at a `/` boundary) and, when the known
# location has a line, a finding line within ±RUN_ISSUES_REVIEW_EVAL_LINE_SLACK.
# The finding's DESCRIPTION is not judged: the verdict says "the reviewer
# pointed at the defect's place", not "it described the defect".
#
# The result format is parsed only through lib/merge-gate.sh (single-rule): this
# module has no grammar of its own for the reviewer's output.
#
# Sourced; defines functions only (and one defaulted setting), no top-level work.

# shellcheck source=merge-gate.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/merge-gate.sh"

RUN_ISSUES_REVIEW_EVAL_LINE_SLACK="${RUN_ISSUES_REVIEW_EVAL_LINE_SLACK:-10}"

# review_eval_dir — the data set's directory. It is neither the package nor a
# target repo: a case carries other repos' code and issue text, so by the
# ownership predicate (CLAUDE.md §1) it is configuration.
review_eval_dir() {
  printf '%s' "${RUN_ISSUES_REVIEW_EVAL_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/run-issues/review-eval}"
}

# review_eval_case_id <owner/repo> <pr> — `owner__repo__pr`, the case file stem.
review_eval_case_id() {
  local owner="${1%%/*}" repo="${1#*/}"
  printf '%s__%s__%s' "$owner" "$repo" "$2"
}

# review_eval_id_valid <id> — rc 0 when <id> is a well-formed case id (no path
# separators, so `--case` can never name a file outside cases/).
review_eval_id_valid() {
  printf '%s' "${1-}" | grep -Eq '^[A-Za-z0-9._-]+__[A-Za-z0-9._-]+__[0-9]+$' \
    && case "$1" in *..*) return 1 ;; esac
}

# review_eval_case_valid <file> — rc 0 when the file is a schema_version 1 case.
# On failure the reason is on stderr.
review_eval_case_valid() {
  local f="$1" why
  [ -s "$f" ] || { echo "review-eval: case file missing or empty: $f" >&2; return 1; }
  why=$(jq -r '
    def str: type == "string" and length > 0;
    def sha: type == "string" and test("^[0-9a-f]{7,40}$");
    if type != "object" then "not a JSON object"
    elif .schema_version != 1 then "schema_version is not 1"
    elif (.repo | str and test("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")) | not then "repo is not owner/repo"
    elif (.pr | type == "number" and . > 0 and floor == .) | not then "pr is not a positive integer"
    elif ([.kind] | inside(["reverted", "fixed"])) | not then "kind is not reverted|fixed"
    elif (.base_ref | str) | not then "base_ref missing"
    elif (.base_sha | sha) | not then "base_sha is not a commit SHA"
    elif (.head_sha | sha) | not then "head_sha is not a commit SHA"
    elif (.title | type == "string") | not then "title missing"
    elif (.issue_context | type == "string") | not then "issue_context missing"
    elif (.fix_refs | type == "array") | not then "fix_refs is not an array"
    elif (.known_locations | type == "array" and length > 0) | not then "known_locations is empty"
    elif any(.known_locations[]; ((.path | str) | not)
             or ((.line == null or (.line | type == "number" and . > 0 and floor == .)) | not))
      then "a known_location needs a path and a positive line or null"
    elif .confirmed_by_human != true then "confirmed_by_human is not true"
    elif (.added_at | str) | not then "added_at missing"
    else "" end' "$f" 2>/dev/null) || why="not valid JSON"
  [ -z "$why" ] && return 0
  echo "review-eval: invalid case $f: $why" >&2
  return 1
}

# review_eval_parse_location <spec> — "path<TAB>line" of a `path[:line[-line]]`
# spec (line empty when absent). Backticks, `./`, `a/` and `b/` prefixes go.
review_eval_parse_location() {
  local s="${1-}" path line
  s=$(printf '%s' "$s" | sed -e 's/`//g' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  case "$s" in ./*) s="${s#./}" ;; a/*|b/*) s="${s#?/}" ;; esac
  path="$s" line=""
  if printf '%s' "$s" | grep -Eq ':[0-9]+([-:,][0-9]+)?$'; then
    path="${s%%:[0-9]*}"
    line=$(printf '%s' "${s#"$path":}" | sed -E 's/^([0-9]+).*/\1/')
  fi
  printf '%s\t%s\n' "$path" "$line"
}

# review_eval_location_match <finding-location> <known-path> <known-line|""> —
# rc 0 when the finding hits the known location (see the header).
review_eval_location_match() {
  local parsed fpath fline kpath kline="${3-}" slack d
  parsed=$(review_eval_parse_location "${1-}")
  fpath="${parsed%%	*}" fline="${parsed#*	}"
  kpath=$(review_eval_parse_location "${2-}"); kpath="${kpath%%	*}"
  [ -n "$fpath" ] && [ -n "$kpath" ] || return 1
  case "$fpath" in
    "$kpath"|*/"$kpath") ;;
    *) case "$kpath" in */"$fpath") ;; *) return 1 ;; esac ;;
  esac
  [ -z "$kline" ] && return 0
  [ -n "$fline" ] || return 1
  slack="$RUN_ISSUES_REVIEW_EVAL_LINE_SLACK"
  case "$slack" in ''|*[!0-9]*) slack=10 ;; esac
  d=$((fline - kline)); [ "$d" -lt 0 ] && d=$((-d))
  [ "$d" -le "$slack" ]
}

# review_eval_judge <out-file> <exit-file> <case-file> [<kept-file>] — line 1:
# found | missed | launch_failed; then every FINDING that hit a known location,
# normalised as merge_gate_findings prints it. With <kept-file> (the gate has a
# verify pass, GATE_VERIFY) only the findings in it are judged: the ones the
# verifiers kept, i.e. what the gate would hold on. An empty one is `missed`.
review_eval_judge() {
  local out="$1" exit_file="$2" case_file="$3" kept_file="${4-}" result findings known line loc kp kl hit=""
  result=$(merge_gate_parse "$out" "$exit_file")
  case "$result" in
    clean) printf 'missed\n'; return 0 ;;
    findings) ;;
    *) printf 'launch_failed\n'; return 0 ;;
  esac
  if [ -n "$kept_file" ]; then
    findings=$(cat "$kept_file" 2>/dev/null) || { printf 'launch_failed\n'; return 0; }
  else
    findings=$(merge_gate_findings "$out") || { printf 'launch_failed\n'; return 0; }
  fi
  known=$(jq -r '.known_locations[] | "\(.path)\t\(.line // "")"' "$case_file" 2>/dev/null) \
    || { printf 'launch_failed\n'; return 0; }
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    loc=$(printf '%s' "$line" | cut -d'|' -f3)
    while IFS='	' read -r kp kl; do
      [ -n "$kp" ] || continue
      if review_eval_location_match "$loc" "$kp" "$kl"; then
        hit="${hit}${line}"$'\n'
        break
      fi
    done <<<"$known"
  done <<<"$findings"
  if [ -n "$hit" ]; then
    printf 'found\n%s' "$hit"
  else
    printf 'missed\n'
  fi
}
