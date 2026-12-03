#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/.." && pwd -P)"
fixture="$test_env_root/land-lane-ownership"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export GH_REPO=fixture-org/fixture-repo ZF_AGENT_GIT_USER_EMAIL=zenoforge-agent@users.noreply.github.com
printf '%s\n' '{"teammate_pr_authors":["teammate-a"]}' > "$fixture/hand-priority.json"
export HAND_PRIORITY_STATE="$fixture/hand-priority.json" REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json" AUTOPI_TEST_LIBRARY_ONLY=true
jq '.auto_merge=true | .precheck=false' "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
A="$MAC_AUTOPILOT_RUNTIME_DIR"; LOG="$A/scheduler.log"; UNITS="$A/units.json"; WORKERS="$A/workers.json"; STAMP=T; CFG='{"auto_merge":true}'; SCHED_LOCK_HELD=true
printf '%s\n' '{"units":[{"id":"issue-42","pr":null,"branch":"agent/issue-42","stage":"ready-to-merge","lane":"direct-main","approved_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","reviewed_pr_head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","history":[]}]}' > "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
TICK_PRS='[{"number":42,"headRefName":"agent/issue-42","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'
LAND_CALLS=0
say() { printf '%s\n' "$*" >> "$LOG"; }
gh() { [[ "$1 $2" == 'api repos/{owner}/{repo}/pulls/42' ]] || return 97; jq -cn '{user:{login:"teammate-a"},base:{repo:{owner:{login:"fixture-org"}}},head:{sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}'; }
fast_land_candidates() { jq -c '.units[] | select(.stage=="ready-to-merge")' "$UNITS"; }
scheduler_lock_yield_between_units() { :; }
ensure_lane() { printf 'direct-main'; }
unit_review_target() { printf '%s %s\n' aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; }
slow_call_yield() { "$@"; }
ensure_clone() { printf '%s\n' "$fixture/repo"; }
launch_land() { LAND_CALLS=$((LAND_CALLS + 1)); }
fast_land_lane_owned
[[ "$LAND_CALLS" == 0 && "$(jq -r '.units[0].stage' "$UNITS")" == ready-to-merge ]] || { printf '%s\n' 'land-lane-ownership.test.sh: a teammate-owned PR reached fast land' >&2; exit 1; }
grep -Fq 'teammate-owned PR#42 head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' "$LOG" || { printf '%s\n' 'land-lane-ownership.test.sh: denied fast land did not record ownership' >&2; exit 1; }
printf '%s\n' 'ok - fast land skips teammate-owned PRs'
