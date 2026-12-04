#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/fork-census"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export AUTOPI_TEST_LIBRARY_ONLY=true
cp "$here/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
python3 - "$MAC_AUTOPILOT_RUNTIME_DIR" <<'PY'
import json
from pathlib import Path
import sys

runtime = Path(sys.argv[1])
units = [{"id": f"issue-{i}", "stage": "implement-pending", "task": "work", "footprint_source": "pr-diff", "footprint": [f"packages/example/{i}.py"], "history": []} for i in range(40)]
(runtime / "units.json").write_text(json.dumps({"units": units}) + "\n")
(runtime / ".dispatch-why").write_text("".join(f"issue-{i}\thost-capacity\n" for i in range(80)))
PY
if [[ -n "${AUTOPI_FORK_CENSUS_MARKERS:-}" ]]; then
  A="$MAC_AUTOPILOT_RUNTIME_DIR"
  source "$here/scheduler.d/cpu-profile.sh"
  cpu_snapshot; init_cpu=$CPU_SAMPLE_MS
  printf '%s\t%s\tstart\tscheduler_init\tunknown\n' "$EPOCHREALTIME" "$BASHPID" >> "$AUTOPI_FORK_CENSUS_MARKERS"
fi
source "$here/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
if [[ -n "${AUTOPI_FORK_CENSUS_MARKERS:-}" ]]; then
  cpu_snapshot; cpu_delta "$init_cpu" "$CPU_SAMPLE_MS"
  scheduler_fork_census_mark end scheduler_init "$CPU_DELTA"
fi
scope_impl="$(declare -f scheduler_footprint)"
eval "${scope_impl/#scheduler_footprint /original_scheduler_footprint }"
scheduler_footprint() { printf 'call\n' >> "$fixture/scope-calls"; original_scheduler_footprint "$@"; }
grep() { printf 'call\n' >> "$fixture/grep-calls"; command grep "$@"; }
active_footprint_snapshot() { printf '[]\n'; }
refill_stopped() { return 1; }
tick_prs_prime() { :; }
tick_gh_calls_count() { printf '0\n'; }
say() { :; }
dispatch_why_load
phase intake_footprint_snapshot > "$fixture/owners.json"
phase dispatch_why_save
jq -e 'length == 40 and all(.[]; .stage == "implement-pending" and (.footprint | length) == 1)' "$fixture/owners.json" >/dev/null
[[ "$(wc -l < "$A/.dispatch-why")" == 40 ]]
[[ "$TICK_PHASE_DETAILS" == *intake_footprint_snapshot* && "$TICK_PHASE_DETAILS" == *dispatch_why_save* ]]
[[ ! -s "$fixture/scope-calls" ]] || { printf 'FAIL: intake resolved direct scopes once per unit\n' >&2; exit 1; }
[[ ! -s "$fixture/grep-calls" ]] || { printf 'FAIL: dispatch started grep while pruning reasons\n' >&2; exit 1; }
printf 'PASS: intake owners and dispatch reasons\n'
