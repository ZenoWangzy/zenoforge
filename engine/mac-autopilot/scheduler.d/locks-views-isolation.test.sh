#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/locks-views-isolation"
mkdir -p "$fixture"
fail() { echo "locks-views-isolation.test.sh: $*" >&2; exit 1; }

probe="$fixture/probe.sh"
cat > "$probe" <<'PROBE'
set -euo pipefail
source "$SCHED_DIR/core.sh"
source "$SCHED_DIR/locks-views.sh"
run_views() {
  case "$1" in
    dashboard) printf 'fresh\n' >> "$DASHBOARD_CALLS"; printf 'fresh\n' > "$DASHBOARD_DATA" ;;
    health) : > "$HEALTH_STARTED"; while [[ ! -e "$HEALTH_RELEASE" ]]; do command sleep 0.02; done ;;
    full) run_views health; run_views dashboard ;;
  esac
}
views_entry full
PROBE

timeout_data="$fixture/timeout.data"
timeout_calls="$fixture/timeout.calls"
timeout_started="$fixture/timeout.started"
timeout_release="$fixture/timeout.release"
: > "$timeout_calls"
timeout --foreground -k 1 10 env SCHED_DIR="$script_dir" VIEWS_LOCK="$fixture/timeout-dashboard.lock" \
  HEALTH_VIEWS_LOCK="$fixture/timeout-health.lock" DASHBOARD_DATA="$timeout_data" DASHBOARD_CALLS="$timeout_calls" \
  HEALTH_STARTED="$timeout_started" HEALTH_RELEASE="$timeout_release" bash "$probe" >/dev/null 2>&1 & timeout_pid=$!
for _ in {1..180}; do
  [[ -e "$timeout_started" ]] && break
  kill -0 "$timeout_pid" 2>/dev/null || break
  command sleep 0.05
done
if [[ ! -e "$timeout_started" ]]; then
  kill -TERM "$timeout_pid" 2>/dev/null || :
  wait "$timeout_pid" 2>/dev/null || :
  fail 'health scoring did not start before the bounded wait expired'
fi
[[ "$(cat "$timeout_data" 2>/dev/null)" == fresh ]] || {
  kill -TERM "$timeout_pid" 2>/dev/null || :
  wait "$timeout_pid" 2>/dev/null || :
  fail 'dashboard data was not written before health scoring started'
}
timeout_rc=0
wait "$timeout_pid" || timeout_rc=$?
[[ "$timeout_rc" == 124 || "$timeout_rc" == 137 || "$timeout_rc" == 143 ]] || fail "hanging health pass did not outlast its timeout (rc=$timeout_rc)"

parallel="$fixture/parallel"
mkdir -p "$parallel"
export SCHED_DIR="$script_dir" VIEWS_LOCK="$parallel/dashboard.lock" HEALTH_VIEWS_LOCK="$parallel/health.lock"
export DASHBOARD_DATA="$parallel/dashboard.data" DASHBOARD_CALLS="$parallel/dashboard.calls"
export HEALTH_STARTED="$parallel/health.started" HEALTH_RELEASE="$parallel/health.release"
: > "$DASHBOARD_CALLS"
source "$script_dir/core.sh"
source "$script_dir/locks-views.sh"
run_views() {
  case "$1" in
    dashboard) printf 'fresh\n' >> "$DASHBOARD_CALLS"; printf 'fresh\n' > "$DASHBOARD_DATA" ;;
    health) : > "$HEALTH_STARTED"; while [[ ! -e "$HEALTH_RELEASE" ]]; do command sleep 0.02; done ;;
    full) run_views health; run_views dashboard ;;
  esac
}
bash "$probe" & full_pid=$!
for _ in {1..100}; do [[ -e "$HEALTH_STARTED" ]] && break; command sleep 0.05; done
[[ -e "$HEALTH_STARTED" ]] || { kill -TERM "$full_pid" 2>/dev/null || :; wait "$full_pid" 2>/dev/null || :; fail 'full run did not hold the health step'; }
before="$(wc -l < "$DASHBOARD_CALLS")"
views_entry dashboard
after="$(wc -l < "$DASHBOARD_CALLS")"
[[ "$after" == "$((before + 1))" ]] || { touch "$HEALTH_RELEASE"; wait "$full_pid" || :; fail 'dashboard-only run did not render during a full run health step'; }
[[ "$(cat "$DASHBOARD_DATA")" == fresh ]] || { touch "$HEALTH_RELEASE"; wait "$full_pid" || :; fail 'dashboard-only run did not rewrite dashboard data'; }
touch "$HEALTH_RELEASE"
wait "$full_pid"

busy="$fixture/dashboard-busy"
mkdir -p "$busy"
export VIEWS_LOCK="$busy/dashboard.lock" HEALTH_VIEWS_LOCK="$busy/health.lock"
export LOG="$busy/views.log" STAMP=test AUTOPI_VIEWS_WAIT_SECONDS=2
export DASHBOARD_CALLS="$busy/dashboard.calls" HEALTH_CALLS="$busy/health.calls"
command sleep 30 & dashboard_holder=$!
mkdir "$VIEWS_LOCK"
printf '%s\n' "$dashboard_holder" > "$VIEWS_LOCK/pid"
unset -f run_views
source "$script_dir/locks-views.sh"
run_node_health() { python3 -c 'sum(range(10000000))' >/dev/null; printf 'health\n' >> "$HEALTH_CALLS"; }
feature_map_maintenance_schedule() { :; }
: > "$LOG"
views_entry full >> "$LOG" 2>&1 || { kill "$dashboard_holder" 2>/dev/null || :; wait "$dashboard_holder" 2>/dev/null || :; fail 'full views run failed'; }
kill "$dashboard_holder" 2>/dev/null || :
wait "$dashboard_holder" 2>/dev/null || :
[[ "$(cat "$HEALTH_CALLS" 2>/dev/null)" == health ]] || fail 'health did not run after the dashboard lock wait expired'
[[ ! -e "$DASHBOARD_CALLS" ]] || fail 'dashboard ran while another pass held its lock'
grep -q 'views step skipped: dashboard lock is held' "$LOG" || fail 'dashboard lock skip was not logged'
grep -Eq '^views-step step=dashboard status=skipped rc=0 wall_s=[0-9]+\.[0-9]{3} cpu_s=[0-9]+\.[0-9]{3}$' "$LOG" || fail 'the skipped dashboard step lacks wall and CPU time in views.log'
grep -Eq '^views-step step=health status=complete rc=0 wall_s=[0-9]+\.[0-9]{3} cpu_s=[0-9]+\.[0-9]{3}$' "$LOG" || fail 'the completed health step lacks wall and CPU time in views.log'
health_cpu="$(sed -n 's/^views-step step=health status=complete rc=0 .* cpu_s=\([0-9]*\.[0-9]*\)$/\1/p' "$LOG")"
[[ -n "$health_cpu" && "$health_cpu" != 0.000 ]] || fail 'the health step did not include child CPU usage'

echo 'locks-views-isolation.test.sh: all assertions passed'
