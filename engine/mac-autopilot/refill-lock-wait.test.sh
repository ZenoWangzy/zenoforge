#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/refill-lock-wait"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
cp "$script_dir/config.template.json" "$fixture/supervisor/autopi/config.json"
printf '{"units":[]}\n' > "$fixture/supervisor/autopi/units.json"
printf '{"workers":[]}\n' > "$fixture/supervisor/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

state_schema_ok() { : > "$fixture/acquired"; return 0; }
tick_rest_usage_begin() { :; }
tick_rest_usage_summary() { :; }
harvest_station_fresh() { return 0; }
live_workers() { printf '0\n'; }
refill_dispatch_metrics() { printf 'free_slots=0 pending=0 skips=none\n'; }
git() { :; }
mkdir -p "${PAUSE_FILE%/*}"
: > "$PAUSE_FILE"
(
  acquire_scheduler_lock
  : > "$fixture/holder-ready"
  while [[ ! -e "$fixture/release-holder" ]]; do sleep 0.05; done
  release_scheduler_lock
) &
holder=$!
for _ in {1..100}; do [[ -e "$fixture/holder-ready" ]] && break; sleep 0.02; done
[[ -e "$fixture/holder-ready" ]] || { echo 'holder did not acquire scheduler lock' >&2; exit 1; }
: > "$A/.refill-stop"
(
  rc=0
  refill_tick || rc=$?
  printf '%s\n' "$rc" > "$fixture/refill-rc"
  release_scheduler_lock
) &
waiter=$!
queued=false
for _ in {1..250}; do
  if compgen -G "$SCHED_LOCK.q/*" >/dev/null; then queued=true; break; fi
  kill -0 "$waiter" 2>/dev/null || break
  sleep 0.02
done
[[ "$queued" != true ]] || sleep 1.2
: > "$fixture/release-holder"
wait "$holder"
wait "$waiter"
rc="$(cat "$fixture/refill-rc")"
[[ "$queued" == true && "$rc" == 0 && -e "$fixture/acquired" ]] || { echo "refill did not wait for the holder: queued=$queued rc=$rc" >&2; exit 1; }
[[ ! -e "$A/.refill-stop" ]] || { echo 'refill did not clear the stale stop marker after acquiring the lock' >&2; exit 1; }
grep -Eq 'refill scheduler lock wait ms=[1-9][0-9]* outcome=acquired' "$LOG" || { echo 'refill did not log its wait' >&2; exit 1; }
grep -Eq 'tick-phases kind=refill .*lock_wait=[1-9][0-9]*' "$LOG" || { echo 'refill phase summary omitted its initial wait' >&2; exit 1; }

rm -f "$fixture/acquired" "$fixture/holder-ready" "$fixture/release-holder"
(
  acquire_scheduler_lock
  : > "$fixture/holder-ready"
  while [[ ! -e "$fixture/release-holder" ]]; do sleep 0.05; done
  release_scheduler_lock
) &
holder=$!
for _ in {1..100}; do [[ -e "$fixture/holder-ready" ]] && break; sleep 0.02; done
[[ -e "$fixture/holder-ready" ]] || { echo 'holder did not acquire scheduler lock for timeout case' >&2; exit 1; }
rc=0
AUTOPI_REFILL_INITIAL_LOCK_WAIT_SECONDS=1 refill_tick || rc=$?
: > "$fixture/release-holder"
wait "$holder"
[[ "$rc" == 75 && ! -e "$fixture/acquired" ]] || { echo "refill did not stop at its bound: rc=$rc" >&2; exit 1; }
grep -Eq 'refill scheduler lock wait ms=[1-9][0-9]* outcome=busy' "$LOG" || { echo 'refill did not log the refused wait' >&2; exit 1; }
[[ -z "$(find "$SCHED_LOCK.q" -type f -print -quit)" ]] || { echo 'timed-out refill left a queue ticket' >&2; exit 1; }
echo 'refill-lock-wait.test.sh: all assertions passed'
