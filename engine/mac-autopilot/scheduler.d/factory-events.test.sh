#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/factory-events"
repo="$fixture/repo"
runtime="$fixture/supervisor/autopi"
export MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$runtime"
export AGENT_HOME="$fixture/agent" ZF_REPO="example/factory-events" REPO="example/factory-events"
STATE_DIR="$AGENT_HOME/state"
ZF_STATE_DIR="$STATE_DIR"
source "$engine_dir/lib.d/repo-state-scope.sh"
zf_issue_state_dir "$ZF_STATE_DIR" "$ZF_REPO" ZF_ISSUE_STATE_DIR
export STATE_DIR ZF_STATE_DIR ZF_ISSUE_STATE_DIR
mkdir -p "$repo/engine/bin" "$runtime/alerts" "$AGENT_HOME/state" "$ZF_ISSUE_STATE_DIR" "$fixture/supervisor"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8 | .hotfix_lane.supervisor_owned=false' \
  "$engine_dir/mac-autopilot/config.template.json" > "$runtime/config.json"
printf '%s\n' '{"units":[]}' > "$runtime/units.json"
printf '%s\n' '{"workers":[]}' > "$runtime/workers.json"
git init -q "$repo"
git -C "$repo" config user.name Test
git -C "$repo" config user.email test@example.invalid
printf '%s\n' base > "$repo/source"
printf '%s\n' worker > "$repo/engine/bin/worker"
git -C "$repo" add source engine/bin/worker
git -C "$repo" commit -qm base
git -C "$repo" branch -M main
git -C "$repo" update-ref refs/remotes/origin/main HEAD
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
source "$SCHEDULER_AGENT_LIB"

LOG="$runtime/scheduler.log"
UNITS="$runtime/units.json"
WORKERS="$runtime/workers.json"
ROOT="$repo"
export ZF_REPO_DIR="$repo"
A="$fixture/agent-runtime"
SUP="$fixture/supervisor"
SCHED_LOCK_HELD=true
mkdir -p "$A"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
NOW_EPOCH="$(date +%s)"
LIVE_WORKER_CACHE_UNTIL=0
CODEX_USAGE_START=0
CODEX_MODE=fresh
CODEX_SESSION_ID=fixture

fail() { printf 'scheduler-factory-events.test.sh: %s\n' "$*" >&2; exit 1; }
alive() { return 0; }
dispatch_model_allowed() { return 0; }
implementation_prompt_version() { IMPLEMENTATION_PROMPT_VERSION=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; }
worker_write_guard_env() { :; }
worker_pidfile() { printf '%s\n' "$fixture/worker.pid"; }
coord_issue_key() { printf 'issue:%s\n' "$1"; }
coord_new_owner() { printf 'fixture-owner\n'; }
coord_acquire() { return 0; }
coord_assert_owned() { return 0; }
coord_scheduler_live_worker() { return 1; }
coord_renew() { return 0; }
coord_release() { :; }
scheduler_mark_canary_after_worker_start() { return 0; }
unit_dep_dropped() { return 1; }
unit_repointed_dep() { printf '%s\n' "$2"; }
build_codex_command() {
  if [[ "${MOCK_BUILD_RESULT:-success}" == refusal ]]; then
    CODEX_PATH_REASON=missing-provider
    return 1
  fi
  CODEX_COMMAND=(true)
  WORKER_STDOUT_REPORT=0
  CODEX_MODE=fresh
  CODEX_PATH_REASON=fixture
  CODEX_SESSION_ID=fixture
  CODEX_USAGE_START=0
}
worker_scope_launch() {
  WORKER_SCOPE_PID=$$
  WORKER_SCOPE_PID_START=1
  WORKER_SCOPE_MODE=process
}
gh() {
  [[ "${1:-}:${2:-}" == issue:view ]] || return 1
  jq -cn --argjson number "${3:?}" --arg body $'## Paths\n- engine/bin/worker' \
    '{number:$number,state:"OPEN",body:$body,labels:[{name:"ready-for-agent"}]}'
}

issue=2083
unit="issue-$issue"
printf '{"state":"ready-for-agent","state_changed_at":"%s"}\n' "$STAMP" > "$ZF_ISSUE_STATE_DIR/$issue.json"
unit_row="$(jq -cn --arg id "$unit" --arg branch "agent/$unit" --argjson issue "$issue" \
  '{id:$id,issue:$issue,stage:"implement-pending",lane:"pr",branch:$branch,task:"factory event fixture",history:[]}')"
units_update --argjson unit "$unit_row" '.units += [$unit]'

DISPATCH_WHY_LAST=()
DISPATCH_WHY_TOUCHED=()
why_unit="$unit"
dispatch_skip host-capacity
park_blocked "$unit" 9001 issue-body
unblock_unit "$unit" 'predecessor #9001 delivered'

dispatch_start_once() {
  local rc=0
  SCHEDULER_DISPATCH_START_SILENT_CHECKED=true
  dispatch_start implement fixture-model high "$unit" worker.log report.md prompt "" "$repo" "" "" codex || rc=$?
  return "$rc"
}

MOCK_BUILD_RESULT=refusal
status=0
dispatch_start_once || status=$?
[[ "$status" == 1 ]] || fail "command-build refusal returned $status"

MOCK_BUILD_RESULT=success
dispatch_start_once || fail 'worker did not start'

metrics="$AGENT_HOME/metrics/efficiency-$(date -u +%Y-%m).jsonl"
[[ -s "$metrics" ]] || fail 'scheduler events were not appended'
jq -s -e --arg repo "$ZF_REPO" --arg unit "$unit" '
  [.[] | select(.event_type == "factory.stage.transition")] as $stages
  | ($stages | length) >= 3
    and all($stages[]; .repo == $repo and .issue_id == 2083 and .unit_id == $unit
      and (.from | type) == "string" and (.to | type) == "string"
      and (.at | type) == "string" and (.reason | type) == "string" and (.reason | length) > 0
      and (.actor | type) == "string" and (.actor | length) > 0)
' "$metrics" >/dev/null || fail 'stage transition fields were incomplete'
jq -s -e --arg repo "$ZF_REPO" --arg unit "$unit" '
  [.[] | select(.event_type == "factory.dispatch.decision")] as $decisions
  | all($decisions[]; .repo == $repo and .issue_id == 2083
      and (.eligible_at | type) == "string" and (.decided_at | type) == "string"
      and has("refusal") and has("blocker") and has("worker_id") and has("started_at"))
    and any($decisions[]; .result == "eligible")
    and any($decisions[]; .result == "blocked" and .blocker == "9001")
    and any($decisions[]; .result == "refused" and .refusal == "host-capacity")
    and any($decisions[]; .result == "refused" and (.refusal | length) > 0)
    and any($decisions[]; .result == "started" and .worker_id != null and .started_at != null)
' "$metrics" >/dev/null || fail 'dispatch decision outcomes or required fields were missing'

worker_id="$(jq -sr '[.[] | select(.event_type == "factory.dispatch.decision" and .result == "started")][-1].worker_id' "$metrics")"
last_eligible_at="$(jq -sr --arg unit "$unit" '[.[] | select(.event_type == "factory.stage.transition" and .unit_id == $unit and .to == "implement-pending")][-1].at' "$metrics")"
last_eligible_decision_at="$(jq -sr --arg unit "$unit" '[.[] | select(.event_type == "factory.dispatch.decision" and .unit_id == $unit and .result == "eligible")][-1].eligible_at' "$metrics")"
started_eligible_at="$(jq -sr --arg unit "$unit" '[.[] | select(.event_type == "factory.dispatch.decision" and .unit_id == $unit and .result == "started")][-1].eligible_at' "$metrics")"
[[ "$started_eligible_at" == "$last_eligible_at" ]] || fail 'started event did not use the current pending-stage eligibility time'
[[ "$last_eligible_decision_at" == "$last_eligible_at" ]] || fail 'eligible decision did not use the current pending-stage transition time'
jq -e --arg worker_id "$worker_id" --arg unit "$unit" \
  'any(.workers[]; ((.pid|tostring) + ":" + (.pid_start|tostring)) == $worker_id and .unit == $unit)' \
  "$WORKERS" >/dev/null || fail 'started event did not identify its worker ledger row'

unknown_waits="$(jq -sr '
  [.[] | select(.event_type == "factory.dispatch.decision")
    | select((.eligible_at | type) != "string" or (.decided_at | type) != "string"
      or (.result == "blocked" and ((.blocker // "") == ""))
      or (.result == "refused" and ((.refusal // "") == ""))
      or (.result == "started" and ((.started_at // "") == "")))] | length
' "$metrics")"
[[ "$unknown_waits" == 0 ]] || fail "window replay found $unknown_waits unknown dispatch waits"
wait_seconds="$(jq -sr '
  [.[] | select(.event_type == "factory.dispatch.decision" and .result == "started")
    | ((.started_at | fromdateiso8601) - (.eligible_at | fromdateiso8601))] | add // 0
' "$metrics")"
[[ "$wait_seconds" =~ ^[0-9]+$ ]] || fail 'window replay could not compute a known eligible-to-start wait'
printf '%s\n' 'scheduler-factory-events.test.sh: pass'
