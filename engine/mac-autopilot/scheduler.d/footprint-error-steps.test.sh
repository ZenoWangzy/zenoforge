#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/footprint-error-steps"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.footprint_mutex.enabled=true' "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[{"id":"issue-3001","issue":3001,"stage":"implement-pending","footprint":["src/a"],"history":[]}]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
WORKERS="$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
A="$MAC_AUTOPILOT_RUNTIME_DIR"
SAY_LOG="$fixture/say.log"
SNAPSHOT_CALLS="$fixture/snapshot-calls"
CONFLICT_CALLS="$fixture/conflict-calls"
unit='{"id":"issue-3001","issue":3001,"stage":"implement-pending","footprint":["src/a"],"history":[]}'
FAIL_STEP=''
CONFLICT_OWNER=''

say() { printf '%s\n' "$*" >> "$SAY_LOG"; }
fail() { printf 'footprint-error-steps.test.sh: %s\n' "$*" >&2; exit 1; }
set_unit() { :; }
footprint_scope_for() {
  [[ "$FAIL_STEP" != footprint_scope_for ]] || return 1
  printf -v "$2" '%s' '["src/a"]'
}
footprint_expand_rows() {
  [[ "$FAIL_STEP" != footprint_expand_rows ]] || return 1
  TICK_CHECK_SCOPE[issue-3001]='["src/a"]'
}
active_footprint_snapshot() {
  local calls
  calls="$(cat "$SNAPSHOT_CALLS")"
  calls=$((calls + 1))
  printf '%s\n' "$calls" > "$SNAPSHOT_CALLS"
  [[ "$FAIL_STEP" != active_footprint_snapshot:initial || "$TICK_ACTIVE_FOOTPRINTS_VALID" == true ]] || return 1
  [[ "$FAIL_STEP" != active_footprint_snapshot:fresh || "$TICK_ACTIVE_FOOTPRINTS_VALID" != true ]] || return 1
  printf '[]\n'
}
active_footprint_conflict() {
  local calls
  calls="$(cat "$CONFLICT_CALLS")"
  calls=$((calls + 1))
  printf '%s\n' "$calls" > "$CONFLICT_CALLS"
  [[ "$FAIL_STEP" != active_footprint_conflict:initial || "$calls" != 1 ]] || return 1
  [[ "$FAIL_STEP" != active_footprint_conflict:fresh || "$calls" != 2 ]] || return 1
  [[ -z "$CONFLICT_OWNER" ]] || printf '%s\n' "$CONFLICT_OWNER"
}
footprint_active_local_rows_cache_load() { [[ "$FAIL_STEP" != active_footprint_local_rows_cache ]] || return 1; }
footprint_teammate_pr_rows_cache_load() { [[ "$FAIL_STEP" != teammate_pr_rows_cache ]] || return 1; }
footprint_hot_conflict_paths_load() { [[ "$FAIL_STEP" != hot_conflict_paths_cache ]] || return 1; }
footprint_prime_owner_scopes() { :; }
footprint_shadow_directory_rule() { :; }
footprint_shadow_old_rule() { :; }

run_error_case() {
  local failing_step="$1" expected_step="$2" rc=0 preserve_why="${3:-false}"
  FAIL_STEP="$failing_step"
  if [[ "$preserve_why" != true ]]; then
    : > "$SAY_LOG"
    DISPATCH_WHY_LAST=()
  fi
  printf '0\n' > "$SNAPSHOT_CALLS"
  printf '0\n' > "$CONFLICT_CALLS"
  TICK_FOOTPRINT_DEFER=true
  TICK_FOOTPRINT_PREFLIGHT_STATUS=ready
  TICK_FOOTPRINT_WAIT_CACHE_VALID=false
  TICK_ACTIVE_FOOTPRINTS='[]'
  TICK_ACTIVE_FOOTPRINTS_VALID=false
  [[ "$failing_step" != active_footprint_snapshot:fresh && "$failing_step" != active_footprint_conflict:fresh ]] || TICK_ACTIVE_FOOTPRINTS_VALID=true
  TICK_FOOTPRINT_CACHE=([issue-3001]='["src/a"]')
  TICK_CHECK_SCOPE=()
  TICK_CHECK_SCOPE_SOURCE=()
  TICK_FOOTPRINT_PREFLIGHT_CONFLICT=()
  TICK_DISPATCH_SKIPS=()
  FOOTPRINT_ROOM_ERROR_STEP=''
  footprint_room issue-3001 "$unit" true || rc=$?
  (( rc != 0 )) || fail "$failing_step did not make footprint_room fail"
  grep -Fq "dispatch why unit=issue-3001 gate=footprint-error detail=step=$expected_step" "$SAY_LOG" \
    || fail "$failing_step did not name $expected_step in the footprint-error line: $(cat "$SAY_LOG")"
  [[ "${TICK_DISPATCH_SKIPS[footprint-error]:-0}" == 1 ]] || fail "$failing_step was not counted as footprint-error"
}

run_error_case footprint_scope_for footprint_scope_for
run_error_case footprint_expand_rows footprint_expand_rows
run_error_case active_footprint_snapshot:initial active_footprint_snapshot:initial
run_error_case active_footprint_conflict:initial active_footprint_conflict:initial
run_error_case active_footprint_snapshot:fresh active_footprint_snapshot:fresh
run_error_case active_footprint_conflict:fresh active_footprint_conflict:fresh
run_error_case active_footprint_local_rows_cache active_footprint_snapshot:initial
run_error_case teammate_pr_rows_cache active_footprint_snapshot:initial
run_error_case hot_conflict_paths_cache active_footprint_conflict:initial
run_error_case footprint_scope_for footprint_scope_for
run_error_case footprint_scope_for footprint_scope_for true
run_error_case footprint_expand_rows footprint_expand_rows true
[[ "$(grep -c 'dispatch why unit=issue-3001 gate=footprint-error' "$SAY_LOG")" == 2 ]] \
  || fail 'a changed footprint-error step was suppressed by the previous gate'

FAIL_STEP=''
CONFLICT_OWNER=live-owner
unit_waiting="${unit%\}} ,\"footprint_wait_owner\":\"live-owner\"}"
printf '%s\n' '{"units":[{"id":"issue-3001","issue":3001,"stage":"implement-pending","footprint":["src/a"],"footprint_wait_owner":"live-owner","history":[]}]}' > "$UNITS"
: > "$SAY_LOG"
printf '0\n' > "$SNAPSHOT_CALLS"
printf '0\n' > "$CONFLICT_CALLS"
TICK_FOOTPRINT_DEFER=true
TICK_FOOTPRINT_PREFLIGHT_STATUS=ready
TICK_FOOTPRINT_WAIT_CACHE_VALID=false
TICK_ACTIVE_FOOTPRINTS='[]'
TICK_ACTIVE_FOOTPRINTS_VALID=true
TICK_FOOTPRINT_CACHE=([issue-3001]='["src/a"]')
TICK_CHECK_SCOPE=()
TICK_CHECK_SCOPE_SOURCE=()
TICK_FOOTPRINT_PREFLIGHT_CONFLICT=()
TICK_DISPATCH_SKIPS=()
DISPATCH_WHY_LAST=()
wait_rc=0
footprint_room issue-3001 "$unit_waiting" true || wait_rc=$?
[[ "$wait_rc" == 1 ]] || fail "an owner conflict did not remain a footprint wait (rc=$wait_rc)"
grep -Fq 'footprint wait unit=issue-3001 owner=live-owner' "$SAY_LOG" || fail 'the owner wait line was lost'
grep -Fq 'dispatch why unit=issue-3001 gate=footprint-wait' "$SAY_LOG" || fail 'the owner conflict did not retain its footprint-wait gate'
! grep -Fq 'gate=footprint-error' "$SAY_LOG" || fail 'an owner conflict was relabeled as a footprint error'

printf 'footprint-error-steps.test.sh: pass\n'
