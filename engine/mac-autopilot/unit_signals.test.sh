#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
command -v python3 >/dev/null || { echo "unit_signals.test.sh: python3 is required" >&2; exit 1; }
python3 "$script_dir/unit_signals.test.py" || { echo 'unit_signals.test.sh: signal fixtures failed' >&2; exit 1; }
echo 'ok - unit signal fixtures'
