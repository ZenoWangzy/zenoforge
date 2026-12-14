#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
A="$test_env_root/runtime"
mkdir -p "$A"
source "$here/scheduler.d/health-release.sh"
tick_gh_calls_count() { printf '0\n'; }
tick_prs_prime() { :; }
refill_stopped() { return 1; }
say() { printf '%s\n' "$*" >> "$A/scheduler.log"; }
busy() { local i; for ((i=0; i<300000; i++)); do :; done; }
busy_child() { bash -c 'for ((i=0; i<300000; i++)); do :; done'; }

station_cpu_exit_case() {
  local argument="$1" expected_mode="$2" line count
  : > "$A/scheduler.log"
  (
    SCHEDULER_STATION_CPU_MODE="$(scheduler_station_cpu_mode "$argument")"
    scheduler_station_cpu_capture
    SCHEDULER_STATION_CPU_LOGGED=false
    SCHEDULER_TICK_CANARY_COMPLETE=false
    scheduler_station_cpu_finish
  )
  line="$(grep -F 'station-cpu ' "$A/scheduler.log" || true)"
  count="$(grep -cF 'station-cpu ' "$A/scheduler.log" || true)"
  [[ "$count" == 1 ]] || { echo "expected one station CPU row for $argument, found $count" >&2; return 1; }
  [[ "$line" =~ station-cpu\ mode=${expected_mode}\ secs=[0-9]+\ cpu=[0-9]+\.[0-9]{3}$ ]] \
    || { echo "unexpected station CPU row for $argument: $line" >&2; return 1; }
}

station_cpu_exit_logs_selected_mode() {
  station_cpu_exit_case --refill refill || return 1
  station_cpu_exit_case --ci-admission ci-admission || return 1
  printf '%s\n' 'station_cpu_exit_logs_selected_mode: pass'
}

station_cpu_exit_logs_selected_mode

TICK_PHASE_DETAILS="" TICK_PHASES=""
phase busy
phase busy_child
step_timed indirect busy
for name in busy busy_child indirect; do
  [[ "$TICK_PHASE_DETAILS" =~ ${name}:[0-9]+s/0gh/cpu=([0-9]+)\.([0-9]{3})s ]] || { echo "missing CPU for $name: $TICK_PHASE_DETAILS" >&2; exit 1; }
  (( 10#${BASH_REMATCH[1]} * 1000 + 10#${BASH_REMATCH[2]} > 0 )) || { echo "zero CPU for $name" >&2; exit 1; }
done

ZF_SCHED_CGROUP_CPU_STAT="$A/cgroup.cpu.stat"
printf 'usage_usec 1000000\n' > "$ZF_SCHED_CGROUP_CPU_STAT"
measured_cgroup() { printf 'usage_usec 1300000\n' > "$ZF_SCHED_CGROUP_CPU_STAT"; }
measured_cgroup_step() { printf 'usage_usec 1600000\n' > "$ZF_SCHED_CGROUP_CPU_STAT"; }
no_op_phase() { :; }
TICK_PHASE_DETAILS=""
phase measured_cgroup
[[ "$TICK_PHASE_DETAILS" =~ measured_cgroup:[0-9]+s/0gh/cpu=[0-9]+\.[0-9]{3}s/cg=0\.300s ]] \
  || { echo "missing cgroup CPU delta: $TICK_PHASE_DETAILS" >&2; exit 1; }

printf 'usage_usec 1000000\n' > "$ZF_SCHED_CGROUP_CPU_STAT"
TICK_PHASE_DETAILS=""
tick_cgroup_begin
phase measured_cgroup
step_timed measured_step measured_cgroup_step
printf 'usage_usec 1800000\n' > "$ZF_SCHED_CGROUP_CPU_STAT"
tick_phases_say 'kind=full' '' "$TICK_CGROUP_START_USEC"
phase_line="$(grep -F 'tick-phases kind=full' "$A/scheduler.log" | tail -1)"
[[ "$phase_line" == *'cg_tick=0.800s'* && "$phase_line" == *'cg_unphased=0.200s'* \
   && "$phase_line" == *'measured_cgroup:'*'/cg=0.300s,measured_step:'*'/cg=0.300s'* ]] \
  || { echo "wrong cgroup tick summary: $phase_line" >&2; exit 1; }

ZF_SCHED_CGROUP_CPU_STAT="$A/missing-cgroup.cpu.stat"
TICK_PHASE_DETAILS=""
tick_cgroup_begin
phase no_op_phase
tick_phases_say 'kind=full' '' "$TICK_CGROUP_START_USEC"
phase_line="$(grep -F 'tick-phases kind=full' "$A/scheduler.log" | tail -1)"
[[ ! -e "$ZF_SCHED_CGROUP_CPU_STAT" && "$phase_line" == *'/cg=unknown'* && "$phase_line" == *'cg_tick=unknown cg_unphased=unknown'* ]] \
  || { echo "unavailable cgroup CPU was not recorded as unknown: $phase_line" >&2; exit 1; }

ZF_SCHED_CGROUP_CPU_STAT="$A/cgroup.cpu.stat"
printf 'usage_usec 2000000\n' > "$ZF_SCHED_CGROUP_CPU_STAT"
source "$here/scheduler.d/tick-steps.sh"
tick_step_lock_run() { TICK_STEP_LOCK_RESULT=acquired; shift; "$@"; }
measured_detached() { printf 'usage_usec 2300000\n' > "$ZF_SCHED_CGROUP_CPU_STAT"; }
tick_step_execute() { phase measured_detached; printf 'usage_usec 2500000\n' > "$ZF_SCHED_CGROUP_CPU_STAT"; }
TICK_PHASE_DETAILS=""
tick_step_run measured_detached
grep -Eq 'tick-phases kind=detached .*cg_tick=0\.500s cg_unphased=0\.200s .*phases=.*measured_detached:[0-9]+s/0gh/cpu=[0-9]+\.[0-9]{3}s/cg=0\.300s' "$A/scheduler.log" \
  || { cat "$A/scheduler.log" >&2; echo 'detached tick-phases omitted cgroup CPU'; exit 1; }

cpu_snapshot_portable
portable_before=$CPU_SAMPLE_MS
busy
cpu_snapshot_portable
(( CPU_SAMPLE_MS > portable_before )) || { echo 'portable CPU sample did not increase' >&2; exit 1; }

source "$here/scheduler.d/dispatch-queue.sh"
declare -A dispatch_step_secs=() dispatch_step_counts=() dispatch_step_cpu=()
dispatch_step_at=${EPOCHREALTIME/[.,]/} dispatch_step_last=start local_refill=true
cpu_snapshot
dispatch_step_cpu_at=$CPU_SAMPLE_MS
busy
dmark work
dispatch_steps_say
grep -Eq 'dispatch detail steps refill=true work=[0-9]+\.[0-9]{3}s/1/cpu=([1-9][0-9]*\.[0-9]{3}|0\.0*[1-9][0-9]*)s' "$A/scheduler.log" || { cat "$A/scheduler.log" >&2; exit 1; }

source "$here/scheduler.d/harvest-station.sh"
declare -A HS_SECS=() HS_GH=() HS_CPU=()
SCHED_LOCK_HELD=false LOCK_HOLD_US=0 hs_timed work busy
(( HS_CPU[work] > 0 )) || { echo 'harvest phase has no CPU time' >&2; exit 1; }

PYTHONPATH="$here" python3 - "$A" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys
import scheduler_cpu_health as cpu

runtime = Path(sys.argv[1])
stat = runtime / "fixture-autopilot-scheduler.service" / "cpu.stat"
stat.parent.mkdir()
start = datetime(2026, 11, 29, 11, 0, tzinfo=timezone.utc)
end = datetime(2026, 11, 29, 12, 0, tzinfo=timezone.utc)
rows = [
    "[2026-11-29T10:59:59Z] tick-phases kind=full phases=old:4s/0gh/cpu=100.000s",
    "[2026-11-29T10:55:00Z] tick-phases kind=full secs=600 phases=gamma:1s/0gh/cpu=0.500s",
    "[2026-11-29T11:10:00Z] tick-phases kind=full phases=alpha:5s/1gh/cpu=3.000s/cg=0.200s,beta:5s/0gh/cpu=4.000s/cg=unknown",
    "[2026-11-29T11:20:00Z] dispatch-station done phases=alpha:2s/0gh/cpu=2.000s",
    "[2026-11-29T11:25:00Z] harvest-station done phases=gamma:1s/0gh/cpu=1.000s",
    "[2026-11-29T11:30:00Z] tick-phases kind=refill phases=legacy:3s/0gh",
    "[2026-11-29T12:00:01Z] tick-phases kind=full phases=future:4s/0gh/cpu=100.000s",
]
stat.write_text("usage_usec 1000000\n")
assert cpu.collect(rows, runtime, start, stat)["cpu_seconds_per_hour"] is None
state = runtime / ".scheduler-cpu-samples.json"
initial = state.read_text()
stat.write_text("usage_usec 7201000000\n")
cpu.scheduler_stat = lambda: None
result = cpu.collect(rows, runtime, end)
assert state.read_text() == initial
assert result["cpu_seconds_per_hour"] == 7200.0, result
assert result["observation_seconds"] == 3600, result
assert result["top_phases"] == [
    {"name": "alpha", "cpu_seconds": 5.0},
    {"name": "beta", "cpu_seconds": 4.0},
    {"name": "gamma", "cpu_seconds": 1.5},
], result
cpu.collect(rows, runtime, end, stat)
saved = state.read_text()
assert cpu.collect(rows, runtime, end.replace(hour=10), stat, sample=False, current=False)["cpu_seconds_per_hour"] is None
preview = cpu.collect(rows, runtime, end + timedelta(minutes=30), stat, sample=False)
assert preview["cpu_seconds_per_hour"] == 4800.0, preview
assert state.read_text() == saved
stat.write_text("usage_usec 1\n")
assert cpu.collect(rows, runtime, end.replace(hour=13), stat)["cpu_seconds_per_hour"] is None
PY

cat > "$A/dispatch.log" <<'LOG'
[2026-11-29T11:00:00Z] dispatch detail steps refill=true busy=2.000s/1/cpu=1.200s
LOG
report="$(python3 "$here/dispatch_steps_report.py" "$A/dispatch.log")"
[[ "$report" == *$'passes\t1'* && "$report" == *$'busy\t1\t2.000s'* && "$report" == *$'unparsed_lines\t0'* ]] || { echo "$report" >&2; exit 1; }
