#!/usr/bin/env bash

zf_issue_state_dir() {
  local active_home="${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}"
  local configured_root="${STATE_DIR:-${ZF_STATE_DIR:-}}"
  local root="${1:-${configured_root:-$active_home/state}}"
  local repo="${2:-${REPO:-${ZF_REPO:-}}}"
  if [[ -n "${1:-}" && -n "$configured_root" && "$1" == "$active_home/state" ]]; then
    root="$configured_root"
  fi
  [[ "${repo,,}" == zenowangzy/zenoforge ]] && root="$root/zenowangzy__zenoforge"
  if [[ -n "${3:-}" ]]; then
    printf -v "$3" '%s' "$root"
  else
    printf '%s\n' "$root"
  fi
}
