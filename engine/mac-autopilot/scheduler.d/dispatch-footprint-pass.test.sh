#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/dispatch-footprint-pass"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8' "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
WORKERS="$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
NOW_EPOCH="$(date +%s)"
SCHED_LOCK_HELD=true
DRY_RUN=0
fail() { echo "dispatch-footprint-pass.test.sh: $*" >&2; exit 1; }

old_wait="$(date -u -d "@$((NOW_EPOCH - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
jq -n --arg at "$old_wait" '{units:([{id:"owner",stage:"implement",footprint:["src/shared"]}]
  + [range(0;30) as $i | {id:("waiter-" + ($i|tostring)),stage:"implement-pending",task:"fixture",branch:"agent/fixture",
    lane:"pr",history:[],footprint:["src/shared"],footprint_wait_owner:"owner",footprint_wait_since:$at}])}' > "$UNITS"
printf '%s\n' '{"workers":[{"pid":100001,"unit":"owner","type":"implement"}]}' > "$WORKERS"

eval "real_jqf() $(declare -f jqf | tail -n +2)"
eval "real_footprint_room() $(declare -f footprint_room | tail -n +2)"
FOOTPRINT_PROCESSES="$fixture/footprint-processes"
FOOTPRINT_CALLS="$fixture/footprint-calls"
FOOTPRINT_SNAPSHOTS="$fixture/footprint-snapshots"
: > "$FOOTPRINT_PROCESSES"; : > "$FOOTPRINT_CALLS"; : > "$FOOTPRINT_SNAPSHOTS"; : > "$LOG"
jqf() {
  [[ "${MEASURE_FOOTPRINT:-false}" != true ]] || printf 'jq\n' >> "$FOOTPRINT_PROCESSES"
  [[ " $* " != *" --slurpfile workers $WORKERS "* ]] || printf 'snapshot\n' >> "$FOOTPRINT_SNAPSHOTS"
  real_jqf "$@"
}
dispatch_order() { jqf -c '.units[] | select(.stage == "implement-pending")' "$UNITS"; }
priority_admission_has_room() { return 0; }
higher_priority_waiting() { return 1; }
unit_dispatch_priority() { printf 'normal\n'; }
dispatch_walk_full() { return 1; }
token_spend_gate() { return 0; }
ticket_budget_reason() { :; }
loop_rounds() { printf '0\n'; }
park_if_body_blocked() { return 1; }
footprint_room() {
  local MEASURE_FOOTPRINT=true
  printf 'check\n' >> "$FOOTPRINT_CALLS"
  real_footprint_room "$@"
}
dispatch_if_room() { fail 'a held unit started'; }
alive() { return 0; }
SCHEDULER_AGENT_LIB="$fixture/inbox.sh"
printf '%s\n' 'supervisor_inbox_append_once() { :; }' > "$SCHEDULER_AGENT_LIB"

started=$SECONDS
dispatch_pending true
elapsed=$((SECONDS - started))
[[ "$(wc -l < "$FOOTPRINT_CALLS")" == 30 ]] || fail "did not check all 30 waiters"
[[ ! -s "$FOOTPRINT_PROCESSES" ]] || fail "a cached footprint check spawned jq for each waiter"
[[ "$(wc -l < "$FOOTPRINT_SNAPSHOTS")" == 1 ]] || fail 'the footprint snapshot was read more than once'
(( elapsed < 30 )) || fail "30 held units took ${elapsed}s"
grep -Fq 'footprint-convoy owner=owner' "$LOG" || fail 'the aged convoy was not reported'
[[ "$(grep -c 'dispatch detail pass_live_census_secs=' "$LOG")" == 1 ]] || fail 'the live-worker census was not logged once per pass'
[[ "$(grep -c 'dispatch detail live_workers unit=' "$LOG")" == 0 ]] || fail 'the live-worker census was logged per unit'
for detail in footprint_check room_footprint; do
  [[ "$(grep -c "dispatch detail $detail unit=waiter-" "$LOG")" == 30 ]] \
    || fail "missing per-unit $detail timing"
  [[ "$(grep "dispatch detail $detail unit=waiter-" "$LOG" | sed -n 's/.* secs=\([0-9]*s\).*/\1/p' | sort -u | wc -l)" == 1 ]] \
    || fail "$detail did not reuse the pass timing"
done

(
  TICK_DISPATCH_PENDING_ACTIVE=true TICK_FOOTPRINT_WAIT_CACHE_VALID=false TICK_FOOTPRINT_WAIT_CACHE_SECS=0
  TICK_FOOTPRINT_CAP='' TICK_FOOTPRINT_DEFER=true TICK_FOOTPRINT_PREFLIGHT_STATUS=ready TICK_FOOTPRINT_CONFLICT_VALID=true TICK_FOOTPRINT_MUTEX_ENABLED=true
  declare -A TICK_FOOTPRINT_WAIT_CACHE=() TICK_FOOTPRINT_WAIT_EPOCH=() TICK_FOOTPRINT_WAIT_STAGE=()
  declare -A TICK_FOOTPRINT_PREFLIGHT_CONFLICT=([waiter-0]=owner) TICK_FOOTPRINT_DEFERRED=() TICK_FOOTPRINT_DEFER_DETAIL=()
  declare -a TICK_FOOTPRINT_WAIT_IDS=()
  footprint_waiters_revalidate || fail 'could not load the waiter snapshot for a full pass'
  : > "$FOOTPRINT_PROCESSES"
  if footprint_room waiter-0 '{"id":"waiter-0","stage":"implement-pending","footprint_wait_owner":"owner"}' false; then
    fail 'a cached conflict was admitted on the first walk'
  fi
  [[ ! -s "$FOOTPRINT_PROCESSES" ]] || fail 'a full-pass footprint cache hit spawned jq'
  [[ "${TICK_FOOTPRINT_DEFERRED[waiter-0]:-}" == owner ]] || fail 'a full-pass cache hit did not preserve the deferred walk'
  TICK_FOOTPRINT_CACHE[clear-0]='["src/clear"]'
  : > "$FOOTPRINT_PROCESSES"
  footprint_room clear-0 '{"id":"clear-0","stage":"implement-pending"}' false || fail 'a cached clear footprint was refused'
  [[ ! -s "$FOOTPRINT_PROCESSES" ]] || fail 'a cached clear footprint spawned jq'
  CFG="$(jq '.footprint_mutex.enabled=false' <<<"$CFG")"; TICK_FOOTPRINT_MUTEX_ENABLED=false
  unset 'TICK_FOOTPRINT_DEFERRED[waiter-0]'
  footprint_room waiter-0 '{"id":"waiter-0","stage":"implement-pending"}' false || fail 'the disabled footprint gate still held a cached conflict'
  [[ -z "${TICK_FOOTPRINT_DEFERRED[waiter-0]:-}" ]] || fail 'the disabled footprint gate deferred a cached conflict'
)

jq '{units:[.units[] | select(.id == "owner" or .id == "waiter-0")]}' "$UNITS" > "$fixture/next-units"
mv "$fixture/next-units" "$UNITS"
(
  TICK_DISPATCH_PENDING_ACTIVE=true TICK_FOOTPRINT_WAIT_CACHE_VALID=false TICK_FOOTPRINT_WAIT_CACHE_SECS=0
  declare -A TICK_FOOTPRINT_WAIT_CACHE=() TICK_FOOTPRINT_WAIT_EPOCH=() TICK_FOOTPRINT_WAIT_STAGE=()
  declare -a TICK_FOOTPRINT_WAIT_IDS=()
  footprint_waiters_revalidate || fail 'could not load the waiter snapshot'
  [[ "$TICK_FOOTPRINT_WAIT_CACHE_VALID" == true ]] || fail 'the waiter snapshot was not cached'
  set_unit owner '.stage="merged"' || fail 'could not release the owner'
  [[ "$TICK_FOOTPRINT_WAIT_CACHE_VALID" == false ]] || fail 'an owner transition left a stale waiter snapshot'
  footprint_waiters_revalidate || fail 'could not revalidate after owner release'
  jq -e '.units[] | select(.id == "waiter-0") | has("footprint_wait_owner") | not' "$UNITS" >/dev/null \
    || fail 'a released owner still held the waiter'
)

printf 'dispatch-footprint-pass.test.sh: 30 held units in %ss\n' "$elapsed"
