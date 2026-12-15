#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/stop-loss-environment-pin"
supervisor="$fixture/supervisor"
engine_live="$fixture/engine-live"
mkdir -p "$supervisor/autopi/alerts" "$fixture/repo" "$fixture/engine-versions"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi"
export ZF_ENGINE_LIVE="$engine_live" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
jq '.auto_merge = false | .advisor = false | .precheck = false' "$script_dir/../config.template.json" > "$supervisor/autopi/config.json"
printf '%s\n' '{"units":[]}' > "$supervisor/autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$supervisor/autopi/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/../scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
SCHED_LOCK_HELD=true
LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
failures=0
pin_a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
pin_b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
head=cccccccccccccccccccccccccccccccccccccccc

expect_equal() {
  if [[ "$2" != "$3" ]]; then
    printf 'not ok - %s: expected %s, got %s\n' "$1" "$2" "$3" >&2
    failures=$((failures + 1))
  fi
}

set_live_pin() {
  local pin="$1" version="$fixture/engine-versions/$1"
  mkdir -p "$version/engine"
  printf 'zenoforge_sha=%s\n' "$pin" > "$version/BUILD-INFO"
  ln -sfn "$version/engine" "$engine_live"
}

write_parked_unit() {
  jq -cn --arg pin "$1" --arg head "$head" --argjson history "$2" '
    {units:[{id:"issue-7725",stage:"parked",parked_reason:"self-check environment failure: target missing",
      unpark_condition:"self-check environment failure: target missing",parked_from_stage:"repair-pending",
      stop_loss_park_head:$head,self_check_sha:$head,history:$history}
      + (if $pin == "" then {} else {stop_loss_environment_pin:$pin} end)]}' > "$UNITS"
}

park_history="$(jq -cn '[{stage:"self-check-red",result:"target missing",reason:"target missing",at:"2026-12-14T16:00:00Z"}]')"
set_live_pin "$pin_a"
printf '%s\n' '{"units":[{"id":"issue-7725","stage":"repair-pending","self_check_sha":"cccccccccccccccccccccccccccccccccccccccc","history":[{"stage":"self-check-red","result":"target missing","reason":"target missing","at":"2026-12-14T16:00:00Z"}]}]}' > "$UNITS"
unit="$(jq -c '.units[0]' "$UNITS")"
stop_loss_environment_hold issue-7725 repair-pending "$unit" 'target missing'
expect_equal 'the environment park records its engine pin' "$pin_a" "$(jq -r '.units[0].stop_loss_environment_pin // empty' "$UNITS")"
set_live_pin "$pin_b"
stop_loss_unpark_sweep
expect_equal 'a park from pin A releases under pin B' repair-pending "$(jq -r '.units[0].stage' "$UNITS")"
expect_equal 'the engine-pin release is recorded once' 1 "$(jq -r '[.units[0].history[] | select(.stage=="supervisor-requeue")] | length' "$UNITS")"
stop_loss_unpark_sweep
expect_equal 'the released park does not requeue twice' 1 "$(jq -r '[.units[0].history[] | select(.stage=="supervisor-requeue")] | length' "$UNITS")"
unit="$(jq -c '.units[0]' "$UNITS")"
stop_loss_environment_hold issue-7725 repair-pending "$unit" 'target missing'
expect_equal 'the same failure parks under pin B' parked "$(jq -r '.units[0].stage' "$UNITS")"
expect_equal 'the repeated park records pin B' "$pin_b" "$(jq -r '.units[0].stop_loss_environment_pin // empty' "$UNITS")"
stop_loss_unpark_sweep
expect_equal 'a repeated failure under pin B stays parked' parked "$(jq -r '.units[0].stage' "$UNITS")"
expect_equal 'a repeated failure under pin B adds no requeue' 1 "$(jq -r '[.units[0].history[] | select(.stage=="supervisor-requeue")] | length' "$UNITS")"

write_parked_unit '' "$park_history"
stop_loss_unpark_sweep
expect_equal 'a legacy environment park without a pin migrates once' repair-pending "$(jq -r '.units[0].stage' "$UNITS")"
expect_equal 'the legacy park migration is recorded once' 1 "$(jq -r '[.units[0].history[] | select(.stage=="supervisor-requeue")] | length' "$UNITS")"

if (( failures > 0 )); then
  printf 'stop-loss-environment-pin.test.sh: %s failure(s)\n' "$failures" >&2
  exit 1
fi
printf '%s\n' 'stop-loss-environment-pin.test.sh: pass'
