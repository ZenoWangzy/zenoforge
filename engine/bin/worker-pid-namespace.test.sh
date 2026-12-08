#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
[[ "$(uname -s)" == Linux ]] || { printf 'SKIP PID namespaces require Linux\n'; exit 0; }
bin=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
helper="$bin/worker-pid-namespace"
test_root=$(mktemp -d)
sibling_pid=""
runner_pid=""
cleanup() {
  [[ -z "$runner_pid" ]] || { kill "$runner_pid" 2>/dev/null || :; wait "$runner_pid" 2>/dev/null || :; }
  [[ -z "$sibling_pid" ]] || { kill "$sibling_pid" 2>/dev/null || :; wait "$sibling_pid" 2>/dev/null || :; }
  rm -rf -- "$test_root" "$test_env_root"
}
trap 'cleanup "$test_env_root"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
[[ -x "$helper" ]] || fail 'worker PID namespace launcher is missing'
for launcher in "$bin/luna" "$bin/zc"; do
  grep -Fq '/worker-pid-namespace' "$launcher" || fail "$(basename "$launcher") does not use the PID namespace launcher"
done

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
