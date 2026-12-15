#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/dispatch-pause"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
cp "$engine_dir/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

A="$MAC_AUTOPILOT_RUNTIME_DIR"; LOG="$A/scheduler.log"; UNITS="$A/units.json"; WORKERS="$A/workers.json"
PAUSE_FILE="$A/PAUSE"; STAMP="$(date -u +%FT%TZ)"; SCHED_LOCK_HELD=false
mkdir -p "$A/alerts"; touch "$PAUSE_FILE"
JQF_CALLS="$fixture/jqf-calls"; GH_CALLS="$fixture/gh-calls"
: > "$JQF_CALLS"; : > "$GH_CALLS"; : > "$LOG"
jqf_definition="$(declare -f jqf)"
eval "${jqf_definition/jqf/dispatch_pause_real_jqf}"
jqf() { printf 'jqf\n' >> "$JQF_CALLS"; dispatch_pause_real_jqf "$@"; }
gh() { printf '%s\n' "$*" >> "$GH_CALLS"; return 97; }
tick_step_lock_run() { shift; local runner="$1"; shift; TICK_STEP_LOCK_RESULT=acquired; "$runner" "$@"; }
tick_step_dispatch_pending_release_step_lock() { return 0; }
dispatch_pending_scheduler_lock_owned() { return 1; }
AGED_PR_ADMISSION_FD=1

set +e
dispatch_pending true
dispatch_rc=$?
set -e
[[ ! -s "$JQF_CALLS" && ! -s "$GH_CALLS" ]] \
  || { printf 'paused dispatch read candidates: jqf=%s gh=%s\n' "$(wc -l < "$JQF_CALLS")" "$(tr '\n' ';' < "$GH_CALLS")" >&2; exit 1; }
grep -Fq "dispatch pass paused by $PAUSE_FILE" "$LOG" || { echo 'paused dispatch did not report its stop' >&2; exit 1; }
printf 'dispatch-pause.test.sh: pass (rc=%s)\n' "$dispatch_rc"
