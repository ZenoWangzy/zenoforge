#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/dispatch-step-lock-window"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
cp "$script_dir/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

A="$MAC_AUTOPILOT_RUNTIME_DIR"
LOG="$A/scheduler.log"
STEP_LOCK="$A/.tick-step-dispatch_pending.lock"
GH_ENTERED="$fixture/gh-entered"
GH_RELEASE="$fixture/gh-release"
GH_CALLS="$fixture/gh-calls"
TICK_DISPATCH_SKIPS=()
AGED_PR_ADMISSION_FD="$fixture/admission"

fail() { printf 'dispatch-step-lock-window.test.sh: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*" >> "$LOG"; }
dispatch_pending_pass() { gh api /repos/example/repo/pulls; }
gh() {
  printf '%s\n' "$*" >> "$GH_CALLS"
  : > "$GH_ENTERED"
  if [[ "${LOCK_WINDOW_MODE:-sleep}" == ledger-free ]]; then
    [[ ! -d "$SCHED_LOCK" ]] || fail 'dispatch held the ledger lock during a GitHub call'
    return 0
  fi
  if [[ "${LOCK_WINDOW_MODE:-sleep}" == step-free ]]; then
    flock -n "$STEP_LOCK" true || fail 'tick-step path held the step lock during a GitHub call'
    return 0
  fi
  while [[ ! -e "$GH_RELEASE" ]]; do command sleep 0.01; done
}

dispatch_pid=''
cleanup() {
  : > "$GH_RELEASE"
  [[ "$dispatch_pid" =~ ^[1-9][0-9]*$ ]] && wait "$dispatch_pid" 2>/dev/null || :
}
trap cleanup EXIT

: > "$LOG"
: > "$GH_CALLS"
dispatch_pending true &
dispatch_pid=$!
for _ in $(seq 1 200); do [[ -e "$GH_ENTERED" ]] && break; command sleep 0.01; done
[[ -e "$GH_ENTERED" ]] || fail 'dispatch did not reach the sleeping gh stub'
flock -n "$STEP_LOCK" true || fail 'dispatch held the step lock during the gh call'

dispatch_pending true
grep -Fq 'tick-step skipped step=dispatch_pending' "$LOG" || fail 'a concurrent dispatch did not skip while the pass was active'
[[ "$(wc -l < "$GH_CALLS" | tr -d ' ')" == 1 ]] || fail 'a concurrent dispatch entered the active pass'
[[ "$(cat "$A/.tick-step-dispatch_pending-skips")" == 1 ]] || fail 'a concurrent dispatch skip was not counted'

: > "$GH_RELEASE"
wait "$dispatch_pid"
dispatch_pid=''
flock -n "$STEP_LOCK" true || fail 'dispatch left the step lock held after the gh call'

LOCK_WINDOW_MODE=step-free
: > "$GH_CALLS"
state_schema_ok() { return 0; }
tick_gh_calls_begin() { :; }
tick_roadmap_cache_begin() { :; }
existing_walk_fresh() { return 0; }
intake_census_prime() { gh api /repos/example/repo/pulls; }
existing_walked_load() { :; }
record_run_spend() { :; }
tick_step_dispatch_pending_skips_update() { :; }
phase() {
  [[ "${1:-}" == dispatch_pending ]] || fail "unexpected tick phase: ${1:-}"
  dispatch_pending
}
tick_step_lock_run dispatch_pending tick_step_execute dispatch_pending
[[ "$(wc -l < "$GH_CALLS" | tr -d ' ')" == 2 ]] || fail 'tick-step census and dispatch did not both use the GitHub stub'
flock -n "$STEP_LOCK" true || fail 'tick-step path left the step lock held after GitHub work'
flock -n "$A/.tick-step-dispatch_pending-pass.lock" true || fail 'tick-step path left the pass lease held after dispatch'

acquire_scheduler_lock || fail 'could not acquire the ledger lock for the dispatch pass'
LOCK_WINDOW_MODE=ledger-free dispatch_pending true
[[ "${SCHED_LOCK_HELD:-false}" == true && -d "$SCHED_LOCK" ]] || fail 'dispatch did not reacquire the ledger lock after GitHub work'
release_scheduler_lock
printf 'dispatch-step-lock-window.test.sh: pass\n'
