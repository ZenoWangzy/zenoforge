#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$engine/bin/luna-worker-lifecycle.sh"
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
python3 - "$engine/bin/agent-sandbox-run" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile

script = Path(sys.argv[1])
with tempfile.TemporaryDirectory() as directory:
    marker = Path(directory) / "started"
    env = os.environ | {"ZF_WORKER_STARTED_FILE": str(marker)}
    result = subprocess.run(
        [str(script), "codex", "read", directory, str(Path(directory) / "last.md"), "--", "/bin/true"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stderr
    assert marker.is_file(), "agent sandbox did not record backend start"
print("PASS agent sandbox records a backend start after validation")
PY
python3 - "$engine/bin/worker-remote.py" <<'PY'
import importlib.util
from pathlib import Path
import sys

source = Path(sys.argv[1]).resolve()
spec = importlib.util.spec_from_file_location("worker_remote", source)
remote = importlib.util.module_from_spec(spec)
spec.loader.exec_module(remote)
required = {"bin/luna-worker-lifecycle.sh", "bin/worker-stop", "bin/worker-events.py"}
assert required <= set(remote.RUNTIME_FILES), "remote runtime bundle omits worker lifecycle files"
assert all((source.parent.parent / name).is_file() for name in required)
luna_source = (source.parent / "luna").read_text()
assert 'env ZF_WORKER_STARTED_FILE="$out/started" python3 "$engine_bin_dir/worker-events.py" --' in luna_source
zc_source = (source.parent / "zc").read_text()
assert 'env ZF_WORKER_STARTED_FILE="$out/started" python3 "$B/worker-events.py" --' in zc_source, "zc does not timestamp its event output"
PY

python3 - "$engine/bin/worker-events.py" <<'PY'
import json
from pathlib import Path
import re
import subprocess
import sys

script = Path(sys.argv[1])
source = '\n'.join((
    '{"type":"item.completed","ts":"not-a-utc-timestamp","item":{"type":"command_execution","command":"printf ok","exit_code":0}}',
    '{"type":"turn.completed","turn_id":"turn-1"}',
    '',
))
result = subprocess.run([sys.executable, str(script)], input=source, text=True, capture_output=True, check=True)
events = [json.loads(line) for line in result.stdout.splitlines()]
assert len(events) == 2
assert events[0]["type"] == "item.completed"
assert events[0]["item"] == {"type": "command_execution", "command": "printf ok", "exit_code": 0}
assert events[1]["type"] == "turn.completed" and events[1]["turn_id"] == "turn-1"
assert all(set(event) >= {"type", "ts"} for event in events)
assert all(re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z", event["ts"]) for event in events)
assert all(set(event) == {"type", "item", "ts"} if "item" in event else set(event) == {"type", "turn_id", "ts"} for event in events)
command_result = subprocess.run(
    [sys.executable, str(script), "--", sys.executable, "-c", "import json,sys; print(json.dumps({'type':'turn.completed'})); sys.exit(23)"],
    text=True,
    capture_output=True,
)
assert command_result.returncode == 23, "worker event wrapper did not preserve backend rc"
wrapped_event = json.loads(command_result.stdout)
assert wrapped_event["type"] == "turn.completed" and re.fullmatch(
    r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z", wrapped_event["ts"]
)
noisy_backend = subprocess.run(
    [
        sys.executable,
        str(script),
        "--",
        sys.executable,
        "-c",
        "import json,sys; print(json.dumps({'type':'turn.started'})); print(); print('backend notice'); print(json.dumps({'type':'turn.completed'})); sys.exit(19)",
    ],
    text=True,
    capture_output=True,
)
assert noisy_backend.returncode == 19, noisy_backend.stderr
noisy_lines = noisy_backend.stdout.splitlines()
assert len(noisy_lines) == 2 and all(line.startswith('{') for line in noisy_lines), noisy_backend.stdout
noisy_events = [json.loads(line) for line in noisy_lines]
assert [event["type"] for event in noisy_events] == ["turn.started", "turn.completed"]
assert all(re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z", event["ts"]) for event in noisy_events)
assert noisy_backend.stderr == "worker-events: non-JSON line: backend notice\n", noisy_backend.stderr
stdin_result = subprocess.run(
    [sys.executable, str(script)],
    input="\n".join((
        '{"type":"turn.started"}',
        "",
        "backend notice",
        "[1,2]",
        '{"type":"turn.completed"}',
        "",
    )),
    text=True,
    capture_output=True,
)
assert stdin_result.returncode == 0, stdin_result.stderr
stdin_lines = stdin_result.stdout.splitlines()
assert len(stdin_lines) == 2 and all(line.startswith("{") for line in stdin_lines), stdin_result.stdout
stdin_events = [json.loads(line) for line in stdin_lines]
assert [event["type"] for event in stdin_events] == ["turn.started", "turn.completed"]
assert all(re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z", event["ts"]) for event in stdin_events)
assert stdin_result.stderr == (
    "worker-events: non-JSON line: backend notice\n"
    "worker-events: non-JSON line: [1,2]\n"
), stdin_result.stderr
print("PASS worker event wrapper adds UTC timestamps without changing Codex fields")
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
ACTIVE_SWEEP_SCOPES_FILE=""
systemctl() {
  if [[ "$1" == --user && "$2" == show && "$3" == -p && "$4" == ControlGroup && "$5" == --value ]]; then
    [[ "$6" == "$EXPECTED_SCOPE" ]] || return 92
    printf '%s\n' "$TEST_CONTROL_GROUP"
  elif [[ "$1" == --user && "$2" == is-active && "$3" == --quiet ]]; then
    if [[ -n "$ACTIVE_SWEEP_SCOPE" && "$4" == "$ACTIVE_SWEEP_SCOPE" ]] \
      || { [[ -n "${ACTIVE_SWEEP_SCOPES_FILE:-}" ]] && grep -Fxq "$4" "$ACTIVE_SWEEP_SCOPES_FILE"; }; then
      if [[ -f "$STOP_CALLS" ]] && grep -Fxq "$4" "$STOP_CALLS"; then return 1; fi
      return 0
    fi
    return 1
  elif [[ "$1" == --user && "$2" == stop ]]; then
    printf '%s\n' "$3" >> "$STOP_CALLS"
    [[ -z "$EXPECTED_SCOPE" || "$3" == "$EXPECTED_SCOPE" ]] || return 93
    : > "$SCOPE_CGROUP/cgroup.procs"
    printf '0\n' > "$SCOPE_CGROUP/memory.current"
  else
    printf 'unexpected systemctl call: %s\n' "$*" >&2
    return 94
  fi
}
export -f systemctl
export ACTIVE_SWEEP_SCOPE EXPECTED_SCOPE TEST_CONTROL_GROUP SCOPE_CGROUP STOP_CALLS ACTIVE_SWEEP_SCOPES_FILE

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
reap_dir="$state_root/tmp/luna-sweep-active-$dead_pid.stale"
mkdir -p "$orphan_dir" "$active_dir" "$inactive_dir" "$reap_dir"
: > "$active_dir/keep-scope"
printf 'luna-kept-202.scope\n' > "$active_dir/scope"
: > "$inactive_dir/keep-scope"
printf 'luna-ended-303.scope\n' > "$inactive_dir/scope"
reap_key=sweep-active
reap_scope="luna-$reap_key-$dead_pid.scope"
reap_worker_dir="$state_root/luna/$reap_key"
reap_cgroup="$fixture/sweep-cgroup"
mkdir -p "$reap_worker_dir/runs/$dead_pid" "$reap_cgroup"
printf '%s\n' "$reap_key" > "$reap_dir/key"
printf '%s\n' "$reap_scope" > "$reap_dir/scope"
printf '%s\n' "$dead_pid" > "$reap_cgroup/cgroup.procs"
printf '16384\n' > "$reap_cgroup/memory.current"
SCOPE_CGROUP="$reap_cgroup"
EXPECTED_SCOPE="$reap_scope"
STOP_CALLS="$fixture/sweep-stop-calls"
ACTIVE_SWEEP_SCOPES_FILE="$fixture/active-sweep-scopes"
printf '%s\n%s\n' 'luna-kept-202.scope' "$reap_scope" > "$ACTIVE_SWEEP_SCOPES_FILE"
export SCOPE_CGROUP EXPECTED_SCOPE STOP_CALLS ACTIVE_SWEEP_SCOPES_FILE
ACTIVE_SWEEP_SCOPE=luna-kept-202.scope
export ACTIVE_SWEEP_SCOPE
luna_worker_tmpdir_sweep "$state_root/tmp"
[[ ! -e "$orphan_dir" ]] || fail 'stale sweep kept an unowned temp directory'
[[ -d "$active_dir" ]] || fail 'stale sweep removed a live kept scope temp directory'
[[ ! -e "$inactive_dir" ]] || fail 'stale sweep kept a temp directory after its scope ended'
[[ ! -e "$reap_dir" ]] || fail 'stale sweep kept a dead-owner temp directory after stopping its active scope'
[[ "$(cat "$fixture/sweep-stop-calls")" == "$reap_scope" ]] || fail 'stale sweep did not stop the active scope through worker-stop'
[[ ! -s "$reap_cgroup/cgroup.procs" ]] || fail 'stale sweep removed TMPDIR before stopping its active scope'
unset ACTIVE_SWEEP_SCOPES_FILE
STOP_CALLS="$fixture/stop-calls"
export STOP_CALLS
printf 'PASS stale sweep stops an active dead-owner scope before removing TMPDIR and preserves an active kept scope\n'

blocked_dir="$state_root/tmp/luna-blocked-$dead_pid.stale"
mkdir -p "$blocked_dir"
sweep_log="$fixture/stale-sweep.log"
rm() {
  local arg
  for arg in "$@"; do [[ "$arg" != "$blocked_dir" ]] || return 1; done
  command rm "$@"
}
if ! luna_worker_tmpdir_sweep "$state_root/tmp" 2>"$sweep_log"; then
  cat "$sweep_log" >&2
  fail 'stale sweep failed when a directory could not be removed'
fi
grep -Fq "skipped stale worker TMPDIR that could not be removed: $blocked_dir" "$sweep_log" || fail 'stale sweep did not name an undeletable directory'
(
  out="$state_root/luna/create-through-stale"
  mkdir -p "$out"
  if ! luna_worker_tmpdir_create "$state_root" create-through-stale "$BASHPID" "$out" 2>>"$sweep_log"; then
    cat "$sweep_log" >&2
    fail 'a stale directory removal failure blocked creation of this worker TMPDIR'
  fi
  [[ -d "$TMPDIR" ]] || fail 'a stale directory removal failure blocked creation of this worker TMPDIR'
  luna_worker_tmpdir_remove
)
[[ -d "$blocked_dir" ]] || fail 'stale sweep removed the undeletable directory'
unset -f rm
printf 'PASS stale sweep skips undeletable directories and allows a worker to start\n'

capacity_term_case() (
  local case_root="$fixture/capacity-term" key=term-worker state_root="$fixture/capacity-term/state"
  local slots="$fixture/capacity-term/slots" stubs="$fixture/capacity-term/bin" pid rc=0
  unset -f systemctl sleep rm 2>/dev/null || :
  mkdir -p "$state_root" "$slots" "$stubs" "$case_root/agent"
  printf 'Reply with one word.\n' > "$case_root/prompt"
  printf 'MemAvailable: 6291456 kB\n' > "$case_root/meminfo"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$case_root/psi"
  cat > "$stubs/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$stubs/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf 'systemd-run unexpectedly reached the held capacity gate\n' >> "$LUNA_STUB_CALLS"
exit 97
EOF
  cat > "$stubs/codex" <<'EOF'
#!/usr/bin/env bash
printf 'codex unexpectedly reached the held capacity gate\n' >> "$LUNA_STUB_CALLS"
exit 98
EOF
  chmod +x "$stubs/systemctl" "$stubs/systemd-run" "$stubs/codex"
  env AGENT_HOME="$case_root/agent" WORKER_SCRATCH_ROOT="$state_root" LUNA_SLOTS="$slots" \
    LUNA_PROC_MEMINFO="$case_root/meminfo" LUNA_PROC_PSI_MEMORY="$case_root/psi" \
    LUNA_WORKER_SLICE_DIR="$case_root/no-slice" LUNA_MEMORY_SHED_FILE="$case_root/no-shed" \
    LUNA_MIN=0 LUNA_MAX=0 LUNA_GATE_RELOAD_SECONDS=3600 LUNA_STUB_CALLS="$case_root/stub-calls" \
    PATH="$stubs:$PATH" "$engine/bin/luna" "$key" "$case_root" "$case_root/prompt" \
    > "$case_root/luna.log" 2>&1 &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; : "$test_env_root"' EXIT
  for _ in {1..200}; do
    [[ -e "$slots/wait-normal-$pid" ]] && break
    kill -0 "$pid" 2>/dev/null || { wait "$pid" || :; fail 'luna exited before waiting at the capacity gate'; }
    /bin/sleep 0.01
  done
  [[ -e "$slots/wait-normal-$pid" ]] || fail 'luna did not reach the held capacity gate'
  local -a tmpdirs=( "$state_root"/tmp/luna-"$key"-"$pid".* )
  [[ ${#tmpdirs[@]} == 1 && -d "${tmpdirs[0]}" ]] || fail 'luna did not create its TMPDIR before waiting at capacity'
  kill -TERM "$pid"
  wait "$pid" || rc=$?
  pid=""
  [[ "$rc" == 143 ]] || fail "luna exited with rc=$rc after TERM during the capacity wait"
  [[ ! -e "${tmpdirs[0]}" ]] || fail 'TERM during the capacity wait left the worker TMPDIR behind'
  [[ ! -s "$case_root/stub-calls" ]] || fail 'luna launched Codex while the capacity gate was held'
  trap - EXIT
  printf 'PASS luna TERM during capacity wait removes its TMPDIR\n'
)
capacity_term_case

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
run_dir="$out/runs/101"
TEST_CONTROL_GROUP="/test.slice/$unit"
SCOPE_CGROUP="$cgroup_root$TEST_CONTROL_GROUP"
other_cgroup="$cgroup_root/test.slice/$other_unit"
EXPECTED_SCOPE="$unit"
ACTIVE_SWEEP_SCOPE="$other_unit"
export TEST_CONTROL_GROUP SCOPE_CGROUP EXPECTED_SCOPE ACTIVE_SWEEP_SCOPE
mkdir -p "$out" "$run_dir" "$SCOPE_CGROUP" "$other_cgroup"
: > "$out/events.jsonl"
printf 'run B stderr\n' > "$out/stderr.log"
sentinel="$fixture/run-b-wrapper.log"
setsid bash -c 'while :; do printf x >> "$1"; /bin/sleep 0.05; done' _ "$sentinel" &
run_b_pid=$!
printf '%s\n' "$run_b_pid" > "$out/wrapper.pid"
printf '%s\n' "$run_b_pid" > "$other_cgroup/cgroup.procs"
printf '2048\n' > "$other_cgroup/memory.current"
printf '%s\n' "$BASHPID" > "$SCOPE_CGROUP/cgroup.procs"
printf '4096\n' > "$SCOPE_CGROUP/memory.current"
unset ZF_WORKER_SCOPE_END_GRACE_SECONDS
luna_worker_scope_end_cleanup "$key" "$unit" "$out" "$engine" 101 0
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
grep -Fxq "WORKER-END key=$key rc=0 processes_stopped=1 memory_freed_bytes=4096 stop_rc=0 scope_kept=0 run_pid=101" "$out/worker-end.log" || fail 'worker end record omitted the key, rc, stopped process count, or freed memory'
[[ ! -e "$run_dir/stderr.log" ]] || fail 'worker end record was copied to an unread per-run stderr log'
[[ "$(cat "$out/stderr.log")" == 'run B stderr' ]] || fail 'old run wrote its late WORKER-END line into the same-key relaunch stderr log'
[[ -s "$run_dir/stopped-by" && ! -e "$out/stopped-by" ]] || fail 'old run stop marker was not isolated under its run directory'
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
waiter_run_record="$fixture/waiter-run.path"
waiter_run_pid_record="$fixture/waiter-run.pid"
(
  luna_worker_tmpdir_create "$state_root" "$key" "$BASHPID" "$out"
  trap luna_worker_tmpdir_remove EXIT
  run_dir="$out/runs/$BASHPID"
  mkdir -p "$run_dir"
  printf '%s\n' "$run_dir" > "$waiter_run_record"
  printf '%s\n' "$BASHPID" > "$waiter_run_pid_record"
  printf '%s\n' "$unit" > "$TMPDIR/scope"
  touch "$ZF_WORKER_KEEP_SCOPE_FILE"
  setsid /bin/sleep 60 & waiter_pid=$!
  printf '%s\n' "$waiter_pid" > "$SCOPE_CGROUP/cgroup.procs"
  printf '%s\n' "$waiter_pid" > "$waiter_pid_record"
  printf '8192\n' > "$SCOPE_CGROUP/memory.current"
  printf '%s\n' "$TMPDIR" > "$waiter_record"
  luna_worker_scope_end_cleanup "$key" "$unit" "$out" "$engine" "$BASHPID" 0
  kill -0 "$waiter_pid" 2>/dev/null || fail 'opted-out waiter did not survive worker end'
)
waiter_tmpdir="$(cat "$waiter_record")"
waiter_pid="$(cat "$waiter_pid_record")"
[[ -d "$waiter_tmpdir" ]] || fail 'kept worker TMPDIR was removed with its wrapper'
[[ -z "$(cat "$stop_calls")" ]] || fail 'opted-out worker scope was stopped'
[[ "$(cat "$SCOPE_CGROUP/cgroup.procs")" == "$waiter_pid" ]] || fail 'opted-out waiter scope was changed'
kill -0 "$waiter_pid" 2>/dev/null || fail 'opted-out waiter did not survive wrapper exit'
waiter_run_dir="$(cat "$waiter_run_record")"
waiter_run_pid="$(cat "$waiter_run_pid_record")"
grep -Fxq "WORKER-END key=waiter-worker rc=0 processes_stopped=0 memory_freed_bytes=0 stop_rc=0 scope_kept=1 run_pid=$waiter_run_pid" "$out/worker-end.log" || fail 'opted-out waiter was not reported in the worker end stream'
[[ ! -e "$waiter_run_dir/stderr.log" ]] || fail 'opted-out waiter record was copied to an unread per-run stderr log'
luna_worker_tmpdir_sweep "$state_root/tmp"
[[ -d "$waiter_tmpdir" ]] || fail 'stale sweep removed the active kept waiter TMPDIR'
ACTIVE_SWEEP_SCOPE=""
export ACTIVE_SWEEP_SCOPE
kill "$waiter_pid" 2>/dev/null || true
luna_worker_tmpdir_sweep "$state_root/tmp"
[[ ! -e "$waiter_tmpdir" ]] || fail 'stale sweep did not remove the kept TMPDIR after its scope ended'
printf 'PASS opted-out waiter and TMPDIR survive until scope end, then stale sweep removes TMPDIR\n'
