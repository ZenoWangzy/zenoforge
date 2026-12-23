#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
root="$test_env_root/luna-capacity-waiters"
mkdir -p "$root" "$root/ready" "$root/home" "$root/head-slots" "$root/slots"
mkfifo "$root/slots/capacity-wake.fifo"
waiter_pids=()
cleanup() {
  local pid
  for pid in "${waiter_pids[@]}"; do kill "$pid" 2>/dev/null || :; done
  for pid in "${waiter_pids[@]}"; do wait "$pid" 2>/dev/null || :; done
  sleep 0.6
  rm -rf -- "$test_env_root"
}
trap cleanup EXIT
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
printf 'MemAvailable: 8192000 kB\n' > "$root/meminfo"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$root/psi"
printf '90\n' > "$root/cpu"
export LUNA_GATE_HOME="$root/home" LUNA_WORKER_SLICE_DIR="$root/no-slice"
export LUNA_PROC_MEMINFO="$root/meminfo" LUNA_PROC_PSI_MEMORY="$root/psi" LUNA_PROC_STAT="$root/proc-stat"
export LUNA_TEST_CPU_FILE="$root/cpu" LUNA_HEAD_COUNT_FILE="$root/head-count" LUNA_READY_DIR="$root/ready"
printf 'cpu 0 0 0 0 0 0 0 0\n' > "$LUNA_PROC_STAT"
export LUNA_PRIORITY=normal LUNA_MIN=0 LUNA_MAX=40 LUNA_ADMIT_AVAIL_MB=3328 LUNA_CPU_TARGET=85 LUNA_CPU_SAMPLE_INTERVAL=0.25
mkdir -p "$root/sampler-bin"
export LUNA_PROCESS_FORKS="$root/sampler-forks"
: > "$LUNA_PROCESS_FORKS"
: > "$LUNA_HEAD_COUNT_FILE"
cat > "$root/sampler-bin/head" <<'EOF'
#!/usr/bin/env bash
printf 'head\n' >> "$LUNA_PROCESS_FORKS"
count=0
read -r count < "$LUNA_HEAD_COUNT_FILE" || :
printf '%s\n' "$((count + 1))" > "$LUNA_HEAD_COUNT_FILE"
if (( count % 2 == 0 )); then
  printf 'cpu 0 0 0 0 0 0 0 0\n'
else
  read -r value < "$LUNA_TEST_CPU_FILE"
  idle=$((100 - value))
  printf 'cpu %s 0 0 %s 0 0 0 0\n' "$value" "$idle"
fi
EOF
cat > "$root/sampler-bin/mv" <<'EOF'
#!/usr/bin/env bash
printf 'mv\n' >> "$LUNA_PROCESS_FORKS"
exec /usr/bin/mv "$@"
EOF
cat > "$root/sampler-bin/sleep" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == 2 ]]; then
  printf 'sample-sleep\n' >> "$LUNA_PROCESS_FORKS"
  exec /usr/bin/sleep 0.01
fi
if [[ "${1:-}" == "$LUNA_CPU_SAMPLE_INTERVAL" ]]; then printf 'interval-sleep\n' >> "$LUNA_PROCESS_FORKS"; fi
exec /usr/bin/sleep "$@"
EOF
chmod +x "$root/sampler-bin/mv" "$root/sampler-bin/sleep" "$root/sampler-bin/head"
PATH="$root/sampler-bin:$PATH"
export PATH
cat > "$root/waiter.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$LUNA_CAPACITY_FILE"
slots="$1"
mkdir -p "$slots"
wait_f="$slots/wait-normal-$BASHPID"
printf '%s\n' "$EPOCHSECONDS" > "$wait_f"
luna_waiter_has_room "$slots" "$wait_f" normal 0 luna && exit 12
: > "$LUNA_READY_DIR/$BASHPID"
luna_waiter_sleep "$slots" 60
EOF
chmod +x "$root/waiter.sh"
export LUNA_CAPACITY_FILE="$engine/bin/luna-capacity.sh"
for i in {1..30}; do
  bash "$root/waiter.sh" "$root/slots" > "$root/waiter-$i.log" 2>&1 &
  waiter_pids+=("$!")
done
shopt -s nullglob
ready=()
for _ in {1..120}; do
  ready=("$root/ready"/*)
  ((${#ready[@]} == 30)) && break
  sleep 0.025
done
if (( ${#ready[@]} != 30 )); then
  for log in "$root"/waiter-*.log; do
    [[ -s "$log" ]] && { cat "$log" >&2; break; }
  done
  fail "${#ready[@]} of 30 simulated waiters reached the wait state"
fi
for _ in {1..120}; do
  [[ -s "$AGENT_HOME/locks/luna-host-cpu.sample" ]] && break
  sleep 0.025
done
[[ -s "$AGENT_HOME/locks/luna-host-cpu.sample" ]] || fail 'sampler did not publish the shared host CPU sample'
sleep 0.05
: > "$LUNA_HEAD_COUNT_FILE"
: > "$LUNA_PROCESS_FORKS"
for _ in {1..400}; do
  if read -r head_count < "$LUNA_HEAD_COUNT_FILE" \
    && [[ "$head_count" =~ ^[0-9]+$ ]] \
    && (( head_count % 2 == 0 )); then
    break
  fi
  sleep 0.025
done
mapfile -t sampler_forks < "$LUNA_PROCESS_FORKS"
if ! read -r head_count < "$LUNA_HEAD_COUNT_FILE" || [[ ! "${head_count:-}" =~ ^[0-9]+$ ]]; then
  fail 'CPU sampler did not publish a valid sample count after counter reset'
fi
(( head_count % 2 == 0 )) || fail "CPU sampler made an incomplete /proc/stat pair with $head_count head calls"
samples=$((head_count / 2))
(( samples <= 6 )) || fail "30 simulated waiters caused $samples CPU samples in one simulated minute; want at most 6"
(( ${#sampler_forks[@]} <= 30 )) || fail "one simulated minute caused ${#sampler_forks[@]} sampler utility forks; want at most 30"
(( samples + ${#sampler_forks[@]} <= 36 )) || fail "30 simulated waiters caused more than 36 measured sampler forks in one simulated minute"
source "$LUNA_CAPACITY_FILE"
head_wait="$root/head-slots/wait-normal-$BASHPID"
printf '%s\n' "$((EPOCHSECONDS - 100))" > "$head_wait"
printf '50\n' > "$root/cpu"
admitted=0
for _ in {1..120}; do
  if luna_waiter_has_room "$root/head-slots" "$head_wait" normal 0 luna; then admitted=1; break; fi
  sleep 0.025
done
(( admitted == 1 )) || fail 'head waiter stayed blocked after the shared host CPU sample fell below target'
export AGENT_HOME="$root/high-cpu-home" LUNA_GATE_HOME="$root/high-cpu-home"
mkdir -p "$LUNA_GATE_HOME/locks" "$root/high-cpu-slots"
source "$LUNA_CAPACITY_FILE"
printf '%s 90\n' "$EPOCHSECONDS" > "$LUNA_CPU_BUSY_FILE"
high_head="$root/high-cpu-slots/wait-normal-$BASHPID"
printf '%s\n' "$((EPOCHSECONDS - 100))" > "$high_head"
mkfifo "$root/high-cpu-slots/capacity-wake.fifo"
export LUNA_BOX_ROOM_CALLS="$root/box-room-calls"
: > "$LUNA_BOX_ROOM_CALLS"
box_has_room() { printf 'called\n' >> "$LUNA_BOX_ROOM_CALLS"; return 1; }
for _ in {1..5}; do
  luna_waiter_has_room "$root/high-cpu-slots" "$high_head" normal 0 luna && fail 'high CPU head unexpectedly entered the full capacity check'
  luna_waiter_sleep "$root/high-cpu-slots" 0.01
done
[[ ! -s "$LUNA_BOX_ROOM_CALLS" ]] || fail 'high CPU head spawned a full capacity check on a retry'
source "$LUNA_CAPACITY_FILE"
printf '%s 50\n' "$EPOCHSECONDS" > "$LUNA_CPU_BUSY_FILE"
export LUNA_FORKS="$root/room-forks" LUNA_PROC_PSI_MEMORY="$root/psi-blocked"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=20 avg60=20 avg300=20 total=0\n' > "$LUNA_PROC_PSI_MEMORY"
printf 'MemAvailable: 512000 kB\n' > "$root/meminfo"
mkdir -p "$root/fork-bin"
cat > "$root/fork-bin/awk" <<'EOF'
#!/usr/bin/env bash
printf 'awk %s\n' "$BASHPID" >> "$LUNA_FORKS"
exec /usr/bin/awk "$@"
EOF
chmod +x "$root/fork-bin/awk"
PATH="$root/fork-bin:$PATH"
export PATH
: > "$LUNA_FORKS"
codex_runs() { printf 'codex_runs %s\n' "$BASHPID" >> "$LUNA_FORKS"; printf '0\n'; }
worker_scope_runs() { printf 'worker_scope_runs %s\n' "$BASHPID" >> "$LUNA_FORKS"; printf '0\n'; }
slice_cpu_max() { printf 'slice_cpu_max %s\n' "$BASHPID" >> "$LUNA_FORKS"; }
slice_cpu_run_cap() { printf 'slice_cpu_run_cap %s\n' "$BASHPID" >> "$LUNA_FORKS"; }
slice_cpu_floor_run_cap() { printf 'slice_cpu_floor_run_cap %s\n' "$BASHPID" >> "$LUNA_FORKS"; }
slice_room_mb() { printf 'slice_room_mb %s\n' "$BASHPID" >> "$LUNA_FORKS"; }
luna_run_cap() { printf 'luna_run_cap %s\n' "$BASHPID" >> "$LUNA_FORKS"; printf '40\n'; }
LUNA_WAIT_ROOM_CHECK_AT=""
for _ in {1..60}; do
  luna_waiter_has_room "$root/high-cpu-slots" "$high_head" normal 0 luna || :
done
mapfile -t fork_calls < "$LUNA_FORKS"
(( ${#fork_calls[@]} == 5 )) || fail "60 blocked head polls spawned ${#fork_calls[@]} measured gate processes; want 5"
last_room_check=$LUNA_WAIT_ROOM_CHECK_AT
SECONDS=$((last_room_check + 30))
luna_waiter_has_room "$root/high-cpu-slots" "$high_head" normal 0 luna || :
mapfile -t fork_calls < "$LUNA_FORKS"
(( ${#fork_calls[@]} == 5 )) || fail 'blocked-check throttle expired before the 30-second backoff ceiling'
SECONDS=$((last_room_check + 31))
luna_waiter_has_room "$root/high-cpu-slots" "$high_head" normal 0 luna || :
mapfile -t fork_calls < "$LUNA_FORKS"
(( ${#fork_calls[@]} == 10 )) || fail "full capacity check did not refresh at 31 seconds: ${#fork_calls[@]} measured gate processes"
printf 'MemAvailable: 8192000 kB\n' > "$root/meminfo"
source "$LUNA_CAPACITY_FILE"
mkdir -p "$root/scan-bin" "$root/scan-slots" "$root/scan-ready" "$root/scan-done"
mkfifo "$root/scan-slots/capacity-wake.fifo"
export LUNA_POLL_COMMANDS="$root/poll-commands" LUNA_SCAN_READY_DIR="$root/scan-ready" LUNA_SCAN_DONE_DIR="$root/scan-done"
: > "$LUNA_POLL_COMMANDS"
cat > "$root/scan-bin/cat" <<'EOF'
#!/usr/bin/env bash
printf 'cat\n' >> "$LUNA_POLL_COMMANDS"
exec /usr/bin/cat "$@"
EOF
cat > "$root/scan-bin/stat" <<'EOF'
#!/usr/bin/env bash
printf 'stat\n' >> "$LUNA_POLL_COMMANDS"
exec /usr/bin/stat "$@"
EOF
cat > "$root/scan-bin/sleep" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" != 5 ]] || printf 'sleep\n' >> "$LUNA_POLL_COMMANDS"
exec /usr/bin/sleep "$@"
EOF
chmod +x "$root/scan-bin/cat" "$root/scan-bin/stat" "$root/scan-bin/sleep"
scan_head="$root/scan-slots/wait-normal-$BASHPID"
printf '%s\n' "$((EPOCHSECONDS - 100))" > "$scan_head"
cat > "$root/scan-waiter.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$LUNA_CAPACITY_FILE"
slots="$1"
wait_f="$slots/wait-normal-$BASHPID"
printf '%s\n' "$EPOCHSECONDS" > "$wait_f"
: > "$LUNA_SCAN_READY_DIR/$BASHPID"
for _ in {1..5}; do
  luna_waiter_has_room "$slots" "$wait_f" normal 0 luna && exit 13
  luna_waiter_sleep "$slots" 0.01
done
: > "$LUNA_SCAN_DONE_DIR/$BASHPID"
EOF
chmod +x "$root/scan-waiter.sh"
PATH="$root/scan-bin:$PATH"
export PATH
for i in {1..29}; do
  bash "$root/scan-waiter.sh" "$root/scan-slots" > "$root/scan-waiter-$i.log" 2>&1 &
  waiter_pids+=("$!")
done
scan_ready=()
for _ in {1..120}; do
  scan_ready=("$root/scan-ready"/*)
  ((${#scan_ready[@]} == 29)) && break
  sleep 0.025
done
(( ${#scan_ready[@]} == 29 )) || fail "${#scan_ready[@]} of 29 queued waiters reached the wait state"
scan_done=()
for _ in {1..120}; do
  scan_done=("$root/scan-done"/*)
  (( ${#scan_done[@]} == 29 )) && break
  sleep 0.025
done
(( ${#scan_done[@]} == 29 )) || fail "${#scan_done[@]} of 29 queued waiters completed five polls"
[[ ! -s "$LUNA_POLL_COMMANDS" ]] || fail "ticket polling spawned external commands: $(<"$LUNA_POLL_COMMANDS")"
[[ -p "$root/scan-slots/capacity-wake.fifo" ]] || fail 'ticket cleanup removed the shared wake FIFO'
luna_wait_backoff 0
first_delay=$LUNA_WAIT_DELAY
luna_wait_backoff 1
second_delay=$LUNA_WAIT_DELAY
(( first_delay >= 15 && second_delay >= first_delay )) || fail "waiter delays did not back off from at least 15 seconds: $first_delay then $second_delay"
printf 'PASS 30 waiters shared %s CPU samples and %s sampler utility forks in one simulated minute; blocked head checks used 5 measured gate processes once per 31 seconds, ticket scans stayed in-shell, and the head was admitted below target\n' "$samples" "${#sampler_forks[@]}"

source "$LUNA_CAPACITY_FILE"
mkdir -p "$root/origin-slots" "$root/factory-only-slots"
sleep 60 & factory_pid=$!; waiter_pids+=("$factory_pid")
sleep 60 & session_pid=$!; waiter_pids+=("$session_pid")
factory_wait="$root/origin-slots/wait-normal-$factory_pid"
session_wait="$root/origin-slots/wait-normal-$session_pid"
unset ZF_LAUNCH_ORIGIN
luna_wait_ticket_publish "$factory_wait"
ZF_LAUNCH_ORIGIN=session luna_wait_ticket_publish "$session_wait"
LUNA_MIN=1 LUNA_WAIT_ROOM_CHECK_AT=""
box_slots=1 box_calls=0
box_has_room() {
  box_calls=$((box_calls + 1))
  if (( box_slots > 0 )); then box_slots=$((box_slots - 1)); return 0; fi
  return 1
}
if luna_waiter_has_room "$root/origin-slots" "$factory_wait" normal 0 luna; then
  fail 'factory waiter was admitted while a session waiter was queued'
fi
(( box_calls == 0 )) || fail 'factory waiter reached capacity checks while a session waiter was queued'
luna_waiter_has_room "$root/origin-slots" "$session_wait" normal 0 luna || fail 'session waiter did not take the free slot first'
(( box_slots == 0 && box_calls == 1 )) || fail 'session waiter did not consume the single free slot'

factory_only_wait="$root/factory-only-slots/wait-normal-$factory_pid"
luna_wait_ticket_publish "$factory_only_wait"
box_slots=1 box_calls=0 LUNA_WAIT_ROOM_CHECK_AT=""
luna_waiter_has_room "$root/factory-only-slots" "$factory_only_wait" normal 0 luna || fail 'factory admission changed when no session waiter was queued'
(( box_slots == 0 && box_calls == 1 )) || fail 'factory waiter did not consume the single free slot without a session waiter'
printf 'PASS session waiter precedes factory waiter at the shared capacity gate; factory admission remains unchanged without a session waiter\n'

source "$LUNA_CAPACITY_FILE"
reason_slots="$root/reason-slots"
mkdir -p "$reason_slots"
reason_wait="$reason_slots/wait-normal-$factory_pid"
luna_wait_ticket_publish "$reason_wait"
reason_psi="$root/reason-psi"
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=20 avg60=20 avg300=20 total=0\n' > "$reason_psi"
export LUNA_PROC_PSI_MEMORY="$reason_psi" LUNA_ADMIT_PACE_S=0 LUNA_WAIT_ROOM_CHECK_AT=""
printf '95\n' > "$root/cpu"
printf '%s 95\n' "$EPOCHSECONDS" > "$LUNA_CPU_BUSY_FILE"
: > "$root/reason.log"
if luna_waiter_has_room "$reason_slots" "$reason_wait" normal 0 luna 2> "$root/reason.log"; then
  fail 'a queued waiter passed while the capacity fixture was full'
fi
if [[ "$(luna_room_why_class 'runs 6/6 avail 2929MB reserve 512MB effective 2417MB full 0' '')" != run-cap \
  || "$(luna_room_why_class 'MemAvailable at admission 3000MB below admission floor' '')" != memory \
  || "$(luna_room_why_class 'host CPU busy 90/85%' '')" != cpu \
  || "$(luna_room_why_class 'host admission pace 0s elapsed, needs 90s' '')" != pace \
  || "$(luna_room_why_class '' 'wait-normal-123')" != fifo ]]; then
  fail 'capacity gate reasons did not map to run-cap, memory, cpu, pace and fifo'
fi
printf 'some avg10=0 avg60=0 avg300=0 total=0\nfull avg10=0 avg60=0 avg300=0 total=0\n' > "$reason_psi"
printf '50\n' > "$root/cpu"
printf '%s 50\n' "$EPOCHSECONDS" > "$LUNA_CPU_BUSY_FILE"
LUNA_WAIT_ROOM_CHECK_AT=""
luna_waiter_has_room "$reason_slots" "$reason_wait" normal 0 luna 2>> "$root/reason.log" \
  || fail 'the queued waiter did not pass after capacity became available'
grep -Fq 'capacity gate queued BOX_ROOM_WHY=memory' "$root/reason.log" \
  || fail 'the queued log line omitted BOX_ROOM_WHY=memory'
grep -Fq 'capacity gate wait ended BOX_ROOM_WHY=memory' "$root/reason.log" \
  || fail 'the wait end log omitted BOX_ROOM_WHY=memory'
printf 'PASS capacity gate writes the BOX_ROOM_WHY class when queued and when the wait ends\n'
