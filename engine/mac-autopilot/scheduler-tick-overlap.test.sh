#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/tick-overlap"
mkdir -p "$fixture/live" "$fixture/state/alerts" "$fixture/autopi-live"
cleanup() {
  touch "$fixture/release" "$fixture/old-release" 2>/dev/null || :
  local pid
  for pid in "${first:-}" "${second:-}" "${third:-}" "${old:-}" "${direct:-}"; do
    [[ -z "$pid" ]] || kill -TERM "$pid" 2>/dev/null || :
  done
  for pid in "${first:-}" "${second:-}" "${third:-}" "${old:-}" "${direct:-}"; do
    [[ -z "$pid" ]] || wait "$pid" 2>/dev/null || :
  done
  rm -rf -- "$1"
}
trap 'cleanup "$test_env_root"' EXIT
export TICK_FIXTURE="$fixture"
export TICK_GUARD_HELPER="$here/scheduler.d/tick-guard.sh"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/state" MAC_AUTOPILOT_ROOT="$(cd -- "$here/../.." && pwd -P)"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture"
cat > "$fixture/live/scheduler.sh" <<'SH'
HERE="$TICK_FIXTURE/live"
source "$TICK_GUARD_HELPER"
scheduler_full_tick_entry "$@"
if [[ "${1:-}" == --refill ]]; then printf 'refill\n' >> "$TICK_FIXTURE/started"; exit 0; fi
printf 'tick\n' >> "$TICK_FIXTURE/started"
printf '%s\n' "$BASHPID" > "$TICK_FIXTURE/live-pid"
if [[ -e "$TICK_FIXTURE/detach" ]]; then sleep 20 </dev/null >/dev/null 2>&1 & printf '%s\n' "$!" > "$TICK_FIXTURE/detached-pid"; fi
[[ ! -e "$TICK_FIXTURE/ignore-term" ]] || trap '' TERM
while [[ ! -e "$TICK_FIXTURE/release" ]]; do sleep 0.05; done
(sleep 2) </dev/null >/dev/null 2>&1 &
SH
AUTOPI_LOOP_LIBRARY_ONLY=true source "$here/loop.sh"
A="$fixture/state"
LIVE="$fixture/live"
run_tick & first=$!
for ((i=0; i<100; i++)); do [[ -s "$fixture/started" ]] && break; sleep 0.05; done
[[ -s "$fixture/started" ]] || { touch "$fixture/release"; wait "$first" || :; echo 'FAIL: first tick did not start' >&2; exit 1; }
bash "$LIVE/scheduler.sh" & second=$!
sleep 0.3
if kill -0 "$second" 2>/dev/null; then
  touch "$fixture/release"
  wait "$first" || :
  wait "$second" || :
  echo 'FAIL: overlapping full tick did not skip' >&2
  exit 1
fi
rc=0; wait "$second" || rc=$?
[[ "$rc" == 75 ]] || { touch "$fixture/release"; wait "$first" || :; echo "FAIL: overlapping tick returned $rc" >&2; exit 1; }
run_tick & third=$!
rc=0; wait "$third" || rc=$?
[[ "$rc" == 75 ]] || { touch "$fixture/release"; wait "$first" || :; echo "FAIL: overlapping loop tick returned $rc" >&2; exit 1; }
run_refill
touch "$fixture/release"
rc=0; wait "$first" || rc=$?
[[ "$rc" == 0 ]] || { echo "FAIL: first tick returned $rc" >&2; exit 1; }
rc=0; run_tick || rc=$?
[[ "$rc" == 0 ]] || { echo "FAIL: next tick returned $rc" >&2; exit 1; }
[[ "$(grep -c '^tick$' "$fixture/started")" == 2 && "$(grep -c '^refill$' "$fixture/started")" == 1 ]] \
  || { echo 'FAIL: full tick or refill was lost' >&2; exit 1; }
rm -f "$A/.full-tick-guard-version"
cat > "$fixture/autopi-live/scheduler.sh" <<'SH'
printf 'old\n' >> "$TICK_FIXTURE/started"
while [[ ! -e "$TICK_FIXTURE/old-release" ]]; do sleep 0.05; done
SH
bash "$fixture/autopi-live/scheduler.sh" & old=$!
for ((i=0; i<100; i++)); do grep -q '^old$' "$fixture/started" && break; sleep 0.05; done
rc=0; run_tick || rc=$?
touch "$fixture/old-release"; wait "$old"
[[ "$rc" == 75 ]] || { echo "FAIL: old full tick was not detected (rc=$rc)" >&2; exit 1; }
rm -f "$fixture/release"
bash "$LIVE/scheduler.sh" & direct=$!
for ((i=0; i<100; i++)); do [[ "$(grep -c '^tick$' "$fixture/started")" == 3 ]] && break; sleep 0.05; done
[[ "$(grep -c '^tick$' "$fixture/started")" == 3 ]] || { touch "$fixture/release"; wait "$direct" || :; echo 'FAIL: direct tick did not start' >&2; exit 1; }
term_started=$SECONDS
kill -TERM "$direct"
rc=0; wait "$direct" || rc=$?
[[ "$rc" == 143 ]] || { touch "$fixture/release"; echo "FAIL: direct tick termination returned $rc" >&2; exit 1; }
(( SECONDS - term_started < 5 )) || { touch "$fixture/release"; echo 'FAIL: a responsive tick took too long to terminate' >&2; exit 1; }
touch "$fixture/release"
rc=0; run_tick || rc=$?
[[ "$rc" == 0 ]] || { echo "FAIL: tick after termination returned $rc" >&2; exit 1; }
rc=0; MAC_AUTOPILOT_RUNTIME_DIR="$fixture/cold" bash "$LIVE/scheduler.sh" || rc=$?
[[ "$rc" == 0 ]] || { echo "FAIL: fresh runtime tick returned $rc" >&2; exit 1; }
[[ -f "$fixture/cold/.full-tick.lock" ]] || { echo 'FAIL: direct tick did not create its runtime' >&2; exit 1; }
rc=0; ( ulimit -n 32; MAC_AUTOPILOT_RUNTIME_DIR="$fixture/low-fd" bash "$LIVE/scheduler.sh" ) || rc=$?
[[ "$rc" == 0 ]] || { echo "FAIL: tick with a low descriptor limit returned $rc" >&2; exit 1; }
rm -f "$fixture/release"
touch "$fixture/ignore-term"
rc=0; timeout --foreground -k 1 1 bash "$LIVE/scheduler.sh" || rc=$?
[[ "$rc" == 124 || "$rc" == 137 ]] || { echo "FAIL: timed-out direct tick returned $rc" >&2; exit 1; }
rm -f "$fixture/ignore-term"
touch "$fixture/release"
rc=0; run_tick || rc=$?
[[ "$rc" == 0 ]] || { echo "FAIL: tick after forced termination returned $rc" >&2; exit 1; }
rm -f "$fixture/release" "$fixture/live-pid"
touch "$fixture/ignore-term" "$fixture/detach"
bash "$LIVE/scheduler.sh" & direct=$!
for ((i=0; i<100; i++)); do [[ -s "$fixture/live-pid" ]] && break; sleep 0.05; done
[[ -s "$fixture/live-pid" ]] || { echo 'FAIL: tick for SIGKILL did not start' >&2; exit 1; }
worker_pid="$(cat "$fixture/live-pid")"
detached_pid="$(cat "$fixture/detached-pid")"
kill -KILL "$direct"
wait "$direct" 2>/dev/null || :
for ((i=0; i<100; i++)); do
  [[ -r "/proc/$worker_pid/stat" ]] || break
  IFS= read -r worker_stat < "/proc/$worker_pid/stat" || break
  worker_state="${worker_stat##*) }"; [[ "${worker_state%% *}" != Z ]] || break
  sleep 0.05
done
if [[ -r "/proc/$worker_pid/stat" ]] && IFS= read -r worker_stat < "/proc/$worker_pid/stat"; then
  worker_state="${worker_stat##*) }"
  [[ "${worker_state%% *}" == Z ]] || { echo 'FAIL: tick survived a killed guard' >&2; exit 1; }
fi
rm -f "$fixture/ignore-term"
touch "$fixture/release"
rc=0; run_tick || rc=$?
[[ "$rc" == 0 ]] || { echo "FAIL: detached child retained the lock after SIGKILL (rc=$rc)" >&2; exit 1; }
kill -0 "$detached_pid" 2>/dev/null || { echo 'FAIL: detached child did not survive the tick' >&2; exit 1; }
kill -TERM "$detached_pid" 2>/dev/null || :
printf 'PASS: overlapping ticks skip, refill runs, and detached children do not retain the tick lock\n'
