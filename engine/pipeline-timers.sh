#!/usr/bin/env bash
set -euo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/lib.sh"

timer_list="$(zf_config_file systemd/pipeline-timers.list || true)"
timer_list="$(zf_host_ops_file scripts/agent/systemd/pipeline-timers.list "$timer_list" config)"
[[ -r "$timer_list" ]] || { echo "pipeline-timers: list is missing or unreadable: ${timer_list:-systemd/pipeline-timers.list}" >&2; exit 1; }
local_timer_list="$AGENT_HOME/timers.local.list"
timer_repo="${ZF_REPO:-$REPO}"
timer_gh_timeout_sec="${GH_CALL_TIMEOUT_SEC:-60}"
unit_dest_dir="${SYSTEMD_USER_UNIT_DIR:-$HOME/.config/systemd/user}"
timer_setup_pending_dir="$AGENT_HOME/pipeline-timer-enable-pending"
if [[ "${ZF_COORD:-off}" != on ]]; then
  local_timer_list=/dev/null
fi
pipeline_timer_rows() {
  cat "$timer_list" "$local_timer_list" 2>/dev/null || true
  if ! awk -v prefix="$UNIT_PREFIX" '$1 == (prefix "-intake-judge.timer") || $1 == "zenoforge-intake-judge.timer" {found=1} END {exit !found}' \
    "$timer_list" "$local_timer_list" 2>/dev/null; then
    printf '%s\n' 'zenoforge-intake-judge.timer - timer-alerted-zenoforge-intake-judge.timer'
  fi
}
host_ops_dir="$(zf_host_ops_dir)"
host_unit_src_dir="$host_ops_dir/scripts/agent/systemd"
units_changed=0
declare -A unit_names=() unit_choices=() unit_ranks=()
unit_files=()

for unit_src_dir in "$ZF_ENGINE_DIR/systemd" "$ZF_CONFIG_ROOT/systemd" "$host_unit_src_dir"; do
  for unit_candidate in "$unit_src_dir"/*.service "$unit_src_dir"/*.timer; do
    [[ -f "$unit_candidate" ]] || continue
    unit_names["$(basename "$unit_candidate")"]=1
  done
done

for unit_name in "${!unit_names[@]}"; do
  unit_src="$(zf_config_file "systemd/$unit_name" || true)"
  unit_src="$(zf_host_ops_file "scripts/agent/systemd/$unit_name" "$unit_src" config)"
  [[ -f "$unit_src" ]] || continue
  unit_key="$unit_name"
  [[ "$unit_name" != zenoforge-* ]] || unit_key="$UNIT_PREFIX-${unit_name#zenoforge-}"
  unit_rank=0
  if [[ -n "${ZF_PACK_DIR:-}" && "$unit_src" == "$ZF_PACK_DIR/systemd/"* ]]; then unit_rank=2; fi
  if [[ -n "${ZF_CONFIG_ROOT:-}" && "$unit_src" == "$ZF_CONFIG_ROOT/systemd/"* ]]; then unit_rank=4; fi
  if [[ "$unit_src" == "$host_unit_src_dir/"* ]]; then
    unit_rank=-2
    if [[ -f "$host_ops_dir/config-files.list" ]] && grep -Fxq -- "scripts/agent/systemd/$unit_name" "$host_ops_dir/config-files.list"; then unit_rank=6; fi
  fi
  if [[ "$unit_name" == "$unit_key" ]]; then unit_rank=$((unit_rank + 1)); fi
  if (( unit_rank > ${unit_ranks[$unit_key]:--3} )); then
    unit_choices["$unit_key"]="$unit_src"
    unit_ranks["$unit_key"]="$unit_rank"
  fi
done
for unit_key in "${!unit_choices[@]}"; do
  if (( unit_ranks[$unit_key] < 0 )) && [[ -f "$unit_dest_dir/$unit_key" ]]; then continue; fi
  unit_files+=("${unit_choices[$unit_key]}")
done

declare -A timer_preexisting=()
while read -r timer _; do
  case "$timer" in
    ''|\#*) continue ;;
  esac
  timer="$UNIT_PREFIX-${timer#*-}"
  if [[ -e "$unit_dest_dir/$timer" || -L "$unit_dest_dir/$timer" ]]; then
    timer_preexisting["$timer"]=1
  else
    timer_preexisting["$timer"]=0
  fi
done < <(pipeline_timer_rows)

unitgen_args=()
if [[ "${ZF_TIMERS:-systemd}" != loop ]]; then
  for unit_file in "${unit_files[@]}"; do
    unitgen_args+=(--unit "$unit_file")
  done
fi
unitgen_status=0
unitgen_output="$(python3 "$ZF_ENGINE_DIR/unitgen.py" install \
  --templates "$ZF_ENGINE_DIR/systemd/templates" \
  --systemd-unit-dir "$unit_dest_dir" \
  --launchagents-dir "${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}" \
  --live "${MAC_AUTOPILOT_SUPERVISOR_DIR:-$ZF_REPO_DIR/.scratch-supervisor}/autopi-live" \
  --unit-prefix "$UNIT_PREFIX" \
  --report-changes "${unitgen_args[@]}")" || unitgen_status=$?
while IFS= read -r updated_unit; do
  [[ "$updated_unit" == changed:* ]] || continue
  units_changed=1
  echo "pipeline-timers: installed updated unit: ${updated_unit#changed:} -> $unit_dest_dir" >&2
done <<< "$unitgen_output"
if (( unitgen_status != 0 )); then
  echo 'pipeline-timers: unitgen install failed' >&2
fi
if [[ -f "${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}/.unitgen.changed" ]]; then
  units_changed=1
fi
if [[ "$units_changed" == 1 ]]; then
  if systemctl --user daemon-reload; then
    echo 'pipeline-timers: daemon-reload applied installed units' >&2
  else
    echo 'pipeline-timers: daemon-reload failed after installing units' >&2
  fi
fi

timer_pause_resume=""
if [[ -s "$AGENT_HOME/PAUSE" ]]; then
  timer_pause_resume="$(jq -r '(.resume? // empty) | strings' "$AGENT_HOME/PAUSE" 2>/dev/null | tr -s ' \t;,' '\n' || true)"
fi

stop_file="${ZF_STOP_FILE:-${ZF_HOME:-$HOME/.zenoforge}/state/ZENOFORGE-STOP}"
while read -r timer timer_off_variable timer_alert_marker; do
  case "$timer" in
    ''|\#*) continue ;;
  esac
  timer_alert_marker="${timer_alert_marker/-${timer%%-*}-/-${UNIT_PREFIX}-}"
  timer="$UNIT_PREFIX-${timer#*-}"
  timer_alerted_file="$AGENT_HOME/$timer_alert_marker"
  timer_preexisting_state="${timer_preexisting[$timer]-}"
  if [[ -z "$timer_preexisting_state" ]]; then
    echo "pipeline-timers: left $timer alone: its pre-install state was not captured" >&2
    rm -f "$timer_alerted_file"
    continue
  fi
  timer_setup_pending_file="$timer_setup_pending_dir/$timer"
  timer_setup_pending=0
  if [[ -e "$timer_setup_pending_file" ]]; then timer_setup_pending=1; fi
  if [[ "$timer_preexisting_state" == 0 ]]; then
    mkdir -p "$timer_setup_pending_dir"
    : > "$timer_setup_pending_file"
    timer_setup_pending=1
  fi
  if [[ -n "$timer_pause_resume" ]] && grep -Fxq -- "$timer" <<< "$timer_pause_resume"; then
    echo "pipeline-timers: left $timer alone: the PAUSE file names it in resume" >&2
    rm -f "$timer_alerted_file"
    continue
  fi
  if [[ -e "$stop_file" ]]; then
    echo "pipeline-timers: left $timer alone: ZENOFORGE-STOP is set at $stop_file" >&2
    continue
  fi
  if [[ "$timer_off_variable" != - ]]; then
    timer_mode="$(gh_timeout "${timer_gh_timeout_sec}s" variable get "$timer_off_variable" \
      --repo "$timer_repo" 2>/dev/null || echo observe)"
    timer_mode="$(echo "$timer_mode" | tr -d '[:space:]')"
    if [[ "$timer_mode" == off ]]; then
      rm -f "$timer_alerted_file"
      continue
    fi
  fi

  timer_enabled_state=''
  timer_enabled=0
  if timer_enabled_state="$(systemctl --user is-enabled "$timer" 2>/dev/null)"; then timer_enabled=1; fi
  if [[ -z "$timer_enabled_state" ]]; then
    echo "pipeline-timers: left $timer alone: could not read its enabled state after installation" >&2
    rm -f "$timer_alerted_file"
    continue
  fi
  if [[ "$timer_enabled_state" == masked || "$timer_enabled_state" == masked-runtime ]]; then
    echo "pipeline-timers: left $timer masked" >&2
    rm -f "$timer_alerted_file" "$timer_setup_pending_file"
    continue
  fi
  if [[ "$timer_preexisting_state" == 1 && "$timer_enabled" == 0 && "$timer_setup_pending" == 0 ]]; then
    echo "pipeline-timers: left $timer unchanged; existing unit state is $timer_enabled_state" >&2
    rm -f "$timer_alerted_file"
    continue
  fi

  timer_repair_action=''
  if [[ "$timer_enabled" == 0 ]]; then
    timer_repair_action='enable --now'
    if systemctl --user enable --now "$timer"; then
      echo "pipeline-timers: enabled and started $timer" >&2
    else
      echo "pipeline-timers: failed to enable and start $timer" >&2
    fi
  elif systemctl --user is-active --quiet "$timer"; then
    rm -f "$timer_alerted_file" "$timer_setup_pending_file"
    continue
  else
    timer_repair_action=start
    if systemctl --user start "$timer"; then
      echo "pipeline-timers: started $timer because it was inactive" >&2
    else
      echo "pipeline-timers: failed to start $timer because it was inactive" >&2
    fi
  fi

  if systemctl --user is-active --quiet "$timer"; then
    echo "pipeline-timers: recovered $timer; no alert needed" >&2
    rm -f "$timer_alerted_file" "$timer_setup_pending_file"
    continue
  fi
  echo "pipeline-timers: $timer remains inactive after systemctl --user $timer_repair_action" >&2
  if [[ ! -f "$timer_alerted_file" ]]; then
    supervisor_inbox_append timer-outage \
      "timer=$timer observed=inactive repair_command=\"systemctl --user $timer_repair_action $timer\" status_command=\"systemctl --user status $timer\"" \
      2>/dev/null || true
    touch "$timer_alerted_file" 2>/dev/null || true
  fi
done < <(pipeline_timer_rows)
