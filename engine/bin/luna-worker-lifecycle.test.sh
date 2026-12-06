#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$engine/bin/luna-worker-lifecycle.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
python3 - "$engine/bin/worker-remote.py" <<'PY'
import importlib.util
from pathlib import Path
import sys

source = Path(sys.argv[1]).resolve()
spec = importlib.util.spec_from_file_location("worker_remote", source)
remote = importlib.util.module_from_spec(spec)
spec.loader.exec_module(remote)
required = {"bin/luna-worker-lifecycle.sh", "bin/worker-stop"}
assert required <= set(remote.RUNTIME_FILES), "remote runtime bundle omits worker lifecycle files"
assert all((source.parent.parent / name).is_file() for name in required)
PY

fixture="$test_env_root/luna-worker-lifecycle"
state_root="$fixture/state"
mkdir -p "$state_root" "$state_root/luna"
export WORKER_SCRATCH_ROOT="$state_root"

ACTIVE_SWEEP_SCOPE=""
EXPECTED_SCOPE=""
TEST_CONTROL_GROUP=""
SCOPE_CGROUP=""
STOP_CALLS="$fixture/stop-calls"
systemctl() {
  if [[ "$1" == --user && "$2" == show && "$3" == -p && "$4" == ControlGroup && "$5" == --value ]]; then
    [[ "$6" == "$EXPECTED_SCOPE" ]] || return 92
    printf '%s\n' "$TEST_CONTROL_GROUP"
  elif [[ "$1" == --user && "$2" == is-active && "$3" == --quiet ]]; then
    [[ -n "$ACTIVE_SWEEP_SCOPE" && "$4" == "$ACTIVE_SWEEP_SCOPE" ]]
  elif [[ "$1" == --user && "$2" == stop ]]; then
    printf '%s\n' "$3" >> "$STOP_CALLS"
    [[ "$3" == "$EXPECTED_SCOPE" ]] || return 93
    : > "$SCOPE_CGROUP/cgroup.procs"
    printf '0\n' > "$SCOPE_CGROUP/memory.current"
  else
    printf 'unexpected systemctl call: %s\n' "$*" >&2
    return 94
  fi
}
export -f systemctl
export ACTIVE_SWEEP_SCOPE EXPECTED_SCOPE TEST_CONTROL_GROUP SCOPE_CGROUP STOP_CALLS

tmpdir_record="$fixture/tmpdir.path"
(
  out="$state_root/luna/tmpdir-worker"
  mkdir -p "$out"
  luna_worker_tmpdir_create "$state_root" worker-key "$BASHPID" "$out"
  [[ "$TMPDIR" == "$state_root/tmp/"* ]] || fail "TMPDIR is outside state root: $TMPDIR"
  [[ "$(bash -c 'printf %s "$TMPDIR"')" == "$TMPDIR" ]] || fail 'TMPDIR was not exported to the worker'
  [[ "$ZF_WORKER_KEEP_SCOPE_FILE" == "$TMPDIR/keep-scope" ]] || fail 'worker opt-out path is not per-run'
  [[ "$(bash -c 'printf %s "$ZF_WORKER_KEEP_SCOPE_FILE"')" == "$ZF_WORKER_KEEP_SCOPE_FILE" ]] || fail 'worker opt-out path was not exported'
  [[ -d "$TMPDIR" ]] || fail 'TMPDIR was not created'
  printf '%s\n' "$TMPDIR" > "$tmpdir_record"
  trap luna_worker_tmpdir_remove EXIT
)
worker_tmpdir="$(cat "$tmpdir_record")"
[[ ! -e "$worker_tmpdir" ]] || fail 'worker TMPDIR survived wrapper exit'
printf 'PASS worker TMPDIR is under state root and is removed at exit\n'

signal_record="$fixture/signal-tmpdir.path"
(
  out="$state_root/luna/signal-worker"
  mkdir -p "$out"
  luna_worker_tmpdir_create "$state_root" signal-worker "$BASHPID" "$out"
  trap luna_worker_tmpdir_remove EXIT
  luna_worker_install_signal_traps
  [[ "$(trap -p TERM INT HUP | wc -l)" == 3 ]] || fail 'TERM, INT and HUP traps were not installed'
  printf '%s\n' "$TMPDIR" > "$signal_record"
  while :; do /bin/sleep 1; done
) &
signal_wrapper=$!
for _ in {1..100}; do [[ -s "$signal_record" ]] && break; /bin/sleep 0.01; done
[[ -s "$signal_record" ]] || fail 'signal test wrapper did not start'
signal_tmpdir="$(cat "$signal_record")"
kill -TERM "$signal_wrapper"
signal_rc=0; wait "$signal_wrapper" || signal_rc=$?
[[ "$signal_rc" == 143 ]] || fail "TERM wrapper exit was $signal_rc, expected 143"
[[ ! -e "$signal_tmpdir" ]] || fail 'TERM left the worker TMPDIR behind'
printf 'PASS early signal traps remove the worker TMPDIR\n'

( : ) & dead_pid=$!
wait "$dead_pid"
orphan_dir="$state_root/tmp/luna-sweep-$dead_pid.orphan"
active_dir="$state_root/tmp/luna-kept-$dead_pid.active"
inactive_dir="$state_root/tmp/luna-ended-$dead_pid.inactive"
mkdir -p "$orphan_dir" "$active_dir" "$inactive_dir"
: > "$active_dir/keep-scope"
printf 'luna-race-key-202.scope\n' > "$active_dir/scope"
: > "$inactive_dir/keep-scope"
printf 'luna-ended-key-303.scope\n' > "$inactive_dir/scope"
ACTIVE_SWEEP_SCOPE=luna-race-key-202.scope
export ACTIVE_SWEEP_SCOPE
luna_worker_tmpdir_sweep "$state_root/tmp"
[[ ! -e "$orphan_dir" ]] || fail 'stale sweep kept an unowned temp directory'
[[ -d "$active_dir" ]] || fail 'stale sweep removed a live kept scope temp directory'
[[ ! -e "$inactive_dir" ]] || fail 'stale sweep kept a temp directory after its scope ended'
printf 'PASS stale sweep removes dead-owner temp directories and preserves an active kept scope\n'

cgroup_root="$fixture/cgroups"
sleep_log="$fixture/sleeps"
stop_calls="$fixture/stop-calls"
mkdir -p "$cgroup_root"
export ZF_CGROUP_ROOT="$cgroup_root" STOP_CALLS="$stop_calls"
SLEEP_LOG="$sleep_log"
sleep() { printf '%s\n' "$1" >> "$SLEEP_LOG"; }
export -f sleep
export SLEEP_LOG

key=rerun-key
out="$state_root/luna/$key"
unit="luna-$key-101.scope"
other_unit="luna-$key-202.scope"
TEST_CONTROL_GROUP="/test.slice/$unit"
SCOPE_CGROUP="$cgroup_root$TEST_CONTROL_GROUP"
other_cgroup="$cgroup_root/test.slice/$other_unit"
EXPECTED_SCOPE="$unit"
ACTIVE_SWEEP_SCOPE="$other_unit"
export TEST_CONTROL_GROUP SCOPE_CGROUP EXPECTED_SCOPE ACTIVE_SWEEP_SCOPE
mkdir -p "$out" "$SCOPE_CGROUP" "$other_cgroup"
: > "$out/events.jsonl"
sentinel="$fixture/run-b-wrapper.log"
setsid bash -c 'while :; do printf x >> "$1"; /bin/sleep 0.05; done' _ "$sentinel" &
run_b_pid=$!
printf '%s\n' "$run_b_pid" > "$out/wrapper.pid"
printf '%s\n' "$run_b_pid" > "$other_cgroup/cgroup.procs"
printf '2048\n' > "$other_cgroup/memory.current"
printf '%s\n' "$BASHPID" > "$SCOPE_CGROUP/cgroup.procs"
printf '4096\n' > "$SCOPE_CGROUP/memory.current"
unset ZF_WORKER_SCOPE_END_GRACE_SECONDS
luna_worker_scope_end_cleanup "$key" "$unit" "$out" "$engine"
[[ "$(wc -l < "$sleep_log")" == 120 ]] || fail 'default scope grace was not 120 seconds'
[[ "$(cat "$stop_calls")" == "$unit" ]] || fail 'end reap did not stop only its own scope'
[[ ! -s "$SCOPE_CGROUP/cgroup.procs" ]] || fail 'ended worker process survived scope stop'
[[ "$(cat "$SCOPE_CGROUP/memory.current")" == 0 ]] || fail 'scope memory was not freed'
before="$(wc -c < "$sentinel")"
/bin/sleep 0.2
after="$(wc -c < "$sentinel")"
[[ "$after" -gt "$before" ]] || fail 'same-key relaunch wrapper group did not survive the old run reap'
[[ "$(cat "$other_cgroup/cgroup.procs")" == "$run_b_pid" ]] || fail 'same-key relaunch scope was changed'
systemctl --user is-active --quiet "$other_unit" || fail 'same-key relaunch scope was stopped'
grep -Fxq "WORKER-END key=$key processes_stopped=1 memory_freed_bytes=4096 stop_rc=0 scope_kept=0" "$out/stderr.log" || fail 'worker end log omitted the key, stopped process count, or freed memory'
kill -- "-$run_b_pid" 2>/dev/null || kill "$run_b_pid" 2>/dev/null || true
wait "$run_b_pid" 2>/dev/null || true
printf 'PASS old run reap stops only its own scope after 120 seconds and logs freed memory\n'

key=waiter-worker
unit="luna-$key-456.scope"
out="$state_root/luna/$key"
TEST_CONTROL_GROUP="/test.slice/$unit"
SCOPE_CGROUP="$cgroup_root$TEST_CONTROL_GROUP"
EXPECTED_SCOPE="$unit"
ACTIVE_SWEEP_SCOPE="$unit"
export TEST_CONTROL_GROUP SCOPE_CGROUP EXPECTED_SCOPE ACTIVE_SWEEP_SCOPE
mkdir -p "$out" "$SCOPE_CGROUP"
: > "$out/events.jsonl"
: > "$stop_calls"
waiter_record="$fixture/waiter.path"
waiter_pid_record="$fixture/waiter.pid"
(
  luna_worker_tmpdir_create "$state_root" "$key" "$BASHPID" "$out"
  trap luna_worker_tmpdir_remove EXIT
  printf '%s\n' "$unit" > "$TMPDIR/scope"
  touch "$ZF_WORKER_KEEP_SCOPE_FILE"
  setsid /bin/sleep 60 & waiter_pid=$!
  printf '%s\n' "$waiter_pid" > "$SCOPE_CGROUP/cgroup.procs"
  printf '%s\n' "$waiter_pid" > "$waiter_pid_record"
  printf '8192\n' > "$SCOPE_CGROUP/memory.current"
  printf '%s\n' "$TMPDIR" > "$waiter_record"
  luna_worker_scope_end_cleanup "$key" "$unit" "$out" "$engine"
  kill -0 "$waiter_pid" 2>/dev/null || fail 'opted-out waiter did not survive worker end'
)
waiter_tmpdir="$(cat "$waiter_record")"
waiter_pid="$(cat "$waiter_pid_record")"
[[ -d "$waiter_tmpdir" ]] || fail 'kept worker TMPDIR was removed with its wrapper'
[[ -z "$(cat "$stop_calls")" ]] || fail 'opted-out worker scope was stopped'
[[ "$(cat "$SCOPE_CGROUP/cgroup.procs")" == "$waiter_pid" ]] || fail 'opted-out waiter scope was changed'
kill -0 "$waiter_pid" 2>/dev/null || fail 'opted-out waiter did not survive wrapper exit'
grep -Fxq 'WORKER-END key=waiter-worker processes_stopped=0 memory_freed_bytes=0 stop_rc=0 scope_kept=1' "$out/stderr.log" || fail 'opted-out waiter was not reported'
luna_worker_tmpdir_sweep "$state_root/tmp"
[[ -d "$waiter_tmpdir" ]] || fail 'stale sweep removed the active kept waiter TMPDIR'
ACTIVE_SWEEP_SCOPE=""
export ACTIVE_SWEEP_SCOPE
kill "$waiter_pid" 2>/dev/null || true
luna_worker_tmpdir_sweep "$state_root/tmp"
[[ ! -e "$waiter_tmpdir" ]] || fail 'stale sweep did not remove the kept TMPDIR after its scope ended'
printf 'PASS opted-out waiter and TMPDIR survive until scope end, then stale sweep removes TMPDIR\n'
