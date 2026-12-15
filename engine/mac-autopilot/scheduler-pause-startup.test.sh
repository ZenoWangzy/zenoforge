#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/scheduler-pause-startup"
state_home="$fixture/state"
runtime="$fixture/supervisor/autopi"
repo="$fixture/repo"
factory_state="$fixture/factory-state"
factory_host_state="$factory_state/hosts/host-one"
factory_runtime="$factory_host_state/.scratch-supervisor/autopi"
mkdir -p "$state_home" "$runtime/alerts" "$repo" "$factory_state"
touch "$state_home/PAUSE"
touch "$factory_state/PAUSE"
git -C "$repo" init -q -b main
git -C "$repo" config user.name zenoforge-agent
git -C "$repo" config user.email zenoforge-agent@users.noreply.github.com
git -C "$repo" -c user.name=zenoforge-agent -c user.email=zenoforge-agent@users.noreply.github.com commit -q --allow-empty -m fixture
printf '%s\n' '{"units":[]}' > "$runtime/units.json"
printf '%s\n' '{"workers":[]}' > "$runtime/workers.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$fixture/required-pr-checks.json"
cp "$script_dir/config.template.json" "$runtime/config.json"
cat > "$fixture/xtrace-env" <<'BASH'
PS4='+${BASH_SOURCE[0]}:${LINENO}: '
set -x
BASH
mkdir -p "$fixture/bin"
cat > "$fixture/bin/gh" <<'BASH'
#!/usr/bin/env bash
printf '%s\n' called >> "$GH_CALLS"
exit 1
BASH
cat > "$fixture/bin/systemctl" <<'BASH'
#!/usr/bin/env bash
printf '%s\n' called >> "$SYSTEMCTL_CALLS"
exit 1
BASH
chmod +x "$fixture/bin/gh" "$fixture/bin/systemctl"

run_paused_harvest() {
  local log="$runtime/scheduler.log" output="$fixture/output-harvest" rc=0
  : > "$log"
  : > "$fixture/gh-calls"; : > "$fixture/systemctl-calls"
  env -u AGENT_HOME -u AUTOPILOT_PAUSE_FILE \
    ZF_HOME="$state_home" MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" \
    MAC_AUTOPILOT_RUNTIME_DIR="$runtime" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json" \
    GH_CALLS="$fixture/gh-calls" SYSTEMCTL_CALLS="$fixture/systemctl-calls" \
    AUTOPI_TEST_LIBRARY_ONLY=false PATH="$fixture/bin:$PATH" \
    bash "$script_dir/scheduler.sh" --harvest-station > "$output" 2>&1 || rc=$?
  [[ "$rc" == 0 ]] || { cat "$output" >&2; echo "scheduler-pause-startup.test.sh: harvest exited $rc" >&2; exit 1; }
  grep -Fq 'harvest-station done' "$log" || { cat "$log" >&2; echo 'scheduler-pause-startup.test.sh: harvest did not run while paused' >&2; exit 1; }
  grep -Eq 'station-cpu mode=harvest-station secs=[0-9]+ cpu=' "$log" \
    || { cat "$log" >&2; echo 'scheduler-pause-startup.test.sh: harvest lost its station-cpu row' >&2; exit 1; }
  [[ ! -s "$fixture/gh-calls" && ! -s "$fixture/systemctl-calls" ]] \
    || { echo 'scheduler-pause-startup.test.sh: empty harvest fixture used an external service' >&2; exit 1; }
}

run_paused_station() {
  local mode="$1" paused_line="$2" cpu_mode="$3" sources log="$runtime/scheduler.log" output rc=0 cpu_row cpu_value heartbeat=""
  case "$cpu_mode" in
    existing-walk) heartbeat="$runtime/.existing-walk-epoch" ;;
    release-deps) heartbeat="$runtime/.release-deps-epoch" ;;
    ci-admission) heartbeat="$runtime/.ci-station-epoch" ;;
  esac
  [[ -z "$heartbeat" ]] || rm -f -- "$heartbeat"
  sources="$fixture/sources-$cpu_mode"
  output="$fixture/output-$cpu_mode"
  : > "$sources"
  : > "$log"
  env -u AGENT_HOME -u AUTOPILOT_PAUSE_FILE \
    ZF_HOME="$state_home" MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" \
    MAC_AUTOPILOT_RUNTIME_DIR="$runtime" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json" \
    BASH_ENV="$fixture/xtrace-env" AUTOPI_TEST_LIBRARY_ONLY=false \
    bash "$script_dir/scheduler.sh" "$mode" > "$sources" 2>&1 || rc=$?
  [[ "$rc" == 0 ]] || { cat "$sources" >&2; echo "scheduler-pause-startup.test.sh: traced $mode exited $rc" >&2; exit 1; }
  ! grep -Fq '/runtime-env.sh' "$sources" || { echo "scheduler-pause-startup.test.sh: $mode sourced runtime-env.sh" >&2; exit 1; }
  ! grep -Fq '/config-reconcile.sh' "$sources" || { echo "scheduler-pause-startup.test.sh: $mode sourced config-reconcile.sh" >&2; exit 1; }
  ! grep -Fq '/scheduler.d/core.sh' "$sources" || { echo "scheduler-pause-startup.test.sh: $mode sourced core.sh" >&2; exit 1; }
  : > "$log"
  [[ -z "$heartbeat" ]] || rm -f -- "$heartbeat"
  rc=0
  env -u AGENT_HOME -u AUTOPILOT_PAUSE_FILE \
    ZF_HOME="$state_home" MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" \
    MAC_AUTOPILOT_RUNTIME_DIR="$runtime" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json" \
    AUTOPI_TEST_LIBRARY_ONLY=false bash "$script_dir/scheduler.sh" "$mode" > "$output" 2>&1 || rc=$?
  [[ "$rc" == 0 ]] || { cat "$output" >&2; echo "scheduler-pause-startup.test.sh: $mode exited $rc" >&2; exit 1; }
  grep -Fq "$paused_line" "$log" || { cat "$log" >&2; echo "scheduler-pause-startup.test.sh: $mode did not log its paused line" >&2; exit 1; }
  if [[ -n "$heartbeat" ]]; then
    [[ -s "$heartbeat" ]] || { cat "$log" >&2; echo "scheduler-pause-startup.test.sh: $mode did not write $heartbeat" >&2; exit 1; }
    [[ "$(cat "$heartbeat")" =~ ^[0-9]+$ ]] || { cat "$log" >&2; echo "scheduler-pause-startup.test.sh: $mode wrote an invalid $heartbeat" >&2; exit 1; }
  fi
  cpu_row="$(grep -F "station-cpu mode=$cpu_mode " "$log" || true)"
  cpu_value="${cpu_row##* cpu=}"
  [[ "$cpu_value" =~ ^[0-9]+\.[0-9]{3}$ ]] \
    || { cat "$log" >&2; echo "scheduler-pause-startup.test.sh: $mode lost its numeric station-cpu row" >&2; exit 1; }
  awk -v cpu="$cpu_value" 'BEGIN { exit !(cpu < 0.5) }' \
    || { echo "scheduler-pause-startup.test.sh: $mode used $cpu_value CPU-s under PAUSE" >&2; exit 1; }
  ! grep -Fq '/config-reconcile.sh' "$sources" || { echo "scheduler-pause-startup.test.sh: $mode sourced config-reconcile.sh" >&2; exit 1; }
  ! grep -Fq '/scheduler.d/core.sh' "$sources" || { echo "scheduler-pause-startup.test.sh: $mode sourced core.sh" >&2; exit 1; }
  printf '%s station-cpu=%ss\n' "$cpu_mode" "$cpu_value"
}

run_paused_factory_station() {
  local wrong_runtime="$fixture/supervisor/autopi" log="$factory_runtime/scheduler.log" output="$fixture/output-factory" heartbeat="$factory_runtime/.existing-walk-epoch" rc=0 cpu_row cpu_value
  rm -f -- "$heartbeat" "$wrong_runtime/.existing-walk-epoch"
  mkdir -p "$factory_runtime"
  : > "$log"
  env -u AGENT_HOME -u AUTOPILOT_PAUSE_FILE -u MAC_AUTOPILOT_RUNTIME_DIR \
    ZF_HOME="$state_home" ZF_FACTORY_CONFIGURED=1 ZF_FACTORY_STATE_ROOT="$factory_state" \
    ZF_FACTORY_HOST_STATE_ROOT="$factory_host_state" AUTOPILOT_PAUSE_FILE="$factory_state/PAUSE" \
    MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" \
    AUTOPI_TEST_LIBRARY_ONLY=false bash "$script_dir/scheduler.sh" --existing-walk > "$output" 2>&1 || rc=$?
  [[ "$rc" == 0 ]] || { cat "$output" >&2; echo "scheduler-pause-startup.test.sh: factory existing-walk exited $rc" >&2; exit 1; }
  grep -Fq "existing-walk paused by $factory_state/PAUSE: no pass" "$log" \
    || { cat "$log" >&2; echo 'scheduler-pause-startup.test.sh: factory pause line used the wrong runtime directory' >&2; exit 1; }
  [[ -s "$heartbeat" ]] || { cat "$log" >&2; echo 'scheduler-pause-startup.test.sh: factory existing-walk did not write its heartbeat' >&2; exit 1; }
  [[ ! -e "$wrong_runtime/.existing-walk-epoch" ]] \
    || { echo 'scheduler-pause-startup.test.sh: factory existing-walk wrote its heartbeat outside the host runtime directory' >&2; exit 1; }
  cpu_row="$(grep -F 'station-cpu mode=existing-walk ' "$log" || true)"
  cpu_value="${cpu_row##* cpu=}"
  [[ "$cpu_value" =~ ^[0-9]+\.[0-9]{3}$ ]] \
    || { cat "$log" >&2; echo 'scheduler-pause-startup.test.sh: factory existing-walk lost its numeric station-cpu row' >&2; exit 1; }
  awk -v cpu="$cpu_value" 'BEGIN { exit !(cpu < 0.5) }' \
    || { echo "scheduler-pause-startup.test.sh: factory existing-walk used $cpu_value CPU-s under PAUSE" >&2; exit 1; }
}

run_paused_harvest
run_paused_station --dispatch-station "dispatch station paused by $state_home/PAUSE: no dispatch" dispatch-station
run_paused_station --intake-judge "intake-judge paused by $state_home/PAUSE: no pass" intake-judge
run_paused_station --existing-walk "existing-walk paused by $state_home/PAUSE: no pass" existing-walk
run_paused_station --release-deps "release-deps paused by $state_home/PAUSE: no pass" release-deps
run_paused_station --ci-admission "ci station paused by $state_home/PAUSE: no admission" ci-admission
run_paused_factory_station

echo 'scheduler-pause-startup.test.sh: pass (paused station modes exit before heavy sources and retain their pause and station-cpu rows)'
