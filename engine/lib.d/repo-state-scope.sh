#!/usr/bin/env bash

zf_repo_state_dir() {
  [[ $# -eq 2 && -n "$1" ]] || return 2
  local root="$1" repo="${2,,}"
  if [[ -z "$repo" || "$repo" == "zenowangzy/zenoforge" ]]; then
    printf '%s' "$root"
    return 0
  fi
  [[ "$repo" =~ ^[a-z0-9_.-]+/[a-z0-9_.-]+$ ]] || return 1
  printf '%s/%s' "$root" "${repo/\//__}"
}

zf_current_repo_state_dir() {
  local repo="${REPO:-${ZF_REPO:-}}" root="${STATE_DIR:-}" scope="${ZF_STATE_REPO_SCOPE:-}"
  if [[ "$scope" == "${repo,,}" && -n "$root" ]]; then
    printf '%s' "$root"
    return 0
  fi
  if [[ -z "$repo" ]]; then
    repo="$(git -C "${ZF_REPO_DIR:-${REPO_DIR:-.}}" remote get-url origin 2>/dev/null \
      | sed -E 's#^(git@[^:]+:|[a-z+]+://([^/@]+@)?[^/]+/)##; s#\.git$##' || true)"
  fi
  if [[ "${ZF_FACTORY_CONFIGURED:-0}" == 1 ]]; then
    root="$ZF_FACTORY_HOST_STATE_ROOT/state"
  elif [[ -z "$root" || -n "$scope" ]]; then
    root="${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}/state"
  fi
  zf_repo_state_dir "$root" "$repo"
}
