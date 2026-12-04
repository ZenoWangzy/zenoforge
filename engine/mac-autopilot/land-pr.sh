#!/usr/bin/env bash
set -euo pipefail
report="${5:-}"
[[ -n "$report" ]] || exit 64
printf '%s\n' 'FAILED not eligible for the direct-main lane; PR remains open for merge lane' > "$report.partial"
mv -f -- "$report.partial" "$report"
