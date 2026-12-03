#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
python3 "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/issue_flow.test.py"
