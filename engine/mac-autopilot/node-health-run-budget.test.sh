#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/node-health-run-budget"
runtime="$fixture/runtime"
health_code="$fixture/health-code"
live="$fixture/live"
cleanup_test() {
  local pid_file
  for pid_file in "$runtime/quota-pids" "$runtime/child-cleanup-pids"; do
    [[ -f "$pid_file" ]] || continue
    while IFS= read -r pid; do kill -KILL "$pid" 2>/dev/null || :; done < "$pid_file"
  done
  rm -rf -- "$test_env_root"
}
trap cleanup_test EXIT
mkdir -p "$runtime" "$health_code" "$live"
cp "$script_dir/dashboard_views.py" "$script_dir/dashboard_budget.py" "$live/"
printf 'fixture\n' > "$health_code/node_health.py"
cat > "$health_code/quota_spend.py" <<'PYTHON'
import json
import os
import signal
import subprocess
import sys
import time

stage = os.environ["ZF_NODE_HEALTH_STAGE"]
score = {"generated_at": "2026-12-13T00:00:00Z", "metrics": [], "test_marker": os.environ.get("HEALTH_SAMPLE", "")}
with open(stage, "w", encoding="utf-8") as output:
    json.dump(score, output)
if os.environ.get("HEALTH_SPAWN_CHILD") == "1":
    child_code = "import time; time.sleep(60)"
    if os.environ.get("HEALTH_CHILD_IGNORE_TERM") == "1":
        child_code = "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)"
    child = subprocess.Popen([sys.executable, "-c", child_code])
    with open(os.environ["HEALTH_PID_FILE"], "w", encoding="utf-8") as output:
        output.write(f"{os.getpid()}\n{child.pid}\n")
    if os.environ.get("HEALTH_HANDLE_TERM") == "1":
        def stop(signum, frame):
            try:
                child.terminate()
            except ProcessLookupError:
                pass
            child.wait()
            raise SystemExit(128 + signum)
        signal.signal(signal.SIGTERM, stop)
delay = float(os.environ.get("HEALTH_SCORER_DELAY", "0"))
if delay:
    time.sleep(delay)
else:
    os.replace(stage, os.path.join(os.environ["MAC_AUTOPILOT_RUNTIME_DIR"], "node-health.json"))
PYTHON
cat > "$health_code/station_health.py" <<'PYTHON'
import os
import time

runtime = os.environ["MAC_AUTOPILOT_RUNTIME_DIR"]
with open(os.path.join(runtime, "station-ran"), "w", encoding="utf-8") as output:
    output.write("ran")
deadline = float(os.environ.get("AUTOPI_DASHBOARD_DEADLINE_MONOTONIC", "0"))
with open(os.path.join(runtime, "station-remaining"), "w", encoding="utf-8") as output:
    output.write(str(deadline - time.monotonic()))
PYTHON
cat > "$health_code/ci_spend.py" <<'PYTHON'
import os

with open(os.path.join(os.environ["MAC_AUTOPILOT_RUNTIME_DIR"], "ci-ran"), "w", encoding="utf-8") as output:
    output.write("ran")
PYTHON
cat > "$live/scheduler.sh" <<'SCHEDULER'
#!/usr/bin/env bash
set -euo pipefail
mode="${2:-}"
printf '%s\t%s\n' "$mode" "$BASHPID" >> "$VIEW_EVENTS"
chain_exit_trap() { :; }
hand_priority_state_file() { :; }
slow_call_yield() { :; }
cpu_snapshot() { :; }
source "$HEALTH_RELEASE"
source "$LOCKS_VIEWS"
HERE="$HEALTH_CODE"
A="$MAC_AUTOPILOT_RUNTIME_DIR"
ROOT="$FIXTURE_ROOT"
PAUSE_FILE="$FIXTURE_ROOT/PAUSE"
LOG="$A/health.log"
say() { printf '%s\n' "$*" >> "$LOG"; }
run_views() {
  case "$1" in
    dashboard) sleep 30 ;;
    health)
      if [[ -n "${HEALTH_DEADLINE_OVERRIDE_SECONDS:-}" ]]; then
        export AUTOPI_DASHBOARD_DEADLINE_MONOTONIC="$(python3 -c 'import sys,time; print(time.monotonic()+float(sys.argv[1]))' "$HEALTH_DEADLINE_OVERRIDE_SECONDS")"
      fi
      health_started="${EPOCHREALTIME:-0}"
      health_started="${health_started/[.,]/}"
      run_node_health
      health_finished="${EPOCHREALTIME:-0}"
      health_finished="${health_finished/[.,]/}"
      health_elapsed_us=$((10#$health_finished - 10#$health_started))
      printf -v health_elapsed '%d.%03d' "$((health_elapsed_us / 1000000))" "$(((health_elapsed_us % 1000000) / 1000))"
      printf 'run_node_health=%ss\n' "$health_elapsed" >> "$LOG"
      feature_map_maintenance_schedule full
      ;;
  esac
}
feature_map_maintenance_schedule() { :; }
export HERE A ROOT PAUSE_FILE LOG
views_entry "$mode"
SCHEDULER
chmod +x "$live/scheduler.sh"
export MAC_AUTOPILOT_RUNTIME_DIR="$runtime"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture"
export MAC_AUTOPILOT_DASHBOARD_OUTPUT="$runtime/dashboard.data.js"
export VIEW_EVENTS="$runtime/views.events"
export HEALTH_RELEASE="$script_dir/scheduler.d/health-release.sh"
export LOCKS_VIEWS="$script_dir/scheduler.d/locks-views.sh"
export HEALTH_CODE="$health_code" FIXTURE_ROOT="$fixture"
export PYTHONPATH="$script_dir${PYTHONPATH:+:$PYTHONPATH}"
export VIEWS_LOCK="$runtime/dashboard.lock" HEALTH_VIEWS_LOCK="$runtime/health.lock"
export LOG="$runtime/views.log"
export AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=3 AUTOPI_HEALTH_RUN_LIMIT_SECONDS=3 AUTOPI_TICK_LIMIT_SECONDS=420
export HEALTH_DEADLINE_OVERRIDE_SECONDS=90
export HEALTH_SAMPLE=full-run HEALTH_SCORER_DELAY=0
printf 'old score\n' > "$runtime/node-health.json.quota-999999999.dead"

rc=0
python3 "$live/dashboard_views.py" full > "$runtime/full.log" 2>&1 || rc=$?
[[ "$rc" == 124 ]] || { echo "full run returned $rc after the dashboard deadline" >&2; exit 1; }
if ! jq -e '.test_marker == "full-run"' "$runtime/node-health.json" >/dev/null; then
  cat "$runtime/full.log" >&2
  cat "$VIEW_EVENTS" >&2 || :
  cat "$runtime/autopilot.err" >&2 || :
  echo 'health did not publish a new scorecard after the dashboard used its budget' >&2
  exit 1
fi
[[ ! -e "$runtime/node-health.json.quota-999999999.dead" ]] \
  || { echo 'health did not remove a stale stage when its run started' >&2; exit 1; }
[[ -z "$(find "$runtime" -maxdepth 1 -name 'node-health.json.quota-*' -print -quit)" ]] \
  || { echo 'the successful full run left a quota stage file' >&2; exit 1; }
dashboard_pid="$(awk '$1 == "dashboard" { print $2; exit }' "$VIEW_EVENTS")"
health_pid="$(awk '$1 == "health" { print $2; exit }' "$VIEW_EVENTS")"
[[ -n "$dashboard_pid" && -n "$health_pid" && "$dashboard_pid" != "$health_pid" ]] \
  || { echo 'dashboard and health did not run in separate scheduler processes' >&2; exit 1; }
grep -q 'event=killed reason=deadline' "$runtime/full.log" \
  || { echo 'the dashboard step did not report its own deadline' >&2; exit 1; }

export HEALTH_SAMPLE=interrupted HEALTH_SCORER_DELAY=30 HEALTH_SPAWN_CHILD=1 HEALTH_HANDLE_TERM=1
export HEALTH_PID_FILE="$runtime/quota-pids"
printf 'window.DASH={"partial":false,"test_marker":"complete-dashboard"};\n' > "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
rc=0
python3 "$live/dashboard_views.py" health > "$runtime/interrupted.log" 2>&1 || rc=$?
[[ "$rc" == 124 ]] || { echo "interrupted health run returned $rc" >&2; exit 1; }
sed 's/^window.DASH=//; s/;$//' "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" \
  | jq -e '.partial == false and .test_marker == "complete-dashboard"' >/dev/null \
  || { echo 'a health deadline changed the completed dashboard snapshot' >&2; exit 1; }
stale_stage="$(find "$runtime" -maxdepth 1 -name 'node-health.json.quota-*' -print -quit)"
[[ -n "$stale_stage" && -f "$stale_stage" ]] || { echo 'deadline did not leave the expected interrupted stage fixture' >&2; exit 1; }
[[ -s "$runtime/quota-pids" ]] || { echo 'the slow scorer did not record its process tree' >&2; exit 1; }
while IFS= read -r quota_pid; do
  for _ in $(seq 50); do kill -0 "$quota_pid" 2>/dev/null || break; sleep 0.1; done
  ! kill -0 "$quota_pid" 2>/dev/null || { echo "quota process $quota_pid survived the outer deadline" >&2; exit 1; }
done < "$runtime/quota-pids"

sleep 30 & live_pid=$!
live_stage="$runtime/node-health.json.quota-$live_pid.active"
live_dashed_stage="$runtime/node-health.json.quota-$live_pid-abc123"
printf 'live scorer stage\n' > "$live_stage"
printf 'live direct quota stage\n' > "$live_dashed_stage"
export AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=10
export HEALTH_SAMPLE=recovered HEALTH_SCORER_DELAY=0 HEALTH_SPAWN_CHILD=0 HEALTH_HANDLE_TERM=0
python3 "$live/dashboard_views.py" health > "$runtime/recovered.log" 2>&1
[[ ! -e "$stale_stage" ]] || { echo 'the next health run kept a stage from a dead process' >&2; exit 1; }
[[ -e "$live_stage" && -e "$live_dashed_stage" ]] \
  || { echo 'the next health run removed a stage owned by a live process' >&2; exit 1; }
jq -e '.test_marker == "recovered"' "$runtime/node-health.json" >/dev/null \
  || { echo 'the recovery run did not publish a new scorecard' >&2; exit 1; }
kill "$live_pid" 2>/dev/null || :
wait "$live_pid" 2>/dev/null || :
python3 "$live/dashboard_views.py" health > "$runtime/cleanup.log" 2>&1
[[ ! -e "$live_stage" && ! -e "$live_dashed_stage" ]] \
  || { echo 'the next health run kept a stage after its owner exited' >&2; exit 1; }
[[ -z "$(find "$runtime" -maxdepth 1 -name 'node-health.json.quota-*' -print -quit)" ]] \
  || { echo 'the next health run kept a stage after its owner exited' >&2; exit 1; }

run_budget_case() {
  local name="$1" tick_limit="$2" deadline_after="$3" rc=0
  rm -f "$runtime/station-ran" "$runtime/station-remaining" "$runtime/ci-ran" "$runtime/.ci-spend.pid"
  : > "$runtime/health.log"
  export HEALTH_SAMPLE="$name" HEALTH_SCORER_DELAY=8 AUTOPI_TICK_LIMIT_SECONDS="$tick_limit"
  unset HEALTH_DEADLINE_OVERRIDE_SECONDS HEALTH_SPAWN_CHILD HEALTH_HANDLE_TERM
  export AUTOPI_DASHBOARD_DEADLINE_MONOTONIC="$(python3 -c 'import sys,time; print(time.monotonic()+float(sys.argv[1]))' "$deadline_after")"
  SECONDS=0
  bash "$live/scheduler.sh" --views health > "$runtime/$name.scheduler.log" 2>&1 || rc=$?
  [[ "$rc" == 0 ]] || { cat "$runtime/$name.scheduler.log" >&2; echo "$name scheduler returned $rc" >&2; exit 1; }
  grep -Eq 'node health scoring failed rc=124: timed out after [1-4]s' "$runtime/health.log" \
    || { cat "$runtime/health.log" >&2; echo "$name did not apply the expected health budget" >&2; exit 1; }
  [[ -f "$runtime/station-ran" && -f "$runtime/station-remaining" ]] \
    || { echo "$name quota timeout prevented station health" >&2; exit 1; }
  python3 - "$runtime/station-remaining" <<'PYTHON'
import sys
assert float(open(sys.argv[1], encoding="utf-8").read()) >= 55
PYTHON
  for _ in $(seq 50); do [[ -f "$runtime/ci-ran" ]] && break; sleep 0.1; done
  [[ -f "$runtime/ci-ran" ]] || { echo "$name quota timeout prevented CI spend" >&2; exit 1; }
}

run_budget_case deadline-limited 600 64
run_budget_case tick-limited 64 300

export HEALTH_SAMPLE=child-cleanup HEALTH_SCORER_DELAY=30 HEALTH_SPAWN_CHILD=1 HEALTH_HANDLE_TERM=1
export HEALTH_PID_FILE="$runtime/child-cleanup-pids" AUTOPI_TICK_LIMIT_SECONDS=420
: > "$runtime/health.log"
AUTOPI_DASHBOARD_DEADLINE_MONOTONIC="$(python3 -c 'import time; print(time.monotonic()+65)')"
export AUTOPI_DASHBOARD_DEADLINE_MONOTONIC
SECONDS=0
bash "$live/scheduler.sh" --views health > "$runtime/child-cleanup.scheduler.log" 2>&1
grep -Eq 'node health scoring failed rc=124: timed out after [1-4]s' "$runtime/health.log" \
  || { cat "$runtime/health.log" >&2; echo 'health timeout did not stop its scorer child' >&2; exit 1; }
while IFS= read -r quota_pid; do
  ! kill -0 "$quota_pid" 2>/dev/null || { echo "quota process $quota_pid survived the process-group timeout" >&2; exit 1; }
done < "$HEALTH_PID_FILE"

PYTHONPATH="$script_dir" python3 <<'PYTHON'
import os
import subprocess
from types import SimpleNamespace

import station_health

os.environ["ZF_REPO"] = "fixture/repo"
os.environ.pop("RELEASE_TRAIN_REPO", None)
station_health.time = SimpleNamespace(monotonic=lambda: 100.0)
timeouts = []

def fake_run(args, **kwargs):
    timeouts.append(kwargs["timeout"])
    return subprocess.CompletedProcess(args, 0, stdout="[]")

station_health.subprocess.run = fake_run
os.environ["AUTOPI_DASHBOARD_DEADLINE_MONOTONIC"] = "150"
assert station_health.production_deployments() == []
os.environ["AUTOPI_DASHBOARD_DEADLINE_MONOTONIC"] = "1000"
assert station_health.production_deployments() == []
os.environ["AUTOPI_DASHBOARD_DEADLINE_MONOTONIC"] = "100"
assert station_health.production_deployments() == []
assert timeouts == [50, 660]
os.environ.pop("AUTOPI_DASHBOARD_DEADLINE_MONOTONIC")
assert station_health.production_deployments() == []
assert timeouts == [50, 660, 660]
PYTHON

dashboard_elapsed="$(grep 'event=end .*mode=dashboard' "$runtime/full.log" | sed -E 's/.*elapsed=([0-9.]+)s.*/\1/' | head -1)"
health_elapsed="$(grep 'event=end .*mode=health' "$runtime/full.log" | sed -E 's/.*elapsed=([0-9.]+)s.*/\1/' | head -1)"
run_elapsed="$(grep -m1 '^run_node_health=' "$runtime/health.log" | sed -E 's/^run_node_health=([0-9.]+)s.*/\1/')"
[[ -n "$dashboard_elapsed" && -n "$health_elapsed" && -n "$run_elapsed" ]] \
  || { echo 'a view or node-health timing was not recorded' >&2; exit 1; }
printf 'fixture timings dashboard_view=%ss health_view=%ss run_node_health=%ss\n' \
  "$dashboard_elapsed" "$health_elapsed" "$run_elapsed"
printf '%s\n' 'node-health-run-budget.test.sh: all assertions passed'
