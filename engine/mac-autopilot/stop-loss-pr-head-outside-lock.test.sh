#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "$0")" && pwd -P)/test-env.sh"
trap 'rm -rf "$test_env_root"' EXIT

repo_root="$MAC_AUTOPILOT_ENV_ROOT"
HERE="$repo_root/engine/mac-autopilot"
source "$HERE/scheduler.d/lock-free-calls.sh"
source "$HERE/scheduler.d/stop-loss.sh"

jqf() { command jq "$@"; }
fail() { printf 'stop-loss-pr-head-outside-lock.test.sh: %s\n' "$*" >&2; exit 1; }
UNITS="$test_env_root/units.json"
HEAD_LOG="$test_env_root/head-calls.log"
OLD_SHA=1111111111111111111111111111111111111111
NEW_SHA=2222222222222222222222222222222222222222
MAIN_HEAD=3333333333333333333333333333333333333333
SCHEDULER_LOCK_YIELDED=false
SHA_RE='^[0-9a-f]{40}$'
say() { :; }
js() { command jq -Rn --arg v "$1" '$v'; }
hist() { printf '.history += [{"stage":%s,"result":%s}]' "$(js "$1")" "$(js "$2")"; }
unit_field() { jqf -r --arg id "$1" "([.units[] | select(.id==\$id) | ($2 // empty)][0] // empty)" "$UNITS"; }
set_unit() {
  jqf --arg id "$1" "(.units[] |= (if .id==\$id then ($2) else . end))" "$UNITS" > "$UNITS.tmp"
  mv "$UNITS.tmp" "$UNITS"
}
units_history_doc() { cat "$UNITS"; }
scheduler_lock_yield_between_units() { SCHEDULER_LOCK_YIELDED=false; }
phase_mark() { :; }
release_scheduler_lock() { SCHED_LOCK_HELD=false; }
reacquire_scheduler_lock_timed() { SCHED_LOCK_HELD=true; }
tick_pr_head() { printf '%s\n' "$NEW_SHA"; printf '%s\n' "$SCHED_LOCK_HELD" >> "$HEAD_LOG"; }

printf '%s\n' '{"units":[{"id":"issue-701","issue":701,"pr":701,"lane":"pr","stage":"parked","parked_from_stage":"repair-pending","parked_reason":"stop-loss same failure","stop_loss_park_head":"'"$OLD_SHA"'","history":[]}]}' > "$UNITS"
: > "$HEAD_LOG"
SCHED_LOCK_HELD=true
stop_loss_unpark_sweep
[[ -s "$HEAD_LOG" ]] || fail "the PR head was never read, so the sweep proved nothing"
grep -qx true "$HEAD_LOG" && fail "PR head read while the ledger lock was held"
[[ "$(unit_field issue-701 .stage)" == repair-pending ]] || fail "a changed PR head did not requeue the parked unit"
printf 'stop-loss-pr-head-outside-lock.test.sh: ok\n'
