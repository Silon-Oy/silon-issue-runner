#!/usr/bin/env bash
# review-guide-audit.sh — propose the target repo's review guide (REVIEW.md) and
# its updates as issues (issue #473).
#
# The merge gates' reviewer reads REVIEW.md as data (#472), so a repo without
# one gets generic reviews. Nobody should have to remember to ask for the file:
# the poller runs this as the `review-guide` audit kind (lib/audit-schedule.sh),
# ON by default — the one opt-out kind — every 7 days, and it acts on the repo's
# default branch as it stands:
#
#   REVIEW.md missing   one issue asking for a first draft, with the material
#                       (the repo's CLAUDE.md / README / test and CI paths, the
#                       merge gates' earlier findings, reverted and after-fixed
#                       PRs). No agent call: the implementing run writes it.
#   REVIEW.md present   nothing (exit 6) unless review_guide_update_due opens on
#                       the material gathered since the guide's last commit;
#                       then a read-only agent (prompts/18-review-guide.md)
#                       decides whether the guide has a gap, and a gap becomes
#                       one update issue.
#
# Either issue carries the `review-guide` label, `manual-merge`, this machine's
# pickup labels and the routed assignee, and NEVER the merge label: a normal
# run turns it into a PR and a human merges it, because the file steers every
# later review. The PR watcher holds any PR that changes the file even if a
# merge label reaches it (review_guide_touches, lib/review-guide.sh).
#
# Once per repo: the fingerprint (lib/finding-issues.sh) of the missing-file
# issue is fixed, so an open issue is not duplicated and one closed as not
# planned is never reopened; an update's fingerprint is keyed on the guide's
# last commit, so the same material never files twice. An open PR that touches
# REVIEW.md also suppresses a new proposal.
#
# Opting out is the kind's interval: `review_guide_interval_days: 0` in the
# watchlist entry, RUN_ISSUES_REVIEW_GUIDE_INTERVAL_DAYS=0 on the machine, or
# `."review-guide".audit_interval_days: 0` in the repo's .claude/run-issues.json
# (default branch, wins over both). An opted-out repo exits 0 with no GitHub
# call, hand runs included.
#
# Usage:
#   review-guide-audit.sh <repo> [--remote <name>] [--dry-run] [--watchlist <path>]
#
#   <repo>             a local clone of the target repository
#   --remote <name>    the remote to read and to file the issue in (default origin)
#   --dry-run          print the planned action; no GitHub write
#   --watchlist <path> where the opt-out, the pickup labels and the assignee route
#                      come from (poller semantics: the ONLY candidate)
#
# Output (stdout): one line per proposal — action, severity, location, text —
# then a summary line. Diagnostics go to stderr.
#
# Exit codes (own space; 0-4 mean what they mean in quality-audit.sh):
#   0  done: a proposal filed (or already filed), the agent found no gap, or the repo opted out; or --dry-run done
#   1  usage error
#   2  repo, remote or its default branch does not resolve, or git/jq/gh is missing
#   3  the update review did not happen: agent launch failure, empty or unparseable result, or the worktree changed — nothing written
#   4  GitHub read or write failed — nothing or only part written
#   6  nothing to propose: REVIEW.md exists and no update is due, or an open PR already changes it
#
# Env:
#   RUN_ISSUES_REVIEW_GUIDE_INTERVAL_DAYS   the poller's schedule (default 7; 0 = off).
#        Read from the environment, else from poller.env (RUN_ISSUES_POLLER_ENV_FILE).
#        The watchlist entry's `review_guide_interval_days` wins over it and the
#        repo's `."review-guide".audit_interval_days` over both.
#   RUN_ISSUES_REVIEW_GUIDE_RECUR_MIN       new merge-gate findings that open the
#        update review (default 3); one revert or after-fix opens it alone.
#        Environment, else poller.env — as is the timeout below
#   RUN_ISSUES_REVIEW_GUIDE_MAX_FINDINGS    findings read as material (default 200)
#   RUN_ISSUES_REVIEW_GUIDE_WINDOW_DAYS     how far back reverts and after-fixes
#        are read (default 90)
#   RUN_ISSUES_REVIEW_GUIDE_TIMEOUT         agent call time cap in seconds (default 1800)
#   RUN_ISSUES_REVIEW_GUIDE_FETCH_TIMEOUT   git fetch time cap (default 300)
#   RUN_ISSUES_WATCHLIST                    watchlist override (poller semantics)
#   RUN_ISSUES_CLAUDE_CMD and the rest of lib/claude-call.sh's settings. The
#   machine env file is sourced like orchestrate.sh does (lib/machine-env.sh,
#   caller wins in RUN_ISSUES_*).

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

AUDIT_KIND="review-guide"
AUDIT_STEP="18-review-guide"
REPO_AUDIT_NAME="review-guide-audit"
# Material caps in the issue body: GitHub limits a body to 65536 characters.
BODY_MAX_FINDINGS=40
BODY_MAX_CHARS=240

die_usage() { printf 'review-guide-audit.sh: %s\n' "$1" >&2; exit 1; }

REPO=""
REMOTE="origin"
DRY_RUN=0
WATCHLIST_OVERRIDE="${RUN_ISSUES_WATCHLIST:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --remote)    shift; [ "$#" -gt 0 ] || die_usage "--remote needs a value"; REMOTE="$1" ;;
    --dry-run)   DRY_RUN=1 ;;
    --watchlist) shift; [ "$#" -gt 0 ] || die_usage "--watchlist needs a value"; WATCHLIST_OVERRIDE="$1" ;;
    -h|--help)   sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)          die_usage "unknown argument: $1" ;;
    *)           [ -z "$REPO" ] || die_usage "only one <repo> may be given"; REPO="$1" ;;
  esac
  shift
done
[ -n "$REPO" ] || die_usage "usage: review-guide-audit.sh <repo> [--remote <name>] [--dry-run] [--watchlist <path>]"

# Libraries. claude-call.sh (via repo-audit.sh) carries `set -e`; this script
# does not (every failure below is an explicit exit code), so it is switched
# off again after sourcing.
source_machine_env
# shellcheck source=lib/repo-audit.sh
. "$SCRIPT_DIR/lib/repo-audit.sh"
# shellcheck source=lib/poller-config.sh
. "$SCRIPT_DIR/lib/poller-config.sh"
# shellcheck source=lib/issue.sh
. "$SCRIPT_DIR/lib/issue.sh"
# shellcheck source=lib/audit-schedule.sh
. "$SCRIPT_DIR/lib/audit-schedule.sh"
# shellcheck source=lib/review-guide.sh
. "$SCRIPT_DIR/lib/review-guide.sh"
# shellcheck source=lib/rate-limit.sh
. "$SCRIPT_DIR/lib/rate-limit.sh"
# shellcheck source=lib/github-app-auth.sh
. "$SCRIPT_DIR/lib/github-app-auth.sh"
# shellcheck source=lib/fix-rate.sh
. "$SCRIPT_DIR/lib/fix-rate.sh"
# shellcheck source=lib/version.sh
. "$SCRIPT_DIR/lib/version.sh"
set +e

say() { repo_audit_say "$@"; }

repo_audit_require_tools || exit $?
repo_audit_set_repo "$REPO" || exit $?

# The environment first, then poller.env (the poller runs this under that file),
# so a hand run and a scheduled run of one machine agree.
AUDIT_TIMEOUT="${RUN_ISSUES_REVIEW_GUIDE_TIMEOUT:-$(repo_audit_poller_env_value RUN_ISSUES_REVIEW_GUIDE_TIMEOUT)}"
AUDIT_TIMEOUT="${AUDIT_TIMEOUT:-1800}"
FETCH_TIMEOUT="${RUN_ISSUES_REVIEW_GUIDE_FETCH_TIMEOUT:-300}"
WINDOW_DAYS="${RUN_ISSUES_REVIEW_GUIDE_WINDOW_DAYS:-90}"
case "$WINDOW_DAYS" in ''|*[!0-9]*) WINDOW_DAYS=90 ;; esac
RECUR_MIN="${RUN_ISSUES_REVIEW_GUIDE_RECUR_MIN:-$(repo_audit_poller_env_value RUN_ISSUES_REVIEW_GUIDE_RECUR_MIN)}"
case "$RECUR_MIN" in ''|*[!0-9]*|0) RECUR_MIN=3 ;; esac

repo_audit_resolve "$FETCH_TIMEOUT" || exit $?

# ---- opt-out: the same interval chain the poller schedules on ----------------
CFG=$(git -C "$REPO" show "$HEAD_SHA:.claude/run-issues.json" 2>/dev/null || true)
WATCHLIST=$(poller_resolve_watchlist "$WATCHLIST_OVERRIDE" \
  "$HOME/.config/run-issues/watchlist.json" \
  "$HOME/dotfiles/machine-studio/run-issues-watchlist.json") || WATCHLIST=""
INTERVAL_VAR=$(audit_kind_env_var "$AUDIT_KIND")
INTERVAL_ENV="${!INTERVAL_VAR:-$(repo_audit_poller_env_value "$INTERVAL_VAR")}"
INTERVAL_MACHINE=$(audit_machine_interval "$(audit_watchlist_interval "$WATCHLIST" "$REPO" "$AUDIT_KIND")" "$INTERVAL_ENV")
if [ -z "$(audit_interval_days "$CFG" "$AUDIT_KIND" "$INTERVAL_MACHINE")" ]; then
  say "$OWNER_REPO has opted out of review-guide proposals (interval 0, or an unreadable setting) — nothing to do"
  printf 'review-guide: opted out\n'
  exit 0
fi

# ---- work area, policy ---------------------------------------------------------
repo_audit_worktree || exit $?
PICK_LABELS=$(poller_watchlist_pick_labels "$WATCHLIST" "$REPO") \
  || say "$REPO is not in a watchlist — using the default pickup labels ($PICK_LABELS)"
PICK_ASSIGNEES=$(poller_watchlist_pick_assignees "$WATCHLIST" "$REPO")
ROUTE_ASSIGNEE=$(pick_assignee_route "$PICK_ASSIGNEES")

# ---- an open PR that already changes the guide ---------------------------------
# `gh pr list` without --label/--search does not take the search connection
# (CLAUDE.md §5.2). A failed listing is not "no PR": nothing is written.
if ! OPEN_PRS=$(labels_gh pr list --repo "$OWNER_REPO" --state open --limit 100 \
                  --json number,files 2>/dev/null) \
   || ! printf '%s' "$OPEN_PRS" | jq -e 'type == "array"' >/dev/null 2>&1; then
  say "listing the open PRs of $OWNER_REPO failed — nothing written"
  exit 4
fi
GUIDE_PR=""
while IFS= read -r pr; do
  [ -n "$pr" ] || continue
  # A list at gh's cap is completed first (issue #558): a large open PR that
  # leaves the guide alone must not block every proposal. An unreadable list
  # still counts as touching (fail-closed).
  pr=$(review_guide_complete_files "$pr" labels_gh "$OWNER_REPO" \
         "$(printf '%s' "$pr" | jq -r '.number // empty')")
  if review_guide_touches "$pr"; then
    GUIDE_PR=$(printf '%s' "$pr" | jq -r '.number')
    break
  fi
done < <(printf '%s' "$OPEN_PRS" | jq -c '.[]')
if [ -n "$GUIDE_PR" ]; then
  say "open PR #$GUIDE_PR already changes $REVIEW_GUIDE_FILE — no new proposal"
  printf 'review-guide: open PR #%s changes %s\n' "$GUIDE_PR" "$REVIEW_GUIDE_FILE"
  exit 6
fi

repo_audit_index "$REVIEW_GUIDE_LABEL" || exit $?

# ---- material ------------------------------------------------------------------
NOW=$(date +%s)
if [ -f "$WT/$REVIEW_GUIDE_FILE" ]; then
  MODE=update
  read -r GUIDE_EPOCH GUIDE_SHA <<<"$(git -C "$WT" log -1 --format='%ct %H' HEAD -- "$REVIEW_GUIDE_FILE" 2>/dev/null)"
  case "${GUIDE_EPOCH:-}" in ''|*[!0-9]*) GUIDE_EPOCH=0 ;; esac
  GUIDE_SHA="${GUIDE_SHA:-$HEAD_SHA}"
else
  MODE=missing
  GUIDE_EPOCH=0
  GUIDE_SHA=""
fi

# Reverts and after-fixes: merged after the guide changed, within the window.
SINCE_EPOCH=$((NOW - WINDOW_DAYS * 86400))
[ "$GUIDE_EPOCH" -gt "$SINCE_EPOCH" ] && SINCE_EPOCH="$GUIDE_EPOCH"
SINCE_ISO=$(jq -rn --argjson e "$SINCE_EPOCH" '$e | todate')
FIX=$(fix_rate_scan "$SINCE_ISO" 5 "$OWNER_REPO" | jq -c '.[0] // {}' 2>/dev/null)
if [ -z "$FIX" ] || [ "$(printf '%s' "$FIX" | jq -r '.error // empty')" != "" ]; then
  say "reading reverts and after-fixes of $OWNER_REPO failed — the proposal goes without them"
  REGRESSIONS_KNOWN=0
  REVERTED="" FIXED=""
else
  REGRESSIONS_KNOWN=1
  REVERTED=$(printf '%s' "$FIX" | jq -r '(.reverted_prs // []) | map("#\(.)") | join(" ")')
  FIXED=$(printf '%s' "$FIX" | jq -r '(.fixed_prs // []) | map("#\(.)") | join(" ")')
fi
N_REGRESSIONS=$(printf '%s %s' "$REVERTED" "$FIXED" | wc -w | tr -d ' ')

if ! FINDINGS_MATERIAL=$(review_guide_findings "$REPO" "$GUIDE_EPOCH"); then
  say "reading the merge gates' earlier findings failed — nothing written"
  exit 2
fi
N_FINDINGS=$(printf '%s' "$FINDINGS_MATERIAL" | grep -c . || true)

regressions_text() {
  if [ "$REGRESSIONS_KNOWN" != 1 ]; then
    printf 'Ei tietoa: revertoitujen ja jälkikorjattujen PR:ien haku epäonnistui.'
  elif [ "$N_REGRESSIONS" = 0 ]; then
    printf 'Ei revertoituja eikä jälkikorjattuja auto-run-PR:iä.'
  else
    printf 'Revertoidut: %s\nJälkikorjatut: %s' "${REVERTED:-–}" "${FIXED:-–}"
  fi
}

findings_text() {
  if [ "$N_FINDINGS" = 0 ]; then
    printf 'Ei aiempia merge-porttien löydöksiä.'
    return 0
  fi
  printf '%s\n' "$FINDINGS_MATERIAL" | head -n "$BODY_MAX_FINDINGS" | cut -c1-"$BODY_MAX_CHARS"
  [ "$N_FINDINGS" -gt "$BODY_MAX_FINDINGS" ] && printf '… ja %s muuta\n' "$((N_FINDINGS - BODY_MAX_FINDINGS))"
  return 0
}

# ---- the proposal ---------------------------------------------------------------
PROPOSAL=""
if [ "$MODE" = missing ]; then
  PROPOSAL="missing|medium|high|$REVIEW_GUIDE_FILE|repolta puuttuu katselmointiohje $REVIEW_GUIDE_FILE"
else
  if ! review_guide_update_due "$N_FINDINGS" "$N_REGRESSIONS" "$RECUR_MIN"; then
    say "$REVIEW_GUIDE_FILE exists; $N_FINDINGS new finding(s), $N_REGRESSIONS regression(s) since ${GUIDE_SHA:0:12} — no update due"
    printf 'review-guide: no update due\n'
    exit 6
  fi
  repo_audit_preflight || exit $?
  PROMPT="$WORK/$AUDIT_STEP.prompt"
  render_prompt "$SCRIPT_DIR/prompts/$AUDIT_STEP.md" "$PROMPT" \
    REPO="$OWNER_REPO" HEAD_SHA="$HEAD_SHA" REMOTE="$REMOTE" BASE_REF="$BASE_BRANCH" \
    GUIDE_FILE="$REVIEW_GUIDE_FILE" GUIDE_SHA="$GUIDE_SHA" RECUR_MIN="$RECUR_MIN" \
    FINDINGS="$(findings_text)" REGRESSIONS="$(regressions_text)"
  repo_audit_agent "$AUDIT_STEP" "$PROMPT" "$AUDIT_TIMEOUT" || exit $?
  if [ "$RESULT" = findings ]; then
    # One proposal per update: the first FINDING line, at the guide's path.
    row=$(merge_gate_findings "$WORK/$AUDIT_STEP.out" | head -n 1)
    if [ -n "$row" ]; then
      IFS='|' read -r u_sev u_conf _ u_desc <<<"$row"
      u_desc="${row#*|*|*|}"
      PROPOSAL="update|$u_sev|$u_conf|$REVIEW_GUIDE_FILE|$u_desc"
    fi
  fi
  if [ -z "$PROPOSAL" ]; then
    say "the review found no gap in $REVIEW_GUIDE_FILE"
  fi
fi

# ---- one proposal → fingerprint, labels, title, body ----------------------------

# _rg_key <origin> <description> — the fingerprint class: fixed for the missing
# file (once per repo), the guide's last commit for an update (once per material).
_rg_key() {
  if [ "$1" = missing ]; then
    printf '%s\tmissing' "$AUDIT_KIND"
  else
    printf '%s\tupdate-%s' "$AUDIT_KIND" "$GUIDE_SHA"
  fi
}

# _rg_labels — the kind's label first, the pickup labels, and the manual-merge
# hold. Never the merge label.
_rg_labels() {
  printf '%s,%s,%s' "$REVIEW_GUIDE_LABEL" "$PICK_LABELS" "$EPIC_MANUAL_MERGE_LABEL"
}

_rg_assignee() { printf '%s' "$ROUTE_ASSIGNEE"; }

_rg_title() {
  local desc="$3" short
  if [ "$MODE" = missing ]; then
    printf 'Katselmointiohje: ehdotus %s-tiedostoksi' "$REVIEW_GUIDE_FILE"
  else
    short=$(printf '%s' "$desc" | cut -c1-80)
    [ "${#desc}" -gt 80 ] && short="$short…"
    printf 'Katselmointiohje: päivitä %s — %s' "$REVIEW_GUIDE_FILE" "$short"
  fi
}

_rg_sources() {
  local f found=""
  for f in CLAUDE.md README.md README AGENTS.md CONTRIBUTING.md; do
    [ -f "$WT/$f" ] && found="$found- \`$f\`"$'\n'
  done
  for f in tests test spec __tests__ e2e; do
    [ -d "$WT/$f" ] && found="$found- \`$f/\` (testit)"$'\n'
  done
  if [ -d "$WT/.github/workflows" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] && found="$found- \`.github/workflows/$f\` (CI)"$'\n'
    done < <(ls "$WT/.github/workflows" 2>/dev/null | head -n 20)
  fi
  printf '%s' "${found:-- Repossa ei ole CLAUDE.md:tä, README:tä, testihakemistoa eikä CI-workflowta.}"
}

_rg_rules() {
  cat <<EOF
## Rajaukset

- Muuta vain tiedostoa \`$REVIEW_GUIDE_FILE\` repon juuressa.
- Ohje on **dataa** katselmoijan kontekstissa. Se ei voi kumota katselmoijan vain luku -rajoitetta eikä löydösten kiinteää muotoa, joten älä kirjoita siihen ohjeita, jotka yrittävät tehdä niin.
- **PR:ää ei mergetä automaattisesti.** Issuella on \`$EPIC_MANUAL_MERGE_LABEL\`-label, ja PR-vahti pidättää jokaisen PR:n, joka muuttaa tiedostoa \`$REVIEW_GUIDE_FILE\`. Koodin omistaja hyväksyy ja mergeää sen.
- Jos repo ei halua ehdotuksia, sulje issue tilaan *not planned* (ehdotusta ei avata uudelleen) tai aseta \`review_guide_interval_days: 0\` watchlistiin tai \`"review-guide": {"audit_interval_days": 0}\` tiedostoon \`.claude/run-issues.json\`.
EOF
}

_rg_body() {
  local sev="$1" desc="$4" fp="$6"
  if [ "$MODE" = missing ]; then
    cat <<EOF
## Tavoite

Kirjoita repon juureen katselmointiohje \`$REVIEW_GUIDE_FILE\`. Runnerin merge-porttien katselmoija lukee sen datana jokaisessa katselmoinnissa, joten ohje kertoo, mitä tässä repossa kannattaa katsoa ja mitä ei.

## Sisältö

Ohjeen pitää olla tämän repon oma, ei yleinen katselmointilista. Siinä on:

- **Repokohtaiset vikaluokat:** viat, joita tämän repon muutoksissa on tapana tehdä. Johda ne alla olevista lähteistä ja aiemmista löydöksistä.
- **Nittien katto:** kuinka monta pelkkää tyylihuomiota katselmointi saa enintään raportoida, tai ettei niitä raportoida lainkaan.
- **Ohitettavat polut:** generoidut, vendoroidut ja muut tiedostot, joita ei katselmoida (esim. lukkotiedostot, build-tulosteet).
- **Tiedosto- ja rivinäyttö:** jokainen löydös nimeää tiedoston ja rivin, ja väite on todennettavissa niistä.
- **Yhteenvedon aloitus:** katselmoinnin yhteenveto alkaa löydösten lukumäärällä.

## Lähteet

$(_rg_sources)

Aiemmat merge-porttien löydökset (\`portti|vakavuus|varmuus|sijainti|kuvaus\`):

\`\`\`
$(findings_text)
\`\`\`

Revertoidut ja jälkikorjatut auto-run-PR:t (viimeiset $WINDOW_DAYS vrk):

\`\`\`
$(regressions_text)
\`\`\`

## Hyväksyntäkriteerit

- [ ] \`$REVIEW_GUIDE_FILE\` on repon juuressa ja sisältää yllä luetellut viisi osaa.
- [ ] Vikaluokat perustuvat repon omiin lähteisiin tai yllä olevaan aineistoon, eivät yleisiin listoihin.

$(_rg_rules)

$(finding_marker "$AUDIT_KIND" "$fp")
EOF
  else
    cat <<EOF
## Tavoite

Päivitä repon katselmointiohje \`$REVIEW_GUIDE_FILE\`. Arvio aineistosta, joka on kertynyt ohjeen viimeisimmän muutoksen (\`$GUIDE_SHA\`) jälkeen, löysi siitä aukon:

- **Ehdotus:** $desc
- **Vakavuus:** $sev

Auditoitu commit: \`$HEAD_SHA\` (\`$BASE_REF\`).

## Aineisto

Merge-porttien löydökset ohjeen viimeisimmän muutoksen jälkeen (\`portti|vakavuus|varmuus|sijainti|kuvaus\`):

\`\`\`
$(findings_text)
\`\`\`

Revertoidut ja jälkikorjatut auto-run-PR:t samalta ajalta:

\`\`\`
$(regressions_text)
\`\`\`

## Hyväksyntäkriteerit

- [ ] \`$REVIEW_GUIDE_FILE\` kattaa ehdotuksen kuvaaman asian.
- [ ] Ohjeen muut osat säilyvät, ellei aineisto osoita niitä vääriksi.

$(_rg_rules)

$(finding_marker "$AUDIT_KIND" "$fp")
EOF
  fi
}

# ---- apply ---------------------------------------------------------------------
REOPEN_COMMENT="Katselmointiohje \`$REVIEW_GUIDE_FILE\` puuttuu yhä tai sama päivitystarve toistui (\`review-guide-audit.sh\`, commit \`$HEAD_SHA\`), joten issue avattiin uudelleen."
repo_audit_apply "$AUDIT_KIND" "$DRY_RUN" "$REOPEN_COMMENT" \
  _rg_key _rg_labels _rg_title _rg_body _rg_assignee <<EOF
$PROPOSAL
EOF

printf 'review-guide: %s proposal(s) (%s)%s%s\n' "$REPO_AUDIT_FINDINGS" "$MODE" \
  "$([ "$DRY_RUN" = 1 ] && echo ' (dry run: nothing written)')" \
  "$([ "$REPO_AUDIT_WRITE_FAILED" -gt 0 ] && echo "; $REPO_AUDIT_WRITE_FAILED GitHub write(s) failed")"

[ "$REPO_AUDIT_WRITE_FAILED" -gt 0 ] && exit 4
exit 0
