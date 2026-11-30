#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/dispatch-command-failure"
repo="$fixture/repo"
mkdir -p "$repo" "$fixture/supervisor/autopi/alerts" "$fixture/agent" "$fixture/worktrees"
export MAC_AUTOPILOT_ROOT="$repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8 | .hotfix_lane.supervisor_owned=false' \
  "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
git init -q "$repo"
git -C "$repo" config user.name Test
git -C "$repo" config user.email test@example.invalid
printf '%s\n' base > "$repo/source"
git -C "$repo" add source
git -C "$repo" commit -qm base
git -C "$repo" branch -M main
git -C "$repo" update-ref refs/remotes/origin/main HEAD
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
WORKERS="$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
ROOT="$repo"
WT_ROOT="$fixture/worktrees"
SUP="$fixture/supervisor"
A="$fixture/agent"
SCHED_LOCK="$fixture/scheduler.lock"
SCHED_LOCK_HELD=true
MAIN_HEAD="$(git -C "$repo" rev-parse HEAD)"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
NOW_EPOCH="$(date +%s)"
BUILD_CALLS="$fixture/build-calls"
: > "$BUILD_CALLS"
mock_reason=missing-provider
mock_build_rc=1
launch_calls=0

fail() { echo "dispatch-command-failure.test.sh: $*" >&2; exit 1; }
build_codex_command() {
  if [[ "${DISPATCH_COMMAND_FAILURE_PROBE:-false}" == true ]]; then
    printf 'probe %s\n' "$mock_reason" >> "$BUILD_CALLS"
  else
    printf 'dispatch %s\n' "$mock_reason" >> "$BUILD_CALLS"
  fi
  CODEX_PATH_REASON="$mock_reason"
  return "$mock_build_rc"
}
dispatch_claim_release() { :; }
worker_write_guard_env() { :; }
implementation_prompt_version() { printf '%s\n' fixture; }
worker_scope_launch() { launch_calls=$((launch_calls + 1)); }

prepare_unit() {
  local id="$1" worktree="$WT_ROOT/wt-$1"
  git clone -q --local "$repo" "$worktree"
  git -C "$worktree" checkout -qb "agent/$id"
  jq --arg id "$id" --arg branch "agent/$id" \
    '.units += [{id:$id,stage:"implement-pending",lane:"pr",branch:$branch,task:"fixture task",history:[]}]' \
    "$UNITS" > "$UNITS.next"
  mv "$UNITS.next" "$UNITS"
}

dispatch_failure() {
  local id="$1" worktree="$WT_ROOT/wt-$1" head sha="${2:-}" rc=0
  head="$(git -C "$worktree" rev-parse HEAD)"
  [[ -n "$sha" ]] || sha="$head"
  SCHEDULER_DISPATCH_START_SILENT_CHECKED=true
  dispatch_start implement fixture-model high "$id" worker.log report.md prompt "$sha" "$worktree" "" "" codex || rc=$?
  [[ "$rc" == 1 ]] || fail "dispatch failure returned $rc for $id"
}

dispatch_failure_tick() {
  local id="$1" sha="${2:-}" pending
  dispatch_failure_unpark_sweep || fail 'failure unpark sweep failed during tick'
  pending="$(dispatch_order false)" || fail 'tick could not select pending units'
  if [[ "$pending" == *"\"id\":\"$id\""* ]]; then dispatch_failure "$id" "$sha"; fi
}

prepare_unit unit-reason
dispatch_failure_tick unit-reason
dispatch_failure_tick unit-reason
dispatch_failure_tick unit-reason
dispatch_failure_tick unit-reason
reason_head="$(git -C "$WT_ROOT/wt-unit-reason" rev-parse HEAD)"
jq -e --arg head "$reason_head" \
  '.units[] | select(.id=="unit-reason")
    | .stage=="parked"
      and .parked_reason=="worker-command-build-failed"
      and .dispatch_command_failure.normalized_failure_reason=="missing-provider"
      and .dispatch_command_failure.head_sha==$head
      and .dispatch_command_failure.attempts==3
      and ([.history[] | select(.stage=="worker-command-build-failed")] | length)==3
      and (.dispatch_command_failure.stopped_reason | length)>0
      and .history[-1].stop_reason==.dispatch_command_failure.stopped_reason' "$UNITS" >/dev/null \
  || fail 'three same-head refusals did not park with verifiable reason, head, and stop reason'
printf '%s\n' changed > "$repo/source"
git -C "$repo" add source
git -C "$repo" commit -qm 'advance main without changing the unit head'
git -C "$repo" update-ref refs/remotes/origin/main HEAD
saved_wt_root="$WT_ROOT"
WT_ROOT="$fixture/missing-worktrees"
dispatch_failure_tick unit-reason
WT_ROOT="$saved_wt_root"
[[ "$(grep -c '^dispatch ' "$BUILD_CALLS")" == 3 && "$(jq -r '.units[] | select(.id=="unit-reason") | .stage' "$UNITS")" == parked ]] \
  || fail 'a main-only change with no worktree retried dispatch or left the refusal parked'
[[ "$launch_calls" == 0 ]] || fail 'a refused command build launched a worker'

mock_reason=changed-provider
dispatch_failure_tick unit-reason
jq -e '.units[] | select(.id=="unit-reason")
  | .stage=="implement-pending" and .dispatch_command_failure.normalized_failure_reason=="changed-provider" and .dispatch_command_failure.attempts==1' "$UNITS" >/dev/null \
  || fail 'a changed failure reason did not begin a fresh retry window'

prepare_unit unit-head
stale_head="$(git -C "$WT_ROOT/wt-unit-head" rev-parse HEAD)"
git -C "$WT_ROOT/wt-unit-head" -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm head-before-refusal
head_before_refusal="$(git -C "$WT_ROOT/wt-unit-head" rev-parse HEAD)"
dispatch_failure_tick unit-head "$stale_head"
dispatch_failure_tick unit-head "$stale_head"
dispatch_failure_tick unit-head "$stale_head"
dispatch_failure_tick unit-head "$stale_head"
jq -e --arg head "$head_before_refusal" '.units[] | select(.id=="unit-head")
  | .stage=="parked" and .dispatch_command_failure.head_sha==$head and .dispatch_command_failure.attempts==3' "$UNITS" >/dev/null \
  || fail 'a stale caller SHA replaced the current worktree head in refusal state'
git -C "$WT_ROOT/wt-unit-head" -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm head-change
head_after="$(git -C "$WT_ROOT/wt-unit-head" rev-parse HEAD)"
dispatch_failure_tick unit-head "$stale_head"
jq -e --arg head "$head_after" '.units[] | select(.id=="unit-head")
  | .stage=="implement-pending" and .dispatch_command_failure.head_sha==$head and .dispatch_command_failure.attempts==1' "$UNITS" >/dev/null \
  || fail 'a changed head SHA did not begin a fresh retry window'
[[ "$launch_calls" == 0 ]] || fail 'a refused command build launched a worker'
printf '%s\n' 'dispatch-command-failure.test.sh: pass'
