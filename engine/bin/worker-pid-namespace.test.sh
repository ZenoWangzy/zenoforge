#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
[[ "$(uname -s)" == Linux ]] || { printf 'SKIP PID namespaces require Linux\n'; exit 0; }
bin=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
helper="$bin/worker-pid-namespace"
test_root=$(mktemp -d)
sibling_pid=""
runner_pid=""
kill_descendants() {
  local pid="$1" child
  local -a children=()
  [[ -r "/proc/$pid/task/$pid/children" ]] || return 0
  read -r -a children < "/proc/$pid/task/$pid/children" || :
  for child in "${children[@]}"; do kill_descendants "$child"; done
  for child in "${children[@]}"; do kill "$child" 2>/dev/null || :; done
}
cleanup() {
  [[ -z "$runner_pid" ]] || { kill_descendants "$runner_pid"; kill "$runner_pid" 2>/dev/null || :; wait "$runner_pid" 2>/dev/null || :; }
  [[ -z "$sibling_pid" ]] || { kill "$sibling_pid" 2>/dev/null || :; wait "$sibling_pid" 2>/dev/null || :; }
  rm -rf -- "$test_root" "$test_env_root"
}
trap 'cleanup "$test_env_root"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
[[ -x "$helper" ]] || fail 'worker PID namespace launcher is missing'
for launcher in "$bin/luna" "$bin/zc"; do
  grep -Fq '/worker-pid-namespace' "$launcher" || fail "$(basename "$launcher") does not use the PID namespace launcher"
done

if ! "$helper" /bin/bash -c 'printf "STDERR-MARK\\n" >&2' > "$test_root/backend.stdout" 2> "$test_root/backend.stderr"; then
  fail 'backend stderr probe failed'
fi
grep -Fxq 'STDERR-MARK' "$test_root/backend.stderr" || fail 'backend stderr did not reach the caller'
printf 'PASS namespace launcher preserves backend stderr\n'

luna_test_root="$test_root/luna-stderr"
mkdir -p "$luna_test_root/bin" "$luna_test_root/home" "$luna_test_root/agent" "$luna_test_root/cwd"
cat > "$luna_test_root/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
while (($#)) && [[ $1 != -- ]]; do shift; done
[[ ${1:-} == -- ]] || exit 90
shift
exec "$@"
EOF
cat > "$luna_test_root/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$luna_test_root/bin/codex" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'AI_APICallError: STDERR-MARK' >&2
printf '%s\n' '{"type":"result","response":"stub"}'
EOF
chmod +x "$luna_test_root/bin/systemd-run" "$luna_test_root/bin/systemctl" "$luna_test_root/bin/codex"
printf 'Prompt for the stderr capture test.\n' > "$luna_test_root/prompt"
env HOME="$luna_test_root/home" AGENT_HOME="$luna_test_root/agent" WORKER_SCRATCH_ROOT="$luna_test_root/scratch" \
  ZF_WORKER_REMOTE_INNER=1 ZF_WORKER_REMOTE_SCOPE_NAME=zf-remote-test-1234abcd LUNA_MEM_HIGH=1536M LUNA_MEM_MAX=2G \
  PATH="$luna_test_root/bin:$PATH" "$bin/luna" stderr "$luna_test_root/cwd" "$luna_test_root/prompt" \
  > "$luna_test_root/luna.stdout" 2> "$luna_test_root/luna.stderr"
grep -Fxq 'AI_APICallError: STDERR-MARK' "$luna_test_root/scratch/luna/stderr/stderr.log" \
  || fail 'luna did not retain the backend fatal line in stderr.log'
printf 'PASS luna stderr.log retains backend fatal evidence\n'

mkdir -p "$test_root/pids"
sleep 900 &
sibling_pid=$!
host_worker_pid=$BASHPID
host_load=$(awk '{print $1, $2, $3}' /proc/loadavg)
host_cpu_psi=$(awk -F'[ =]' '$1 == "some" {print $5, $7}' /proc/pressure/cpu)
host_memory_psi=$(awk -F'[ =]' '$1 == "some" {some = $5 " " $7} $1 == "full" {full = $5 " " $7} END {print some, full}' /proc/pressure/memory)
host_cgroup=$(awk -F: '$1 == "0" {print $3}' /proc/self/cgroup)
host_cgroup_cpu_max=$(cat "/sys/fs/cgroup$host_cgroup/cpu.max")
host_cgroup_memory_max=$(cat "/sys/fs/cgroup$host_cgroup/memory.max")
host_cgroup_cpu_psi=$(awk -F'[ =]' '$1 == "some" {print $5, $7}' "/sys/fs/cgroup$host_cgroup/cpu.pressure")
host_worker_slice="/sys/fs/cgroup/user.slice/user-$UID.slice/user@$UID.service/zf.slice/zf-workers.slice"
host_worker_slice_memory_high=""
host_worker_slice_cpu_max=""
if [[ -r "$host_worker_slice/memory.high" && -r "$host_worker_slice/cpu.max" ]]; then
  host_worker_slice_memory_high=$(cat "$host_worker_slice/memory.high")
  host_worker_slice_cpu_max=$(cat "$host_worker_slice/cpu.max")
else
  host_worker_slice=""
fi
host_test_gate_psi_file=/sys/fs/cgroup/non-systemd/cpu.pressure
[[ -r "$host_test_gate_psi_file" ]] || host_test_gate_psi_file=/proc/pressure/cpu
host_test_gate_psi=$(awk -F'[ =]' '$1 == "some" {print $5, $7}' "$host_test_gate_psi_file")
export TEST_HOST_LOAD="$host_load" TEST_HOST_CPU_PSI="$host_cpu_psi" TEST_HOST_MEMORY_PSI="$host_memory_psi"
export TEST_HOST_CGROUP="$host_cgroup" TEST_HOST_CGROUP_CPU_MAX="$host_cgroup_cpu_max"
export TEST_HOST_CGROUP_MEMORY_MAX="$host_cgroup_memory_max" TEST_HOST_CGROUP_CPU_PSI="$host_cgroup_cpu_psi"
export TEST_HOST_WORKER_SLICE="$host_worker_slice" TEST_HOST_WORKER_MEMORY_HIGH="$host_worker_slice_memory_high"
export TEST_HOST_WORKER_CPU_MAX="$host_worker_slice_cpu_max" TEST_HOST_TEST_GATE_PSI_FILE="$host_test_gate_psi_file"
export TEST_HOST_TEST_GATE_PSI="$host_test_gate_psi"
mkdir -p "$test_root/bin"
cat > "$test_root/bin/unshare" <<'EOF'
#!/usr/bin/env bash
exit 73
EOF
chmod +x "$test_root/bin/unshare"

(
  printf '%s\n' "$host_worker_pid" > "$test_root/pids/worker.pid"
  printf '%s\n' "$BASHPID" > "$test_root/pids/wrapper.pid"
  printf '%s\n' "$BASHPID" > "$test_root/pids/codex.pid"
  exec "$helper" /bin/bash -c '
    set -euo pipefail
    close_values() {
      python3 -c "import sys
host = list(map(float, sys.argv[1].split()))
current = list(map(float, sys.argv[2].split()))
limit = float(sys.argv[3])
sys.exit(0 if len(host) == len(current) and all(abs(a - b) <= limit for a, b in zip(host, current)) else 1)" "$1" "$2" "$3"
    }
    pressure_values() {
      local file=$1 wanted=$2 label avg10 avg60 avg300 total
      while read -r label avg10 avg60 avg300 total; do
        [[ $label == "$wanted" ]] || continue
        printf "%s %s\n" "${avg60#avg60=}" "${avg300#avg300=}"
        return 0
      done < "$file"
    }
    entered=$1
    sibling=$2
    pids=$3
    release=$4
    [[ ${ZF_WORKER_PID_NAMESPACE:-} == 1 ]] || exit 57
    current_load=$(awk "{print \$1, \$2, \$3}" /proc/loadavg)
    close_values "$TEST_HOST_LOAD" "$current_load" 1 || exit 41
    current_cpu_psi=$(pressure_values /proc/pressure/cpu some)
    close_values "$TEST_HOST_CPU_PSI" "$current_cpu_psi" 2 || exit 42
    current_memory_psi="$(pressure_values /proc/pressure/memory some) $(pressure_values /proc/pressure/memory full)"
    close_values "$TEST_HOST_MEMORY_PSI" "$current_memory_psi" 2 || exit 43
    cgroup=$(awk -F: "\$1 == \"0\" {print \$3}" /proc/self/cgroup)
    [[ $cgroup == "$TEST_HOST_CGROUP" ]] || exit 44
    [[ "$(cat "/sys/fs/cgroup$cgroup/cpu.max")" == "$TEST_HOST_CGROUP_CPU_MAX" ]] || exit 45
    [[ "$(cat "/sys/fs/cgroup$cgroup/memory.max")" == "$TEST_HOST_CGROUP_MEMORY_MAX" ]] || exit 46
    current_cgroup_cpu_psi=$(pressure_values "/sys/fs/cgroup$cgroup/cpu.pressure" some)
    close_values "$TEST_HOST_CGROUP_CPU_PSI" "$current_cgroup_cpu_psi" 2 || exit 47
    current_gate_psi=$(pressure_values "$TEST_HOST_TEST_GATE_PSI_FILE" some)
    close_values "$TEST_HOST_TEST_GATE_PSI" "$current_gate_psi" 2 || exit 48
    if [[ -n $TEST_HOST_WORKER_SLICE ]]; then
      [[ "$(cat "$TEST_HOST_WORKER_SLICE/memory.high")" == "$TEST_HOST_WORKER_MEMORY_HIGH" ]] || exit 49
      [[ "$(cat "$TEST_HOST_WORKER_SLICE/cpu.max")" == "$TEST_HOST_WORKER_CPU_MAX" ]] || exit 50
    fi
    kill -0 "$sibling" 2>/dev/null && exit 51
    python3 -c "import errno, os, sys
try:
    os.kill(int(sys.argv[1]), 0)
except OSError as error:
    sys.exit(0 if error.errno == errno.ESRCH else 1)
sys.exit(2)" "$sibling" || exit 52
    for pid_file in "$pids/worker.pid" "$pids/wrapper.pid" "$pids/codex.pid"; do
      host_pid=$(cat "$pid_file")
      [[ $host_pid =~ ^[1-9][0-9]*$ ]] || exit 53
      kill -0 "$host_pid" 2>/dev/null && exit 54
    done
    sleep 30 &
    child=$!
    kill -0 "$child" 2>/dev/null || exit 55
    kill "$child"
    wait "$child" 2>/dev/null || :
    : > "$entered"
    for _ in {1..1000}; do [[ -e $release ]] && exit 0; sleep 0.01; done
    exit 56
  ' _ "$test_root/entered" "$sibling_pid" "$test_root/pids" "$test_root/entered.release"
) &
runner_pid=$!
for _ in {1..1000}; do
  [[ -e "$test_root/entered" ]] && break
  kill -0 "$runner_pid" 2>/dev/null || break
  sleep 0.01
done
if [[ ! -e "$test_root/entered" ]]; then
  if wait "$runner_pid" 2>/dev/null; then runner_rc=0; else runner_rc=$?; fi
  runner_pid=""
  fail "backend did not enter the PID namespace (backend rc=$runner_rc)"
fi
for pid_file in "$test_root/pids/worker.pid" "$test_root/pids/wrapper.pid" "$test_root/pids/codex.pid"; do
  host_pid=$(cat "$pid_file")
  kill -0 "$host_pid" 2>/dev/null || fail "pid file does not contain a live host pid: $pid_file"
done
: > "$test_root/entered.release"
if ! wait "$runner_pid"; then fail 'namespace isolation or host proc/cgroup visibility failed'; fi
runner_pid=""
printf 'PASS PID namespace isolates host PIDs and keeps host proc/cgroup values visible\n'

cat > "$test_root/reaper-backend.py" <<'PY'
import os
import signal
import sys
import time

mode, ready, release, terminated = sys.argv[1:]

def zombie_pids():
    pids = []
    for name in os.listdir('/proc'):
        if not name.isdigit():
            continue
        try:
            stat = open(f'/proc/{name}/stat').read()
        except OSError:
            continue
        end = stat.rfind(')')
        if end >= 0 and stat[end + 2:end + 3] == 'Z':
            pids.append(name)
    return pids

def publish(path):
    with open(path, 'w') as stream:
        stream.write(str(os.getpid()))

if mode == 'reap':
    child = os.fork()
    if child == 0:
        grandchild = os.fork()
        if grandchild == 0:
            time.sleep(0.1)
            os._exit(0)
        os._exit(0)
    os.waitpid(child, 0)
    time.sleep(0.3)
    if zombie_pids():
        sys.exit(21)
    publish(ready)
    while not os.path.exists(release):
        time.sleep(0.01)
elif mode == 'signal':
    def stop(signum, frame):
        publish(terminated)
        sys.exit(0)
    signal.signal(signal.SIGTERM, stop)
    publish(ready)
    while True:
        time.sleep(1)
else:
    sys.exit(2)
PY
wait_for_backend_ready() {
  local ready="$1"
  for _ in {1..500}; do
    [[ -s "$ready" ]] && return 0
    kill -0 "$runner_pid" 2>/dev/null || return 1
    sleep 0.01
  done
  return 1
}
"$helper" python3 "$test_root/reaper-backend.py" reap "$test_root/reaper.ready" "$test_root/reaper.release" "$test_root/reaper.terminated" \
  > "$test_root/reaper.stdout" 2> "$test_root/reaper.stderr" &
runner_pid=$!
if ! wait_for_backend_ready "$test_root/reaper.ready"; then
  fail 'namespace init did not reap an orphaned grandchild'
fi
[[ "$(cat "$test_root/reaper.ready")" != 1 ]] || fail 'backend is still running as namespace PID 1'
: > "$test_root/reaper.release"
if wait "$runner_pid"; then :; else backend_rc=$?; runner_pid=""; fail "namespace reaper backend exited with rc=$backend_rc"; fi
runner_pid=""
printf 'PASS namespace init reaps orphaned grandchildren\n'

"$helper" python3 "$test_root/reaper-backend.py" signal "$test_root/signal.ready" "$test_root/signal.release" "$test_root/signal.terminated" \
  > "$test_root/signal.stdout" 2> "$test_root/signal.stderr" &
runner_pid=$!
wait_for_backend_ready "$test_root/signal.ready" || fail 'signal backend did not start'
find_deepest_parent_with_children() {
  local pid="$1" child nested
  local -a children=()
  [[ -r "/proc/$pid/task/$pid/children" ]] || return 1
  read -r -a children < "/proc/$pid/task/$pid/children" || :
  ((${#children[@]})) || return 1
  for child in "${children[@]}"; do
    if nested=$(find_deepest_parent_with_children "$child"); then printf '%s\n' "$nested"; return 0; fi
  done
  printf '%s\n' "$pid"
}
namespace_init_host_pid=$(find_deepest_parent_with_children "$runner_pid") || fail 'could not find namespace init host pid'
namespace_init_children="$(cat "/proc/$namespace_init_host_pid/task/$namespace_init_host_pid/children" 2>/dev/null || true)"
read -r -a backend_host_pids <<< "$namespace_init_children"
(( ${#backend_host_pids[@]} )) || fail "namespace init $namespace_init_host_pid has no backend child (runner=$runner_pid ready=$(cat "$test_root/signal.ready") children=$namespace_init_children)"
backend_host_pid="${backend_host_pids[0]:-}"
[[ "$backend_host_pid" =~ ^[1-9][0-9]*$ ]] || fail 'backend host pid is invalid'
signal_started_ns=$(date +%s%N)
kill -TERM "$namespace_init_host_pid"
for _ in {1..200}; do
  [[ -s "$test_root/signal.terminated" ]] && ! kill -0 "$backend_host_pid" 2>/dev/null && break
  sleep 0.01
done
signal_elapsed_ns=$(( $(date +%s%N) - signal_started_ns ))
[[ -s "$test_root/signal.terminated" ]] || fail 'SIGTERM did not reach the backend'
! kill -0 "$backend_host_pid" 2>/dev/null || fail 'backend remained alive after SIGTERM'
(( signal_elapsed_ns < 2000000000 )) || fail "SIGTERM took ${signal_elapsed_ns}ns to end backend"
if wait "$runner_pid"; then :; else backend_rc=$?; runner_pid=""; fail "signal backend exited with rc=$backend_rc"; fi
runner_pid=""
printf 'PASS namespace init forwards SIGTERM and ends backend within 2s\n'

if "$helper" /bin/bash -c 'exit 29' > "$test_root/nonzero.stdout" 2> "$test_root/nonzero.stderr"; then
  fail 'backend exit status was lost'
else
  backend_rc=$?
fi
[[ $backend_rc == 29 ]] || fail "backend exit status changed to $backend_rc"
! grep -q '^worker-pid-namespace: unshare failed' "$test_root/nonzero.stderr" || fail 'backend failure incorrectly triggered fallback'
printf 'PASS backend failure does not trigger fallback\n'

printf '%s\n' 'namespace fallback backend started' > "$test_root/fallback-expected"
if ! PATH="$test_root/bin:$PATH" "$helper" /bin/bash -c 'cat "$1"' _ "$test_root/fallback-expected" > "$test_root/fallback.stdout" 2> "$test_root/fallback.stderr"; then
  fail 'backend did not start after unshare failed'
fi
[[ "$(cat "$test_root/fallback.stdout")" == 'namespace fallback backend started' ]] || fail 'fallback backend output was missing'
[[ $(grep -c '^worker-pid-namespace: unshare failed (rc=73); continuing without PID isolation$' "$test_root/fallback.stderr") == 1 ]] || fail 'fallback did not log exactly once'
printf 'PASS failed unshare starts backend and logs fallback once\n'
