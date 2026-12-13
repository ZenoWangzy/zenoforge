#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
trap 'rm -rf -- "$test_env_root"' EXIT

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/node-health-run-budget"
runtime="$fixture/runtime"
health_code="$fixture/health-code"
live="$fixture/live"
mkdir -p "$runtime" "$health_code" "$live"
cp "$script_dir/dashboard_views.py" "$script_dir/dashboard_budget.py" "$live/"
printf 'fixture\n' > "$health_code/node_health.py"
cat > "$health_code/quota_spend.py" <<'PYTHON'
import json
import os
import time

stage = os.environ["ZF_NODE_HEALTH_STAGE"]
score = {"generated_at": "2026-12-13T00:00:00Z", "metrics": [], "test_marker": os.environ.get("HEALTH_SAMPLE", "")}
with open(stage, "w", encoding="utf-8") as output:
    json.dump(score, output)
delay = float(os.environ.get("HEALTH_SCORER_DELAY", "0"))
if delay:
    time.sleep(delay)
else:
    os.replace(stage, os.path.join(os.environ["MAC_AUTOPILOT_RUNTIME_DIR"], "node-health.json"))
PYTHON
cat > "$live/scheduler.sh" <<'SCHEDULER'
#!/usr/bin/env bash
set -euo pipefail
mode="${2:-}"
printf '%s\t%s\n' "$mode" "$BASHPID" >> "$VIEW_EVENTS"
chain_exit_trap() { trap "$1" EXIT; }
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
export VIEWS_LOCK="$runtime/dashboard.lock" HEALTH_VIEWS_LOCK="$runtime/health.lock"
export LOG="$runtime/views.log"
export AUTOPI_DASHBOARD_RUN_LIMIT_SECONDS=1 AUTOPI_TICK_LIMIT_SECONDS=420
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

export HEALTH_SAMPLE=interrupted HEALTH_SCORER_DELAY=30
printf 'window.DASH={"partial":false,"test_marker":"complete-dashboard"};\n' > "$MAC_AUTOPILOT_DASHBOARD_OUTPUT"
rc=0
python3 "$live/dashboard_views.py" health > "$runtime/interrupted.log" 2>&1 || rc=$?
[[ "$rc" == 124 ]] || { echo "interrupted health run returned $rc" >&2; exit 1; }
sed 's/^window.DASH=//; s/;$//' "$MAC_AUTOPILOT_DASHBOARD_OUTPUT" \
  | jq -e '.partial == false and .test_marker == "complete-dashboard"' >/dev/null \
  || { echo 'a health deadline changed the completed dashboard snapshot' >&2; exit 1; }
stale_stage="$(find "$runtime" -maxdepth 1 -name 'node-health.json.quota-*' -print -quit)"
[[ -n "$stale_stage" && -f "$stale_stage" ]] || { echo 'deadline did not leave the expected interrupted stage fixture' >&2; exit 1; }

sleep 30 & live_pid=$!
live_stage="$runtime/node-health.json.quota-$live_pid.active"
live_dashed_stage="$runtime/node-health.json.quota-$live_pid-abc123"
printf 'live scorer stage\n' > "$live_stage"
printf 'live direct quota stage\n' > "$live_dashed_stage"
export HEALTH_SAMPLE=recovered HEALTH_SCORER_DELAY=0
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

dashboard_elapsed="$(grep 'event=end .*mode=dashboard' "$runtime/full.log" | sed -E 's/.*elapsed=([0-9.]+)s.*/\1/' | head -1)"
health_elapsed="$(grep 'event=end .*mode=health' "$runtime/full.log" | sed -E 's/.*elapsed=([0-9.]+)s.*/\1/' | head -1)"
run_elapsed="$(sed -n '1s/^run_node_health=\([0-9.]*\)s.*/\1/p' "$runtime/health.log")"
[[ -n "$dashboard_elapsed" && -n "$health_elapsed" && -n "$run_elapsed" ]] \
  || { echo 'a view or node-health timing was not recorded' >&2; exit 1; }
printf 'fixture timings dashboard_view=%ss health_view=%ss run_node_health=%ss\n' \
  "$dashboard_elapsed" "$health_elapsed" "$run_elapsed"
printf '%s\n' 'node-health-run-budget.test.sh: all assertions passed'
