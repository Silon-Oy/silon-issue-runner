#!/usr/bin/env bash
# lib/merge-gate.sh — the generic merge gate's pure parts (issue #334).
#
# A merge gate is an agent review that runs on a PR's FINAL head, right before
# pr-watch.sh merges it — after every rebase, conflict resolution and CI repair
# the watcher's own agents may have made. The mechanism is gate-agnostic: the
# result format, the head-SHA bookkeeping, the attempt cap and the severity
# threshold are the same for every gate; a gate contributes only its prompts, its
# switch and its config key. Security is the first gate, semantic
# (lib/semantic-gate.sh) the second; the caller in
# pr-watch.sh (pr_run_merge_gate) drives the review/fix loop and the hold.
#
# Result format every gate prompt must produce (scoped to the END of the output,
# the same narrow-matching rule lib/claude-call.sh applies to its markers):
#
#   FINDING: <severity> | <confidence> | <location> | <description>
#   ...
#   MERGE_GATE_RESULT: CLEAN | FINDINGS
#
#   severity   ∈ critical, high, medium, low
#   confidence ∈ high, medium, low
#
# Everything that is not a well-formed result is launch_failed — never clean.
# A missing/empty output, a non-zero exit, a missing marker, a FINDINGS marker
# without a single FINDING line, a CLEAN marker WITH finding lines, or one
# malformed FINDING line all mean "the review did not happen in a form we can
# trust" (CLAUDE.md §9: a launch failure is never reported as a result).
#
# Sourced; defines functions only and does no top-level work.

# How many lines of state.jsonl's TAIL the gate reads (CLAUDE.md §5.3: the file
# is never read whole). A lost record fails SAFE: the head is reviewed again and
# the fix cap restarts — extra cost, never a skipped review.
PR_WATCH_GATE_TAIL_LINES="${PR_WATCH_GATE_TAIL_LINES:-1000}"

MERGE_GATE_SEVERITIES="critical high medium low"

# _merge_gate_spec <gate> — set the gate's content into GATE_* globals; rc 1 for
# an unknown gate. pr-watch.sh drives the gate with it; review-eval.sh renders
# the same GATE_REVIEW_STEP prompt against its regression cases (issue #471).
# Every PR_WATCH_* read is `${X-}`-guarded so a caller that does not define the
# watcher's settings can source this under `set -u`; pr-watch.sh sets them all
# before the first call, so its values are unchanged.
# shellcheck disable=SC2034  # the GATE_* globals are the callers' interface
_merge_gate_spec() {
  GATE_TRIGGER=""
  GATE_KEY_BASE=0
  GATE_SCANNERS=0
  GATE_REVIEW_GUIDE=0
  GATE_VERIFY=0
  GATE_VERIFY_STEP=""
  GATE_VERIFY_TIMEOUT=""
  GATE_SAMPLE_DATA=0
  case "$1" in
    security)
      GATE_SCANNERS=1   # lib/security-scan.sh, diff mode, before the review
      GATE_TITLE="Tietoturvakatselmus"
      GATE_ENABLED="${PR_WATCH_ENABLE_SECURITY_GATE-}"
      GATE_ON_BECAUSE="on päällä \`PR_WATCH_ENABLE_SECURITY_GATE=1\`"
      GATE_REVIEW_STEP="06-security-review"
      GATE_FIX_STEP="07-security-fix"
      GATE_MAX_FIXES="${PR_WATCH_MAX_SECURITY_FIXES-}"
      GATE_REVIEW_TIMEOUT="${PR_WATCH_SECURITY_REVIEW_TIMEOUT-}"
      GATE_FIX_TIMEOUT="${PR_WATCH_SECURITY_FIX_TIMEOUT-}"
      GATE_HOLD_MACHINE="${PR_WATCH_SECURITY_HOLD_MIN_SEVERITY-}"
      GATE_REVIEWER="${PR_WATCH_SECURITY_REVIEWER-}"
      ;;
    semantic)
      GATE_TITLE="Semanttisen konfliktin tarkistus"
      GATE_ENABLED="${PR_WATCH_ENABLE_SEMANTIC_CHECK-}"
      GATE_ON_BECAUSE="on päällä \`PR_WATCH_ENABLE_SEMANTIC_CHECK=1\`"
      GATE_REVIEW_STEP="10-semantic-review"
      GATE_FIX_STEP="11-semantic-fix"
      GATE_MAX_FIXES="${PR_WATCH_MAX_SEMANTIC_FIXES-}"
      GATE_REVIEW_TIMEOUT="${PR_WATCH_SEMANTIC_REVIEW_TIMEOUT-}"
      GATE_FIX_TIMEOUT="${PR_WATCH_SEMANTIC_FIX_TIMEOUT-}"
      GATE_HOLD_MACHINE="${PR_WATCH_SEMANTIC_HOLD_MIN_SEVERITY-}"
      GATE_REVIEWER="claude"
      GATE_TRIGGER="_pr_semantic_trigger"
      GATE_KEY_BASE=1
      ;;
    review)
      # No setting: the issue author's heavy-run classification is the opt-in,
      # and this review is what replaced the human merge it used to require.
      # A supervised epic's child (issue #512) is reviewed on every path, against
      # the epic's goal too: its human owner handed the epic's routine over and
      # expects a child to merge only when it moves the epic forward.
      GATE_TITLE="Koodikatselmus"
      local heavy="${PR_HEAVY_RUN:-0}" sup="${PR_EPIC_SUPERVISED:-0}" epic=""
      [ "$sup" = 1 ] && epic="${PR_EPIC_REF-}" && epic="${epic% *}#${epic#* }"
      GATE_ENABLED=0
      { [ "$heavy" = 1 ] || [ "$sup" = 1 ]; } && GATE_ENABLED=1
      if [ "$heavy" = 1 ] && [ "$sup" = 1 ]; then
        GATE_ON_BECAUSE="ajetaan, koska ajon issuella on \`heavy-run\`-label ja issue on valvotun epicin $epic lapsi"
      elif [ "$sup" = 1 ]; then
        GATE_ON_BECAUSE="ajetaan, koska PR:n issue on valvotun epicin $epic lapsi"
      else
        GATE_ON_BECAUSE="ajetaan, koska ajon issuella on \`heavy-run\`-label"
      fi
      GATE_SAMPLE_DATA="$sup"   # the watchlist's sample-data run (lib/sample-data.sh)
      GATE_REVIEW_STEP="16-code-review"
      GATE_FIX_STEP="17-code-review-fix"
      GATE_MAX_FIXES="${PR_WATCH_MAX_REVIEW_FIXES-}"
      GATE_REVIEW_TIMEOUT="${PR_WATCH_REVIEW_TIMEOUT-}"
      GATE_FIX_TIMEOUT="${PR_WATCH_REVIEW_FIX_TIMEOUT-}"
      GATE_HOLD_MACHINE="${PR_WATCH_REVIEW_HOLD_MIN_SEVERITY-}"
      GATE_REVIEWER="claude"
      GATE_TRIGGER="_pr_review_trigger"
      GATE_REVIEW_GUIDE=1   # the target repo's REVIEW.md (issue #472)
      GATE_VERIFY=1         # each finding verified alone (issue #474)
      GATE_VERIFY_STEP="19-gate-finding-verify"
      GATE_VERIFY_TIMEOUT="${PR_WATCH_REVIEW_VERIFY_TIMEOUT-}"
      ;;
    *) return 1 ;;
  esac
}

# merge_gate_severity_rank <severity> — 4 critical … 1 low; rc 1 on anything else.
merge_gate_severity_rank() {
  case "$1" in
    critical) printf '4' ;;
    high)     printf '3' ;;
    medium)   printf '2' ;;
    low)      printf '1' ;;
    *) return 1 ;;
  esac
}

# _merge_gate_result_lines <out-file> — the output with trailing blank lines and
# bare code fences dropped, so a result wrapped in ``` still ends on its marker.
_merge_gate_result_lines() {
  sed -e 's/[[:space:]]*$//' "$1" 2>/dev/null \
    | awk '{ lines[NR] = $0 } END {
        n = NR
        while (n > 0 && (lines[n] == "" || lines[n] ~ /^`+[a-z]*$/)) n--
        for (i = 1; i <= n; i++) print lines[i]
      }'
}

# merge_gate_findings <out-file> — prints every FINDING line normalised to
# "severity|confidence|location|description" (lower-cased enums, trimmed
# fields). rc 1 if any FINDING line is malformed: a finding we cannot rank is not
# a finding we may ignore.
merge_gate_findings() {
  local f="$1"
  [ -s "$f" ] || return 0
  # `|| true`: no FINDING line is a valid answer, and under the caller's
  # pipefail grep's rc 1 would otherwise read as a malformed finding.
  { grep -E '^[[:space:]]*FINDING:' "$f" 2>/dev/null || true; } | awk -v sevs="$MERGE_GATE_SEVERITIES" '
    function trim(s) { gsub(/^[ \t`*]+|[ \t`*]+$/, "", s); return s }
    BEGIN { split(sevs, a, " "); for (i in a) okSev[a[i]] = 1
            okConf["high"] = 1; okConf["medium"] = 1; okConf["low"] = 1; bad = 0 }
    {
      line = $0
      sub(/^[ \t]*FINDING:[ \t]*/, "", line)
      n = split(line, p, "|")
      if (n < 4) { bad = 1; next }
      sev = tolower(trim(p[1])); conf = tolower(trim(p[2])); loc = trim(p[3])
      desc = p[4]; for (i = 5; i <= n; i++) desc = desc "|" p[i]
      desc = trim(desc)
      if (!(sev in okSev) || !(conf in okConf) || desc == "") { bad = 1; next }
      print sev "|" conf "|" loc "|" desc
    }
    END { exit bad }'
}

# merge_gate_parse <out-file> [<exit-file>] — prints exactly one of
# clean | findings | launch_failed (see the header for the rules).
merge_gate_parse() {
  local out="$1" exit_file="${2:-}"
  if [ -n "$exit_file" ]; then
    local rc
    rc=$(tr -dc '0-9' < "$exit_file" 2>/dev/null || true)
    if [ "${rc:-1}" != "0" ]; then printf 'launch_failed'; return 0; fi
  fi
  [ -s "$out" ] || { printf 'launch_failed'; return 0; }

  local last marker
  last=$(_merge_gate_result_lines "$out" | tail -n 1)
  marker=$(printf '%s' "$last" | sed -nE 's/^[[:space:]`*]*MERGE_GATE_RESULT:[[:space:]]*([A-Za-z]+)[[:space:]`*]*$/\1/p')

  local findings count frc=0
  findings=$(merge_gate_findings "$out") || frc=$?
  [ "$frc" -eq 0 ] || { printf 'launch_failed'; return 0; }
  count=$(printf '%s' "$findings" | grep -c . || true)

  case "$marker" in
    CLEAN)    [ "${count:-0}" -eq 0 ] && printf 'clean' || printf 'launch_failed' ;;
    FINDINGS) [ "${count:-0}" -gt 0 ] && printf 'findings' || printf 'launch_failed' ;;
    *)        printf 'launch_failed' ;;
  esac
}

# merge_gate_holding <min-severity> <normalised-findings> — the findings
# (merge_gate_findings output) that reach the hold threshold, one per line.
merge_gate_holding() {
  local min="$1" findings="$2" min_rank sev r line
  min_rank=$(merge_gate_severity_rank "$min") || min_rank=1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    sev="${line%%|*}"
    r=$(merge_gate_severity_rank "$sev") || r=4
    if [ "$r" -ge "$min_rank" ]; then printf '%s\n' "$line"; fi
  done <<<"$findings"
}

# merge_gate_hold_min <repo-config-json> <gate> <machine-value> — the hold
# threshold. The REPO's `.<gate>.hold_min_severity` wins over the machine value,
# which wins over the default `high`: the threshold is a property of the
# application, not of whichever machine happens to watch it (the deliberate
# exception to CLAUDE.md §8 "caller wins"; docs/env-reference.md).
#
# The caller passes the config as read from the PR's BASE branch, never from its
# head: a PR must not be able to lower the gate that reviews it.
#
# Fail-closed: an unparseable config or an unknown value resolves to `low`, the
# strictest threshold, with a warning on stderr.
merge_gate_hold_min() {
  local cfg="$1" gate="$2" machine="$3" repo_val=""
  if [ -n "$cfg" ]; then
    if ! repo_val=$(jq -r --arg g "$gate" '.[$g].hold_min_severity // empty' <<<"$cfg" 2>/dev/null); then
      echo "merge-gate: .claude/run-issues.json on the base branch is not valid JSON — $gate hold threshold falls back to the strictest (low)" >&2
      printf 'low'
      return 0
    fi
  fi
  local val="${repo_val:-${machine:-high}}"
  val=$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')
  if merge_gate_severity_rank "$val" >/dev/null; then
    printf '%s' "$val"
  else
    echo "merge-gate: unknown $gate hold_min_severity '$val' (want one of: $MERGE_GATE_SEVERITIES) — using the strictest (low)" >&2
    printf 'low'
  fi
}

# merge_gate_last_result <state-jsonl> <gate> <sha> [<base-sha>] — "<result>
# <holding>" of the most recent merge_gate_reviewed event for this gate and head,
# or nothing. With <base-sha>, only a review recorded against that base counts
# (a gate whose verdict depends on the base, issue #341).
merge_gate_last_result() {
  local jsonl="$1" gate="$2" sha="$3" base="${4:-}"
  [ -f "$jsonl" ] || return 0
  tail -n "$PR_WATCH_GATE_TAIL_LINES" "$jsonl" 2>/dev/null \
    | jq -Rrn --arg g "$gate" --arg s "$sha" --arg b "$base" '
        [inputs | fromjson? | select(.event == "merge_gate_reviewed" and .data.gate == $g and .data.sha == $s)
                            | select($b == "" or .data.base_sha == $b)]
        | last | if . == null then empty else "\(.data.result) \(.data.holding // "0")" end' \
        2>/dev/null || true
}

# merge_gate_attempts <state-jsonl> <gate> — fix attempts recorded for this gate.
# Lines are parsed one by one (fromjson?): one torn line must not zero the count.
merge_gate_attempts() {
  local jsonl="$1" gate="$2" n
  [ -f "$jsonl" ] || { printf '0'; return 0; }
  n=$(tail -n "$PR_WATCH_GATE_TAIL_LINES" "$jsonl" 2>/dev/null \
    | jq -Rrn --arg g "$gate" '[inputs | fromjson? | select(.event == "merge_gate_fix_attempted" and .data.gate == $g)] | length' \
        2>/dev/null) || n=0
  printf '%s' "${n:-0}"
}

# merge_gate_trigger_failures <state-jsonl> <gate> — how many PERMANENT trigger
# failures (pr_watch_skipped reason=gate_trigger_failed kind=permanent) this gate
# has recorded in a row. Any later merge_gate_* event of the gate (a review, a
# pass without one, a hold) resets the count; transient failures neither count
# nor reset it, so a flaky network between two 404s does not hide the repeat.
merge_gate_trigger_failures() {
  local jsonl="$1" gate="$2" n
  [ -f "$jsonl" ] || { printf '0'; return 0; }
  n=$(tail -n "$PR_WATCH_GATE_TAIL_LINES" "$jsonl" 2>/dev/null \
    | jq -Rrn --arg g "$gate" '
        reduce (inputs | fromjson? | select(.data.gate == $g)) as $e (0;
          if ($e.event | startswith("merge_gate_")) then 0
          elif $e.event == "pr_watch_skipped" and $e.data.reason == "gate_trigger_failed"
               and $e.data.kind == "permanent" then . + 1
          else . end)' 2>/dev/null) || n=0
  printf '%s' "${n:-0}"
}

# merge_gate_format_findings <normalised-findings> — a Markdown list for a PR
# comment, most severe first.
merge_gate_format_findings() {
  local findings="$1"
  printf '%s\n' "$findings" | awk -F'|' '
    NF >= 4 {
      r = ($1 == "critical") ? 4 : ($1 == "high") ? 3 : ($1 == "medium") ? 2 : 1
      desc = $4; for (i = 5; i <= NF; i++) desc = desc "|" $i
      loc = ($3 == "") ? "" : " `" $3 "`"
      printf "%d\t- **%s** (varmuus: %s)%s — %s\n", r, $1, $2, loc, desc
    }' | sort -t "$(printf '\t')" -k1,1nr -s | cut -f2-
}

# ----- Finding verification (issue #474) -----------------------------------
# A verifier (an agent told to disprove one finding) ends its answer with
#
#   PRECONDITION: <state> | <text>               (security audit only, #493;
#                                                 zero or more, before the result)
#   VERIFY_REASON: <one line, the evidence>      (optional, before the result)
#   VERIFY_RESULT: <verdict>
#
# The repo audits (lib/repo-audit.sh, issue #394) and the PR watcher's merge
# gate (pr-watch.sh, GATE_VERIFY) read it with these functions, so the two
# callers cannot drift apart on what counts as an answer.

# MERGE_GATE_VERIFY_REASON_MAX — characters kept of a VERIFY_REASON line.
MERGE_GATE_VERIFY_REASON_MAX="${MERGE_GATE_VERIFY_REASON_MAX:-300}"

# merge_gate_verify_verdict <out-file> <allowed-csv> — the verdict on the LAST
# line of the answer (trailing blank lines and bare code fences dropped, CR
# stripped: §5.8), if it is one of <allowed-csv>; otherwise nothing. The caller
# reads nothing as its own fail-closed verdict (UNSURE): a verifier that
# crashed, timed out or answered off-format must not make a finding vanish.
merge_gate_verify_verdict() {
  local out="$1" allowed=",$2," last v
  [ -s "$out" ] || return 0
  last=$(_merge_gate_result_lines "$out" | tail -n 1)
  v=$(printf '%s' "$last" | sed -nE 's/^VERIFY_RESULT: ([A-Z_]+)$/\1/p')
  [ -n "$v" ] || return 0
  case "$allowed" in *",$v,"*) printf '%s' "$v" ;; esac
  return 0
}

# _merge_gate_verify_clean <text> — one verifier line made safe to store: CR
# stripped, `|` and tabs replaced (the text is stored next to `|`-separated
# finding rows and in tab-separated files), trailing blanks, backticks and
# asterisks dropped, cut to MERGE_GATE_VERIFY_REASON_MAX characters (a bad
# value reads as 300). The one cleaning rule of VERIFY_REASON and PRECONDITION.
_merge_gate_verify_clean() {
  local r
  r=$(printf '%s' "$1" | tr -d '\r' | tr '|\t' '/ ' | sed -e 's/[[:space:]`*]*$//')
  local max="$MERGE_GATE_VERIFY_REASON_MAX"
  case "$max" in ''|*[!0-9]*) max=300 ;; esac
  if [ "${#r}" -gt "$max" ]; then r="${r:0:$max}..."; fi
  printf '%s' "$r"
}

# merge_gate_verify_reason <out-file> — the last VERIFY_REASON line's text on
# one line, cleaned by _merge_gate_verify_clean. Nothing when there is none.
merge_gate_verify_reason() {
  local out="$1" r
  [ -s "$out" ] || return 0
  r=$(sed -nE 's/^[[:space:]`*]*VERIFY_REASON:[[:space:]]*(.*)$/\1/p' "$out" 2>/dev/null | tail -n 1)
  _merge_gate_verify_clean "$r"
}

# merge_gate_verify_preconditions <out-file> — every PRECONDITION line of a
# security finding's verifier answer (issue #493):
#
#   PRECONDITION: <met|not met|not shown> | <precondition and its file:line>
#
# printed as "<state>\t<text>", one per line, in answer order. The state is the
# part before the first `|`, backticks and asterisks dropped, blanks squeezed,
# compared lower-cased; an unknown state, or a line without `|` (then the
# whole rest is the text), reads as "not shown" — fail-closed, since
# the caller keeps CONFIRMED only when every state is "met". The text is
# cleaned by _merge_gate_verify_clean, so it holds no tab and the separator
# stays unambiguous. No file or no lines: nothing.
merge_gate_verify_preconditions() {
  local out="$1" line state text
  [ -s "$out" ] || return 0
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in
      *'|'*)
        state=$(printf '%s' "${line%%|*}" | tr -d '`*' | tr '[:upper:]' '[:lower:]' | tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//')
        text="${line#*|}" ;;
      *) state=""; text="$line" ;;
    esac
    case "$state" in met|'not met'|'not shown') ;; *) state='not shown' ;; esac
    text="${text#"${text%%[![:space:]]*}"}"
    printf '%s\t%s\n' "$state" "$(_merge_gate_verify_clean "$text")"
  done < <(sed -nE 's/^[[:space:]`*]*PRECONDITION:[[:space:]`*]*(.*)$/\1/p' "$out" 2>/dev/null)
  return 0
}

# merge_gate_format_verified <rows> — a Markdown list for a PR comment of the
# findings a verifier set aside. Rows are "<verdict>|<reason>|<finding-row>"
# (the finding row as merge_gate_findings prints it); verdict REFUTED or
# PRE_EXISTING. Each item names the finding and quotes the reason.
merge_gate_format_verified() {
  local rows="$1" want="${2:-}"
  printf '%s\n' "$rows" | awk -F'|' -v want="$want" '
    NF >= 6 && (want == "" || $1 == want) {
      desc = $6; for (i = 7; i <= NF; i++) desc = desc "|" $i
      loc = ($5 == "") ? "" : " `" $5 "`"
      reason = ($2 == "") ? "tarkastaja ei antanut perustetta" : $2
      printf "- **%s** (varmuus: %s)%s — %s\n  - Peruste: %s\n", $3, $4, loc, desc, reason
    }'
}

# MERGE_GATE_VERIFY_VERDICTS — the verdicts a merge gate's finding verifier may
# give (GATE_VERIFY_STEP). Anything else, or nothing, reads as UNSURE.
# shellcheck disable=SC2034  # read by the callers (pr-watch.sh, review-eval.sh)
MERGE_GATE_VERIFY_VERDICTS="CONFIRMED,REFUTED,PRE_EXISTING,UNSURE"

# merge_gate_verify_sets_aside <verdict> — rc 0 when <verdict> sets the finding
# aside (it does not hold the merge): REFUTED (the code disproves it) or
# PRE_EXISTING (the base already has it). The ONE rule pr-watch.sh's gate and
# review-eval.sh's replay both apply, so the replay counts as found only what
# the gate would hold on.
merge_gate_verify_sets_aside() {
  case "${1-}" in REFUTED|PRE_EXISTING) return 0 ;; *) return 1 ;; esac
}

# merge_gate_verify_render <template> <prompt-out> <finding-row> [KEY=VAL...] —
# render a verifier prompt for one finding row (as merge_gate_findings prints
# it): FINDING_SEVERITY/CONFIDENCE/LOCATION/DESCRIPTION from the row, the rest
# from the caller. rc of render_prompt (lib/claude-call.sh), 1 on an empty prompt.
merge_gate_verify_render() {
  local template="$1" prompt="$2" row="$3" sev conf loc desc
  shift 3
  IFS='|' read -r sev conf loc _ <<<"$row"
  desc="${row#*|*|*|}"
  render_prompt "$template" "$prompt" "$@" \
    FINDING_SEVERITY="$sev" FINDING_CONFIDENCE="$conf" \
    FINDING_LOCATION="$loc" FINDING_DESCRIPTION="$desc" || return
  [ -s "$prompt" ]
}
