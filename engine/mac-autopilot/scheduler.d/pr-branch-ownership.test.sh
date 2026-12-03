#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/pr-branch-ownership"
supervisor="$fixture/supervisor"
mkdir -p "$supervisor/autopi/alerts" "$fixture/repo"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json" \
  GH_REPO="fixture-org/fixture-repo" ZF_AGENT_GIT_USER_EMAIL="zenoforge-agent@users.noreply.github.com"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
jq '.auto_merge=true | .precheck=false' "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
printf '%s\n' '{"teammate_pr_authors":["teammate-a"]}' > "$fixture/hand-priority.json"
export HAND_PRIORITY_STATE="$fixture/hand-priority.json" AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
A="$MAC_AUTOPILOT_RUNTIME_DIR"
SCHED_LOCK_HELD=true
STAMP=2026-12-03T00:00:00Z
LOG="$A/scheduler.log"
GH_CALLS="$fixture/gh-calls"
GH_WRITES="$fixture/gh-writes"
PR_COMMITS="$fixture/commits.json"
PR_NUMBER=''
PR_AUTHOR=''
PR_OWNER='fixture-org'
PR_HEAD=''

fail() { printf 'pr-branch-ownership.test.sh: %s\n' "$*" >&2; exit 1; }
tick_prs_changed() { :; }
gh() {
  printf '%s\n' "$*" >> "$GH_CALLS"
  if [[ "$*" == *'update-branch'* ]]; then
    printf '%s\n' "$*" >> "$GH_WRITES"
    return 0
  fi
  if [[ "$*" == *"/pulls/$PR_NUMBER/commits?per_page=100"* ]]; then
    cat "$PR_COMMITS"
    return 0
  fi
  if [[ "$*" == *"/pulls/$PR_NUMBER"* ]]; then
    jq -cn --arg author "$PR_AUTHOR" --arg owner "$PR_OWNER" --arg head "$PR_HEAD" \
      '{user:{login:$author},base:{repo:{owner:{login:$owner}}},head:{sha:$head}}'
    return 0
  fi
  return 97
}
set_case() {
  PR_NUMBER="$1" PR_AUTHOR="$2" PR_HEAD="$3" PR_OWNER=fixture-org
  printf '%s\n' "$4" > "$PR_COMMITS"
  jq -cn --arg id "issue-$PR_NUMBER" --argjson pr "$PR_NUMBER" --arg head "$PR_HEAD" \
    '{units:[{id:$id,pr:$pr,branch:($id|"agent/" + .),lane:"pr",stage:"ready-to-merge",approved_sha:$head,history:[]}]}' > "$UNITS"
  : > "$GH_CALLS"
  : > "$GH_WRITES"
  : > "$LOG"
}
blocked_update() {
  if ci_update_branch "$PR_NUMBER" "$PR_HEAD"; then fail "PR#$PR_NUMBER was update-branched"; fi
  [[ ! -s "$GH_WRITES" ]] || fail "PR#$PR_NUMBER reached the update-branch API"
  [[ "$(grep -Fc "teammate-owned PR#$PR_NUMBER head=$PR_HEAD" "$LOG" || true)" == 1 ]] \
    || fail "PR#$PR_NUMBER did not log teammate-owned once for its head"
}

set_case 501 teammate-a aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa '[]'
blocked_update
if ci_update_branch "$PR_NUMBER" "$PR_HEAD"; then fail 'a teammate PR was update-branched on retry'; fi
[[ "$(grep -Fc "teammate-owned PR#$PR_NUMBER head=$PR_HEAD" "$LOG" || true)" == 1 ]] \
  || fail 'a repeated ownership check logged the same head twice'

set_case 502 factory-bot bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
  '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}},{"author":{"login":"teammate-a"},"commit":{"author":{"email":"teammate-a@users.noreply.github.com"}}}]'
blocked_update

set_case 503 factory-bot cccccccccccccccccccccccccccccccccccccccc \
  '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]'
ci_update_branch "$PR_NUMBER" "$PR_HEAD" || fail 'a plain factory PR stopped updating its branch'
[[ "$(grep -c 'update-branch' "$GH_WRITES")" == 1 ]] || fail 'a plain factory PR did not reach update-branch'

set_case 504 fixture-org dddddddddddddddddddddddddddddddddddddddd '[]'
blocked_update
