#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
python3 "$script_dir/dashboard_payload.test.py"
python3 "$script_dir/dashboard_trends.test.py"
python3 "$script_dir/dashboard_overview.test.py"
