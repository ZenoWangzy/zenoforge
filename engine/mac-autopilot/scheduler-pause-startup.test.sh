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

setup_deployed_engine_case() {
  local case_name="$1" named_factory="$2" case_root="$fixture/deployed-$case_name" engine_dir="$fixture/deployed-$case_name/engine" \
    autopilot_dir="$fixture/deployed-$case_name/engine/mac-autopilot" engine_source="$(cd -- "$script_dir/.." && pwd -P)" \
    autopilot_source="$script_dir" state_home="$fixture/deployed-$case_name/home" item factory_state registry checkout runtime_dir
  mkdir -p "$autopilot_dir" "$state_home" "$case_root/supervisor"
  for item in "$engine_source"/*; do
    [[ "${item##*/}" == mac-autopilot ]] && continue
    ln -s "$item" "$engine_dir/${item##*/}"
  done
  for item in "$autopilot_source"/*; do
    ln -s "$item" "$autopilot_dir/${item##*/}"
  done
  printf '[[ -n "${ZF_HOME+x}" ]] || export ZF_HOME=%q\n' "$state_home" > "$engine_dir/deploy.env"
  if [[ "$named_factory" == true ]]; then
    factory_state="$case_root/factory-state"
    registry="$state_home/factories.json"
    checkout="$factory_state/checkout"
    mkdir -p "$checkout" "$factory_state/hosts/host-one"
    jq -n --arg state "$factory_state" \
      '{schema_version:1,factories:[{name:"alpha",target_repository:"owner/alpha-target",issue_tracker:{provider:"github",repository:"ZenoWangzy/zenoforge"},engine_selector:"stable",state_root:$state,control_record:($state+"/PAUSE")}]}' \
      > "$registry"
    git -C "$checkout" init -q -b main
    git -C "$checkout" remote add origin https://github.com/owner/alpha-target.git
    printf '[[ -n "${ZF_FACTORY_NAME+x}" ]] || export ZF_FACTORY_NAME=alpha\n' >> "$engine_dir/deploy.env"
    printf '[[ -n "${ZF_FACTORY_CONFIG_FILE+x}" ]] || export ZF_FACTORY_CONFIG_FILE=%q\n' "$registry" >> "$engine_dir/deploy.env"
    touch "$factory_state/PAUSE"
    runtime_dir="$factory_state/hosts/host-one/.scratch-supervisor/autopi"
  else
    touch "$state_home/PAUSE"
    runtime_dir="$case_root/supervisor/autopi"
  fi
  mkdir -p "$runtime_dir"
  cp "$script_dir/config.template.json" "$runtime_dir/config.json"
}

deployed_full_path_runtime() {
  local case_name="$1" case_root="$fixture/deployed-$1" autopilot_dir="$fixture/deployed-$1/engine/mac-autopilot" \
    trace="$fixture/deployed-$1/full-path-trace" rc=0 runtime_line runtime
  env -u AGENT_HOME -u ZF_HOME -u ZF_FACTORY_NAME -u ZF_FACTORY_CONFIG_FILE -u ZF_FACTORY_CONFIGURED \
    -u ZF_REPO -u ZF_GH_REPO -u MAC_AUTOPILOT_RUNTIME_DIR \
    ZF_HOST_ID=host-one MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$case_root/supervisor" \
    BASH_ENV="$fixture/xtrace-env" AUTOPI_TEST_LIBRARY_ONLY=true \
    bash "$autopilot_dir/scheduler.sh" --existing-walk > "$trace" 2>&1 || rc=$?
  [[ "$rc" == 0 ]] || { tail -n 30 "$trace" >&2; echo "scheduler-pause-startup.test.sh: $case_name full path exited $rc" >&2; exit 1; }
  grep -Fq "$autopilot_dir/runtime-env.sh" "$trace" \
    || { tail -n 30 "$trace" >&2; echo "scheduler-pause-startup.test.sh: $case_name full path did not source runtime-env.sh" >&2; exit 1; }
  runtime_line="$(grep -F 'MAC_AUTOPILOT_RUNTIME_DIR=' "$trace" | tail -n 1 || true)"
  runtime="${runtime_line##*MAC_AUTOPILOT_RUNTIME_DIR=}"
  runtime="${runtime%%[[:space:]]*}"
  [[ "$runtime" == /* ]] || { tail -n 30 "$trace" >&2; echo "scheduler-pause-startup.test.sh: $case_name full path did not resolve its runtime directory" >&2; exit 1; }
  printf '%s\n' "$runtime"
}

run_deployed_paused_mode() {
  local case_name="$1" runtime="$2" mode="$3" cpu_mode="$4" paused_line="$5" heartbeat_name="$6" \
    case_root="$fixture/deployed-$1" autopilot_dir="$fixture/deployed-$1/engine/mac-autopilot" trace="$fixture/deployed-$1/sources-$4" \
    output="$fixture/deployed-$1/output-$4" log="$2/scheduler.log" heartbeat="$2/$6" rc=0 cpu_row cpu_value trace_rc=0 \
    pass min max median sorted
  local -a cpu_values=() sorted_values=()
  env -u AGENT_HOME -u ZF_HOME -u ZF_FACTORY_NAME -u ZF_FACTORY_CONFIG_FILE -u ZF_FACTORY_CONFIGURED -u AUTOPILOT_PAUSE_FILE \
    -u ZF_REPO -u ZF_GH_REPO -u MAC_AUTOPILOT_RUNTIME_DIR \
    ZF_HOST_ID=host-one MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$case_root/supervisor" \
    BASH_ENV="$fixture/xtrace-env" AUTOPI_TEST_LIBRARY_ONLY=false \
    bash "$autopilot_dir/scheduler.sh" "$mode" > "$trace" 2>&1 || trace_rc=$?
  [[ "$trace_rc" == 0 ]] || { tail -n 30 "$trace" >&2; echo "scheduler-pause-startup.test.sh: $case_name $mode traced pass exited $trace_rc" >&2; exit 1; }
  grep -Fq "$case_root/engine/mac-autopilot/../config.sh" "$trace" \
    || { echo "scheduler-pause-startup.test.sh: $case_name $mode did not resolve its deployed config" >&2; exit 1; }
  ! grep -Fq "$autopilot_dir/runtime-env.sh" "$trace" \
    || { echo "scheduler-pause-startup.test.sh: $case_name $mode sourced runtime-env.sh" >&2; exit 1; }
  ! grep -Fq "$case_root/engine/config-reconcile.sh" "$trace" \
    || { echo "scheduler-pause-startup.test.sh: $case_name $mode sourced config-reconcile.sh" >&2; exit 1; }
  ! grep -Fq "$autopilot_dir/scheduler.d/core.sh" "$trace" \
    || { echo "scheduler-pause-startup.test.sh: $case_name $mode sourced core.sh" >&2; exit 1; }
  for pass in 1 2 3 4 5; do
    rm -f -- "$heartbeat"
    : > "$log"
    rc=0
    env -u AGENT_HOME -u ZF_HOME -u ZF_FACTORY_NAME -u ZF_FACTORY_CONFIG_FILE -u ZF_FACTORY_CONFIGURED -u AUTOPILOT_PAUSE_FILE \
      -u ZF_REPO -u ZF_GH_REPO -u MAC_AUTOPILOT_RUNTIME_DIR \
      ZF_HOST_ID=host-one MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$case_root/supervisor" \
      AUTOPI_TEST_LIBRARY_ONLY=false \
      bash "$autopilot_dir/scheduler.sh" "$mode" > "$output" 2>&1 || rc=$?
    [[ "$rc" == 0 ]] || { cat "$output" >&2; echo "scheduler-pause-startup.test.sh: $case_name $mode exited $rc" >&2; exit 1; }
    grep -Fq "$paused_line" "$log" || { cat "$log" >&2; echo "scheduler-pause-startup.test.sh: $case_name $mode did not log its pause line in the full-path runtime" >&2; exit 1; }
    [[ -s "$heartbeat" ]] || { cat "$log" >&2; echo "scheduler-pause-startup.test.sh: $case_name $mode did not write $heartbeat_name in the full-path runtime" >&2; exit 1; }
    [[ "$(cat "$heartbeat")" =~ ^[0-9]+$ ]] || { cat "$log" >&2; echo "scheduler-pause-startup.test.sh: $case_name $mode wrote an invalid $heartbeat_name" >&2; exit 1; }
    cpu_row="$(grep -F "station-cpu mode=$cpu_mode " "$log" || true)"
    cpu_value="${cpu_row##* cpu=}"
    [[ "$cpu_value" =~ ^[0-9]+\.[0-9]{3}$ ]] \
      || { cat "$log" >&2; echo "scheduler-pause-startup.test.sh: $case_name $mode lost its numeric station-cpu row" >&2; exit 1; }
    awk -v cpu="$cpu_value" 'BEGIN { exit !(cpu < 0.5) }' \
      || { echo "scheduler-pause-startup.test.sh: $case_name $mode used $cpu_value CPU-s under PAUSE" >&2; exit 1; }
    cpu_values+=("$cpu_value")
  done
  sorted="$(printf '%s\n' "${cpu_values[@]}" | sort -n)"
  mapfile -t sorted_values <<< "$sorted"
  min="${sorted_values[0]}"
  median="${sorted_values[2]}"
  max="${sorted_values[4]}"
  printf '%s %s station-cpu median=%ss range=%s-%ss runs=%s\n' "$case_name" "$cpu_mode" "$median" "$min" "$max" "${#cpu_values[@]}"
}

run_unresolved_deployed_factory() {
  local case_name=unresolved-factory case_root="$fixture/deployed-unresolved-factory" \
    autopilot_dir="$fixture/deployed-unresolved-factory/engine/mac-autopilot" state_home="$fixture/deployed-unresolved-factory/home" \
    guessed_runtime="$fixture/deployed-unresolved-factory/supervisor/autopi" trace="$fixture/deployed-unresolved-factory/unresolved-trace" rc=0
  setup_deployed_engine_case "$case_name" true
  sed -i 's/export ZF_FACTORY_NAME=alpha/export ZF_FACTORY_NAME=missing/' "$case_root/engine/deploy.env"
  touch "$state_home/PAUSE"
  env -u AGENT_HOME -u ZF_HOME -u ZF_FACTORY_NAME -u ZF_FACTORY_CONFIG_FILE -u ZF_FACTORY_CONFIGURED -u AUTOPILOT_PAUSE_FILE \
    -u ZF_REPO -u ZF_GH_REPO -u MAC_AUTOPILOT_RUNTIME_DIR \
    ZF_HOST_ID=host-one MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$case_root/supervisor" \
    BASH_ENV="$fixture/xtrace-env" AUTOPI_TEST_LIBRARY_ONLY=false \
    bash "$autopilot_dir/scheduler.sh" --existing-walk > "$trace" 2>&1 || rc=$?
  [[ "$rc" != 0 ]] || { tail -n 30 "$trace" >&2; echo 'scheduler-pause-startup.test.sh: unresolved factory config exited successfully' >&2; exit 1; }
  grep -Fq "$autopilot_dir/runtime-env.sh" "$trace" \
    || { tail -n 30 "$trace" >&2; echo 'scheduler-pause-startup.test.sh: unresolved factory config skipped full startup' >&2; exit 1; }
  grep -Fq 'factory missing: configuration record is missing' "$trace" \
    || { tail -n 30 "$trace" >&2; echo 'scheduler-pause-startup.test.sh: unresolved factory failure was not reported' >&2; exit 1; }
  [[ ! -e "$guessed_runtime/.existing-walk-epoch" ]] \
    || { echo 'scheduler-pause-startup.test.sh: unresolved factory config wrote a guessed runtime heartbeat' >&2; exit 1; }
  printf '%s\n' 'unresolved factory falls through to full startup without writing a guessed heartbeat'
}

run_deployed_engine_cases() {
  local case_name case_named case_root state_home pause_file runtime
  for case_name in default named-factory; do
    case_named=false
    [[ "$case_name" != named-factory ]] || case_named=true
    setup_deployed_engine_case "$case_name" "$case_named"
    case_root="$fixture/deployed-$case_name"
    state_home="$case_root/home"
    pause_file="$state_home/PAUSE"
    if [[ "$case_named" == true ]]; then pause_file="$case_root/factory-state/PAUSE"; fi
    runtime="$(deployed_full_path_runtime "$case_name")"
    run_deployed_paused_mode "$case_name" "$runtime" --dispatch-station dispatch-station "dispatch station paused by $pause_file: no dispatch" .dispatch-station-epoch
    run_deployed_paused_mode "$case_name" "$runtime" --intake-judge intake-judge "intake-judge paused by $pause_file: no pass" .intake-judge-epoch
    run_deployed_paused_mode "$case_name" "$runtime" --existing-walk existing-walk "existing-walk paused by $pause_file: no pass" .existing-walk-epoch
    run_deployed_paused_mode "$case_name" "$runtime" --release-deps release-deps "release-deps paused by $pause_file: no pass" .release-deps-epoch
    run_deployed_paused_mode "$case_name" "$runtime" --ci-admission ci-admission "ci station paused by $pause_file: no admission" .ci-station-epoch
  done
}

run_paused_harvest
run_paused_station --dispatch-station "dispatch station paused by $state_home/PAUSE: no dispatch" dispatch-station
run_paused_station --intake-judge "intake-judge paused by $state_home/PAUSE: no pass" intake-judge
run_paused_station --existing-walk "existing-walk paused by $state_home/PAUSE: no pass" existing-walk
run_paused_station --release-deps "release-deps paused by $state_home/PAUSE: no pass" release-deps
run_paused_station --ci-admission "ci station paused by $state_home/PAUSE: no admission" ci-admission
run_paused_factory_station
run_deployed_engine_cases
run_unresolved_deployed_factory

echo 'scheduler-pause-startup.test.sh: pass (paused station modes exit before heavy sources and retain their pause and station-cpu rows)'
