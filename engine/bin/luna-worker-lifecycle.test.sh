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
mkdir -p "$state_root" "$fixture/out"
tmpdir_record="$fixture/tmpdir.path"
(
  luna_worker_tmpdir_create "$state_root" worker-key "$BASHPID" "$fixture/out"
  [[ "$TMPDIR" == "$state_root/tmp/"* ]] || fail "TMPDIR is outside state root: $TMPDIR"
  [[ "$(bash -c 'printf %s "$TMPDIR"')" == "$TMPDIR" ]] || fail 'TMPDIR was not exported to the worker'
  [[ "$ZF_WORKER_KEEP_SCOPE_FILE" == "$fixture/out/keep-scope" ]] || fail 'worker opt-out path was not exported'
  [[ "$(bash -c 'printf %s "$ZF_WORKER_KEEP_SCOPE_FILE"')" == "$ZF_WORKER_KEEP_SCOPE_FILE" ]] || fail 'worker opt-out path was not exported to the worker'
  [[ -d "$TMPDIR" ]] || fail 'TMPDIR was not created'
  printf '%s\n' "$TMPDIR" > "$tmpdir_record"
  trap luna_worker_tmpdir_remove EXIT
)
worker_tmpdir="$(cat "$tmpdir_record")"
[[ ! -e "$worker_tmpdir" ]] || fail 'worker TMPDIR survived wrapper exit'
printf 'PASS worker TMPDIR lives under state root and is removed at exit\n'

cgroup_root="$fixture/cgroups"
engine_dir="$fixture/engine"
worker_stop="$engine_dir/bin/worker-stop"
sleep_log="$fixture/sleeps"
stop_calls="$fixture/stop-calls"
mkdir -p "$engine_dir/bin" "$cgroup_root"
export ZF_CGROUP_ROOT="$cgroup_root" STOP_CALLS="$stop_calls"
systemctl() {
  [[ "$1" == show && "$2" == -p && "$3" == ControlGroup && "$4" == --value ]] || fail "unexpected systemctl call: $*"
  printf '%s\n' "$TEST_CONTROL_GROUP"
}
sleep() { printf '%s\n' "$1" >> "$SLEEP_LOG"; }
export -f systemctl sleep
export SLEEP_LOG="$sleep_log"
cat > "$worker_stop" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$1" >> "$STOP_CALLS"
[[ "$1" == "$EXPECTED_KEY" && "$2" == "$EXPECTED_SCOPE" ]]
: > "$SCOPE_CGROUP/cgroup.procs"
printf '0\n' > "$SCOPE_CGROUP/memory.current"
SH
chmod +x "$worker_stop"

key=ended-worker
unit="luna-$key-123.scope"
TEST_CONTROL_GROUP="/test.slice/$unit"
SCOPE_CGROUP="$cgroup_root$TEST_CONTROL_GROUP"
EXPECTED_KEY="$key"
EXPECTED_SCOPE="$unit"
export TEST_CONTROL_GROUP SCOPE_CGROUP EXPECTED_KEY EXPECTED_SCOPE
mkdir -p "$SCOPE_CGROUP" "$fixture/out"
printf '%s\n' "$BASHPID" > "$SCOPE_CGROUP/cgroup.procs"
printf '4096\n' > "$SCOPE_CGROUP/memory.current"
unset ZF_WORKER_SCOPE_END_GRACE_SECONDS
luna_worker_scope_end_cleanup "$key" "$unit" "$fixture/out" "$engine_dir"
[[ "$(wc -l < "$sleep_log")" == 120 ]] || fail 'default scope grace was not 120 seconds'
[[ "$(cat "$stop_calls")" == "$key" ]] || fail 'existing worker-stop path did not receive the ended worker key'
[[ ! -s "$SCOPE_CGROUP/cgroup.procs" ]] || fail 'leftover worker process survived scope stop'
[[ "$(cat "$SCOPE_CGROUP/memory.current")" == 0 ]] || fail 'scope memory was not freed'
grep -Fxq "WORKER-END key=$key processes=1 memory_freed_bytes=4096 stop_rc=0 scope_kept=0" "$fixture/out/stderr.log" || fail 'worker end log omitted the key, process count, or freed memory'
printf 'PASS ended scope waits 120 seconds, uses worker-stop, and logs process count and freed memory\n'

key=waiter-worker
unit="luna-$key-456.scope"
TEST_CONTROL_GROUP="/test.slice/$unit"
SCOPE_CGROUP="$cgroup_root$TEST_CONTROL_GROUP"
EXPECTED_KEY="$key"
EXPECTED_SCOPE="$unit"
out="$fixture/waiter-out"
mkdir -p "$SCOPE_CGROUP" "$out"
printf '%s\n' "$BASHPID" > "$SCOPE_CGROUP/cgroup.procs"
printf '8192\n' > "$SCOPE_CGROUP/memory.current"
: > "$out/keep-scope"
luna_worker_scope_end_cleanup "$key" "$unit" "$out" "$engine_dir"
kill -0 "$BASHPID" 2>/dev/null || fail 'opted-out waiter did not survive'
[[ "$(cat "$SCOPE_CGROUP/cgroup.procs")" == "$BASHPID" ]] || fail 'opted-out scope was changed'
[[ "$(wc -l < "$stop_calls")" == 1 ]] || fail 'opted-out worker-stop path was called'
[[ -e "$out/keep-scope" ]] || fail 'opt-out marker did not remain available'
grep -Fxq "WORKER-END key=$key processes=1 memory_freed_bytes=0 stop_rc=0 scope_kept=1" "$out/stderr.log" || fail 'opted-out worker end log omitted the kept scope'
printf 'PASS opted-out detached waiter survives and is reported\n'
