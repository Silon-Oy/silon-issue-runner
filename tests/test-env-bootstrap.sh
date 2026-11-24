#!/usr/bin/env bash
# test-env-bootstrap.sh — S7b fail-fast env bootstrap before the implementer.
#
# Covers the three cases required by issue #33:
#   (a) detect_package_manager: pure lockfile-based detection, incl. the no-op
#       (no package.json -> empty) case.
#   (b) no-op safety: a worktree without package.json passes the gate untouched
#       and the run proceeds to the implementer (env_bootstrap_skipped event).
#   (c) install failure: a non-zero `pnpm install` finalizes the run as
#       blocked / env_bootstrap_failed, attaches needs-human, posts the install
#       log to the issue, and exits 5 — WITHOUT ever invoking the implementer
#       (no timeout budget spent).
#
# Everything external (claude, gh, pnpm) is mocked via PATH shims — no network,
# no real installs. The full-orchestrator cases drive orchestrate.sh in resume
# mode (PROCEED) so they jump straight to phase_b without pick/claim.
#
# Run: bash tests/test-env-bootstrap.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hermetic: never source this machine's real env file (CLAUDE.md §5.5, #358).
export RUN_ISSUES_ENV_FILE="$HERE/.no-such-machine-env"
export RUN_ISSUES_CLAIM_VERIFY_DELAY=0
ORCH="$HERE/../orchestrate.sh"
STATE_LIB="$HERE/../lib/state.sh"
BOOTSTRAP_LIB="$HERE/../lib/env-bootstrap.sh"

WORK=$(mktemp -d -t env-bootstrap.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

REPO="$WORK/repo"
git -C "$WORK" init -q "repo"

BIN="$WORK/bin"
mkdir -p "$BIN"

# gh mock: log every call so we can assert label/comment attempts. Drain any
# piped body (`issue comment --body-file -`) so the writer never gets SIGPIPE.
GH_LOG="$WORK/gh-calls.log"
cat > "$BIN/gh" <<SH
#!/usr/bin/env bash
echo "\$*" >> "$GH_LOG"
case "\$*" in
  *"--body-file -"*) cat >/dev/null 2>&1 || true ;;
esac
exit 0
SH
chmod +x "$BIN/gh"

# shellcheck source=lib/state.sh
. "$STATE_LIB"

FAIL=0

# ===========================================================================
# (a) detect_package_manager — pure, lockfile-based detection
# ===========================================================================
# shellcheck source=lib/env-bootstrap.sh
. "$BOOTSTRAP_LIB"

mk() { mkdir -p "$1"; }

D="$WORK/det"
mk "$D/none"                                                   # no package.json
mk "$D/pnpm";  : > "$D/pnpm/package.json";  : > "$D/pnpm/pnpm-lock.yaml"
mk "$D/yarn";  : > "$D/yarn/package.json";  : > "$D/yarn/yarn.lock"
mk "$D/npm";   : > "$D/npm/package.json";   : > "$D/npm/package-lock.json"
mk "$D/nolock";: > "$D/nolock/package.json"                    # pkg, no lockfile
# Monorepo precedence: pnpm wins when several lockfiles coexist at the root.
mk "$D/multi"; : > "$D/multi/package.json"
: > "$D/multi/pnpm-lock.yaml"; : > "$D/multi/yarn.lock"; : > "$D/multi/package-lock.json"

assert_pm() {
  local got want="$2"
  got=$(detect_package_manager "$1")
  if [ "$got" != "$want" ]; then
    echo "FAIL (a): detect_package_manager('$1') = '$got' (want '$want')"; FAIL=1
  fi
}
assert_pm "$D/none"   ""
assert_pm "$D/pnpm"   "pnpm"
assert_pm "$D/yarn"   "yarn"
assert_pm "$D/npm"    "npm"
assert_pm "$D/nolock" "npm"
assert_pm "$D/multi"  "pnpm"

# detect_composer — independent PHP/Composer signal (composer.lock at root). A
# Bedrock repo carries BOTH a composer.lock and a JS lockfile, so the two
# detectors must fire independently and not clobber each other.
assert_composer() {
  local got want="$2"
  got=$(detect_composer "$1")
  if [ "$got" != "$want" ]; then
    echo "FAIL (a): detect_composer('$1') = '$got' (want '$want')"; FAIL=1
  fi
}
mk "$D/composer"; : > "$D/composer/composer.json"; : > "$D/composer/composer.lock"
# Bedrock-style: composer.lock AND a JS lockfile coexist at the root.
mk "$D/bedrock";  : > "$D/bedrock/composer.json";  : > "$D/bedrock/composer.lock"
: > "$D/bedrock/package.json"; : > "$D/bedrock/package-lock.json"
assert_composer "$D/none"     ""           # no composer.lock -> no composer run
assert_composer "$D/composer" "composer"
assert_composer "$D/npm"      ""           # JS-only repo emits no composer signal
assert_composer "$D/bedrock"  "composer"
# Independence: in the Bedrock dir each detector keys off its own lockfile.
assert_pm "$D/bedrock" "npm"
[ "$FAIL" = "0" ] && echo "PASS (a) detect_package_manager + detect_composer: independent lockfile detection + no-op"

# env_install_command — pure install-command selection (issue #468). With a
# lockfile the command must not rewrite it: npm ci / --frozen-lockfile /
# --immutable (Yarn Berry). Without one, the plain install stays.
assert_cmd() {
  local got want="$3"
  got=$(env_install_command "$1" "$2")
  if [ "$got" != "$want" ]; then
    echo "FAIL (a2): env_install_command('$1', '$2') = '$got' (want '$want')"; FAIL=1
  fi
}
mk "$D/shrink"; : > "$D/shrink/package.json"; : > "$D/shrink/npm-shrinkwrap.json"
mk "$D/berryrc"; : > "$D/berryrc/package.json"; : > "$D/berryrc/yarn.lock"; : > "$D/berryrc/.yarnrc.yml"
mk "$D/berrypm"; printf '{"packageManager":"yarn@4.1.0"}\n' > "$D/berrypm/package.json"; : > "$D/berrypm/yarn.lock"
mk "$D/yarn1pm"; printf '{"packageManager":"yarn@1.22.19"}\n' > "$D/yarn1pm/package.json"; : > "$D/yarn1pm/yarn.lock"
assert_cmd "$D/npm"      npm      "npm ci"
assert_cmd "$D/shrink"   npm      "npm ci"
assert_cmd "$D/nolock"   npm      "npm install"
assert_cmd "$D/pnpm"     pnpm     "pnpm install --frozen-lockfile"
assert_cmd "$D/yarn"     yarn     "yarn install --frozen-lockfile"
assert_cmd "$D/yarn1pm"  yarn     "yarn install --frozen-lockfile"
assert_cmd "$D/berryrc"  yarn     "yarn install --immutable"
if command -v jq >/dev/null 2>&1; then
  assert_cmd "$D/berrypm" yarn    "yarn install --immutable"
fi
assert_cmd "$D/composer" composer "composer install"
# Pure: same input, same answer, and the directory is untouched.
before=$(ls -A "$D/npm" | tr '\n' ' ')
assert_cmd "$D/npm" npm "npm ci"
[ "$(ls -A "$D/npm" | tr '\n' ' ')" = "$before" ] || { echo "FAIL (a2): env_install_command touched the directory"; FAIL=1; }
if env_install_command "$D/npm" bogus >/dev/null 2>&1; then
  echo "FAIL (a2): unknown manager should return non-zero"; FAIL=1
fi
[ "$FAIL" = "0" ] && echo "PASS (a2) env_install_command: frozen-lockfile forms with a lockfile, plain install without"

# detect_node_version — pure .nvmrc reader (issue #287). Empty when no .nvmrc (or
# blank); content returned verbatim minus whitespace (nvm resolves the form).
assert_node_version() {
  local got want="$2"
  got=$(detect_node_version "$1")
  if [ "$got" != "$want" ]; then
    echo "FAIL (a): detect_node_version('$1') = '$got' (want '$want')"; FAIL=1
  fi
}
mk "$D/nonvmrc"; : > "$D/nonvmrc/package.json"                    # package.json, no .nvmrc
mk "$D/nvm22";    printf '22\n'      > "$D/nvm22/.nvmrc"
mk "$D/nvmv";     printf 'v22.1.0\n' > "$D/nvmv/.nvmrc"
mk "$D/nvmws";    printf '  22  \n'  > "$D/nvmws/.nvmrc"          # surrounding whitespace
mk "$D/nvmlts";   printf 'lts/*\n'   > "$D/nvmlts/.nvmrc"        # nvm alias form, passed through
mk "$D/nvmblank"; printf '\n\n'      > "$D/nvmblank/.nvmrc"      # blank -> empty (nothing to honour)
assert_node_version "$D/none"     ""          # no .nvmrc at all
assert_node_version "$D/nonvmrc"  ""
assert_node_version "$D/nvm22"    "22"
assert_node_version "$D/nvmv"     "v22.1.0"
assert_node_version "$D/nvmws"    "22"
assert_node_version "$D/nvmlts"   "lts/*"
assert_node_version "$D/nvmblank" ""
[ "$FAIL" = "0" ] && echo "PASS (a) detect_node_version: pure .nvmrc reader (trim, alias forms, blank/no-op)"

# Helper to drive the orchestrator in resume/PROCEED mode.
run_orch() {
  ( cd "$REPO" && \
    PATH="$BIN:$PATH" \
    RUN_ISSUES_AUTO=1 RUN_ISSUES_REVIEW_GATE=auto \
    RUN_ISSUES_CLAUDE_CMD="$BIN/claude" \
    RUN_ISSUES_LOCK_ROOT="$WORK/locks" \
    RUN_ISSUES_ENV_FILE="$WORK/no-such-env" \
    RUN_ISSUES_NVM_SH="${RUN_ISSUES_NVM_SH:-$WORK/no-such-nvm}" \
    "$@" )
}

# ===========================================================================
# (b) no-op: worktree without package.json proceeds to the implementer
# ===========================================================================
# claude mock writes a sentinel (proves the implementer was reached) and returns
# BLOCKED so phase_b stops cleanly at S8 without needing the full PR flow.
SENTINEL="$WORK/claude-ran"
# The mock records the `node --version` it sees so a .nvmrc test can prove the
# pinned Node reached the implementer subshell (issue #287, AC2), not just the
# install. Returns BLOCKED so phase_b stops cleanly at S8.
cat > "$BIN/claude" <<SH
#!/usr/bin/env bash
touch "$SENTINEL"
node --version > "$WORK/claude-node.txt" 2>/dev/null || echo "no-node" > "$WORK/claude-node.txt"
echo "IMPLEMENTER_RESULT: BLOCKED — test stop after gate"
SH
chmod +x "$BIN/claude"

RID_B="20260522-1700-issue-60"
RD_B="$REPO/.claude/run-issues/$RID_B"
WT_B="$WORK/wt-b"; mkdir -p "$WT_B"   # no package.json -> bootstrap no-op
state_init "$RD_B" "$RID_B" "$REPO" "60"
state_set "$RD_B" "branch" "auto-run/issue-60-x"
state_set "$RD_B" "worktree_path" "$WT_B"
state_set "$RD_B" "cycle_review_decision" "PROCEED"
echo '{"title":"t","body":"b","comments":[]}' > "$RD_B/issue.json"
echo "CYCLE_REVIEW_DECISION: PROCEED" > "$RD_B/01-cycle-review.out"
rm -f "$SENTINEL"

set +e
OUT_B=$(run_orch "$ORCH" --resume "$RD_B" --decision PROCEED 2>&1)
RC_B=$?
set -e
echo "--- (b) no-op proceed (rc=$RC_B) ---"; echo "$OUT_B" | tail -4
grep -q '"event":"env_bootstrap_skipped"' "$RD_B/state.jsonl" \
  || { echo "FAIL (b): no env_bootstrap_skipped event"; FAIL=1; }
[ -f "$SENTINEL" ] || { echo "FAIL (b): implementer was not reached (sentinel missing)"; FAIL=1; }
RE_B=$(jq -r '.blocked_reason' "$RD_B/run.json")
[ "$RE_B" = "implementer_BLOCKED — test stop after gate" ] \
  || { echo "FAIL (b): blocked_reason='$RE_B' (expected implementer BLOCKED, not env_bootstrap)"; FAIL=1; }
[ "$FAIL" = "0" ] && echo "PASS (b) no package.json -> bootstrap no-op, implementer reached"

# ===========================================================================
# (c) install failure -> blocked / env_bootstrap_failed, no implementer
# ===========================================================================
# pnpm mock that fails the install (simulates e.g. a missing GITHUB_TOKEN).
cat > "$BIN/pnpm" <<'SH'
#!/usr/bin/env bash
echo "ERR_PNPM_FETCH_401  GET https://npm.pkg.github.com/@silon-oy%2ffoo - 401"
echo "  This is most likely a problem with the @silon-oy/foo package."
exit 1
SH
chmod +x "$BIN/pnpm"

RID_C="20260522-1701-issue-61"
RD_C="$REPO/.claude/run-issues/$RID_C"
WT_C="$WORK/wt-c"; mkdir -p "$WT_C"
: > "$WT_C/package.json"; : > "$WT_C/pnpm-lock.yaml"   # -> pnpm install (fails)
state_init "$RD_C" "$RID_C" "$REPO" "61"
state_set "$RD_C" "branch" "auto-run/issue-61-x"
state_set "$RD_C" "worktree_path" "$WT_C"
state_set "$RD_C" "cycle_review_decision" "PROCEED"
echo '{"title":"t","body":"b","comments":[]}' > "$RD_C/issue.json"
echo "CYCLE_REVIEW_DECISION: PROCEED" > "$RD_C/01-cycle-review.out"
rm -f "$SENTINEL"
: > "$GH_LOG"

set +e
OUT_C=$(run_orch "$ORCH" --resume "$RD_C" --decision PROCEED 2>&1)
RC_C=$?
set -e
echo "--- (c) install failure (rc=$RC_C) ---"; echo "$OUT_C" | tail -5
[ "$RC_C" = "5" ] || { echo "FAIL (c): expected exit 5, got $RC_C"; FAIL=1; }
ST_C=$(jq -r '.status' "$RD_C/run.json")
RE_C=$(jq -r '.blocked_reason' "$RD_C/run.json")
[ "$ST_C" = "blocked" ] || { echo "FAIL (c): status='$ST_C' (want blocked)"; FAIL=1; }
[ "$RE_C" = "env_bootstrap_failed" ] || { echo "FAIL (c): blocked_reason='$RE_C'"; FAIL=1; }
[ ! -f "$SENTINEL" ] || { echo "FAIL (c): implementer was invoked despite bootstrap failure (budget spent)"; FAIL=1; }
[ -f "$RD_C/env-bootstrap.log" ] || { echo "FAIL (c): env-bootstrap.log not written"; FAIL=1; }
grep -qF 'labels[]=needs-human' "$GH_LOG" || { echo "FAIL (c): needs-human label not attempted"; FAIL=1; }
grep -q 'issue comment' "$GH_LOG" || { echo "FAIL (c): situation comment not posted to issue"; FAIL=1; }
grep -q '"event":"env_bootstrap_failed"' "$RD_C/state.jsonl" \
  || { echo "FAIL (c): no env_bootstrap_failed event"; FAIL=1; }
[ "$FAIL" = "0" ] && echo "PASS (c) install failure -> blocked/env_bootstrap_failed + needs-human + exit 5"

# ===========================================================================
# (d) composer.lock + JS lockfile -> BOTH installs run, implementer reached
# ===========================================================================
# composer mock that succeeds and logs its invocation (proves it ran + CWD).
COMPOSER_LOG="$WORK/composer-calls.log"
cat > "$BIN/composer" <<SH
#!/usr/bin/env bash
echo "composer \$* (cwd=\$PWD)" >> "$COMPOSER_LOG"
echo "Installing dependencies from composer.lock"
exit 0
SH
chmod +x "$BIN/composer"
# npm mock that succeeds (test (c) left the pnpm shim failing; (d) uses npm).
NPM_LOG="$WORK/npm-calls.log"
cat > "$BIN/npm" <<SH
#!/usr/bin/env bash
echo "npm \$*" >> "$NPM_LOG"
exit 0
SH
chmod +x "$BIN/npm"

RID_D="20260522-1702-issue-62"
RD_D="$REPO/.claude/run-issues/$RID_D"
WT_D="$WORK/wt-d"; mkdir -p "$WT_D"
: > "$WT_D/composer.lock"                                  # -> composer install
: > "$WT_D/package.json"; : > "$WT_D/package-lock.json"    # -> npm ci (#468)
state_init "$RD_D" "$RID_D" "$REPO" "62"
state_set "$RD_D" "branch" "auto-run/issue-62-x"
state_set "$RD_D" "worktree_path" "$WT_D"
state_set "$RD_D" "cycle_review_decision" "PROCEED"
echo '{"title":"t","body":"b","comments":[]}' > "$RD_D/issue.json"
echo "CYCLE_REVIEW_DECISION: PROCEED" > "$RD_D/01-cycle-review.out"
rm -f "$SENTINEL" "$COMPOSER_LOG" "$NPM_LOG"

set +e
OUT_D=$(run_orch "$ORCH" --resume "$RD_D" --decision PROCEED 2>&1)
RC_D=$?
set -e
echo "--- (d) composer + JS both run (rc=$RC_D) ---"; echo "$OUT_D" | tail -4
grep -q 'composer install' "$COMPOSER_LOG" 2>/dev/null \
  || { echo "FAIL (d): composer install was not run"; FAIL=1; }
grep -q '^npm ci' "$NPM_LOG" 2>/dev/null \
  || { echo "FAIL (d): npm ci was not run (lockfile present, #468): $(cat "$NPM_LOG" 2>/dev/null)"; FAIL=1; }
[ -f "$RD_D/env-bootstrap-composer.log" ] || { echo "FAIL (d): composer log not written"; FAIL=1; }
[ -f "$RD_D/env-bootstrap.log" ] || { echo "FAIL (d): JS bootstrap log not written"; FAIL=1; }
OKCOUNT_D=$(grep -c '"event":"env_bootstrap_ok"' "$RD_D/state.jsonl")
[ "$OKCOUNT_D" = "2" ] || { echo "FAIL (d): expected 2 env_bootstrap_ok events, got $OKCOUNT_D"; FAIL=1; }
[ -f "$SENTINEL" ] || { echo "FAIL (d): implementer not reached after both installs"; FAIL=1; }
[ "$FAIL" = "0" ] && echo "PASS (d) composer.lock + JS lockfile -> both installs run, implementer reached"

# ===========================================================================
# (e) composer install failure -> blocked / env_bootstrap_failed, no implementer
# ===========================================================================
cat > "$BIN/composer" <<'SH'
#!/usr/bin/env bash
echo "Your requirements could not be resolved to an installable set of packages."
echo "  Problem 1: roots/wordpress could not be found in any version."
exit 1
SH
chmod +x "$BIN/composer"

RID_E="20260522-1703-issue-63"
RD_E="$REPO/.claude/run-issues/$RID_E"
WT_E="$WORK/wt-e"; mkdir -p "$WT_E"
: > "$WT_E/composer.lock"                                  # -> composer install (fails)
state_init "$RD_E" "$RID_E" "$REPO" "63"
state_set "$RD_E" "branch" "auto-run/issue-63-x"
state_set "$RD_E" "worktree_path" "$WT_E"
state_set "$RD_E" "cycle_review_decision" "PROCEED"
echo '{"title":"t","body":"b","comments":[]}' > "$RD_E/issue.json"
echo "CYCLE_REVIEW_DECISION: PROCEED" > "$RD_E/01-cycle-review.out"
rm -f "$SENTINEL"
: > "$GH_LOG"

set +e
OUT_E=$(run_orch "$ORCH" --resume "$RD_E" --decision PROCEED 2>&1)
RC_E=$?
set -e
echo "--- (e) composer failure (rc=$RC_E) ---"; echo "$OUT_E" | tail -5
[ "$RC_E" = "5" ] || { echo "FAIL (e): expected exit 5, got $RC_E"; FAIL=1; }
ST_E=$(jq -r '.status' "$RD_E/run.json")
RE_E=$(jq -r '.blocked_reason' "$RD_E/run.json")
[ "$ST_E" = "blocked" ] || { echo "FAIL (e): status='$ST_E' (want blocked)"; FAIL=1; }
[ "$RE_E" = "env_bootstrap_failed" ] || { echo "FAIL (e): blocked_reason='$RE_E'"; FAIL=1; }
[ ! -f "$SENTINEL" ] || { echo "FAIL (e): implementer invoked despite composer failure (budget spent)"; FAIL=1; }
[ -f "$RD_E/env-bootstrap-composer.log" ] || { echo "FAIL (e): composer log not written"; FAIL=1; }
grep -qF 'labels[]=needs-human' "$GH_LOG" || { echo "FAIL (e): needs-human label not attempted"; FAIL=1; }
grep -q '"event":"env_bootstrap_failed"' "$RD_E/state.jsonl" \
  || { echo "FAIL (e): no env_bootstrap_failed event"; FAIL=1; }
[ "$FAIL" = "0" ] && echo "PASS (e) composer install failure -> blocked/env_bootstrap_failed + needs-human + exit 5"

# ===========================================================================
# .nvmrc integration doubles (issue #287)
# ===========================================================================
# A fake node whose --version is distinctive, so a test can prove the pinned
# Node actually reached a subshell — not the machine's real node.
FAKE_NODE_BIN="$WORK/fake-node-bin"; mkdir -p "$FAKE_NODE_BIN"
cat > "$FAKE_NODE_BIN/node" <<'SH'
#!/usr/bin/env bash
[ "$1" = "--version" ] && { echo "v22.99.99"; exit 0; }
exit 0
SH
chmod +x "$FAKE_NODE_BIN/node"

# A fake nvm.sh (injected via RUN_ISSUES_NVM_SH): `nvm use 22` succeeds and
# prepends the fake node bin to PATH; any other version fails (rc=3), standing in
# for "version not installed on this machine". This is what keeps the test
# hermetic against the host's real nvm/Homebrew nvm.
FAKE_NVM_SH="$WORK/fake-nvm.sh"
cat > "$FAKE_NVM_SH" <<SH
nvm() {
  if [ "\$1" = "use" ]; then
    case "\$2" in
      22|v22) export PATH="$FAKE_NODE_BIN:\$PATH"; return 0 ;;
      *) return 3 ;;
    esac
  fi
  return 0
}
SH

# npm mock is left over as a success from (d); reuse it. composer was left
# failing by (e), but (f)/(g)/(h) carry no composer.lock so it is never invoked.

# ===========================================================================
# (f) .nvmrc pins an activatable version -> nvm use succeeds, the pinned Node is
#     exported onto PATH, install runs, and the implementer subshell sees it
#     (issue #287, AC1 + AC2 + AC4)
# ===========================================================================
RID_F="20260522-1704-issue-64"
RD_F="$REPO/.claude/run-issues/$RID_F"
WT_F="$WORK/wt-f"; mkdir -p "$WT_F"
printf '22\n' > "$WT_F/.nvmrc"
: > "$WT_F/package.json"; : > "$WT_F/package-lock.json"   # -> npm ci (mock ok)
state_init "$RD_F" "$RID_F" "$REPO" "64"
state_set "$RD_F" "branch" "auto-run/issue-64-x"
state_set "$RD_F" "worktree_path" "$WT_F"
state_set "$RD_F" "cycle_review_decision" "PROCEED"
echo '{"title":"t","body":"b","comments":[]}' > "$RD_F/issue.json"
echo "CYCLE_REVIEW_DECISION: PROCEED" > "$RD_F/01-cycle-review.out"
rm -f "$SENTINEL" "$WORK/claude-node.txt"

set +e
OUT_F=$(RUN_ISSUES_NVM_SH="$FAKE_NVM_SH" run_orch "$ORCH" --resume "$RD_F" --decision PROCEED 2>&1)
RC_F=$?
set -e
echo "--- (f) .nvmrc activatable (rc=$RC_F) ---"; echo "$OUT_F" | grep node-runtime | tail -2
SEL_F=$(jq -rc 'select(.event=="node_runtime_selected") | .data' "$RD_F/state.jsonl" | tail -1)
[ "$(printf '%s' "$SEL_F" | jq -r '.source')" = "nvmrc" ] \
  || { echo "FAIL (f): node_runtime_selected source != nvmrc ($SEL_F)"; FAIL=1; }
[ "$(printf '%s' "$SEL_F" | jq -r '.requested')" = "22" ] \
  || { echo "FAIL (f): node_runtime_selected requested != 22 ($SEL_F)"; FAIL=1; }
[ "$(printf '%s' "$SEL_F" | jq -r '.version')" = "v22.99.99" ] \
  || { echo "FAIL (f): node_runtime_selected version != v22.99.99 ($SEL_F)"; FAIL=1; }
[ -f "$SENTINEL" ] || { echo "FAIL (f): implementer not reached after nvm activation"; FAIL=1; }
# AC2: the pinned Node reached the implementer subshell, not just the install.
[ "$(cat "$WORK/claude-node.txt" 2>/dev/null)" = "v22.99.99" ] \
  || { echo "FAIL (f): implementer saw node '$(cat "$WORK/claude-node.txt" 2>/dev/null)' (want v22.99.99 — PATH did not propagate)"; FAIL=1; }
grep -q '"event":"env_bootstrap_ok"' "$RD_F/state.jsonl" \
  || { echo "FAIL (f): install did not run under the pinned Node"; FAIL=1; }
[ "$FAIL" = "0" ] && echo "PASS (f) .nvmrc activatable -> pinned Node on PATH for install + implementer"

# ===========================================================================
# (g) .nvmrc pins a version nvm cannot activate (not installed) -> own blocked
#     state, no silent fallback, implementer never reached (issue #287, AC3)
# ===========================================================================
RID_G="20260522-1705-issue-65"
RD_G="$REPO/.claude/run-issues/$RID_G"
WT_G="$WORK/wt-g"; mkdir -p "$WT_G"
printf '99\n' > "$WT_G/.nvmrc"                            # fake nvm fails `use 99`
: > "$WT_G/package.json"; : > "$WT_G/package-lock.json"
state_init "$RD_G" "$RID_G" "$REPO" "65"
state_set "$RD_G" "branch" "auto-run/issue-65-x"
state_set "$RD_G" "worktree_path" "$WT_G"
state_set "$RD_G" "cycle_review_decision" "PROCEED"
echo '{"title":"t","body":"b","comments":[]}' > "$RD_G/issue.json"
echo "CYCLE_REVIEW_DECISION: PROCEED" > "$RD_G/01-cycle-review.out"
rm -f "$SENTINEL"; : > "$GH_LOG"

set +e
OUT_G=$(RUN_ISSUES_NVM_SH="$FAKE_NVM_SH" run_orch "$ORCH" --resume "$RD_G" --decision PROCEED 2>&1)
RC_G=$?
set -e
echo "--- (g) .nvmrc not installed (rc=$RC_G) ---"; echo "$OUT_G" | grep node-runtime | tail -1
[ "$RC_G" = "5" ] || { echo "FAIL (g): expected exit 5, got $RC_G"; FAIL=1; }
ST_G=$(jq -r '.status' "$RD_G/run.json")
RE_G=$(jq -r '.blocked_reason' "$RD_G/run.json")
[ "$ST_G" = "blocked" ] || { echo "FAIL (g): status='$ST_G' (want blocked)"; FAIL=1; }
[ "$RE_G" = "env_bootstrap_node_unavailable" ] || { echo "FAIL (g): blocked_reason='$RE_G'"; FAIL=1; }
[ ! -f "$SENTINEL" ] || { echo "FAIL (g): implementer invoked despite node-unavailable (budget spent)"; FAIL=1; }
grep -q '"event":"env_bootstrap_node_unavailable"' "$RD_G/state.jsonl" \
  || { echo "FAIL (g): no env_bootstrap_node_unavailable event"; FAIL=1; }
grep -qF 'labels[]=needs-human' "$GH_LOG" || { echo "FAIL (g): needs-human label not attempted"; FAIL=1; }
grep -q 'issue comment' "$GH_LOG" || { echo "FAIL (g): situation comment not posted"; FAIL=1; }
# The install must NOT have run: no ABI-mismatched node_modules left behind.
grep -q '"event":"env_bootstrap_ok"' "$RD_G/state.jsonl" \
  && { echo "FAIL (g): install ran despite unavailable pinned Node"; FAIL=1; }
[ "$FAIL" = "0" ] && echo "PASS (g) .nvmrc not installed -> blocked/env_bootstrap_node_unavailable + exit 5, no fallback"

# ===========================================================================
# (h) .nvmrc present but nvm itself is absent -> same diagnosable blocked state
#     (nvm_present=0), still no silent fallback (issue #287, AC3)
# ===========================================================================
RID_H="20260522-1706-issue-66"
RD_H="$REPO/.claude/run-issues/$RID_H"
WT_H="$WORK/wt-h"; mkdir -p "$WT_H"
printf '22\n' > "$WT_H/.nvmrc"
: > "$WT_H/package.json"; : > "$WT_H/package-lock.json"
state_init "$RD_H" "$RID_H" "$REPO" "66"
state_set "$RD_H" "branch" "auto-run/issue-66-x"
state_set "$RD_H" "worktree_path" "$WT_H"
state_set "$RD_H" "cycle_review_decision" "PROCEED"
echo '{"title":"t","body":"b","comments":[]}' > "$RD_H/issue.json"
echo "CYCLE_REVIEW_DECISION: PROCEED" > "$RD_H/01-cycle-review.out"
rm -f "$SENTINEL"; : > "$GH_LOG"

# RUN_ISSUES_NVM_SH points at a non-existent file -> the override is the ONLY
# candidate, so nvm is never sourced and `command -v nvm` fails (nvm_present=0).
set +e
OUT_H=$(RUN_ISSUES_NVM_SH="$WORK/absent-nvm.sh" run_orch "$ORCH" --resume "$RD_H" --decision PROCEED 2>&1)
RC_H=$?
set -e
echo "--- (h) nvm absent (rc=$RC_H) ---"; echo "$OUT_H" | grep node-runtime | tail -1
[ "$RC_H" = "5" ] || { echo "FAIL (h): expected exit 5, got $RC_H"; FAIL=1; }
RE_H=$(jq -r '.blocked_reason' "$RD_H/run.json")
[ "$RE_H" = "env_bootstrap_node_unavailable" ] || { echo "FAIL (h): blocked_reason='$RE_H'"; FAIL=1; }
NVMP_H=$(jq -rc 'select(.event=="env_bootstrap_node_unavailable") | .data.nvm_present' "$RD_H/state.jsonl" | tail -1)
[ "$NVMP_H" = "0" ] || { echo "FAIL (h): nvm_present='$NVMP_H' (want 0)"; FAIL=1; }
[ ! -f "$SENTINEL" ] || { echo "FAIL (h): implementer invoked despite absent nvm (budget spent)"; FAIL=1; }
[ "$FAIL" = "0" ] && echo "PASS (h) .nvmrc + no nvm -> blocked/env_bootstrap_node_unavailable (nvm_present=0)"

echo "----------------------------------------"
[ "$FAIL" -eq 0 ] && echo "env-bootstrap: all passed" || echo "env-bootstrap: FAILURES"
[ "$FAIL" -eq 0 ]
