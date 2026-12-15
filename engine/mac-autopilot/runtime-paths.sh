#!/usr/bin/env bash
autopilot_factory_config_present() {
  local here="$1" config_file="${ZF_FACTORY_CONFIG_FILE:-${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}/factories.json}"
  [[ -f "$here/../deploy.env" || -n "${ZF_FACTORY_CONFIG_FILE:-}" || -e "$config_file" \
    || ( -n "${ZF_FACTORY_NAME:-}" && "${ZF_FACTORY_NAME:-}" != default ) ]]
}

autopilot_runtime_paths() {
  local here="$1" factory_config_resolved="${2:-false}"
  if [[ "$factory_config_resolved" != true && "${ZF_FACTORY_CONFIGURED:-0}" != 1 ]] \
    && autopilot_factory_config_present "$here"; then
    return 1
  fi
  AGENT_HOME="${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}"
  if [[ "${ZF_FACTORY_CONFIGURED:-0}" == 1 ]]; then
    [[ -n "${ZF_FACTORY_STATE_ROOT:-}" && -n "${ZF_FACTORY_HOST_STATE_ROOT:-}" ]] || return 1
    MAC_AUTOPILOT_SUPERVISOR_DIR="$ZF_FACTORY_STATE_ROOT/.scratch-supervisor"
    MAC_AUTOPILOT_RUNTIME_DIR="$ZF_FACTORY_HOST_STATE_ROOT/.scratch-supervisor/autopi"
  else
    if [[ -z "${MAC_AUTOPILOT_ROOT:-}" ]]; then
      case "$here" in
        */.scratch-supervisor/autopi-versions/*/engine/mac-autopilot) MAC_AUTOPILOT_ROOT="${here%/.scratch-supervisor/autopi-versions/*}" ;;
        */.scratch-supervisor/autopi) MAC_AUTOPILOT_ROOT="${here%/.scratch-supervisor/autopi}" ;;
        */engine/mac-autopilot) MAC_AUTOPILOT_ROOT="${here%/engine/mac-autopilot}" ;;
        *) MAC_AUTOPILOT_ROOT="${ZF_REPO_DIR:-$here}" ;;
      esac
    fi
    MAC_AUTOPILOT_SUPERVISOR_DIR="${MAC_AUTOPILOT_SUPERVISOR_DIR:-$MAC_AUTOPILOT_ROOT/.scratch-supervisor}"
    MAC_AUTOPILOT_RUNTIME_DIR="${MAC_AUTOPILOT_RUNTIME_DIR:-$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi}"
  fi
  PAUSE_FILE="${AUTOPILOT_PAUSE_FILE:-$AGENT_HOME/PAUSE}"
  export MAC_AUTOPILOT_ROOT MAC_AUTOPILOT_SUPERVISOR_DIR MAC_AUTOPILOT_RUNTIME_DIR
}
