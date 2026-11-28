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
printf 'fixture reached real gh: %s\n' "$*" >&2
exit 97
