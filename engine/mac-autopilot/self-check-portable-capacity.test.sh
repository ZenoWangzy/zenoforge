#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/test-scheduler-gates-fixture.sh"

portable_fixture="$test_env_root/self-check-portable-capacity"
mkdir -p "$portable_fixture"
LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
MEMORY_SAMPLE_READS="$portable_fixture/memory-sample-reads"
LUNA_PROC_MEMINFO="$portable_fixture/no-proc-meminfo"
LUNA_PROC_PSI_MEMORY="$portable_fixture/no-proc-pressure"
LUNA_WORKER_SLICE_DIR="$portable_fixture/no-worker-slice"
LUNA_MIN=0
LUNA_MAX=10
LUNA_ADMIT_AVAIL_MB=3328
LUNA_CPU_TARGET=85
LUNA_AGE_ADMIT_SECONDS=1200
AUTOPI_DISPATCH_CPU_TARGET=101
TICK_STARTED_WIP_COUNT=0
STARTED_WIP_LIMIT=100
TICK_DISPATCH_PAST_DEADLINE=false
TICK_DISPATCH_PENDING_ACTIVE=true
TICK_PRIORITY_ADMISSION_CACHE=()
FOCUS_MODE=all

fail() { printf 'self-check-portable-capacity.test.sh: %s\n' "$*" >&2; exit 1; }
[[ ! -r "$LUNA_PROC_MEMINFO" ]] || fail 'the fixture unexpectedly has readable proc meminfo'

dispatch_capacity_free() { return 0; }
higher_priority_waiting() { return 1; }
dispatch_known_zcode_start() { return 1; }
codex_runs() { printf '0\n'; }
worker_scope_runs() { printf '0\n'; }
slice_cpu_max() { printf 'max 100000\n'; }
slice_cpu_run_cap() { return 0; }
slice_cpu_floor_run_cap() { return 0; }
slice_room_mb() { :; }
growth_gap_mb() { printf '0\n'; }
cpu_busy() { printf '0\n'; }
host_mem_pressure_pct() { printf '0\n'; }
host_mem_avail_mb() {
  printf '%s\n' "$PORTABLE_MEMORY_MB" >> "$MEMORY_SAMPLE_READS"
  printf '%s\n' "$PORTABLE_MEMORY_MB"
}

implement_unit='{"id":"portable-implement","stage":"implement-pending"}'
: > "$MEMORY_SAMPLE_READS"
: > "$LOG"
PORTABLE_MEMORY_MB=1024
TICK_PRIORITY_ADMISSION_CACHE=()
if room_for portable-implement implement "$implement_unit" false false; then
  fail 'low portable memory admitted an implement dispatch without proc meminfo'
fi
grep -Fq 'host capacity:' "$LOG" || fail 'low portable memory left no host-capacity refusal'
[[ "$(wc -l < "$MEMORY_SAMPLE_READS" | tr -d ' ')" == 1 ]] || fail 'the low portable memory sample was not read once'

: > "$LOG"
PORTABLE_MEMORY_MB=8192
TICK_PRIORITY_ADMISSION_CACHE=()
room_for portable-implement implement "$implement_unit" false false || fail 'sufficient portable memory refused an implement dispatch without proc meminfo'
[[ "$(wc -l < "$MEMORY_SAMPLE_READS" | tr -d ' ')" == 3 ]] || fail 'the sufficient portable admission did not read its pre-lock and in-lock samples once each'

report_only_unit='{"id":"portable-report-only","stage":"repair-pending"}'
: > "$LOG"
PORTABLE_MEMORY_MB=512
room_for portable-report-only repair "$report_only_unit" false false true || fail 'report-only repair was held by host memory admission'
[[ "$(wc -l < "$MEMORY_SAMPLE_READS" | tr -d ' ')" == 3 ]] || fail 'report-only repair read a host memory sample'
! grep -Fq 'host capacity:' "$LOG" || fail 'report-only repair logged a host-capacity refusal'

printf '%s\n' 'self-check-portable-capacity.test.sh: pass'
