#!/usr/bin/env bash
set -euo pipefail

agent_home=${AGENT_HOME:-${ZF_HOME:-$HOME/.zenoforge}}
pin_file=${ZF_ENGINE_PIN_FILE:-$agent_home/engine-pin}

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
    [[ "$ZF_BUILD_ENGINE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
    printf '%s\n' "$ZF_BUILD_ENGINE"
    return 0
  fi
  if [[ -e "$pin_file" ]]; then
    pin=$(cat -- "$pin_file") || return 1
    [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || return 1
    printf '%s\n' "$pin"
    return 0
  fi
  if pin=$(pin_from_live); then
    printf '%s\n' "$pin"
    return 0
  fi
  pin=$(jq -er '.engine | select(type == "string" and length > 0)') || return 1
  [[ "$pin" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
  printf '%s\n' "$pin"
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
    mkdir -p -- "$(dirname -- "$pin_file")"
    tmp="$pin_file.tmp.$$"
    umask 077
    printf '%s\n' "$2" > "$tmp"
    mv -- "$tmp" "$pin_file"
    ;;
  *)
    exit 2
    ;;
esac
