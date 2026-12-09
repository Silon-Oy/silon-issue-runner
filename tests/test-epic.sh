#!/usr/bin/env bash
# test-epic.sh — epic-level auto-run automation (issue #81): lib/issue.sh's
# is_epic / list_epic_children and lib/epic.sh's epic_list_open /
# epic_process_one.
#
# WHAT IS PINNED HERE (the acceptance criteria of #81):
#   - is_epic contract: 1/0 on a good read, fail-closed (rc 2) on an unreadable
#     one — the claim-time gate (orchestrate.sh S2c) is only as safe as this.
#   - list_epic_children: native sub-issues are canonical; the body task-list is
#     a fallback used only when there are zero native children; cross-repo
#     children are excluded.
#   - epic_list_open pins the epic search string (is:open label:epic + run
#     labels), the sibling of test-issue-pick.sh's pickup-search pin.
#   - epic_process_one: propagation adds auto-run to OPEN children that lack it,
#     is IDEMPOTENT (already-labelled / wip / closed children are skipped),
#     escalates a needs-human child to the epic exactly ONCE, and announces
#     completion (summary comment + epic-complete label) exactly ONCE.
#   - the opt-in automatic review (issue #446): defaults change nothing; with
#     RUN_ISSUES_EPIC_AUTO_REVIEW=1 a complete epic without the review marker is
#     named in EPIC_REVIEW_DUE, and a reviewed one never again.
#
# `gh` is a STATEFUL mock: labels added and comments posted are written back into
# the fixture state, so a SECOND epic_process_one call on the same epic sees the
# first call's marker/label — that is how the "exactly once" idempotency is
# verified end to end, not just asserted on a single pass.
#
# Run: bash tests/test-epic.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
ISSUE_LIB="$HERE/../lib/issue.sh"
EPIC_LIB="$HERE/../lib/epic.sh"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed — epic helpers exercise real jq filters"
  exit 0
fi

WORK=$(mktemp -d -t epictest.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

FAIL=0
fail() { echo "FAIL: $*"; FAIL=1; }
pass() { echo "PASS: $*"; }

# --- stateful fixture store ------------------------------------------------
STATE="$WORK/state"; mkdir -p "$STATE/labels" "$STATE/body" "$STATE/title" "$STATE/comments" "$STATE/subissues"
REC="$WORK/rec";     mkdir -p "$REC"
: > "$REC/labels_add"      # lines: <number>:<csv>
: > "$REC/labels_add_repo" # lines: <owner/repo>#<number>:<csv> (issue #92)
: > "$REC/labels_ensure"   # lines: <label>
: > "$REC/comment_post"    # lines: <number>
: > "$REC/search"          # lines: the epic_list_open --search string

seed_labels()    { printf '%s' "$2" > "$STATE/labels/$1"; }
seed_body()      { printf '%s' "$2" > "$STATE/body/$1"; }
seed_title()     { printf '%s' "$2" > "$STATE/title/$1"; }
seed_subissues() { printf '%s' "$2" > "$STATE/subissues/$1"; }   # JSON array
seed_open()      { printf '%s' "$1" > "$STATE/open"; }           # JSON [{number}]
# comments/<n>.jsonl: one JSON object per line

# --- gh mock ---------------------------------------------------------------
BIN="$WORK/bin"; mkdir -p "$BIN"
cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
set -u
STATE="$STATE"
REC="$REC"

# Build a full issue object for issue \$1 from the mutable state.
build_obj() {
  local n="\$1"
  local csv=""; [ -f "\$STATE/labels/\$n" ] && csv="\$(cat "\$STATE/labels/\$n")"
  local body=""; [ -f "\$STATE/body/\$n" ] && body="\$(cat "\$STATE/body/\$n")"
  local title=""; [ -f "\$STATE/title/\$n" ] && title="\$(cat "\$STATE/title/\$n")"
  local labels_json comments_json
  labels_json=\$(jq -cn --arg csv "\$csv" '\$csv | split(",") | map(select(length>0) | {name:.})')
  if [ -s "\$STATE/comments/\$n.jsonl" ]; then
    comments_json=\$(jq -s '.' "\$STATE/comments/\$n.jsonl")
  else
    comments_json='[]'
  fi
  jq -n --argjson labels "\$labels_json" --arg body "\$body" --arg title "\$title" \\
        --argjson comments "\$comments_json" \\
        '{title:\$title, body:\$body, labels:\$labels, comments:\$comments, state:"OPEN", author:{login:"tester"}}'
}

sub="\$1"
case "\$sub" in
  repo)
    # repo view --json nameWithOwner --jq .nameWithOwner
    printf 'silon-oy/demo\n' ;;

  issue)
    action="\$2"
    case "\$action" in
      list)
        # issue list --search S --limit N --json number --jq E
        # Two distinct callers land here:
        #   - epic_list_open: has --search "is:open label:epic …" → epic fixture.
        #   - list_epic_children's authoritative open-issue-set fetch (issue #91):
        #     --state open, NO --search → return the seeded open set (\$STATE/open).
        search=""; expr=""; prev=""
        for a in "\$@"; do
          case "\$prev" in --search) search="\$a";; --jq) expr="\$a";; esac
          prev="\$a"
        done
        if [ -n "\$search" ]; then
          printf '%s\n' "\$search" >> "\$REC/search"
          # Fixture: epics 100 and 200 exist and carry the run labels.
          echo '[{"number":100},{"number":200}]' | jq -r "\$expr"
        else
          open="[]"; [ -f "\$STATE/open" ] && open="\$(cat "\$STATE/open")"
          if [ -n "\$expr" ]; then printf '%s' "\$open" | jq -r "\$expr"; else printf '%s\n' "\$open"; fi
        fi ;;
      view)
        n="\$3"; expr=""; prev=""
        for a in "\$@"; do case "\$prev" in --jq) expr="\$a";; esac; prev="\$a"; done
        obj="\$(build_obj "\$n")"
        if [ -n "\$expr" ]; then printf '%s' "\$obj" | jq -r "\$expr"; else printf '%s' "\$obj"; fi ;;
      comment)
        # issue comment N --body-file (-|FILE)
        n="\$3"; file=""; prev=""
        for a in "\$@"; do case "\$prev" in --body-file) file="\$a";; esac; prev="\$a"; done
        body=""
        if [ "\$file" = "-" ] || [ -z "\$file" ]; then body="\$(cat)"; else body="\$(cat "\$file")"; fi
        jq -n --arg b "\$body" '{body:\$b}' >> "\$STATE/comments/\$n.jsonl"
        printf '%s\n' "\$n" >> "\$REC/comment_post" ;;
    esac ;;

  api)
    # Detect graphql, and the REST path (the first repos/… argument). This is
    # robust to --method/--paginate ordering, unlike positional scanning.
    path=""; graphql=0
    for a in "\$@"; do
      case "\$a" in
        graphql)  graphql=1 ;;
        repos/*)  [ -z "\$path" ] && path="\$a" ;;
      esac
    done

    if [ "\$graphql" = 1 ]; then
      # _epic_child_pr_refs: no PRs in fixtures → empty.
      expr=""; prev=""
      for a in "\$@"; do case "\$prev" in --jq) expr="\$a";; esac; prev="\$a"; done
      echo '{"data":{"repository":{"issue":{"closedByPullRequestsReferences":{"nodes":[]}}}}}' | jq -r "\${expr:-.}"
      exit 0
    fi

    case "\$path" in
      *"/issues?"*)
        # epic_list_open (issue #133): REST, not `gh issue list --search`. The
        # `--label` form is what routes gh's issue list through the GraphQL
        # search connection, which was blocked for 27 hours on 2026-08-28/29.
        printf '%s\n' "\$path" >> "\$REC/search"
        expr=""; prev=""
        for a in "\$@"; do case "\$prev" in --jq) expr="\$a";; esac; prev="\$a"; done
        echo '[{"number":100},{"number":200}]' | jq -r "\${expr:-.}"
        exit 0 ;;
      *"/sub_issues")
        n="\${path##*/issues/}"; n="\${n%%/*}"
        if [ -f "\$STATE/subissues/\$n" ]; then cat "\$STATE/subissues/\$n"; else echo '[]'; fi ;;
      *"/issues/"*"/labels")
        # labels_add: -f labels[]=X ...
        n="\${path##*/issues/}"; n="\${n%%/*}"
        # owner/repo segment of the path, so a test can assert a cross-repo child
        # (issue #92) was labelled in its OWN repo, not the epic's.
        orepo="\${path#repos/}"; orepo="\${orepo%%/issues/*}"
        added=""; prev=""
        for a in "\$@"; do
          if [ "\$prev" = "-f" ]; then
            case "\$a" in labels\\[\\]=*) lbl="\${a#labels[]=}"; [ -z "\$added" ] && added="\$lbl" || added="\$added,\$lbl";; esac
          fi
          prev="\$a"
        done
        printf '%s:%s\n' "\$n" "\$added" >> "\$REC/labels_add"
        printf '%s#%s:%s\n' "\$orepo" "\$n" "\$added" >> "\$REC/labels_add_repo"
        # Persist into state so a later read reflects the add (idempotency).
        cur=""; [ -f "\$STATE/labels/\$n" ] && cur="\$(cat "\$STATE/labels/\$n")"
        IFS=','; for lbl in \$added; do
          case ",\$cur," in *",\$lbl,"*) : ;; *) [ -z "\$cur" ] && cur="\$lbl" || cur="\$cur,\$lbl";; esac
        done; unset IFS
        printf '%s' "\$cur" > "\$STATE/labels/\$n" ;;
      *"/labels")
        # labels_ensure: -f name=X (repo-level)
        name=""; prev=""
        for a in "\$@"; do
          if [ "\$prev" = "-f" ]; then case "\$a" in name=*) name="\${a#name=}";; esac; fi
          prev="\$a"
        done
        printf '%s\n' "\$name" >> "\$REC/labels_ensure" ;;
      *) : ;;
    esac ;;
esac
exit 0
SH
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"

# shellcheck source=../lib/issue.sh
. "$ISSUE_LIB"
# shellcheck source=../lib/epic.sh
. "$EPIC_LIB"

REPO="$WORK"  # any dir; gh is mocked

added_for() { grep -c "^$1:" "$REC/labels_add"; }              # count add calls for issue
added_has() { grep -q "^$1:.*$2" "$REC/labels_add"; }          # add for issue included label
added_lacks() { ! grep -q "^$1:.*$2" "$REC/labels_add"; }      # no add for issue included label
# add for a child in a SPECIFIC repo included label (issue #92 cross-repo target).
added_repo_has() { grep -q "^$1#$2:.*$3" "$REC/labels_add_repo"; }
comments_for() { grep -c "^$1\$" "$REC/comment_post"; }        # count comments posted to issue

# ===========================================================================
# 1. is_epic contract (the claim-gate's authoritative read)
# ===========================================================================
seed_labels 300 "epic,auto-run"
seed_labels 301 "auto-run,bug"
set +e
o=$(is_epic "$REPO" 300); r=$?; set -e
{ [ "$r" = 0 ] && [ "$o" = 1 ]; } && pass "is_epic: epic-labelled issue → 1" \
  || fail "is_epic: expected 1/rc0 for epic, got [$o]/rc$r"
set +e
o=$(is_epic "$REPO" 301); r=$?; set -e
{ [ "$r" = 0 ] && [ "$o" = 0 ]; } && pass "is_epic: non-epic issue → 0" \
  || fail "is_epic: expected 0/rc0 for non-epic, got [$o]/rc$r"
# Unreadable → fail-closed (rc 2). Point gh at a missing binary path element by
# asking for an issue the mock errors on: simulate by removing the labels file
# and making build_obj fail is hard; instead call with a bogus repo that makes
# `cd` fail is also awkward — use a dedicated unreadable shim.
set +e
o=$(PATH="/nonexistent" is_epic "$REPO" 300 2>/dev/null); r=$?; set -e
{ [ "$r" = 2 ] && [ -z "$o" ]; } && pass "is_epic: unreadable labels → rc 2, empty (fail-closed)" \
  || fail "is_epic: expected rc2/empty when gh absent, got [$o]/rc$r"

# ===========================================================================
# 2. list_epic_children — native canonical + cross-repo INCLUSION (issue #92)
# TSV is now <number>\t<state>\t<labels-csv>\t<owner/repo>\t<title>: a cross-repo
# child is KEPT with its own owner/repo rather than dropped.
# ===========================================================================
seed_subissues 400 '[
  {"number":401,"state":"open","title":"A","labels":[{"name":"auto-run"}],"repository_url":"https://api.github.com/repos/silon-oy/demo"},
  {"number":402,"state":"closed","title":"B","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"},
  {"number":403,"state":"open","title":"X","labels":[],"repository_url":"https://api.github.com/repos/other/repo"}
]'
out=$(list_epic_children "$REPO" 400 "silon-oy/demo")
echo "$out" | grep -q "^401	open	auto-run	silon-oy/demo	A$" || fail "list_epic_children native: missing 401 line (got: $out)"
echo "$out" | grep -q "^402	closed		silon-oy/demo	B$"       || fail "list_epic_children native: missing 402 line"
echo "$out" | grep -q "^403	open		other/repo	X$"           || fail "list_epic_children native: cross-repo 403 missing its own repo"
n=$(printf '%s\n' "$out" | grep -c '^[0-9]')
[ "$n" = 3 ] && pass "list_epic_children native: cross-repo child included with its own repo (issue #92)" \
  || fail "list_epic_children native: expected 3 children (incl cross-repo), got $n"

# Fallback: zero native → parse task-list from the body. State is resolved
# AUTHORITATIVELY against the open-issue set, NEVER the checkbox (issue #91, AC3).
# The checkboxes below are DELIBERATELY WRONG to prove the open set decides:
#   #501 box [x] but IS open  → open     (open set overrides a checked box)
#   #502 box [ ] but NOT open → SKIPPED  (a [ ] mark on a non-open issue is not
#                                         "open" — the old bug this fixes)
#   #503 box [x] and NOT open → closed   (genuinely done; absent from open list)
#   owner/repo#999 box [ ]    → cross-repo, resolved against that repo's open set;
#                               the mock's open set lacks 999 → skipped (not open)
seed_subissues 410 '[]'
seed_body 410 $'- [x] First #501\n- [ ] Second #502\n- [x] Third #503\n- [ ] Cross owner/repo#999\nplain line'
seed_open '[{"number":501}]'   # only 501 is open (all repos in the mock share this)
out=$(list_epic_children "$REPO" 410 "silon-oy/demo")
echo "$out" | grep -q "^501	open		silon-oy/demo	First$"  || fail "list_epic_children fallback: 501 must be open (map wins over [x]) (got: $out)"
echo "$out" | grep -q "^502"                       && fail "list_epic_children fallback: 502 ([ ] + not open) must be skipped, not reported"
echo "$out" | grep -q "^503	closed		silon-oy/demo	Third$" || fail "list_epic_children fallback: 503 ([x] + not open) must be closed"
echo "$out" | grep -q "999"                        && fail "list_epic_children fallback: cross-repo 999 ([ ] + not open) must be skipped"
n=$(printf '%s\n' "$out" | grep -c '^[0-9]')
[ "$n" = 2 ] && pass "list_epic_children fallback: state authoritative, same-repo carries its repo, cross-repo not-open skipped" \
  || fail "list_epic_children fallback: expected 2 children (501 open, 503 closed), got $n"

# Fallback cross-repo INCLUSION: an owner/repo#N that IS open in its repo is kept
# with that repo (issue #92). The mock's shared open set now contains 777, so the
# cross-repo ref resolves to open and is emitted with other/repo.
seed_subissues 411 '[]'
seed_body 411 $'- [ ] Cross open other/repo#777\n- [ ] Local open #501'
seed_open '[{"number":501},{"number":777}]'
out=$(list_epic_children "$REPO" 411 "silon-oy/demo")
echo "$out" | grep -q "^777	open		other/repo	Cross open$" \
  && pass "list_epic_children fallback: cross-repo open child kept with its own repo (issue #92)" \
  || fail "list_epic_children fallback: cross-repo 777 not emitted with other/repo (got: $out)"
seed_open '[{"number":501}]'   # restore the default open set for later sections

# Fail-closed on the run side: an unreadable native graph → rc 2, no fallback,
# no output (AC4). Simulate with gh absent from PATH.
set +e
o=$(PATH="/nonexistent" list_epic_children "$REPO" 400 "silon-oy/demo" 2>/dev/null); r=$?
set -e
{ [ "$r" = 2 ] && [ -z "$o" ]; } && pass "list_epic_children: unreadable native graph → rc 2, empty (fail-closed)" \
  || fail "list_epic_children: expected rc2/empty when gh absent, got [$o]/rc$r"

# ===========================================================================
# 3. epic_list_open — pins the REST query (issue #133)
# ===========================================================================
# The epic list used to be `gh issue list --search "is:open label:epic …"`. A
# `--label`-filtered issue list routes through GitHub's GraphQL search
# connection, which was blocked for 27 hours on 2026-08-28/29 while REST
# answered normally, so the query moved to REST. The terms pinned here are the
# faithful translation: REST ANDs the labels= list exactly like the separate
# label:"x" search terms did (measured: labels=auto-run,epic → 0 while
# labels=auto-run → 5).
epics=$(epic_list_open "$REPO" "auto-run")
printf '%s' "$epics" | grep -q '^100$' || fail "epic_list_open: expected epic 100 in output (got: $epics)"
s=$(tail -n1 "$REC/search")
case "$s" in
  repos/*/issues\?*) : ;;
  *) fail "epic_list_open is not on the REST issues endpoint: $s" ;;
esac
for term in 'labels=epic' 'auto-run' 'state=open'; do
  case "$s" in *"$term"*) : ;; *) fail "epic_list_open query missing '$term': $s" ;; esac
done
case "$s" in *'--search'*|*'is:open'*) fail "epic_list_open drifted back to a search query: $s" ;; esac
[ "$FAIL" = 0 ] && pass "epic_list_open: REST query carries labels=epic,auto-run + state=open" || true

# ===========================================================================
# 4. epic_process_one — propagation + idempotency + escalation
# The epic has no manual-merge, so the merge label (auto-merge, issue #284) rides
# along with auto-run unless the child opts out with manual-merge.
# ===========================================================================
seed_title 100 "Demo epic"
seed_labels 100 "epic,auto-run"
: > "$STATE/comments/100.jsonl"
seed_subissues 100 '[
  {"number":101,"state":"open","title":"needs label","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"},
  {"number":102,"state":"open","title":"already","labels":[{"name":"auto-run"},{"name":"auto-merge"}],"repository_url":"https://api.github.com/repos/silon-oy/demo"},
  {"number":103,"state":"closed","title":"done","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"},
  {"number":104,"state":"open","title":"parked","labels":[{"name":"wip"}],"repository_url":"https://api.github.com/repos/silon-oy/demo"},
  {"number":105,"state":"open","title":"stuck","labels":[{"name":"needs-human"}],"repository_url":"https://api.github.com/repos/silon-oy/demo"},
  {"number":106,"state":"open","title":"cross needs label","labels":[],"repository_url":"https://api.github.com/repos/other/repo"},
  {"number":107,"state":"open","title":"cross stuck","labels":[{"name":"needs-human"}],"repository_url":"https://api.github.com/repos/other/repo"},
  {"number":108,"state":"open","title":"no automerge","labels":[{"name":"manual-merge"}],"repository_url":"https://api.github.com/repos/silon-oy/demo"}
]'

epic_process_one "$REPO" 100 "auto-run" "silon-oy/demo" origin

# 101 (open, no label) → auto-run AND auto-merge added (issue #284)
added_has 101 "auto-run" && pass "propagate: auto-run added to bare open child 101" \
  || fail "propagate: 101 did not receive auto-run"
added_has 101 "auto-merge" && pass "propagate #284: auto-merge added to bare open child 101" \
  || fail "propagate #284: 101 did not receive auto-merge"
# 105 (open, needs-human, no auto-run) → auto-run + auto-merge added too
added_has 105 "auto-run" || fail "propagate: 105 did not receive auto-run"
added_has 105 "auto-merge" || fail "propagate #284: 105 did not receive auto-merge"
# 102 (already auto-run + auto-merge) → NO add
[ "$(added_for 102)" = 0 ] && pass "idempotent: fully-labelled child 102 not re-added" \
  || fail "idempotent: 102 was re-labelled ($(added_for 102) times)"
# 103 (closed) → NO add
[ "$(added_for 103)" = 0 ] && pass "closed child 103 skipped" \
  || fail "closed child 103 was labelled"
# 104 (wip) → NO add
[ "$(added_for 104)" = 0 ] && pass "wip child 104 skipped (opt-out)" \
  || fail "wip child 104 was labelled"
# 108 (manual-merge) → auto-run added, but auto-merge withheld (per-child opt-out, #284)
added_has 108 "auto-run" && pass "propagate #284: manual-merge child 108 still gets auto-run" \
  || fail "propagate #284: 108 did not receive auto-run"
added_lacks 108 "auto-merge" && pass "propagate #284: manual-merge child 108 does NOT get auto-merge" \
  || fail "propagate #284: 108 wrongly received auto-merge"

# Escalation: 105 + 107 have needs-human → two comments on the epic + epic-attention label
[ "$(comments_for 100)" = 2 ] && pass "escalation: stalled children 105 + 107 escalated to epic (2 comments)" \
  || fail "escalation: expected 2 epic comments, got $(comments_for 100)"
grep -q '^epic-attention$' "$REC/labels_ensure" && pass "escalation: epic-attention label ensured" \
  || fail "escalation: epic-attention label not ensured"
# The posted comment must carry the per-child marker.
grep -q 'epic-attention child=105' "$STATE/comments/100.jsonl" \
  && pass "escalation: comment carries per-child marker" \
  || fail "escalation: per-child marker missing from comment"

# --- cross-repo child propagation + escalation (issue #92) ---
# 106 (open, no label, in other/repo) → auto-run added IN other/repo, not the epic's.
added_repo_has "other/repo" 106 "auto-run" \
  && pass "cross-repo: 106 labelled in its OWN repo (other/repo), not the epic's" \
  || fail "cross-repo: 106 not labelled in other/repo (rec: $(cat "$REC/labels_add_repo"))"
# 101 (same-repo) still labelled in the epic's repo.
added_repo_has "silon-oy/demo" 101 "auto-run" \
  && pass "same-repo: 101 labelled in the epic's repo (silon-oy/demo)" \
  || fail "same-repo: 101 not labelled in silon-oy/demo"
# 107 (needs-human, cross-repo) → escalation comment carries a REPO-QUALIFIED marker.
grep -q 'epic-attention child=other/repo#107' "$STATE/comments/100.jsonl" \
  && pass "cross-repo escalation: marker is repo-qualified (child=other/repo#107)" \
  || fail "cross-repo escalation: repo-qualified marker missing"
# and the comment body names the child as owner/repo#N.
grep -q 'other/repo#107' "$STATE/comments/100.jsonl" \
  && pass "cross-repo escalation: comment names child as other/repo#107" \
  || fail "cross-repo escalation: owner/repo#N reference missing from comment"

# Second tick: idempotent — no new escalation comment for 105 or 107.
epic_process_one "$REPO" 100 "auto-run" "silon-oy/demo" origin
[ "$(comments_for 100)" = 2 ] && pass "escalation idempotent: no repeat comment on 2nd tick (105 + 107 = 2)" \
  || fail "escalation idempotent: comment count is $(comments_for 100) (expected 2)"

# ===========================================================================
# 5. epic_process_one — completion announced exactly once
# ===========================================================================
seed_title 200 "Done epic"
seed_labels 200 "epic,auto-run"
: > "$STATE/comments/200.jsonl"
seed_subissues 200 '[
  {"number":201,"state":"closed","title":"one","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"},
  {"number":202,"state":"closed","title":"two","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"}
]'

epic_process_one "$REPO" 200 "auto-run" "" origin
[ "$(comments_for 200)" = 1 ] && pass "completion: summary comment posted once" \
  || fail "completion: expected 1 summary comment, got $(comments_for 200)"
grep -q '^epic-complete$' "$REC/labels_ensure" && pass "completion: epic-complete label ensured" \
  || fail "completion: epic-complete label not ensured"
grep -q "^200:.*epic-complete" "$REC/labels_add" && pass "completion: epic-complete label added to epic" \
  || fail "completion: epic-complete not added to epic 200"
# Summary lists both children.
grep -q '#201' "$STATE/comments/200.jsonl" && grep -q '#202' "$STATE/comments/200.jsonl" \
  && pass "completion: summary lists sub-issues #201 and #202" \
  || fail "completion: summary does not list both children"

# Second tick: epic-complete now on the epic → no repeat.
epic_process_one "$REPO" 200 "auto-run" "" origin
[ "$(comments_for 200)" = 1 ] && pass "completion idempotent: no repeat on 2nd tick" \
  || fail "completion idempotent: comment count rose to $(comments_for 200)"

# ===========================================================================
# 6. epic_process_one — manual-merge on the EPIC opts the whole chain out (#284)
# The merge label reaches NO child; the run labels still propagate normally.
# ===========================================================================
seed_title 250 "Manual-merge epic"
seed_labels 250 "epic,auto-run,manual-merge"
: > "$STATE/comments/250.jsonl"
seed_subissues 250 '[
  {"number":251,"state":"open","title":"bare","labels":[],"repository_url":"https://api.github.com/repos/silon-oy/demo"},
  {"number":252,"state":"open","title":"has run label","labels":[{"name":"auto-run"}],"repository_url":"https://api.github.com/repos/silon-oy/demo"}
]'

epic_process_one "$REPO" 250 "auto-run" "silon-oy/demo" origin

# 251 (bare) → auto-run added, but NO auto-merge (epic opted out).
added_has 251 "auto-run" && pass "epic opt-out #284: bare child 251 still gets auto-run" \
  || fail "epic opt-out #284: 251 did not receive auto-run"
added_lacks 251 "auto-merge" && pass "epic opt-out #284: 251 does NOT get auto-merge (manual-merge on epic)" \
  || fail "epic opt-out #284: 251 wrongly received auto-merge"
# 252 (already auto-run) → NO add: epic opted out, so there is no merge label to add.
[ "$(added_for 252)" = 0 ] && pass "epic opt-out #284: already-labelled child 252 not re-added" \
  || fail "epic opt-out #284: 252 was re-labelled ($(added_for 252) times)"

# ===========================================================================
# 7. Automatic epic review is due (issue #446, opt-in)
# epic_process_one only NAMES a complete, not-yet-reviewed epic in
# EPIC_REVIEW_DUE; the poller starts the review. Defaults change nothing.
# ===========================================================================
seed_done_epic() {  # <n> <labels> — a complete epic with two closed children
  seed_title "$1" "Epic $1"
  seed_labels "$1" "$2"
  : > "$STATE/comments/$1.jsonl"
  seed_subissues "$1" "[
    {\"number\":$(( $1 + 1 )),\"state\":\"closed\",\"title\":\"one\",\"labels\":[],\"repository_url\":\"https://api.github.com/repos/silon-oy/demo\"}
  ]"
}
writes_snapshot() { cat "$REC/labels_add" "$REC/comment_post"; }

# (a) defaults with the automatic close (#546) off: nothing due, and the write
# set is the pre-#446 one (one completion comment + one epic-complete add,
# nothing else). The automatic close itself: tests/test-epic-auto-close.sh.
seed_done_epic 600 "epic,auto-run"
EPIC_REVIEW_DUE=""
before=$(writes_snapshot | wc -l | tr -d ' ')
( unset RUN_ISSUES_EPIC_AUTO_REVIEW RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET; export RUN_ISSUES_EPIC_AUTO_CLOSE=0
  epic_process_one "$REPO" 600 "auto-run" "" origin
  [ -z "$EPIC_REVIEW_DUE" ] && echo empty > "$WORK/due-a" )
[ -f "$WORK/due-a" ] && pass "auto-review #446 (a): defaults name no epic as review due" \
  || fail "auto-review #446 (a): EPIC_REVIEW_DUE set under defaults"
after=$(writes_snapshot | wc -l | tr -d ' ')
{ [ "$((after - before))" = 2 ] && [ "$(comments_for 600)" = 1 ]; } \
  && pass "auto-review #446 (a): defaults keep the write set (1 comment + 1 label add)" \
  || fail "auto-review #446 (a): write count rose by $((after - before))"
grep -qF 'Runner **ei sulje epiciä**' "$STATE/comments/600.jsonl" \
  && pass "auto-review #446 (a): default completion text unchanged" \
  || fail "auto-review #446 (a): default completion text changed"
# A second default tick stays silent too.
EPIC_REVIEW_DUE=""
( unset RUN_ISSUES_EPIC_AUTO_REVIEW; RUN_ISSUES_EPIC_AUTO_CLOSE=0 epic_process_one "$REPO" 600 "auto-run" "" origin
  [ -z "$EPIC_REVIEW_DUE" ] && echo empty > "$WORK/due-a2" )
[ -f "$WORK/due-a2" ] && pass "auto-review #446 (a): announced epic is not due under defaults" \
  || fail "auto-review #446 (a): announced epic due under defaults"

# (b) AUTO_REVIEW=1, epic-complete already on the epic, no marker → due.
seed_done_epic 610 "epic,auto-run,epic-complete"
EPIC_REVIEW_DUE=""
RUN_ISSUES_EPIC_AUTO_REVIEW=1 epic_process_one "$REPO" 610 "auto-run" "" origin
[ "$EPIC_REVIEW_DUE" = "610" ] && pass "auto-review #446 (b): complete unreviewed epic is due" \
  || fail "auto-review #446 (b): EPIC_REVIEW_DUE='$EPIC_REVIEW_DUE'"
[ "$(comments_for 610)" = 0 ] && pass "auto-review #446 (b): naming the epic writes nothing" \
  || fail "auto-review #446 (b): comments on 610: $(comments_for 610)"

# (c) a legacy un-numbered criteria-met marker names no child set, so it does
# not prove the current one (#540): a new round is due, not a permanent stale.
jq -cn '{body:"<!-- run-issues:epic-review -->\n## old review"}' >> "$STATE/comments/610.jsonl"
EPIC_REVIEW_DUE=""
RUN_ISSUES_EPIC_AUTO_REVIEW=1 epic_process_one "$REPO" 610 "auto-run" "" origin
[ "$EPIC_REVIEW_DUE" = "610" ] && pass "auto-review #540 (c): legacy met marker (no set) => re-review due" \
  || fail "auto-review #540 (c): EPIC_REVIEW_DUE='$EPIC_REVIEW_DUE'"
# (c2) a met marker for the current child set → not due (the review happens once).
fp610=$(printf 'silon-oy/demo#611\n' | epic_review_fp_from_refs)
jq -cn --arg b "<!-- run-issues:epic-review round=2 result=criteria_met children=$fp610 -->" '{body:$b}' \
  >> "$STATE/comments/610.jsonl"
EPIC_REVIEW_DUE=""
RUN_ISSUES_EPIC_AUTO_REVIEW=1 epic_process_one "$REPO" 610 "auto-run" "" origin
[ -z "$EPIC_REVIEW_DUE" ] && pass "auto-review #446 (c2): reviewed epic (marker for this set) is not due again" \
  || fail "auto-review #446 (c2): EPIC_REVIEW_DUE='$EPIC_REVIEW_DUE'"

# (d) completion announced in the same call → due at once, and two due epics
# accumulate in order (the poller takes the first).
seed_done_epic 620 "epic,auto-run"
seed_done_epic 630 "epic,auto-run"
EPIC_REVIEW_DUE=""
RUN_ISSUES_EPIC_AUTO_REVIEW=1 RUN_ISSUES_EPIC_AUTO_CLOSE=0 epic_process_one "$REPO" 620 "auto-run" "" origin
RUN_ISSUES_EPIC_AUTO_REVIEW=1 RUN_ISSUES_EPIC_AUTO_CLOSE=0 epic_process_one "$REPO" 630 "auto-run" "" origin
[ "$EPIC_REVIEW_DUE" = "620 630" ] && pass "auto-review #446 (d): epic announced in the same call is due" \
  || fail "auto-review #446 (d): EPIC_REVIEW_DUE='$EPIC_REVIEW_DUE'"
grep -qF 'Runner **ei sulje epiciä**' "$STATE/comments/620.jsonl" \
  && pass "auto-review #446 (d): review without auto-close keeps the 'ei sulje' text" \
  || fail "auto-review #446 (d): completion text changed without auto-close"

# (e) AUTO_CLOSE_ON_MET=1 too → the completion text says the review may close.
seed_done_epic 640 "epic,auto-run"
EPIC_REVIEW_DUE=""
RUN_ISSUES_EPIC_AUTO_REVIEW=1 RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET=1 epic_process_one "$REPO" 640 "auto-run" "" origin
{ grep -qF 'runner sulkee epicin' "$STATE/comments/640.jsonl" \
  && ! grep -qF 'Runner **ei sulje epiciä**' "$STATE/comments/640.jsonl"; } \
  && pass "auto-review #446 (e): auto-close completion text names the conditional close" \
  || fail "auto-review #446 (e): completion text: $(cat "$STATE/comments/640.jsonl")"

# (f) single-rule: the marker literal lives only in lib/epic.sh.
hits=$(grep -rlF 'run-issues:epic-review' "$HERE/../lib" "$HERE/../epic-review.sh" "$HERE/../poller.sh" | sed "s|^$HERE/../||")
[ "$hits" = "lib/epic.sh" ] && pass "auto-review #446 (f): review marker defined once (lib/epic.sh)" \
  || fail "auto-review #446 (f): marker literal in: $hits"

# ===========================================================================
# 8. Review rounds (issue #507): epic_review_round_state is THE decision, read
# from the epic JSON. Pinned directly here; the CLI end-to-end in
# test-epic-review-cli.sh (r).
# ===========================================================================
RS="$WORK/rs.json"
rs_epic() { # <labels-csv> <comment-body>... — write an epic JSON to $RS
  local csv="$1"; shift
  local c='[]' b
  for b in "$@"; do c=$(jq -c --arg b "$b" '. + [{body:$b}]' <<<"$c"); done
  jq -n --arg csv "$csv" --argjson c "$c" \
    '{labels: ($csv | split(",") | map(select(length>0) | {name:.})), comments:$c}' > "$RS"
}
rs() { epic_review_round_state "$RS" "${1:-aaaaaaaaaaaa}"; }
rs_is() { # <label> <expected> [fp]
  local got; got="$(rs "${3:-}")"
  [ "$got" = "$2" ] && pass "rounds #507 $1: '$got'" || fail "rounds #507 $1: got '$got', want '$2'"
}
LEG_FIND=$'<!-- run-issues:epic-review -->\n## /run-issues — Epicin katselmus: löydöksiä'
LEG_MET=$'<!-- run-issues:epic-review -->\n## /run-issues — Epicin katselmus: kriteerit täyttyvät'
m() { echo "<!-- run-issues:epic-review round=$1 result=$2 children=$3 -->"; }

rs_epic "epic" ;                                        rs_is "no marker => none" "none 1"
rs_epic "epic,epic-attention" "$LEG_FIND";              rs_is "(a) legacy findings + label => done" "done 1"
rs_epic "epic" "$LEG_FIND";                             rs_is "(b) legacy findings, label removed => due" "due 2"
rs_epic "epic" "$LEG_MET";                              rs_is "(c) legacy criteria met (no set) => due (#540)" "due 2"
rs_epic "epic,epic-attention" "$LEG_FIND";              rs_is "(a2) legacy: unknown child set never triggers" "done 1" "bbbbbbbbbbbb"
rs_epic "epic,epic-attention" "$(m 1 findings aaaaaaaaaaaa)"; rs_is "(d) changed child set => due" "due 2" "bbbbbbbbbbbb"
rs_epic "epic,epic-attention" "$(m 1 findings aaaaaaaaaaaa)"; rs_is "(e) same set + label => done" "done 1" "aaaaaaaaaaaa"
rs_epic "epic,epic-attention" "$(m 1 findings aaaaaaaaaaaa)"; rs_is "(e2) caller fp unknown => no set trigger" "done 1" ""
rs_epic "epic" "$(m 2 criteria_met aaaaaaaaaaaa)";      rs_is "criteria met never re-reviews" "done 2"
rs_epic "epic" "$(m 1 findings a)" "$(m 2 findings a)" "$(m 3 findings a)"; rs_is "(f) cap reached => cap" "cap 3"
rs_epic "epic" "$(m 3 findings a)" "<!-- run-issues:epic-review-cap round=3 -->"; rs_is "(g) cap noted => cap_noted" "cap_noted 3"
rs_epic "epic" "$(m 3 findings a)" "<!-- run-issues:epic-review-cap round=2 -->"; rs_is "(g2) older cap note does not count" "cap 3"
rs_epic "epic" "$(m 3 findings a)"
got="$(RUN_ISSUES_EPIC_REVIEW_ROUNDS=5 epic_review_round_state "$RS" a)"
[ "$got" = "due 4" ] && pass "rounds #507 (h) ROUNDS=5 => due 4" || fail "rounds #507 (h): '$got'"
got="$(RUN_ISSUES_EPIC_REVIEW_ROUNDS=bogus epic_review_max_rounds) $(RUN_ISSUES_EPIC_REVIEW_ROUNDS=0 epic_review_max_rounds)"
[ "$got" = "3 3" ] && pass "rounds #507: bad/zero cap falls back to 3" || fail "rounds #507: cap fallback '$got'"
rs_epic "epic,epic-attention" "$(m 2 criteria_met a)" "$(m 1 findings a)" "$LEG_FIND"; rs_is "(i) highest round wins" "done 2" "a"
echo 'not json' > "$RS";                                rs_is "unreadable JSON => fail-closed done" "done 0"

# A criteria_met round re-reviews when it does not cover the current child set
# (#540): same covers_set comparison as the close gate.
rs_epic "epic" "$(m 1 criteria_met aaaaaaaaaaaa)";      rs_is "#540 (a) met for set A, now B => due" "due 2" "bbbbbbbbbbbb"
rs_epic "epic" "$(m 1 criteria_met aaaaaaaaaaaa)"
got="$(RUN_ISSUES_EPIC_REVIEW_ROUNDS=1 epic_review_round_state "$RS" bbbbbbbbbbbb)"
[ "$got" = "cap 1" ] && pass "rounds #540 (b) met, set changed, cap full => cap 1" || fail "rounds #540 (b): '$got'"
rs_epic "epic" "$(m 1 criteria_met aaaaaaaaaaaa)" "<!-- run-issues:epic-review-cap round=1 -->"
got="$(RUN_ISSUES_EPIC_REVIEW_ROUNDS=1 epic_review_round_state "$RS" bbbbbbbbbbbb)"
[ "$got" = "cap_noted 1" ] && pass "rounds #540 (b2) cap note present => cap_noted 1" || fail "rounds #540 (b2): '$got'"
rs_epic "epic" "$LEG_MET";                              rs_is "#540 (c) legacy met + set known => due" "due 2" "bbbbbbbbbbbb"
rs_epic "epic" "$(m 1 criteria_met aaaaaaaaaaaa)"
got="$(epic_review_round_state "$RS" "")"
[ "$got" = "done 1" ] && pass "rounds #540 (d) empty caller fp => done (fail-closed)" || fail "rounds #540 (d): '$got'"
rs_epic "epic" "$(m 1 criteria_met aaaaaaaaaaaa)";      rs_is "#540 (e) met for this set => done" "done 1" "aaaaaaaaaaaa"
rs_epic "epic,epic-attention" "$(m 1 criteria_met aaaaaaaaaaaa)"; rs_is "#540 (e2) held met, same set => done" "done 1" "aaaaaaaaaaaa"
# (f) single-rule: the close gate's `stale` <=> the round state re-reviews.
agree=1
for fx in "1|$(m 1 criteria_met aaaaaaaaaaaa)|bbbbbbbbbbbb" "1|$(m 1 criteria_met aaaaaaaaaaaa)|aaaaaaaaaaaa" \
          "1|$LEG_MET|aaaaaaaaaaaa" "3|$(m 3 criteria_met aaaaaaaaaaaa)|bbbbbbbbbbbb" \
          "1|$(m 1 findings aaaaaaaaaaaa)|aaaaaaaaaaaa"; do
  IFS='|' read -r cap body fpx <<<"$fx"
  for lab in "epic" "epic,epic-attention"; do
    rs_epic "$lab" "$body"
    c="$(epic_review_close_ready "$RS" "$fpx")" || true; r="$(RUN_ISSUES_EPIC_REVIEW_ROUNDS=$cap epic_review_round_state "$RS" "$fpx")"
    [ "${c%% *}" = "findings" ] && continue
    s_stale=0; [ "${c%% *}" = "stale" ] && s_stale=1
    s_rr=0; case "${r%% *}" in due|cap|cap_noted) s_rr=1 ;; esac
    [ "$s_stale" = "$s_rr" ] || { agree=0; echo "  disagree: $lab '$body' fp=$fpx gate='$c' round='$r'"; }
  done
done
[ "$agree" = 1 ] && pass "rounds #540 (f) close gate stale <=> round state re-reviews (single-rule)" \
  || fail "rounds #540 (f) close gate and round state disagree"

# children fingerprint: the SET only — order and state do not move it.
fp1=$(epic_review_children_fp $'1\tclosed\t\tSilon-Oy/demo\tA\n2\tclosed\t\tsilon-oy/demo\tB')
fp2=$(epic_review_children_fp $'2\topen\tx\tsilon-oy/demo\tB2\n1\tclosed\t\tsilon-oy/demo\tA')
fp3=$(epic_review_children_fp $'1\tclosed\t\tsilon-oy/demo\tA\n2\tclosed\t\tsilon-oy/demo\tB\n3\tclosed\t\tsilon-oy/demo\tC')
{ [ "${#fp1}" = 12 ] && [ "$fp1" = "$fp2" ] && [ "$fp1" != "$fp3" ]; } \
  && pass "rounds #507: child-set fingerprint tracks the set only" || fail "rounds #507: fp '$fp1' '$fp2' '$fp3'"

# The fingerprint core (#527): the supervision hashes the log's child refs with
# epic_review_fp_from_refs; it must equal the TSV path for the same set, and the
# value must not move from what the markers already written carry.
fpr=$(printf '%s\n' 'silon-oy/demo#2' 'Silon-Oy/demo#1' 'silon-oy/demo#2' | epic_review_fp_from_refs)
fpold=$(printf 'silon-oy/demo#1\nsilon-oy/demo#2\n' | sha256_hex | cut -c1-12)
{ [ "$fpr" = "$fp1" ] && [ "$fp1" = "$fpold" ]; } \
  && pass "close gate #527: refs and TSV paths give the same, unchanged fingerprint" \
  || fail "close gate #527: fp refs='$fpr' tsv='$fp1' old='$fpold'"
[ -z "$(printf '' | epic_review_fp_from_refs)" ] \
  && pass "close gate #527: empty ref set => empty fingerprint" || fail "close gate #527: empty set hashed"

# epic_review_close_ready (#527): THE close gate. rc 0 only for `ready`.
cr_is() { # <label> <expected> [fp]
  local got rc=0; got="$(epic_review_close_ready "$RS" "${3-aaaaaaaaaaaa}")" || rc=$?
  local want_rc=1; [ "${2%% *}" = "ready" ] && want_rc=0
  { [ "$got" = "$2" ] && [ "$rc" = "$want_rc" ]; } && pass "close gate #527 $1: '$got'" \
    || fail "close gate #527 $1: got '$got' rc=$rc, want '$2' rc=$want_rc"
}
rs_epic "epic";                                             cr_is "no marker => missing" "missing 0"
rs_epic "epic" "$(m 1 criteria_met aaaaaaaaaaaa)";          cr_is "met, same set, no label => ready" "ready 1"
rs_epic "epic,epic-attention" "$(m 1 findings aaaaaaaaaaaa)"; cr_is "findings => findings" "findings 1"
rs_epic "epic" "$(m 1 findings aaaaaaaaaaaa)";              cr_is "findings, label removed => still findings" "findings 1"
rs_epic "epic" "$(m 1 criteria_met aaaaaaaaaaaa)";          cr_is "met for another set => stale" "stale 1" "bbbbbbbbbbbb"
rs_epic "epic" "$LEG_MET";                                  cr_is "legacy met (no set) => stale" "stale 1"
rs_epic "epic,epic-attention" "$(m 2 criteria_met aaaaaaaaaaaa)"; cr_is "met + epic-attention => held" "held 2"
rs_epic "epic" "$(m 1 findings aaaaaaaaaaaa)" "$(m 2 criteria_met aaaaaaaaaaaa)"; cr_is "highest round wins" "ready 2"
rs_epic "epic" "$(m 2 criteria_met aaaaaaaaaaaa)" "$(m 3 findings aaaaaaaaaaaa)"; cr_is "later findings beats earlier met" "findings 3"
rs_epic "epic" "$(m 1 criteria_met aaaaaaaaaaaa)";          cr_is "empty caller fp => unreadable" "unreadable 0" ""
echo 'not json' > "$RS";                                    cr_is "unreadable JSON => unreadable" "unreadable 0"

# _epic_review_due follows the round state (the poller's predicate).
rs_epic "epic,epic-complete" "$(m 1 findings "$fp1")"
RUN_ISSUES_EPIC_AUTO_REVIEW=1 _epic_review_due "$RS" 0 "$fp3" \
  && pass "rounds #507: _epic_review_due names a re-review after a child-set change" || fail "rounds #507: re-review not due"
rs_epic "epic,epic-complete,epic-attention" "$(m 1 findings "$fp1")"
RUN_ISSUES_EPIC_AUTO_REVIEW=1 _epic_review_due "$RS" 0 "$fp1" \
  && fail "rounds #507: _epic_review_due named an untriggered epic" || pass "rounds #507: untriggered findings round is not due"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "epic: all passed" || echo "epic: FAILURES"
[ "$FAIL" -eq 0 ]
