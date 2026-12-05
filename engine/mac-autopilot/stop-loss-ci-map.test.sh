#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/stop-loss-ci-map"
mkdir -p "$fixture/supervisor/autopi/alerts" "$fixture/repo/.zenoforge"
jq '.auto_merge = false | .advisor = false | .precheck = false' \
  "$script_dir/config.template.json" > "$fixture/supervisor/autopi/config.json"
printf '%s\n' '{"units":[],"admission_refusals":{}}' > "$fixture/supervisor/autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$fixture/supervisor/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export ZF_REPO_DIR="$fixture/repo" ZF_CONFIG_ROOT="$fixture/repo/.zenoforge"
export REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
SCHED_LOCK_HELD=true

fail() { printf 'stop-loss-ci-map.test.sh: %s\n' "$*" >&2; exit 1; }
field() { jq -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }
units_with() { jq -cn --argjson fp "$1" '{units:[{id:"issue-9",issue:9,pr:9,lane:"pr",stage:"repair-pending",footprint:$fp,history:[]}],admission_refusals:{}}' > "$UNITS"; }
reset_tick() { TICK_CONTAINER_RUNTIME="" TICK_DAGGER_PATH_MAP="" TICK_DAGGER_PATH_MAP_READY=false; }
admit() { repair_runtime_admission issue-9 "$(jq -c '.units[0]' "$UNITS")"; }

PROBE_LOG="$fixture/probes"
PROBE_RC="$fixture/probe-rc"
export PROBE_LOG PROBE_RC
SCHEDULER_AGENT_LIB="$fixture/agent-lib.sh"
{
  printf '%s\n' 'env_fault_probe() { printf "%s\\n" "$1" >> "$PROBE_LOG"; return "$(cat "$PROBE_RC")"; }'
} > "$SCHEDULER_AGENT_LIB"

printf '%s\n' '{"dagger_path_prefixes":["services/runtime/"]}' > "$ZF_CONFIG_ROOT/ci.json"
echo 1 > "$PROBE_RC"
: > "$PROBE_LOG"
units_with '["services/runtime/src/main.go"]'
reset_tick
admit || fail 'a path mapped to a Dagger suite must remain admitted when the runtime is missing'
admit || fail 'a second admission in the same hold must remain admitted'
reset_tick
admit || fail 'a later tick must keep the repair admitted'
[[ "$(wc -l < "$PROBE_LOG")" == 2 ]] || fail 'a configured Dagger path must probe once per tick'
[[ "$(field issue-9 .stage)" == repair-pending && "$(field issue-9 .repair_runtime_refused)" == true ]] \
  || fail 'a missing runtime must leave the repair pending and record the hold'
[[ "$(jq -r '.admission_refusals["repair-no-container-runtime"]' "$UNITS")" == 1 ]] \
  || fail 'a missing runtime hold must record one refusal marker'
[[ "$(grep -c 'repair-runtime-missing unit=issue-9' "$LOG" || true)" == 1 ]] \
  || fail 'a missing runtime hold must log once'

: > "$PROBE_LOG"
units_with '["packages/non-dagger/src/main.ts"]'
reset_tick
admit || fail 'a path mapped only to a non-Dagger suite must remain admitted'
[[ ! -s "$PROBE_LOG" ]] || fail 'a non-Dagger suite path must not trigger the runtime probe'

printf '%s\n' '{"pipeline_suite_roots":["tools/ci"]}' > "$ZF_CONFIG_ROOT/ci.json"
: > "$PROBE_LOG"
units_with '["packages/legacy/src/main.ts"]'
reset_tick
admit || fail 'the legacy path default must still admit repairs when ci.json has no Dagger map'
[[ "$(wc -l < "$PROBE_LOG")" == 1 ]] || fail 'an absent Dagger map must preserve the legacy path probe'

printf '%s\n' '{invalid' > "$ZF_CONFIG_ROOT/ci.json"
: > "$PROBE_LOG"
units_with '["packages/broken-map/src/main.ts"]'
reset_tick
admit || fail 'a malformed Dagger map must still admit a repair'
[[ "$(wc -l < "$PROBE_LOG")" == 1 ]] || fail 'a malformed Dagger map must use the legacy path probe'

echo 'stop-loss-ci-map.test.sh: ok'
