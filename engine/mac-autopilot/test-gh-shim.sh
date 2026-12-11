#!/usr/bin/env bash
set -euo pipefail
if declare -F tick_gh >/dev/null 2>&1; then
  if tick_gh "$@"; then
    exit 0
  else
    rc=$?
    if [[ "$rc" != 127 ]]; then exit "$rc"; fi
  fi
fi
if [[ "${1:-} ${2:-}" == 'issue view' && "${4:-}" == '--repo' && "${6:-}" == '--json' && "${7:-}" == 'number,body,state,labels' ]]; then
  command jq -cn --argjson number "${3:-0}" \
    '{number:$number,body:"Affected files: engine/eval/decision-stages.sh",state:"OPEN",labels:[{name:"ready-for-agent"}]}'
  exit $?
fi
printf 'fixture reached real gh: %s\n' "$*" >&2
exit 97
