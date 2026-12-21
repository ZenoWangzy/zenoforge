#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
while IFS= read -r setting; do case $setting in LUNA_*) unset "$setting";; esac; done < <(compgen -e)
export LUNA_ADMIT_PACE_S=0
bin=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$bin/../mac-autopilot/scheduler.d/self-check.sh"
root=$(mktemp -d); ticket_pid=""; reload_pid=""; pidfile_launcher_pid=""; pidfile_release_root=""; pidfile_luna_run_file=""; pidfile_zc_run_file=""
wait_for_host_pid_exit() {
  local pid="$1" expected_start="$2" current_start state
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 0
  while :; do
    [[ -r "/proc/$pid/stat" ]] || return 0
    current_start=$(awk '{print $22}' "/proc/$pid/stat")
    [[ -n "$current_start" && "$current_start" == "$expected_start" ]] || return 0
    state=$(awk '$1 == "State:" { print $2; exit }' "/proc/$pid/status")
    [[ "$state" == Z || "$state" == X ]] && return 0
    sleep .01
  done
}
wait_for_recorded_host_pid_exit() {
  local file="$1" pid start_ticks
  [[ -s "$file" ]] || return 0
  read -r pid _ start_ticks < "$file" || return 0
  wait_for_host_pid_exit "$pid" "$start_ticks"
}
cleanup() {
  [[ -z "${ticket_pid:-}" ]] || { kill "$ticket_pid" 2>/dev/null || :; wait "$ticket_pid" 2>/dev/null || :; }
  [[ -z "${reload_pid:-}" ]] || { kill "$reload_pid" 2>/dev/null || :; wait "$reload_pid" 2>/dev/null || :; }
  if [[ -n "$pidfile_release_root" ]]; then
    mkdir -p "$pidfile_release_root"
    : > "$pidfile_release_root/luna.release"
    : > "$pidfile_release_root/zc.release"
  fi
  [[ -z "$pidfile_luna_run_file" ]] || wait_for_recorded_host_pid_exit "$pidfile_luna_run_file"
  [[ -z "$pidfile_zc_run_file" ]] || wait_for_recorded_host_pid_exit "$pidfile_zc_run_file"
  [[ -z "${pidfile_launcher_pid:-}" ]] || { kill "$pidfile_launcher_pid" 2>/dev/null || :; wait "$pidfile_launcher_pid" 2>/dev/null || :; }
  rm -rf -- "$root" "$test_env_root"
}
trap 'cleanup "$test_env_root"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_host_pid() {
  local pid="$1" label="$2" nspid
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || fail "$label is not a positive pid"
  kill -0 "$pid" 2>/dev/null || fail "$label is not live in the host pid namespace"
  nspid=$(awk '$1 == "NSpid:" { $1 = ""; sub(/^[[:space:]]+/, ""); print; exit }' "/proc/$pid/status")
  [[ "$nspid" == "$pid" ]] || fail "$label is nested under a different pid namespace: $nspid"
}
export LUNA_WORKER_SLICE_DIR="$root/no-slice" # cases below must not read the host's live worker slice

# gate <file> <avail_mb> <psi_full> <priority> <age_seconds> <cpu_busy> [runs]: prints admission and any refusal reason.
# Loads the real box_has_room from the file. PSI some is fixed at 32 (the live value that used to block hotfix).
# LUNA_MIN=0 keeps the first tier out, and age and cpu are set so only the tier under test can admit.
gate() {
  local file=$1 d runs="${7:-0}" backend; d=$(mktemp -d -p "$root")
  [[ "${file##*/}" == zc ]] && backend=zc || backend=luna
  printf 'MemAvailable: %s kB\n' "$(( $2 * 1024 ))" >"$d/meminfo"
  printf 'some avg10=32 avg60=35 avg300=36 total=1\nfull avg10=%s avg60=4 avg300=4.6 total=1\n' "$3" >"$d/psi"
  grep -Fq 'luna-capacity.sh' "$file" || fail "$(basename "$file") does not source shared capacity admission"
  (
    export LUNA_PROC_MEMINFO="$d/meminfo" LUNA_PROC_PSI_MEMORY="$d/psi" LUNA_PRIORITY="$4" LUNA_MIN=0 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 MOCK_RUNS="$runs"
    export LUNA_AGE_ADMIT_SECONDS="$5" CPU_BUSY="$6"
    source "$bin/luna-capacity.sh"
    codex_runs() { echo "$MOCK_RUNS"; }
    cpu_busy() { echo "$CPU_BUSY"; }
    if box_has_room 0 "$backend"; then echo admitted; else printf 'refused|%s\n' "${BOX_ROOM_WHY:-}"; fi
  )
}
# expect <file> <avail_mb> <full> <priority> <age> <cpu> <want>
expect() {
  local got status; got=$(gate "$1" "$2" "$3" "$4" "$5" "$6" "${8:-0}"); status="${got%%|*}"
  [[ $status == "$7" ]] || fail "$(basename "$1") avail=$2 full=$3 prio=$4 age=$5 cpu=$6: got $got, want $7"
  [[ -z "${9:-}" || "$got" == "$7|${9}" ]] || fail "$(basename "$1") reason: got $got, want $7|${9}"
}
wait_file_case() {
  local f=$1 scratch="$root/$(basename "$1").scratch" slots="$root/$(basename "$1").slots" pid
  mkdir -p "$scratch" "$slots"; printf 'MemAvailable: 1024 kB\n' >"$root/meminfo"; printf 'some avg10=32 avg60=35 avg300=36 total=1\nfull avg10=12 avg60=12 avg300=12 total=1\n' >"$root/psi"; : >"$root/prompt"
  env WORKER_SCRATCH_ROOT="$scratch" LUNA_SLOTS="$slots" LUNA_PRIORITY=opt LUNA_MIN=0 LUNA_MAX=0 LUNA_PROC_MEMINFO="$root/meminfo" LUNA_PROC_PSI_MEMORY="$root/psi" "$f" gate "$root" "$root/prompt" &
  pid=$!
  for _ in {1..100}; do
    [[ -e "$slots/wait-opt-$pid" ]] && { kill "$pid"; wait "$pid" 2>/dev/null || :; return; }
    if [[ -e "$scratch/tmp/luna-slots/wait-opt-$pid" ]]; then kill "$pid"; wait "$pid" 2>/dev/null || :; fail "$(basename "$f") ignored LUNA_SLOTS"; fi
    kill -0 "$pid" 2>/dev/null || { wait "$pid" || :; fail "$(basename "$f") exited before publishing a wait file"; }
    sleep .05
  done
  kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fail "$(basename "$f") did not publish wait file in LUNA_SLOTS"
}

capacity_heartbeat_case() (
  local f=$1 scratch="$root/heartbeat-${1##*/}.scratch" slots="$root/heartbeat-${1##*/}.slots" heartbeat="$root/heartbeat-${1##*/}.scratch/luna/gate/test-gate-heartbeat" pid
  mkdir -p "$scratch/luna/gate" "$slots"; printf 'MemAvailable: 1024 kB\n' >"$root/meminfo"; printf 'some avg10=32 avg60=35 avg300=36 total=1\nfull avg10=12 avg60=12 avg300=12 total=1\n' >"$root/psi"; : >"$root/prompt"
  env WORKER_SCRATCH_ROOT="$scratch" LUNA_SLOTS="$slots" LUNA_PRIORITY=opt LUNA_MIN=0 LUNA_MAX=0 LUNA_PROC_MEMINFO="$root/meminfo" LUNA_PROC_PSI_MEMORY="$root/psi" ZF_WORKER_GATE_HEARTBEAT_FILE="$heartbeat" "$f" gate "$root" "$root/prompt" &
  pid=$!
  for _ in {1..100}; do
    [[ -e "$heartbeat" ]] && break
    kill -0 "$pid" 2>/dev/null || { wait "$pid" || :; fail 'Luna capacity queue exited before writing a heartbeat'; }
    sleep .05
  done
  [[ -e "$heartbeat" ]] || { kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fail 'Luna capacity queue did not write its heartbeat'; }
  kill "$pid"; wait "$pid" 2>/dev/null || :
  [[ ! -e "$heartbeat" ]] || fail 'Luna capacity queue left a stale heartbeat after exit'
)

for f in "$bin/luna" "$bin/zc"; do
  d="$root/cleanup-$(basename "$f")"; mkdir -p "$d/out"; : >"$d/wait"; : >"$d/out/gate-wait"; : >"$d/out/test-gate-heartbeat"; ( wait_f="$d/wait"; out="$d/out"; worker_gate_heartbeat="$d/out/test-gate-heartbeat"; clear_worker_gate_heartbeat() { [[ -z $worker_gate_heartbeat ]] || rm -f -- "$worker_gate_heartbeat"; }; eval "$(awk '/^chain_exit_trap\(\)/,/^}/; /^chain_exit_trap /' "$f")" )
  [[ ! -e "$d/wait" && ! -e "$d/out/gate-wait" && ! -e "$d/out/test-gate-heartbeat" ]] || fail "$(basename "$f") did not clear gate markers on exit"
  #            file avail full prio   age  cpu want
  expect "$f"  4700   2   hotfix   999999 0   admitted # hotfix tier: 3 GB floor, full < 10
  expect "$f"  4700  12   hotfix   999999 0   admitted
  expect "$f"  4700  12   hotfix   999999 90  refused
  expect "$f"  2500   2   hotfix   999999 0   admitted
  expect "$f"  2500   2   hotfix   999999 90  refused
  expect "$f"  4864   0   normal   999999 0   admitted # normal tier: measured floor, full < 10
  expect "$f"  3000   0   normal   999999 90  refused 0 "runs 0/10 avail 3000MB reserve 1536MB effective 1464MB full 0" # normal below measured floor
  expect "$f"  6000   0   normal        0 0   refused 10 "runs 10/10 at host CPU 0%" # normal at run cap
  expect "$f"  3400  12   normal   999999 0   admitted
  expect "$f"  6000   2   normal   999999 0   admitted # normal tier: cpu under target, full < 10, 5 GB free
  expect "$f"  6000   2   normal   999999 100 refused  # CPU-full with runs below cap
  expect "$f"  6000  12   normal   999999 0   admitted
  expect "$f"  4864   0   normal        0 100  admitted # aging tier alone: cpu busy, aged, measured floor
  expect "$f"  6000  12   normal        0 100  refused  # aging, full 12
  wait_file_case "$f"
done
capacity_heartbeat_case "$bin/luna"
capacity_heartbeat_case "$bin/zc"
cpu_sample_waiter_case() (
  local priority="$1" state="$2" case_root="$root/sampler-$1-$2" slots="$root/sampler-$1-$2/slots" sample="$root/sampler-$1-$2/agent/locks/luna-host-cpu.sample" wait_f admitted=0 sampled_at sampled_cpu
  mkdir -p "$slots" "${sample%/*}"
  printf 'MemAvailable: 4194304 kB\n' > "$case_root/meminfo"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$case_root/psi"
  if [[ "$state" == stale ]]; then printf '%s 92\n' "$(( $(date +%s) - 300 ))" > "$sample"; fi
  export AGENT_HOME="$case_root/agent" LUNA_SLOTS="$slots" LUNA_PROC_MEMINFO="$case_root/meminfo" LUNA_PROC_PSI_MEMORY="$case_root/psi"
  export LUNA_PRIORITY="$priority" LUNA_MIN=2 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_SAMPLE_INTERVAL=0.02
  source "$bin/luna-capacity.sh"
  codex_runs() { echo 0; }
  cpu_busy() { echo 30; }
  wait_f="$slots/wait-$priority-$$"
  cleanup_cpu_sample_waiter() {
    [[ ! -e "$wait_f" ]] || rm -- "$wait_f"
    if [[ "${LUNA_CPU_SAMPLER_PID:-}" =~ ^[1-9][0-9]*$ ]]; then
      kill "$LUNA_CPU_SAMPLER_PID" 2>/dev/null || :
      wait "$LUNA_CPU_SAMPLER_PID" 2>/dev/null || :
    fi
  }
  trap cleanup_cpu_sample_waiter EXIT
  for _ in {1..150}; do
    if luna_waiter_has_room "$slots" "$wait_f" "$priority" 0 luna; then admitted=1; break; fi
    sleep 0.02
  done
  [[ -s "$sample" ]] || fail "$priority waiter did not create a fresh CPU sample from a $state sample"
  read -r sampled_at sampled_cpu < "$sample"
  [[ "$sampled_cpu" == 30 ]] || fail "$priority waiter sample was $sampled_cpu%, want 30%"
  [[ "$admitted" == 1 ]] || fail "$priority waiter did not admit from the fresh 30% CPU sample"
  printf 'PASS %s waiter starts/reuses sampler for a %s sample and admits on CPU 30%% with MemAvailable 4096 MB\n' "$priority" "$state"
  rm -- "$wait_f"
  if [[ "${LUNA_CPU_SAMPLER_PID:-}" =~ ^[1-9][0-9]*$ ]]; then
    wait "$LUNA_CPU_SAMPLER_PID" || fail "$priority CPU sampler exited unsuccessfully"
    LUNA_CPU_SAMPLER_PID=""
  fi
)
cpu_sample_waiter_case normal missing
cpu_sample_waiter_case hotfix missing
cpu_sample_waiter_case opt missing
cpu_sample_waiter_case normal stale
cpu_sample_fail_closed_case() (
  local case_root="$root/sampler-fail-closed" slots="$root/sampler-fail-closed/slots" sample="$root/sampler-fail-closed/agent/locks/luna-host-cpu.sample" wait_f
  mkdir -p "$slots" "${sample%/*}"
  printf 'MemAvailable: 6291456 kB\n' > "$case_root/meminfo"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$case_root/psi"
  printf '%s 92\n' "$(( $(date +%s) - 300 ))" > "$sample"
  export AGENT_HOME="$case_root/agent" LUNA_SLOTS="$slots" LUNA_PROC_MEMINFO="$case_root/meminfo" LUNA_PROC_PSI_MEMORY="$case_root/psi"
  export LUNA_PRIORITY=normal LUNA_MIN=2 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_SAMPLE_START_WAIT_SECONDS=0
  source "$bin/luna-capacity.sh"
  codex_runs() { echo 0; }
  cpu_busy() { echo 30; }
  luna_cpu_sampler_start() { return 0; }
  wait_f="$slots/wait-normal-$$"
  if luna_waiter_has_room "$slots" "$wait_f" normal 0 luna; then fail 'stale CPU sample fell back to memory admission'; fi
  [[ "$BOX_ROOM_WHY" == 'host CPU sample unavailable or stale' ]] || fail "stale sample refusal reason: $BOX_ROOM_WHY"
  rm -- "$wait_f"
  printf 'PASS stale shared CPU sample refuses even when memory admission has room\n'
)
cpu_sample_fail_closed_case
non_shared_cpu_sampler_case() (
  local case_root="$root/non-shared-sampler" slots="$root/non-shared-sampler/slots" sample="$root/non-shared-sampler/agent/locks/luna-host-cpu.sample" wait_f
  mkdir -p "$slots" "${sample%/*}"
  printf 'MemAvailable: 4194304 kB\n' > "$case_root/meminfo"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$case_root/psi"
  export AGENT_HOME="$case_root/agent" LUNA_SLOTS="$slots" LUNA_PROC_MEMINFO="$case_root/meminfo" LUNA_PROC_PSI_MEMORY="$case_root/psi"
  export LUNA_PRIORITY=normal LUNA_MIN=2 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_SAMPLE_INTERVAL=0.02
  source "$bin/luna-capacity.sh"
  codex_runs() { echo 0; }
  cpu_busy() { echo 30; }
  wait_f="$slots/wait-normal-$$"
  printf '%s\n' "$(date +%s)" > "$wait_f"
  cleanup_non_shared_cpu_sampler() {
    [[ ! -e "$wait_f" ]] || rm -- "$wait_f"
    if [[ "${LUNA_CPU_SAMPLER_PID:-}" =~ ^[1-9][0-9]*$ ]]; then
      kill "$LUNA_CPU_SAMPLER_PID" 2>/dev/null || :
      wait "$LUNA_CPU_SAMPLER_PID" 2>/dev/null || :
    fi
  }
  trap cleanup_non_shared_cpu_sampler EXIT
  box_has_room 0 luna || fail "non-shared waiter failed its direct CPU check: $BOX_ROOM_WHY"
  for _ in {1..150}; do [[ -s "$sample" ]] && break; sleep 0.02; done
  [[ -s "$sample" ]] || fail 'non-shared waiter did not start the host CPU sampler'
  printf 'PASS non-shared waiter starts a sampler while using its direct CPU reading\n'
  rm -- "$wait_f"
  if [[ "${LUNA_CPU_SAMPLER_PID:-}" =~ ^[1-9][0-9]*$ ]]; then
    wait "$LUNA_CPU_SAMPLER_PID" || fail 'non-shared CPU sampler exited unsuccessfully'
    LUNA_CPU_SAMPLER_PID=""
  fi
)
non_shared_cpu_sampler_case
cpu_sampler_singleton_case() (
  local case_root="$root/sampler-singleton" slots="$root/sampler-singleton/slots" normal_pid="" opt_pid="" sampler_lock_fd sampler_released=0
  mkdir -p "$case_root/agent/locks" "$slots" "$case_root/ready" "$case_root/admitted"
  printf 'MemAvailable: 4194304 kB\n' > "$case_root/meminfo"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$case_root/psi"
  cat > "$case_root/waiter.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$LUNA_CAPACITY_FILE"
codex_runs() { echo 0; }
cpu_busy() { echo 30; }
wait_f="$LUNA_SLOTS/wait-$LUNA_PRIORITY-$$"
trap '[[ ! -e "$wait_f" ]] || rm -- "$wait_f"' EXIT
luna_wait_ticket_publish "$wait_f"
: > "$LUNA_READY_DIR/$LUNA_PRIORITY"
while [[ ! -e "$LUNA_GO_FILE" ]]; do sleep 0.01; done
for _ in {1..150}; do
  admitted=0
  if luna_waiter_has_room "$LUNA_SLOTS" "$wait_f" "$LUNA_PRIORITY" 0 luna; then admitted=1; fi
  if [[ "${LUNA_CPU_SAMPLER_PID:-}" =~ ^[1-9][0-9]*$ && ! -e "$LUNA_PID_RECORDED" ]]; then
    printf '%s\n' "$LUNA_CPU_SAMPLER_PID" >> "$LUNA_SAMPLER_PIDS"
    : > "$LUNA_PID_RECORDED"
  fi
  if (( admitted )); then : > "$LUNA_ADMITTED_DIR/$LUNA_PRIORITY"; break; fi
  sleep 0.01
done
[[ -e "$LUNA_ADMITTED_DIR/$LUNA_PRIORITY" ]]
sleep 0.15
EOF
  chmod +x "$case_root/waiter.sh"
  env AGENT_HOME="$case_root/agent" LUNA_SLOTS="$slots" LUNA_CAPACITY_FILE="$bin/luna-capacity.sh" \
    LUNA_PROC_MEMINFO="$case_root/meminfo" LUNA_PROC_PSI_MEMORY="$case_root/psi" \
    LUNA_PRIORITY=normal LUNA_MIN=2 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_SAMPLE_INTERVAL=0.2 \
    LUNA_READY_DIR="$case_root/ready" LUNA_GO_FILE="$case_root/go" LUNA_ADMITTED_DIR="$case_root/admitted" \
    LUNA_PID_RECORDED="$case_root/normal-pid-recorded" LUNA_SAMPLER_PIDS="$case_root/sampler-pids" \
    "$case_root/waiter.sh" > "$case_root/normal.log" 2>&1 &
  normal_pid=$!
  env AGENT_HOME="$case_root/agent" LUNA_SLOTS="$slots" LUNA_CAPACITY_FILE="$bin/luna-capacity.sh" \
    LUNA_PROC_MEMINFO="$case_root/meminfo" LUNA_PROC_PSI_MEMORY="$case_root/psi" \
    LUNA_PRIORITY=opt LUNA_MIN=2 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_SAMPLE_INTERVAL=0.2 \
    LUNA_READY_DIR="$case_root/ready" LUNA_GO_FILE="$case_root/go" LUNA_ADMITTED_DIR="$case_root/admitted" \
    LUNA_PID_RECORDED="$case_root/opt-pid-recorded" LUNA_SAMPLER_PIDS="$case_root/sampler-pids" \
    "$case_root/waiter.sh" > "$case_root/opt.log" 2>&1 &
  opt_pid=$!
  for _ in {1..150}; do
    [[ -e "$case_root/ready/normal" && -e "$case_root/ready/opt" ]] && break
    sleep 0.01
  done
  [[ -e "$case_root/ready/normal" && -e "$case_root/ready/opt" ]] || fail 'concurrent waiters did not publish both tickets'
  : > "$case_root/go"
  wait "$normal_pid" || fail "normal concurrent waiter failed: $(cat "$case_root/normal.log")"
  normal_pid=""
  wait "$opt_pid" || fail "opt concurrent waiter failed: $(cat "$case_root/opt.log")"
  opt_pid=""
  [[ -s "$case_root/agent/locks/luna-host-cpu.sample" ]] || fail 'concurrent waiters did not create the CPU sample'
  [[ "$(wc -l < "$case_root/sampler-pids")" == 1 ]] || fail "concurrent waiters started $(wc -l < "$case_root/sampler-pids") samplers"
  exec {sampler_lock_fd}>"$case_root/agent/locks/luna-host-cpu.lock"
  for _ in {1..150}; do
    if flock -n "$sampler_lock_fd"; then sampler_released=1; break; fi
    sleep 0.02
  done
  exec {sampler_lock_fd}>&-
  [[ "$sampler_released" == 1 ]] || fail 'single sampler did not exit after both waiters finished'
  printf 'PASS simultaneous normal and opt waiters share one CPU sampler\n'
)
cpu_sampler_singleton_case
cpu_default_target_case() (
  local mem="$root/cpu-target-meminfo" psi="$root/cpu-target-psi"
  printf 'MemAvailable: 6291456 kB\n' > "$mem"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$psi"
  export LUNA_PROC_MEMINFO="$mem" LUNA_PROC_PSI_MEMORY="$psi" LUNA_PRIORITY=normal LUNA_MIN=0 LUNA_MAX=10
  export LUNA_ADMIT_AVAIL_MB=3328 LUNA_AGE_ADMIT_SECONDS=1200
  unset LUNA_CPU_TARGET
  source "$bin/luna-capacity.sh"
  codex_runs() { echo 0; }
  cpu_busy() { echo "$CPU_BUSY"; }
  CPU_BUSY=87
  box_has_room 0 luna || fail "CPU 87% did not pass the default 90% target: $BOX_ROOM_WHY"
  CPU_BUSY=92
  unset LUNA_CPU_BUSY_AT LUNA_CPU_BUSY_VALUE
  if box_has_room 0 luna; then fail 'CPU 92% passed the default 90% target'; fi
  [[ "$BOX_ROOM_WHY" == *'cpu 92/90%'* ]] || fail "CPU 92% refusal omitted CPU and target: $BOX_ROOM_WHY"
  printf 'PASS normal CPU 87%% admits and CPU 92%% refuses with a CPU 92/90%% reason\n'
)
cpu_default_target_case
cache_reason_case() (
  local mem="$root/cache-meminfo" psi="$root/cache-psi" expected="runs 0/10 avail 3000MB reserve 2048MB effective 952MB full 0"
  printf 'MemAvailable: 3072000 kB\n' > "$mem"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$psi"
  export LUNA_PROC_MEMINFO="$mem" LUNA_PROC_PSI_MEMORY="$psi" LUNA_MIN=0 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_TARGET=101 LUNA_CPU_BUSY_AT="$SECONDS" LUNA_CPU_BUSY_VALUE=95 AGENT_WORKER_MEM_HIGH=2G
  source "$bin/luna-capacity.sh"
  codex_runs() { echo 0; }
  cpu_busy() { echo 95; }
  declare -A TICK_PRIORITY_ADMISSION_CACHE=()
  TICK_DISPATCH_PENDING_ACTIVE=true
  if priority_admission_has_room normal 0; then fail 'low-memory admission unexpectedly opened'; fi
  [[ "${BOX_ROOM_WHY:-}" == "$expected" ]] || fail "initial admission reason: got ${BOX_ROOM_WHY:-}, want $expected"
  printf 'MemAvailable: 6144000 kB\n' > "$mem"
  if priority_admission_has_room normal 0; then fail 'cached low-memory admission unexpectedly reopened'; fi
  [[ "${BOX_ROOM_WHY:-}" == "$expected" ]] || fail "cached admission reason: got ${BOX_ROOM_WHY:-}, want $expected"
)
cache_reason_case
# The CPU sample (2 s) is reused within LUNA_CPU_SAMPLE_TTL seconds; the memory check still reads fresh each call.
cpu_sample_reuse_case() (
  local mem="$root/reuse-meminfo" psi="$root/reuse-psi" samples="$root/reuse-samples"
  printf 'MemAvailable: 6144000 kB\n' > "$mem"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$psi"
  export LUNA_PROC_MEMINFO="$mem" LUNA_PROC_PSI_MEMORY="$psi" LUNA_PRIORITY=normal LUNA_AGE_ADMIT_SECONDS=1200 LUNA_MIN=0 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_TARGET=90 LUNA_CPU_SAMPLE_TTL=10
  unset LUNA_CPU_BUSY_AT LUNA_CPU_BUSY_VALUE
  source "$bin/luna-capacity.sh"
  codex_runs() { echo 0; }
  cpu_busy() { echo x >> "$samples"; echo 50; }
  samples_taken() { if [[ -f "$samples" ]]; then wc -l < "$samples"; else echo 0; fi; }
  SECONDS=100
  box_has_room 0 || fail 'first call refused'
  SECONDS=105
  box_has_room 0 || fail 'call within the TTL refused'
  [[ "$(samples_taken)" == 1 ]] || fail "cpu_busy ran $(samples_taken) times within the TTL, want 1"
  printf 'MemAvailable: 1024 kB\n' > "$mem"
  SECONDS=106
  if box_has_room 0; then fail 'low memory admitted within the TTL: memory must stay fresh'; fi
  printf 'MemAvailable: 6144000 kB\n' > "$mem"
  SECONDS=111
  box_has_room 0 || fail 'call after the TTL refused'
  [[ "$(samples_taken)" == 2 ]] || fail "cpu_busy ran $(samples_taken) times after the TTL, want 2"
)
cpu_sample_reuse_case
# Worker slice budget (11-19): one worker peak must fit under memory.high, for every tier including hotfix.
slice_budget_case() (
  local mem="$root/slice-meminfo" psi="$root/slice-psi" sl="$root/slice"
  mkdir -p "$sl"; echo 3221225472 > "$sl/memory.high"
  printf 'MemAvailable: 6144000 kB\n' > "$mem"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$psi"
  export LUNA_PROC_MEMINFO="$mem" LUNA_PROC_PSI_MEMORY="$psi" LUNA_MIN=2 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_TARGET=101 LUNA_WORKER_SLICE_DIR="$sl"
  source "$bin/luna-capacity.sh"
  codex_runs() { echo 0; }
  cpu_busy() { echo 95; }
  echo $(( 2400 * 1048576 )) > "$sl/memory.current"
  if LUNA_PRIORITY=hotfix box_has_room 0; then fail 'a start with 672 MB left under the slice high was admitted'; fi
  [[ "$BOX_ROOM_WHY" == 'worker slice 672MB left under memory.high < 800MB worker peak backend=- source=interim' ]] || fail "slice reason: $BOX_ROOM_WHY"
  echo $(( 1000 * 1048576 )) > "$sl/memory.current"
  box_has_room 0 || fail "a start with 2072 MB left under the slice high was refused: $BOX_ROOM_WHY"
  # Row 987: page cache in memory.current does not count; anon+shmem from memory.stat does.
  echo $(( 3000 * 1048576 )) > "$sl/memory.current"
  printf 'anon %s\nfile %s\nshmem %s\n' $(( 100 * 1048576 )) $(( 2900 * 1048576 )) 0 > "$sl/memory.stat"
  box_has_room 0 || fail "2900 MB of page cache refused a start: $BOX_ROOM_WHY"
  printf 'anon %s\nfile 0\nshmem %s\n' $(( 2000 * 1048576 )) $(( 400 * 1048576 )) > "$sl/memory.stat"
  if box_has_room 0; then fail 'anon+shmem 2400 MB (672 MB left) was admitted'; fi
  rm -f "$sl/memory.stat"
  echo max > "$sl/memory.high"
  box_has_room 0 || fail 'memory.high=max must not refuse'
)
slice_budget_case
slice_shmem_refusal_reason_case() (
  local mem="$root/shmem-meminfo" psi="$root/shmem-psi" sl="$root/shmem-slice"
  mkdir -p "$sl"
  printf '%s\n' "$((3072 * 1048576))" > "$sl/memory.high"
  printf '%s\n' "$((2600 * 1048576))" > "$sl/memory.current"
  printf 'anon %s\nfile 0\nshmem %s\n' "$((2000 * 1048576))" "$((513 * 1048576))" > "$sl/memory.stat"
  printf 'MemAvailable: 6144000 kB\n' > "$mem"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$psi"
  export LUNA_PROC_MEMINFO="$mem" LUNA_PROC_PSI_MEMORY="$psi" LUNA_WORKER_SLICE_DIR="$sl" LUNA_WORKER_PEAK_MB=800
  export LUNA_MIN=0 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_TARGET=101
  source "$bin/luna-capacity.sh"
  codex_runs() { echo 0; }
  cpu_busy() { echo 95; }
  if box_has_room 0; then fail 'a 472MB worker-slice remainder with 513MB shmem was admitted'; fi
  [[ "$BOX_ROOM_WHY" == *'slice shmem 513MB'* ]] || fail "slice-room refusal omitted shmem: $BOX_ROOM_WHY"
)
slice_shmem_refusal_reason_case
growth_gap_case() (
  local gate_home="$root/growth-agent" scopes="$root/growth-scopes" scope
  scope="$scopes/luna-growth.scope"
  mkdir -p "$gate_home/locks" "$scope"
  printf 'MemAvailable: %s kB\n' "$((5000 * 1024))" > "$root/growth-meminfo"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$root/growth-psi"
  printf '%s\n' "$((1190 * 1048576))" > "$scope/memory.current"
  printf 'anon %s\nfile %s\nshmem 0\n' "$((63 * 1048576))" "$((1127 * 1048576))" > "$scope/memory.stat"
  printf '%s\n' '{"backend":"luna","memory_peak_mb":256}' > "$gate_home/locks/execution-memory-peaks-backend.jsonl"
  export AGENT_HOME="$gate_home" LUNA_WORKER_SLICE_DIR="$scopes" LUNA_PROC_MEMINFO="$root/growth-meminfo"
  export LUNA_PROC_PSI_MEMORY="$root/growth-psi" LUNA_MIN=0 LUNA_MAX=10 LUNA_ADMIT_AVAIL_MB=4200 LUNA_ADMIT_AVAIL_UNTIL=2099-01-01T00:00:00Z LUNA_CPU_TARGET=101
  source "$bin/luna-capacity.sh"
  codex_runs() { echo 0; }
  cpu_busy() { echo 95; }
  if box_has_room 0 luna; then fail 'page cache reduced the growth gap and admitted a worker'; fi
  [[ "$BOX_ROOM_WHY" == 'runs 0/10 avail 5000MB reserve 512MB effective 4039MB full 0' ]] || fail "growth gap admission reason: $BOX_ROOM_WHY"
)
growth_gap_case

ticket_admission_cases() {
  local slots="$root/ticket-slots" hotfix normal now old_file new_file stale_file stale_pid log
  mkdir -p "$slots"
  source "$bin/luna-capacity.sh"
  box_calls=0
  box_has_room() { box_calls=$((box_calls + 1)); return 0; }
  now=$(date +%s)

  hotfix="$slots/wait-hotfix-$$"; normal="$slots/wait-normal-$$"
  printf '%s\n' "$((now - 30))" > "$hotfix"; printf '%s\n' "$((now - 20))" > "$normal"
  log="$root/ticket-yields.log"; : > "$log"; unset LUNA_WAIT_LOG_AT
  if luna_waiter_has_room "$slots" "$normal" normal 0 2>>"$log"; then fail 'ordinary waiter passed a live hotfix ticket'; fi
  [[ "${LUNA_WAIT_AHEAD:-}" == "${hotfix##*/}" && "$box_calls" == 0 ]] || fail "hotfix ticket did not block before capacity check: ahead=${LUNA_WAIT_AHEAD:-} calls=$box_calls"
  if luna_waiter_has_room "$slots" "$normal" normal 0 2>>"$log"; then fail 'ordinary waiter passed a live hotfix ticket on a later poll'; fi
  [[ "$(grep -Fc 'capacity gate yield waiter=' "$log")" == 1 ]] || fail "ticket yield was not logged exactly once within a minute: $(tail -n 4 "$log")"
  grep -Fq "waiter=${normal##*/} ahead=${hotfix##*/}" "$log" || fail 'ticket yield log omitted waiter keys'
  grep -Fq 'capacity gate queued BOX_ROOM_WHY=fifo' "$log" || fail 'ticket yield omitted the FIFO wait reason'

  rm -rf -- "$slots"; mkdir -p "$slots"
  low="$slots/wait-low-$$"; normal="$slots/wait-normal-$$"
  printf '%s\n' "$((now - 30))" > "$low"; printf '%s\n' "$((now - 20))" > "$normal"
  box_calls=0
  luna_waiter_has_room "$slots" "$normal" normal 0 || fail 'normal waiter was blocked by an older low-priority ticket'
  [[ "$box_calls" == 1 ]] || fail "normal waiter did not reach capacity check ahead of low priority: calls=$box_calls"

  rm -rf -- "$slots"; mkdir -p "$slots"
  sleep 30 & ticket_pid=$!
  old_file="$slots/wait-normal-$ticket_pid"; new_file="$slots/wait-normal-$$"
  printf '%s\n' "$((now - 30))" > "$old_file"; printf '%s\n' "$((now - 20))" > "$new_file"
  box_calls=0
  luna_waiter_has_room "$slots" "$old_file" normal 0 || fail 'older ordinary waiter did not win'
  [[ "$box_calls" == 1 ]] || fail "older waiter did not reach capacity check: calls=$box_calls"
  if luna_waiter_has_room "$slots" "$new_file" normal 0; then fail 'younger ordinary waiter passed an older ticket'; fi
  [[ "${LUNA_WAIT_AHEAD:-}" == "${old_file##*/}" && "$box_calls" == 1 ]] || fail "older ticket did not block younger waiter: ahead=${LUNA_WAIT_AHEAD:-} calls=$box_calls"
  kill "$ticket_pid" 2>/dev/null || :; wait "$ticket_pid" 2>/dev/null || :; ticket_pid=""

  rm -rf -- "$slots"; mkdir -p "$slots"
  stale_pid=$(($(cat /proc/sys/kernel/pid_max) + 1))
  stale_file="$slots/wait-hotfix-$stale_pid"; normal="$slots/wait-normal-$$"
  printf '%s\n' "$((now - 30))" > "$stale_file"; printf '%s\n' "$((now - 20))" > "$normal"
  box_calls=0
  luna_waiter_has_room "$slots" "$normal" normal 0 || fail 'stale hotfix ticket blocked ordinary waiter'
  [[ ! -e "$stale_file" && "$box_calls" == 1 ]] || fail 'stale hotfix ticket was not dropped before admission'

  rm -rf -- "$slots"; mkdir -p "$slots"
  hotfix="$slots/wait-hotfix-$$"; printf '%s\n' "$now" > "$hotfix"; box_calls=0
  luna_waiter_has_room "$slots" "$hotfix" hotfix 0 || fail 'uncontended hotfix waiter was refused'
  [[ "$box_calls" == 1 ]] || fail "uncontended hotfix did not reach capacity check: calls=$box_calls"
}
ticket_admission_cases
write_gate_version() {
  local version="$2" result="$3" file="$1/engine/bin/luna-capacity.sh"
  mkdir -p "${file%/*}"
  cp "$bin/luna-capacity.sh" "$file"
  cat >> "$file" <<EOF
luna_waiter_has_room() {
  printf '%s\\n' '$version' >> "\$LUNA_GATE_CALLS"
  return $result
}
EOF
}
install_reload_stubs() {
  local d="$root/reload-bin"; mkdir -p "$d"
  cat > "$d/command-shim" <<'EOF'
#!/bin/bash
name=${0##*/}
if [[ -e ${LUNA_EXTERNAL_COMMAND_CAPTURE:-} ]]; then
  printf '%s\n' "$name" >> "$LUNA_EXTERNAL_COMMAND_LOG"
fi
real_command=$(PATH=/usr/bin:/bin type -P "$name") || exit 127
exec "$real_command" "$@"
EOF
  chmod +x "$d/command-shim"
  for command_name in awk bash cat date grep jq mkdir mkfifo mv python3 readlink rm sed sort stat tail touch; do
    if command -v "$command_name" >/dev/null 2>&1; then ln -sf command-shim "$d/$command_name"; fi
  done
  cat > "$d/codex" <<'EOF'
#!/usr/bin/env bash
printf 'started\n' >> "$LUNA_STARTED"
EOF
  cat > "$d/zcode" <<'EOF'
#!/usr/bin/env bash
printf 'started\n' >> "$LUNA_STARTED"
EOF
  cat > "$d/systemd-run" <<'EOF'
#!/usr/bin/env bash
while (($#)); do [[ "$1" == -- ]] && { shift; exec "$@"; }; shift; done
exit 90
EOF
  cat > "$d/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$d/codex" "$d/zcode" "$d/systemd-run" "$d/systemctl"
  RELOAD_STUB_BIN="$d"
}
wait_for_lines() {
  local file="$1" count="$2" lines
  for _ in {1..200}; do
    if [[ -f "$file" ]]; then
      lines=$(wc -l < "$file")
      (( lines >= count )) && return 0
    fi
    sleep .01
  done
  return 1
}
wait_for_file() {
  local file="$1"
  for _ in {1..500}; do [[ -e "$file" ]] && return 0; sleep .01; done
  return 1
}
start_gate_waiter() {
  local case_root="$1" key="$2" backend="${3:-luna}"
  env AGENT_HOME="$case_root/agent" LUNA_GATE_CALLS="$case_root/calls" LUNA_STARTED="$case_root/started" \
    WORKER_SCRATCH_ROOT="$case_root/scratch" LUNA_SLOTS="$case_root/slots" LUNA_WAIT_SECONDS=.1 LUNA_GATE_RELOAD_SECONDS=0 \
    ZC_OUT_ROOT="$case_root/scratch/luna" ZF_ZCODE_BIN="$RELOAD_STUB_BIN/zcode" \
    PATH="$RELOAD_STUB_BIN:$PATH" "$bin/$backend" "$key" "$case_root" "$case_root/prompt" \
    >"$case_root/waiter.log" 2>&1 &
  reload_pid=$!
}
wake_gate_waiter() {
  local fifo="$1/slots/capacity-wake.fifo"
  for _ in {1..200}; do
    if [[ -p "$fifo" ]]; then printf '\n' > "$fifo"; return 0; fi
    sleep .01
  done
  return 1
}
prepare_gate_case() {
  local case_root="$1"
  mkdir -p "$case_root/agent" "$case_root/scratch" "$case_root/slots"
  printf 'Reply with one word.\n' > "$case_root/prompt"
}
live_gate_reload_case() {
  local backend="${1:-luna}" case_root="$root/reload-success-${1:-luna}" \
    engine_a="$root/reload-success-${1:-luna}/engine-versions/A/engine" \
    engine_b="$root/reload-success-${1:-luna}/engine-versions/B/engine" resolved_b key="reload-${1:-luna}"
  prepare_gate_case "$case_root"; install_reload_stubs
  write_gate_version "${engine_a%/engine}" A 1
  write_gate_version "${engine_b%/engine}" B 0
  ln -s "$engine_a" "$case_root/agent/engine-live"
  start_gate_waiter "$case_root" "$key" "$backend"
  wait_for_lines "$case_root/calls" 1 || fail "$backend did not call version A gate"
  [[ -z "$(cat "$case_root/started" 2>/dev/null || :)" ]] || fail 'version A unexpectedly started the run'
  ln -sfn "$engine_b" "$case_root/agent/engine-live"
  wake_gate_waiter "$case_root" || fail "$backend did not create its waiter sleep signal"
  wait_for_file "$case_root/started" || fail "$backend did not start after the live gate changed to B"
  [[ "$(sed -n '2p' "$case_root/scratch/luna/$key/gate-wait")" == admitted ]] || fail "$backend did not mark gate admission before worker setup"
  wait "$reload_pid" || fail "$backend failed after the live gate admitted the run"; reload_pid=""
  [[ "$(cat "$case_root/calls")" == $'A\nB' ]] || fail "$backend did not admit on the first poll after reloading B: $(cat "$case_root/calls")"
  resolved_b=$(readlink -f -- "$engine_b/bin/luna-capacity.sh")
  grep -Fq "luna: gate reloaded from $resolved_b" "$case_root/waiter.log" || fail "$backend did not log the resolved B gate path"
}
broken_live_gate_case() {
  local case_root="$root/reload-broken" engine_a="$root/reload-broken/engine-versions/A/engine" \
    engine_b="$root/reload-broken/engine-versions/B/engine"
  prepare_gate_case "$case_root"
  write_gate_version "${engine_a%/engine}" A 1
  mkdir -p "$engine_b/bin"
  cat > "$engine_b/bin/luna-capacity.sh" <<'EOF'
luna_waiter_has_room() { printf 'broken\n' >> "$LUNA_GATE_CALLS"; return 0; }
false
EOF
  ln -s "$engine_a" "$case_root/agent/engine-live"
  start_gate_waiter "$case_root" reload-broken
  wait_for_lines "$case_root/calls" 1 || fail 'luna did not call version A gate before the broken reload'
  ln -sfn "$engine_b" "$case_root/agent/engine-live"
  wake_gate_waiter "$case_root" || fail 'luna did not create its waiter sleep signal before broken reload'
  wait_for_lines "$case_root/calls" 2 || fail 'luna did not continue calling A after B failed to source'
  kill -0 "$reload_pid" 2>/dev/null || fail 'luna exited after the live gate failed to source'
  [[ "$(cat "$case_root/calls")" == $'A\nA' ]] || fail "broken B replaced A gate functions: $(cat "$case_root/calls")"
  [[ ! -e "$case_root/started" ]] || fail 'broken B admitted the run'
  kill "$reload_pid" 2>/dev/null || :; wait "$reload_pid" 2>/dev/null || :; reload_pid=""
}
unchanged_gate_wake_case() {
  local case_root="$root/reload-unchanged" engine_a="$root/reload-unchanged/engine-versions/A/engine" \
    command_name command_count=0 fifo="$root/reload-unchanged/slots/capacity-wake.fifo" fifo_ready=0
  prepare_gate_case "$case_root"; install_reload_stubs
  write_gate_version "${engine_a%/engine}" A 1
  ln -s "$engine_a" "$case_root/agent/engine-live"
  printf 'LUNA_ADMIT_AVAIL_MB=4096\n' > "$case_root/agent/engine.env"
  : > "$case_root/commands"
  export LUNA_EXTERNAL_COMMAND_LOG="$case_root/commands" LUNA_EXTERNAL_COMMAND_CAPTURE="$case_root/capture"
  start_gate_waiter "$case_root" reload-unchanged
  wait_for_lines "$case_root/calls" 1 || fail 'unchanged-gate waiter did not call version A'
  for _ in {1..200}; do [[ -p "$fifo" ]] && { fifo_ready=1; break; }; sleep .01; done
  (( fifo_ready )) || fail 'unchanged-gate waiter did not create its wake fifo'
  : > "$case_root/capture"
  printf '\n' > "$fifo"
  wait_for_lines "$case_root/calls" 2 || fail 'unchanged-gate waiter did not complete its next wake'
  rm -f -- "$case_root/capture"
  while IFS= read -r command_name; do command_count=$((command_count + 1)); done < "$case_root/commands"
  (( command_count <= 1 )) || fail "unchanged-gate wake started $command_count external commands: $(cat "$case_root/commands")"
  [[ "$(cat "$case_root/calls")" == $'A\nA' ]] || fail 'unchanged-gate waiter changed the active gate'
  kill "$reload_pid" 2>/dev/null || :; wait "$reload_pid" 2>/dev/null || :; reload_pid=""
  unset LUNA_EXTERNAL_COMMAND_LOG LUNA_EXTERNAL_COMMAND_CAPTURE
  printf 'PASS unchanged gate wake starts at most one external command (%s observed)\n' "$command_count"
}
env_file_reload_case() {
  local case_root="$root/reload-env" waiter_pid recorded_pid
  mkdir -p "$case_root/agent/locks"
  printf 'LUNA_ADMIT_AVAIL_MB=4096\nLUNA_ADMIT_AVAIL_UNTIL=2099-01-01T00:00:00Z\nLUNA_CPU_TARGET=$(touch "$LUNA_RELOAD_EXECUTED")\nNOT_LUNA=from-file\n' > "$case_root/agent/engine.env"
  printf 'MemAvailable: 6144000 kB\n' > "$case_root/meminfo"
  printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$case_root/psi"
  printf '%s 90\n' "$(date +%s)" > "$case_root/agent/locks/luna-host-cpu.sample"
  cat > "$case_root/waiter.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
unset LUNA_ENV_FILE NOT_LUNA
source "$LUNA_CAPACITY_FILE"
codex_runs() { echo 0; }
cpu_busy() { echo 90; }
for _ in {1..300}; do
  luna_reload_live_gate
  if declare -F luna_reload_gate_env >/dev/null 2>&1; then luna_reload_gate_env; fi
  [[ "$LUNA_CPU_TARGET" == 101 && -z "${NOT_LUNA:-}" && ! -e "$LUNA_RELOAD_EXECUTED" ]] || exit 2
  if box_has_room; then
    printf '%s\n' "$BASHPID" > "$LUNA_RELOAD_ADMITTED"
    exit 0
  fi
  : > "$LUNA_RELOAD_BLOCKED"
  sleep 0.01
done
exit 1
EOF
  chmod +x "$case_root/waiter.sh"
  env AGENT_HOME="$case_root/agent" LUNA_CAPACITY_FILE="$bin/luna-capacity.sh" \
    LUNA_PROC_MEMINFO="$case_root/meminfo" LUNA_PROC_PSI_MEMORY="$case_root/psi" \
    LUNA_RELOAD_BLOCKED="$case_root/blocked" LUNA_RELOAD_ADMITTED="$case_root/admitted" \
    LUNA_RELOAD_EXECUTED="$case_root/executed" \
    LUNA_ADMIT_AVAIL_MB=4096 LUNA_CPU_TARGET=101 LUNA_MIN=0 LUNA_MAX=10 \
    "$case_root/waiter.sh" > "$case_root/waiter.log" 2>&1 &
  reload_pid=$!
  waiter_pid=$reload_pid
  wait_for_file "$case_root/blocked" || fail 'env waiter did not block below the initial LUNA_ADMIT_AVAIL_MB'
  [[ ! -e "$case_root/admitted" ]] || fail 'env waiter passed its initial memory threshold'
  printf 'LUNA_ADMIT_AVAIL_MB=3328\nLUNA_CPU_TARGET=$(touch "$LUNA_RELOAD_EXECUTED")\nNOT_LUNA=from-file\n' > "$case_root/agent/engine.env"
  wait_for_file "$case_root/admitted" || fail 'env waiter did not admit after the threshold was lowered'
  wait "$reload_pid" || fail 'env waiter failed after admission'; reload_pid=""
  recorded_pid=$(<"$case_root/admitted")
  [[ "$recorded_pid" == "$waiter_pid" ]] || fail 'env waiter was restarted instead of admitting in place'
  [[ ! -e "$case_root/executed" ]] || fail 'env waiter executed command substitution from engine.env'
}
live_gate_reload_case luna
live_gate_reload_case zc
broken_live_gate_case
unchanged_gate_wake_case
env_file_reload_case
for f in "$bin/luna" "$bin/zc"; do
  case "${f##*/}" in luna) gate_backend=luna ;; *) gate_backend=zc ;; esac
  grep -Fq "if luna_waiter_has_room \"\$slots\" \"\$wait_f\" \"\$prio\" \"\$SECONDS\" $gate_backend; then" "$f" || fail "$(basename "$f") does not use ticket-ordered admission naming its backend"
  grep -Fq 'luna_reload_live_gate' "$f" || fail "$(basename "$f") does not reload the live gate"
  grep -Fq 'luna_reload_gate_env' "$f" || fail "$(basename "$f") does not reload host LUNA settings while waiting"
  grep -Fq 'luna_wait_backoff "$wait_attempt"' "$f" || fail "$(basename "$f") does not use shared waiter backoff"
  grep -Fq 'luna_waiter_sleep "$slots" "$LUNA_WAIT_DELAY"' "$f" || fail "$(basename "$f") does not use the in-shell waiter sleep"
done
grep -Fq 'matt_codex_context_prepare "$run_cwd"' "$bin/luna" || fail 'luna does not select the accepted Codex instruction context'
grep -Fq 'matt_codex_prompt_input "$prompt" "$run_cwd" "$MATT_CODEX_CONTEXT_ROOT"' "$bin/luna" || fail 'luna does not pass the candidate checkout explicitly when its instructions are unaccepted'
echo "ok - ticket admission orders hotfix > opt > normal > low then FIFO; stale tickets drop; uncontended hotfix admitted"

remote_root="$root/fake-remote"
local_root="$root/remote-fallback"
pidfile_release_root="$local_root"
mkdir -p "$remote_root/proc/pressure" "$remote_root/home" "$local_root/bin" "$local_root/scratch/tmp"
printf '0.1 0.1 0.1 1/1 1\n' > "$remote_root/proc/loadavg"
printf 'processor\t: 0\n' > "$remote_root/proc/cpuinfo"
printf 'MemAvailable: 4194304 kB\n' > "$remote_root/proc/meminfo"
printf 'some avg10=20 avg60=61 avg300=61 total=1\n' > "$remote_root/proc/pressure/cpu"
printf 'MemAvailable: 6144000 kB\n' > "$local_root/meminfo"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$local_root/psi"
printf 'cpu 100 0 0 900 0 0 0 0\n' > "$local_root/stat"
cat > "$local_root/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
while [[ ${1:-} == -o ]]; do shift 2; done
shift
cd "$ZF_TEST_REMOTE_ROOT"
export HOME="$ZF_TEST_REMOTE_ROOT/home" ZF_WORKER_REMOTE_PROC_ROOT="$ZF_TEST_REMOTE_ROOT/proc"
exec bash -c "$*"
EOF
cat > "$local_root/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "$SYSTEMD_RUN_ARGS"
if [[ -n ${PIDFILE_TEST_RUN_PIDS:-} ]]; then
  run_start_ticks=$(awk '{print $22}' "/proc/$BASHPID/stat")
  printf '%s %s %s\n' "$BASHPID" "$PPID" "$run_start_ticks" > "$PIDFILE_TEST_RUN_PIDS"
fi
while (($#)) && [[ $1 != -- ]]; do shift; done
[[ ${1:-} == -- ]] && shift
exec "$@"
EOF
cat > "$local_root/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$local_root/bin/codex" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
output=
while (($#)); do
  if [[ $1 == -o && $# -gt 1 ]]; then output=$2; shift 2; else shift; fi
done
printf '%s\n' '{"type":"local.event"}'
printf 'local fallback\n' > "$output"
if [[ -n ${PIDFILE_TEST_BACKEND_STARTED:-} ]]; then
  : > "$PIDFILE_TEST_BACKEND_STARTED"
  for _ in {1..500}; do
    [[ -e $PIDFILE_TEST_RELEASE ]] && break
    sleep .01
  done
  [[ -e $PIDFILE_TEST_RELEASE ]] || exit 78
fi
EOF
cat > "$local_root/bin/zcode" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n ${PIDFILE_TEST_BACKEND_STARTED:-} ]]; then
  : > "$PIDFILE_TEST_BACKEND_STARTED"
  for _ in {1..500}; do
    [[ -e $PIDFILE_TEST_RELEASE ]] && break
    sleep .01
  done
  [[ -e $PIDFILE_TEST_RELEASE ]] || exit 78
fi
printf '%s\n' '{"type":"result","response":"local fallback"}'
EOF
chmod +x "$local_root/bin/ssh" "$local_root/bin/systemd-run" "$local_root/bin/systemctl" "$local_root/bin/codex" "$local_root/bin/zcode"
scope_timeout_case() { awk -v wanted="TimeoutStopSec=$2" '$0 == "-p" { pair=1; next } pair { if ($0 == wanted) found=1; pair=0 } END { exit !found }' "$3" || fail "$1 scope missing -p TimeoutStopSec=$2"; printf '%s scope stop timeout: -p TimeoutStopSec=%s\n' "$1" "$2"; }
ln -s "$(command -v node)" "$local_root/bin/node"
mkdir -p "$local_root/home" "$local_root/agent-home" "$local_root/worktree"
git -C "$local_root/worktree" init -q
git -C "$local_root/worktree" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm initial
: > "$local_root/prompt"
pidfile_luna_run_file="$local_root/luna-systemd-run.pids"
env HOME="$local_root/home" AGENT_HOME="$local_root/agent-home" PATH="$local_root/bin:/usr/bin:/bin" \
  SYSTEMD_RUN_ARGS="$local_root/luna-systemd-run.args" \
  PIDFILE_TEST_RUN_PIDS="$pidfile_luna_run_file" \
  PIDFILE_TEST_RELEASE="$local_root/luna.release" PIDFILE_TEST_BACKEND_STARTED="$local_root/luna.started" \
  WORKER_SCRATCH_ROOT="$local_root/scratch" ZF_WORKER_HOST=remote-one ZF_WORKER_REMOTE_ROOT="$remote_root/root" \
  ZF_TEST_REMOTE_ROOT="$remote_root" ZF_WORKER_SSH_CONNECT_TIMEOUT=1 LUNA_MIN=2 \
  LUNA_PROC_MEMINFO="$local_root/meminfo" LUNA_PROC_PSI_MEMORY="$local_root/psi" LUNA_PROC_STAT="$local_root/stat" \
  LUNA_WORKER_SLICE_DIR="$local_root/no-slice" "$bin/luna" fallback "$local_root/worktree" "$local_root/prompt" \
  > "$local_root/stdout" 2> "$local_root/stderr" &
pidfile_launcher_pid=$!
wait_for_file "$local_root/scratch/luna/fallback/wrapper.pid" || fail 'luna did not write wrapper.pid'
wait_for_file "$local_root/scratch/luna/fallback/codex.pid" || fail 'luna did not write codex.pid'
wait_for_file "$pidfile_luna_run_file" || fail 'luna systemd-run stub did not record its host pid and parent'
wait_for_file "$local_root/luna.started" || fail 'luna backend did not start'
[[ "$(cat "$local_root/scratch/luna/fallback/wrapper.pid")" == "$pidfile_launcher_pid" ]] || fail 'luna wrapper.pid is not the host launcher pid'
read -r systemd_host_pid systemd_parent_pid systemd_start_ticks < "$pidfile_luna_run_file"
luna_codex_pid=$(cat "$local_root/scratch/luna/fallback/codex.pid")
[[ "$luna_codex_pid" == "$systemd_host_pid" || "$luna_codex_pid" == "$systemd_parent_pid" ]] \
  || fail "luna codex.pid=$luna_codex_pid is not its host systemd-run process or parent ($systemd_host_pid $systemd_parent_pid)"
assert_host_pid "$(cat "$local_root/scratch/luna/fallback/wrapper.pid")" 'luna wrapper.pid'
assert_host_pid "$(cat "$local_root/scratch/luna/fallback/codex.pid")" 'luna codex.pid'
assert_host_pid "$systemd_host_pid" 'luna systemd-run pid'
touch "$local_root/luna.release"
if ! wait "$pidfile_launcher_pid"; then fail "luna local fallback failed: $(cat "$local_root/stderr")"; fi
pidfile_launcher_pid=""
grep -Fq 'CPU PSI some avg60 61 is above 60' "$local_root/stderr" || fail 'remote refusal did not report the CPU PSI reason'
grep -Fq 'is missing or not writable' "$local_root/stderr" || fail 'remote refusal did not report the missing run root'
grep -Fq 'falling back to local capacity gate' "$local_root/stderr" || fail 'remote refusal did not fall back to local admission'
grep -Fq 'local.event' "$local_root/scratch/luna/fallback/events.jsonl" || fail 'local worker did not run after remote refusal'
[[ "$(cat "$local_root/scratch/luna/fallback/cwd")" == "$local_root/worktree" ]] || fail 'luna did not record the requested worker cwd'
[[ ! -e "$remote_root/root/fallback" ]] || fail 'remote refusal created a remote clone'
scope_timeout_case luna 15 "$local_root/luna-systemd-run.args"
env HOME="$local_root/home" AGENT_HOME="$local_root/agent-home" PATH="$local_root/bin:/usr/bin:/bin" \
  SYSTEMD_RUN_ARGS="$local_root/luna-override-systemd-run.args" ZF_WORKER_SCOPE_STOP_SEC=40 \
  WORKER_SCRATCH_ROOT="$local_root/scratch" LUNA_MIN=2 LUNA_PROC_MEMINFO="$local_root/meminfo" LUNA_PROC_PSI_MEMORY="$local_root/psi" LUNA_PROC_STAT="$local_root/stat" \
  LUNA_WORKER_SLICE_DIR="$local_root/no-slice" "$bin/luna" fallback-override "$local_root/worktree" "$local_root/prompt" \
  > "$local_root/override-stdout" 2> "$local_root/override-stderr" \
  || fail "luna override failed: $(cat "$local_root/override-stderr")"
scope_timeout_case luna 40 "$local_root/luna-override-systemd-run.args"
echo 'ok - remote gate refusal reports its reason and falls back when local capacity admits'
pidfile_zc_run_file="$local_root/zc-systemd-run.pids"
env HOME="$local_root/home" AGENT_HOME="$local_root/agent-home" PATH="$local_root/bin:/usr/bin:/bin" \
  SYSTEMD_RUN_ARGS="$local_root/zc-systemd-run.args" \
  PIDFILE_TEST_RUN_PIDS="$pidfile_zc_run_file" \
  PIDFILE_TEST_RELEASE="$local_root/zc.release" \
  PIDFILE_TEST_BACKEND_STARTED="$local_root/zc.started" \
  WORKER_SCRATCH_ROOT="$local_root/scratch" ZC_OUT_ROOT="$local_root/scratch/luna" ZF_ZCODE_BIN="$local_root/bin/zcode" \
  LUNA_MIN=2 LUNA_PROC_MEMINFO="$local_root/meminfo" LUNA_PROC_PSI_MEMORY="$local_root/psi" LUNA_PROC_STAT="$local_root/stat" \
  LUNA_WORKER_SLICE_DIR="$local_root/no-slice" "$bin/zc" fallback-zc "$local_root/worktree" "$local_root/prompt" \
  > "$local_root/zc-stdout" 2> "$local_root/zc-stderr" &
pidfile_launcher_pid=$!
wait_for_file "$local_root/scratch/luna/fallback-zc/wrapper.pid" || fail 'zc did not write wrapper.pid'
wait_for_file "$local_root/scratch/luna/fallback-zc/codex.pid" || fail 'zc did not write codex.pid'
wait_for_file "$pidfile_zc_run_file" || fail 'zc systemd-run stub did not record its host pid and parent'
wait_for_file "$local_root/zc.started" || fail 'zc backend did not start'
[[ "$(cat "$local_root/scratch/luna/fallback-zc/wrapper.pid")" == "$pidfile_launcher_pid" ]] || fail 'zc wrapper.pid is not the host launcher pid'
read -r systemd_host_pid systemd_parent_pid systemd_start_ticks < "$pidfile_zc_run_file"
[[ "$(cat "$local_root/scratch/luna/fallback-zc/codex.pid")" == "$systemd_host_pid" ]] || fail 'zc codex.pid is not the host systemd-run pid'
assert_host_pid "$(cat "$local_root/scratch/luna/fallback-zc/wrapper.pid")" 'zc wrapper.pid'
assert_host_pid "$(cat "$local_root/scratch/luna/fallback-zc/codex.pid")" 'zc codex.pid'
assert_host_pid "$systemd_host_pid" 'zc systemd-run pid'
touch "$local_root/zc.release"
if ! wait "$pidfile_launcher_pid"; then fail "zc local fallback failed: $(cat "$local_root/zc-stderr")"; fi
pidfile_launcher_pid=""
[[ "$(cat "$local_root/scratch/luna/fallback-zc/cwd")" == "$local_root/worktree" ]] || fail 'zc did not record the requested worker cwd'
scope_timeout_case zc 15 "$local_root/zc-systemd-run.args"
echo 'ok - zc records the requested worker cwd'
for launcher in "$bin/luna" "$bin/zc"; do
  grep -Eq 'unshare|bwrap|PrivateUsers' "$launcher" && fail "$(basename "$launcher") wraps workers in isolation: founder-policy zenoforge_no_sandbox_speed_first_2026_11_28 禁止给工人套隔离"
done
echo 'ok - local luna and zc pid files are host PIDs, with no isolation wrapper'

mkdir -p "$remote_root/writable-root" "$local_root/probe-bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$local_root/probe-bin/codex"; chmod +x "$local_root/probe-bin/codex"
env PATH="$local_root/probe-bin:$local_root/bin:/usr/bin:/bin" HOME="$local_root/home" ZF_TEST_REMOTE_ROOT="$remote_root" \
  ZF_WORKER_REMOTE_ROOT="$remote_root/writable-root" ZF_WORKER_SSH_CONNECT_TIMEOUT=1 \
  ZF_WORKER_REMOTE_MIN_MEM_MB=1 ZF_WORKER_REMOTE_MAX_CPU_PSI=100 \
  python3 "$bin/worker-remote.py" probe remote-one > "$local_root/probe.out" 2> "$local_root/probe.err" \
  || fail "remote probe refused a writable run root: $(cat "$local_root/probe.err")"
grep -Fq 'worker-host: admitted' "$local_root/probe.err" || fail 'remote probe did not admit a writable run root'
echo 'ok - remote probe admits a writable run root'
printf 'Active task: issue-596\n' >"$local_root/task-resume"
python3 - "$bin/worker-remote.py" "$local_root/worktree" "$local_root/prompt" "$local_root/worker-remote-runtime.tar" "$local_root/task-resume" <<'PY'
import pathlib
import runpy
import sys
import tarfile

script, repo, prompt, archive, task_resume = sys.argv[1:]
worker_remote = runpy.run_path(script)
worker_remote['make_payload'](pathlib.Path(repo), pathlib.Path(repo), prompt, '', 'namespace', 'main', pathlib.Path(archive), 'luna', 'default', task_resume)
with tarfile.open(archive) as payload:
    if payload.extractfile('task-resume.md').read() != b'Active task: issue-596\n':
        raise SystemExit('task resume was not preserved in the remote payload')
print('ok - remote runtime bundle preserves task resume')
PY
