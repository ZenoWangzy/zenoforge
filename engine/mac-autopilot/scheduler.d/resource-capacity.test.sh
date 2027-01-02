#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
engine="$MODEL_POLICY_TEST_ENGINE"
python3 "$engine/mac-autopilot/scheduler.d/resource-capacity.test.py" -q
fixture="$test_env_root/resource-capacity"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/sample"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine/mac-autopilot/required-pr-checks.json"
cp "$engine/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '{"units":[]}\n' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '{"units":[]}\n' > "$MAC_AUTOPILOT_RUNTIME_DIR/units-archive.json"
printf '{"workers":[]}\n' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
A="$MAC_AUTOPILOT_RUNTIME_DIR"; UNITS="$A/units.json"; WORKERS="$A/workers.json"; LOG="$A/scheduler.log"
FOCUS_MODE=all; TICK_DISPATCH_PAST_DEADLINE=false; SCHED_LOCK_HELD=true
MAX=1; TICK_LIVE_CENSUS_READY=true; LIVE_WORKER_CACHE_TOTAL=0
sample="$fixture/sample/latest.json"
python3 - "$sample" <<'PY'
import json, pathlib, sys, time
now = time.time()
data = {'at':now, 'boot':pathlib.Path('/proc/sys/kernel/random/boot_id').read_text().strip(), 'cpu_pct':20,
'scheduler':{'sample_seconds':2,'window_seconds':30,'cpu_urgent_below_pct':85,'cpu_min_pct':90,'cpu_ceiling_pct':97},
'window':{'at':now,'samples':15,'cpu_samples_pct':[80]*15,'mean_cpu_pct':80},
'memory':{'available_mib':300,'reserve_mib':100,'worker_mib':100,'reclaim_first':False,'oom_events':0}}
pathlib.Path(sys.argv[1]).write_text(json.dumps(data))
PY
unset AUTOPI_RESOURCE_SAMPLE_FILE || :
dispatch_capacity_free
LIVE_WORKER_CACHE_TOTAL=1
! dispatch_capacity_free
LIVE_WORKER_CACHE_TOTAL=0
export AUTOPI_RESOURCE_SAMPLE_FILE="$sample"
dispatch_capacity_free
room_for issue-1 review '{"id":"issue-1","stage":"review-pending"}' false false false
LIVE_WORKER_CACHE_TOTAL=1
! dispatch_capacity_free
LIVE_WORKER_CACHE_TOTAL=0
jq '.cpu_pct=97' "$sample" > "$fixture/high.json"
cp "$fixture/high.json" "$sample"
! dispatch_capacity_free
! room_for issue-2 review '{"id":"issue-2","stage":"review-pending"}' false false false
jq '.cpu_pct=20' "$sample" > "$fixture/low.json"
cp "$fixture/low.json" "$sample"
(
  export AUTOPI_LOOP_LIBRARY_ONLY=true
  source "$engine/mac-autopilot/loop.sh"
  unset AUTOPI_LOOP_LIBRARY_ONLY
  A="$fixture/supervisor/autopi"; LIVE="$engine/mac-autopilot"
  export AUTOPI_REFILL_SECONDS=2147483647
  REFILL_SINCE=0; REFILL_PID=''; REFILL_RESOURCE_WINDOW=''
  launch_dashboard_views() { :; }; launch_ci_admission() { :; }; launch_merge_station() { :; }
  launch_gh_budget_sampler() { :; }; launch_harvest_station() { :; }; launch_dispatch_station() { :; }
  launch_existing_walk() { :; }; launch_intake_judge() { :; }; launch_release_deps() { :; }
  wake_worker_stations() { :; }; run_refill() { printf 'start\n' >> "$fixture/refills"; }
  sleep() { SECONDS=$((SECONDS + 5)); command sleep 0.02; }
  refill_window 16
  [[ -z "$REFILL_PID" ]] || wait "$REFILL_PID"
  [[ "$(wc -l < "$fixture/refills")" == 1 ]]
  jq '.window.at += 0.1' "$sample" > "$fixture/next.json"
  cp "$fixture/next.json" "$sample"
  REFILL_PID=''; REFILL_SINCE=0
  refill_window 6
  [[ -z "$REFILL_PID" ]] || wait "$REFILL_PID"
  [[ "$(wc -l < "$fixture/refills")" == 2 ]]
)
printf 'resource-capacity.test.sh: passed\n'
