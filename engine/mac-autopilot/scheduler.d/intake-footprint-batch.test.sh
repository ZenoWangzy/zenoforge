#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
repo="$(cd -- "$here/../.." && pwd -P)"
base="$test_env_root/intake-footprint-batch"

run_count() {
  local n="$1" fixture="$base/n$1"
  rm -rf -- "$fixture"
  mkdir -p "$fixture/supervisor/autopi/alerts" "$fixture/agent/state"
  (
    export MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
    export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi" AGENT_HOME="$fixture/agent"
    export AUTOPI_TEST_LIBRARY_ONLY=true
    cp "$here/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
    printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
    for ((i = 1; i <= n; i++)); do
      if (( i % 2 )); then printf '%s\n' '{"expected_packages":["packages/example/nested/x"]}' > "$fixture/agent/state/$i.json"; fi
    done
    jq -n --argjson n "$n" '{units: [range(1; $n + 1) as $i | {id: "u\($i)", issue: $i, stage: "implement-pending", history: [], task: "work\n## Key Files\n- engine/mac-autopilot/scheduler.sh\n- packages/example/file\($i).ts\n"}]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
    source "$here/scheduler.sh"
    unset AUTOPI_TEST_LIBRARY_ONLY
    active_footprint_snapshot() { printf '[]\n'; }
    calls="$fixture/calls"
    scope_impl="$(declare -f scheduler_footprint)"
    eval "${scope_impl/#scheduler_footprint /original_scheduler_footprint }"
    scheduler_footprint() { printf 'scheduler_footprint\n' >> "$calls"; original_scheduler_footprint "$@"; }
    for name in jq awk grep sed sort; do
      eval "$name() { printf '%s\\n' $name >> \"$calls\"; command $name \"\$@\"; }"
    done
    : > "$calls"
    intake_footprint_snapshot > "$fixture/owners.json"
    jq -e --argjson n "$n" 'length == $n' "$fixture/owners.json" > /dev/null
    sort "$calls" | uniq -c | awk '{print $2, $1}'
  )
}

five="$(run_count 5)"
ten="$(run_count 10)"
[[ "$five" != *scheduler_footprint* ]] || { printf 'FAIL: missing-scope rows still resolve one unit at a time (N=5): %s\n' "$five" >&2; exit 1; }
[[ "$five" == "$ten" ]] || { printf 'FAIL: process counts grow with missing-scope rows\n--- N=5\n%s\n--- N=10\n%s\n' "$five" "$ten" >&2; exit 1; }
printf 'PASS: missing-scope intake starts a constant number of processes\n'
