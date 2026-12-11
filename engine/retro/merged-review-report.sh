#!/usr/bin/env bash
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$here/../mac-autopilot/runtime-env.sh"
exec python3 -B "$here/merged_review_report.py" "$@"
