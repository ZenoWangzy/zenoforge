#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
legacy_namespace=${ZF_ENGINE_PIN_LEGACY_NAMESPACE:-vecta}
agent_home=${AGENT_HOME:-${ZF_HOME:-$HOME/.${legacy_namespace}-agent}}
state_home=${ZF_STATE_HOME:-${ZF_HOME:-$HOME/.zenoforge}/state}
pin_file=${ZF_ENGINE_PIN_FILE:-$state_home/engine-pin}
legacy_pin_file=${ZF_ENGINE_PIN_LEGACY_FILE:-$agent_home/engine-pin}
pin_config_root=${ZF_ENGINE_PIN_CONFIG_ROOT:-$state_home/engine-pin-configs}
legacy_pin_config_root=${ZF_ENGINE_PIN_LEGACY_CONFIG_ROOT:-$agent_home/engine-pin-configs}

resolve_engine_selection() {
  local selection=$1
  [[ "$selection" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
  if [[ "$selection" =~ ^[0-9a-f]{40}$ ]]; then
    printf '%s\n' "$selection"
  elif bash "$script_dir/release/channel.sh" validate "$selection" >/dev/null 2>&1; then
    bash "$script_dir/release/channel.sh" resolve "$selection"
  else
    printf '%s\n' "$selection"
  fi
}

pin_from_live() {
  local live=${ZF_ENGINE_LIVE:-$agent_home/engine-live} resolved version_dir pin version_id
  resolved=$(readlink -e -- "$live") || return 1
  version_dir=$(dirname -- "$resolved")
  if [[ -r "$version_dir/BUILD-INFO" ]]; then
    pin=$(sed -n -E 's/^(zenoforge_sha|engine_sha)=([0-9a-f]{40})$/\2/p' "$version_dir/BUILD-INFO" | head -n 1)
    [[ -z "$pin" ]] || { printf '%s\n' "$pin"; return 0; }
  fi
  version_id=$(basename -- "$version_dir")
  [[ "$version_id" =~ ^([0-9a-f]{40})([-_].*)?$ ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

desired_pin() {
  local pin
  if [[ -n "${ZF_BUILD_ENGINE:-}" ]]; then
    resolve_engine_selection "$ZF_BUILD_ENGINE"
    return $?
  fi
  if [[ -e "$pin_file" ]]; then
    pin=$(cat -- "$pin_file") || return 1
    [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || return 1
    printf '%s\n' "$pin"
    return 0
  fi
  if [[ -e "$legacy_pin_file" ]]; then
    pin=$(cat -- "$legacy_pin_file") || return 1
    [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || return 1
    write_pin_if_absent "$pin" || return 1
    pin=$(cat -- "$pin_file") || return 1
    [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || return 1
    printf '%s\n' "$pin"
    return 0
  fi
  if pin=$(pin_from_live); then
    printf '%s\n' "$pin"
    return 0
  fi
  [[ -z "${ZF_PIN_PATH:-}" ]] || return 1
  pin=$(jq -er '.engine | select(type == "string" and length > 0)') || return 1
  [[ "$pin" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
  printf '%s\n' "$pin"
}

write_pin() {
  mkdir -p -- "$(dirname -- "$pin_file")"
  chmod 700 -- "$(dirname -- "$pin_file")"
  local tmp="$pin_file.tmp.$$"
  umask 077
  printf '%s\n' "$1" > "$tmp"
  mv -- "$tmp" "$pin_file"
}

write_pin_if_absent() {
  mkdir -p -- "$(dirname -- "$pin_file")"
  chmod 700 -- "$(dirname -- "$pin_file")"
  local tmp="$pin_file.tmp.$$"
  umask 077
  printf '%s\n' "$1" > "$tmp"
  if ! ln -- "$tmp" "$pin_file" 2>/dev/null; then
    rm -f -- "$tmp"
    [[ -f "$pin_file" ]]
    return
  fi
  rm -f -- "$tmp"
}

pin_config_dir() {
  local engine_sha=$1 destination legacy stage
  [[ "$engine_sha" =~ ^[0-9a-f]{40}$ ]] || return 2
  destination="$pin_config_root/$engine_sha"
  legacy="$legacy_pin_config_root/$engine_sha"
  if [[ ! -d "$destination" && -d "$legacy" ]]; then
    mkdir -p -- "$pin_config_root"
    chmod 700 -- "$pin_config_root"
    stage="$pin_config_root/.${engine_sha}.$$.$RANDOM"
    mkdir -p -- "$stage"
    if ! cp -a -- "$legacy/." "$stage/"; then
      rm -rf -- "$stage"
      return 1
    fi
    if ! mv -T -- "$stage" "$destination"; then
      rm -rf -- "$stage"
      [[ -d "$destination" ]] || return 1
    fi
  fi
  [[ -d "$destination" ]] || return 1
  printf '%s\n' "$destination"
}

case "${1:-}" in
  candidate)
    (($# == 1)) || exit 2
    jq -er '.engine | select(type == "string" and length > 0)'
    ;;
  current)
    (($# == 1)) || exit 2
    pin_from_live
    ;;
  desired)
    (($# == 1)) || exit 2
    desired_pin
    ;;
  write)
    (($# == 2)) || exit 2
    [[ "$2" =~ ^[0-9a-f]{40}$ ]] || exit 2
    write_pin "$2"
    ;;
  config-dir)
    (($# == 2)) || exit 2
    pin_config_dir "$2"
    ;;
  *)
    exit 2
    ;;
esac
