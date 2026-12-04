#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/arbiter-lock-window"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
cp "$script_dir/config.template.json" "$fixture/supervisor/autopi/config.json"
printf '{"workers":[]}\n' > "$fixture/supervisor/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

dead_park_exit() { :; }
supervisor_parked_unpark_sweeps() { :; }
supervisor_needs_human_sweep() { :; }
supervisor_cap_exhausted_sweep() { :; }
codex_week_stopped() { return 1; }
scheduler_issue_state() { gh issue view "$1" --json state; }
gh_timeout() {
  shift 3
  printf '%s\n' "$*" >> "$fixture/gh-calls"
  if [[ "${GH_MODE:-}" == change || "${GH_MODE:-}" == hold-change ]]; then
    jq --arg stage "$([[ "$GH_MODE" == change ]] && echo closed || echo repair-pending)" '.units[0].stage = $stage' "$UNITS" > "$fixture/updated-units"
    mv "$fixture/updated-units" "$UNITS"
  fi
  if [[ "${GH_MODE:-}" == hold-change || "${GH_MODE:-}" == hold ]]; then
    printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler","kind":"recut-loop","expires_at":"later"}}'
  else
    printf '%s\n' '{"state":"ready-for-agent"}'
  fi
}

SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 TICK_PRS='[]'
GH_UNDER_LOCK_FILE="$fixture/gh-under-lock" ZF_GH_UNDER_LOCK=fail
jq -cn '{units:[{id:"issue-42",issue:42,stage:"supervisor-review",history:[range(4) | {stage:"supervisor-arbiter",at:"2026-01-01T00:00:00Z"}]}]}' > "$UNITS"
acquire_scheduler_lock
GH_MODE=change dispatch_supervisor_arbiters
[[ "$SCHED_LOCK_HELD" == true ]] || { echo 'arbiter phase did not reacquire the lock' >&2; exit 1; }
release_scheduler_lock
[[ -s "$fixture/gh-calls" ]] || { echo 'arbiter phase did not read the issue' >&2; exit 1; }
[[ ! -s "$GH_UNDER_LOCK_FILE" ]] || { echo "arbiter called gh under the lock: $(cat "$GH_UNDER_LOCK_FILE")" >&2; exit 1; }
jq -e '.units[0].stage == "closed" and (.units[0] | has("arbiter_cap_logged") | not)' "$UNITS" >/dev/null \
  || { echo "arbiter acted on a candidate changed during the GitHub call: $(cat "$UNITS")" >&2; exit 1; }
jq -cn '{units:[{id:"issue-42",issue:42,stage:"supervisor-review",hold_wait:{key:"holder=scheduler kind=recut-loop expires=later",since:1},history:[range(4) | {stage:"supervisor-arbiter",at:"2026-01-01T00:00:00Z"}]}]}' > "$UNITS"
acquire_scheduler_lock
GH_MODE=hold-change dispatch_supervisor_arbiters
release_scheduler_lock
jq -e '.units[0].stage == "repair-pending" and ([.units[0].history[] | select(.stage == "supervisor-close")] | length == 0)' "$UNITS" >/dev/null \
  || { echo "arbiter applied a stale issue hold: $(cat "$UNITS")" >&2; exit 1; }
jq -cn '{units:[{id:"issue-42",issue:42,stage:"supervisor-review",history:[]}]}' > "$UNITS"
acquire_scheduler_lock
GH_MODE=hold dispatch_supervisor_arbiters
release_scheduler_lock
jq -e '.units[0].hold_wait.key == "holder=scheduler kind=recut-loop expires=later"' "$UNITS" >/dev/null \
  || { echo 'arbiter did not record a stable hold' >&2; exit 1; }
grep -q 'SUPERVISOR-HOLD-WAIT unit=issue-42' "$AGENT_HOME/logs/head-watch.alerts" \
  || { echo 'arbiter did not publish the hold notice' >&2; exit 1; }
echo 'arbiter-lock-window.test.sh: all assertions passed'
