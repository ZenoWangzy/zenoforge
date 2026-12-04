#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
python3 "$here/scheduler-fork-census.test.py"
if ! command -v strace >/dev/null 2>&1; then printf 'SKIP: strace unavailable\n'; exit 0; fi
record="$test_env_root/fork-census.log"
python3 "$here/scheduler-fork-census.py" --record "$record" -- bash "$here/scheduler-fork-census.test.sh"
line="$(cat "$record")"
[[ "$line" =~ scheduler_init:forks=([0-9]+)/cpu=([0-9]+\.[0-9]+s|unknown) ]] || { echo 'FAIL: startup census missing' >&2; exit 1; }
(( BASH_REMATCH[1] <= 350 )) || { echo "FAIL: scheduler startup created ${BASH_REMATCH[1]} processes" >&2; exit 1; }
printf 'PASS: scheduler startup process budget\n'
