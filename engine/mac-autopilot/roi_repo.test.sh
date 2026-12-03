#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
python3 "$(dirname -- "${BASH_SOURCE[0]}")/roi_repo.test.py"
python3 "$(dirname -- "${BASH_SOURCE[0]}")/roi_ledger.test.py"
