#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export ZF_REPO= RELEASE_TRAIN_REPO=
python3 "$here/health-history.test.py"
R="$test_env_root/rotation"
mkdir -p "$R/alerts" "$AGENT_HOME/logs"
A="$R" LOG="$R/scheduler.log"
source "$here/scheduler.d/cleanup.sh"
python3 - "$LOG" <<'PY'
import sys
open(sys.argv[1], 'w').write('[2026-10-26T00:00:00Z] retained\n' + 'x' * 5242880)
PY
rotate_logs
python3 - "$LOG" <<'PY'
import sys
open(sys.argv[1], 'w').write('[2026-11-24T00:00:00Z] next\n' + 'x' * 5242880)
PY
rotate_logs
archive=("$LOG".*.gz)
[[ ${#archive[@]} == 1 ]]
gzip -cd "${archive[0]}" | grep '^\[2026-10-26T00:00:00Z\] retained' >/dev/null
touch -d '29 days ago' "${archive[0]}"
rotate_logs
[[ -f "${archive[0]}" ]]
touch -d '32 days ago' "${archive[0]}"
rotate_logs
[[ ! -e "${archive[0]}" ]]
