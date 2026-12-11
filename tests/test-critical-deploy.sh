#!/usr/bin/env bash
# test-critical-deploy.sh — immediate production deploy of a critical fix
# (issue #506, lib/critical-deploy.sh) and its two pr-watch.sh triggers.
#
# Every condition is covered on its own, each with a gh shim served from a
# fixture directory, stub operator commands and a curl shim — no network:
#   i    no configuration           -> zero gh calls, nothing on disk
#   ii   partial configuration      -> one huomio (asetukset), no deploy
#   iii  label missing              -> huomio ehto=label
#   iv   label added by Bot / [bot] / a read-only human / an unreadable
#        permission / the App's slug / the runner's own login
#                                   -> huomio ehto=lisaaja (one case each;
#        the trust rule is lib/epic-supervise.sh's, the own-login rule the deploy's)
#   v-vii window: unlabelled sibling PR, commit without a PR, diverged,
#        over the commit cap        -> huomio ehto=ikkuna
#   viii production commit command fails / times out / prints garbage
#                                   -> huomio ehto=tuotannon_commit
#   ix   all conditions hold        -> vienti_onnistui + PR comment
#   x    deploy fails / times out   -> vienti_epaonnistui huomio, no retry
#   xi   health never answers       -> vienti_epaonnistui
#   xiv  production after the deploy is not the judged head, or unreadable
#                                   -> vienti_epaonnistui ehto=tuotannon_commit
#   xii  the same merge twice       -> one deploy command run
#   xiii epic child                 -> the event also reaches the epic log; a
#        done / failed deploy carries the action table's class and the epic
#        report counts it (#530), a skipped one carries none; a failed deploy
#        is a huomio: notified (#509), no runner anomaly (#510)
#   xv   merge commit unreadable / marker not creatable
#                                   -> huomio ehto=mergen_commit / merkki
# plus the pr-watch triggers: a PR found MERGED (SKIP_CLOSED) and the watcher's
# own merge each call the deploy once, and a repeat tick does not.
#
# Run: bash tests/test-critical-deploy.sh   (exit 0 = all pass)

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
export PR_WATCH_TICK_LOG=/dev/null

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq missing"; exit 0; }
# shellcheck source=../lib/preflight.sh
. "$ROOT/lib/preflight.sh"
set +e
if [ -z "$(preflight_timeout_bin)" ]; then echo "SKIP: no timeout binary"; exit 0; fi
# shellcheck source=../lib/critical-deploy.sh
. "$ROOT/lib/critical-deploy.sh"
# shellcheck source=../lib/epic-report.sh
. "$ROOT/lib/epic-report.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; }

TOP=$(mktemp -d -t critical-deploy.XXXXXX)
trap 'rm -rf "$TOP"' EXIT

M1=aaaaaaaaaaaa1111
C2=cccccccccccc3333
PROD=bbbbbbbbbbbb2222

# The gh shim: every call is logged; `gh api <path>` is served from $FIX by the
# path's shape, a missing fixture is a failed call. --jq runs through real jq.
BIN="$TOP/bin"; mkdir -p "$BIN"
cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
echo "gh $*" >> "$FIX/gh-calls.log"
jqx="" path="" body="" num="" prev=""
for a in "$@"; do
  case "$prev" in
    --jq) jqx="$a" ;;
    -f) case "$a" in body=*) body="${a#body=}" ;; esac ;;
    -F) case "$a" in number=*) num="${a#number=}" ;; esac ;;
  esac
  prev="$a"
done
serve() { [ -f "$1" ] || exit 1; if [ -n "$jqx" ]; then jq -r "$jqx" "$1"; else cat "$1"; fi; exit 0; }
if [ "$1" = pr ] && [ "$2" = view ]; then serve "$FIX/pr-view.json"; fi
if [ "$1" = pr ] && [ "$2" = merge ]; then echo merged; exit 0; fi
[ "$1" = api ] || exit 0
for a in "${@:2}"; do case "$a" in repos/*|user|graphql) [ -z "$path" ] && path="$a" ;; esac; done
path="${path%%\?*}"
case "$path" in
  user) serve "$FIX/user.json" ;;
  repos/o/r/collaborators/*/permission) l="${path#repos/o/r/collaborators/}"; serve "$FIX/perm-${l%/permission}.json" ;;
  graphql) serve "$FIX/graphql-$num.json" ;;
  repos/o/r) serve "$FIX/repo.json" ;;
  # The watcher's pre-merge base check (#560) compares against the PR's base.
  repos/o/r/compare/main...*) echo '{"behind_by":0}'; exit 0 ;;
  repos/o/r/compare/*) serve "$FIX/compare.json" ;;
  repos/o/r/commits/*/pulls) s="${path#repos/o/r/commits/}"; serve "$FIX/pulls-${s%/pulls}.json" ;;
  repos/o/r/pulls/*) serve "$FIX/pull-${path##*/}.json" ;;
  repos/o/r/issues/*/events) n="${path#repos/o/r/issues/}"; serve "$FIX/events-${n%/events}.json" ;;
  # No parent fixture = no parent: GitHub answers 404, which the epic lookup
  # (issue_parent_epic) reads as "not an epic child", not as a failed read.
  repos/o/r/issues/*/parent) n="${path#repos/o/r/issues/}"; n="${n%/parent}"
    [ -f "$FIX/parent-$n.json" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    serve "$FIX/parent-$n.json" ;;
  repos/o/r/issues) echo '[]'; exit 0 ;;  # the open supervised epics (issue_epic_of)
  repos/o/r/issues/*/comments) printf '%s\n--END--\n' "$body" >> "$FIX/comments.log"; echo '{}'; exit 0 ;;
  repos/o/r/issues/*) serve "$FIX/issue-${path##*/}.json" ;;
esac
exit 1
SH
cat > "$BIN/curl" <<'SH'
#!/usr/bin/env bash
echo "curl $*" >> "$FIX/curl-calls.log"
exit "$(cat "$FIX/curl-rc" 2>/dev/null || echo 0)"
SH
chmod +x "$BIN/gh" "$BIN/curl"
export PATH="$BIN:$PATH"

# setup — a fresh fixture world in which every condition holds: issue 5 (PR 10,
# merge commit M1) carries `critical`, added by the human alice; production is
# PROD; the window PROD...main holds only M1.
setup() {
  FIX=$(mktemp -d "$TOP/case.XXXXXX"); export FIX
  REPO="$FIX/repo"; mkdir -p "$REPO"
  export RUN_ISSUES_LOG_DIR="$FIX/logs"
  : > "$FIX/gh-calls.log"
  echo "$PROD" > "$FIX/prod-sha"
  echo 0 > "$FIX/curl-rc"
  echo '{"login":"machine-user"}' > "$FIX/user.json"
  echo '{"default_branch":"main"}' > "$FIX/repo.json"
  echo "{\"merge_commit_sha\":\"$M1\"}" > "$FIX/pull-10.json"
  issue_fixture 5 critical alice User
  perm alice write; perm bob write; perm machine-user admin; perm my-app write
  echo "{\"status\":\"ahead\",\"total_commits\":1,\"commits\":[{\"sha\":\"$M1\"}]}" > "$FIX/compare.json"
  echo '[{"number":10,"merged_at":"2026-12-01T00:00:00Z"}]' > "$FIX/pulls-$M1.json"
  watchlist full
  unset RUN_ISSUES_DEPLOY_TIMEOUT RUN_ISSUES_DEPLOY_COMMIT_TIMEOUT RUN_ISSUES_DEPLOY_MAX_COMMITS
  export RUN_ISSUES_DEPLOY_HEALTH_TIMEOUT=3 RUN_ISSUES_DEPLOY_HEALTH_INTERVAL=1
}

# issue_fixture <n> <label|-> <actor-login> <actor-type> [via-app]
issue_fixture() {
  local n="$1" label="$2" login="$3" type="$4" via="${5:-null}"
  if [ "$label" = "-" ]; then
    echo '{"labels":[{"name":"bug"}]}' > "$FIX/issue-$n.json"
  else
    echo "{\"labels\":[{\"name\":\"bug\"},{\"name\":\"$label\"}]}" > "$FIX/issue-$n.json"
  fi
  # An old bot add, another label, then the latest add by the actor under test.
  cat > "$FIX/events-$n.json" <<JSON
[{"id":1,"event":"labeled","label":{"name":"critical"},"actor":{"login":"old[bot]","type":"Bot"},"performed_via_github_app":null},
 {"id":2,"event":"labeled","label":{"name":"other"},"actor":{"login":"x","type":"User"},"performed_via_github_app":null},
 {"id":3,"event":"labeled","label":{"name":"critical"},"actor":{"login":"$login","type":"$type"},"performed_via_github_app":$via}]
JSON
}

# perm <login> <permission> — the collaborator permission the trust rule reads.
perm() { echo "{\"permission\":\"$2\"}" > "$FIX/perm-$1.json"; }

# watchlist <full|partial|none>
watchlist() {
  export RUN_ISSUES_WATCHLIST="$FIX/watchlist.json"
  case "$1" in
    full) jq -n --arg p "$REPO" --arg f "$FIX" '{repos: [{path: $p, labels: ["auto-run"],
        deploy_command: "echo SECRET-DEPLOY-OUTPUT; echo run >> \($f)/deploy-count; [ -f \($f)/deploy-sleep ] && sleep 5; [ -f \($f)/deploy-ships ] && cat \($f)/deploy-ships > \($f)/prod-sha || echo \"$RUN_ISSUES_DEPLOY_SHA\" > \($f)/prod-sha; exit $(cat \($f)/deploy-rc 2>/dev/null || echo 0)",
        deploy_health_url: "https://example.invalid/health",
        deploy_production_commit_command: "cat \($f)/prod-sha",
        deploy_immediate_label: "critical"}]}' > "$RUN_ISSUES_WATCHLIST" ;;
    partial) jq -n --arg p "$REPO" '{repos: [{path: $p, deploy_command: "true", deploy_immediate_label: "critical"}]}' > "$RUN_ISSUES_WATCHLIST" ;;
    none) jq -n --arg p "$REPO" '{repos: [{path: $p, labels: ["auto-run"]}]}' > "$RUN_ISSUES_WATCHLIST" ;;
  esac
}

run_deploy() { critical_deploy_maybe "$REPO" o/r 10 5 "${1-}" 2>>"$FIX/stderr.log"; }
deploys() { [ -f "$FIX/deploy-count" ] && grep -c . "$FIX/deploy-count" || echo 0; }
last_field() { tail -n 1 "$FIX/logs/deploy/o__r.jsonl" 2>/dev/null | jq -r ".$1 // empty" 2>/dev/null; }

# expect <name> <laji> <luokka> <ehto> <deploys>
expect() {
  local name="$1" laji="$2" luokka="$3" ehto="$4" want_deploys="$5" got
  got="$(last_field laji)/$(last_field luokka)/$(last_field ehto)/$(deploys)"
  if [ "$got" = "$laji/$luokka/$ehto/$want_deploys" ]; then
    ok "$name"
  else
    bad "$name -> $got (want $laji/$luokka/$ehto/$want_deploys)"
    sed 's/^/    /' "$FIX/stderr.log" 2>/dev/null | tail -n 5
  fi
}

# --- i: no configuration ----------------------------------------------------
setup; watchlist none; run_deploy
if [ ! -s "$FIX/gh-calls.log" ] && [ ! -e "$FIX/logs" ] && [ "$(deploys)" = 0 ]; then
  ok "i    unconfigured repo: zero gh calls, nothing on disk"
else bad "i    unconfigured repo touched gh or disk"; fi
setup; export RUN_ISSUES_WATCHLIST="$FIX/missing.json"; run_deploy
if [ ! -s "$FIX/gh-calls.log" ] && [ ! -e "$FIX/logs" ]; then ok "i    no watchlist: no-op"; else bad "i    no watchlist: not a no-op"; fi

# --- ii: partial configuration ----------------------------------------------
setup; watchlist partial; run_deploy
expect "ii   partial configuration -> huomio" vienti_ohitettu huomio asetukset 0
if last_field syy | grep -q 'deploy_health_url deploy_production_commit_command'; then
  ok "ii   names the missing keys"; else bad "ii   missing keys not named: $(last_field syy)"; fi

# --- iii: label missing -----------------------------------------------------
setup; issue_fixture 5 - alice User; run_deploy
expect "iii  label missing" vienti_ohitettu huomio label 0
setup; rm "$FIX/issue-5.json"; run_deploy
expect "iii  issue unreadable -> fail-closed" vienti_ohitettu huomio label 0

# --- iv: who added the label ------------------------------------------------
setup; issue_fixture 5 critical someone Bot; run_deploy
expect "iv   added by actor.type Bot" vienti_ohitettu huomio lisaaja 0
setup; issue_fixture 5 critical "helper[bot]" User; run_deploy
expect "iv   added by a [bot] login" vienti_ohitettu huomio lisaaja 0
setup; issue_fixture 5 critical mallory User; perm mallory read; run_deploy
expect "iv   added by a read-only human" vienti_ohitettu huomio lisaaja 0
setup; issue_fixture 5 critical carol User; run_deploy
expect "iv   adder's permission unreadable -> fail-closed" vienti_ohitettu huomio lisaaja 0
setup; issue_fixture 5 critical my-app User
_issue_app_login() { printf 'my-app'; }
run_deploy
unset -f _issue_app_login
expect "iv   added by the App's slug" vienti_ohitettu huomio lisaaja 0
setup; issue_fixture 5 critical machine-user User; run_deploy
expect "iv   added by the runner's own login" vienti_ohitettu huomio lisaaja 0
setup; rm "$FIX/events-5.json"; run_deploy
expect "iv   events unreadable -> fail-closed" vienti_ohitettu huomio lisaaja 0
setup; issue_fixture 5 critical alice User; rm "$FIX/user.json"; run_deploy
expect "iv   own login unreadable -> fail-closed" vienti_ohitettu huomio lisaaja 0

# --- v-vii: the window ------------------------------------------------------
window2() {
  echo "{\"status\":\"ahead\",\"total_commits\":2,\"commits\":[{\"sha\":\"$C2\"},{\"sha\":\"$M1\"}]}" > "$FIX/compare.json"
  echo '[{"number":11,"merged_at":"2026-11-30T00:00:00Z"}]' > "$FIX/pulls-$C2.json"
  echo '{"data":{"repository":{"pullRequest":{"headRefName":"feature/x","closingIssuesReferences":{"nodes":[{"number":6}]}}}}}' > "$FIX/graphql-11.json"
}
setup; window2; issue_fixture 6 - bob User; run_deploy
expect "v    sibling PR's issue lacks the label" vienti_ohitettu huomio ikkuna 0
setup; window2; issue_fixture 6 critical machine-user User; run_deploy
expect "v    sibling label added by the runner" vienti_ohitettu huomio ikkuna 0
setup; window2; echo '[]' > "$FIX/pulls-$C2.json"; run_deploy
expect "vi   commit without a PR" vienti_ohitettu huomio ikkuna 0
setup; window2; echo '{"data":{"repository":{"pullRequest":{"headRefName":"feature/x","closingIssuesReferences":{"nodes":[]}}}}}' > "$FIX/graphql-11.json"; run_deploy
expect "vi   PR without an issue" vienti_ohitettu huomio ikkuna 0
setup; echo "{\"status\":\"diverged\",\"total_commits\":1,\"commits\":[{\"sha\":\"$M1\"}]}" > "$FIX/compare.json"; run_deploy
expect "vii  diverged" vienti_ohitettu huomio ikkuna 0
setup; window2; issue_fixture 6 critical bob User; export RUN_ISSUES_DEPLOY_MAX_COMMITS=1; run_deploy
expect "vii  over the commit cap" vienti_ohitettu huomio ikkuna 0
setup; echo '{"status":"identical","total_commits":0,"commits":[]}' > "$FIX/compare.json"; run_deploy
expect "vii  already in production" vienti_ohitettu huomio ikkuna 0

# A sibling found through the runner branch name (no closing reference).
setup; window2; issue_fixture 6 critical bob User
echo '{"data":{"repository":{"pullRequest":{"headRefName":"auto-run/o-r-issue-6-fix","closingIssuesReferences":{"nodes":[]}}}}}' > "$FIX/graphql-11.json"
run_deploy
expect "v    labelled sibling via runner branch -> deployed" vienti_onnistui eteneminen "" 1

# --- viii: production commit -----------------------------------------------
setup; echo 'exit 3' > "$FIX/prod-sha"
jq --arg f "$FIX" '.repos[0].deploy_production_commit_command = "exit 3"' "$RUN_ISSUES_WATCHLIST" > "$FIX/w" && mv "$FIX/w" "$RUN_ISSUES_WATCHLIST"
run_deploy
expect "viii prod commit command fails" vienti_ohitettu huomio tuotannon_commit 0
setup; jq '.repos[0].deploy_production_commit_command = "sleep 5"' "$RUN_ISSUES_WATCHLIST" > "$FIX/w" && mv "$FIX/w" "$RUN_ISSUES_WATCHLIST"
export RUN_ISSUES_DEPLOY_COMMIT_TIMEOUT=1; run_deploy; unset RUN_ISSUES_DEPLOY_COMMIT_TIMEOUT
expect "viii prod commit command times out" vienti_ohitettu huomio tuotannon_commit 0
setup; echo "not a sha" > "$FIX/prod-sha"; run_deploy
expect "viii prod commit command prints garbage" vienti_ohitettu huomio tuotannon_commit 0

# --- ix: success ------------------------------------------------------------
setup; run_deploy
expect "ix   all conditions hold -> deployed" vienti_onnistui eteneminen "" 1
if [ "$(last_field head_sha)/$(last_field prod_sha)" = "$M1/$PROD" ]; then ok "ix   log carries the shas"; else bad "ix   shas: $(last_field head_sha)/$(last_field prod_sha)"; fi
if grep -q 'vietiin tuotantoon' "$FIX/comments.log" 2>/dev/null; then ok "ix   PR commented"; else bad "ix   no PR comment"; fi
if ! grep -q SECRET-DEPLOY-OUTPUT "$FIX/comments.log" "$FIX/logs/deploy/o__r.jsonl" 2>/dev/null; then
  ok "ix   deploy output stays out of the comment and the log (allowlist)"
else bad "ix   deploy output leaked into the comment or the log"; fi
if grep -q 'max-time' "$FIX/curl-calls.log"; then ok "ix   health check bounded by --max-time"; else bad "ix   curl without --max-time"; fi
# The merge sha is read from the PR when the caller does not know it.
if grep -q 'repos/o/r/pulls/10' "$FIX/gh-calls.log"; then ok "ix   merge commit read from the PR"; else bad "ix   merge commit not read"; fi

# --- x: deploy fails / times out -------------------------------------------
setup; echo 2 > "$FIX/deploy-rc"; run_deploy
expect "x    deploy command fails" vienti_epaonnistui huomio vienti 1
run_deploy
expect "x    failed deploy is not retried" vienti_epaonnistui huomio vienti 1
if [ "$(grep -c -- '--END--' "$FIX/comments.log")" = 1 ] && grep -q 'ei yritetä uudelleen' "$FIX/comments.log"; then
  ok "x    one failure comment, hands over to a human"; else bad "x    failure comment count/wording"; fi
setup; touch "$FIX/deploy-sleep"; export RUN_ISSUES_DEPLOY_TIMEOUT=1; run_deploy; unset RUN_ISSUES_DEPLOY_TIMEOUT
expect "x    deploy command times out" vienti_epaonnistui huomio vienti 1

# --- xi: health -------------------------------------------------------------
setup; echo 7 > "$FIX/curl-rc"; export RUN_ISSUES_DEPLOY_HEALTH_TIMEOUT=2; run_deploy
expect "xi   health never answers" vienti_epaonnistui huomio terveys 1

# --- xiv: production read back after the deploy ------------------------------
# The default branch moved between the judgement and the deploy: the command
# shipped a newer, unjudged tip.
setup; echo "$C2" > "$FIX/deploy-ships"; run_deploy
expect "xiv  production holds an unjudged commit after the deploy" vienti_epaonnistui huomio tuotannon_commit 1
if grep -q 'Kriittisen korjauksen vienti tuotantoon epäonnistui' "$FIX/comments.log" 2>/dev/null; then
  ok "xiv  PR commented as a failure"; else bad "xiv  no failure comment"; fi
setup; echo "not a sha" > "$FIX/deploy-ships"; run_deploy
expect "xiv  production unreadable after the deploy -> failure" vienti_epaonnistui huomio tuotannon_commit 1
setup; echo "${M1:0:8}" > "$FIX/deploy-ships"; run_deploy
expect "xiv  short form of the judged head -> deployed" vienti_onnistui eteneminen "" 1

# --- xii: idempotence -------------------------------------------------------
setup; run_deploy; run_deploy "$M1"
if [ "$(deploys)" = 1 ] && [ "$(grep -c . "$FIX/logs/deploy/o__r.jsonl")" = 1 ]; then
  ok "xii  same merge twice -> one deploy, one record"; else bad "xii  deploys=$(deploys)"; fi

# --- xv: no merge commit / no marker -----------------------------------------
# Both triggers fire once per merge, so a skip that is only logged would never
# be seen: each is recorded as a huomio and a PR comment.
setup; rm "$FIX/pull-10.json"; run_deploy
expect "xv   merge commit unreadable -> huomio" vienti_ohitettu huomio mergen_commit 0
setup; mkdir -p "$FIX/logs/deploy"; : > "$FIX/logs/deploy/o__r"; run_deploy
expect "xv   marker cannot be created -> huomio" vienti_ohitettu huomio merkki 0
if [ -s "$FIX/comments.log" ]; then ok "xv   marker failure reaches the PR"; else bad "xv   no PR comment on marker failure"; fi

# --- xiii: epic child -------------------------------------------------------
setup
echo '{"number":99,"repository_url":"https://api.github.com/repos/o/r","labels":[{"name":"epic"}]}' > "$FIX/parent-5.json"
run_deploy
ef="$FIX/logs/epic-events/o__r__99.jsonl"
if [ -f "$ef" ] && [ "$(tail -n 1 "$ef" | jq -r '"\(.laji)/\(.lapsi)/\(.luokka)"')" = "vienti_onnistui/5/eteneminen" ]; then
  ok "xiii epic child -> event in the epic log"; else bad "xiii epic log: $(cat "$ef" 2>/dev/null)"; fi
# #530: a done deploy is a supervision action of the table's class, and the
# epic report counts it among the irreversible actions.
cls_want="$(epic_supervise_action_class vie_tuotantoon)"
if [ -n "$cls_want" ] && [ "$(tail -n 1 "$ef" | jq -r '"\(.tiedot.toimi)/\(.tiedot.peruttavuus)"')" = "vie_tuotantoon/$cls_want" ]; then
  ok "xiii done deploy carries the table's class ($cls_want)"; else bad "xiii class missing: $(tail -n 1 "$ef" 2>/dev/null)"; fi
m="$(epic_report_metrics "$ef" 2026-12-02T00:00:00Z)"
if [ "$(jq -r '.actions.peruuttamaton // 0' <<<"$m")" = 1 ] && [ "$(jq -c '.failed' <<<"$m")" = '{}' ]; then
  ok "xiii report counts the epic child's deploy as irreversible"; else bad "xiii report metrics: $m"; fi
# A failed deploy of an epic child is the target repo's fault: a huomio that the
# epic notifier (#509) announces, never a runnerin_poikkeama the epic report
# (#510) would file as a runner-anomaly issue in the runner's own repo (#529).
setup
echo '{"number":99,"repository_url":"https://api.github.com/repos/o/r","labels":[{"name":"epic"}]}' > "$FIX/parent-5.json"
mkdir -p "$FIX/home"
sent="$FIX/notify-sent.jsonl"
cat > "$FIX/notify.sh" <<SH
#!/usr/bin/env bash
cat >> "$sent"
SH
chmod +x "$FIX/notify.sh"
(
  set +e
  export HOME="$FIX/home"
  . "$ROOT/lib/epic-notify.sh"
  RUN_ISSUES_EPIC_NOTIFY_CMD="$FIX/notify.sh"; export RUN_ISSUES_EPIC_NOTIFY_CMD
  epic_notify_tick >/dev/null 2>&1   # baseline: events after this are new
) </dev/null || true
sleep 1
echo 2 > "$FIX/deploy-rc"; run_deploy
ef="$FIX/logs/epic-events/o__r__99.jsonl"
if [ -f "$ef" ] && [ "$(tail -n 1 "$ef" | jq -r '"\(.laji)/\(.lapsi)/\(.luokka)"')" = "vienti_epaonnistui/5/huomio" ]; then
  ok "xiii failed deploy of an epic child -> huomio in the epic log"; else bad "xiii epic log: $(cat "$ef" 2>/dev/null)"; fi
(
  set +e
  export HOME="$FIX/home"
  . "$ROOT/lib/epic-notify.sh"
  RUN_ISSUES_EPIC_NOTIFY_CMD="$FIX/notify.sh"; export RUN_ISSUES_EPIC_NOTIFY_CMD
  epic_notify_tick >/dev/null 2>&1
) </dev/null || true
if [ "$( [ -f "$sent" ] && jq -sr '[.[] | select(.tyyppi == "huomio" and .tapahtuma.laji == "vienti_epaonnistui")] | length' "$sent")" = 1 ]; then
  ok "xiii failed deploy -> one epic notification"; else bad "xiii notifications: $(cat "$sent" 2>/dev/null)"; fi
anomalies=$( set +e; export HOME="$FIX/home"; . "$ROOT/lib/epic-report.sh"
  epic_report_metrics "$ef" "2099-01-01T00:00:00Z" | jq -r '.anomalies | length' ) || true
if [ "$anomalies" = 0 ]; then
  ok "xiii failed deploy -> no runner anomaly in the epic report"; else bad "xiii epic report anomalies: $anomalies"; fi
setup
echo '{"number":99,"repository_url":"https://api.github.com/repos/o/r","labels":[{"name":"epic"}]}' > "$FIX/parent-5.json"
echo 2 > "$FIX/deploy-rc"; run_deploy
ef="$FIX/logs/epic-events/o__r__99.jsonl"
m="$(epic_report_metrics "$ef" 2026-12-02T00:00:00Z)"
if [ "$(tail -n 1 "$ef" | jq -r '"\(.laji)/\(.tiedot.peruttavuus)"')" = "vienti_epaonnistui/peruuttamaton" ] \
   && [ "$(jq -r '.failed.peruuttamaton // 0' <<<"$m")" = 1 ] && [ "$(jq -r '.actions.peruuttamaton' <<<"$m")" = 0 ]; then
  ok "xiii failed deploy counts apart as a failed irreversible action"; else bad "xiii failed deploy: $(tail -n 1 "$ef") / $m"; fi
setup
echo '{"number":99,"repository_url":"https://api.github.com/repos/o/r","labels":[{"name":"epic"}]}' > "$FIX/parent-5.json"
issue_fixture 5 - alice User; run_deploy
ef="$FIX/logs/epic-events/o__r__99.jsonl"
if [ "$(tail -n 1 "$ef" | jq -r '"\(.laji)/\(.tiedot | has("peruttavuus"))/\(.tiedot | has("toimi"))"')" = "vienti_ohitettu/false/false" ]; then
  ok "xiii skipped deploy is no action: no class"; else bad "xiii skipped deploy: $(tail -n 1 "$ef" 2>/dev/null)"; fi
setup
echo '{"number":98,"repository_url":"https://api.github.com/repos/o/r","labels":[{"name":"bug"}]}' > "$FIX/parent-5.json"
run_deploy
if [ ! -e "$FIX/logs/epic-events" ] && [ "$(last_field laji)" = vienti_onnistui ]; then
  ok "xiii non-epic parent -> repo log only"; else bad "xiii non-epic parent wrote an epic log"; fi

# --- pr-watch triggers ------------------------------------------------------
# pr_watch_case <name> <pr-state> <expected-deploys-after-two-ticks>
#   [<final-status> <blocked-reason> <extra-label>] — default: completed, no label
pr_watch_case() {
  local name="$1" state="$2" want="$3" fin="${4:-completed}" why="${5:-}" extra="${6:-}" rid rd lbl
  lbl='{"name":"auto-merge"}'
  [ -n "$extra" ] && lbl="$lbl,{\"name\":\"$extra\"}"
  setup
  git -C "$REPO" init -q
  cat > "$FIX/pr-view.json" <<JSON
{"state":"$state","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN",
 "labels":[$lbl],"statusCheckRollup":[],"headRefName":"feature/x",
 "headRefOid":"$M1","baseRefName":"main","files":[]}
JSON
  rid="20261201-0000-issue-5"; rd="$REPO/.claude/run-issues/$rid"
  ( . "$ROOT/lib/state.sh"
    state_init "$rd" "$rid" "$REPO" 5
    state_set "$rd" pr_url "https://github.com/o/r/pull/10"
    state_set "$rd" owner_repo "o/r"
    if [ -n "$why" ]; then state_finalize "$rd" "$fin" "$why"; else state_finalize "$rd" "$fin"; fi ) >/dev/null 2>&1
  for _ in 1 2; do
    ( export RUN_ISSUES_LOCK_ROOT="$FIX/locks"
      "$ROOT/pr-watch.sh" "$REPO" 10 >>"$FIX/stderr.log" 2>&1 ) || true
  done
  if [ "$(deploys)" = "$want" ] && [ "$(last_field laji)" = vienti_onnistui ]; then
    ok "$name"
  else
    bad "$name -> deploys=$(deploys) laji=$(last_field laji)"; tail -n 8 "$FIX/stderr.log" | sed 's/^/    /'
  fi
}
pr_watch_case "pr-watch: PR merged elsewhere (SKIP_CLOSED/MERGED) -> one deploy" MERGED 1
pr_watch_case "pr-watch: the watcher's own merge -> one deploy" OPEN 1
# A held PR (needs-human handover) that a human merged without removing the
# label: the hold is for open PRs only, so the merge is still decided.
pr_watch_case "pr-watch: held PR merged by a human with needs-human on -> one deploy" \
  MERGED 1 blocked ci_repair_failed_pr_10 needs-human

# single-rule: the conditions live in one function, both paths reach it.
if [ "$(grep -c 'critical_deploy_maybe' "$ROOT/pr-watch.sh")" -ge 1 ] \
   && [ "$(grep -c '_pw_critical_deploy "' "$ROOT/pr-watch.sh")" = 2 ] \
   && ! grep -q 'critical_label_added_by_human\|critical_deploy_evaluate' "$ROOT/pr-watch.sh"; then
  ok "single-rule: both pr-watch triggers share one entry point"
else bad "single-rule: pr-watch duplicates the condition logic or misses a trigger"; fi

echo "----------------------------------------"
printf 'critical-deploy: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
