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
timeout_rc=0
timeout --foreground -k 1 1 env SCHED_DIR="$script_dir" VIEWS_LOCK="$fixture/timeout-dashboard.lock" \
  HEALTH_VIEWS_LOCK="$fixture/timeout-health.lock" DASHBOARD_DATA="$timeout_data" DASHBOARD_CALLS="$timeout_calls" \
  HEALTH_STARTED="$timeout_started" HEALTH_RELEASE="$timeout_release" bash "$probe" >/dev/null 2>&1 || timeout_rc=$?
[[ "$timeout_rc" == 124 || "$timeout_rc" == 137 || "$timeout_rc" == 143 ]] || fail "hanging health pass did not outlast its timeout (rc=$timeout_rc)"
[[ -e "$timeout_started" ]] || fail 'health scoring did not start before timeout'
[[ "$(cat "$timeout_data" 2>/dev/null)" == fresh ]] || fail 'dashboard data was not written before health scoring timed out'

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

echo 'locks-views-isolation.test.sh: all assertions passed'
