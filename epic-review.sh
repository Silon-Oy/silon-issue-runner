#!/usr/bin/env bash
# epic-review.sh — review an epic against its acceptance criteria (issue #274).
#
# Usage:
#   epic-review.sh <epic-N> [--repo <path>] [--remote <name>] [--dry-run] [--close-on-met]
#
# The operator surface of the epic review: it joins the material collection
# (epic_review_collect, issue #272) and the review agent (epic_review_run,
# issue #273) and records the verdict on the epic, one comment per review
# round (issue #507). `epic-complete` only
# says every child is closed; this answers whether the children's changes
# TOGETHER meet what the epic asked for.
#
# Plan-then-apply (like run-epic.sh): the epic is proven to exist, be open,
# carry the `epic` label and have sub-issues before anything else happens; the
# material is collected and the agent run before the first write. Any refusal
# or failure ⇒ zero writes.
#
# Recording uses the EXISTING vocabulary, through the same primitive as the
# poller's stalled-child escalation (_epic_post_attention in lib/epic.sh):
#   findings     → one comment (marker + findings per criterion) + epic-attention
#   criteria_met → one comment (marker + "criteria met"), NO label — a clean
#                  result is reported, not held
# Rounds (issue #507) are read from GitHub, not from a state file (CLAUDE.md
# §5.7): each review comment carries a numbered marker (round, result, child-set
# fingerprint — epic_review_marker in lib/epic.sh), and epic_review_round_state
# decides what is due — the SAME function the poller asks. After criteria met,
# or after findings with no trigger since, the agent is NOT called and nothing
# is written (one line, exit 0). After findings, a new round runs when every
# child is closed again and either the child set changed or a human removed
# epic-attention, up to RUN_ISSUES_EPIC_REVIEW_ROUNDS rounds (default 3). At the
# cap, one note (comment + epic-attention, no agent) is written instead, once.
# The legacy un-numbered marker counts as round 1 with an unknown child set.
#
# A launch failure is never a verdict (CLAUDE.md §9): no comment, no label, so
# the next run tries again. --dry-run runs the agent (the report needs the
# verdict) and prints the same report, but writes nothing to GitHub.
#
# A findings comment also carries a machine-readable findings block
# (epic_review_findings_block, lib/epic-close.sh, issue #546) on its second
# line: the poller turns those findings into children of the epic while rounds
# are left. A findings comment without the block is legacy and never does.
#
# Closing (issues #446, #546): only with --close-on-met, and only through THE
# close rule — epic_auto_close_decision in lib/epic-close.sh, the same rule the
# poller's epic pass and the supervision's sulje_epic ask — on the epic re-read
# from GitHub after the review comment landed. Criteria met for this child set
# (condition a) closes; at the round cap with findings (condition b) the
# findings go to ONE follow-up issue without run labels first, then the epic is
# closed. The close comment names the condition and that the epic can be
# reopened. The automatic close off (RUN_ISSUES_EPIC_AUTO_CLOSE=0 or the epic's
# epic-keep-open label) never closes. Comment first, close second: a failed
# close leaves the epic open (the safe direction), exit 8. Without the flag the
# script never closes — a hand-run review cannot close by surprise.
#
# Scope: never touches the children, no merge, no git writes. Started by hand,
# or by the poller when its poller.env sets RUN_ISSUES_EPIC_AUTO_REVIEW=1 (one
# review per tick, detached in tmux; --close-on-met is added while the
# automatic close is on, which is the default).
#
# Exit codes (own space — not run-epic's, not the orchestrator's):
#   0  criteria met (recorded, or --dry-run), or no review round is due (the
#      last round met the criteria, or found gaps and no trigger fired since, or
#      the round cap is already noted, or a child is open again) — silent no-op,
#      no agent call
#   1  usage error (bad flag / missing or non-numeric epic number / not a git repo
#      / un-parseable --remote)
#   2  epic not found, not open, or missing the `epic` label — nothing written
#   3  epic has no sub-issues — nothing to review, nothing written
#   4  read failure — the child set or the review material was unreadable
#      (fail-closed: partial material must not be reviewed)
#   5  no verdict — the review agent failed to launch, timed out or produced no
#      parseable result. Nothing written, so the next run retries
#   6  findings — recorded (comment + epic-attention), or would be (--dry-run)
#   7  findings, criteria met or the round-cap note, but a GitHub write failed
#      (label and/or comment). The report names which; if the comment landed,
#      its marker spends the round (or notes the cap)
#   8  the epic was to be closed (--close-on-met) but was not: criteria met and
#      recorded but the close rule refused it (epic-attention still on the epic,
#      the re-read epic does not confirm the round, or the automatic close is
#      off), or the follow-up issue or the close write failed at the round cap.
#      The epic stays open; the marker silences reruns, so close it by hand
#   9  round cap reached — the cap note (comment + epic-attention) recorded,
#      or would be (--dry-run); no agent call. Findings stay with a human. With
#      --close-on-met and findings: the follow-up issue made and the epic closed
#      instead of the note
#
# Run: epic-review.sh 101 --repo /path/to/repo
#      epic-review.sh 101 --dry-run

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Snapshot the caller's environment before any library assigns defaults
# (lib/machine-env.sh, CLAUDE.md §5.5).
# shellcheck source=lib/machine-env.sh
. "$SCRIPT_DIR/lib/machine-env.sh"
machine_env_capture
# Windows/Git Bash: LF jq output (lib/jq-binary.sh).
# shellcheck source=lib/jq-binary.sh
. "$SCRIPT_DIR/lib/jq-binary.sh"
# shellcheck source=lib/git-repo.sh
. "$SCRIPT_DIR/lib/git-repo.sh"

usage() {
  sed -n '3,5p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-1}"
}

# ---------- argument parsing ----------
EPIC=""
REPO_ROOT=""
REMOTE=""
DRY_RUN=0
CLOSE_ON_MET=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo)    REPO_ROOT="${2:-}"; shift 2 || usage 1 ;;
    --remote)  REMOTE="${2:-}"; shift 2 || usage 1 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --close-on-met) CLOSE_ON_MET=1; shift ;;
    -h|--help) usage 0 ;;
    --*)       echo "epic-review: unknown flag '$1'" >&2; usage 1 ;;
    *)
      if [ -n "$EPIC" ]; then
        echo "epic-review: unexpected argument '$1' (epic number already given as '$EPIC')" >&2
        usage 1
      fi
      EPIC="$1"; shift ;;
  esac
done

EPIC="${EPIC#\#}"
case "$EPIC" in
  ''|*[!0-9]*) echo "epic-review: epic issue number is required (e.g. epic-review.sh 101)" >&2; usage 1 ;;
esac

[ -n "$REPO_ROOT" ] || REPO_ROOT="$(pwd)"
if ! is_git_repo_root "$REPO_ROOT"; then
  echo "epic-review: '$REPO_ROOT' is not a git repository (pass --repo <path>)" >&2
  exit 1
fi
REPO_ROOT="${REPO_ROOT%/}"

# origin mode leaves OWNER_REPO empty so the helpers infer the repo from the
# working copy; a non-origin remote must target its own org explicitly.
OWNER_REPO=""
REMOTE_EFF="${REMOTE:-origin}"
if [ -n "$REMOTE" ] && [ "$REMOTE" != "origin" ]; then
  # shellcheck source=lib/git-remote.sh
  . "$SCRIPT_DIR/lib/git-remote.sh"
  if ! OWNER_REPO=$(resolve_remote_to_owner_repo "$REPO_ROOT" "$REMOTE" 2>/dev/null); then
    echo "epic-review: remote '$REMOTE' missing or its URL is un-parseable in $REPO_ROOT" >&2
    exit 1
  fi
fi

# The machine env file carries the agent CLI settings (caller wins in
# RUN_ISSUES_*). Sourced after arg parsing so --help needs nothing.
source_machine_env 2>/dev/null
# epic-review.sh brings epic.sh (fetch_issue_json, list_epic_children,
# _epic_post_attention, the marker readers), labels.sh and claude-call.sh.
# shellcheck source=lib/epic-review.sh
. "$SCRIPT_DIR/lib/epic-review.sh"
# The libraries source with `set -e`; this script handles every failure as an
# explicit exit code instead.
set +e
# The review markers and the round decision have ONE definition, in
# lib/epic.sh (issues #446, #507): the poller's _epic_review_due asks the same
# epic_review_round_state.

WORK_DIR="$(mktemp -d -t epic-review.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT
EPIC_JSON="$WORK_DIR/epic.json"

# ======================================================================
# VALIDATION (plan phase) — reads only, writes nothing.
# ======================================================================

# --- 1. the epic exists, is open and carries the `epic` label ---
if ! fetch_issue_json "$REPO_ROOT" "$EPIC" "$OWNER_REPO" "$REMOTE_EFF" > "$EPIC_JSON" 2>/dev/null \
   || [ ! -s "$EPIC_JSON" ]; then
  echo "epic-review: epic issue #$EPIC not found or not accessible in $REPO_ROOT" >&2
  exit 2
fi
EPIC_STATE="$(jq -r '.state // "" | ascii_upcase' "$EPIC_JSON" 2>/dev/null || echo "")"
if [ "$EPIC_STATE" != "OPEN" ]; then
  echo "epic-review: epic issue #$EPIC is not open (state=${EPIC_STATE:-unknown}) — nothing to review" >&2
  exit 2
fi
if ! _epic_labels_have "$EPIC_JSON" "epic"; then
  echo "epic-review: issue #$EPIC does not carry the 'epic' label — not an epic, refusing" >&2
  exit 2
fi
EPIC_TITLE="$(jq -r '.title // ""' "$EPIC_JSON" 2>/dev/null || echo "")"

# --- 2. the epic has sub-issues ---
CHILDREN_FILE="$WORK_DIR/children.tsv"
if ! list_epic_children "$REPO_ROOT" "$EPIC" "$OWNER_REPO" > "$CHILDREN_FILE" 2>/dev/null; then
  echo "epic-review: could not read the sub-issues of epic #$EPIC (unreadable graph) — refusing (fail-closed)" >&2
  exit 4
fi
if [ ! -s "$CHILDREN_FILE" ]; then
  echo "epic-review: epic #$EPIC has no sub-issues — nothing to review" >&2
  exit 3
fi
CHILD_COUNT="$(grep -c . "$CHILDREN_FILE" | tr -d ' ')"

# --- 3. which review round is due? (read from GitHub, issue #507) ---
# After the child set: the round decision compares the set the last round
# recorded. A recorded round costs nothing — no agent, no writes.
CHILDREN_FP="$(epic_review_children_fp "$(cat "$CHILDREN_FILE")")"
MAX_ROUNDS="$(epic_review_max_rounds)"
ROUND_STATE="$(epic_review_round_state "$EPIC_JSON" "$CHILDREN_FP")"
ROUND_KIND="${ROUND_STATE%% *}"
ROUND="${ROUND_STATE#* }"
case "$ROUND_KIND" in
  done|cap_noted)
    if [ "$ROUND_KIND" = "cap_noted" ]; then
      echo "epic-review: epic #$EPIC — review already recorded on the epic and the round cap ($MAX_ROUNDS) is noted; nothing to do."
    else
      echo "epic-review: epic #$EPIC — review already recorded on the epic (round $ROUND); nothing to do."
      echo "epic-review: a new round runs once every child is closed and the child set changed (after findings or met criteria), or epic-attention is removed after findings."
    fi
    exit 0 ;;
esac
# A re-review (or its cap note) follows an earlier round: it needs every child
# closed again. Round 1 keeps its pre-#507 terms (a hand-run review of an epic
# with open children is allowed).
if [ "$ROUND_KIND" != "none" ] && cut -f2 "$CHILDREN_FILE" | grep -qvx 'closed'; then
  echo "epic-review: epic #$EPIC — a re-review is triggered but a sub-issue is open; nothing to do until every sub-issue is closed."
  exit 0
fi

# _review_log <tulos> <luokka> <viesti> — the review's line in the epic's event
# log (issue #504, RUN_ISSUES_EPIC_LOG=1). The poller's snapshot cannot see a
# review, so the review records it itself, through the same writer
# (epic_log_append) the poller uses. The round travels with it (issue #507), so
# successive rounds and the cap note stay distinguishable in the log. Never on
# --dry-run; a log failure never changes the review's outcome.
_review_log() {
  [ "${RUN_ISSUES_EPIC_LOG:-0}" = "1" ] && [ "$DRY_RUN" -eq 0 ] || return 0
  local or="${EPIC_REPO:-$OWNER_REPO}" r="$ROUND" m="$MAX_ROUNDS"
  [ -n "$or" ] || or="$(cd "$REPO_ROOT" && gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || true)"
  [ -n "$or" ] || return 0
  case "$r" in ''|*[!0-9]*) r=0 ;; esac
  case "$m" in ''|*[!0-9]*) m=0 ;; esac
  # shellcheck source=lib/epic-log.sh
  declare -F epic_log_append >/dev/null 2>&1 || . "$SCRIPT_DIR/lib/epic-log.sh"
  epic_log_append "$or" "$EPIC" "$(jq -nc --arg l "$2" --arg v "$3" --arg t "$1" \
      --argjson r "$r" --argjson m "$m" \
      '{laji: "katselmus_tulos", luokka: $l, viesti: $v,
        tiedot: {tulos: $t, kierros: $r, kierroksia_enintaan: $m}}')" >/dev/null 2>&1 || true
}

# --- 3b. the round cap: one note instead of a review (no agent) ---
# With --close-on-met the close rule decides first (issue #546): findings at
# the cap go to a follow-up issue and the epic is closed — no note, no label.
if [ "$ROUND_KIND" = "cap" ] && [ "$CLOSE_ON_MET" -eq 1 ]; then
  CAP_DEC="$(epic_auto_close_decision "$EPIC_JSON" "$CHILDREN_FP" 0 1)"
  case "$CAP_DEC" in
    "close "*)
      echo "epic-review — epic #$EPIC: ${EPIC_TITLE:-(ei otsikkoa)}"
      echo "  result:        round cap reached ($ROUND/$MAX_ROUNDS rounds) with findings — follow-up issue + close"
      if [ "$DRY_RUN" -eq 1 ]; then
        echo
        echo "epic-review: dry-run — would move the findings to a follow-up issue and close epic #$EPIC ($CAP_DEC); nothing was written."
        exit 9
      fi
      echo
      read -r _k CAP_E CAP_R CAP_WHY <<<"$CAP_DEC"
      if epic_auto_close_close "$REPO_ROOT" "$EPIC" "$OWNER_REPO" "$REMOTE_EFF" "$EPIC_JSON" \
           "$CAP_E" "$CAP_R" "${CAP_WHY:-}"; then
        _review_log round_cap huomio "Katselmus: kierrosten enimmäismäärä ($MAX_ROUNDS) täyttyi löydösten kanssa: löydökset siirtyivät jatkoissueen ja epic suljettiin"
        epic_auto_close_log "$REPO_ROOT" "$OWNER_REPO" "$EPIC" "$CAP_E" "$CAP_R" "$EPIC_AUTO_CLOSE_FOLLOWUP"
        echo "epic-review: closed epic #$EPIC (condition $CAP_E)${EPIC_AUTO_CLOSE_FOLLOWUP:+ — findings in follow-up issue #$EPIC_AUTO_CLOSE_FOLLOWUP}."
        exit 9
      fi
      echo "epic-review: the round cap is reached with findings, but the follow-up issue or the close of epic #$EPIC failed — the epic stays open; the next run retries." >&2
      exit 8 ;;
  esac
fi
if [ "$ROUND_KIND" = "cap" ]; then
  echo "epic-review — epic #$EPIC: ${EPIC_TITLE:-(ei otsikkoa)}"
  echo "  result:        round cap reached ($ROUND/$MAX_ROUNDS rounds) — findings stay with a human"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo
    echo "epic-review: dry-run — would note the round cap on epic #$EPIC (comment + epic-attention); nothing was written."
    exit 9
  fi
  CAP_FILE="$WORK_DIR/cap.md"
  {
    epic_review_cap_marker "$ROUND"; echo
    echo "## /run-issues — Epicin katselmus: kierrosten enimmäismäärä täyttyi"
    echo
    if [ "$(epic_review_last_result "$EPIC_JSON")" = "criteria_met" ]; then
      echo "Alaissuejoukko muuttui sen jälkeen, kun kierros $ROUND totesi hyväksyntäkriteerit täyttyneiksi, mutta katselmuskierrosten enimmäismäärä ($MAX_ROUNDS) on täynnä, joten uutta kierrosta ei voi ajaa. Epicin sulku jää ihmiselle. Runner **ei katselmoi epiciä uudelleen** eikä sulje sitä."
    else
      echo "Katselmuskierrosten enimmäismäärä ($MAX_ROUNDS) täyttyi, ja viimeisimmän kierroksen löydökset jäävät ihmiselle. Runner **ei katselmoi epiciä uudelleen** eikä sulje sitä."
    fi
    echo
    echo "_Rajaa voi nostaa koneen asetuksella \`RUN_ISSUES_EPIC_REVIEW_ROUNDS\`._"
  } > "$CAP_FILE"
  echo
  if _epic_post_attention "$REPO_ROOT" "$EPIC" "$OWNER_REPO" "$REMOTE_EFF" "$CAP_FILE" 1; then
    echo "epic-review: noted the round cap on epic #$EPIC — comment + epic-attention."
    if [ "$(epic_review_last_result "$EPIC_JSON")" = "criteria_met" ]; then
      _review_log round_cap huomio "Katselmus: alaissuejoukko muuttui kriteerit täyttäneen kierroksen jälkeen, mutta kierrosten enimmäismäärä ($MAX_ROUNDS) täyttyi: sulku jää ihmiselle"
    else
      _review_log round_cap huomio "Katselmus: kierrosten enimmäismäärä ($MAX_ROUNDS) täyttyi, löydökset jäävät ihmiselle"
    fi
    exit 9
  fi
  echo "epic-review: a GitHub write failed on epic #$EPIC while noting the round cap — the comment and/or the epic-attention label may be missing." >&2
  exit 7
fi

# --- 4. the epic's owner/repo (the agent's epic reference and PR file reads) ---
EPIC_REPO="$OWNER_REPO"
if [ -z "$EPIC_REPO" ]; then
  EPIC_REPO="$(cd "$REPO_ROOT" && gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || echo "")"
fi
if [ -z "$EPIC_REPO" ]; then
  echo "epic-review: could not resolve owner/repo for $REPO_ROOT — refusing (fail-closed)" >&2
  exit 4
fi

# --- 5. the material (all or nothing) ---
if ! MATERIAL="$(epic_review_collect "$REPO_ROOT" "$EPIC" "$EPIC_REPO" 2>/dev/null)" \
   || [ -z "$MATERIAL" ]; then
  echo "epic-review: could not collect the review material for epic #$EPIC (a GitHub read failed) — refusing (fail-closed)" >&2
  exit 4
fi

# --- 6. the review ---
AGENT_DIR="$WORK_DIR/agent"; mkdir -p "$AGENT_DIR"
RESULT="$(epic_review_run "$AGENT_DIR" "$EPIC_REPO#$EPIC" "$MATERIAL")" || RESULT=""
FINDINGS=""
if [ "$RESULT" = "findings" ]; then
  FINDINGS="$(epic_review_findings "$AGENT_DIR/$EPIC_REVIEW_STEP.out" 2>/dev/null)"
fi

# The result into the epic's event log (see _review_log).
case "$RESULT" in
  criteria_met) _review_log criteria_met eteneminen "Katselmus, kierros $ROUND/$MAX_ROUNDS: kriteerit täyttyvät" ;;
  findings)     _review_log findings huomio "Katselmus, kierros $ROUND/$MAX_ROUNDS: löydöksiä" ;;
  *)            _review_log no_verdict huomio "Katselmus, kierros $ROUND/$MAX_ROUNDS: ei tulosta" ;;
esac

# ---------- report (identical for --dry-run and a real run) ----------
echo "epic-review — epic #$EPIC: ${EPIC_TITLE:-(ei otsikkoa)}"
echo "  repo:          $REPO_ROOT ($EPIC_REPO)"
echo "  sub-issues:    $CHILD_COUNT"
echo "  round:         $ROUND/$MAX_ROUNDS"
case "$RESULT" in
  criteria_met) echo "  result:        criteria met" ;;
  findings)
    echo "  result:        findings ($(printf '%s\n' "$FINDINGS" | grep -c .))"
    echo
    echo "  findings:"
    while IFS='|' read -r crit desc; do
      [ -n "$crit" ] || continue
      echo "    - $crit — $desc"
    done <<EOF
$FINDINGS
EOF
    ;;
  *) echo "  result:        no verdict (the review agent failed to launch, timed out or gave no parseable result)" ;;
esac

case "$RESULT" in
  criteria_met|findings) : ;;
  *)
    echo
    echo "epic-review: no verdict — nothing was written; run again to retry."
    exit 5 ;;
esac

if [ "$DRY_RUN" -eq 1 ]; then
  echo
  if [ "$RESULT" = "criteria_met" ] && [ "$CLOSE_ON_MET" -eq 1 ]; then
    echo "epic-review: dry-run — would close epic #$EPIC as completed (--close-on-met)."
  fi
  echo "epic-review: dry-run complete — nothing was written."
  [ "$RESULT" = "findings" ] && exit 6
  exit 0
fi

# ======================================================================
# APPLY — one comment (+ epic-attention for findings).
# ======================================================================
# The texts say what happens next only when this run may close (issue #546):
# --close-on-met and the automatic close on for this epic.
AUTO_CLOSE=0
if [ "$CLOSE_ON_MET" -eq 1 ] && epic_auto_close_enabled "$EPIC_JSON"; then AUTO_CLOSE=1; fi
BODY_FILE="$WORK_DIR/comment.md"
{
  epic_review_marker "$ROUND" "$RESULT" "$CHILDREN_FP"; echo
  if [ "$RESULT" = "findings" ]; then
    epic_review_findings_block "$ROUND" "$FINDINGS"; echo
    echo "## /run-issues — $EPIC_REVIEW_FINDINGS_HEADING (kierros $ROUND/$MAX_ROUNDS)"
    echo
    if [ "$AUTO_CLOSE" -eq 1 ] && [ "$ROUND" -lt "$MAX_ROUNDS" ]; then
      echo "Katselmus vertasi alaissueiden yhteisiä muutoksia epicin hyväksyntäkriteereihin ja löysi kohtia, jotka eivät täyty. Runner tekee jokaisesta löydöksestä epicin alaissueen, ja kun ne ovat valmiita, uusi katselmuskierros tarkistaa korjaukset."
    elif [ "$AUTO_CLOSE" -eq 1 ]; then
      echo "Katselmus vertasi alaissueiden yhteisiä muutoksia epicin hyväksyntäkriteereihin ja löysi kohtia, jotka eivät täyty. Tämä oli viimeinen katselmuskierros ($MAX_ROUNDS), joten runner siirtää löydökset jatkoissueen ilman ajolabeleita ja sulkee epicin."
    else
      echo "Katselmus vertasi alaissueiden yhteisiä muutoksia epicin hyväksyntäkriteereihin ja löysi kohtia, jotka eivät täyty. Runner **ei sulje epiciä** eikä korjaa löydöksiä — päätös jää ihmiselle."
    fi
    echo
    echo "**Löydökset kriteereittäin:**"
    echo
    while IFS='|' read -r crit desc; do
      [ -n "$crit" ] || continue
      echo "- **${crit}** — ${desc}"
    done <<EOF
$FINDINGS
EOF
    if [ "$AUTO_CLOSE" -ne 1 ]; then
      echo
      echo "Kun löydökset on käsitelty, poista \`epic-attention\`-label."
    fi
  else
    echo "## /run-issues — Epicin katselmus: kriteerit täyttyvät (kierros $ROUND/$MAX_ROUNDS)"
    echo
    if [ "$AUTO_CLOSE" -eq 1 ] && _epic_labels_have "$EPIC_JSON" "epic-attention"; then
      echo "Katselmus ei löytänyt hyväksyntäkriteeriä, jota alaissueiden muutokset eivät yhdessä täyttäisi. Epicillä on kuitenkin yhä \`epic-attention\`-label, joten runner **ei sulje epiciä** — sulkupäätös jää ihmiselle."
    elif [ "$AUTO_CLOSE" -eq 1 ]; then
      echo "Katselmus ei löytänyt hyväksyntäkriteeriä, jota alaissueiden muutokset eivät yhdessä täyttäisi. Runner sulkee epicin tämän katselmuksen perusteella."
    else
      echo "Katselmus ei löytänyt hyväksyntäkriteeriä, jota alaissueiden muutokset eivät yhdessä täyttäisi. Runner **ei sulje epiciä** — sulkupäätös jää ihmiselle."
    fi
  fi
  echo
  if [ "$RESULT" = "findings" ] && [ "$AUTO_CLOSE" -eq 1 ]; then
    echo "_Automaattisen sulun voi kytkeä pois tältä epiciltä labelilla \`$EPIC_KEEP_OPEN_LABEL\`. Kierroksia on enintään $MAX_ROUNDS._"
  elif [ "$RESULT" = "findings" ]; then
    echo "_Uusi katselmuskierros alkaa, kun kaikki alaissueet ovat taas suljettuja ja alaissueiden joukko on muuttunut, tai kun \`epic-attention\`-label poistetaan. Kierroksia on enintään $MAX_ROUNDS._"
  else
    echo "_Katselmus päättyi täyttyneisiin kriteereihin, joten uutta kierrosta ei tehdä._"
  fi
} > "$BODY_FILE"

WITH_LABEL=0; [ "$RESULT" = "findings" ] && WITH_LABEL=1
echo
if _epic_post_attention "$REPO_ROOT" "$EPIC" "$OWNER_REPO" "$REMOTE_EFF" "$BODY_FILE" "$WITH_LABEL"; then
  if [ "$RESULT" = "findings" ]; then
    echo "epic-review: recorded on epic #$EPIC — comment + epic-attention."
    exit 6
  fi
  echo "epic-review: recorded on epic #$EPIC — comment (no label: criteria met)."
  [ "$CLOSE_ON_MET" -eq 1 ] || exit 0
  # Closed only here: criteria_met, the record landed, not a dry-run — and THE
  # close rule (epic_auto_close_decision, issue #546; it asks the #527 close
  # gate) says `close a` on the epic as GitHub now has it: the newest round
  # met the criteria for this child set and epic-attention is not on the epic.
  # The poller's epic pass and the supervision's sulje_epic ask the same rule.
  GATE_JSON="$WORK_DIR/epic-after.json"
  if fetch_issue_json "$REPO_ROOT" "$EPIC" "$OWNER_REPO" "$REMOTE_EFF" > "$GATE_JSON" 2>/dev/null \
     && [ -s "$GATE_JSON" ]; then
    DEC="$(epic_auto_close_decision "$GATE_JSON" "$CHILDREN_FP" 0 1)"
  else
    DEC="wait unreadable 0"
  fi
  case "$DEC" in
    "close a "*) : ;;
    *)
      case "$DEC" in
        off)                why="the automatic close is off (RUN_ISSUES_EPIC_AUTO_CLOSE=0 or the epic's $EPIC_KEEP_OPEN_LABEL label)" ;;
        "wait held "*)      why="epic-attention is on the epic — remove it once the earlier findings are handled" ;;
        "wait unreadable "*) why="the epic could not be re-read to confirm the review (fail-closed)" ;;
        *)                  why="the epic's newest review round does not confirm this child set ($DEC)" ;;
      esac
      echo "epic-review: criteria met and recorded, but epic #$EPIC was not closed: $why." >&2
      echo "epic-review: the epic stays open and the review is not repeated — close it by hand." >&2
      exit 8 ;;
  esac
  read -r _k CL_E CL_R _w <<<"$DEC"
  if epic_auto_close_close "$REPO_ROOT" "$EPIC" "$OWNER_REPO" "$REMOTE_EFF" "$GATE_JSON" "$CL_E" "$CL_R" "" \
       2>"$WORK_DIR/close.err"; then
    epic_auto_close_log "$REPO_ROOT" "$OWNER_REPO" "$EPIC" "$CL_E" "$CL_R" ""
    echo "epic-review: closed epic #$EPIC as completed (--close-on-met)."
    exit 0
  fi
  echo "epic-review: criteria met and recorded, but closing epic #$EPIC failed: $(head -n 1 "$WORK_DIR/close.err" 2>/dev/null)" >&2
  echo "epic-review: the epic stays open and the review is not repeated — close it by hand." >&2
  exit 8
fi
echo "epic-review: a GitHub write failed on epic #$EPIC — check the epic: the comment and/or the epic-attention label may be missing." >&2
echo "epic-review: if the comment is missing, run again; if only the label is missing, add epic-attention by hand." >&2
exit 7
