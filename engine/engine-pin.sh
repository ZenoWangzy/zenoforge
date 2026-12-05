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
selection_root=$state_home/engine-selections

resolve_engine_selection() {
  local selection=$1
  if [[ "$selection" =~ ^[0-9a-f]{40}$ ]]; then
    printf '%s\n' "$selection"
  else
    bash "$script_dir/release/channel.sh" resolve "$selection"
  fi
}

engine_selection_valid() {
  [[ "$1" =~ ^[0-9a-f]{40}$ ]] || bash "$script_dir/release/channel.sh" validate "$1" >/dev/null 2>&1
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
  local selection pin
  if [[ -n "${ZF_BUILD_ENGINE:-}" ]]; then
    resolve_engine_selection "$ZF_BUILD_ENGINE"
    return $?
  fi
  if [[ -n "${ZF_ENGINE_CHANNEL:-}" ]]; then
    bash "$script_dir/release/channel.sh" validate "$ZF_ENGINE_CHANNEL" >/dev/null || return 2
    resolve_engine_selection "$ZF_ENGINE_CHANNEL"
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
  selection=$(jq -er '.engine | select(type == "string" and length > 0)') || return 1
  engine_selection_valid "$selection" || return 2
  resolve_engine_selection "$selection"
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

record_engine_selection() {
  local engine_sha=$1 selection=$2 snapshot="$pin_config_root/$1/build.json" tmp
  [[ "$engine_sha" =~ ^[0-9a-f]{40}$ ]] || return 2
  engine_selection_valid "$selection" || return 2
  umask 077
  if [[ -f "$snapshot" ]]; then
    tmp="$snapshot.tmp.$$"
    jq -c --arg selection "$selection" '.engine_selection = $selection' "$snapshot" > "$tmp" || return 1
    mv -- "$tmp" "$snapshot" || return 1
  fi
  mkdir -p -- "$selection_root"
  chmod 700 -- "$selection_root"
  tmp="$selection_root/$engine_sha.tmp.$$"
  printf '%s\n' "$selection" > "$tmp"
  mv -- "$tmp" "$selection_root/$engine_sha"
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

stored_engine_selection() {
  local engine_sha=$1 config selection=''
  if [[ -r "$selection_root/$engine_sha" ]]; then
    selection=$(cat -- "$selection_root/$engine_sha" 2>/dev/null || true)
  fi
  for config in "$pin_config_root/$engine_sha/build.json" "$legacy_pin_config_root/$engine_sha/build.json"; do
    if [[ -z "$selection" && -r "$config" ]]; then
      selection=$(jq -r '.engine_selection // empty' "$config" 2>/dev/null || true)
    fi
  done
  [[ -n "$selection" ]] && engine_selection_valid "$selection" || return 1
  printf '%s\n' "$selection"
}

selection_from_live() {
  local live=${ZF_ENGINE_LIVE:-$agent_home/engine-live} resolved version_dir active selection
  active=$(pin_from_live) || return 1
  resolved=$(readlink -e -- "$live") || return 1
  version_dir=$(dirname -- "$resolved")
  selection=$(stored_engine_selection "$active" 2>/dev/null || true)
  if [[ -z "$selection" && -r "$version_dir/BUILD-INFO" ]]; then
    selection=$(sed -n 's/^engine_selection=//p' "$version_dir/BUILD-INFO" | head -n 1)
  fi
  if [[ -n "$selection" ]] && engine_selection_valid "$selection"; then
    printf '%s\n' "$selection"
  else
    printf '%s\n' "$active"
  fi
}

requested_engine_selection() {
  local selection pin
  if [[ -n "${ZF_BUILD_ENGINE:-}" ]]; then
    if [[ ! "$ZF_BUILD_ENGINE" =~ ^[0-9a-f]{40}$ ]]; then
      bash "$script_dir/release/channel.sh" validate "$ZF_BUILD_ENGINE" >/dev/null || return 2
    fi
    printf '%s\n' "$ZF_BUILD_ENGINE"
    return 0
  fi
  if [[ -n "${ZF_ENGINE_CHANNEL:-}" ]]; then
    bash "$script_dir/release/channel.sh" validate "$ZF_ENGINE_CHANNEL" >/dev/null || return 2
    printf '%s\n' "$ZF_ENGINE_CHANNEL"
    return 0
  fi
  if [[ -e "$pin_file" ]]; then
    pin=$(cat -- "$pin_file") || return 1
    [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || return 1
    if selection=$(stored_engine_selection "$pin"); then
      printf '%s\n' "$selection"
      return 0
    fi
    printf '%s\n' "$pin"
    return 0
  fi
  if [[ -e "$legacy_pin_file" ]]; then
    pin=$(cat -- "$legacy_pin_file") || return 1
    [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || return 1
    write_pin_if_absent "$pin" || return 1
    pin=$(cat -- "$pin_file") || return 1
    [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || return 1
    if selection=$(stored_engine_selection "$pin"); then
      printf '%s\n' "$selection"
      return 0
    fi
    printf '%s\n' "$pin"
    return 0
  fi
  if pin_from_live >/dev/null 2>&1; then
    selection=$(selection_from_live) || return 1
    printf '%s\n' "$selection"
    return 0
  fi
  [[ -z "${ZF_PIN_PATH:-}" ]] || return 1
  selection=$(jq -er '.engine | select(type == "string" and length > 0)') || return 1
  if [[ ! "$selection" =~ ^[0-9a-f]{40}$ ]]; then
    bash "$script_dir/release/channel.sh" validate "$selection" >/dev/null || return 2
  fi
  printf '%s\n' "$selection"
}

pin_report() {
  local active selection
  active=$(pin_from_live) || return 1
  selection=$(selection_from_live) || return 1
  jq -cn --arg requested_selector "$selection" --arg active_sha "$active" \
    '{requested_selector:$requested_selector,active_sha:$active_sha}'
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
  report)
    (($# == 1)) || exit 2
    pin_report
    ;;
  resolve)
    (($# == 2)) || exit 2
    resolve_engine_selection "$2"
    ;;
  record-selection)
    (($# == 3)) || exit 2
    record_engine_selection "$2" "$3"
    ;;
  selection)
    (($# == 1)) || exit 2
    requested_engine_selection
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
