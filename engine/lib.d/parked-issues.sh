#!/usr/bin/env bash

zf_issue_parked() {
  local issue="$1" config_root="${ZF_CONFIG_ROOT:-${ZF_REPO_DIR:-${MAC_AUTOPILOT_ROOT:-}}/.zenoforge}" file result
  file="$config_root/parked-issues.json"
  [[ -e "$file" || -L "$file" ]] || return 1
  if ! result="$(jq -r --arg issue "$issue" '
    if type == "object" and (.parked_issues | type == "array")
      and all(.parked_issues[]; type == "number" and . > 0 and floor == .)
    then (.parked_issues | index($issue | tonumber) != null)
    else error("invalid parked_issues") end
  ' "$file" 2>/dev/null)"; then
    printf 'parked-issues: unreadable or invalid configuration: %s\n' "$file" >&2
    return 0
  fi
  case "$result" in
    true) return 0 ;;
    false) return 1 ;;
    *) printf 'parked-issues: unreadable or invalid configuration: %s\n' "$file" >&2; return 0 ;;
  esac
}
